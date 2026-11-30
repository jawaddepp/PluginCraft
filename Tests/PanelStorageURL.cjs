'use strict';

const assert = require('node:assert/strict');
const {webcrypto} = require('node:crypto');
const fs = require('node:fs');
const vm = require('node:vm');

async function main() {
    const calls = [];
    let failPreparation = true;
    const kinds = new Map([['settings', 'folder'], ['settings/preset.txt', 'file']]);
    const context = {
        navigator: {language: 'en'},
        TextEncoder, TextDecoder, crypto: webcrypto,
        pluginCraftJob: {
            panels: [{id: 'test'}],
            assets: ['assets/name #%.txt', 'assets/%2e.txt'],
            async asset() { return new TextEncoder().encode('asset'); },
            async request(op, {path}) {
                calls.push([op, path]);
                if (op === 'storagePrepareHome') {
                    if (failPreparation) throw new Error('Preparation failed');
                    return true;
                }
                if (op === 'storageEntry') return kinds.get(path) ?? null;
                if (op === 'storageCreateFolder') {
                    if (kinds.has(path)) throw new Error('Entry already exists');
                    kinds.set(path, 'folder');
                    return;
                }
                if (op === 'storageRead' && kinds.get(path) === 'file') return 'preset';
                throw new Error('Unexpected request');
            }
        }
    };
    const runtime = require.resolve('../PanelRuntime/uxp.js');
    vm.runInNewContext(fs.readFileSync(runtime, 'utf8'), context, {filename: runtime});
    const storage = context.require('uxp').storage.localFileSystem;
    const get = url => storage.getEntryWithUrl(url);
    for (const root of [await storage.getPluginFolder(), await storage.getDataFolder()]) {
        assert.equal(root.url, root.nativePath);
        assert.equal((await get(root.url)).isFolder, true);
    }
    const assets = await get('plugin:/assets/');
    assert.equal(assets.isFolder, true);
    const file = await assets.getEntry('name #%.txt');
    assert.equal(file.url, 'plugin:/assets/name%20%23%25.txt');
    assert.equal(file.nativePath, 'plugin:/assets/name #%.txt');
    assert.equal((await get(file.url)).isFile, true);
    assert.equal(await (await get(file.url)).read(), 'asset');
    assert.equal((await get('plugin:/assets/%252e.txt')).name, '%2e.txt');
    const fileToken = storage.createSessionToken(file);
    assert.match(fileToken, /^[0-9a-f]{48}$/);
    assert.equal(storage.createSessionToken(file), fileToken);
    assert.equal(storage.getEntryForSessionToken(fileToken), file);
    assert.equal(storage.getEntryForSessionToken(storage.createSessionToken(assets)), assets);
    assert.throws(() => storage.getEntryForSessionToken(file.nativePath), /Invalid plugin session token/);
    assert.throws(() => storage.getEntryForSessionToken('00'.repeat(24)), /Invalid plugin session token/);
    assert.throws(() => storage.createSessionToken({...file}), /requires an entry/);
    assert.deepEqual(calls, []);

    const folder = await get('plugin-data:/settings');
    const preset = await folder.getEntry('preset.txt');
    assert.equal(folder.isFolder, true);
    assert.equal(preset.isFile, true);
    assert.equal(preset.url, 'plugin-data:/settings/preset.txt');
    const dataToken = storage.createSessionToken(preset);
    assert.equal(storage.getEntryForSessionToken(dataToken), preset);
    assert.deepEqual(calls, [['storageEntry', 'settings'], ['storageEntry', 'settings/preset.txt']]);
    assert.equal(await (await get(preset.url)).read(), 'preset');
    await assert.rejects(get('plugin:/missing'));
    await assert.rejects(get('plugin-data:/missing'));
    await assert.rejects(get(preset.url + '/'));
    const data = await storage.getDataFolder();
    await assert.rejects(data.createFile('settings', {overwrite: true}));
    await assert.rejects(folder.createFile('preset.txt'));
    assert.equal((await folder.createFile('preset.txt', {overwrite: true})).url, preset.url);
    assert.equal((await folder.createFile('new.txt')).url, folder.url + '/new.txt');

    const os = context.require('os');
    assert.equal(os.platform(), 'darwin');
    assert.equal(os.homedir(), '/Users/PluginCraft');
    const homeUrl = 'file://' + os.homedir();
    calls.length = 0;
    await assert.rejects(get(homeUrl + '/%2e%2E/outside'));
    assert.deepEqual(calls, []);
    await assert.rejects(get(homeUrl + '/settings'), /Preparation failed/);
    assert.deepEqual(calls, [['storagePrepareHome', undefined]]);
    failPreparation = false;
    calls.length = 0;
    await Promise.all([get(homeUrl), get(homeUrl + '/settings')]);
    assert.deepEqual(calls, [['storagePrepareHome', undefined], ['storageEntry', 'settings']]);
    calls.length = 0;
    for (const url of [homeUrl, homeUrl + '/', 'file:' + os.homedir()]) {
        const home = await get(url);
        assert.equal(home.name, 'PluginCraft');
        assert.equal(home.nativePath, os.homedir());
        assert.equal(home.url, homeUrl);
        assert.equal(home.isFolder, true);
    }
    const homeSettings = await get('file:' + os.homedir() + '/settings/');
    const homePreset = await homeSettings.getEntry('preset.txt');
    assert.equal(homePreset.nativePath, os.homedir() + '/settings/preset.txt');
    assert.equal(homePreset.url, homeUrl + '/settings/preset.txt');
    assert.equal(await (await get(homePreset.url)).read(), 'preset');
    const child = await homeSettings.createFolder('My #Presets');
    assert.equal(child.url, homeUrl + '/settings/My%20%23Presets');
    assert.equal((await get(child.url)).nativePath, child.nativePath);
    assert.equal((await get('plugin-data:/settings/My%20%23Presets')).isFolder, true);
    await assert.rejects(homeSettings.createFolder('My #Presets'));
    const draft = await child.createFile('draft.txt');
    assert.equal(draft.url, child.url + '/draft.txt');
    assert(calls.every(([, path]) => path.startsWith('settings')));

    calls.length = 0;
    for (const scheme of ['plugin:/', 'plugin-data:/', homeUrl + '/', 'file:' + os.homedir() + '/']) {
        for (const tail of ['..', 'x/../y', '%2E%2e/file', 'x/%2e/y', 'x%2Fy', '%5c',
                            '%00', '%3a', '/host/path', 'a//b', 'a//', '%zz', '?q', '#fragment']) {
            await assert.rejects(get(scheme + tail));
        }
    }
    for (const url of ['file:/tmp/test', homeUrl + 'Other/settings', 'file://example' + os.homedir(),
                       'file://localhost' + os.homedir(), 'file:////Users/PluginCraft',
                       'https://example.invalid', '/absolute', null]) {
        await assert.rejects(get(url));
    }
    assert.deepEqual(calls, []);
    console.log('Scoped panel storage URL checks passed.');
}

main().catch(error => { console.error(error); process.exitCode = 1; });
