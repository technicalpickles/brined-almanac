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
  "bun.lock", "bun.lockb", "Cargo.lock", "composer.lock", "Gemfile.lock", "go.sum", "gradle.lockfile",
  "mix.lock", "packages.lock.json", "Package.resolved", "pdm.lock", "Pipfile.lock", "pnpm-lock.yaml",
  "poetry.lock", "pubspec.lock", "requirements.txt", "uv.lock", "yarn.lock",
]);

const git = (...args) =>
  execFileSync("git", args, { maxBuffer: 1 << 30, stdio: ["ignore", "pipe", "ignore"] });

const filesAt = (rev) =>
  git("ls-tree", "-r", "-z", "--name-only", rev).toString().split("\0")
    .filter((file) => file && !file.split("/").includes("node_modules"));

// Names come from lockfiles and the registry, and a person reads this in a gate.
const code = (text) => "`" + String(text).replace(/[^\w@/.+-]/g, "?").slice(0, 200) + "`";

// audit returns a Map of package name to {advisories, copies} for one lockfile at one revision. It
// throws if npm gave anything but a report.
function audit(rev, lockfile, files) {
  const dir = path.join(scratch, rev);
  fs.rmSync(dir, { recursive: true, force: true });
  fs.mkdirSync(dir, { recursive: true });
  const from = path.posix.dirname(lockfile);
  for (const name of [path.posix.basename(lockfile), "package.json", ".npmrc"]) {
    const file = path.posix.join(from, name);
    if (files.includes(file)) fs.writeFileSync(path.join(dir, name), git("show", `${rev}:${file}`));
    else if (name === "package.json") throw new Error("no package.json beside it");
  }
  const run = spawnSync(
    "npm",
    ["audit", "--json", "--package-lock-only", "--include=dev", "--include=optional", "--include=peer"],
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
  const lock = JSON.parse(fs.readFileSync(path.join(dir, path.posix.basename(lockfile)), "utf8"));
  const found = new Map();
  for (const vulnerable of Object.values(result.vulnerabilities)) {
    // A string in `via` is a package that is only vulnerable through another one, which has its own entry.
    const advisories = vulnerable.via.filter((via) => typeof via === "object")
      .map((via) => /GHSA-[\w-]+/.exec(via.url)?.[0] ?? `npm-${via.source}`);
    if (advisories.length === 0) continue;
    found.set(vulnerable.name, {
      advisories: new Set(advisories),
      copies: vulnerable.nodes.map((node) => `${code(node)} ${code(versionAt(lock, node))}`),
    });
  }
  return found;
}

function versionAt(lock, node) {
  if (lock.packages) return lock.packages[node]?.version ?? "unknown";
  // lockfileVersion 1 nests copies instead of listing their paths.
  let at = lock;
  for (const name of node.split(/(?:^|\/)node_modules\//).slice(1)) at = at?.dependencies?.[name];
  return at?.version ?? "unknown";
}

const before = filesAt(base);
const after = filesAt("HEAD");
const head = git("rev-parse", "HEAD").toString().trim();
const named = (files, names) => files.filter((file) => names.has(path.posix.basename(file)));

const missed = named(after, OTHER).map((file) => `${code(file)}: this check reads npm lockfiles only`);
const remaining = [];
const added = [];
const cleared = [];
let audited = 0;

for (const lockfile of new Set([...named(before, NPM), ...named(after, NPM)])) {
  if (!after.includes(lockfile)) {
    missed.push(`${code(lockfile)}: this change deletes it`);
    continue;
  }
  let was, is;
  try {
    was = before.includes(lockfile) ? audit(base, lockfile, before) : new Map();
    is = audit(head, lockfile, after);
  } catch (error) {
    missed.push(`${code(lockfile)}: ${error.message}`);
    continue;
  }
  audited++;
  for (const [name, { advisories, copies }] of is) {
    remaining.push(`- ${code(name)} in ${code(lockfile)}: ${[...advisories].map(code).join(", ")}`);
    remaining.push(...copies.map((copy) => `  - ${copy}`));
    for (const id of advisories) {
      if (!was.get(name)?.advisories.has(id)) added.push(`- ${code(name)} in ${code(lockfile)}: ${code(id)}`);
    }
  }
  for (const [name, { advisories }] of was) {
    const gone = [...advisories].filter((id) => !is.get(name)?.advisories.has(id));
    if (gone.length) cleared.push(`- ${code(name)} in ${code(lockfile)}: ${gone.map(code).join(", ")}`);
  }
}
fs.rmSync(scratch, { recursive: true, force: true });

if (audited === 0 && missed.length === 0) missed.push("there is no lockfile this check knows");
if (audited > 0 && remaining.length + cleared.length === 0) {
  missed.push("npm audit found nothing before the change either, so it says nothing about these alerts");
}

const packages = remaining.filter((line) => line.startsWith("- ")).length;
let verdict = `npm audit finds ${packages} vulnerable package(s) left in ${audited} npm lockfile(s).`;
if (audited === 0) verdict = "NOT CHECKED: no code has looked at what is still vulnerable.";
else if (missed.length > 0) verdict = `NOT FULLY CHECKED. ${verdict}`;

const section = (title, lines) => (lines.length ? ["", title, "", ...lines] : []);
const text = [
  verdict,
  ...section("Added by this change:", added),
  ...section("Not checked:", missed.map((line) => `- ${line}`)),
  ...section("Still vulnerable, with every installed copy:", remaining),
  ...section("Cleared by this change:", cleared),
].join("\n") + "\n";
fs.writeFileSync(report, text);

if (added.length) {
  console.error("This change brings in advisories that were not there before. Move to a version without them,");
  console.error("or undo that package's change and leave its alert.\n");
}
console.error(text);
process.exitCode = added.length ? 1 : missed.length ? 3 : 0;
