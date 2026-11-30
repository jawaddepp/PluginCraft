#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

./build.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cat > "$work/main.swift" <<'SWIFT'
import Foundation

let pixels = try UXPPixels(input: URL(fileURLWithPath: CommandLine.arguments[1]))
guard pixels.width == 2, pixels.height == 1,
      pixels.rgba == Data([215, 155, 55, 128, 245, 235, 225, 0]) else { exit(1) }
SWIFT
/usr/bin/xcrun swiftc -O -swift-version 6 Shared/UXPWire.swift Sources/UXPPixels.swift "$work/main.swift" -o "$work/check-pixels"

python3 - "$work" <<'PY'
import binascii
import json
import pathlib
import struct
import subprocess
import sys
import zipfile
import zlib

root = pathlib.Path(sys.argv[1])
app = pathlib.Path('.build/PluginCraft.app/Contents/MacOS/PluginCraft').resolve()
example = pathlib.Path('Examples/Invert')
manifest = (example / 'manifest.json').read_text()
invert = (example / 'main.js').read_text()


def chunk(kind, data):
    return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', binascii.crc32(kind + data))


source = root / 'source.png'
source.write_bytes(b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>2I5B', 2, 1, 8, 6, 0, 0, 0))
                   + chunk(b'sRGB', b'\0') + chunk(b'IDAT', zlib.compress(bytes([0, 40, 100, 200, 128, 10, 20, 30, 0])))
                   + chunk(b'IEND', b''))


def package(name, code, header=manifest):
    archive = root / f'{name}.ccx'
    with zipfile.ZipFile(archive, 'w', zipfile.ZIP_DEFLATED) as file:
        file.writestr('manifest.json', header)
        file.writestr('main.js', code)
    return archive


def run(archive, output, *args, error=None):
    result = subprocess.run([app, '--run-ccx', archive, source, output, *args],
                            text=True, capture_output=True, timeout=18)
    if error is None:
        assert result.returncode == 0, result.stderr
    else:
        assert result.returncode != 0 and error in result.stderr, result


valid = package('invert', invert)
output = root / 'result.png'
run(valid, output)
subprocess.run([root / 'check-pixels', output], check=True)
snapshot = invert.replace('await imaging.putPixels', 'pixels.fill(0); await imaging.putPixels')
snapshot_result = root / 'snapshot.png'
run(package('snapshot', snapshot), snapshot_result)
subprocess.run([root / 'check-pixels', snapshot_result], check=True)
before = output.read_bytes()
run(valid, output, error='already exists')
assert output.read_bytes() == before
report = subprocess.check_output([app, '--inspect-ccx', valid], text=True)
assert json.loads(report)['route'] == 'directCommand'

failed = root / 'failed.png'
run(valid, failed, 'unknown', error='not a command')
run(package('filesystem', 'require("fs");'), failed, error='only uxp and photoshop')
run(package('network', 'module.exports = {commands:{invert: () => fetch("https://example.invalid")}};'),
    failed, error='fetch')
read_call = 'imaging.getPixels({ layerID })'
run(package('composite', invert.replace(read_call, 'imaging.getPixels()')),
    failed, error='Document composite reads are unavailable')
run(package('past', invert.replace(read_call, 'imaging.getPixels({ layerID, historyStateID: 42 })')),
    failed, error='Historical pixel reads are unavailable')
run(package('after-write', invert.replace('replace: true });', 'replace: true }); throw Error("Failed after write");')),
    failed, error='Failed after write')
run(package('timeout', 'while (true) {}'), failed, error='exceeded the 12-second time limit')
assert not failed.exists()
worker = app.parent.parent / 'Helpers/PluginCraftUXPWorker'
metadata = json.dumps({'script': invert, 'command': 'invert', 'width': 2, 'height': 1}).encode()
prefix = struct.pack('>I', len(metadata)) + metadata
for malformed in (b'\xff' * 4, prefix + b'\x00' * 7, prefix + b'\x00' * 9):
    result = subprocess.run([worker], input=malformed, capture_output=True, timeout=5)
    assert result.returncode != 0 and not result.stdout, result
print('Direct CCX execution, RGBA output, unsupported APIs, rollback, and deadline passed.')
PY
