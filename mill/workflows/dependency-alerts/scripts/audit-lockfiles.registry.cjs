// A registry for audit-lockfiles.ci.test.sh, so the real npm can install and audit with no network.
// node audit-lockfiles.registry.cjs PORTFILE DOWNFILE LOGFILE writes the port it listens on to PORTFILE, and
// each request's host, path and authorization to LOGFILE. While DOWNFILE exists it drops every download, the way a registry that can't be reached does, and still answers
// the audit, so the test reaches npm ci.
"use strict";
const crypto = require("node:crypto");
const fs = require("node:fs");
const http = require("node:http");
const zlib = require("node:zlib");

const [portfile, downfile, logfile] = process.argv.slice(2);

// name -> version -> the rest of its package.json, and files for other files in the tarball. mkdirp asks for
// ^1.2.5, so either minimist satisfies it. bundled carries its own minimist 1.2.5, aix-only runs on no machine
// the tests do, and peer only names minimist as a peer. aix-bundle 1 carries a fixed minimist and 2 a vulnerable
// one. tagged, built and bom write their package.json in ways npm reads as version 1.0.0. wrapped has its own
// shrinkwrap, and npm 10 installs what that says.
const PACKAGES = {
  mkdirp: { "0.5.5": { dependencies: { minimist: "^1.2.5" } } },
  minimist: { "1.2.5": {}, "1.2.6": {} },
  growl: { "1.9.2": {} },
  marsdb: { "0.6.11": {} },
  "node-serialize": { "0.0.4": {} },
  bundled: {
    "1.0.0": {
      dependencies: { minimist: "^1.2.5" }, bundleDependencies: ["minimist"],
      files: { "node_modules/minimist/package.json": { name: "minimist", version: "1.2.5" } },
    },
  },
  "aix-only": { "1.0.0": { os: ["aix"], engines: { node: "<1" }, dependencies: { minimist: "^1.2.5" } } },
  "has-optional": { "1.0.0": { optionalDependencies: { "aix-only": "1.0.0" } } },
  "aix-bundle": Object.fromEntries([["1.0.0", "1.2.6"], ["2.0.0", "1.2.5"]].map(([version, minimist]) => [version, {
    os: ["aix"], dependencies: { minimist: "^1.2.5" }, bundleDependencies: ["minimist"],
    files: { "node_modules/minimist/package.json": { name: "minimist", version: minimist } },
  }])),
  "aix-leaf": { "1.0.0": { os: ["aix"] } },
  wrapped: {
    "1.0.0": {
      optionalDependencies: { "aix-leaf": "1.0.0" }, _hasShrinkwrap: true,
      files: {
        "npm-shrinkwrap.json": {
          name: "wrapped", version: "1.0.0", lockfileVersion: 3, requires: true, packages: {
            "": { name: "wrapped", version: "1.0.0", optionalDependencies: { "aix-leaf": "1.0.0" } },
            "node_modules/aix-leaf": { version: "1.0.0", optional: true, os: ["aix"] },
          },
        },
      },
    },
  },
  tagged: { "1.0.0": { files: { "package.json": { name: "tagged", version: "v1.0.0" } } } },
  built: { "1.0.0": { files: { "package.json": { name: "built", version: "1.0.0+5" } } } },
  bom: { "1.0.0": { files: { "package.json": "\uFEFF" + JSON.stringify({ name: "bom", version: "1.0.0" }) } } },
  peer: { "1.0.0": { peerDependencies: { minimist: "^1.2.5" } } },
};
// name -> [advisory, vulnerable range]. The last three are the packages audit-lockfiles plants.
const ADVISORIES = {
  minimist: ["GHSA-xvch-5gv4-984h", "<1.2.6"],
  growl: ["GHSA-cana-ryyy-0001", "*"],
  marsdb: ["GHSA-cana-ryyy-0002", "*"],
  "node-serialize": ["GHSA-cana-ryyy-0003", "*"],
};

// tgz returns a gzipped tar of files, a map of path inside package/ to JSON or text.
function tgz(files) {
  return zlib.gzipSync(Buffer.concat([...Object.entries(files).flatMap(([name, json]) => entry(name, json)), Buffer.alloc(1024)]));
}

function entry(name, json) {
  const body = Buffer.from(typeof json === "string" ? json : JSON.stringify(json));
  const header = Buffer.alloc(512);
  const put = (text, at) => header.write(text, at, "latin1");
  put(`package/${name}`, 0);
  put("0000644\0", 100);
  put("0000000\0", 108);
  put("0000000\0", 116);
  put(body.length.toString(8).padStart(11, "0") + "\0", 124);
  put("00000000000\0", 136);
  put("        ", 148);
  put("0", 156);
  put("ustar\0" + "00", 257);
  let sum = 0;
  for (const byte of header) sum += byte;
  put(sum.toString(8).padStart(6, "0") + "\0 ", 148);
  const pad = Buffer.alloc((512 - (body.length % 512)) % 512);
  return [header, body, pad];
}

const tarballs = new Map();
for (const [name, versions] of Object.entries(PACKAGES)) {
  for (const [version, { files, ...rest }] of Object.entries(versions)) {
    tarballs.set(`/${name}/-/${name}-${version}.tgz`, tgz({ "package.json": { name, version, ...rest }, ...files }));
  }
}

function packument(name, origin) {
  const versions = {};
  for (const [version, { files, ...rest }] of Object.entries(PACKAGES[name])) {
    const file = `/${name}/-/${name}-${version}.tgz`;
    const data = tarballs.get(file);
    versions[version] = {
      name, version, ...rest,
      dist: {
        tarball: origin + file,
        integrity: "sha512-" + crypto.createHash("sha512").update(data).digest("base64"),
        shasum: crypto.createHash("sha1").update(data).digest("hex"),
      },
    };
  }
  return { name, versions, "dist-tags": { latest: Object.keys(versions).at(-1) } };
}

function bulk(asked) {
  const found = {};
  for (const name of Object.keys(asked).filter((name) => ADVISORIES[name])) {
    const [id, range] = ADVISORIES[name];
    found[name] = [{
      id: parseInt(id.replace(/\D/g, ""), 10), url: `https://github.com/advisories/${id}`, title: id,
      severity: "high", vulnerable_versions: range, cwe: [], cvss: { score: 0, vectorString: null },
    }];
  }
  return found;
}

const server = http.createServer((req, res) => {
  const send = (status, body, type = "application/json") => {
    res.writeHead(status, { "content-type": type });
    res.end(typeof body === "string" || Buffer.isBuffer(body) ? body : JSON.stringify(body));
  };
  const chunks = [];
  req.on("data", (chunk) => chunks.push(chunk));
  req.on("end", () => {
    const url = decodeURIComponent(new URL(req.url, "http://x").pathname);
    fs.appendFileSync(logfile, `${req.headers.host} ${url} ${req.headers.authorization ?? ""}\n`);
    if (req.method === "POST" && url === "/-/npm/v1/security/advisories/bulk") {
      let body = Buffer.concat(chunks);
      if (req.headers["content-encoding"] === "gzip") body = zlib.gunzipSync(body);
      return send(200, bulk(JSON.parse(body)));
    }
    if (tarballs.has(url) && fs.existsSync(downfile)) return req.socket.destroy();
    if (tarballs.has(url)) return send(200, tarballs.get(url), "application/octet-stream");
    const name = url.slice(1);
    if (PACKAGES[name]) return send(200, packument(name, `http://${req.headers.host}`));
    send(404, { error: "not found" });
  });
});
server.listen(0, "127.0.0.1", () => fs.writeFileSync(portfile, String(server.address().port)));
