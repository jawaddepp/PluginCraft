'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

async function main() {
    const runtime = require.resolve('../PanelRuntime/photoshop.js');
    const width = 640, height = 420;
    const notices = [];
    const commits = [];
    const sourcePixels = new Uint8Array(width * height * 4);
    const context = {Uint8Array, pluginCraftJob: {width, height, dpi: 300, zoom: .5,
        documentName: 'Portrait', layerName: 'Subject', persistentApply: true,
        pixels: async () => sourcePixels,
        request: async (operation, {name}) => {
            if (operation === 'actionRuntime') return true;
            notices.push({operation, name});
        },
        commit: async bytes => commits.push(bytes)
    }};
    vm.runInNewContext(fs.readFileSync(runtime, 'utf8'), context, {filename: runtime});
    const {app, action, core, imaging} = context.pluginCraftPhotoshop;
    const get = async (..._target) => {
        const [value] = await action.batchPlay([{_obj: 'get', _target}]);
        return JSON.parse(JSON.stringify(value));
    };
    const active = _ref => ({_ref, _enum: 'ordinal', _value: 'targetEnum'});
    const document = app.activeDocument;
    const source = document.activeLayers[0];
    assert.equal(source.layers, undefined);
    const bounds = {left: 0, top: 0, right: 640, bottom: 420, width: 640, height: 420};

    const layer = await get(active('layer'));
    assert.equal(layer.layerID, source.id);
    assert.equal(layer.name, source.name);
    assert.equal(layer.hasUserMask, false);
    assert.deepEqual(layer.boundsNoMask, bounds);
    assert.deepEqual(layer.bounds.right, {_unit: 'pixelsUnit', _value: 640});
    assert.deepEqual(await get({_ref: 'layer', _id: source.id}, {_ref: 'document', _id: document.id}), layer);
    assert.deepEqual(await get({_ref: 'property', _property: 'boundsNoMask'}, {_ref: 'layer', _id: source.id}),
        {boundsNoMask: bounds});
    const json = await get({_property: 'json'}, active('layer'));
    assert.deepEqual(JSON.parse(json.json), {id: document.id, name: 'Portrait',
        layers: [{id: source.id, name: 'Subject', type: 'layer', visible: true, bounds}]});

    const metadata = await get(active('document'));
    assert.equal(metadata.documentID, document.id);
    assert.equal(metadata.profile, document.colorProfileName);
    assert.equal(metadata.zoom, .5);
    assert.deepEqual(metadata.center, {_obj: 'paint', horizontal: {_unit: 'pixelsUnit', _value: 320},
        vertical: {_unit: 'pixelsUnit', _value: 210}});
    assert.deepEqual(metadata.resolution, {_unit: 'densityUnit', _value: 300});
    assert.deepEqual(metadata.targetLayersIDs, [{_ref: 'layer', _id: source.id}]);
    // The virtual path also awaits between descriptors. Reusing a caller's mutable descriptor
    // array or error options must not alter the batch that is already running.
    const nextGet = {_obj: 'get', _target: [{_property: 'resolution'}, active('document')]};
    const queuedGets = action.batchPlay([{_obj: 'get', _target: [active('layer')]}, nextGet]);
    nextGet._target[0]._property = 'unavailableAfterCall';
    const capturedGets = await queuedGets;
    assert.deepEqual(JSON.parse(JSON.stringify(capturedGets[1].resolution)), {_unit: 'densityUnit', _value: 300});
    for (const continueOnError of [false, true]) {
        const options = {continueOnError};
        const pending = action.batchPlay([{_obj: 'unknownAction'}, {_obj: 'get', _target: [active('document')]}], options);
        options.continueOnError = !continueOnError;
        assert.equal((await pending).length, continueOnError ? 2 : 1);
    }
    const immediate = action.batchPlay([{_obj: 'get', _target: [active('document')]}], {synchronousExecution: true});
    assert.ok(Array.isArray(immediate), 'synchronous property gets must retain their immediate array return');
    assert.equal(immediate[0].documentID, document.id);
    const cyclic = {_obj: 'get', _target: [active('document')]};
    cyclic.self = cyclic;
    assert.throws(() => action.batchPlay([cyclic]), /must not contain cycles/);
    assert.throws(() => action.batchPlay([{_obj: 'get', effect: () => {}}]), /must contain JSON values/);
    assert.equal(commits.length, 0, 'invalid or read-only inputs must not commit document changes');
    assert.equal(document.activeLayers[0], source);
    // Preserve the virtual SDK's existing preparation flow outside a modal operation. An
    // active operation still owns its mutations, but this change introduces no API-version gate.
    const prepared = await document.createPixelLayer({name: 'Own prepared layer'});
    prepared.name = 'Own renamed layer';
    prepared.opacity = 45;
    prepared.visible = false;
    assert.equal(prepared.name, 'Own renamed layer');
    assert.equal(prepared.opacity, 45);
    assert.equal(prepared.visible, false);
    const sibling = await document.createPixelLayer({name: 'Own sibling'});
    await prepared.move(sibling, context.pluginCraftPhotoshop.constants.ElementPlacement.PLACEBEFORE);
    document.activeLayers = [prepared];
    const preparedGroup = await document.createLayerGroup({name: 'Own prepared group', fromLayers: [prepared]});
    assert.equal(prepared.parent, preparedGroup);
    assert.equal(preparedGroup.layers[0], prepared);
    await preparedGroup.delete();
    await sibling.delete();
    document.activeLayers = [];
    assert.equal(document.activeLayers.length, 0);
    document.activeLayers = [source];
    assert.equal(document.layers.length, 1);
    assert.equal(document.activeLayers[0], source);
    assert.equal(commits.length, 0, 'preparation must not publish an image result');
    // The committed read view also applies while a virtual-only operation has changed its own
    // selection, before any native worker exists. Its rollback and a queued read remain isolated.
    context.window = {event: null};
    let entered, release;
    const ready = new Promise(resolve => { entered = resolve; });
    const held = new Promise(resolve => { release = resolve; });
    const cancelled = assert.rejects(core.executeAsModal(async () => {
        await document.createPixelLayer({name: 'Own temporary layer'});
        entered(); await held;
        throw new Error('Own virtual cancellation');
    }), /Own virtual cancellation/);
    await ready;
    context.window.event = {type: 'click', isTrusted: true};
    assert.equal(document.activeLayers[0].name, 'Subject');
    assert.equal(document.layers.length, 1);
    const pendingSource = action.batchPlay([{_obj: 'get', _target: [active('layer')]}]);
    const rejectedWrite = action.batchPlay([{_obj: 'unknownAction'}]).catch(error => error.number);
    const queuedRead = core.executeAsModal(() => document.activeLayers[0].name);
    context.window.event = null;
    assert.equal((await pendingSource)[0].name, 'Subject');
    assert.equal(await rejectedWrite, 9);
    release();
    await cancelled;
    assert.equal(await queuedRead, 'Subject');
    assert.equal(document.activeLayers[0], source);
    assert.deepEqual(notices, []);
    for (const target of [[], [active('layer'), {_ref: 'document', _id: 999}],
        [active('layer'), {_property: '__proto__'}], [{_ref: 'layer', _id: 999}],
        [{...active('layer'), _id: source.id}], [active('layer'), active('layer')]]) {
        assert.equal((await get(...target))._obj, 'error');
    }

    const [unsupported] = await action.batchPlay([{_obj: 'unknownAction'}]);
    assert.equal(unsupported._obj, 'error');
    assert.equal(unsupported.unsupported, true);
    assert.match(unsupported.message, /unknownAction/);

    const resultPixel = [123, 45, 67, 255];
    const writePixel = async () => {
        const layer = await document.createPixelLayer();
        const imageData = await imaging.createImageDataFromBuffer(new Uint8Array(resultPixel), {width: 1, height: 1, components: 4});
        await imaging.putPixels({layerID: layer.id, imageData});
    };
    const unsupportedEdit = {_obj: 'newPlacedLayer'};
    const makeGroup = {_obj: 'make', _target: [{_ref: 'layerSection'}],
        from: active('layer'), using: {_obj: 'layerSection', name: 'Effect'}};
    await assert.rejects(core.executeAsModal(async () => {
        const results = await action.batchPlay([
            {_obj: 'set', _target: [{_ref: 'channel', _property: 'selection'}], to: {_enum: 'ordinal', _value: 'none'}},
            makeGroup, unsupportedEdit, {_obj: 'get', _target: [active('document')]}
        ]);
        assert.equal(results.length, 3);
        assert.equal(document.activeLayers[0].name, 'Effect');
        assert.equal(document.activeLayers[0].layers[0], source);
        assert.equal(results[2].unsupported, true);
        // Some panels ignore an error descriptor and keep writing pixels.
        await writePixel();
    }), /newPlacedLayer/);
    assert.equal(commits.length, 0);
    assert.equal(document.layers.length, 1);
    assert.equal(document.activeLayers[0], source);
    assert.deepEqual(notices, [{operation: 'unsupportedPhotoshopAction', name: 'newPlacedLayer'}]);

    await core.executeAsModal(async ({hostControl}) => {
        const suspension = await hostControl.suspendHistory({documentID: document.id, name: 'Try an action'});
        const results = await action.batchPlay([unsupportedEdit, {_obj: 'get', _target: [active('document')]}],
            {continueOnError: true});
        assert.equal(results[1].documentID, document.id);
        await hostControl.resumeHistory(suspension, false);
        await writePixel();
    });
    assert.equal(notices.length, 1);
    assert.equal(commits.length, 1);
    assert.deepEqual(Array.from(commits[0].subarray(0, 4)), resultPixel);
    // A discarded virtual preview also ends its preview-only delivery flag. The later real
    // write in the same modal is delivered once; the temporary preview never reaches the host.
    await core.executeAsModal(async ({hostControl}) => {
        const suspension = await hostControl.suspendHistory({documentID: document.id, name: 'Preview'});
        await writePixel();
        await hostControl.resumeHistory(suspension, false);
        assert.equal(commits.length, 1);
        await writePixel();
    });
    assert.equal(commits.length, 2);
    assert.deepEqual(Array.from(commits[1].subarray(0, 4)), resultPixel);
    console.log('Photoshop action metadata, batch error handling, and rollback passed.');
}

main().catch(error => { console.error(error); process.exitCode = 1; });
