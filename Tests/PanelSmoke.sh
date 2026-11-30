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
    if (Math.abs(app.activeDocument.resolution - 300) > 0.1) throw new Error('The panel did not receive the image resolution.');
    const plugin = await storage.localFileSystem.getPluginFolder();
    const asset = await plugin.getEntry('pattern.txt');
    const value = Number(await asset.read());
    await core.executeAsModal(async () => {
        const layerID = app.activeDocument.activeLayers[0].id;
        const {imageData} = await imaging.getPixels({layerID});
        const pixels = await imageData.getData();
        pixels[0] = value;
        pixels[pixels.length - 2] = 89;
        const changed = await imaging.createImageDataFromBuffer(pixels, {
            width: imageData.width, height: imageData.height, components: 4, colorSpace: 'RGB'
        });
        await imaging.putPixels({layerID, imageData: changed});
    }, {commandName: 'Apply Test'});
}} }});
'''

lifecycle_script = '''
const {entrypoints} = require('uxp');
const {app, core, imaging} = require('photoshop');
let shows = 0;
let hides = 0;
let hideEvents = 0;
document.addEventListener('uxphidepanel', () => hideEvents++);
entrypoints.setup({panels: {test: {
    hide() { hides++; },
    async show() {
        if (++shows === 1) {
            setTimeout(async () => {
                await globalThis.pluginCraftHidePanel();
                await globalThis.pluginCraftHidePanel();
                await globalThis.pluginCraftShowPanel();
            }, 0);
            return;
        }
        if (shows !== 2 || hides !== 1 || hideEvents !== 1) throw new Error('Unbalanced panel lifecycle.');
        const original = app.activeDocument.activeLayers[0];
        const rollback = new Error('Rollback');
        try {
            await core.executeAsModal(async () => {
                await original.delete();
                await app.activeDocument.createPixelLayer({name: 'Temporary'});
                throw rollback;
            });
        } catch (error) {
            if (error !== rollback) throw error;
        }
        if (app.activeDocument.activeLayers[0] !== original) throw new Error('The restored layer handle changed.');
        await core.executeAsModal(async () => {
            const mask = await imaging.createImageDataFromBuffer(new Uint8Array([127]), {
                width: 1, height: 1, components: 1, colorSpace: 'Grayscale'
            });
            await imaging.putLayerMask({layerID: original.id, imageData: mask, kind: 'user'});
        }, {commandName: 'Apply Mask Only'});
    }
}}});
'''

def make_chunk(name, content):
    return struct.pack('>I', len(content)) + name + content + struct.pack('>I', zlib.crc32(name + content))

def write_input(path, width, height):
    row = b'\0' + bytes([40, 100, 200, 128]) * width
    compressor = zlib.compressobj(1)
    compressed = b''.join(compressor.compress(row) for _ in range(height)) + compressor.flush()
    path.write_bytes(b'\x89PNG\r\n\x1a\n'
        + make_chunk(b'IHDR', struct.pack('>2I5B', width, height, 8, 6, 0, 0, 0))
        + make_chunk(b'sRGB', b'\0') + make_chunk(b'pHYs', struct.pack('>IIB', 11811, 11811, 1))
        + make_chunk(b'IDAT', compressed)
        + make_chunk(b'IEND', b''))

with tempfile.TemporaryDirectory(prefix='plugincraft-panel-') as directory:
    root = pathlib.Path(directory)
    archive = root / 'Panel.ccx'
    with zipfile.ZipFile(archive, 'w', zipfile.ZIP_DEFLATED) as package:
        package.writestr('manifest.json', json.dumps(manifest))
        package.writestr('index.html', '<!doctype html><meta charset="utf-8"><script src="main.js"></script>')
        package.writestr('main.js', script)
        package.writestr('pattern.txt', '213')
    source, output = root / 'source.png', root / 'result.png'
    (root / 'main.swift').write_text('''
import Foundation
let pixels = try UXPPixels(input: URL(fileURLWithPath: CommandLine.arguments[1]))
let maskOnly = CommandLine.arguments.count == 5 && CommandLine.arguments[4] == "mask-only"
let single = pixels.rgba.count == 4
let first = maskOnly ? Data([40, 100, 200, 64]) : Data([213, 100, single ? 89 : 200, 128])
let last = maskOnly ? first : Data([single ? 213 : 40, 100, 89, 128])
guard pixels.width == Int(CommandLine.arguments[2]), pixels.height == Int(CommandLine.arguments[3]),
      pixels.rgba.prefix(4) == first, pixels.rgba.suffix(4) == last else { exit(1) }
''')
    check = root / 'check'
    subprocess.run(['xcrun', 'swiftc', '-O', '-swift-version', '6', 'Sources/UXPPixels.swift', 'Shared/UXPWire.swift', root / 'main.swift', '-o', check], check=True)
    for width, height in [(1, 1), (6000, 4000)]:
        write_input(source, width, height)
        result = subprocess.run([app, '--open-ccx-panel', archive, source, output], capture_output=True, text=True, timeout=120)
        assert result.returncode == 0 and output.is_file(), result.stderr
        subprocess.run([check, output, str(width), str(height)], check=True)
        output.unlink()
        print(f'HTML CCX panel applied exact RGBA output at {width}×{height}.')

    lifecycle = root / 'Lifecycle.ccx'
    with zipfile.ZipFile(lifecycle, 'w', zipfile.ZIP_DEFLATED) as package:
        package.writestr('manifest.json', json.dumps(manifest))
        package.writestr('index.html', '<!doctype html><meta charset="utf-8"><script src="main.js"></script>')
        package.writestr('main.js', lifecycle_script)
    write_input(source, 1, 1)
    result = subprocess.run([app, '--open-ccx-panel', lifecycle, source, output], capture_output=True, text=True, timeout=30)
    assert result.returncode == 0 and output.is_file(), result.stderr
    subprocess.run([check, output, '1', '1', 'mask-only'], check=True)
    output.unlink()
    print('The HTML panel can hide and reopen, restore layer handles, and apply a mask-only edit.')

    write_input(source, 6001, 4000)
    result = subprocess.run([app, '--open-ccx-panel', archive, source, output], capture_output=True, text=True, timeout=30)
    assert result.returncode != 0 and not output.exists() and 'at most' in result.stderr, result.stderr
    print('The HTML CCX host rejected a canvas above the 24-megapixel limit.')
PY
