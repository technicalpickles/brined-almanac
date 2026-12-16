// The comparison behind audit-lockfiles, which says what the exit codes mean.
// node audit-lockfiles.cjs BASE REPORT, from the root of the checkout.
"use strict";
const { execFileSync, spawnSync } = require("node:child_process");
const fs = require("node:fs");
const path = require("node:path");

const [base, report] = process.argv.slice(2);
// Inside the checkout, so a version manager picks the repository's own npm.
const scratch = path.resolve(".git/dependency-audit.tmp");
// All of npm's runs together get 12 minutes. The step's timeout in workflow.yaml is 15, so the report is written.
const deadline = Date.now() + 12 * 60 * 1000;

const NPM = new Set(["package-lock.json", "npm-shrinkwrap.json"]);
const OTHER = new Set([
  "bun.lock", "bun.lockb", "Cargo.lock", "composer.lock", "deno.lock", "Gemfile.lock", "go.sum", "gradle.lockfile",
  "mix.lock", "packages.lock.json", "Package.resolved", "pdm.lock", "Pipfile.lock", "pnpm-lock.yaml",
  "poetry.lock", "pom.xml", "pubspec.lock", "requirements.txt", "uv.lock", "yarn.lock",
]);

// npm reports a clean audit when it is offline, and when a registry answers {}. So each audit carries
// packages that are known to be vulnerable, and counts only if npm reports one. Any one will do, because
// an advisory can be withdrawn. If all of them are, every audit reads NOT CHECKED until this list changes.
const PLANTED = { growl: "1.9.2", marsdb: "0.6.11", "node-serialize": "0.0.4" };

// The only .npmrc settings the check needs: where the registry is, how to reach it, and how peers resolve.
const REGISTRY = /^\s*((@[^=\s]+:)?registry|\/\/[^=]+|(https?-)?proxy|noproxy|ca|cafile|strict-ssl|legacy-peer-deps)\s*=/;

// What npm ci may fetch: versions, ranges, tags and aliases from a registry. npm fetches a URL, a git
// repository or a path as it is, and the audit doesn't see what a path holds, so no package.json or lockfile
// entry may ask for one. npm reads a leading dot as a folder, and x.tgz as a file.
const SPEC = /^(?!.*\.(tgz|tar|tar\.gz)\s*$)(npm:(@[\w.-]+\/)?[\w-][\w.-]*@?)?(?!\s*\.)[\w.*^~<>=|$ +-]*$/i;
// npm fetches a lockfile entry as name@version, so each has to be one, not a URL or a path.
const NAME = /^(@[\w~-][\w.~-]*\/)?[\w~-][\w.~-]*$/;
const VERSION = /^\d+\.\d+\.\d+[\w.+-]*$/;
const FIELDS = ["dependencies", "devDependencies", "optionalDependencies", "peerDependencies", "overrides"];

// npm gets these variables, and those the base's .npmrc names, except the run's own tokens.
const ENV = /^(PATH|HOME|TMPDIR|(HTTPS?|NO)_PROXY|NODE_EXTRA_CA_CERTS)$/i;
const TOKENS = /GITHUB|^GH_|ANTHROPIC|CLAUDE/i;

const git = (...args) =>
  execFileSync("git", args, { maxBuffer: 1 << 30, stdio: ["ignore", "pipe", "ignore"] });

const filesAt = (rev) =>
  git("ls-tree", "-r", "-z", "--name-only", rev).toString().split("\0")
    .filter((file) => file && !file.split("/").includes("node_modules"));

// Names come from lockfiles and the registry, and a person reads this in a gate.
const code = (text) => "`" + String(text).replace(/[^\w@/.+-]/g, "?").slice(0, 200) + "`";

function parse(text, what) {
  try {
    return JSON.parse(String(text).replace(/^\uFEFF/, ""));
  } catch {
    throw new Error(`${what} is not JSON`);
  }
}

const nameOf = (key, entry) => entry?.name ?? key.replace(/^.*node_modules\//, "");

// npm reads v1.0.0 and 1.0.0+5 as 1.0.0.
const plain = (version) => String(version).replace(/^[\s=v]+|\+.*$/g, "");

const registriesIn = (npmrc) =>
  [...npmrc.matchAll(/^\s*(@[^=\s]+:)?registry\s*=\s*(\S+?)\/?\s*$/gm)].map((match) => ({ scope: match[1], url: match[2] }));

// npm runs npm in dir on a lockfile and manifests that may be hostile. It runs no scripts and no git, gets the
// base's registry settings, none of the user's and none of the run's tokens, and uses the scratch cache.
function npm(dir, npmrc, args) {
  for (const file of ["user.npmrc", "global.npmrc"]) fs.writeFileSync(path.join(scratch, file), "");
  fs.writeFileSync(path.join(dir, ".npmrc"), npmrc);
  const registry = registriesIn(npmrc).find(({ scope }) => !scope)?.url ?? "https://registry.npmjs.org";
  const named = [...npmrc.matchAll(/\$\{(\w+)\??\}/g)].map((match) => match[1]);
  const env = Object.entries(process.env).filter(([name]) => ENV.test(name) || (named.includes(name) && !TOKENS.test(name)));
  // Flags, because they beat every other source of npm settings, a version manager's environment too. Without
  // --prefix, npm looks for a workspace root above dir, and would read the .npmrc there.
  return spawnSync("npm", [
    ...args, `--prefix=${dir}`, "--ignore-scripts", "--git=/usr/bin/false", "--fetch-retries=1", "--offline=false",
    "--no-fund", "--no-update-notifier", "--include=dev", "--include=optional", "--include=peer",
    `--registry=${registry}/`, "--replace-registry-host=npmjs", `--cache=${path.join(scratch, "cache")}`,
    `--userconfig=${path.join(scratch, "user.npmrc")}`, `--globalconfig=${path.join(scratch, "global.npmrc")}`,
  ], {
    cwd: dir, encoding: "utf8", maxBuffer: 1 << 30, env: Object.fromEntries(env),
    timeout: Math.max(1, deadline - Date.now()), killSignal: "SIGKILL",
  });
}

// plant adds the known-vulnerable packages the lockfile doesn't already have, and returns their names.
function plant(manifest, lock) {
  const text = JSON.stringify(lock);
  const names = Object.keys(PLANTED).filter((name) => !text.includes(`"${name}"`) && !text.includes(`/${name}"`));
  for (const name of names) {
    const version = PLANTED[name];
    manifest.dependencies = { ...manifest.dependencies, [name]: version };
    if (lock.packages) {
      const root = (lock.packages[""] ??= {});
      root.dependencies = { ...root.dependencies, [name]: version };
      lock.packages[`node_modules/${name}`] = { version };
    }
    if (lock.dependencies || !lock.packages) lock.dependencies = { ...lock.dependencies, [name]: { version } };
  }
  return names;
}

// audit returns a Map of package name to {advisories, copies} for one lockfile at one revision, where
// copies maps each installed path to its version. It throws if npm gave anything but a report. npmrc is
// always the base's, so a change can't choose who answers for it. unlisted is what install found, and each of
// those copies counts wherever the lockfile has the same package around it.
function audit(rev, lockfile, files, npmrc, unlisted) {
  const manifestFile = path.posix.join(path.posix.dirname(lockfile), "package.json");
  if (!files.includes(manifestFile)) throw new Error("no package.json beside it");
  const manifest = parse(git("show", `${rev}:${manifestFile}`), "the package.json beside it");
  const lock = parse(git("show", `${rev}:${lockfile}`), "it");
  for (const [key, { owner, ...copy }] of unlisted) {
    const here = lock.packages?.[owner.key];
    if (here?.version === owner.version && here.integrity === owner.integrity) lock.packages[key] ??= copy;
  }
  const planted = plant(manifest, lock);
  if (!planted.length) throw new Error("it already has every package this check adds to tell whether npm looked");

  const dir = path.join(scratch, rev);
  fs.rmSync(dir, { recursive: true, force: true });
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, "package.json"), JSON.stringify(manifest));
  fs.writeFileSync(path.join(dir, path.posix.basename(lockfile)), JSON.stringify(lock));
  const run = npm(dir, npmrc, ["audit", "--json", "--package-lock-only"]);
  // npm exits 1 both for findings and for a registry it can't reach, so only the document counts.
  let result;
  try {
    result = JSON.parse(run.stdout || "");
  } catch {
    throw new Error("npm audit printed no report");
  }
  if (result.error || result.auditReportVersion !== 2 || !result.vulnerabilities) {
    throw new Error("npm audit returned an error");
  }
  if (!planted.some((name) => result.vulnerabilities[name]?.nodes?.length)) {
    throw new Error("npm did not report a package that is known to be vulnerable, so its answer means nothing");
  }
  const found = new Map();
  for (const vulnerable of Object.values(result.vulnerabilities)) {
    if (planted.includes(vulnerable.name)) continue;
    // A string in `via` is a package that is only vulnerable through another one, which has its own entry.
    const advisories = vulnerable.via.filter((via) => typeof via === "object")
      .map((via) => /GHSA-[\w-]+/.exec(via.url)?.[0] ?? `npm-${via.source}`);
    if (advisories.length === 0) continue;
    found.set(vulnerable.name, {
      advisories: new Set(advisories),
      copies: new Map(vulnerable.nodes.map((node) => [node, versionAt(lock, node)])),
    });
  }
  return found;
}

// installed lists the folders of the copies on disk under at, and under each of them, the way npm nests them.
function installed(dir, at) {
  const folders = (key) => (fs.existsSync(path.join(dir, key)) ? fs.readdirSync(path.join(dir, key), { withFileTypes: true }) : [])
    .filter((entry) => entry.isDirectory()).map((entry) => `${key}/${entry.name}`);
  return folders(path.posix.join(at, "node_modules"))
    .flatMap((key) => (path.posix.basename(key).startsWith("@") ? folders(key) : [key]))
    .flatMap((key) => [key, ...installed(dir, key)]);
}

// install runs npm ci on HEAD's lockfile, so the alerts are judged by what npm installs, not by what the
// lockfile claims. It returns what npm gets wrong, the names of the packages that are in the repository itself,
// and the copies inside packages for other platforms that the lockfile doesn't list. It throws if npm could not
// answer. npm runs only if every dependency and download is from a registry and every path stays inside.
function install(lockfile, files, npmrc) {
  const lock = parse(git("show", `HEAD:${lockfile}`), "it");
  const refuse = (what) => { throw new Error(`npm ci was not run, because ${what}`); };
  const specs = (where, manifest) => {
    for (const deps of FIELDS.map((field) => manifest[field])) {
      for (const [name, spec] of Object.entries(deps ?? {})) {
        if (spec && typeof spec === "object") specs(where, { overrides: spec });
        else if (!SPEC.test(String(spec))) refuse(`${code(where)} asks for ${code(name)} as ${code(spec)}, not from a registry`);
      }
    }
  };
  if (!lock.packages) throw new Error("npm ci was not run, because this check needs lockfileVersion 2 or later");
  const registries = [...registriesIn(npmrc), { url: "https://registry.npmjs.org" }];
  const dir = path.join(scratch, "ci");
  const copies = [];
  const local = new Set();
  const foreign = [];
  // No cache or copy from another lockfile or an earlier run.
  fs.rmSync(scratch, { recursive: true, force: true });
  fs.mkdirSync(dir, { recursive: true });
  const root = parse(git("show", `HEAD:${path.posix.join(path.posix.dirname(lockfile), "package.json")}`), "the package.json beside it");
  specs("package.json", root);
  for (const [key, entry] of Object.entries(lock.packages)) {
    specs(key || lockfile, entry);
    // Every platform's packages, so a vulnerable one for another platform is installed and compared too.
    if (entry.os || entry.cpu || entry.libc) foreign.push({ key, version: entry.version, integrity: entry.integrity });
    for (const limit of ["os", "cpu", "libc", "engines"]) delete entry[limit];
    const outside = (at) => at.startsWith("/") || at.split("/").includes("..");
    if (outside(key) || (entry.link && outside(String(entry.resolved)))) {
      throw new Error(`npm ci was not run, because ${code(key)} is outside it`);
    }
    if (entry.link) local.add(nameOf(key)).add(nameOf(String(entry.resolved), lock.packages[entry.resolved]));
    if (entry.link || !key) continue;
    if (!key.includes("node_modules/")) {
      // A workspace, which npm needs the manifest of.
      const manifest = path.posix.join(path.posix.dirname(lockfile), key, "package.json");
      fs.mkdirSync(path.join(dir, key), { recursive: true });
      if (!files.includes(manifest)) continue;
      const text = git("show", `HEAD:${manifest}`);
      const workspace = parse(text, code(manifest));
      specs(manifest, workspace);
      local.add(workspace.name);
      fs.writeFileSync(path.join(dir, key, "package.json"), text);
      continue;
    }
    if (entry.resolved && !registries.some(({ url }) => String(entry.resolved).startsWith(`${url}/`))) {
      refuse(`${code(key)} comes from ${code(entry.resolved)}, not a registry`);
    }
    for (const name of [nameOf(key), nameOf(key, entry)]) if (!NAME.test(name)) refuse(`${code(key)} is named ${code(name)}`);
    if (!VERSION.test(String(entry.version))) refuse(`${code(key)} has version ${code(entry.version)}`);
    copies.push([key, entry]);
  }
  fs.writeFileSync(path.join(dir, "package.json"), JSON.stringify(root));
  fs.writeFileSync(path.join(dir, path.posix.basename(lockfile)), JSON.stringify(lock));
  const run = npm(dir, npmrc, ["ci", "--no-audit"]);
  const error = /^npm (?:error|ERR!) code (\w+)/m.exec(run.stderr ?? "")?.[1];
  // EUSAGE: the lockfile doesn't match its manifests. EINTEGRITY: a download isn't the one the lockfile names.
  if (error === "EUSAGE" || error === "EINTEGRITY") return { wrong: [`npm ci refuses it, ${code(error)}`] };
  if (run.status !== 0) throw new Error(`npm ci did not finish, ${code(error ?? run.error?.code ?? run.status)}`);
  const onDisk = (key) => {
    try {
      const { name, version } = parse(fs.readFileSync(path.join(dir, key, "package.json")));
      return { name: String(name ?? ""), version: plain(version) };
    } catch {
      return {};
    }
  };
  // npm 10 installs a package that has its own shrinkwrap from that, and skips what it holds for other platforms.
  // So for a copy it skipped, the shrinkwrap says what npm would install.
  const inShrinkwrap = (key) => {
    const owner = Object.keys(lock.packages).find((at) => lock.packages[at].hasShrinkwrap && key.startsWith(`${at}/node_modules/`));
    const file = path.join(dir, owner ?? "", "npm-shrinkwrap.json");
    const inner = owner && fs.existsSync(file) && parse(fs.readFileSync(file), code(owner)).packages?.[key.slice(owner.length + 1)];
    return inner?.optional ? { name: nameOf(key, inner), version: plain(inner.version) } : {};
  };
  const wrong = [];
  // A bundled copy, or one from a package's own shrinkwrap, that the lockfile doesn't list. npm leaves them out
  // itself for a package it never unpacked because it's for another platform, so those go to the audit.
  const unlisted = new Map();
  const roots = ["", ...Object.keys(lock.packages).filter((key) => key && !key.includes("node_modules/"))];
  for (const key of roots.flatMap((root) => installed(dir, root))) {
    if (lock.packages[key] || !fs.existsSync(path.join(dir, key, "package.json"))) continue;
    const copy = onDisk(key);
    const owner = foreign.find((entry) => key.startsWith(`${entry.key}/`));
    if (owner && NAME.test(copy.name) && VERSION.test(copy.version)) unlisted.set(key, { ...copy, owner });
    else wrong.push(`${code(key)} is installed, and the lockfile doesn't list it`);
  }
  const inside = new Set([...unlisted.values()].map(({ name }) => name));
  for (const [key, entry] of copies) {
    const name = nameOf(key, entry);
    let disk = onDisk(key);
    if (!disk.version) disk = inShrinkwrap(key);
    if (!disk.version) {
      // npm ci drops an extraneous entry, and an optional one that only a package with its own copy needs.
      if (!entry.extraneous && !(entry.optional && inside.has(name))) wrong.push(`${code(key)} is not installed`);
    } else if (disk.name !== name || disk.version !== plain(entry.version)) {
      wrong.push(`${code(key)}: the lockfile says ${code(`${name}@${entry.version}`)}, npm installs ${code(`${disk.name}@${disk.version}`)}`);
    }
  }
  return { wrong, local, unlisted };
}

function versionAt(lock, node) {
  if (lock.packages) return lock.packages[node]?.version ?? "unknown";
  // lockfileVersion 1 nests copies instead of listing their paths.
  let at = lock;
  for (const name of node.split(/(?:^|\/)node_modules\//).slice(1)) at = at?.dependencies?.[name];
  return at?.version ?? "unknown";
}

// newCopies lists the vulnerable copies that were not there before. Each copy is paired with an old one
// that is unchanged, else with one of the same version that moved, else with one that changed in place.
function newCopies(was = new Map(), is) {
  const old = [...was];
  const pair = (same) => ([node, version]) => {
    const at = old.findIndex(([oldNode, oldVersion]) => same(node === oldNode, version === oldVersion));
    if (at >= 0) old.splice(at, 1);
    return at < 0;
  };
  return [...is]
    .filter(pair((node, version) => node && version))
    .filter(pair((node, version) => version))
    .filter(pair((node) => node));
}

const before = filesAt(base);
const after = filesAt("HEAD");
const head = git("rev-parse", "HEAD").toString().trim();
const named = (files, names) => files.filter((file) => names.has(path.posix.basename(file)));

// Lockfiles the change moved, new path to old.
const lockfiles = new Set([...named(before, NPM), ...named(after, NPM)]);
const moved = new Map();
if (lockfiles.size) {
  const paths = [...lockfiles].map((file) => `:(literal)${file}`);
  const fields = git("diff", "--name-status", "-z", "--find-renames", "--diff-filter=R", base, "HEAD", "--", ...paths)
    .toString().split("\0");
  for (let at = 0; at + 2 < fields.length; at += 3) moved.set(fields[at + 2], fields[at + 1]);
}

const changed = git("diff", "--name-only", "--no-renames", "-z", base, "HEAD").toString().split("\0");
const missed = named(after, OTHER).map((file) => `${code(file)}: this check reads npm lockfiles only`);
const remaining = [];
const added = [];
const cleared = [];
const audited = [];
const broken = [];

// settings reads the .npmrc beside a lockfile.
function settings(rev, files, lockfile) {
  const file = path.posix.join(path.posix.dirname(lockfile), ".npmrc");
  return files.includes(file) ? git("show", `${rev}:${file}`).toString() : "";
}

// touches says whether the change edits the lockfile or a package.json it could cover.
const touches = (lockfile) => changed.some((file) => file === lockfile || (path.posix.basename(file) === "package.json"
  && !path.posix.relative(path.posix.dirname(lockfile), file).startsWith("../")));

for (const lockfile of lockfiles) {
  if ([...moved.values()].includes(lockfile)) continue;
  if (!after.includes(lockfile)) {
    missed.push(`${code(lockfile)}: this change deletes it`);
    continue;
  }
  const old = moved.get(lockfile) ?? lockfile;
  let was, is, local;
  try {
    const rc = settings(base, before, old);
    if (settings("HEAD", after, lockfile) !== rc) throw new Error("this change alters the `.npmrc` beside it, and the check uses the base's");
    const npmrc = rc.split("\n").filter((line) => REGISTRY.test(line)).join("\n");
    const result = install(lockfile, after, npmrc);
    const { wrong, unlisted } = result;
    local = result.local;
    if (wrong.length) {
      if (!touches(lockfile)) throw new Error(`${wrong[0]}, and this change didn't touch it`);
      broken.push(...wrong.map((line) => `- ${code(lockfile)}: ${line}`));
      continue;
    }
    was = before.includes(old) ? audit(base, old, before, npmrc, unlisted) : new Map();
    is = audit(head, lockfile, after, npmrc, unlisted);
  } catch (error) {
    missed.push(`${code(lockfile)}: ${error.message}`);
    continue;
  }
  const origin = old === lockfile ? "" : ` (was ${code(old)})`;
  audited.push(`- ${code(lockfile)}${origin}: ${was.size} vulnerable package(s) before, ${is.size} after, and npm ci installs it as written`);
  for (const [name, { advisories, copies }] of is) {
    remaining.push(`- ${code(name)} in ${code(lockfile)}: ${[...advisories].map(code).join(", ")}`);
    remaining.push(...[...copies].map(([node, version]) => `  - ${code(node)} ${code(version)}`));
    const fresh = [...advisories].filter((id) => !was.get(name)?.advisories.has(id));
    for (const id of fresh) added.push(`- ${code(name)} in ${code(lockfile)}: ${code(id)}`);
    if (fresh.length || local.has(name)) continue;
    for (const [node, version] of newCopies(was.get(name)?.copies, copies)) {
      added.push(`- ${code(name)} in ${code(lockfile)}: a new copy, ${code(node)} ${code(version)}`);
    }
  }
  for (const [name, { advisories }] of was) {
    // npm 11 doesn't audit these, so a vulnerable copy could have moved there.
    if (local.has(name)) {
      missed.push(`${code(lockfile)}: ${code(name)} is a package in this repository, so npm audit can't say its advisories are gone`);
      continue;
    }
    const gone = [...advisories].filter((id) => !is.get(name)?.advisories.has(id));
    if (gone.length) cleared.push(`- ${code(name)} in ${code(lockfile)}: ${gone.map(code).join(", ")}`);
  }
}
fs.rmSync(scratch, { recursive: true, force: true });

if (audited.length + missed.length + broken.length === 0) missed.push("there is no lockfile this check knows");
if (audited.length > 0 && remaining.length + cleared.length === 0) {
  missed.push("npm audit found nothing before the change either, so it says nothing about these alerts");
}

const packages = remaining.filter((line) => line.startsWith("- ")).length;
let verdict = `npm audit finds ${packages} vulnerable package(s) left in ${audited.length} npm lockfile(s).`;
if (audited.length === 0) verdict = "NOT CHECKED: no code has looked at what is still vulnerable.";
else if (missed.length > 0) verdict = `NOT FULLY CHECKED. ${verdict}`;
if (broken.length) {
  verdict = `NOT FIXED: npm ci does not install what a lockfile says.${audited.length ? ` ${verdict}` : ""}`;
}

const section = (title, lines) => (lines.length ? ["", title, "", ...lines] : []);
const commits = git("rev-list", "--count", `${base}..HEAD`).toString().trim();
const text = [
  verdict,
  "Only npm lockfiles were read. Other ecosystems and GitHub Actions are unchecked, named below or not.",
  `Compared base ${code(base)} with ${code(head)}, ${commits} commit(s) later.`,
  ...section("Added by this change:", added),
  ...section("npm ci does not install what the lockfile says:", broken),
  ...section("Not checked:", missed.map((line) => `- ${line}`)),
  ...section("Checked:", audited),
  ...section("Still vulnerable, with every installed copy:", remaining),
  ...section("Cleared by this change:", cleared),
].join("\n") + "\n";
fs.writeFileSync(report, text);

if (added.length) {
  console.error("This change brings in advisories or vulnerable copies that were not there before. Move to a");
  console.error("version without them, or undo that package's change and leave its alert.\n");
}
if (broken.length) {
  console.error("npm ci, in a clean copy, refuses a lockfile or doesn't install exactly the packages it names. Make the");
  console.error("change with npm itself (npm install, npm update, or overrides in package.json), not by editing the lockfile.\n");
}
console.error(text);
process.exitCode = added.length + broken.length ? 1 : missed.length ? 3 : 0;
