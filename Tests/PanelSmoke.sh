#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

python3 - <<'PY'
import json
import pathlib
import struct
import subprocess
import tempfile
import zipfile
import zlib

app = pathlib.Path('.build/PluginCraft.app/Contents/MacOS/PluginCraft').resolve()
manifest = {
    'manifestVersion': 5, 'id': 'org.plugincraft.panel-test', 'version': '1.0.0',
    'name': 'PluginCraft Panel Test', 'main': 'index.html',
    'host': {'app': 'PS', 'minVersion': '24.0.0'},
    'entrypoints': [{'type': 'panel', 'id': 'test', 'label': 'Panel Test'}],
}
script = '''
const { entrypoints, storage } = require('uxp');
const { app, core, imaging } = require('photoshop');
entrypoints.setup({ panels: { test: { async show() {
    const plugin = await storage.localFileSystem.getPluginFolder();
    const asset = await plugin.getEntry('pattern.txt');
    const value = Number(await asset.read());
    await core.executeAsModal(async () => {
        const layerID = app.activeDocument.activeLayers[0].id;
        const {imageData} = await imaging.getPixels({layerID});
        const pixels = await imageData.getData();
        pixels[0] = value;
        const changed = await imaging.createImageDataFromBuffer(pixels, {
            width: imageData.width, height: imageData.height, components: 4, colorSpace: 'RGB'
        });
        await imaging.putPixels({layerID, imageData: changed});
    }, {commandName: 'Apply Test'});
}} }});
'''

def make_chunk(name, content):
    return struct.pack('>I', len(content)) + name + content + struct.pack('>I', zlib.crc32(name + content))

with tempfile.TemporaryDirectory(prefix='plugincraft-panel-') as directory:
    root = pathlib.Path(directory)
    archive = root / 'Panel.ccx'
    with zipfile.ZipFile(archive, 'w', zipfile.ZIP_DEFLATED) as package:
        package.writestr('manifest.json', json.dumps(manifest))
        package.writestr('index.html', '<!doctype html><meta charset="utf-8"><script src="main.js"></script>')
        package.writestr('main.js', script)
        package.writestr('pattern.txt', '213')
    source, output = root / 'source.png', root / 'result.png'
    source.write_bytes(b'\x89PNG\r\n\x1a\n'
        + make_chunk(b'IHDR', struct.pack('>2I5B', 1, 1, 8, 6, 0, 0, 0))
        + make_chunk(b'sRGB', b'\0') + make_chunk(b'IDAT', zlib.compress(bytes([0, 40, 100, 200, 128])))
        + make_chunk(b'IEND', b''))
    result = subprocess.run([app, '--open-ccx-panel', archive, source, output], capture_output=True, text=True, timeout=30)
    assert result.returncode == 0 and output.is_file(), result.stderr
    (root / 'main.swift').write_text('''
import Foundation
let pixels = try UXPPixels(input: URL(fileURLWithPath: CommandLine.arguments[1]))
guard pixels.width == 1, pixels.height == 1, pixels.rgba == Data([213, 100, 200, 128]) else { exit(1) }
''')
    check = root / 'check'
    subprocess.run(['xcrun', 'swiftc', '-O', '-swift-version', '6', 'Sources/UXPPixels.swift', 'Shared/UXPWire.swift', root / 'main.swift', '-o', check], check=True)
    subprocess.run([check, output], check=True)
print('HTML CCX panel loaded bundled assets and applied exact RGBA output.')
PY
