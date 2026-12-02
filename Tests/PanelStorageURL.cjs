'use strict';

const assert = require('node:assert/strict');
const {webcrypto} = require('node:crypto');
const fs = require('node:fs');
const vm = require('node:vm');

async function checkSelectedFolder(runtime) {
    const nativePath = '/Users/Test/Design #Assets';
    const url = 'file:///Users/Test/Design%20%23Assets';
    const description = {id: 'folder-grant', name: 'Design #Assets', nativePath, url};
    const calls = [];
    let cancel = true;
    const files = new Map([['pattern #1.txt', 'initial']]);
    const folders = new Set(['', 'Presets']);
    const context = {
        navigator: {language: 'en'},
        TextEncoder, TextDecoder, crypto: webcrypto,
        pluginCraftJob: {
            panels: [{id: 'test'}], assets: [], permissions: {localFileSystem: 'request'},
            async request(operation, params) {
                calls.push([operation, params]);
                if (operation === 'storagePickFolder') return cancel ? null : description;
                if (operation === 'storageResolvePickedEntry') {
                    if (params.url === 'file:' + nativePath) return {...description, path: '', kind: 'folder'};
                    if (params.url === url + '/Presets') return {
                        ...description, path: 'Presets', kind: 'folder', name: 'Presets',
                        nativePath: nativePath + '/Presets', url: params.url
                    };
                    return null;
                }
                assert.equal(params.grant, description.id);
                const path = params.path;
                switch (operation) {
                case 'storageList': return [{name: 'pattern #1.txt', kind: 'file'}, {name: 'Presets', kind: 'folder'}];
                case 'storageEntry': return folders.has(path) ? 'folder' : files.has(path) ? 'file' : null;
                case 'storageCreateFolder': folders.add(path); return;
                case 'storageRead': return files.get(path) ?? null;
                case 'storageWrite': files.set(path, params.value); return;
                case 'storageRemove': files.delete(path); return;
                default: throw new Error('Unexpected request ' + operation);
                }
            }
        }
    };
    vm.runInNewContext(fs.readFileSync(runtime, 'utf8'), context, {filename: runtime});
    const {localFileSystem: storage, types} = context.require('uxp').storage;
    assert.equal(await storage.getFolder(), null);
    cancel = false;
    const folder = await storage.getFolder();
    assert.equal(folder.isFolder, true);
    assert.equal(folder.nativePath, nativePath);
    assert.equal(folder.url, url);
    assert.equal((await storage.getEntryWithUrl('file:' + folder.nativePath)).url, url);

    const [file, presets] = await folder.getEntries();
    assert.equal(file.isFile, true);
    assert.equal(file.url, url + '/pattern%20%231.txt');
    assert.equal(await file.read(), 'initial');
    const reopened = await storage.getEntryWithUrl(presets.url);
    assert.equal(reopened.nativePath, nativePath + '/Presets');
    const child = await reopened.createEntry('New #Folder', {type: types.folder});
    assert.equal(child.url, url + '/Presets/New%20%23Folder');
    const draft = await child.createFile('draft.txt');
    assert.equal(await draft.write('draft'), 5);
    assert.equal(await draft.read(), 'draft');
    assert.equal((await reopened.getEntry('New #Folder/draft.txt')).url, draft.url);
    await draft.delete();
    await assert.rejects(child.getEntry('draft.txt'));
    await assert.rejects(storage.getEntryWithUrl('file:/Users/Test/Other'));
    const count = calls.length;
    await assert.rejects(reopened.getEntry('../private.txt'));
    assert.equal(calls.length, count);
    assert(calls.filter(([operation]) => !['storagePickFolder', 'storageResolvePickedEntry'].includes(operation))
        .every(([, params]) => !params.path.startsWith('/') && params.grant === description.id));
}

async function checkBinaryStorage(runtime) {
    const picked = {id: 'picked-assets', nativePath: '/Users/Test/Chosen', name: 'Chosen', url: 'file:///Users/Test/Chosen'};
    const files = new Map(), folders = new Set(), calls = [];
    const key = ({path, temporary, grant}) => `${temporary ? 'temp' : grant ?? 'data'}:${path}`;
    let resolveFile;
    const context = {
        navigator: {language: 'en'}, TextEncoder, TextDecoder, crypto: webcrypto,
        pluginCraftBindPackageFileTokens(resolver) { resolveFile = resolver; },
        pluginCraftJob: {
            panels: [{id: 'test'}], assets: ['sample.psd'], permissions: {localFileSystem: 'request'},
            async request(operation, params) {
                calls.push([operation, params]);
                switch (operation) {
                case 'storagePickFolder': return picked;
                case 'storageEntry': return folders.has(key(params)) ? 'folder' : files.has(key(params)) ? 'file' : null;
                case 'storageCreateFolder': folders.add(key(params)); return;
                case 'storageWrite': files.set(key(params), params.value); return;
                case 'storageRead': return files.get(key(params));
                default: throw new Error('Unexpected request ' + operation);
                }
            },
            async writeStorageBytes(bytes, params) {
                calls.push(['writeBytes', params]);
                await Promise.resolve();
                files.set(key(params), Uint8Array.from(bytes));
            },
            async readStorageBytes(params) {
                calls.push(['readBytes', params]);
                const bytes = files.get(key(params));
                assert(bytes instanceof Uint8Array);
                const padded = Uint8Array.of(254, ...bytes, 253);
                return padded.subarray(1, padded.length - 1);
            }
        }
    };
    vm.runInNewContext(fs.readFileSync(runtime, 'utf8'), context, {filename: runtime});
    const {localFileSystem: storage, formats} = context.require('uxp').storage;
    const temp = await storage.getTemporaryFolder();
    assert.equal(temp.url, 'plugin-temp:/');
    assert.equal((await storage.getEntryWithUrl(temp.url)).nativePath, temp.nativePath);
    assert.deepEqual(calls, []);
    const child = await temp.createFolder('Assets #1');
    const tempFile = await child.createFile('file #%.png');
    const input = Uint8Array.from([0, 255, 64, 17, 253]);
    const writing = tempFile.write(new DataView(input.buffer, 1, 3), {format: formats.binary});
    input.fill(0);
    assert.equal(await writing, 3);
    assert.equal(tempFile.nativePath, 'plugin-temp:/Assets #1/file #%.png');
    assert.equal(tempFile.url, 'plugin-temp:/Assets%20%231/file%20%23%25.png');
    const reopened = await storage.getEntryWithUrl(tempFile.url);
    assert.deepEqual(Array.from(new Uint8Array(await reopened.read({format: formats.binary}))), [255, 64, 17]);
    const token = storage.createSessionToken(reopened);
    assert.deepEqual({...resolveFile(token)}, {temporary: true, path: 'Assets #1/file #%.png'});
    assert.equal(resolveFile(storage.createSessionToken(temp)), undefined);
    assert.equal(resolveFile(tempFile.nativePath), undefined);
    assert(calls.every(([, params]) => params.temporary === true && !params.grant));

    const grantFile = await (await storage.getFolder()).createFile('download.png');
    const dataFile = await (await storage.getDataFolder()).createFile('raw.bin');
    const primary = Uint8Array.from([255, 244, 0, 137]);
    for (const file of [grantFile, dataFile]) {
        assert.equal(await file.write(primary.buffer, {format: formats.binary}), 4);
        assert.deepEqual(Array.from(new Uint8Array(await file.read({format: formats.binary}))), [255, 244, 0, 137]);
    }
    assert.deepEqual({...resolveFile(storage.createSessionToken(grantFile))}, {grant: picked.id, path: 'download.png'});
    assert.equal(resolveFile(storage.createSessionToken(dataFile)), undefined);
    const bundled = await (await storage.getPluginFolder()).getEntry('sample.psd');
    assert.equal(resolveFile(storage.createSessionToken(bundled)), 'sample.psd');

    assert.equal(await dataFile.write('regular text'), 12);
    assert.equal(await dataFile.read(), 'regular text');
    assert.equal(await tempFile.write(new Uint8Array(), {format: formats.binary}), 0);
    assert.equal((await tempFile.read({format: formats.binary})).byteLength, 0);
    const requests = calls.length;
    await assert.rejects(tempFile.write('not binary', {format: formats.binary}), /ArrayBuffer/);
    await assert.rejects(tempFile.write(primary, {format: formats.binary, append: true}), /replace/);
    await assert.rejects(tempFile.write(new ArrayBuffer(64 * 1024 * 1024 + 1), {format: formats.binary}), /64 MiB/);
    for (const suffix of ['../private', '%2e%2e/other', '%2Fabsolute', '//another', '%5c']) {
        await assert.rejects(storage.getEntryWithUrl('plugin-temp:/' + suffix));
    }
    assert.equal(calls.length, requests);
}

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
    await assert.rejects(storage.getFolder(), /has not requested access/);
    assert.deepEqual(calls, []);
    await checkSelectedFolder(runtime);
    await checkBinaryStorage(runtime);
    console.log('Scoped panel storage URL checks passed.');
}

main().catch(error => { console.error(error); process.exitCode = 1; });
