#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

python3 - <<'PY'
import hashlib
import json
import pathlib
import shutil
import struct
import subprocess
import tempfile
import uuid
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
const field = document.querySelector('sp-textfield');
entrypoints.setup({ panels: { test: { async show() {
    if (!field) throw new Error('The main script ran before the panel controls were parsed.');
    if (Math.abs(app.activeDocument.resolution - 300) > 0.1) throw new Error('The panel did not receive the image resolution.');
    if (field.value !== 'Échantillon') throw new Error('The panel did not read the UTF-8 field value.');
    const input = field.shadowRoot.querySelector('input');
    let observed;
    field.addEventListener('input', event => { observed = event.target.value; });
    input.value = 'Synthetic text';
    input.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
    if (observed !== 'Synthetic text') throw new Error('The text field did not forward input.');
    field.disabled = true;
    if (!input.disabled) throw new Error('The text field did not disable its input.');
    const checkbox = document.querySelector('sp-checkbox');
    let toggles = 0;
    checkbox.addEventListener('change', event => { if (event.target.checked) toggles++; });
    checkbox.click();
    if (!checkbox.checked || toggles !== 1) throw new Error('The checkbox did not forward the native change.');
    const slider = document.querySelector('sp-slider');
    slider.value = 15;
    if (slider.value !== 10) throw new Error('The slider did not apply its maximum.');
    const plugin = await storage.localFileSystem.getPluginFolder();
    const {folder, file} = storage.types;
    if (typeof folder !== 'symbol' || typeof file !== 'symbol' || folder === file) {
        throw new Error('Missing UXP storage entry types.');
    }
    const entries = await plugin.getEntries();
    const patterns = entries.filter(entry => entry.name === 'patterns');
    if (patterns.length !== 1 || !patterns[0].isFolder || !patterns[0].isEntry) {
        throw new Error('The package folder was not enumerated.');
    }
    const children = await patterns[0].getEntries();
    if (children.length !== 2 || !children.every(entry => entry.isEntry && entry.isFile)) {
        throw new Error('The package files were not enumerated.');
    }
    const asset = await patterns[0].getEntry('pattern.raw');
    const sessionToken = storage.localFileSystem.createSessionToken(asset);
    if (!sessionToken || storage.localFileSystem.getEntryForSessionToken(sessionToken) !== asset) {
        throw new Error('A packaged file session token did not round-trip.');
    }
    const bytes = new Uint8Array(await asset.read({format: storage.formats.binary}));
    const value = bytes[0];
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

storage_url_script = '''
const {entrypoints,storage:{localFileSystem:fs,types,formats}} = require('uxp');
const {app,core,imaging} = require('photoshop');
async function mustReject(operation) {
    try { await operation(); } catch { return; }
    throw new Error('An out-of-scope or missing storage entry resolved.');
}
entrypoints.setup({ panels:{ test:{async show() {
    const asset = await fs.getEntryWithUrl('plugin:/defaults/base%20palette.txt');
    if (!asset.isFile || await asset.read() !== 'bundled palette' ||
        asset.url !== 'plugin:/defaults/base%20palette.txt') throw new Error('Incorrect bundle entry URL.');
    const root = await fs.getEntryWithUrl('plugin-data:/');
    const rootEntries = await root.getEntries();
    if (rootEntries.length !== 1 || rootEntries[0].name !== 'Nested' || !rootEntries[0].isFolder) {
        throw new Error('Data listing did not exclude host metadata and symlinks.');
    }
    const [nested] = rootEntries;
    if (!nested.isFolder || (await fs.getEntryWithUrl(nested.url + '/')).url !== nested.url) {
        throw new Error('A data directory did not round-trip through its URL.');
    }
    const [file] = await nested.getEntries();
    if (!file?.isFile || file.url !== nested.url + '/draft%20palette.txt' || await file.read() !== 'original') {
        throw new Error('The data folder did not list its file as a readable entry.');
    }
    await file.write('updated');
    if (await (await nested.getEntry('draft palette.txt')).read() !== 'updated') throw new Error('The URL and folder resolved different files.');
    await file.delete();
    if ((await nested.getEntries()).length) throw new Error('The listing retained the deleted file.');
    await mustReject(() => fs.getEntryWithUrl(file.url));
    await mustReject(() => root.createFile('Nested', {overwrite:true}));
    await mustReject(() => fs.getEntryWithUrl('plugin-data:/%2E%2e/notice.txt'));
    await mustReject(() => fs.getEntryWithUrl('file:/tmp/notice.txt'));
    await mustReject(() => fs.getEntryWithUrl('plugin-data:/External/notice.txt'));
    await mustReject(() => fs.getEntryWithUrl('plugin-data:/.Browser-Local-Storage.json'));

    const os = require('os');
    const home = os.homedir();
    if (os.platform() !== 'darwin' || home !== '/Users/PluginCraft') {
        throw new Error('The os module did not supply a virtual macOS home.');
    }
    await mustReject(() => fs.getEntryWithUrl('file:///Users'));
    await mustReject(() => fs.getEntryWithUrl('file://' + home + '/Library/%2e%2e/Nested'));
    await mustReject(() => root.getEntry('Library'));
    const supportPath = home + '/Library/Application Support';
    const supportURL = 'file://' + home + '/Library/Application%20Support';
    const [support, equivalent] = await Promise.all([
        fs.getEntryWithUrl('file:' + supportPath),
        fs.getEntryWithUrl(supportURL + '/'),
    ]);
    if (!support.isFolder || support.nativePath !== supportPath ||
        support.url !== supportURL || equivalent.url !== supportURL) {
        throw new Error('The virtual Application Support folder did not resolve through both URL forms.');
    }
    const folder = await support.createEntry('Panel smoke', {type: types.folder});
    if ((await fs.getEntryWithUrl(folder.url)).nativePath !== supportPath + '/Panel smoke') {
        throw new Error('A newly created virtual home folder did not round-trip.');
    }
    await mustReject(() => support.createFolder('Panel smoke'));
    await mustReject(() => folder.createEntry('invalid', {type: 'folder'}));
    const homeFile = await folder.createEntry('saved palette.txt');
    if ((await folder.getEntries()).length) throw new Error('Creating a file entry wrote an empty file.');
    await homeFile.write('saved through virtual home');
    await mustReject(() => folder.createEntry('saved palette.txt', {type: types.file}));
    const replaced = await folder.createEntry('saved palette.txt', {type: types.file, overwrite: true});
    if (replaced.url !== homeFile.url) throw new Error('Overwriting a file entry returned a different URL.');
    const [persisted] = await folder.getEntries();
    const dataAlias = await fs.getEntryWithUrl('plugin-data:/Library/Application%20Support/Panel%20smoke/saved%20palette.txt');
    if (!persisted?.isFile || persisted.url !== homeFile.url || persisted.nativePath !== folder.nativePath + '/saved palette.txt' ||
        await persisted.read() !== 'saved through virtual home' || await dataAlias.read() !== 'saved through virtual home') {
        throw new Error('The virtual home and data URLs did not refer to the same file.');
    }
    const virtualRoot = await fs.getEntryWithUrl('file://' + home);
    await mustReject(() => virtualRoot.createFolder('External/Escaped'));
    const temporary = await fs.getTemporaryFolder();
    const raster = await temporary.createFile('sample.png');
    const bytes = Uint8Array.from({length: 262151}, (_, i) => (i * 31) & 255);
    if (await raster.write(bytes, {format: formats.binary}) !== bytes.length) {
        throw new Error('A chunked file write returned the wrong length.');
    }
    const duplicate = await fs.getEntryWithUrl(raster.url);
    const loaded = new Uint8Array(await duplicate.read({format: formats.binary}));
    if (loaded.length !== bytes.length || !loaded.every((value, index) => value === bytes[index])) {
        throw new Error('The temporary file did not preserve exact binary bytes.');
    }
    const job = globalThis.pluginCraftJob;
    const upload = await job.request('storageBeginWriteBytes', {path:'sample.png', temporary:true, size:5});
    await job.request('storageWriteBytesChunk', {id:upload, offset:0, base64:'AAE='});
    await mustReject(() => job.request('storageFinishWriteBytes', {id:upload}));
    const original = new Uint8Array(await raster.read({format: formats.binary}));
    if (original.length !== bytes.length || !original.every((value, index) => value === bytes[index])) {
        throw new Error('An incomplete upload replaced the file.');
    }
    const thumbnail = await fs.getEntryWithUrl('plugin:/defaults/thumbnail.png');
    const previewFile = await temporary.createFile('thumbnail.png');
    await previewFile.write(await thumbnail.read({format: formats.binary}), {format: formats.binary});
    const preview = new Image();
    const previewURL = URL.createObjectURL(new Blob([await previewFile.read({format: formats.binary})]));
    try {
        preview.src = previewURL;
        await preview.decode();
        if (preview.naturalWidth !== 1 || preview.naturalHeight !== 1) {
            throw new Error('The panel could not render a binary thumbnail.');
        }
    } finally {
        URL.revokeObjectURL(previewURL);
    }
    await core.executeAsModal(async () => {
        const layerID = app.activeDocument.activeLayers[0].id;
        const imageData = await imaging.createImageDataFromBuffer(new Uint8Array([213,100,89,128]),
            {width:1,height:1,components:4,colorSpace:'RGB'});
        await imaging.putPixels({layerID,imageData});
    }, {commandName:'Verify scoped entries'});
}}}});
'''

presentation_html = '''<!doctype html><style>
#viewport { position: absolute; inset: 0; width: 100%; height: 100%; padding: 12px; overflow: auto; }
#overflow { width: 100%; height: 32px; overflow: auto; }
#wide { width: 180%; height: 12px; }
#tall { height: 180vh; }
#authored { box-sizing: content-box; font-family: monospace; }
</style><main id="viewport"><div id="authored">Authored style</div>
<div id="overflow" tabindex="0"><div id="wide"></div></div><div id="tall"></div></main>
<script src="panel.js"></script>'''

presentation_script = '''
const {entrypoints} = require('uxp');
const {app, core, imaging} = require('photoshop');
entrypoints.setup({panels:{test:{async show() {
    const page = document.scrollingElement;
    const viewport = document.getElementById('viewport');
    const overflow = document.getElementById('overflow');
    const authored = getComputedStyle(document.getElementById('authored'));
    if (page.scrollWidth > page.clientWidth || getComputedStyle(document.body).margin !== '0px') {
        throw new Error('The padded panel overflowed its viewport.');
    }
    viewport.scrollTop = 45;
    overflow.scrollLeft = 25;
    if (viewport.scrollTop !== 45 || overflow.scrollLeft !== 25) throw new Error('The panel disabled scrolling.');
    if (authored.boxSizing !== 'content-box' || authored.fontFamily !== 'monospace') throw new Error('An authored declaration was overridden.');
    const initialWidth = page.clientWidth;
    const resize = async () => {
        window.dispatchEvent(new Event('resize'));
        await new Promise(requestAnimationFrame);
    };
    viewport.style.minWidth = `${initialWidth + 12}px`;
    await resize();
    if (page.scrollWidth > page.clientWidth) throw new Error('Minor horizontal overflow was not fitted.');
    viewport.style.minWidth = `${initialWidth * 2}px`;
    await resize();
    if (page.scrollWidth <= page.clientWidth) throw new Error('A wide panel lost its horizontal scrolling.');
    await core.executeAsModal(async () => {
        const layerID = app.activeDocument.activeLayers[0].id;
        const rgba = await imaging.createImageDataFromBuffer(new Uint8Array([213,100,89,128]),
            {width:1, height:1, components:4, colorSpace:'RGB'});
        await imaging.putPixels({layerID, imageData:rgba});
    }, {commandName:'Verify panel presentation'});
}}}});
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

commonjs_main = '''
const {entrypoints} = require('uxp');
const {app, imaging} = require('photoshop');
let apply, startupError;
try {
    apply = require('./src/commands');
    if (apply !== require('./src/commands/index.js') || typeof apply !== 'function' || apply.placeholder) {
        throw new Error('The directory import did not use the cached replacement exports.');
    }
} catch (error) {
    startupError = error;
}
function checkStorage(phase) {
    const storage = window.localStorage;
    if (phase === 42) {
        if (storage.length !== 0 || storage.key(0) !== null || storage.getItem('preset') !== null) {
            throw new Error('Cleared or unrelated storage exposed another panel session’s settings.');
        }
        return;
    }
    if (phase === 40) {
        storage.clear();
        storage.setItem(42, 17);
        storage.preset = 'Éclairage';
        storage.setItem(42, 18);
    }
    if (storage.length !== 2 || storage.key(0) !== '42' || storage.key(1) !== 'preset' ||
        storage.key(2) !== null || storage.getItem(42) !== '18' || storage.preset !== 'Éclairage') {
        throw new Error('Panel settings did not retain their string values and keys.');
    }
    if (phase === 41) {
        storage.removeItem(42);
        if (storage.length !== 1 || storage.getItem(42) !== null || !('preset' in storage)) {
            throw new Error('Removing a key changed other panel settings.');
        }
        delete storage.preset;
        if (storage.length !== 0) throw new Error('Deleting a named storage key failed.');
        storage.setItem('discarded', 'temporary');
        storage.clear();
        if (storage.length !== 0 || storage.getItem('discarded') !== null) throw new Error('Storage did not clear.');
    }
}
entrypoints.setup({panels: {test: {async show() {
    if (startupError) throw startupError;
    const {imageData} = await imaging.getPixels({layerID: app.activeDocument.activeLayers[0].id});
    // The red channel selects the test phase without changing the CCX storage fingerprint.
    const pixel = await imageData.getData();
    imageData.dispose();
    checkStorage(pixel[0]);
    await apply();
}}}});
'''

commonjs_commands = '''
exports.placeholder = true;
for (const specifier of ['../../../../outside', 'fs']) {
    let rejected = false;
    try { require(specifier); } catch { rejected = true; }
    if (!rejected) throw new Error('The module loader accepted ' + specifier);
}
module.exports = async () => {
    await Promise.resolve();
    const {red, blue} = require('../shared.json');
    const {writePixel} = require('./util');
    await writePixel([red, 100, blue, 128]);
};
'''

commonjs_util = '''
const {app, core, imaging} = require('photoshop');
exports.writePixel = async pixel => {
    await core.executeAsModal(async () => {
        const imageData = await imaging.createImageDataFromBuffer(new Uint8Array(pixel),
            {width: 1, height: 1, components: 4, colorSpace: 'RGB'});
        await imaging.putPixels({layerID: app.activeDocument.activeLayers[0].id, imageData});
    }, {commandName: 'Apply module result'});
};
'''

multi_script = '''
const {entrypoints, pluginManager} = require('uxp');
const {app, core, imaging} = require('photoshop');
const history = [];
const original = app.activeDocument.activeLayers[0];
const [me] = pluginManager.plugins;
const showPanel = globalThis.pluginCraftShowPanel;
const menu = id => JSON.parse(globalThis.pluginCraftPanelMenu(id));
const invoke = (panelID, itemID) => globalThis.pluginCraftInvokePanelMenu(panelID, itemID);
let primaryRoot, presetsRoot;
function check(condition, message) {
    if (!condition) throw new Error(message);
}
function record(id, hook, info, root) {
    check(info.id === id && info === entrypoints.getPanel(id), 'Incorrect panel hook context.');
    check(root.isConnected, 'Detached panel root.');
    history.push(id + '.' + hook);
}
globalThis.pluginCraftShowPanel = async id => {
    const shown = await showPanel(id);
    if (id === 'presets') {
        const items = menu(id);
        check(items.length === 1 && items[0].id === 'browse' && items[0].title === 'browse', 'Incorrect presets flyout.');
        check(menu('primary').length === 0 && !await invoke('primary', 'apply'), 'A stale panel menu stayed active.');
        return shown;
    }
    const items = menu('primary');
    check(items.map(item => item.id).join('|') === 'Primary action|-|options|-|blocked', 'Incorrect flyout order or separators.');
    check(items[0].title === items[0].id && items[0].enabled && !items[0].checked, 'Incorrect default menu state.');
    check(items[1].title === '-' && items[3].title === '-', 'The host did not recognize both separator forms.');
    const [apply, locked] = items[2].children;
    check(apply.id === 'apply' && apply.checked && apply.enabled && !locked.enabled, 'Incorrect submenu state.');
    check(!await invoke(id, 'locked') && !await invoke(id, 'blockedChild') && !await invoke(id, 'options') &&
          !await invoke(id, 'unknown'), 'A disabled, unknown, or non-leaf item was invoked.');
    if (presetsRoot) {
        const panelMenu = entrypoints.getPanel(id).menuItems;
        check(panelMenu.size === items.length && panelMenu.getItemAt(2).id === 'options', 'Incorrect menu item collection.');
        panelMenu.insertAt(panelMenu.size, {id: 'temporary', label: 'Temporary'});
        check(menu(id).at(-1).id === 'temporary', 'The host did not add the inserted menu item.');
        panelMenu.getItem('temporary').remove();
        check(menu(id).length === items.length, 'A removed item is still visible.');
        const command = panelMenu.getItem('options').submenu.getItem('apply');
        command.enabled = false;
        check(!await invoke(id, 'apply'), 'The host ignored a disabled menu item update.');
        command.label = 'Apply updated preset';
        command.checked = false;
        command.enabled = true;
        const updated = menu(id)[2].children[0];
        check(updated.title === command.label && updated.enabled && !updated.checked, 'Menu item changes were not reflected.');
        check(await invoke(id, 'apply'), 'The enabled menu item was not invoked.');
    }
    return shown;
};
entrypoints.setup({
    plugin: {create() {
        check(this.id === me.id && me.id === 'org.plugincraft.panel-test', 'Incorrect plugin ID.');
        history.push('plugin.create');
    }},
    panels: {
        primary: {
            menuItems: [
                'Primary action', '-',
                {id: 'options', label: 'Options', submenu: [
                    {id: 'apply', label: 'Apply preset', checked: true},
                    {id: 'locked', label: 'Locked preset', enabled: false}
                ]},
                {label: '-'},
                {id: 'blocked', label: 'Unavailable', enabled: false, submenu: [{id: 'blockedChild'}]}
            ],
            create(root) {
                record('primary', 'create', this, root);
                check(root === (document.querySelector('[data-primary]') ?? document.body), 'Incorrect primary root.');
                primaryRoot = root;
            },
            async show(root) {
                record('primary', 'show', this, root);
                if (!presetsRoot) {
                    let rejected = false;
                    try { await me.showPanel('missing'); } catch { rejected = true; }
                    check(rejected, 'Unknown entrypoint accepted.');
                    await me.showPanel('presets');
                    return;
                }
                check(root === primaryRoot && getComputedStyle(root).display !== 'none' &&
                      getComputedStyle(presetsRoot).display === 'none', 'Incorrect active panel root.');
                check(presetsRoot.textContent === 'Preset 213', 'Preset state was lost.');
                check(history.join('|') === 'plugin.create|primary.create|primary.show|primary.hide|' +
                      'presets.create|presets.show|presets.hide|primary.show', 'Incorrect lifecycle: ' + history);
            },
            async invokeMenu(id) {
                check(id === 'apply' && this === entrypoints.getPanel('primary'), 'Incorrect menu action or callback context.');
                check(app.activeDocument.activeLayers[0] === original, 'Layer session changed.');
                await core.executeAsModal(async () => {
                    const imageData = await imaging.createImageDataFromBuffer(new Uint8Array([213, 100, 89, 128]),
                        {width: 1, height: 1, components: 4, colorSpace: 'RGB'});
                    await imaging.putPixels({layerID: original.id, imageData});
                }, {commandName: 'Apply selected preset'});
            },
            hide(root) { record('primary', 'hide', this, root); }
        },
        presets: {
            menuItems: [{id: 'browse'}],
            invokeMenu() { throw new Error('Incorrect presets menu dispatch.'); },
            create(root) {
                record('presets', 'create', this, root);
                check(root.localName === 'uxp-panel' && root !== primaryRoot, 'Incorrect presets root.');
                const declared = document.querySelector('[data-presets]');
                if (declared) check(root === declared && root.textContent === 'Preset library', 'Lost authored markup.');
                presetsRoot = root;
            },
            async show(root) {
                record('presets', 'show', this, root);
                check(root === presetsRoot && getComputedStyle(root).display !== 'none' &&
                      getComputedStyle(primaryRoot).display === 'none', 'Primary panel still visible.');
                root.textContent = 'Preset 213';
                await me.showPanel('primary');
            },
            hide(root) { record('presets', 'hide', this, root); }
        }
    }
});
'''

stack_script = '''
const {entrypoints, pluginManager} = require('uxp');
const {app, core, imaging} = require('photoshop');
const me = Array.from(pluginManager.plugins).find(plugin => plugin.id === entrypoints._pluginInfo.id);
const primary = document.getElementById('primary');
const presets = document.getElementById('presets');
let primaryShows = 0, primaryHides = 0, presetsHides = 0;
function check(condition, message) {
    if (!condition) throw new Error(message);
}
entrypoints.setup({panels: {
    primary: {
        async show(root) {
            primaryShows++;
            root.append(primary);
            check(root !== primary && root !== document.body, 'Primary did not receive a dedicated host node.');
            check(!presets.getBoundingClientRect().height, 'Inactive preset markup overlapped the primary panel.');
            await me.showPanel('presets');
        },
        hide() { primaryHides++; }
    },
    presets: {
        async show(root) {
            root.append(presets);
            const primaryRect = primary.getBoundingClientRect();
            const presetsRect = presets.getBoundingClientRect();
            check(primaryShows === 1 && primaryHides === 0, 'Opening the companion re-created or hid the primary.');
            check(primaryRect.height > 100 && presetsRect.height > 100 &&
                  primaryRect.bottom < presetsRect.top && primaryRect.left === presetsRect.left,
                  'The panel viewports did not stack without overlap.');
            const target = document.elementFromPoint(presetsRect.left + 10, presetsRect.top + 10);
            check(target?.closest('#presets') === presets, 'The companion panel did not accept input in its viewport.');
            const viewport = primary.parentElement.parentElement;
            check(viewport.scrollHeight > viewport.clientHeight && viewport.scrollWidth === viewport.clientWidth,
                  'Tall primary controls did not scroll within the panel.');
            viewport.scrollTop = viewport.scrollHeight;
            check(viewport.scrollTop > 0, 'The primary panel could not scroll independently.');
            await me.showPanel('primary');
        },
        hide() { presetsHides++; }
    }
}});
const show = globalThis.pluginCraftShowPanel;
globalThis.pluginCraftShowPanel = async id => {
    const result = await show(id);
    if (id === 'primary' && presetsHides) {
        check(primaryShows === 1 && primaryHides === 0 && presetsHides === 1 &&
              !presets.getBoundingClientRect().height, 'Returning to the primary left the companion active.');
        await core.executeAsModal(async () => {
            const imageData = await imaging.createImageDataFromBuffer(new Uint8Array([213, 100, 89, 128]),
                {width: 1, height: 1, components: 4, colorSpace: 'RGB'});
            await imaging.putPixels({layerID: app.activeDocument.activeLayers[0].id, imageData});
        }, {commandName: 'Apply from the stacked panel'});
    }
    return result;
};
'''

def make_chunk(name, content):
    return struct.pack('>I', len(content)) + name + content + struct.pack('>I', zlib.crc32(name + content))

def write_input(path, width, height, pixel=(40, 100, 200, 128), patterned=False):
    rows = [b'\0' + bytes(pixel) * width]
    if patterned:
        rows = []
        for y in range(64):
            tile = bytes(channel for x in range(64) for channel in
                         ((17 * x) % 256, (23 * y) % 256, (29 * (x + y)) % 256, 128 + (x ^ y)))
            rows.append(b'\0' + (tile * ((width + 63) // 64))[:width * 4])
    compressor = zlib.compressobj(1)
    compressed = b''.join(compressor.compress(rows[y % len(rows)]) for y in range(height)) + compressor.flush()
    path.write_bytes(b'\x89PNG\r\n\x1a\n'
        + make_chunk(b'IHDR', struct.pack('>2I5B', width, height, 8, 6, 0, 0, 0))
        + make_chunk(b'sRGB', b'\0') + make_chunk(b'pHYs', struct.pack('>IIB', 11811, 11811, 1))
        + make_chunk(b'IDAT', compressed)
        + make_chunk(b'IEND', b''))

with tempfile.TemporaryDirectory(prefix='plugincraft-panel-') as directory:
    root = pathlib.Path(directory)
    archive = root / 'Panel.ccx'
    with zipfile.ZipFile(archive, 'w', zipfile.ZIP_DEFLATED) as package:
        package.writestr('manifest.json', json.dumps({**manifest, 'id': 'df770c28'}))
        package.writestr('index.html', '<!doctype html><head><script src="index.js"></script></head>'
                         '<sp-textfield aria-label="Sample" value="Échantillon"></sp-textfield>'
                         '<sp-checkbox>Check</sp-checkbox><sp-slider label="Intensity" max="10"></sp-slider>')
        package.writestr('index.js', script)
        package.writestr('patterns/pattern.raw', bytes([213]))
        package.writestr('patterns/template.psd', b'8BPS')
    source, output = root / 'source.png', root / 'result.png'
    (root / 'main.swift').write_text('''
import Foundation
let pixels = try UXPPixels(input: URL(fileURLWithPath: CommandLine.arguments[1]))
guard pixels.width == Int(CommandLine.arguments[2]), pixels.height == Int(CommandLine.arguments[3]) else {
    fatalError("Panel output dimensions changed")
}
let fixture = CommandLine.arguments.dropFirst(4).first
var expected: Data
switch fixture {
case "mask-only": expected = Data([40, 100, 200, 64])
case nil: expected = Data([213, 100, 89, 128])
case let source?:
    let input = try UXPPixels(input: URL(fileURLWithPath: source))
    precondition(input.width == pixels.width && input.height == pixels.height)
    expected = input.rgba
    expected[0] = 213
    expected[expected.count - 2] = 89
}
guard pixels.rgba == expected else {
    let index = zip(pixels.rgba, expected).enumerated().first { $0.element.0 != $0.element.1 }?.offset
    FileHandle.standardError.write(Data("RGBA mismatch at byte \\(index.map(String.init) ?? "unknown")\\n".utf8))
    exit(1)
}
''')
    check = root / 'check'
    subprocess.run(['xcrun', 'swiftc', '-O', '-swift-version', '6', 'Sources/UXPPixels.swift', 'Shared/UXPWire.swift', root / 'main.swift', '-o', check], check=True)
    for width, height in [(1, 1), (6000, 4000)]:
        write_input(source, width, height, patterned=width > 1)
        result = subprocess.run([app, '--open-ccx-panel', archive, source, output], capture_output=True, text=True, timeout=120)
        assert result.returncode == 0 and output.is_file(), result.stderr
        subprocess.run([check, output, str(width), str(height), source], check=True)
        output.unlink()
        print(f'HTML CCX panel applied exact RGBA output at {width}×{height}.')

    presentation = root / 'Presentation.ccx'
    with zipfile.ZipFile(presentation, 'w', zipfile.ZIP_DEFLATED) as package:
        package.writestr('manifest.json', json.dumps(manifest))
        package.writestr('index.html', presentation_html)
        package.writestr('panel.js', presentation_script)
    write_input(source, 1, 1)
    result = subprocess.run([app, '--open-ccx-panel', presentation, source, output], capture_output=True, text=True, timeout=30)
    assert result.returncode == 0 and output.is_file(), result.stderr
    subprocess.run([check, output, '1', '1'], check=True)
    output.unlink()
    print('Shared panel styling fit the document width, preserved nested scrolling, and respected authored styles.')

    storage_archive = root / 'StorageURL.ccx'
    storage_assets = {
        'manifest.json': json.dumps({**manifest, 'id': f'org.plugincraft.storage-test.{uuid.uuid4().hex}'}).encode(),
        'index.html': b'<!doctype html><script src="panel.js"></script>',
        'panel.js': storage_url_script.encode(),
        'defaults/base palette.txt': b'bundled palette',
        'defaults/thumbnail.png': source.read_bytes(),
    }
    with zipfile.ZipFile(storage_archive, 'w', zipfile.ZIP_DEFLATED) as package:
        for name, contents in storage_assets.items():
            package.writestr(name, contents)
    digest = hashlib.sha256()
    for name, contents in sorted(storage_assets.items()):
        digest.update(f'{len(name.encode())}:{name}:{len(contents)}:'.encode())
        digest.update(contents)
    data_root = pathlib.Path.home() / 'Library' / 'Application Support' / 'PluginCraft' / 'Panels' / digest.hexdigest()
    data_root.mkdir(mode=0o700, parents=True)
    try:
        (data_root / '.browser-local-storage.json').write_text('[]')
        (data_root / '.browser-local-storage.lock').touch()
        nested = data_root / 'Nested'
        nested.mkdir()
        (nested / 'draft palette.txt').write_text('original')
        elsewhere = root / 'Elsewhere'
        elsewhere.mkdir()
        (elsewhere / 'notice.txt').write_text('outside')
        (data_root / 'External').symlink_to(elsewhere, target_is_directory=True)
        result = subprocess.run([app, '--open-ccx-panel', storage_archive, source, output], capture_output=True, text=True, timeout=30)
        assert result.returncode == 0 and output.is_file(), result.stderr
        subprocess.run([check, output, '1', '1'], check=True)
        assert (data_root / 'Library' / 'Application Support' / 'Panel smoke' / 'saved palette.txt').read_text() == 'saved through virtual home'
        assert not (elsewhere / 'Escaped').exists()
        output.unlink()
    finally:
        shutil.rmtree(data_root)
    print('The CCX storage bridge listed scoped data entries, resolved entry URLs, and rejected directory traversal.')
    print('The UXP os module provisioned a virtual home and persisted a file inside the scoped data folder.')
    print('Temporary binary storage preserved every byte across chunks and rolled back an incomplete overwrite.')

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

    modules = root / 'CommonJS.ccx'
    isolated = root / 'Isolated.ccx'
    for path, plugin_id in [(modules, 'org.plugincraft.storage-test'), (isolated, 'org.plugincraft.storage-isolation-test')]:
        with zipfile.ZipFile(path, 'w', zipfile.ZIP_DEFLATED) as package:
            package.writestr('manifest.json', json.dumps({**manifest, 'id': plugin_id}))
            package.writestr('index.html', '<!doctype html><script src="scripts/main.js"></script>')
            package.writestr('scripts/main.js', commonjs_main)
            package.writestr('scripts/src/commands/index.js', commonjs_commands)
            package.writestr('scripts/src/commands/util.js', commonjs_util)
            package.writestr('scripts/src/shared.json', json.dumps({'red': 213, 'blue': 89}))
            package.writestr('outside.js', 'module.exports = {};')
    for path, phase in [(modules, 40), (isolated, 42), (modules, 41), (modules, 42)]:
        write_input(source, 1, 1, (phase, 100, 200, 255))
        result = subprocess.run([app, '--open-ccx-panel', path, source, output], capture_output=True, text=True, timeout=30)
        assert result.returncode == 0 and output.is_file(), (path.name, phase, result.stderr)
        subprocess.run([check, output, '1', '1'], check=True)
        output.unlink()
    print('The HTML panel resolved CommonJS modules, reopened and cleared scoped localStorage, and applied exact RGBA.')

    multi = root / 'Multiple panels.ccx'
    multi_manifest = dict(manifest, requiredPermissions={'ipc': {'enablePluginCommunication': True}},
                          entrypoints=[{'type': 'panel', 'id': key, 'label': label,
                                       'minimumSize': {'width': width}}
                                       for key, label, width in [('primary', 'Main panel', 310), ('presets', 'Presets', 294.5)]])
    for kind, markup in [
        ('host-created', ''),
        ('authored', '<uxp-panel panelid="primary" data-primary>Main</uxp-panel>'
                     '<uxp-panel panelid="presets" data-presets>Preset library</uxp-panel>'),
    ]:
        with zipfile.ZipFile(multi, 'w', zipfile.ZIP_DEFLATED) as package:
            package.writestr('manifest.json', json.dumps(multi_manifest))
            package.writestr('index.html', '<!doctype html><script src="main.js"></script><body>' + markup)
            package.writestr('main.js', multi_script)
        inspection = subprocess.run([app, '--inspect-ccx', multi], capture_output=True, text=True, check=True)
        report = json.loads(inspection.stdout)
        assert report['route'] == 'directPanel', inspection.stdout
        assert [entry['minimumWidth'] for entry in report['package']['entrypoints']] == [310, 294.5], report
        result = subprocess.run([app, '--open-ccx-panel', multi, source, output], capture_output=True, text=True, timeout=30)
        assert result.returncode == 0 and output.is_file(), result.stderr
        subprocess.run([check, output, '1', '1'], check=True)
        output.unlink()
        print(f'The two-panel CCX switched both ways with {kind} roots and applied exact RGBA from its flyout menu.')

    with zipfile.ZipFile(multi, 'w', zipfile.ZIP_DEFLATED) as package:
        package.writestr('manifest.json', json.dumps(multi_manifest))
        package.writestr('index.html', '''
            <!doctype html><script src="main.js" defer></script>
            <style>.mount { position: absolute; inset: 0; } #long-controls { height: 1000px; }</style>
            <body><div class="mount" id="primary"><div id="long-controls">Main controls</div></div>
            <div class="mount" id="presets">Preset controls</div></body>
        ''')
        package.writestr('main.js', stack_script)
    result = subprocess.run([app, '--open-ccx-panel', multi, source, output], capture_output=True, text=True, timeout=30)
    assert result.returncode == 0 and output.is_file(), result.stderr
    subprocess.run([check, output, '1', '1'], check=True)
    output.unlink()
    print('The two-panel CCX isolated absolute mounts, stacked the companion, and scrolled the primary independently.')

    write_input(source, 6001, 4000)
    result = subprocess.run([app, '--open-ccx-panel', archive, source, output], capture_output=True, text=True, timeout=30)
    assert result.returncode != 0 and not output.exists() and 'at most' in result.stderr, result.stderr
    print('The HTML CCX host rejected a canvas above the 24-megapixel limit.')
PY
