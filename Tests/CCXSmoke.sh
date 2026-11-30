#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cat > "$work/main.swift" <<'SWIFT'
import Foundation
import CryptoKit

do {
    let archive = URL(fileURLWithPath: CommandLine.arguments[1])
    if CommandLine.arguments.count == 3 {
        let panel = try CCXPackage.loadPanel(archive)
        print(panel.fingerprint)
        if CommandLine.arguments[2] == "read-after-remove" {
            try FileManager.default.removeItem(at: archive)
        }
        if CommandLine.arguments[2] != "fingerprint" {
            guard let bytes = try panel.asset("assets/example.psd") else { exit(1) }
            print(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        }
        exit(0)
    }
    let report = try CCXPackage.inspect(archive)
    try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(report))
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
SWIFT
xcrun swiftc -swift-version 6 Sources/CCXPackage.swift "$work/main.swift" -o "$work/inspect"

python3 - "$work" "${1:-}" <<'PY'
import hashlib
import json
import pathlib
import stat
import struct
import subprocess
import sys
import warnings
import zipfile

root = pathlib.Path(sys.argv[1])
inspector = root / "inspect"
base = {
    "manifestVersion": 5,
    "id": "org.plugincraft.test",
    "name": "Example Plugin",
    "version": "1.2.3",
    "host": {"app": "PS", "minVersion": "24.4.0", "data": {"apiVersion": 2}},
    "entrypoints": [{"type": "panel", "id": "panel", "label": {"default": "Example"}}],
    "requiredPermissions": {"network": {"domains": ["https://example.invalid"]}},
}


def ccx(name, manifest=None, members=None, codec=zipfile.ZIP_DEFLATED):
    path = root / f"{name}.ccx"
    with zipfile.ZipFile(path, "w", codec) as archive:
        archive.writestr("manifest.json", json.dumps(base if manifest is None else manifest))
        if members is not None:
            for entry, content in members:
                archive.writestr(entry, content)
        else:
            archive.writestr("main.js", "// metadata fixture only")
    return path


def inspect(path, error=None):
    completed = subprocess.run([inspector, path], capture_output=True, text=True, timeout=5)
    if error is not None:
        assert completed.returncode == 1, completed
        assert error in completed.stderr, completed.stderr
        return
    assert completed.returncode == 0, completed.stderr
    return json.loads(completed.stdout)


report = inspect(ccx("deflated"))
assert report["manifestVersion"] == 5 and report["main"] == "main.js"
assert report["targetsPhotoshop"] and not report["isHybrid"]
assert report["hosts"] == [{"app": "PS", "minVersion": "24.4.0", "apiVersion": 2}]
assert report["entrypoints"] == [{"type": "panel", "id": "panel", "label": "Example"}]
assert report["requiredPermissions"] == base["requiredPermissions"]

# A binary-only change must isolate settings even though templates inflate lazily.
panel_manifest = dict(base, main="index.html")
main = [("index.html", "<!doctype html>")]
plain = ccx("plain-panel", panel_manifest, main)
def load_panel(path, operation):
    return subprocess.run([inspector, path, operation], check=True, capture_output=True,
                          text=True, timeout=5).stdout.splitlines()

with zipfile.ZipFile(plain) as package:
    legacy_digest = hashlib.sha256()
    for name in sorted(package.namelist()):
        data = package.read(name)
        legacy_digest.update(f"{len(name)}:{name}:{len(data)}:".encode() + data)
assert load_panel(plain, "fingerprint") == [legacy_digest.hexdigest()]
seen = set()
for byte in (b"A", b"B"):
    data = byte * 300_000
    archive = ccx("template", panel_manifest, main + [("assets/example.psd", data)])
    fingerprint, digest = load_panel(archive, "read-after-remove")
    assert not archive.exists()
    assert digest == hashlib.sha256(data).hexdigest() and fingerprint not in seen
    seen.add(fingerprint)

# An unused template is indexed without decoding. A damaged body fails CRC when read.
bad_asset = ccx("bad-template", panel_manifest, main + [("assets/example.psd", b"example")],
                codec=zipfile.ZIP_STORED)
with zipfile.ZipFile(bad_asset) as package:
    start = package.getinfo("assets/example.psd").header_offset
contents = bytearray(bad_asset.read_bytes())
name_len, extra_len = struct.unpack_from("<HH", contents, start + 26)
contents[start + 30 + name_len + extra_len] ^= 1
bad_asset.write_bytes(contents)
assert len(load_panel(bad_asset, "fingerprint")) == 1
failure = subprocess.run([inspector, bad_asset, "read-template"], capture_output=True, text=True, timeout=5)
assert failure.returncode == 1 and "damaged" in failure.stderr

legacy = dict(base, manifestVersion=4, host=[base["host"], {"app": "XD", "minVersion": "36.0"}])
legacy.pop("requiredPermissions")
report = inspect(ccx("stored", legacy, codec=zipfile.ZIP_STORED))
assert report["manifestVersion"] == 4 and len(report["hosts"]) == 2
assert report["requiredPermissions"] == {}

native = dict(base, manifestVersion=6, main="./ui/index.html", name="title",
              strings={"title": {"default": "Localized Plugin"}},
              addon={"name": "example.uxpaddon"}, requiredPermissions={"enableAddon": True})
members = [("ui/index.html", "<p>metadata fixture</p>"), ("mac/arm64/example.uxpaddon", b"test")]
report = inspect(ccx("hybrid", native, members))
assert report["isHybrid"] and report["main"] == "ui/index.html" and report["name"] == "Localized Plugin"

inspect(ccx("future", dict(base, manifestVersion=7)), "versions 4, 5, and 6")
inspect(ccx("no-main", members=[]), "main file")
inspect(ccx("traversal", members=[("../main.js", "test")]), "unsafe or duplicate")
inspect(ccx("case-collision", members=[("MANIFEST.JSON", "{}")]), "unsafe or duplicate")
with warnings.catch_warnings():
    warnings.simplefilter("ignore", UserWarning)
    inspect(ccx("duplicate", members=[("manifest.json", "{}")]), "unsafe or duplicate")

link = zipfile.ZipInfo("main.js")
link.create_system = 3
link.external_attr = (stat.S_IFLNK | 0o777) << 16
inspect(ccx("symlink", members=[(link, "other.js")]), "unsupported ZIP entry")
inspect(ccx("oversized", dict(base, ignored="x" * 1_048_577)), "oversized")

damaged = ccx("damaged", codec=zipfile.ZIP_STORED)
contents = bytearray(damaged.read_bytes())
name_len, extra_len = struct.unpack_from("<HH", contents, 26)
contents[30 + name_len + extra_len] ^= 1
damaged.write_bytes(contents)
inspect(damaged, "manifest is damaged")

truncated = ccx("truncated")
truncated.write_bytes(truncated.read_bytes()[:-8])
inspect(truncated, "no supported ZIP directory")

if sys.argv[2]:
    report = inspect(pathlib.Path(sys.argv[2]))
    print(f"Inspected supplied CCX: {report['name']} {report['version']}")
print("CCX synthetic smoke tests passed")
PY
