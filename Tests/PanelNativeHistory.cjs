'use strict';
// Original regression for native history rollback (hostControl.resumeHistory(id, false)) in the
// native Photoshop workspace. It loads the production color picker and Photoshop SDK into a VM and
// drives them against an own stateful fake host. The fake keeps real document state: layer trees,
// kinds, generator settings, layer/pixel selection, layer pixels, Smart Object contents, and a
// raw-ID counter. Its checkpoints are full snapshots of that state.
//
// Host protocol under test (actionWorkspace commands, each carrying the operation's `transaction`):
//   begin                          -> {state, historyCheckpoints:true, result:{historyCheckpoints:true}}
//   checkpoint {checkpointID}      positive safe integer, not live, at most 32 live per workspace
//   restoreCheckpoint {checkpointID} -> {state}; consumes that checkpoint and every younger one
//   releaseCheckpoint {checkpointID} consumes that checkpoint only
// A host that does not advertise historyCheckpoints keeps the earlier refusal of rolled-back
// native mutations.
//
// Usage: node Tests/PanelNativeHistory.cjs [color-picker.js] [photoshop.js]
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const [pickerPath = require.resolve('../PanelRuntime/color-picker.js'),
    sdkPath = require.resolve('../PanelRuntime/photoshop.js')] = process.argv.slice(2);
const pickerSource = fs.readFileSync(pickerPath, 'utf8');
const sdkSource = fs.readFileSync(sdkPath, 'utf8');

const W = 2, H = 2;
const solid = (r, g, b, a = 255) => Uint8Array.from({length: W * H * 4}, (_, i) => [r, g, b, a][i % 4]);
const clone = value => structuredClone(value);
const plain = value => JSON.parse(JSON.stringify(value));
const bytes = value => Array.from(value);

const ORIGINAL_SETTINGS = {ink: [9, 9, 9], strength: 40};
function initialDocument({activeLayer = 3} = {}) {
    return {
        documentId: 0, name: 'Doc', width: W, height: H, resolution: 96, pixelSelection: null,
        layers: [
            {id: 3, name: 'Original', kind: 'Smart Object', visible: true, opacity: 1, blend: 'Normal', bounds: [0, 0, 2, 2],
                actionProperties: {generatorSettings: clone(ORIGINAL_SETTINGS)}, pixels: solid(9, 9, 9),
                contents: {layers: [{id: 5, name: 'Inside', kind: 'Pixel', visible: true, opacity: 1, blend: 'Normal',
                    bounds: [0, 0, 2, 2], pixels: solid(9, 9, 9)}]}},
            {id: 4, name: 'Backdrop', kind: 'Pixel', visible: true, opacity: 1, blend: 'Normal', bounds: [0, 0, 2, 2],
                pixels: solid(50, 60, 70)}
        ],
        activeLayer, selectedLayers: [activeLayer]
    };
}

// ---------------------------------------------------------------------------------------------
// Stateful fake host.
function createHost({checkpoints: supportsCheckpoints = true, hostCheckpoints = supportsCheckpoints, activeLayer = 3, answers = []} = {}) {
    const host = {
        persisted: initialDocument({activeLayer}), persistedNextRaw: 10,
        worker: null, owner: null, live: [], maxLive: 0, finishes: 0, aborts: 0,
        log: [], runtime: [], answers: answers.slice(), failRestore: false, readStash: null
    };
    const fail = message => { throw new Error(message); };
    const toLayerState = layer => ({id: layer.id, name: layer.name, kind: layer.kind, visible: layer.visible,
        opacity: layer.opacity, blend: layer.blend, bounds: layer.bounds,
        ...(layer.actionProperties ? {actionProperties: clone(layer.actionProperties)} : {}),
        ...(layer.children ? {children: layer.children.map(toLayerState)} : {})});
    const toState = doc => ({documentId: doc.documentId, name: doc.name, width: doc.width, height: doc.height,
        resolution: doc.resolution, layers: doc.layers.map(toLayerState), activeLayer: doc.activeLayer,
        selectedLayers: doc.selectedLayers.slice()});
    const activeDoc = () => host.worker.docs[host.worker.active];
    function findLayer(doc, id) {
        const walk = layers => {
            for (const layer of layers) {
                if (layer.id === id) return layer;
                const found = layer.children && walk(layer.children);
                if (found) return found;
            }
            return null;
        };
        return walk(doc.layers) ?? fail(`Fake host: unknown raw layer ${id} in document ${doc.documentId}.`);
    }
    function targetLayer(doc, target) {
        const ref = Array.isArray(target) ? target.find(item => item?._ref === 'layer') : null;
        if (!ref || (ref._enum === 'ordinal' && ref._value === 'targetEnum')) return findLayer(doc, doc.activeLayer);
        if (Number.isSafeInteger(ref._id)) return findLayer(doc, ref._id);
        return fail('Fake host: unsupported layer reference.');
    }
    function step(descriptor) {
        const worker = host.worker;
        const doc = activeDoc();
        const ok = (result = {}) => ({state: toState(activeDoc()), result});
        switch (descriptor._obj) {
        case 'set': {
            const [first] = descriptor._target ?? [];
            if (first?._property === 'generatorSettings') {
                const layer = findLayer(doc, descriptor._target[1]._id);
                layer.actionProperties = {...layer.actionProperties, generatorSettings: clone(descriptor.to)};
                return ok();
            }
            if (first?._ref === 'channel' && first._property === 'selection') {
                doc.pixelSelection = descriptor.to?._value === 'none' ? null : clone(descriptor.to);
                return ok();
            }
            const layer = targetLayer(doc, descriptor._target);
            const to = descriptor.to ?? {};
            if ('name' in to) layer.name = to.name;
            if ('visible' in to) layer.visible = to.visible;
            if ('opacity' in to) layer.opacity = to.opacity._value / 100;
            return ok();
        }
        case 'select': {
            const layer = targetLayer(doc, descriptor._target);
            doc.activeLayer = layer.id;
            doc.selectedLayers = [layer.id];
            return ok();
        }
        case 'fill': {
            const {red, grain, blue} = descriptor.color;
            targetLayer(doc, descriptor._target).pixels = solid(Math.round(red), Math.round(grain), Math.round(blue));
            return ok();
        }
        case 'rasterizeLayer': {
            const layer = targetLayer(doc, descriptor._target);
            layer.kind = 'Pixel';
            delete layer.contents;
            return ok({layers: [layer.id]});
        }
        case 'newPlacedLayer': {
            const layer = findLayer(doc, doc.activeLayer);
            if (layer.kind === 'Smart Object') fail('Fake host: the layer is already a Smart Object.');
            const inner = {...clone(layer), id: worker.nextRaw++};
            layer.kind = 'Smart Object';
            layer.contents = {layers: [inner]};
            return ok({layer: layer.id});
        }
        case 'placedLayerEditContents': {
            const layer = findLayer(doc, doc.activeLayer);
            if (layer.kind !== 'Smart Object') fail('Fake host: select a Smart Object to edit its contents.');
            const rawID = worker.nextDoc++;
            const layers = clone(layer.contents.layers);
            worker.docs[rawID] = {documentId: rawID, name: 'Contents', width: W, height: H, resolution: 96,
                pixelSelection: null, layers, activeLayer: layers[0].id, selectedLayers: [layers[0].id],
                parentDoc: worker.active, parentLayer: layer.id};
            worker.stack.push(worker.active);
            worker.active = rawID;
            return ok({document: rawID, parentLayer: layer.id});
        }
        case 'make': {
            const created = {id: worker.nextRaw++, name: descriptor.using?.name ?? 'Layer', kind: 'Pixel', visible: true,
                opacity: 1, blend: 'Normal', bounds: [0, 0, 2, 2], pixels: solid(0, 0, 0, 0)};
            doc.layers.unshift(created);
            doc.activeLayer = created.id;
            doc.selectedLayers = [created.id];
            return ok();
        }
        case 'close': {
            if (doc.parentDoc === undefined) fail('Fake host: the source document cannot close.');
            if (descriptor.saving?._value === 'yes') {
                const parentLayer = findLayer(worker.docs[doc.parentDoc], doc.parentLayer);
                parentLayer.contents = {layers: clone(doc.layers)};
                parentLayer.pixels = new Uint8Array(doc.layers.at(-1).pixels);
            }
            delete worker.docs[worker.active];
            worker.active = worker.stack.pop();
            return ok();
        }
        case 'get': return ok({});
        case 'failNow': return {state: toState(doc), result: {_obj: 'error', message: 'Own worker failure'}};
        default: return fail(`Fake host: unexpected action ${descriptor._obj}.`);
        }
    }
    function requireWorker(params) {
        if (!host.worker) fail(`Fake host: ${params.command} without an open workspace.`);
        assert.equal(params.transaction, host.owner, `${params.command} must carry the workspace owner`);
    }
    function snapshotWorker() { return clone(host.worker); }
    async function workspace(params) {
        const {command} = params;
        host.log.push([command, params.checkpointID ?? params.descriptor?._obj ?? params.descriptor?.to?.name]);
        switch (command) {
        case 'begin':
            if (host.worker) fail('Fake host: workspace began twice.');
            host.owner = params.transaction;
            host.worker = {docs: {0: clone(host.persisted)}, active: 0, stack: [], nextRaw: host.persistedNextRaw, nextDoc: 1};
            host.live = [];
            return {state: toState(activeDoc()), historyCheckpoints: hostCheckpoints,
                result: supportsCheckpoints ? {historyCheckpoints: true} : {}};
        case 'step':
            requireWorker(params);
            return step(params.descriptor);
        case 'readPixels': {
            requireWorker(params);
            const {documentID, layerID} = params.options;
            const doc = host.worker.docs[documentID] ?? fail('Fake host: unknown document for readPixels.');
            host.readStash = new Uint8Array(findLayer(doc, layerID ?? doc.activeLayer).pixels);
            return {width: W, height: H, components: 4};
        }
        case 'checkpoint': {
            requireWorker(params);
            if (!supportsCheckpoints) fail('Fake host: this worker does not support history checkpoints.');
            const id = params.checkpointID;
            if (!Number.isSafeInteger(id) || id < 1) fail('Fake host: a checkpoint ID must be a positive safe integer.');
            if (host.live.some(entry => entry.id === id)) fail('Fake host: that checkpoint ID is already live.');
            if (host.live.length >= 32) fail('Fake host: too many live history checkpoints.');
            host.live.push({id, snapshot: snapshotWorker()});
            host.maxLive = Math.max(host.maxLive, host.live.length);
            return true;
        }
        case 'restoreCheckpoint': {
            requireWorker(params);
            const index = host.live.findIndex(entry => entry.id === params.checkpointID);
            if (index < 0) fail('Fake host: unknown history checkpoint.');
            if (host.failRestore) fail('Own restore failure');
            host.worker = clone(host.live[index].snapshot);
            host.live.length = index;
            return {state: toState(activeDoc())};
        }
        case 'releaseCheckpoint': {
            requireWorker(params);
            const index = host.live.findIndex(entry => entry.id === params.checkpointID);
            if (index < 0) fail('Fake host: unknown history checkpoint.');
            host.live.splice(index, 1);
            return true;
        }
        case 'finish':
            requireWorker(params);
            if (host.worker.stack.length) fail('Fake host: Smart Object contents are still open.');
            host.persisted = clone(host.worker.docs[0]);
            host.persistedNextRaw = host.worker.nextRaw;
            host.worker = null;
            host.live = [];
            host.finishes++;
            return true;
        case 'abort':
            if (params.transaction !== host.owner) return true; // A stale owner is ignored.
            host.worker = null;
            host.live = [];
            host.aborts++;
            return true;
        default:
            return fail(`Fake host: unexpected workspace command ${command}.`);
        }
    }
    async function request(operation, params) {
        if (operation === 'actionRuntime') {
            host.runtime.push(params.phase + (params.reason ? ':' + params.reason : ''));
            if (params.message) host.runtime.push('message:' + params.message);
            return true;
        }
        if (operation === 'colorPicker') {
            const answer = host.answers.shift() ?? fail('Fake host: unexpected color picker.');
            host.log.push(['picker', answer.state]);
            return answer.state === 'chosen' ? {id: params.id, ...answer} : {id: params.id, state: 'cancelled'};
        }
        if (operation === 'unsupportedPhotoshopAction') { host.runtime.push('unsupported:' + params.name); return true; }
        assert.equal(operation, 'actionWorkspace');
        return workspace(params);
    }
    host.request = request;
    host.commands = name => host.log.filter(entry => entry[0] === name);
    host.workerLayer = (id, doc = 0) => findLayer(host.worker.docs[doc], id);
    host.persistedLayer = id => findLayer(host.persisted, id);
    return host;
}

function load(host, {editable = true} = {}) {
    const job = {
        width: W, height: H, request: host.request, nativeActions: true, persistentApply: true,
        ...(editable ? {editableLayer: {name: 'Original'}} : {}),
        pixels: async () => new Uint8Array(host.persisted.layers.find(l => l.id === host.persisted.activeLayer).pixels),
        readWorkspacePixels: async length => {
            assert.equal(host.readStash?.length, length);
            return host.readStash;
        },
        writeWorkspacePixels: async (data, location, owner) => {
            host.log.push(['writePixels', location.layerID]);
            assert.equal(owner, host.owner, 'pixel writes must carry the workspace owner');
            assert.ok(host.worker, 'pixel write without an open workspace');
            assert.equal(location.components, 4);
            const doc = host.worker.docs[location.documentID];
            host.workerLayer(location.layerID, location.documentID).pixels = new Uint8Array(data);
            return {state: {documentId: doc.documentId, name: doc.name, width: doc.width, height: doc.height,
                resolution: doc.resolution, activeLayer: doc.activeLayer, selectedLayers: doc.selectedLayers.slice(),
                layers: doc.layers.map(function strip(layer) {
                    const {pixels, contents, children, ...rest} = layer;
                    return {...clone(rest), ...(children ? {children: children.map(strip)} : {})};
                })}};
        },
        commit: async () => { throw new Error('A native Apply must not commit through the virtual path.'); }
    };
    const context = vm.createContext({Uint8Array, setTimeout, clearTimeout, setImmediate, pluginCraftJob: job});
    vm.runInContext(pickerSource, context, {filename: pickerPath});
    vm.runInContext(sdkSource, context, {filename: sdkPath});
    return context.pluginCraftPhotoshop;
}

// Descriptors.
const activeRef = {_ref: 'layer', _enum: 'ordinal', _value: 'targetEnum'};
const layerTarget = id => [id == null ? activeRef : {_ref: 'layer', _id: id}];
const rename = (name, id) => ({_obj: 'set', _target: layerTarget(id), to: {_obj: 'layer', name}});
const opacity = (value, id) => ({_obj: 'set', _target: layerTarget(id), to: {_obj: 'layer', opacity: {_unit: 'percentUnit', _value: value}}});
const fill = (red, grain, blue) => ({_obj: 'fill', using: {_enum: 'fillContents', _value: 'color'}, color: {_obj: 'RGBColor', red, grain, blue}});
const settings = (value, id) => ({_obj: 'set', _target: [{_property: 'generatorSettings'}, {_ref: 'layer', _id: id}], to: value});
const select = id => ({_obj: 'select', _target: [{_ref: 'layer', _id: id}], makeVisible: false});
const marquee = {_obj: 'set', _target: [{_ref: 'channel', _property: 'selection'}],
    to: {_obj: 'rectangle', top: {_unit: 'pixelsUnit', _value: 0}, left: {_unit: 'pixelsUnit', _value: 0},
        bottom: {_unit: 'pixelsUnit', _value: 1}, right: {_unit: 'pixelsUnit', _value: 1}}};
const pick = (red, grain, blue) => ({_obj: 'showColorPicker', _target: [{_ref: 'application'}], color: {_obj: 'RGBColor', red, grain, blue}});
const chosen = (red, green, blue) => ({state: 'chosen', red, green, blue});
const cancelled = {state: 'cancelled'};
const settingsGet = id => ({_obj: 'get', _target: [{_property: 'generatorSettings'}, {_ref: 'layer', _id: id}]});

async function play(ps, descriptors, options) {
    const results = await ps.action.batchPlay(descriptors, options);
    for (const [index, result] of results.entries()) {
        if (result?._obj === 'error' && descriptors[index]._obj !== 'showColorPicker') {
            throw new Error(`${descriptors[index]._obj} failed: ${result.message}`);
        }
    }
    return results;
}
async function layerPixels(ps, layerID) {
    const {imageData} = await ps.imaging.getPixels({layerID});
    return bytes(await imageData.getData());
}
function assertSucceeded(host) {
    assert.equal(host.runtime.some(entry => entry === 'failed' || entry.startsWith('message:')), false,
        'no failure may be reported: ' + JSON.stringify(host.runtime));
    assert.equal(host.runtime.at(-1), 'succeeded');
}
function assertUntouched(host) {
    const doc = initialDocument();
    for (const layer of doc.layers) {
        const now = host.persistedLayer(layer.id);
        assert.equal(now.name, layer.name);
        assert.equal(now.kind, layer.kind);
        assert.equal(now.opacity, layer.opacity);
        assert.deepEqual(bytes(now.pixels), bytes(layer.pixels));
    }
    assert.deepEqual(plain(host.persistedLayer(3).actionProperties.generatorSettings), ORIGINAL_SETTINGS);
}

// The preview a color-wheel plug-in would make before asking: recolor and re-tune the effect,
// rasterize it, mark a pixel selection, and select another layer.
async function previewEdits(ps, sourceID, backdropID, [r, g, b]) {
    await play(ps, [fill(r, g, b), settings({ink: [r, g, b], strength: 99}, sourceID),
        {_obj: 'rasterizeLayer', _target: [activeRef]}, opacity(35), marquee, select(backdropID)]);
}
// Inside the modal: the document must be back at its pre-preview state.
async function assertRestoredInModal(ps, host, source, {pixels = solid(9, 9, 9), settings: expected = ORIGINAL_SETTINGS, name = 'Original'} = {}) {
    const doc = ps.app.activeDocument;
    assert.equal(doc.activeLayers[0].id, source.id, 'the layer selection is restored');
    assert.equal(source.kind, ps.constants.LayerKind.SMARTOBJECT, 'the layer kind is restored');
    assert.equal(source.name, name);
    assert.equal(source.opacity, 100, 'layer settings are restored');
    assert.deepEqual(await layerPixels(ps, source.id), bytes(pixels), 'pixels are restored');
    const [read] = await play(ps, [settingsGet(source.id)]);
    assert.deepEqual(plain(read.generatorSettings), expected, 'generator settings are restored');
    assert.equal(host.worker.docs[0].pixelSelection, null, 'the pixel selection is restored');
    assert.equal(host.workerLayer(3).kind, 'Smart Object');
}

// ---------------------------------------------------------------------------------------------
const scenarios = [];
const scenario = (name, run) => scenarios.push({name, run});

scenario('preview, choose a color, roll back, then Apply the chosen RGBFloatColor once', async () => {
    const host = createHost({answers: [chosen(10.5, 20, 30)]});
    const ps = load(host);
    await ps.core.executeAsModal(async ({hostControl}) => {
        const doc = ps.app.activeDocument;
        const [source, backdrop] = doc.layers;
        const preview = await hostControl.suspendHistory({documentID: doc.id, name: 'Preview ink'});
        await previewEdits(ps, source.id, backdrop.id, [200, 0, 0]);
        assert.equal(source.kind, ps.constants.LayerKind.PIXEL, 'the preview really changed the document');
        const [picked] = await play(ps, [pick(200, 0, 0)]);
        await hostControl.resumeHistory(preview, false);
        await assertRestoredInModal(ps, host, source);
        const {red, grain, blue} = picked.RGBFloatColor;
        assert.deepEqual([red, grain, blue], [10.5, 20, 30]);
        const apply = await hostControl.suspendHistory({documentID: doc.id, name: 'Ink'});
        await play(ps, [fill(red, grain, blue), settings({ink: [red, grain, blue], strength: 40}, source.id)]);
        await hostControl.resumeHistory(apply, true);
    });
    assertSucceeded(host);
    assert.equal(host.finishes, 1, 'exactly one delivery');
    assert.ok(host.commands('checkpoint').length >= 1 && host.commands('restoreCheckpoint').length === 1);
    const source = host.persistedLayer(3);
    assert.deepEqual(bytes(source.pixels), bytes(solid(11, 20, 30)));
    assert.deepEqual(plain(source.actionProperties.generatorSettings), {ink: [10.5, 20, 30], strength: 40});
    assert.equal(source.kind, 'Smart Object');
    assert.equal(source.opacity, 1);
    assert.equal(host.persisted.activeLayer, 3);
    assert.equal(host.persisted.pixelSelection, null);
    assert.deepEqual(bytes(host.persistedLayer(4).pixels), bytes(solid(50, 60, 70)));
});

scenario('repeated chosen and cancelled previews keep only the last chosen Apply', async () => {
    const host = createHost({answers: [chosen(1, 2, 3), cancelled, chosen(100, 110, 120.4), cancelled]});
    const ps = load(host);
    await ps.core.executeAsModal(async ({hostControl}) => {
        const doc = ps.app.activeDocument;
        const [source, backdrop] = doc.layers;
        let color = null;
        for (let round = 0; round < 4; round++) {
            const preview = await hostControl.suspendHistory({documentID: doc.id, name: 'Preview ink'});
            await previewEdits(ps, source.id, backdrop.id, [round * 40, 5, 5]);
            const [reply] = await play(ps, [pick(round, 5, 5)]);
            await hostControl.resumeHistory(preview, false);
            await assertRestoredInModal(ps, host, source);
            if (reply._obj !== 'error') color = reply.RGBFloatColor;
            else assert.equal(reply.result, -128);
        }
        const apply = await hostControl.suspendHistory({documentID: doc.id, name: 'Ink'});
        await play(ps, [fill(color.red, color.grain, color.blue)]);
        await hostControl.resumeHistory(apply, true);
    });
    assertSucceeded(host);
    assert.equal(host.finishes, 1);
    assert.deepEqual(bytes(host.persistedLayer(3).pixels), bytes(solid(100, 110, 120)));
    assert.equal(host.persistedLayer(3).kind, 'Smart Object');
    assert.ok(host.maxLive <= 32);
});

scenario('a picker operation that only previews succeeds without delivery; the next Apply commits once', async () => {
    for (const answer of [chosen(10.5, 20, 30), cancelled]) {
        const host = createHost({answers: [answer]});
        const ps = load(host);
        const picked = await ps.core.executeAsModal(async ({hostControl}) => {
            const doc = ps.app.activeDocument;
            const [source, backdrop] = doc.layers;
            const preview = await hostControl.suspendHistory({documentID: doc.id, name: 'Preview ink'});
            await previewEdits(ps, source.id, backdrop.id, [250, 250, 0]);
            const [reply] = await play(ps, [pick(250, 250, 0)]);
            await hostControl.resumeHistory(preview, false);
            return reply;
        });
        assertSucceeded(host);
        assert.equal(host.finishes, 0, 'a rolled-back preview is not delivered');
        assert.equal(host.aborts, 1, 'its workspace is aborted');
        assertUntouched(host);
        if (answer.state !== 'chosen') { assert.equal(picked.result, -128); continue; }
        const {red, grain, blue} = picked.RGBFloatColor;
        host.runtime.length = 0;
        await ps.core.executeAsModal(() => play(ps, [fill(red, grain, blue)]));
        assertSucceeded(host);
        assert.equal(host.finishes, 1);
        assert.deepEqual(bytes(host.persistedLayer(3).pixels), bytes(solid(11, 20, 30)));
    }
});

scenario('a cancel the plug-in rethrows after rollback is a cancellation, not a failure', async () => {
    const host = createHost({answers: [cancelled]});
    const ps = load(host);
    await assert.rejects(ps.core.executeAsModal(async ({hostControl}) => {
        const doc = ps.app.activeDocument;
        const [source, backdrop] = doc.layers;
        const preview = await hostControl.suspendHistory({documentID: doc.id, name: 'Preview ink'});
        await previewEdits(ps, source.id, backdrop.id, [1, 1, 1]);
        const [reply] = await play(ps, [pick(1, 1, 1)]);
        await hostControl.resumeHistory(preview, false);
        throw new Error(reply.message);
    }), /cancel/i);
    assert.ok(host.runtime.includes('cancelled:userCancelled'), JSON.stringify(host.runtime));
    assert.equal(host.runtime.includes('failed'), false);
    assert.equal(host.finishes, 0);
    assertUntouched(host);
});

scenario('native edits made before a rolled-back scope survive', async () => {
    const host = createHost({answers: [chosen(7, 7, 7)]});
    const ps = load(host);
    await ps.core.executeAsModal(async ({hostControl}) => {
        const doc = ps.app.activeDocument;
        const [source] = doc.layers;
        await play(ps, [rename('Kept'), fill(80, 81, 82), settings({ink: [80, 81, 82], strength: 1}, source.id)]);
        const preview = await hostControl.suspendHistory({documentID: doc.id, name: 'Preview'});
        await play(ps, [rename('Preview'), fill(1, 2, 3), {_obj: 'rasterizeLayer', _target: [activeRef]}]);
        await play(ps, [pick(1, 2, 3)]);
        await hostControl.resumeHistory(preview, false);
        await assertRestoredInModal(ps, host, source, {name: 'Kept', pixels: solid(80, 81, 82), settings: {ink: [80, 81, 82], strength: 1}});
    });
    assertSucceeded(host);
    assert.equal(host.finishes, 1);
    const source = host.persistedLayer(3);
    assert.equal(source.name, 'Kept');
    assert.equal(source.kind, 'Smart Object');
    assert.deepEqual(bytes(source.pixels), bytes(solid(80, 81, 82)));
});

scenario('an inner commit inside an outer rollback is rolled back with it', async () => {
    const host = createHost();
    const ps = load(host);
    await ps.core.executeAsModal(async ({hostControl}) => {
        const doc = ps.app.activeDocument;
        const [source] = doc.layers;
        const outer = await hostControl.suspendHistory({documentID: doc.id, name: 'Outer'});
        await play(ps, [rename('Outer')]);
        const inner = await hostControl.suspendHistory({documentID: doc.id, name: 'Inner'});
        await play(ps, [fill(1, 2, 3)]);
        await hostControl.resumeHistory(inner, true);
        await play(ps, [opacity(20)]);
        await hostControl.resumeHistory(outer, false);
        await assertRestoredInModal(ps, host, source);
    });
    assertSucceeded(host);
    assert.equal(host.finishes, 0, 'nothing remains to deliver');
    assertUntouched(host);

    // The reverse: an inner rollback inside an outer commit keeps only the outer edits.
    const second = createHost();
    const ps2 = load(second);
    await ps2.core.executeAsModal(async ({hostControl}) => {
        const doc = ps2.app.activeDocument;
        const outer = await hostControl.suspendHistory({documentID: doc.id, name: 'Outer'});
        await play(ps2, [rename('Outer')]);
        const inner = await hostControl.suspendHistory({documentID: doc.id, name: 'Inner'});
        await play(ps2, [fill(1, 2, 3), rename('Inner')]);
        await hostControl.resumeHistory(inner, false);
        await play(ps2, [opacity(60)]);
        await hostControl.resumeHistory(outer, true);
    });
    assertSucceeded(second);
    assert.equal(second.finishes, 1);
    const layer = second.persistedLayer(3);
    assert.equal(layer.name, 'Outer');
    assert.equal(layer.opacity, 0.6);
    assert.deepEqual(bytes(layer.pixels), bytes(solid(9, 9, 9)));
});

scenario('unawaited suspend and resume take effect at their call', async () => {
    const host = createHost();
    const ps = load(host);
    await ps.core.executeAsModal(async ({hostControl}) => {
        const doc = ps.app.activeDocument;
        const before = ps.action.batchPlay([rename('Before')]);
        const suspended = hostControl.suspendHistory({documentID: doc.id, name: 'Call boundary'});
        const inside = ps.action.batchPlay([rename('Inside'), fill(1, 2, 3), opacity(30)]);
        const id = await suspended;
        const resumed = hostControl.resumeHistory(id, false);
        const after = ps.action.batchPlay([opacity(70)]);
        await Promise.all([before, inside, resumed, after]);
    });
    assertSucceeded(host);
    assert.equal(host.finishes, 1);
    const layer = host.persistedLayer(3);
    assert.equal(layer.name, 'Before', 'work queued before suspendHistory stays outside the scope');
    assert.equal(layer.opacity, 0.7, 'work queued after resumeHistory applies after the restore');
    assert.deepEqual(bytes(layer.pixels), bytes(solid(9, 9, 9)), 'work queued inside the scope is rolled back');
});

scenario('a suspension made right after an unawaited resume outlives that restore', async () => {
    const host = createHost();
    const ps = load(host);
    await ps.core.executeAsModal(async ({hostControl}) => {
        const doc = ps.app.activeDocument;
        const [source] = doc.layers;
        const a = await hostControl.suspendHistory({documentID: doc.id, name: 'A'});
        await play(ps, [rename('In A'), fill(1, 2, 3)]);
        const resumedA = hostControl.resumeHistory(a, false);
        const suspendedB = hostControl.suspendHistory({documentID: doc.id, name: 'B'});
        await resumedA;
        const b = await suspendedB;
        await play(ps, [rename('In B'), opacity(10)]);
        await hostControl.resumeHistory(b, false);
        await assertRestoredInModal(ps, host, source);
        await assert.rejects(hostControl.resumeHistory(a, false), /no longer active/i, 'an ended scope cannot resume again');
        await play(ps, [rename('Final')]);
    });
    assertSucceeded(host);
    assert.equal(host.finishes, 1);
    const layer = host.persistedLayer(3);
    assert.equal(layer.name, 'Final');
    assert.equal(layer.opacity, 1, 'B is rolled back');
    assert.deepEqual(bytes(layer.pixels), bytes(solid(9, 9, 9)), 'A is rolled back');
});

scenario('a discarded scope named Preview does not turn later real edits into a preview', async () => {
    const host = createHost();
    const ps = load(host);
    await ps.core.executeAsModal(async ({hostControl}) => {
        const doc = ps.app.activeDocument;
        const id = await hostControl.suspendHistory({documentID: doc.id, name: 'Preview'});
        await play(ps, [fill(200, 0, 0)]);
        await hostControl.resumeHistory(id, false);
        await play(ps, [fill(30, 40, 50)]);
    });
    assertSucceeded(host);
    assert.equal(host.finishes, 1, 'the real edit after the discarded preview is delivered');
    assert.deepEqual(bytes(host.persistedLayer(3).pixels), bytes(solid(30, 40, 50)));
});

scenario('native putPixels inside a rolled-back scope is restored; earlier writes survive', async () => {
    for (const earlierWrite of [false, true]) {
        const host = createHost();
        const ps = load(host);
        await ps.core.executeAsModal(async ({hostControl}) => {
            const doc = ps.app.activeDocument;
            const [source] = doc.layers;
            const write = async color => ps.imaging.putPixels({documentID: doc.id, layerID: source.id,
                imageData: await ps.imaging.createImageDataFromBuffer(color, {width: W, height: H, components: 4})});
            if (earlierWrite) await write(solid(5, 5, 5));
            const id = await hostControl.suspendHistory({documentID: doc.id, name: 'Pixel preview'});
            await write(solid(1, 2, 3));
            assert.deepEqual(await layerPixels(ps, source.id), bytes(solid(1, 2, 3)));
            await hostControl.resumeHistory(id, false);
            assert.deepEqual(await layerPixels(ps, source.id), bytes(earlierWrite ? solid(5, 5, 5) : solid(9, 9, 9)));
        });
        assertSucceeded(host);
        assert.ok(host.commands('writePixels').length >= 1);
        assert.equal(host.finishes, earlierWrite ? 1 : 0);
        assert.deepEqual(bytes(host.persistedLayer(3).pixels), bytes(earlierWrite ? solid(5, 5, 5) : solid(9, 9, 9)));
    }
});

scenario('contents open/edit/close is restored; handles made after the checkpoint stay invalid', async () => {
    for (const closeFirst of [true, false]) {
        const host = createHost();
        const ps = load(host);
        await ps.core.executeAsModal(async ({hostControl}) => {
            const doc = ps.app.activeDocument;
            const [source, backdrop] = doc.layers;
            const id = await hostControl.suspendHistory({documentID: doc.id, name: 'Edit contents'});
            await play(ps, [{_obj: 'placedLayerEditContents'}]);
            const contents = ps.app.activeDocument;
            assert.notEqual(contents.id, doc.id);
            const inside = contents.layers[0];
            assert.equal(inside.name, 'Inside');
            const made = await contents.createPixelLayer({name: 'Scratch'});
            await play(ps, [fill(200, 100, 0)]);
            await play(ps, [rename('Edited inside', inside.id)]);
            if (closeFirst) {
                await contents.close(ps.constants.SaveOptions.SAVECHANGES);
                assert.equal(ps.app.activeDocument.id, doc.id);
                assert.deepEqual(bytes(host.workerLayer(3).pixels), bytes(solid(9, 9, 9)), 'the bottom contents layer is unchanged');
                assert.equal(host.workerLayer(3).contents.layers.length, 2, 'the saved contents reached the Smart Object');
            }
            await hostControl.resumeHistory(id, false);
            assert.equal(ps.app.activeDocument.id, doc.id, 'the source document is active again');
            assert.equal(ps.app.documents.length, 1, 'the contents document is gone');
            assert.equal(host.worker.stack.length, 0);
            assert.deepEqual(plain(host.workerLayer(3).contents), plain(initialDocument().layers[0].contents));
            assert.throws(() => contents.name, /closed|unavailable/i, 'a contents document opened after the checkpoint is invalid');
            assert.throws(() => inside.name, /unavailable/i, 'its layer handles are invalid');
            assert.throws(() => made.name, /unavailable/i);
            assert.equal(source.name, 'Original', 'a handle from before the checkpoint survives');
            assert.equal(backdrop.name, 'Backdrop');
            await assertRestoredInModal(ps, host, source);
            // The restored workspace still accepts new native work on the source document.
            await play(ps, [rename('After')]);
            assert.equal(source.name, 'After');
        });
        assertSucceeded(host);
        assert.equal(host.finishes, 1);
        assert.equal(host.persistedLayer(3).name, 'After');
        assert.deepEqual(plain(host.persistedLayer(3).contents), plain(initialDocument().layers[0].contents));
    }
});

scenario('raw IDs reused after a restore never revive rolled-back layer or document handles', async () => {
    const host = createHost();
    const ps = load(host);
    await ps.core.executeAsModal(async ({hostControl}) => {
        const doc = ps.app.activeDocument;
        const [source] = doc.layers;
        const id = await hostControl.suspendHistory({documentID: doc.id, name: 'Temporary'});
        const temporary = await doc.createPixelLayer({name: 'Temporary'});
        await play(ps, [select(source.id), {_obj: 'placedLayerEditContents'}]);
        const temporaryContents = ps.app.activeDocument;
        await hostControl.resumeHistory(id, false);
        // The fake restores its raw-ID counters: these reuse the rolled-back raw IDs.
        const real = await doc.createPixelLayer({name: 'Real'});
        assert.notEqual(real.id, temporary.id, 'a new layer never takes a rolled-back public ID');
        assert.throws(() => temporary.name, /unavailable/i, 'the rolled-back layer handle stays invalid');
        await play(ps, [select(source.id), {_obj: 'placedLayerEditContents'}]);
        const reopened = ps.app.activeDocument;
        assert.notEqual(reopened.id, temporaryContents.id);
        assert.throws(() => temporaryContents.name, /closed|unavailable/i);
        assert.equal(reopened.layers[0].name, 'Inside');
        await reopened.close(ps.constants.SaveOptions.DONOTSAVECHANGES);
    });
    assertSucceeded(host);
    assert.equal(host.finishes, 1);
    assert.deepEqual(host.persisted.layers.map(layer => layer.name), ['Real', 'Original', 'Backdrop']);
});

scenario('a scope opened before the workspace begins is checkpointed lazily', async () => {
    const host = createHost({activeLayer: 4});
    const ps = load(host, {editable: false});
    await ps.core.executeAsModal(async ({hostControl}) => {
        const id = await hostControl.suspendHistory({documentID: ps.app.activeDocument.id, name: 'Before begin'});
        assert.equal(host.commands('begin').length, 0);
        await play(ps, [{_obj: 'newPlacedLayer'}, rename('Converted')]);
        assert.equal(host.workerLayer(4).kind, 'Smart Object');
        await hostControl.resumeHistory(id, false);
        assert.equal(host.workerLayer(4).kind, 'Pixel');
        assert.equal(host.workerLayer(4).name, 'Backdrop');
        assert.equal(ps.app.activeDocument.activeLayers[0].kind, ps.constants.LayerKind.PIXEL);
    });
    assertSucceeded(host);
    assert.equal(host.finishes, 0);
    assertUntouched(host);

    // After that rollback the same workspace still delivers outside work once.
    const second = createHost({activeLayer: 4});
    const ps2 = load(second, {editable: false});
    await ps2.core.executeAsModal(async ({hostControl}) => {
        const id = await hostControl.suspendHistory({documentID: ps2.app.activeDocument.id, name: 'Before begin'});
        await play(ps2, [{_obj: 'newPlacedLayer'}, rename('Preview')]);
        await hostControl.resumeHistory(id, false);
        await play(ps2, [{_obj: 'newPlacedLayer'}, rename('Final')]);
    });
    assertSucceeded(second);
    assert.equal(second.finishes, 1);
    assert.equal(second.persistedLayer(4).kind, 'Smart Object');
    assert.equal(second.persistedLayer(4).name, 'Final');
});

scenario('many sequential scopes stay within 32 live checkpoints', async () => {
    const host = createHost();
    const ps = load(host);
    await ps.core.executeAsModal(async ({hostControl}) => {
        const doc = ps.app.activeDocument;
        // Committed scopes release their checkpoints; without that, 40 commits exceed the bound.
        for (let index = 0; index < 50; index++) {
            const id = await hostControl.suspendHistory({documentID: doc.id, name: 'Step ' + index});
            await play(ps, [rename('Name ' + index)]);
            await hostControl.resumeHistory(id, index < 40);
        }
    });
    assertSucceeded(host);
    assert.ok(host.maxLive <= 32, 'live checkpoints: ' + host.maxLive);
    assert.equal(host.finishes, 1);
    assert.equal(host.persistedLayer(3).name, 'Name 39');
});

scenario('a restore failure is never delivered and keeps its cause', async () => {
    const host = createHost();
    const ps = load(host);
    host.failRestore = true;
    await assert.rejects(ps.core.executeAsModal(async ({hostControl}) => {
        const doc = ps.app.activeDocument;
        const id = await hostControl.suspendHistory({documentID: doc.id, name: 'Preview'});
        await play(ps, [rename('Preview'), fill(1, 2, 3)]);
        await hostControl.resumeHistory(id, false).catch(() => {});
        await ps.action.batchPlay([rename('After')]).catch(() => {});
    }), /Own restore failure/);
    assert.equal(host.finishes, 0, 'a failed restore must never deliver');
    assert.equal(host.commands('abort').length, 1);
    assert.equal(host.log.at(-1)[0], 'abort');
    assert.ok(host.runtime.includes('failed'));
    assert.ok(host.runtime.some(entry => entry.startsWith('message:') && entry.includes('Own restore failure')), JSON.stringify(host.runtime));
    assertUntouched(host);
});

scenario('a native step failure keeps its first cause across rollback, successful or not', async () => {
    for (const failRestore of [false, true]) {
        const host = createHost();
        const ps = load(host);
        host.failRestore = failRestore;
        await assert.rejects(ps.core.executeAsModal(async ({hostControl}) => {
            const doc = ps.app.activeDocument;
            const id = await hostControl.suspendHistory({documentID: doc.id, name: 'Failing preview'});
            await ps.action.batchPlay([rename('Preview')]);
            const [failure] = await ps.action.batchPlay([{_obj: 'failNow'}]);
            assert.equal(failure._obj, 'error');
            await hostControl.resumeHistory(id, false).catch(() => {});
        }), /Own worker failure/);
        assert.equal(host.finishes, 0);
        assert.equal(host.log.at(-1)[0], 'abort');
        assert.ok(host.runtime.some(entry => entry === 'message:Own worker failure'), JSON.stringify(host.runtime));
        assert.equal(host.runtime.some(entry => entry.includes('Own restore failure') || entry.includes('rolled back')), false);
        assertUntouched(host);
    }
});

scenario('a host without historyCheckpoints keeps the earlier refusal and gets no checkpoint commands', async () => {
    const host = createHost({checkpoints: false, answers: [chosen(10.5, 20, 30)]});
    const ps = load(host);
    await assert.rejects(ps.core.executeAsModal(async ({hostControl}) => {
        const doc = ps.app.activeDocument;
        const id = await hostControl.suspendHistory({documentID: doc.id, name: 'Preview'});
        await play(ps, [fill(1, 2, 3)]);
        await hostControl.resumeHistory(id, false);
    }), /rolled back its history/);
    assert.equal(host.finishes, 0);
    // A read-only chooser scope still succeeds there.
    const picked = await ps.core.executeAsModal(async ({hostControl}) => {
        const id = await hostControl.suspendHistory({documentID: ps.app.activeDocument.id, name: 'Choose'});
        const [reply] = await play(ps, [pick(1, 2, 3)]);
        await hostControl.resumeHistory(id, false);
        return reply;
    });
    assert.deepEqual(plain(picked.RGBFloatColor), {_obj: 'RGBColor', red: 10.5, grain: 20, blue: 30});
    assert.equal(host.runtime.at(-1), 'succeeded');
    assert.equal(host.log.some(([command]) => /checkpoint/i.test(command)), false);
    assertUntouched(host);
});

scenario('both host and worker must support checkpoints; mixed versions keep commit-only scopes working', async () => {
    for (const options of [{checkpoints: true, hostCheckpoints: false}, {checkpoints: false, hostCheckpoints: true}]) {
        const host = createHost(options);
        const ps = load(host);
        await ps.core.executeAsModal(async ({hostControl}) => {
            const id = await hostControl.suspendHistory({documentID: ps.app.activeDocument.id, name: 'Committed edit'});
            await play(ps, [rename('Committed safely')]);
            await hostControl.resumeHistory(id, true);
        });
        assert.equal(host.persistedLayer(3).name, 'Committed safely');
        assert.equal(host.finishes, 1);
        assert.equal(host.log.some(([command]) => /checkpoint/i.test(command)), false);
        assertSucceeded(host);
    }
});

scenario('handles first read inside a discarded scope keep identity for layers that already existed', async () => {
    const host = createHost();
    const ps = load(host);
    await ps.core.executeAsModal(async ({hostControl}) => {
        const doc = ps.app.activeDocument;
        const id = await hostControl.suspendHistory({documentID: doc.id, name: 'Read old layer'});
        const oldLayer = doc.layers[1];
        await play(ps, [rename('Temporary name', oldLayer.id)]);
        await hostControl.resumeHistory(id, false);
        assert.equal(doc.layers[1], oldLayer);
        assert.equal(oldLayer.name, 'Backdrop');
        await play(ps, [rename('Kept name', oldLayer.id)]);
    });
    assert.equal(host.persistedLayer(4).name, 'Kept name');
    assert.equal(host.finishes, 1);
    assertSucceeded(host);
});

// ---------------------------------------------------------------------------------------------
let finished = false;
const watchdog = setTimeout(() => {
    console.error('PanelNativeHistory timed out.');
    process.exit(1);
}, 60_000);
(async () => {
    let failures = 0;
    for (const {name, run} of scenarios) {
        const timeout = new Promise((_, reject) => setTimeout(() => reject(new Error('scenario timed out')), 10_000).unref());
        try {
            await Promise.race([run(), timeout]);
            console.log('ok   - ' + name);
        } catch (error) {
            failures++;
            console.error('FAIL - ' + name + '\n       ' + String(error?.stack ?? error).split('\n').slice(0, 4).join('\n       '));
        }
    }
    finished = true;
    clearTimeout(watchdog);
    if (failures) {
        console.error(`PanelNativeHistory: ${failures} of ${scenarios.length} scenarios failed.`);
        process.exitCode = 1;
    } else {
        console.log(`PanelNativeHistory: all ${scenarios.length} scenarios passed.`);
    }
})().catch(error => { console.error(error); process.exitCode = 1; });
// A check awaiting a promise that never settles leaves Node nothing to run; it would exit 0.
process.on('exit', () => {
    if (!finished && !process.exitCode) {
        console.error('PanelNativeHistory stopped before every scenario finished.');
        process.exitCode = 1;
    }
});
