'use strict';

const assert = require('node:assert/strict');
const {webcrypto} = require('node:crypto');
const {readFileSync} = require('node:fs');
const vm = require('node:vm');

async function main() {
    const bytes = Buffer.alloc(384 * 1024 + 17, 37);
    const transfersReleased = new Set();
    const staged = new Map();
    const saved = new Map();
    const events = [];
    const endpoint = 'https://assets.example.invalid/download';

    async function postMessage({operation, params}) {
        switch (operation) {
        case 'network':
            return {status: 200, headers: {'content-type': 'application/octet-stream'},
                transfer: {id: params.progressID, size: bytes.length}, progressID: params.progressID};
        case 'readByteTransfer':
            return {size: bytes.length, base64: bytes.subarray(params.offset, params.offset + params.length).toString('base64')};
        case 'releaseByteTransfer':
            transfersReleased.add(params.id);
            return true;
        case 'storageEntry':
            return null;
        case 'storageBeginWriteBytes':
            staged.set(params.path, Buffer.alloc(params.size));
            return params.path;
        case 'storageWriteBytesChunk':
            Buffer.from(params.base64, 'base64').copy(staged.get(params.id), params.offset);
            return true;
        case 'storageFinishWriteBytes':
            if (params.id === 'incomplete.png') throw new Error('Disk write failed.');
            saved.set(params.id, staged.get(params.id));
            staged.delete(params.id);
            return true;
        case 'storageAbortWriteBytes':
            staged.delete(params.id);
            return true;
        default:
            throw new Error(`Unexpected operation ${operation}`);
        }
    }

    const document = new EventTarget();
    document.addEventListener('plugincraft-asset-saved', event => events.push(event.detail));
    const context = vm.createContext({
        window: {fetch, webkit: {messageHandlers: {pluginCraft: {postMessage}}}},
        pluginCraftConfig: {assetDownloadURL: endpoint, assets: [], panels: [{id: 'download-test'}]},
        location: new URL('plugincraft://panel/index.html'), document, CustomEvent, fetch, Request, Response,
        URL, TextEncoder, TextDecoder, Uint8Array, crypto: webcrypto, navigator: {language: 'en'}, atob, btoa, setTimeout,
    });
    for (const script of ['bootstrap.js', 'uxp.js']) {
        vm.runInContext(readFileSync(require.resolve(`../PanelRuntime/${script}`), 'utf8'), context);
    }
    const {formats, localFileSystem} = context.require('uxp').storage;
    const temp = await localFileSystem.getTemporaryFolder();
    async function download(name) {
        const response = await context.window.fetch(endpoint + '?item=' + name);
        const file = await temp.createFile(name, {overwrite: true});
        return file.write(new Uint8Array(await response.arrayBuffer()), {format: formats.binary});
    }
    for (let index = 1; index <= 16; index++) {
        const name = `texture-${index}.png`;
        assert.equal(await download(name), bytes.length);
        assert.equal(events.at(-1).id, String(index));
        assert.equal(events.at(-1).bytes, bytes.length);
        assert.deepEqual(saved.get(name), bytes);
    }
    await assert.rejects(download('incomplete.png'), /Disk write failed/);
    assert.equal(events.length, 16);
    assert.equal(staged.size, 0);
    assert.equal(transfersReleased.size, 17);
    console.log('Verified progress and exact file bytes for a 16-file download, including cleanup after a write failure.');
}

main().catch(error => { console.error(error); process.exitCode = 1; });
