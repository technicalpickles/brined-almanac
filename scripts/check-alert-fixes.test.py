#!/usr/bin/env python3
"""Runs scripts/check-alert-fixes against small commits made here. Every package is invented."""

import base64
import copy
import hashlib
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "check-alert-fixes"
GIT = {
    "PATH": os.environ["PATH"], "HOME": os.devnull, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.test",
    "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.test",
}  # fmt: skip
G = "GHSA-aaaa-bbbb-cccc"
ECO = {"package-lock.json": "npm", "npm-shrinkwrap.json": "npm", "Cargo.lock": "rust", "uv.lock": "pip"}


# --- building lockfiles ------------------------------------------------------------------------


def sha(kind, name, version):
    return hashlib.new(kind, f"{name}@{version}".encode())


def sri(name, version):
    return "sha512-" + base64.b64encode(sha("sha512", name, version).digest()).decode()


def npm_entry(name, version, /, **extra):
    url = f"https://registry.npmjs.org/{name}/-/{name.split('/')[-1]}-{version}.tgz"
    return {"version": version, "resolved": url, "integrity": sri(name, version), **extra}


def npm(packages, manifest=None, lock_version=3, **top):
    """A package.json and a lockfile for it. packages maps "a", "a>b" (b inside a) or a path to an entry."""
    manifest = {"dependencies": {}} if manifest is None else manifest
    entries = {"": copy.deepcopy(manifest)}
    entries[""].pop("overrides", None)
    for key, entry in packages.items():
        path = key if "node_modules/" in key or key.startswith("packages/") else (
            "/".join(f"node_modules/{part}" for part in key.split(">"))
        )
        entries[path] = npm_entry(key.split(">")[-1], entry) if isinstance(entry, str) else entry
    lock = {"lockfileVersion": lock_version, "packages": entries, **top}
    return {"package.json": json.dumps(manifest), "package-lock.json": json.dumps(lock)}


def one(version, spec="*", name="p"):
    """The project depends on p, and p is at this version."""
    return npm({name: version}, {"dependencies": {name: spec}})


CRATES = "registry+https://github.com/rust-lang/crates.io-index"


def crate(name, version, source=CRATES, deps=(), checksum=None):
    out = f'[[package]]\nname = "{name}"\nversion = "{version}"\n'
    if source:
        out += f'source = "{source}"\n'
    if (source or "").startswith("registry+") and checksum != "":
        out += f'checksum = "{checksum or sha("sha256", name, version).hexdigest()}"\n'
    return out + f"dependencies = {json.dumps(list(deps))}\n"


def cargo(*crates, manifest='p = "*"', deps=("p",)):
    root = crate("demo", "0.1.0", None, deps)
    toml = f'[package]\nname = "demo"\nversion = "0.1.0"\n[dependencies]\n{manifest}\n'
    return {"Cargo.toml": toml, "Cargo.lock": "version = 4\n" + root + "".join(crates)}


def wheel(name, version, kind="whl", text=None):
    end = "-py3-none-any.whl" if kind == "whl" else ".tar.gz"
    url = f"https://files.pythonhosted.org/packages/aa/bb/cc/{text or name + '-' + version}{end}"
    return f'{{ url = "{url}", hash = "sha256:{sha("sha256", name, version).hexdigest()}" }}'


PYPI = '{ registry = "https://pypi.org/simple" }'


def dist(name, version, source=PYPI, files=None, deps=(), more=""):
    files = [wheel(name, version)] if files is None else files
    out = f'[[package]]\nname = "{name}"\nversion = "{version}"\nsource = {source}\n'
    out += "dependencies = [" + ", ".join(f'{{ name = "{d}" }}' for d in deps) + "]\n"
    return out + (f"wheels = [{', '.join(files)}]\n" if files else "") + more


def uv(*dists, wants=("p",), deps=("p",), more=""):
    root = dist("demo", "0.1.0", '{ virtual = "." }', [], deps)
    toml = f'[project]\nname = "demo"\nversion = "0.1.0"\ndependencies = {json.dumps(list(wants))}\n{more}'
    return {"pyproject.toml": toml, "uv.lock": "version = 1\n" + root + "".join(dists)}


def edit(files, path, change):
    """files with one JSON file changed in place by change(data)."""
    data = json.loads(files[path])
    change(data)
    return {**files, path: json.dumps(data)}


# --- running the script ------------------------------------------------------------------------


def line(fix="1.5.0", package="p", manifest="package-lock.json", n=1, ghsa=G, severity="high"):
    fixed = f"fixed in {fix}" if fix else "no fix yet"
    return f"#{n} {severity} {package} ({manifest}) {ghsa}, {fixed}, 12 days, https://example.test/{n}\n"


def advisory(*ranges, package="p", eco="npm", ghsa=G):
    """ranges are (range, first patched version) pairs."""
    vulnerable = [
        {"package": {"ecosystem": eco, "name": package}, "vulnerable_version_range": r, "first_patched_version": f}
        for r, f in ranges
    ]
    return {"ghsa_id": ghsa, "vulnerabilities": vulnerable}


class Result:
    def __init__(self, done):
        self.rc, self.out, self.err = done.returncode, done.stdout, done.stderr
        try:
            self.json = json.loads(done.stdout)
        except ValueError:
            self.json = {"alerts": []}
        self.alerts = self.json["alerts"]
        self.status = " ".join(a["status"] for a in self.alerts)
        self.reason = self.alerts[0]["reason"] if self.alerts else None

    def notes(self):
        return " ".join(r["note"] for a in self.alerts for r in a["resolved"])


class Case(unittest.TestCase):
    maxDiff = None

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.repos = 0

    def git(self, repo, *args):
        done = subprocess.run(["git", "-C", str(repo), *args], env=GIT, capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout.strip()

    def repo(self, *commits):
        """A repository with one commit per files dict; a file absent from a dict is deleted."""
        self.repos += 1
        repo = self.tmp / f"repo{self.repos}"
        for part in ("objects", "refs/heads", "refs/tags"):  # what git init would make, without the wait
            (repo / ".git" / part).mkdir(parents=True)
        (repo / ".git/HEAD").write_text("ref: refs/heads/main\n")
        (repo / ".git/config").write_text("[core]\n\trepositoryFormatVersion = 0\n\tbare = false\n")
        stream = b""
        for files in commits:
            stream += b"commit refs/heads/main\ncommitter t <t@example.test> 1700000000 +0000\ndata 1\nc\ndeleteall\n"
            for path, text in files.items():
                mode = b"120000" if isinstance(text, Path) else b"100644"
                data = text if isinstance(text, bytes) else str(text).encode()
                stream += b"M %s inline %s\ndata %d\n%s\n" % (mode, json.dumps(path, ensure_ascii=False).encode(), len(data), data)
        command = ["git", "-C", str(repo), "-c", "fastimport.unpackLimit=99999", "fast-import", "--quiet"]
        subprocess.run(command, input=stream, env=GIT, check=True)
        return repo

    def commit(self, repo, files):
        for old in self.git(repo, "ls-files").splitlines():
            (repo / old).unlink()
        for path, text in files.items():
            (repo / path).parent.mkdir(parents=True, exist_ok=True)
            if isinstance(text, Path):
                (repo / path).symlink_to(text)
            else:
                (repo / path).write_bytes(text if isinstance(text, bytes) else text.encode())
        self.git(repo, "add", "-A")
        self.git(repo, "commit", "-q", "--allow-empty", "-m", "c")

    def run_script(self, *args, stdin="", cwd=None):
        command = [sys.executable, str(SCRIPT), *map(str, args)]
        stdin = stdin if isinstance(stdin, bytes) else stdin.encode()
        done = subprocess.run(command, input=stdin, capture_output=True, cwd=cwd)
        done.stdout, done.stderr = done.stdout.decode(), done.stderr.decode()
        return Result(done)

    def judge(self, repo, alerts=None, ranges=(("< 1.5.0", "1.5.0"),), args=(), flags=("--json",)):
        """ranges: (range, fix) pairs for p, a list of advisories, or None to leave --ranges out."""
        if isinstance(repo, dict):
            repo = self.repo(repo)
        if alerts is None:
            files = self.git(repo, "ls-tree", "--name-only", "HEAD").splitlines()
            alerts = line(manifest=next((f for f in ECO if f in files), "package-lock.json"))
        lockfile = next((f for f in ECO if f in alerts), "package-lock.json")
        if ranges is not None:
            data = ranges if isinstance(ranges, list) else [advisory(*ranges, eco=ECO[lockfile])]
            (self.tmp / "ranges.json").write_text(json.dumps(data))
            args = ("--ranges", self.tmp / "ranges.json", *args)
        return self.run_script("--checkout", repo, *flags, *args, stdin=alerts)

    def check_many(self, manifest, cases):
        """cases: (label, want, files, stated fix, (range, fix) pairs). One commit holds them all, a folder each."""
        files, alerts, ranges = {}, "", []
        for n, (_, _, case, fix, pairs) in enumerate(cases, 1):
            files |= {f"case{n}/{path}": text for path, text in case.items()}
            alerts += line(fix, manifest=f"case{n}/{manifest}", n=n, ghsa=f"GHSA-case-{n:04}")
            if pairs is not None:
                ranges.append(advisory(*pairs, eco=ECO[manifest], ghsa=f"GHSA-case-{n:04}"))
        got = self.judge(self.repo(files), alerts, ranges or None)
        self.assertEqual(len(got.alerts), len(cases), got.err)
        for (label, want, *_), alert in zip(cases, got.alerts):
            with self.subTest(label):
                self.assertEqual(alert["status"], want, alert)
        return got

    def check(self, want, repo, *args, why=None, **kwargs):
        """want is the statuses in order. The exit code must always follow from them."""
        got = self.judge(repo, *args, **kwargs)
        self.assertEqual(got.status, want, got.out + got.err)
        statuses = set(want.split())
        rc = 1 if "still_vulnerable" in statuses else 2 if "cannot_tell" in statuses else 0
        self.assertEqual(got.rc, rc)
        if why:
            self.assertIn(why, f"{got.reason} {got.notes()}")
        return got


VITE = (
    (">= 6.2.0, < 6.2.6", "6.2.6"), (">= 6.1.0, < 6.1.5", "6.1.5"), (">= 6.0.0, < 6.0.15", "6.0.15"),
    (">= 5.0.0, < 5.4.18", "5.4.18"), ("< 4.5.13", "4.5.13"),
)  # fmt: skip


class Ranges(Case):
    def test_every_release_line_is_judged_by_its_own_range(self):
        cases = [
            ("6.2.0", "6.0.15", "still_vulnerable"),
            ("6.2.0", "5.4.18", "still_vulnerable"),
            ("6.1.4", "6.0.15", "still_vulnerable"),
            ("5.4.17", "6.0.15", "still_vulnerable"),
            ("4.5.12", "6.0.15", "still_vulnerable"),
            ("6.2.6", "6.0.15", "fixed"),
            ("6.0.15", "6.0.15", "fixed"),
            ("5.4.18", "6.0.15", "fixed"),
            ("4.5.13", "6.0.15", "fixed"),
            ("7.0.0", "6.0.15", "fixed"),
        ]
        self.check_many("package-lock.json", [((v, fix), want, one(v), fix, VITE) for v, fix, want in cases])
        for version, fix, want in cases[:2] + cases[-1:]:
            self.check(want, one(version), line(fix), VITE)

    def test_range_operators(self):
        cases = [
            ("= 1.2.3", "1.2.3", True), ("= 1.2.3", "1.2.4", False),
            ("<= 1.2.3", "1.2.3", True), ("<= 1.2.3", "1.2.4", False),
            ("< 1.2.3", "1.2.2", True), ("< 1.2.3", "1.2.3", False),
            ("> 1.2.3", "1.2.4", True), ("> 1.2.3", "1.2.3", False), ("> 0", "9.0.0", True), ("> 0", "0.0.1", True),
            (">= 1.2.3", "1.2.3", True), (">= 1.2.3", "1.2.2", False), (">= 1.2.3, <= 1.4.0", "1.5.0", False),
            ("< 1.10.0", "1.9.0", True), ("<= 0.65", "0.65.2", True), ("<= 0.65", "0.66.0", False),
            ("= 0.65", "0.65.2", True), ("= 0.65", "0.66.0", False), ("< 2", "1.9.9", True), ("< 2", "2.0.0", False),
            (">= 2.0.0-rc.2, < 2.0.0-rc.10", "2.0.0-rc.9", True), ("< 2.0.0-rc.2", "2.0.0-rc.10", False),
            ("< 2.0.0", "2.0.0-rc.1", True), ("< 2.0.0-rc.1", "2.0.0-beta.3", True), ("< 2.0.0-rc.1", "2.0.0-1", True),
            ("< 2.0.0-rc.1", "2.0.0-rc", True), ("< 2.0.0-rc.1", "2.0.0", False),
            ("<= 1.2.3-rc.1", "1.2.3", False), ("= 1.2.3-rc.1", "1.2.3", False), ("= 1.2.3-rc.1", "1.2.3-rc.1", True),
        ]  # fmt: skip
        self.check_many("package-lock.json", [
            ((text, v), "still_vulnerable" if inside else "fixed", one(v), None, ((text, None),)) for text, v, inside in cases
        ])  # fmt: skip

    def test_prerelease_of_a_vulnerable_version_is_not_cleared_by_sorting_below_the_range(self):
        ranges = ((">= 2.0.0, < 2.1.0", "2.1.0"),)
        self.check("cannot_tell", one("2.0.0-rc.1"), line("2.1.0"), ranges, why="pre- or post-release")

    def test_pypi_order(self):
        cases = [
            ("< 1.10", "1.9", "still_vulnerable"), ("< 1.10", "1.10.0", "fixed"), ("<= 1.10.0", "1.10", "still_vulnerable"),
            ("< 1.0", "1.0rc1", "still_vulnerable"), ("< 1.0rc1", "1.0b2", "still_vulnerable"),
            ("< 1.0a1", "1.0.dev3", "still_vulnerable"), ("< 1.0rc2", "1.0rc1.dev1", "still_vulnerable"),
            ("< 1.0rc2", "1.0c3", "fixed"), ("<= 1.0.post1", "1.0.post2", "cannot_tell"),
            ("< 1.0.post2", "1.0.post1", "still_vulnerable"), ("< 1.0.post2", "1.0-1", "still_vulnerable"),
            ("< 1.0.dev5", "1.0.dev4", "still_vulnerable"), ("< 1.0.dev4", "1.0.dev5", "fixed"),
            ("<= 2.5.1", "2.5.1+cu121", "still_vulnerable"), ("<= 2.5.1", "2.5.1.post1", "cannot_tell"),
            (">= 2.0", "2.0rc1", "cannot_tell"), ("< 1!0.5", "9.0", "still_vulnerable"), ("< 2.0", "1!0.5", "fixed"),
            ("< 1.0rc10", "1.0rc9", "still_vulnerable"), ("< 1.0rc1", "1.0rc", "still_vulnerable"),
            ("< 1.0", "1.0.post1.dev2", "fixed"), ("< 1.0.post2", "1.0-3", "cannot_tell"),
            ("< 1.0.post1", "1.0.post", "still_vulnerable"), ("< 1.0.dev1", "1.0.dev", "still_vulnerable"),
            ("= 1.1.0", "1.1", "still_vulnerable"), (">= 3.0.0.647rc0, < 3.0.0.1407rc0", "3.0.0.700", "still_vulnerable"),
        ]  # fmt: skip
        self.check_many("uv.lock", [((t, v), want, uv(dist("p", v)), None, ((t, None),)) for t, v, want in cases])

    def test_without_ranges_nothing_present_is_fixed(self):
        cases = [
            ("1.5.3", "1.5.2", "cannot_tell"), ("1.5.2", "1.5.2", "cannot_tell"), ("6.2.0", "6.0.15", "cannot_tell"),
            ("1.5.1", "1.5.2", "still_vulnerable"), ("1.4.9", "1.5.2", "cannot_tell"), ("1.5.1", None, "cannot_tell"),
            ("0.5.1", "1.5.2", "cannot_tell"),
        ]  # fmt: skip
        self.check_many("package-lock.json", [((v, fix), want, one(v), fix, None) for v, fix, want in cases])
        cases = [("2.0", "2.0.1", "still_vulnerable"), ("1.9", "2.0.1", "cannot_tell"), ("1.0", "1!1.0.1", "cannot_tell")]
        self.check_many("uv.lock", [((v, fix), want, uv(dist("p", v)), fix, None) for v, fix, want in cases])

    def test_ranges_that_do_not_fit_the_alert_settle_nothing(self):
        good = ("< 1.5.0", "1.5.0")
        cases = {
            "another advisory": [advisory(good, ghsa="GHSA-zzzz-zzzz-zzzz")],
            "another package": [advisory(good, package="q")],
            "another ecosystem": [advisory(good, eco="pip")],
            "an unknown ecosystem": [advisory(good, eco="composer")],
            "a fix the file lacks": [advisory(("< 1.4.0", "1.4.0"))],
            "no fix at all": [advisory(("< 1.4.0", None))],
            "a broken range": [advisory(good, ("before 3", None))],
            "a wild range": [advisory(good, ("< x", None))],
            "too many parts": [advisory(good, ("< 1.2.3.4", None))],
            "an empty range": [advisory(good, ("", None))],
            "a null range": [advisory(good, (None, None))],
        }
        for name, ranges in cases.items():
            with self.subTest(name):
                self.check("cannot_tell", one("1.6.0"), None, ranges)
                self.check("cannot_tell", npm({}), None, ranges)
        self.check("cannot_tell", one("1.6.0"), line("soon"))
        self.check("cannot_tell", one("1.6.0"), line("soon"), None, why="not a semantic version")
        self.check("cannot_tell", uv(dist("p", "2.0")), None, (("< 1.5.0", "1.5.0"), ("under 3", None)))

    def test_both_spellings_of_first_patched_version(self):
        self.check("fixed", one("1.6.0"), None, (("< 1.5.0", {"identifier": "1.5.0"}),))

    def test_a_range_without_a_fix_does_not_hide_the_stated_one(self):
        self.check("fixed", one("1.6.0"), None, (("= 9.0.0", None), ("< 1.5.0", "1.5.0")))

    def test_the_same_advisory_listed_twice_adds_up(self):
        ranges = [advisory(("< 1.5.0", "1.5.0")), advisory((">= 2.0.0, < 2.5.0", "2.5.0"))]
        self.check("still_vulnerable", one("2.1.0"), None, ranges)

    def test_unusable_ranges_file_is_a_usage_error(self):
        repo = self.repo(one("1.6.0"))
        for text in ["", "{", "[]", "{}", '{"message": "Not Found"}', "[1]", '[{"ghsa_id": "x"}]', "\ud800", None]:
            with self.subTest(text):
                path = self.tmp / "bad.json"
                path.unlink(missing_ok=True)
                if text is not None:
                    path.write_bytes(text.encode("utf-8", "surrogatepass"))
                got = self.run_script("--checkout", repo, "--ranges", path, stdin=line())
                self.assertEqual((got.rc, got.out), (64, ""))
                self.assertIn("cannot use the ranges", got.err)

    def test_vulnerable_to_an_advisory_no_line_names(self):
        ranges = [
            advisory(("< 1.5.0", "1.5.0")),
            advisory(("< 1.7.0", "1.7.0"), ghsa="GHSA-dddd-dddd-dddd"),
            advisory(("< 1.6.0", "1.6.0"), ghsa="GHSA-eeee-eeee-eeee"),
            advisory(("garbage", "1.6.0"), ghsa="GHSA-dddd-eeee-eeee"),
            advisory(("< 1!9", "9"), ghsa="GHSA-gggg-gggg-gggg", eco="pip"),
        ]
        got = self.check("fixed", one("1.6.0"), None, ranges)
        want = {"manifest": "package-lock.json", "package": "p", "ghsa": "GHSA-dddd-dddd-dddd", "versions": ["1.6.0"]}
        self.assertEqual(got.json["unnamed_vulnerable"], [want])
        self.assertEqual(self.check("still_vulnerable", one("1.4.0"), None, ranges[:1]).json["unnamed_vulnerable"], [])
        self.assertIn("ALSO VULNERABLE   p (package-lock.json) GHSA-dddd-dddd-dddd: 1.6.0",
                      self.judge(one("1.6.0"), None, ranges, flags=()).out)  # fmt: skip
        both = line() + line(manifest="gone/package-lock.json", ghsa="GHSA-dddd-dddd-dddd")
        got = self.check("fixed cannot_tell", one("1.6.0"), both, ranges)
        self.assertEqual(got.json["unnamed_vulnerable"], [want])


class Npm(Case):
    def test_every_copy_counts(self):
        deps = {"dependencies": {"p": "*", "a": "*", "@s/b": "*"}}
        files = npm({"p": "1.6.0", "a": "1.0.0", "a>p": "1.4.0", "@s/b": "1.0.0", "@s/b>p": "1.3.0"}, deps)
        got = self.check("still_vulnerable", files)
        bad = {r["version"]: r["where"] for r in got.alerts[0]["resolved"] if r["verdict"] == "vulnerable"}
        want = {"1.3.0": ["node_modules/@s/b/node_modules/p"], "1.4.0": ["node_modules/a/node_modules/p"]}
        self.assertEqual(bad, want)
        self.assertEqual(got.reason, "vulnerable: 1.3.0, 1.4.0")

    def test_scoped_name(self):
        ranges = [advisory(("< 1.5.0", "1.5.0"), package="@s/p")]
        self.check("fixed", one("1.5.0", name="@s/p"), line(package="@s/p"), ranges)
        self.check("still_vulnerable", one("1.4.0", name="@s/p"), line(package="@s/p"), ranges)

    def test_alias_is_judged_as_the_package_it_installs(self):
        for spec, version, want in [("npm:p@1.4.0", "1.4.0", "still_vulnerable"), ("npm:p@^1.5.0", "1.6.0", "fixed"),
                                    ("npm:p", "1.6.0", "fixed")]:  # fmt: skip
            entry = npm_entry("p", version, name="p")
            self.check(want, npm({"old": entry}, {"dependencies": {"old": spec}}))
        scoped = npm({"old": npm_entry("@s/p", "1.6.0", name="@s/p")}, {"dependencies": {"old": "npm:@s/p@^1.5.0"}})
        self.check("fixed", scoped, line(package="@s/p"), [advisory(("< 1.5.0", "1.5.0"), package="@s/p")])

    def test_stale_download_behind_an_edited_version(self):
        def entry(**changes):
            return npm({"p": {**npm_entry("p", "1.4.0"), **changes}}, {"dependencies": {"p": "*"}})

        new = npm_entry("p", "1.6.0")
        got = self.check("still_vulnerable", entry(version="1.6.0"))
        self.assertIn("its download is p 1.4.0", got.notes())
        # The download name is right and the hash is not: npm takes a cached tarball by its hash alone.
        self.check("fixed", entry(version="1.6.0", resolved=new["resolved"]))  # nothing recorded to compare with
        stale = entry(version="1.6.0", resolved=new["resolved"])
        self.check("cannot_tell", self.repo(one("1.4.0"), stale), why="recorded for 1.4.0")
        self.check("cannot_tell", self.repo(one("1.4.0"), stale, stale, {**stale, "x": "1"}), why="recorded for 1.4.0")
        self.check("fixed", self.repo(one("1.4.0"), one("1.6.0")))
        old_lock = {"lockfileVersion": 1, "dependencies": {"q": {"version": "npm:p@1.4.0", "integrity": sri("p", "1.4.0")}}}
        before = {**one("1.4.0"), "package-lock.json": json.dumps(old_lock)}
        self.check("cannot_tell", self.repo(before, stale), why="recorded for 1.4.0")
        self.check("fixed", self.repo({"package-lock.json": "junk"}, {"package-lock.json": b"\xff"}, one("1.6.0")))

    def test_stale_hash_from_a_merged_side_branch(self):
        new = npm_entry("p", "1.6.0")
        stale = npm({"p": {**new, "integrity": sri("p", "1.4.0")}}, {"dependencies": {"p": "*"}})
        repo = self.repo(one("1.0.0"))
        self.git(repo, "reset", "-q", "--hard")
        self.git(repo, "checkout", "-q", "-b", "side")
        self.commit(repo, one("1.4.0"))
        self.commit(repo, stale)
        self.git(repo, "checkout", "-q", "main")
        self.commit(repo, stale)
        self.git(repo, "merge", "-q", "-s", "ours", "-m", "m", "side")
        self.check("cannot_tell", repo, why="recorded for 1.4.0")

    def test_copies_whose_content_the_lockfile_does_not_show(self):
        good = npm_entry("p", "1.6.0")
        digest = good["integrity"]
        respelled = digest[:-3] + chr(ord(digest[-3]) + 1) + "=="
        self.assertEqual(base64.b64decode(respelled[7:]), base64.b64decode(digest[7:]))
        cases = {
            "file: tarball": {**good, "resolved": "file:vendor/p-1.6.0.tgz"},
            "git": {"version": "1.6.0", "resolved": "git+ssh://git@example.test/p.git#abc"},
            "git protocol": {"version": "1.6.0", "resolved": "git://example.test/p.git#abc"},
            "other registry": {**good, "resolved": "https://example.test/p/-/p-1.6.0.tgz"},
            "extra query": {**good, "resolved": good["resolved"] + "?x=/p-1.4.0.tgz"},
            "encoded path": {**good, "resolved": "https://registry.npmjs.org/p/-/x%2f..%2fp-1.6.0.tgz"},
            "no source": {k: v for k, v in good.items() if k != "resolved"},
            "bundled": {"version": "1.6.0", "inBundle": True},
            "no hash": {k: v for k, v in good.items() if k != "integrity"},
            "two hashes": {**good, "integrity": f"{digest} {sri('p', '1.4.0')}"},
            "respelled hash": {**good, "integrity": respelled},
            "no version": {k: v for k, v in good.items() if k != "version"},
            "nothing at all": {},
            "another package": npm_entry("q", "1.6.0"),
            "odd version": {**good, "version": "latest"},
        }
        reasons = ["file: copy", "a git source", "a git source", "not the npm registry", "not the npm registry", "not the npm registry",
                   "no download is recorded", "bundled inside", "no single usable", "no single usable", "no single usable",
                   "its download is p 1.6.0", "records no version", "its download is q 1.6.0", "unusable version"]  # fmt: skip
        for (name, entry), why in zip(cases.items(), reasons, strict=True):
            with self.subTest(name):
                files = npm({"a": "1.0.0", "a>p": entry, "p": "1.7.0"}, {"dependencies": {"a": "*", "p": "*"}})
                got = self.check("cannot_tell", files, why=why)
                self.assertEqual([r["verdict"] for r in got.alerts[0]["resolved"] if r["version"] == "1.7.0"], ["fixed"])
        for name in ("file: tarball", "git", "git protocol"):  # a vendored or git copy may carry a patch
            with self.subTest(name + ", old"):
                old = json.loads(json.dumps(cases[name]).replace("1.6.0", "1.4.0"))
                self.check("cannot_tell", npm({"p": old}, {"dependencies": {"p": "file:or-git"}}))
        for name in ("no source", "bundled", "no hash", "other registry"):
            with self.subTest(name + ", old"):
                old = json.loads(json.dumps(cases[name]).replace("1.6.0", "1.4.0"))
                self.check("still_vulnerable", npm({"p": old}, {"dependencies": {"p": "*"}}))

    def test_old_local_copies_beside_a_fixed_one(self):
        deps = {"dependencies": {"p": "*", "a": "file:packages/a"}}
        member = {"name": "a", "version": "1.0.0"}
        vendored = {"name": "p", "version": "1.4.0"}
        link = {"resolved": "packages/a", "link": True}
        files = npm({"p": "1.6.0", "a": link, "packages/a": member, "packages/a/vendor/p": vendored}, deps)
        files |= {"packages/a/package.json": json.dumps(member), "packages/a/vendor/p/package.json": json.dumps(vendored)}
        got = self.check("cannot_tell", files, why="a linked, workspace or file: copy")
        self.assertEqual(got.reason, "cannot judge: 1.4.0")
        linked = npm({"p": {"resolved": "packages/x", "link": True}, "packages/x": member}, {"dependencies": {"p": "file:packages/x"}})
        linked["packages/x/package.json"] = json.dumps(member)
        self.check("cannot_tell", linked)
        dangling = npm({"a": {"resolved": "packages/x", "link": True}}, {"dependencies": {"a": "file:packages/x"}})
        self.check("cannot_tell", dangling, why="links to a folder that has no entry")

    def test_entry_that_lies_about_its_name(self):
        renamed = npm({"p": {**npm_entry("p", "1.4.0"), "name": "x"}}, {"dependencies": {"p": "*"}})
        self.check("still_vulnerable", renamed)
        swapped = npm({"p": npm_entry("x", "1.4.0", name="x")}, {"dependencies": {"p": "*"}})
        self.check("cannot_tell", swapped, why="the project needs p *, but node_modules/p is x 1.4.0")
        no_source = npm({"p": {"name": "x", "version": "1.4.0"}}, {"dependencies": {"p": "*"}})
        self.check("still_vulnerable", no_source)

    def test_gone(self):
        got = self.check("gone", one("1.0.0", name="q"))
        self.assertEqual(got.reason, "p is not in package-lock.json, and nothing there asks for it")
        self.check("gone", one("1.0.0", name="q"), ranges=None)
        self.check("gone", npm({}, {"name": "p", "version": "1.4.0"}))  # the project itself shares the name
        self.check("gone", one("1.0.0", name="q"), line(None), None)

    def test_missing_while_something_still_asks_for_it(self):
        manifest = {"dependencies": {"p": "*"}}
        whole = one("1.4.0")

        def cut(change):
            return edit(whole, "package-lock.json", lambda d: change(d["packages"]))

        self.check("cannot_tell", cut(lambda p: p.pop("node_modules/p")), why="the project needs p, which has no entry")
        self.check("cannot_tell", cut(lambda p: p.update({"": {}, "node_modules/p": {"link": True}})))
        bare = edit(cut(lambda p: p.pop("node_modules/p")), "package-lock.json", lambda d: d["packages"].update({"": {}}))
        self.check("cannot_tell", bare, why="does not match the dependencies in package.json")
        for field in ("dependencies", "devDependencies"):
            self.check("cannot_tell", npm({"a": npm_entry("a", "1.0.0", dependencies={"p": "*"})}, {field: {"a": "*"}}),
                       why="node_modules/a needs p, which has no entry")  # fmt: skip
            self.check("cannot_tell", npm({}, {field: {"p": "*"}}), why="needs p")
        # The parent cut along with it: what the parent would bring back is unknown.
        self.check("cannot_tell", npm({}, {"dependencies": {"a": "*"}}), why="needs a")
        self.check("cannot_tell", npm({}, manifest), ranges=None)

    def test_edges_that_do_not_ask_for_it(self):
        def depends(**entry):
            return npm({"a": npm_entry("a", "1.0.0", **entry)}, {"dependencies": {"a": "*"}})

        # npm ci refuses a lockfile without an optional entry, and npm install puts the entry back.
        self.check("cannot_tell", depends(optionalDependencies={"p": "*"}), why="node_modules/a needs p")
        self.check("cannot_tell", depends(optionalDependencies={"old": "npm:p@^1"}), why="node_modules/a needs old")
        self.check("gone", depends(optionalDependencies={"q": "*"}))
        self.check("gone", depends(dependencies={"q": "*"}, optionalDependencies={"q": "*"}))
        self.check("cannot_tell", npm({}, {"optionalDependencies": {"q": "*"}}), why="the project needs q")
        self.check("gone", depends(devDependencies={"p": "*"}))
        self.check("gone", depends(peerDependencies={"p": "*"}, peerDependenciesMeta={"p": {"optional": True}}))
        self.check("gone", depends(peerDependencies={"q": "*"}))
        required = depends(peerDependencies={"p": "*"})
        self.check("cannot_tell", required, why="required peer")
        self.check("gone", {**required, ".npmrc": "legacy-peer-deps=true\n"})
        self.check("cannot_tell", {**required, ".npmrc": "legacy-peer-deps=false\n"})
        sub = {f"sub/{k}": v for k, v in required.items()}
        at = line(manifest="sub/package-lock.json")
        self.check("gone", {**sub, "sub/.npmrc": "legacy-peer-deps = true"}, at)
        self.check("cannot_tell", {**sub, ".npmrc": "legacy-peer-deps=true"}, at)
        met = npm({"a": npm_entry("a", "1.0.0", peerDependencies={"p": "*"}), "p": "1.6.0"}, {"dependencies": {"a": "*"}})
        self.check("fixed", met)
        both = npm({"p": "1.6.0"}, {"dependencies": {"p": "1.0.0"}, "optionalDependencies": {"p": "*"}})
        self.check("fixed", edit(both, "package-lock.json", lambda d: d["packages"][""].pop("dependencies")))

    def test_bundled_copy_the_lockfile_leaves_out(self):
        parent = npm_entry("a", "1.0.0", dependencies={"p": "*"}, bundleDependencies=["p"])
        files = npm({"a": parent}, {"dependencies": {"a": "*"}})
        self.check("cannot_tell", files, why="bundles a copy of p that the lockfile does not list")
        beside = npm({"a": parent, "b": "1.0.0", "b>p": "1.6.0"}, {"dependencies": {"a": "*", "b": "*"}})
        self.check("cannot_tell", beside, why="bundles a copy")
        other = line(package="q")
        self.check("gone", files, other, [advisory(("< 1.5.0", "1.5.0"), package="q")])
        root = npm({}, {"dependencies": {"p": "*"}, "bundleDependencies": ["p"]})
        self.check("cannot_tell", root, why="the project needs p, which has no entry")

    def test_nested_copy_cut_from_under_its_parent(self):
        cases = [
            ("^1.2.3", "1.9.0", True), ("^1.2.3", "2.0.0", False), ("^1.2.3", "1.2.2", False), ("^1.2.3", "2.0.0-rc.1", False),
            ("^0.2.3", "0.2.9", True), ("^0.2.3", "0.3.0", False), ("^0.0.3", "0.0.4", False), ("^0.0.3", "0.0.3", True),
            ("^0", "0.9.0", True), ("^0.0", "0.0.9", True), ("^0.0", "0.1.0", False), ("^1", "1.9.0", True), ("^ 1.2", "1.3.0", True),
            ("~1.2.3", "1.2.9", True), ("~1.2.3", "1.3.0", False), ("~1", "1.9.0", True), ("~1", "2.0.0", False), ("~>1.2", "1.2.5", True),
            ("1.2.3", "1.2.3", True), ("1.2.3", "1.2.4", False), ("=1.2.3", "1.2.3", True), ("v1.2.3", "1.2.3", True), ("1.2.3+b", "1.2.3", True),
            ("1.2", "1.2.9", True), ("1.2", "1.3.0", False), ("1.x", "1.9.0", True), ("1.x", "2.0.0", False), ("1.2.*", "1.3.0", False),
            ("*", "3.0.0", True), ("", "3.0.0", True), ("x", "3.0.0", True), ("latest", "3.0.0", True),
            (">=1.2.3 <2", "1.9.0", True), (">=1.2.3 <2", "2.0.0", False), (">= 1.2.3", "1.2.3", True), (">1.2.3", "1.2.3", False),
            ("1.2.3 - 1.4.0", "1.4.0", True), ("1.2.3 - 1.4.0", "1.4.1", False), ("1.2.3 - 1.4", "1.4.9", True), ("1.2.3 - 1.4.0", "1.2.2", False),
            ("^1.0.0 || ^3.0.0", "3.1.0", True), ("^1.0.0 || ^3.0.0", "1.1.0", True), ("^1.0.0 || ^3.0.0", "2.0.0", False),
            ("2.0.0-rc.1", "2.0.0-rc.1", True), ("git+https://example.test/p.git", "1.0.0", False), ("someone/p", "1.0.0", False),
            (">=1 junk!", "1.9.0", False), ("npm:q@1.0.0", "1.0.0", False),
        ]  # fmt: skip

        def depends(spec, version):
            deps = {"dependencies": {"a": "*", "p": "*"}}
            return npm({"a": npm_entry("a", "1.0.0", dependencies={"p": spec}), "p": version}, deps)

        never = (("< 0.0.1", None),)
        self.check_many("package-lock.json", [
            ((spec, v), "fixed" if ok else "cannot_tell", depends(spec, v), None, never) for spec, v, ok in cases
        ])  # fmt: skip
        git = npm({"p": {"version": "1.0.0", "resolved": "git+ssh://example.test/p.git#a"}, "q": "1.6.0"},
                  {"dependencies": {"p": "git+ssh://example.test/p.git", "q": "*"}})  # fmt: skip
        self.check("fixed", git, line(package="q"), [advisory(("< 1.5.0", "1.5.0"), package="q")])

    def test_resolution_walks_up_through_node_modules(self):
        parent = npm_entry("b", "1.0.0", dependencies={"p": "1.4.0"})
        files = npm({"a": npm_entry("a", "1.0.0", dependencies={"b": "*"}), "a>b": parent, "a>p": "1.4.0", "p": "1.6.0"},
                    {"dependencies": {"a": "*", "p": "*"}})  # fmt: skip
        self.check("still_vulnerable", files)
        cut = edit(files, "package-lock.json", lambda d: d["packages"].pop("node_modules/a/node_modules/p"))
        self.check("cannot_tell", cut, why="node_modules/a/node_modules/b needs p 1.4.0, but node_modules/p is p 1.6.0")

    def test_overrides(self):
        def forced(overrides, spec="1.4.0"):
            manifest = {"dependencies": {"a": "*"}, "overrides": overrides}
            return npm({"a": npm_entry("a", "1.0.0", dependencies={"p": spec}), "p": "1.6.0"}, manifest)

        for overrides in ({"p": "^1.5.0"}, {"a": {"p": "1.6.0"}}, {"p@1.4.0": "1.6.0"}, {"p": {".": "1.6.0"}}, {"p": "$p"},
                          {"p": "npm:p@1.6.0"}, {"a": {"p": {".": "1.6.0"}}}):  # fmt: skip
            with self.subTest(overrides):
                self.check("fixed", forced(overrides))
        self.check("cannot_tell", forced({"q": "1.6.0"}))
        self.check("cannot_tell", forced({"a": {"p": "1.4.0"}}))
        self.check("fixed", forced({"a": {"p": "1.4.0"}}, "*"))  # nested, so the plain spec may still apply
        self.check("fixed", forced({"a": {"p": {".": "1.4.0"}}}, "*"))
        self.check("fixed", forced({"p@^1": "1.4.0"}, "*"))
        self.check("fixed", forced({"p@^1": {".": "1.4.0"}}, "*"))
        self.check("cannot_tell", forced({"p": "1.4.0"}, "*"), why="needs p *")  # npm would put 1.4.0 back
        self.check("cannot_tell", forced({"p": {".": "1.4.0"}}, "*"))

    def test_manifests_and_workspaces(self):
        member = {"name": "a", "version": "1.0.0", "dependencies": {"p": "*"}, "devDependencies": {"q": "*"}}
        root = {"workspaces": ["packages/*"]}
        link = {"resolved": "packages/a", "link": True}

        def workspace(entry=member, manifest=root, packages=None, **files):
            packages = {"a": link, "packages/a": entry, "p": "1.6.0", "q": "1.0.0"} if packages is None else packages
            out = npm(packages, manifest)
            return {**out, "packages/a/package.json": json.dumps(member), **files}

        self.check("fixed", workspace(**{"packages/docs/readme.md": "x"}))
        nested = {"a": link, "packages/a": member, "packages/a/node_modules/p": npm_entry("p", "1.4.0"), "p": "1.6.0", "q": "1.0.0"}
        got = self.check("still_vulnerable", workspace(packages=nested))
        self.assertEqual(got.reason, "vulnerable: 1.4.0")
        nested["packages/a/node_modules/p"] = npm_entry("p", "1.7.0")
        self.check("fixed", workspace(packages=nested))
        inside = {f"w/{k}": v for k, v in workspace(packages={}).items()}
        self.check("cannot_tell", inside, line(manifest="w/package-lock.json"), why="workspace member packages/a has no entry")
        self.check("fixed", workspace(manifest={"workspaces": {"packages": ["packages/**"]}}))
        self.check("cannot_tell", workspace({"name": "a", "version": "1.0.0"}), why="does not match")
        self.check("cannot_tell", workspace(packages={}), why="workspace member packages/a has no entry")
        self.check("cannot_tell", workspace(packages={}, manifest={"workspaces": {"packages": ["packages/*"]}}))
        self.check("gone", workspace(packages={}, manifest={"workspaces": ["packages/*", "!packages/a"]}))
        self.check("gone", workspace(packages={}, manifest={"workspaces": ["other/*", "package?"]}))
        self.check("cannot_tell", workspace(packages={}, manifest={"workspaces": ["./packages/?"]}))
        vendored = {"packages/a/node_modules/z/package.json": "{}"}
        self.check("fixed", workspace(manifest={"workspaces": ["packages/**"]}, **vendored))
        missing = workspace()
        del missing["packages/a/package.json"]
        self.check("cannot_tell", missing, why="could not be checked against its manifests")
        for field in ("devDependencies", "optionalDependencies", "peerDependencies"):
            drift = edit(one("1.6.0"), "package.json", lambda d, f=field: d.update({f: {"z": "*"}}))
            self.check("cannot_tell", drift, why=f"does not match the {field} in package.json")
        no_manifest = one("1.6.0")
        del no_manifest["package.json"]
        self.check("cannot_tell", no_manifest, why="package.json is not in the commit")
        outside = npm({"a": {"resolved": "../a", "link": True}, "p": "1.6.0"}, {"dependencies": {"a": "file:../a", "p": "*"}})
        outside = edit(outside, "package-lock.json", lambda d: d["packages"].update({"../a": {"version": "1.0.0"}}))
        self.check("fixed", outside)

    def test_version_2_halves_must_agree(self):
        def halves(version, **more):
            files = npm({"p": "1.6.0"}, {"dependencies": {"p": "*"}}, 2)
            return edit(files, "package-lock.json", lambda d: d.update(dependencies={"p": {"version": version, **more}}))

        self.check("fixed", halves("1.6.0"))
        self.check("fixed", halves("npm:p@1.6.0"))
        self.check("cannot_tell", halves("1.4.0"), why="maps disagree about node_modules/p")
        self.check("cannot_tell", halves("npm:p@1.4.0"))
        git = edit(halves("1.6.0"), "package-lock.json", lambda d: d["packages"]["node_modules/p"].update(
            resolved="git+ssh://example.test/p.git#a"))  # fmt: skip
        git = edit(git, "package-lock.json", lambda d: d["dependencies"]["p"].update(version="git+ssh://example.test/p.git#a"))
        self.check("gone", git, line(package="q"), [advisory(("< 1.5.0", "1.5.0"), package="q")])
        nested = {"dependencies": {"p": {"version": "1.4.0"}}}
        self.check("cannot_tell", halves("1.6.0", **nested), why="node_modules/p/node_modules/p")


class Cargo(Case):
    def test_versions_and_names(self):
        both = cargo(crate("p", "1.4.0"), crate("p", "2.0.0"), deps=["p 1.4.0", "p 2.0.0"])
        self.check("still_vulnerable", both)
        self.check("fixed", cargo(crate("p", "1.6.0")))
        sparse = cargo(crate("p", "1.6.0"))
        sparse["Cargo.lock"] = sparse["Cargo.lock"].replace(CRATES, "sparse+https://index.crates.io/")
        self.check("fixed", sparse)
        name = cargo(crate("My_p", "1.4.0"), manifest='My_p = "1"', deps=["My_p"])
        self.check("still_vulnerable", name, line(package="my-p", manifest="Cargo.lock"),
                   [advisory(("< 1.5.0", "1.5.0"), package="my_p", eco="rust")])  # fmt: skip

    def test_copies_whose_content_the_lockfile_does_not_show(self):
        for name, p in {
            "path": crate("p", "1.4.0", None),
            "git": crate("p", "1.6.0", "git+https://example.test/p#abc"),
            "old git": crate("p", "1.4.0", "git+https://example.test/p#abc"),
            "other registry": crate("p", "1.6.0", "registry+https://example.test/index"),
            "no checksum": crate("p", "1.6.0", checksum=""),
            "odd checksum": crate("p", "1.6.0", checksum="abc"),
        }.items():
            with self.subTest(name):
                got = self.check("cannot_tell", cargo(p, crate("p", "1.7.0"), deps=["p 1.7.0"]), why="cannot judge: ")
                self.assertEqual([r["verdict"] for r in got.alerts[0]["resolved"] if r["version"] == "1.7.0"], ["fixed"])

    def test_stale_checksum(self):
        stale = cargo(crate("p", "1.6.0", checksum=sha("sha256", "p", "1.4.0").hexdigest()))
        self.check("cannot_tell", self.repo(cargo(crate("p", "1.4.0")), stale), why="recorded for 1.4.0")

    def test_gone_and_missing(self):
        clean = cargo(manifest="", deps=())
        self.check("gone", clean)
        self.check("cannot_tell", cargo(), why="demo needs p, which has no entry")
        self.check("cannot_tell", cargo(deps=()), why="demo asks for p in its Cargo.toml, but not in the lockfile")
        self.check("cannot_tell", cargo(crate("p", "1.6.0"), deps=["p", "p 1.4.0"]), why="needs p 1.4.0")
        self.check("cannot_tell", {**clean, "Cargo.lock": "version = 4\n"}, why="it lists no packages")
        self.check("cannot_tell", {**clean, "Cargo.lock": "version = 4\n" + crate("q", "1.0.0")}, why="demo has no entry")
        self.check("cannot_tell", {"Cargo.lock": clean["Cargo.lock"]}, why="Cargo.toml is not in the commit")

    def test_every_dependency_table_counts(self):
        for table in ("dev-dependencies", "build-dependencies", "target.'cfg(unix)'.dependencies"):
            with self.subTest(table):
                self.check("cannot_tell", cargo(manifest=f'[{table}]\np = "1"', deps=()), why="asks for p")
        self.check("cannot_tell", cargo(manifest='x = { package = "p", version = "1" }', deps=()), why="asks for p")

    def test_manifest_requirement(self):
        cases = [
            ("1.4", "1.6.0", True), ("=1.4.0", "1.6.0", False), ("1.7", "1.6.0", False), ("~1.5", "1.6.0", False),
            (">=1.2, <1.6", "1.6.0", False), (">=1.2, <2", "1.6.0", True), ("1.*", "1.6.0", True), ("1.*", "2.0.0", False), ("1.5.*", "1.6.0", False),
            ("0.5.1", "0.6.0", False),
        ]  # fmt: skip
        for form in ('p = "{}"', 'p = {{ version = "{}" }}'):
            got = self.check_many("Cargo.lock", [
                (spec, "fixed" if ok else "cannot_tell", cargo(crate("p", v), manifest=form.format(spec)), None, (("< 0.0.1", None),))
                for spec, v, ok in cases
            ])  # fmt: skip
            self.assertEqual([not a["reason"] or "which no entry meets" in a["reason"] for a in got.alerts], [True] * len(cases))
        two = cargo(crate("p", "1.4.0"), crate("p", "2.0.0"), manifest='p = "1"', deps=["p 2.0.0"])
        self.check("cannot_tell", two, ranges=(("< 1.0.0", "1.5.0"),), why="p 1, which no entry meets")
        path = cargo(crate("p", "1.4.0", None), manifest='p = { path = "p", version = "9" }')
        path["p/Cargo.toml"] = '[package]\nname = "p"\n'
        self.check("cannot_tell", path, why="a path or workspace crate")

    def test_workspace(self):
        root = '[workspace]\nmembers = ["crates/*"]\nexclude = ["crates/skip"]\n[workspace.dependencies]\n{deps}\n'
        member = '[package]\nname = "m"\n[dependencies]\np = { workspace = true }\n'

        def workspace(lock, deps='p = "1"', **files):
            base = {"Cargo.toml": root.format(deps=deps), "crates/m/Cargo.toml": member, "Cargo.lock": lock}
            return {**base, "crates/skip/Cargo.toml": '[package]\nname = "skip"\n', **files}

        good = crate("m", "0.1.0", None, ["p"]) + crate("p", "1.6.0")
        self.check("fixed", workspace(good))
        self.check("cannot_tell", workspace(good, 'p = "=1.4.0"'), why="m asks for p =1.4.0")
        self.check("cannot_tell", workspace(crate("m", "0.1.0", None)), why="m asks for p in its Cargo.toml")
        self.check("cannot_tell", workspace(crate("q", "1.0.0")), why="workspace crate m has no entry")
        # A path dependency is a member without being listed; one outside the workspace is not.
        shared = 'p = "1"\nn = { path = "lib/n" }'
        uses = {"crates/m/Cargo.toml": member + "n = { workspace = true }\n", "lib/n/Cargo.toml": '[package]\nname = "n"\n[dependencies]\np = "=1.4.0"\n'}
        lock = crate("m", "0.1.0", None, ["p", "n"]) + crate("n", "0.1.0", None, ["p"]) + crate("p", "1.6.0")
        self.check("cannot_tell", workspace(lock, shared, **uses), why="n asks for p =1.4.0")
        # Crates may point at each other, a registry crate may share a member's name, and an excluded one is left alone.
        uses["lib/n/Cargo.toml"] = '[package]\nname = "n"\n[dependencies]\np = "1"\n[dev-dependencies]\nm = { path = "../../crates/m" }\n'
        uses["crates/m/Cargo.toml"] += 'skip = { path = "../skip" }\n'
        uses["crates/skip/Cargo.toml"] = '[package]\nname = "skip"\n[dependencies]\nz = "1"\n'
        lock = crate("m", "9.0.0") + crate("n", "0.1.0", None, ["p", "m 0.1.0"]) + crate("skip", "0.1.0", None)
        lock += crate("m", "0.1.0", None, ["p", "n", "skip"]) + crate("p", "1.6.0")
        self.check("fixed", workspace(lock, shared, **uses))
        outside = {f"w/{k}": v for k, v in cargo(crate("p", "1.6.0"), crate("z", "0.1.0", None), manifest='p = "1"\nz = { path = "../z" }', deps=["p", "z"]).items()}
        self.check("fixed", outside, line(manifest="w/Cargo.lock"), [advisory(("< 1.5.0", "1.5.0"), eco="rust")])


class Uv(Case):
    def test_names_and_versions(self):
        ranges = [advisory(("< 1.5.0", "1.5.0"), package="Some_Lib", eco="pip")]
        files = uv(dist("some-lib", "1.4.0", files=[wheel("Some.Lib", "1.4.0", "sdist")]), wants=["SOME.lib"], deps=["some-lib"])
        self.check("still_vulnerable", files, line(package="some.lib", manifest="uv.lock"), ranges)
        fixed = uv(dist("some-lib", "1.6.0", files=[wheel("Some_Lib", "1.6.0")]), wants=["SOME.lib"], deps=["some-lib"])
        self.check("fixed", fixed, line(package="some.lib", manifest="uv.lock"), ranges)
        self.check("fixed", uv(dist("p", "1.6", files=[wheel("p", "1.6.0", "sdist")])))

    def test_copies_whose_content_the_lockfile_does_not_show(self):
        good = wheel("p", "1.6.0")
        for name, p in {
            "no version": dist("p", "1.6.0").replace('version = "1.6.0"\n', ""),
            "edited version": dist("p", "1.6.0", files=[wheel("p", "1.4.0")]),
            "one old file": dist("p", "1.6.0", files=[good, wheel("p", "1.4.0", "sdist")]),
            "another package": dist("p", "1.6.0", files=[wheel("q", "1.6.0")]),
            "odd file name": dist("p", "1.6.0", files=[wheel("p", "1.6.0", text="p")]),
            "odd version": dist("p", "1.6.0", files=[wheel("p", "1.6.0", text="p-new")]),
            "other host": dist("p", "1.6.0", files=[good.replace("files.pythonhosted.org", "example.test")]),
            "no hash": dist("p", "1.6.0", files=[good.replace("sha256:", "")]),
            "no files": dist("p", "1.6.0", files=[]),
            "other registry": dist("p", "1.6.0", '{ registry = "https://example.test/simple" }'),
            "old git": dist("p", "1.4.0", '{ git = "https://example.test/p?rev=1" }', []),
            "git": dist("p", "1.6.0", '{ git = "https://example.test/p?rev=1" }', []),
            "path": dist("p", "1.4.0", '{ path = "p-1.4.0.whl" }', []),
            "url": dist("p", "1.6.0", '{ url = "https://example.test/p.whl" }', []),
        }.items():
            with self.subTest(name):
                got = self.check("cannot_tell", uv(p, dist("p", "1.7.0")), why="cannot judge: ")
                self.assertEqual([r["verdict"] for r in got.alerts[0]["resolved"] if r["version"] == "1.7.0"], ["fixed"])
        old = dist("p", "1.4.0", files=[good])
        self.check("still_vulnerable", uv(old))
        sdist = dist("p", "1.6.0", files=[], more=f"sdist = {wheel('p', '1.4.0', 'sdist')}\n")
        self.check("cannot_tell", uv(sdist), why="a download is p-1.4.0.tar.gz")

    def test_stale_hash(self):
        old = sha("sha256", "p", "1.4.0").hexdigest()
        for kind in ("wheels", "sdist"):
            before = dist("p", "1.4.0", files=[], more=f"sdist = {wheel('p', '1.4.0', 'sdist')}\n")
            file = wheel("p", "1.6.0", "sdist").replace(sha("sha256", "p", "1.6.0").hexdigest(), old)
            after = dist("p", "1.6.0", files=[], more=f"{kind} = {file if kind == 'sdist' else '[' + file + ']'}\n")
            self.check("cannot_tell", self.repo(uv(before), uv(after)), why="recorded for 1.4.0")

    def test_gone_and_missing(self):
        self.check("gone", uv(wants=[], deps=[]))
        self.check("cannot_tell", uv(), why="demo needs p, which has no entry")
        self.check("cannot_tell", uv(deps=[]), why="demo asks for p, which has no entry")
        self.check("cannot_tell", uv(wants=["p ; python_version < '3'"], deps=[]), why="under a marker")
        self.check("gone", uv(wants=["q ; python_version < '3'"], deps=[]))
        for field in ("optional-dependencies", "dev-dependencies"):
            lock = uv(dist("q", "1", more=f'[package.{field}]\nx = [{{ name = "p" }}]\n'), wants=["q"], deps=["q"])
            self.check("cannot_tell", lock, why="q needs p")
        fork = dist("q", "1", more='[package.optional-dependencies]\nx = [{ name = "p", version = "1.4.0" }]\n')
        self.check("cannot_tell", uv(dist("p", "1.6.0"), fork), why="q needs p")
        for more in ('[project.optional-dependencies]\nx = ["p"]', '[dependency-groups]\nx = ["p", { include-group = "y" }]\ny = []',
                     '[tool.uv]\ndev-dependencies = ["p"]'):  # fmt: skip
            self.check("cannot_tell", uv(wants=[], deps=[], more=more), why="asks for p")
        self.check("cannot_tell", {**uv(), "uv.lock": "version = 1\n"}, why="it lists no packages")
        nobody = uv(wants=[], deps=[])
        self.check("cannot_tell", {**nobody, "uv.lock": "version = 1\n" + dist("q", "1")}, why="project demo has no entry")
        self.check("cannot_tell", {"uv.lock": nobody["uv.lock"]}, why="pyproject.toml is not in the commit")
        dynamic = {**nobody, "pyproject.toml": '[project]\nname = "demo"\ndynamic = ["dependencies"]\n'}
        self.check("cannot_tell", dynamic, why="computes its dependencies")
        self.check("gone", {**nobody, "pyproject.toml": '[project]\nname = "demo"\ndynamic = ["version"]\n'})
        self.check("gone", {**nobody, "pyproject.toml": "[tool.other]\nx = 1\n"})

    def test_manifest_requirement(self):
        cases = [
            ("==1.4.0", "1.6.0", False), ("==1.6", "1.6.0", True), ("===1.6.0", "1.6.0", True), (">=1.5,<2", "1.6.0", True),
            (">=1.5,<1.6", "1.6.0", False), ("<=1.5", "1.6.0", False), (">1.6", "1.6.0", False), (">=1.4.*", "1.6.0", False), ("(>=1.5)", "1.6.0", True),
            ("==1.4.*", "1.6.0", False), ("==1.6.*", "1.6.0", True), ("==1.*", "1.6.0", True), ("==2.0.*", "2", True),
            ("!=1.6.*", "1.6.0", False), ("!=1.5.*", "1.6.0", True), ("!=1.6.0", "1.6.0", False), ("!=1.5", "1.6.0", True),
            ("~=1.4", "1.6.0", True), ("~=1.4.0", "1.6.0", False), ("~=1.7", "1.6.0", False), ("~=1.6.0rc1", "1.6.0", True),
            ("==1!1.*", "1.6.0", False), ("~1.6", "1.6.0", False), ("[x]>=1.5", "1.6.0", True),
            (">=1.5 ; python_version > '3'", "1.6.0", True), ("==1.4.0 ; python_version > '3'", "1.6.0", False),
        ]  # fmt: skip
        self.check_many("uv.lock", [
            (spec, "fixed" if ok else "cannot_tell", uv(dist("p", v), wants=[f"p{spec}"]), None, (("< 0.1", None),))
            for spec, v, ok in cases
        ])  # fmt: skip
        forced = '[tool.uv]\noverride-dependencies = ["P>=1.5"]\n'
        self.check("fixed", uv(dist("p", "1.6.0"), wants=["p==1.4.0"], more=forced))
        self.check("cannot_tell", uv(dist("p", "1.6.0"), wants=["!"]), why="cannot be read")
        url = uv(dist("p", "1.6.0"), dist("q", "1.0", '{ url = "https://example.test/q.whl" }', []), wants=["p", "q @ https://example.test/q.whl"])
        self.check("fixed", url)
        vendored = uv(dist("p", "1.6.0"), dist("q", "1.0", '{ path = "q.whl" }', []), wants=["p", "q>=2"])
        self.check("fixed", vendored)  # tool.uv.sources points q somewhere the specifier does not reach

    def test_workspace_members(self):
        more = '[tool.uv.workspace]\nmembers = ["libs/*"]\nexclude = ["libs/skip"]\n'
        files = uv(wants=[], deps=[], more=more) | {"libs/a/pyproject.toml": '[project]\nname = "a"\ndependencies = ["p"]\n'}
        files["libs/skip/pyproject.toml"] = '[project]\nname = "skip"\n'
        self.check("cannot_tell", files, why="project a has no entry")
        files["uv.lock"] += dist("a", "0.1.0", '{ editable = "libs/a" }', [])
        self.check("cannot_tell", files, why="a asks for p, which has no entry")
        edge = '[package.optional-dependencies]\nx = [{ name = "p", version = "1.6.0" }]\n'
        files["uv.lock"] += dist("p", "1.6.0") + dist("q", "1.0", more=edge)
        files["libs/a/pyproject.toml"] += '[dependency-groups]\ndev = [{ include-group = "x" }]\nx = []\n'
        self.check("fixed", files)


class TheCommit(Case):
    def test_only_the_commit_counts(self):
        repo = self.repo(one("1.4.0"))
        self.git(repo, "reset", "-q", "--hard")
        for path, text in one("1.6.0").items():
            (repo / path).write_text(text)
        self.check("still_vulnerable", repo)
        self.git(repo, "add", "-A")
        self.check("still_vulnerable", repo)
        self.git(repo, "commit", "-q", "-m", "fix")
        got = self.check("fixed", repo)
        self.assertEqual(got.json["commit"], self.git(repo, "rev-parse", "HEAD"))
        self.check("still_vulnerable", repo, args=("--commit", "HEAD~1"))
        (repo / "package-lock.json").unlink()
        self.check("fixed", repo)

    def test_lockfiles_that_are_not_in_force_or_not_files(self):
        shrunk = one("1.6.0")
        shrunk["npm-shrinkwrap.json"] = one("1.4.0")["package-lock.json"]
        self.check("cannot_tell", shrunk, line(), why="npm ignores package-lock.json")
        self.check("still_vulnerable", shrunk, line(manifest="npm-shrinkwrap.json"))
        sub = {f"sub/{k}": v for k, v in shrunk.items()}
        self.check("cannot_tell", sub, line(manifest="sub/package-lock.json"), why="npm ignores")
        self.check("fixed", {**one("1.6.0"), "sub/npm-shrinkwrap.json": "{}"}, line())
        linked = {"package.json": one("1.6.0")["package.json"], "real.json": one("1.6.0")["package-lock.json"]}
        self.check("cannot_tell", {**linked, "package-lock.json": Path("real.json")}, why="a symlink or submodule")
        for manifest in ("../package-lock.json", "/package-lock.json", "./package-lock.json", "no/package-lock.json"):
            self.check("cannot_tell", one("1.6.0"), line(manifest=manifest), why="is not in the commit")
        self.check("cannot_tell", {"yarn.lock": ""}, line(manifest="yarn.lock"), why="unsupported lockfile type 'yarn.lock'")

    def test_executable_lockfile_is_still_a_file(self):
        repo = self.repo(one("1.6.0"))
        self.git(repo, "reset", "-q", "--hard")
        self.git(repo, "update-index", "--chmod=+x", "package-lock.json")
        self.git(repo, "commit", "-q", "-m", "x")
        self.check("fixed", repo)

    def test_nothing_the_repository_configures_runs(self):
        repo = self.repo(one("1.4.0"), {**one("1.6.0"), ".gitattributes": "* filter=trap diff=trap merge=trap\n"})
        self.git(repo, "reset", "-q", "--hard")
        ran = self.tmp / "ran"
        trap = self.tmp / "trap"
        trap.write_text(f"#!/bin/sh\necho x >>'{ran}'\nexit 1\n")
        trap.chmod(0o755)
        for key in (
            "core.fsmonitor", "core.pager", "core.editor", "core.sshCommand", "core.askPass", "core.gitProxy", "core.alternateRefsCommand",
            "pager.cat-file", "pager.rev-list", "pager.ls-tree", "pager.rev-parse", "diff.external", "diff.trap.textconv", "diff.trap.command",
            "filter.trap.clean", "filter.trap.smudge", "filter.trap.process", "gpg.program", "credential.helper", "interactive.diffFilter",
            "uploadpack.packObjectsHook", "alias.cat-file", "alias.rev-parse", "alias.ls-tree", "alias.rev-list", "sequence.editor",
        ):  # fmt: skip
            self.git(repo, "config", key, ("!" if key.startswith("alias") else "") + str(trap))
        self.git(repo, "config", "log.showSignature", "true")
        hooks = self.tmp / "hooks"
        hooks.mkdir()
        for hook in ("post-index-change", "fsmonitor-watchman", "reference-transaction", "post-checkout", "pre-auto-gc"):
            (hooks / hook).symlink_to(trap)
        self.git(repo, "config", "core.hooksPath", str(hooks))
        (repo / "package-lock.json").write_text("{}")
        index = (repo / ".git/index").read_bytes()
        self.check("fixed", repo, args=("--base", "HEAD~1"))
        self.assertFalse(ran.exists())
        self.assertEqual((repo / ".git/index").read_bytes(), index)
        # The trap does go off for a command that reads the index.
        subprocess.run(["git", "-C", str(repo), "status"], env=GIT, capture_output=True)
        self.assertTrue(ran.exists())

    def test_missing_objects_are_not_fetched(self):
        repo = self.repo(one("1.6.0"))
        ran = self.tmp / "ran"
        blob = self.git(repo, "rev-parse", "HEAD:package-lock.json")
        (repo / ".git/objects" / blob[:2] / blob[2:]).unlink()
        for key, value in {"remote.o.url": "ssh://example.test/x", "remote.o.promisor": "true", "core.repositoryFormatVersion": "1",
                           "extensions.partialClone": "o", "core.sshCommand": f"touch '{ran}'; false"}.items():  # fmt: skip
            self.git(repo, "config", key, value)
        got = self.judge(repo)
        self.assertEqual((got.rc, got.out, ran.exists()), (64, "", False))
        self.assertIn("git cat-file failed", got.err)

    def test_objects_cannot_be_swapped(self):
        repo = self.repo(one("1.4.0"), one("1.6.0"))
        old, new = (self.git(repo, "rev-parse", f"{c}:package-lock.json") for c in ("HEAD~1", "HEAD"))
        self.git(repo, "replace", old, new)
        self.check("still_vulnerable", repo, args=("--commit", "HEAD~1"))

    def test_grafts_cannot_hide_history(self):
        stale = npm({"p": {**npm_entry("p", "1.6.0"), "integrity": sri("p", "1.4.0")}}, {"dependencies": {"p": "*"}})
        repo = self.repo(one("1.4.0"), stale)
        (repo / ".git/info").mkdir(exist_ok=True)
        (repo / ".git/info/grafts").write_text(self.git(repo, "rev-parse", "HEAD") + "\n")
        self.check("cannot_tell", repo, why="recorded for 1.4.0")

    def test_the_environment_and_a_parent_repository_cannot_redirect_it(self):
        fixed, old = self.repo(one("1.6.0")), self.repo(one("1.4.0"))
        os.environ["GIT_DIR"] = str(fixed / ".git")
        self.addCleanup(os.environ.pop, "GIT_DIR", None)
        self.check("still_vulnerable", old)
        os.environ.pop("GIT_DIR")
        inside = fixed / "not-a-repository"
        inside.mkdir()
        got = self.run_script("--checkout", inside, stdin=line())
        self.assertEqual((got.rc, got.out), (64, ""))

    def test_bare_repository_and_odd_paths(self):
        repo = self.repo({f"d[1] é/{k}": v for k, v in one("1.6.0").items()})
        bare = self.tmp / "bare.git"
        self.git(repo, "clone", "-q", "--bare", ".", str(bare))
        got = self.run_script("--checkout", bare, "--json", stdin=line(manifest="d[1] é/package-lock.json"))
        self.assertIn("pass --ranges", got.notes())

    def test_unusable_refs(self):
        repo = self.repo(one("1.6.0"))
        self.git(repo, "tag", "blob", "HEAD:package.json")
        for flag in ("--commit", "--base"):
            for ref in ("no-such-ref", "blob", "--all", ""):
                with self.subTest(flag=flag, ref=ref):
                    got = self.run_script("--checkout", repo, f"{flag}={ref}", stdin=line())
                    self.assertEqual((got.rc, got.out), (64, ""))


class Input(Case):
    def test_lines_that_are_not_dependency_alerts(self):
        for text in [
            "this line is not an alert", line(severity="fixed"), line(severity="High"), line(severity="moderate"), line(ghsa="CVE-1"),
            line() .replace("12 days", "١ days"), "x" + line(), line().strip() + " and more", "... and 12 more",
            "[2026-11-09T13:42:31Z] almanac run-1:0#1", "[anything] almanac run-1:0", "[2026-11-09T13:42:31Z] almanac run-1:0 x",
        ]:  # fmt: skip
            with self.subTest(text):
                got = self.check("cannot_tell", one("1.6.0"), text + "\n", why="not an alert line this script understands")
                self.assertEqual(got.alerts[0]["line"], text.strip())
        secret = "#9 secret some token kind, 3 days, https://example.test/9\n"
        self.check("cannot_tell fixed", one("1.6.0"), secret + line(), why="secret-scanning")

    def test_severities_the_workflow_writes(self):
        text = "".join(line(severity=s) for s in ("critical", "high", "medium", "low", "unknown"))
        self.check("fixed fixed fixed fixed fixed", one("1.6.0"), text)

    def test_fence_header_and_blank_lines_are_skipped(self):
        text = f"```text\n[2026-11-09T13:42:31.5Z] almanac run-12:0\n\n  {line()}\n```\n"
        self.check("fixed", one("1.6.0"), text)

    def test_nothing_to_check_is_not_a_pass(self):
        for text in ("", "```\n```\n"):
            got = self.judge(one("1.6.0"), text)
            self.assertEqual((got.rc, got.status), (2, ""))
            self.assertIn("nothing was checked", got.json["notes"][0])

    def test_vulnerable_wins_over_cannot_tell(self):
        self.check("cannot_tell still_vulnerable fixed", self.repo({**one("1.4.0"), **{f"s/{k}": v for k, v in one("1.6.0").items()}}),
                   "junk\n" + line() + line(manifest="s/package-lock.json"))  # fmt: skip

    def test_malformed_lockfiles(self):
        manifest = one("1.6.0")["package.json"]
        good = npm_entry("p", "1.6.0")
        for text in [
            b"", b"{ nope", b"[]", b"null", b"\xff\xfe", b"{}", b'{"lockfileVersion": 3}', b"[" * 200000,
            *(json.dumps({"lockfileVersion": v, "packages": {"": {}}}) for v in (None, 1, 4, "3")),
            *(json.dumps({"lockfileVersion": 3, "packages": p}) for p in (
                None, [], 5, {}, {"": None}, {"node_modules/p": good},
                *({"": {"dependencies": {"p": "*"}}, "node_modules/p": e} for e in (
                    None, 5, [], {**good, "version": 1}, {**good, "name": ["p"]}, {**good, "resolved": 5}, {**good, "integrity": {}},
                    {**good, "dependencies": []}, {**good, "dependencies": {"q": 1}}, {**good, "peerDependenciesMeta": {"q": 1}, "peerDependencies": {"q": "*"}},
                )),
            )),
        ]:  # fmt: skip
            with self.subTest(text[:150]):
                self.check("cannot_tell", {"package.json": manifest, "package-lock.json": text})
        for name, bad in [(n, b) for n in ("Cargo.lock", "uv.lock") for b in (
            "not = [toml", "", "version = 1", "package = 5", "package = []", "package = [1]", '[[package]]\nversion = "1"', "[package]\nname = 'p'",
            "[[package]]\nname = 'p'\nversion = 1", "[[package]]\nname = 'p'\nsource = 5", "[[package]]\nname = 'p'\ndependencies = 5",
            "[[package]]\nname = 'p'\ndependencies = [5]",
        )]:  # fmt: skip
            with self.subTest(name=name, text=bad):
                self.check("cannot_tell", {**cargo(), **uv(), name: bad}, line(manifest=name))
        for path, text in (("package.json", "["), ("package.json", "[]"), ("package.json", '{"workspaces": 5}'), ("package.json", '{"overrides": []}')):
            self.check("cannot_tell", {**npm({}), path: text})

    def test_lockfile_versions_it_does_not_know(self):
        for version in (1, 4, None, "3"):
            files = edit(one("1.6.0"), "package-lock.json", lambda d, v=version: d.update(lockfileVersion=v))
            self.check("cannot_tell", files, why="is not one this can judge")

    def test_usage_errors(self):
        repo = self.repo(one("1.6.0"))
        (self.tmp / "latin").write_bytes(b"\xff")
        for args in (["--checkout", repo, self.tmp / "missing"], ["--checkout", repo, self.tmp / "latin"], ["--checkout", self.tmp / "no"],
                     ["--checkout", self.tmp], [], ["--checkout", repo, "--base", "--json"], ["--checkout", repo, "--nope"]):  # fmt: skip
            with self.subTest(args):
                got = self.run_script(*args, stdin=line())
                self.assertEqual((got.rc, got.out), (64, ""))
                self.assertTrue(got.err.startswith("check-alert-fixes: "), got.err)
        self.assertEqual(self.run_script("--checkout", repo, stdin=b"\xff").rc, 64)

    def test_a_bug_is_not_a_verdict(self):
        broken = self.tmp / "check-alert-fixes"
        broken.write_text(SCRIPT.read_text().replace("def exit_code(alerts):", "def exit_code(alerts):\n    1 / 0"))
        done = subprocess.run([sys.executable, str(broken), "--checkout", str(self.repo(one("1.6.0")))], input=b"", capture_output=True)
        self.assertEqual((done.returncode, done.stdout), (70, b""))
        self.assertIn(b"internal error, nothing was judged", done.stderr)


class Movement(Case):
    def moved(self, before, after, alerts=None):
        repo = self.repo(before, after)
        got = self.judge(repo, alerts, args=("--base", "HEAD~1"))
        plain = self.judge(repo, alerts)
        self.assertEqual((got.rc, got.status), (plain.rc, plain.status))
        rows = {(m["manifest"], m["package"], m["named"]): (m["before"], m["after"]) for m in got.json["movement"]}
        return rows, " ".join(got.json["notes"])

    def test_versions_additions_and_removals(self):
        deps = {"dependencies": {"p": "*"}}
        rows, notes = self.moved(npm({"p": "1.4.0", "by": "4.0.0", "same": "1.0.0", "out": "1.0.0"}, deps),
                                 npm({"p": "1.6.0", "by": "4.1.0", "same": "1.0.0", "in": "0.3.0"}, deps))  # fmt: skip
        at = "package-lock.json"
        self.assertEqual(rows, {(at, "p", True): (["1.4.0"], ["1.6.0"]), (at, "by", False): (["4.0.0"], ["4.1.0"]),
                                (at, "out", False): (["1.0.0"], []), (at, "in", False): ([], ["0.3.0"])})  # fmt: skip
        self.assertEqual(notes, "")

    def test_source_hash_and_copies(self):
        deps = {"dependencies": {"p": "*", "q": "*"}}
        good = npm_entry("q", "1.0.0")
        before = npm({"p": "1.6.0", "q": good}, deps)
        key = ("package-lock.json", "q", False)
        rows, _ = self.moved(before, npm({"p": "1.6.0", "q": {**good, "resolved": "https://example.test/q.tgz"}}, deps))
        self.assertIn("1.0.0 from https://registry.npmjs.org/q/-/q-1.0.0.tgz", rows[key][0][0])
        self.assertIn("1.0.0 from https://example.test/q.tgz", rows[key][1][0])
        rows, _ = self.moved(before, npm({"p": "1.6.0", "q": {**good, "integrity": "sha512-AAAA"}}, deps))
        self.assertIn("sha512-AAAA", rows[key][1][0])
        rows, _ = self.moved(before, npm({"p": "1.6.0", "q": good, "p>q": good, "new": {"version": "1.0.0", "resolved": "file:x.tgz"}}, deps))
        self.assertEqual(rows[key], (["1.0.0"], ["1.0.0 (2 copies)"]))
        self.assertEqual(rows["package-lock.json", "new", False], ([], ["1.0.0"]))
        rows, _ = self.moved(cargo(crate("p", "1.6.0")), cargo(crate("p", "1.6.0", checksum="a" * 64)))
        self.assertIn("a" * 20, rows["Cargo.lock", "p", True][1][0])

    def test_lockfiles_no_alert_names(self):
        base = {**one("1.6.0"), "yarn.lock": "1", "old/uv.lock": "1", "s/package-lock.json": one("1.0.0")["package-lock.json"]}
        after = {**one("1.6.0"), "yarn.lock": "2", "new/Cargo.lock": "x", "new/go.sum": "x", "s/package-lock.json": one("1.1.0")["package-lock.json"]}
        same = {"pnpm-lock.yaml": "1"}
        rows, notes = self.moved({**base, **same, "readme": "1"}, {**after, **same, "readme": "2"})
        self.assertNotIn("pnpm", notes)
        self.assertEqual(rows, {("s/package-lock.json", "p", True): (["1.0.0"], ["1.1.0"])})
        for want in ("yarn.lock changed since the base, and this script cannot read it", "old/uv.lock was removed", "new/Cargo.lock was added",
                     "new/go.sum was added"):  # fmt: skip
            self.assertIn(want, notes)

    def test_unreadable_base_does_not_change_the_verdict(self):
        rows, notes = self.moved({**one("1.6.0"), "package-lock.json": "{"}, one("1.6.0"))
        self.assertEqual(rows, {})
        self.assertIn("could not be compared", notes)

    def test_base_that_is_the_commit(self):
        got = self.judge(self.repo(one("1.6.0")), args=("--base", "HEAD"))
        self.assertIn("--base is the judged commit itself", got.json["notes"][0])
        self.assertEqual((got.rc, got.json["base"]), (0, got.json["commit"]))


class Human(Case):
    def test_text_output(self):
        deps = {"dependencies": {"p": "*", "q": "*"}}
        repo = self.repo(npm({"p": "1.4.0", "q": "1.0.0"}, deps), npm({"p": "1.6.0", "q": "1.1.0"}, deps))
        got = self.judge(repo, line() + "junk\n", flags=(), args=("--base", "HEAD~1"))
        self.assertEqual(got.rc, 2)
        sha1, base = self.git(repo, "rev-parse", "HEAD"), self.git(repo, "rev-parse", "HEAD~1")
        self.assertEqual(got.out.splitlines(), [
            f"check-alert-fixes: 2 alert lines, commit {sha1[:12]}, base {base[:12]}", "",
            f"FIXED             {line().strip()}", "                    resolved 1.6.0",
            "CANNOT TELL       junk", "                    not an alert line this script understands", "",
            "1 fixed, 0 still vulnerable, 0 gone, 1 cannot tell, 0 also vulnerable but not in the alerts (exit 2)", "",
            "packages an alert names that changed since the base: 1", "  p (package-lock.json): 1.4.0 -> 1.6.0", "",
            "other packages that changed since the base: 1", "  q (package-lock.json): 1.0.0 -> 1.1.0",
        ])  # fmt: skip
        bad = self.judge(repo, flags=(), args=("--commit", "HEAD~1")).out
        self.assertIn("\nSTILL VULNERABLE  #1", bad)
        self.assertIn("1.4.0 at node_modules/p is vulnerable: inside < 1.5.0", bad)
        self.assertIn("note: no alert line found", self.judge(repo, "", flags=()).out)

    def test_added_and_removed_packages(self):
        out = self.judge(self.repo(one("1.0.0", name="q"), one("1.6.0")), flags=(), args=("--base", "HEAD~1")).out
        self.assertIn("  p (package-lock.json): absent -> 1.6.0", out)
        self.assertIn("  q (package-lock.json): 1.0.0 -> absent", out)

    def test_output_does_not_depend_on_the_locale(self):
        os.environ["PYTHONIOENCODING"] = "ascii"
        self.addCleanup(os.environ.pop, "PYTHONIOENCODING", None)
        got = self.judge(one("1.6.0"), "caf\u00e9\n", flags=())
        self.assertEqual(got.rc, 2)
        self.assertIn("caf\u00e9", got.out)

    def test_alert_file_argument(self):
        (self.tmp / "alerts").write_text(line())
        self.check("fixed", one("1.6.0"), "", args=(self.tmp / "alerts",))

    def test_text_from_the_repository_cannot_draw_lines(self):
        files = npm({"p": {**npm_entry("p", "1.6.0"), "version": "1.6.0\nFIXED  #1\x1b[2K"}}, {"dependencies": {"p": "*"}})
        got = self.judge(files, flags=())
        self.assertNotIn("\nFIXED", got.out)
        self.assertNotIn("\x1b", got.out)


if __name__ == "__main__":
    unittest.main()
