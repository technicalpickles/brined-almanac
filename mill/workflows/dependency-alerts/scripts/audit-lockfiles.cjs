// The comparison behind audit-lockfiles, which says what the exit codes mean.
// node audit-lockfiles.cjs BASE REPORT, from the root of the checkout.
"use strict";
const { execFileSync, spawnSync } = require("node:child_process");
const fs = require("node:fs");
const path = require("node:path");

const [base, report] = process.argv.slice(2);
// Inside the checkout, so a version manager picks the repository's own npm.
const scratch = path.resolve(".git/dependency-audit.tmp");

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
// entry may ask for one.
const SPEC = /^(npm:(@[\w.-]+\/)?[\w.-]+@?)?[\w.*^~<>=|$ +-]*$/;
const FIELDS = ["dependencies", "devDependencies", "optionalDependencies", "peerDependencies", "overrides"];

// npm ci gets these variables, and those the base's .npmrc names, except the run's own tokens.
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
    return JSON.parse(text);
  } catch {
    throw new Error(`${what} is not JSON`);
  }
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
// always the base's, so a change can't choose who answers for it.
function audit(rev, lockfile, files, npmrc) {
  const manifestFile = path.posix.join(path.posix.dirname(lockfile), "package.json");
  if (!files.includes(manifestFile)) throw new Error("no package.json beside it");
  const manifest = parse(git("show", `${rev}:${manifestFile}`), "the package.json beside it");
  const lock = parse(git("show", `${rev}:${lockfile}`), "it");
  const planted = plant(manifest, lock);
  if (!planted.length) throw new Error("it already has every package this check adds to tell whether npm looked");

  const dir = path.join(scratch, rev);
  fs.rmSync(dir, { recursive: true, force: true });
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, "package.json"), JSON.stringify(manifest));
  fs.writeFileSync(path.join(dir, path.posix.basename(lockfile)), JSON.stringify(lock));
  fs.writeFileSync(path.join(dir, ".npmrc"), npmrc);
  const run = spawnSync(
    "npm",
    ["audit", "--json", "--package-lock-only", "--offline=false", "--include=dev", "--include=optional", "--include=peer"],
    { cwd: dir, encoding: "utf8", maxBuffer: 1 << 30 },
  );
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

// install runs npm ci on HEAD's lockfile and returns what npm gets wrong, so the alerts are judged by what
// npm installs, not by what the lockfile claims. It throws if npm could not answer. The lockfile and
// manifests may be hostile: npm runs no scripts and no git, gets the base's registry settings, none of the
// user's and none of the run's tokens, starts from an empty cache, and runs only if every dependency and
// download is from a registry and every path stays inside.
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
  const registries = [...npmrc.matchAll(/^\s*(@[^=\s]+:)?registry\s*=\s*(\S+?)\/?\s*$/gm)].map((match) => [match[1], match[2]]);
  const registry = registries.find(([scope]) => !scope)?.[1] ?? "https://registry.npmjs.org";
  registries.push([, "https://registry.npmjs.org"]);
  const dir = path.join(scratch, "ci");
  const copies = [];
  // No cache or copy from another lockfile or an earlier run.
  fs.rmSync(scratch, { recursive: true, force: true });
  fs.mkdirSync(dir, { recursive: true });
  const root = parse(git("show", `HEAD:${path.posix.join(path.posix.dirname(lockfile), "package.json")}`), "the package.json beside it");
  specs("package.json", root);
  for (const [key, entry] of Object.entries(lock.packages)) {
    specs(key || lockfile, entry);
    // Every platform's packages, so a vulnerable one for another platform is installed and compared too.
    delete entry.os; delete entry.cpu; delete entry.libc;
    const outside = (at) => at.startsWith("/") || at.split("/").includes("..");
    if (outside(key) || (entry.link && outside(String(entry.resolved)))) {
      throw new Error(`npm ci was not run, because ${code(key)} is outside it`);
    }
    if (entry.link || !key) continue;
    if (!key.includes("node_modules/")) {
      // A workspace, which npm needs the manifest of.
      const manifest = path.posix.join(path.posix.dirname(lockfile), key, "package.json");
      fs.mkdirSync(path.join(dir, key), { recursive: true });
      if (!files.includes(manifest)) continue;
      const text = git("show", `HEAD:${manifest}`);
      specs(manifest, parse(text, code(manifest)));
      fs.writeFileSync(path.join(dir, key, "package.json"), text);
      continue;
    }
    if (entry.resolved && !registries.some(([, url]) => String(entry.resolved).startsWith(`${url}/`))) {
      refuse(`${code(key)} comes from ${code(entry.resolved)}, not a registry`);
    }
    if (!/^[\w.+-]+$/.test(String(entry.version))) refuse(`${code(key)} has version ${code(entry.version)}`);
    copies.push([key, entry]);
  }
  fs.writeFileSync(path.join(dir, "package.json"), JSON.stringify(root));
  fs.writeFileSync(path.join(dir, path.posix.basename(lockfile)), JSON.stringify(lock));
  fs.writeFileSync(path.join(dir, ".npmrc"), npmrc);
  const named = [...npmrc.matchAll(/\$\{(\w+)\??\}/g)].map((match) => match[1]);
  const env = Object.entries(process.env).filter(([name]) => ENV.test(name) || (named.includes(name) && !TOKENS.test(name)));
  for (const file of ["user.npmrc", "global.npmrc"]) fs.writeFileSync(path.join(scratch, file), "");
  // Flags, because they beat every other source of npm settings, a version manager's environment too.
  const run = spawnSync("npm", [
    "ci", "--ignore-scripts", `--prefix=${dir}`, "--git=/usr/bin/false", "--fetch-retries=1", "--offline=false", "--no-audit", "--no-fund", "--no-update-notifier",
    "--include=dev", "--include=optional", "--include=peer", `--registry=${registry}/`, "--replace-registry-host=npmjs",
    `--cache=${path.join(scratch, "cache")}`,
    `--userconfig=${path.join(scratch, "user.npmrc")}`, `--globalconfig=${path.join(scratch, "global.npmrc")}`,
  ], {
    cwd: dir, encoding: "utf8", maxBuffer: 1 << 30, timeout: 10 * 60 * 1000,
    env: Object.fromEntries(env),
  });
  const error = /^npm (?:error|ERR!) code (\w+)/m.exec(run.stderr ?? "")?.[1];
  // EUSAGE: the lockfile doesn't match its manifests. EINTEGRITY: a download isn't the one the lockfile names.
  if (error === "EUSAGE" || error === "EINTEGRITY") return [`npm ci refuses it, ${code(error)}`];
  if (run.status !== 0) throw new Error(`npm ci did not finish, ${code(error ?? run.error?.code ?? run.status)}`);
  const wrong = [];
  for (const [key, entry] of copies) {
    const name = entry.name ?? key.slice(key.lastIndexOf("node_modules/") + "node_modules/".length);
    let disk;
    try {
      disk = JSON.parse(fs.readFileSync(path.join(dir, key, "package.json"), "utf8"));
    } catch {
      wrong.push(`${code(key)} is not installed`);
      continue;
    }
    if (disk.name !== name || disk.version !== entry.version) {
      wrong.push(`${code(key)}: the lockfile says ${code(`${name}@${entry.version}`)}, npm installs ${code(`${disk.name}@${disk.version}`)}`);
    }
  }
  // A bundled copy, or one from a package's own shrinkwrap, that the lockfile doesn't list.
  for (const at of fs.globSync("**/node_modules/{*,@*/*}/package.json", { cwd: dir })) {
    if (!lock.packages[path.dirname(at)]) wrong.push(`${code(path.dirname(at))} is installed, and the lockfile doesn't list it`);
  }
  return wrong;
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

const missed = named(after, OTHER).map((file) => `${code(file)}: this check reads npm lockfiles only`);
const remaining = [];
const added = [];
const cleared = [];
const audited = [];
const broken = [];

for (const lockfile of lockfiles) {
  if ([...moved.values()].includes(lockfile)) continue;
  if (!after.includes(lockfile)) {
    missed.push(`${code(lockfile)}: this change deletes it`);
    continue;
  }
  const old = moved.get(lockfile) ?? lockfile;
  const rc = path.posix.join(path.posix.dirname(old), ".npmrc");
  let was, is, wrong;
  try {
    const npmrc = before.includes(rc)
      ? git("show", `${base}:${rc}`).toString().split("\n").filter((line) => REGISTRY.test(line)).join("\n")
      : "";
    wrong = install(lockfile, after, npmrc);
    if (wrong.length) {
      broken.push(...wrong.map((line) => `- ${code(lockfile)}: ${line}`));
      continue;
    }
    was = before.includes(old) ? audit(base, old, before, npmrc) : new Map();
    is = audit(head, lockfile, after, npmrc);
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
    if (fresh.length) continue;
    for (const [node, version] of newCopies(was.get(name)?.copies, copies)) {
      added.push(`- ${code(name)} in ${code(lockfile)}: a new copy, ${code(node)} ${code(version)}`);
    }
  }
  for (const [name, { advisories }] of was) {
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
