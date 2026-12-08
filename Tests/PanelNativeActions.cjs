'use strict';

const assert = require('node:assert/strict');
const { webcrypto } = require('node:crypto');
const fs = require('node:fs');
const vm = require('node:vm');

const source = Uint8Array.from([240, 20, 10, 255, 42, 7, 18, 192, 0, 0, 0, 0, 4, 10, 64, 128]);
const pixel = { id: 7, name: 'Original', kind: 'Pixel', visible: true, opacity: 1, blend: 'Normal', bounds: [0, 0, 2, 2] };
const root = { documentId: 41, name: 'Original document', width: 2, height: 2, resolution: 96, layers: [pixel],
    activeLayer: 7, selectedLayers: [7] };
const child = { ...root, documentId: 42, name: 'Smart Object contents' };
const documentRef = _id => ({_ref: 'document', _id});
const layerRef = _id => ({_ref: 'layer', _id});
const active = _ref => ({_ref, _enum: 'ordinal', _value: 'targetEnum'});
const copy = value => JSON.parse(JSON.stringify(value));

async function checkEditableCapturePixels() {
    const rgba = Uint8Array.of(200, 20, 30, 255);
    const context = vm.createContext({Uint8Array, setTimeout, pluginCraftJob: {
        width: 1, height: 1, nativeActions: true, editableLayer: {name: 'Own'}, pixels: async () => rgba
    }});
    vm.runInContext(fs.readFileSync(require.resolve('../PanelRuntime/photoshop.js'), 'utf8'), context);
    const {app, imaging} = context.pluginCraftPhotoshop;
    const layer = app.activeDocument.activeLayers[0];
    const read = async () => (await imaging.getPixels()).imageData.getData();
    assert.deepEqual(await read(), rgba);
    layer.visible = false;
    assert.deepEqual(await read(), Uint8Array.of(0, 0, 0, 0));
    layer.visible = true;
    layer.opacity = 40;
    assert.deepEqual(await read(), Uint8Array.of(200, 20, 30, 102));
}

async function checkNativeResultIDs() {
    const original = {...pixel, id: 3, kind: 'Smart Object'};
    const sibling = {...pixel, id: 2, name: 'Sibling'};
    const first = {...pixel, id: 5, name: 'First copy'};
    const second = {...pixel, id: 4, name: 'Second copy'};
    const state = layers => ({...root, documentId: 0, activeLayer: layers[0].id,
        selectedLayers: layers.slice(0, 2).map(layer => layer.id), layers});
    const copied = state([first, second, original, sibling]);
    async function request(operation, {command, descriptor}) {
        if (operation === 'actionRuntime') return true;
        assert.equal(operation, 'actionWorkspace');
        if (command === 'begin') return {state: state([original, sibling])};
        if (command === 'finish') return {capturedSource: true};
        if (command === 'abort') return true;
        assert.equal(command, 'step');
        switch (descriptor._obj) {
        case 'copyToLayer': return {state: copied, result: {layers: [first.id, second.id]}};
        case 'rasterizeLayer': return {state: copied, result: {layers: [first.id]}};
        case 'make': return {state: copied, result: {layer: first.id, to: second.id, copy: true}};
        case 'placedLayerEditContents': return {state: {...child, documentId: 1}, result: {document: 1, parentLayer: first.id}};
        case 'close': return {state: copied, result: {layers: 2}};
        default: throw new Error('Unexpected action ' + descriptor._obj);
        }
    }
    const context = vm.createContext({Uint8Array, setTimeout, pluginCraftJob: {
        width: 2, height: 2, nativeActions: true, persistentApply: true, editableLayer: {name: original.name}, request
    }});
    vm.runInContext(fs.readFileSync(require.resolve('../PanelRuntime/photoshop.js'), 'utf8'), context);
    const {action, app, core} = context.pluginCraftPhotoshop;
    const edit = async descriptor => (await action.batchPlay([descriptor]))[0];
    const name = id => action.batchPlay([{_obj: 'get', _target: [layerRef(id)]}], {synchronousExecution: true})[0].name;
    await core.executeAsModal(async () => {
        const copies = await edit({_obj: 'copyToLayer'});
        // Both raw IDs are valid public IDs for the opposite copy.
        const [a, b] = app.activeDocument.layers;
        assert.deepEqual([a.id, b.id], [second.id, first.id]);
        assert.deepEqual(Array.from(copies.layers, name), [first.name, second.name]);
        const rasterized = await edit({_obj: 'rasterizeLayer', _target: [active('layer')]});
        assert.deepEqual(Array.from(rasterized.layers, name), [first.name]);
        const mask = ordinal => ({_ref: [{_ref: 'channel', _enum: 'channel', _value: 'mask'},
            {_ref: 'layer', _enum: 'ordinal', _value: ordinal}]});
        const transfer = await edit({_obj: 'make', new: {_class: 'channel'}, duplicate: true,
            at: mask('backwardEnum'), using: mask('targetEnum')});
        assert.deepEqual([name(transfer.layer), name(transfer.to), transfer.copy], [first.name, second.name, true]);
        const opened = await edit({_obj: 'placedLayerEditContents'});
        assert.equal(opened.document, 1, 'document is the worker tab index');
        assert.notEqual(opened.document, app.activeDocument.id);
        const closed = await edit({_obj: 'close'});
        assert.equal(closed.layers, 2, 'a numeric layer count is not a layer ID');
        assert.equal(name(opened.parentLayer), first.name);
    });
}

async function checkRetainedEditableLayer() {
    // Original synthetic fixture. Reopening the selected result renumbers worker IDs.
    // A sibling and a contents document deliberately have the same layer name.
    let current, main, committedLayer, refuseFinish = false;
    let nextRawID = 60;
    const writes = [], finishes = [], notices = [], documentActions = [];
    const nativePixels = Uint8Array.from(source, byte => 255 - byte);
    function snapshot(base, layers) {
        return {...base, layers, activeLayer: layers[0].id, selectedLayers: [layers[0].id]};
    }
    async function request(operation, {command, descriptor, options}) {
        if (operation === 'actionRuntime') return true;
        assert.equal(operation, 'actionWorkspace');
        switch (command) {
        case 'begin': {
            const selected = {...(committedLayer ?? pixel), id: nextRawID++};
            main = current = snapshot(root, [selected, {...pixel, name: selected.name, id: nextRawID++}]);
            return {state: current};
        }
        case 'step': {
            const selected = current.layers.find(layer => layer.id === current.activeLayer);
            if (descriptor._obj === 'newPlacedLayer') {
                const converted = {...selected, kind: 'Smart Object', id: nextRawID++, visible: false, blend: 'multiply',
                    hasMask: true, bounds: [1, 0, 1, 2], actionProperties: {fillOpacity: 128}};
                current = main = snapshot(main, [converted, ...main.layers.filter(layer => layer !== selected)]);
                return {state: current, result: {layer: converted.id}};
            }
            if (descriptor._obj === 'placedLayerEditContents') {
                current = snapshot(child, [{...pixel, name: selected.name, id: selected.id}]);
                return {state: current, result: {parentLayer: selected.id}};
            }
            if (['make', 'save', 'close'].includes(descriptor._obj)) {
                documentActions.push([current.documentId, descriptor._obj]);
            }
            if (descriptor._obj === 'make') {
                const created = {...pixel, name: descriptor.using.name, id: nextRawID++,
                    kind: descriptor.using._obj === 'layerSection' ? 'Group' : 'Pixel'};
                current = snapshot(current, [created, ...current.layers]);
                return {state: current};
            }
            if (descriptor._obj === 'save') return {state: current};
            if (descriptor._obj === 'close') {
                current = main;
                return {state: main};
            }
            const [target] = descriptor._target;
            assert.deepEqual(copy(descriptor._target), [layerRef(target._id)]);
            const layer = current.layers.find(row => row.id === target._id);
            assert.ok(layer, 'the worker received an unknown raw layer ID');
            if (descriptor._obj === 'delete') {
                current = main = snapshot(main, main.layers.filter(row => row !== layer));
            } else if (descriptor._obj === 'set') {
                if ('name' in descriptor.to) {
                    writes.push([current.documentId, layer.id, descriptor.to.name]);
                    layer.name = descriptor.to.name;
                }
                if ('opacity' in descriptor.to) layer.opacity = descriptor.to.opacity._value / 100;
            } else {
                assert.equal(descriptor._obj, 'select');
                return {state: current, result: {layer: layer.id, selected: [layer.id]}};
            }
            return {state: current};
        }
        case 'readPixels':
            assert.equal(options.documentID, main.documentId);
            assert.equal(options.layerID, main.activeLayer);
            return {width: 2, height: 2, components: 4, sourceBounds: {left: 0, top: 0, right: 2, bottom: 2}};
        case 'finish':
            if (refuseFinish) throw new Error('Original fixture refused delivery');
            assert.equal(current, main);
            committedLayer = copy(main.layers.find(row => row.id === main.activeLayer));
            finishes.push(committedLayer.name);
            if (committedLayer.kind === 'Smart Object') {
                return {editableLayer: {name: committedLayer.name, editorDestinationKey: 'retained fixture destination'}};
            }
            committedLayer = null;
            return {capturedSource: true};
        case 'abort': return true;
        default: throw new Error('Unexpected workspace request ' + command);
        }
    }
    const context = vm.createContext({Uint8Array, setTimeout, window: {}, pluginCraftJob: {
        width: 2, height: 2, layerName: pixel.name, nativeActions: true, persistentApply: true, request,
        pixels: async () => source, readWorkspacePixels: async () => nativePixels
    }});
    vm.runInContext(fs.readFileSync(require.resolve('../PanelRuntime/photoshop.js'), 'utf8'), context);
    const {action, app, core, imaging} = context.pluginCraftPhotoshop;
    const doc = app.activeDocument;
    const capture = doc.activeLayers[0];
    const edit = async descriptor => {
        const [reply] = await action.batchPlay([descriptor]);
        if (reply._obj === 'error') throw new Error(reply.message);
        return reply;
    };
    const rename = (id, name) => edit({_obj: 'set', _target: [layerRef(id)], to: {_obj: 'layer', name}});
    const get = id => action.batchPlay([{_obj: 'get', _target: [layerRef(id)]}], {synchronousExecution: true})[0];
    await action.addNotificationListener(['select'], (_, descriptor) => notices.push(descriptor.layerID[0]));
    let effect, contents, returnedID, undelivered;
    function checkProperties(opacity) {
        const result = get(effect.id);
        assert.equal(effect.opacity, opacity);
        assert.equal(result.opacity, Math.round(opacity * 255 / 100));
        assert.equal(effect.visible, false);
        assert.equal(result.visible, false);
        assert.equal(effect.blendMode, 'multiply');
        assert.equal(result.mode._value, 'multiply');
        assert.equal(effect.bounds.left, 1);
        assert.equal(result.bounds.left._value, 1);
        assert.equal(result.hasUserMask, true);
        assert.equal(result.fillOpacity, 128);
    }
    await core.executeAsModal(async () => {
        const converted = await edit({_obj: 'newPlacedLayer'});
        effect = doc.activeLayers[0];
        returnedID = converted.layer;
        effect.opacity = 40;
        await rename(returnedID, 'Own editable result');
        assert.equal(converted.layerID, effect.id);
        const opened = await edit({_obj: 'placedLayerEditContents'});
        contents = app.activeDocument.activeLayers[0];
        assert.equal(opened.parentLayer, effect.id);
        const nested = app.activeDocument;
        assert.equal((await nested.createPixelLayer({name: 'Own child pixels'})).name, 'Own child pixels');
        assert.equal((await nested.createLayerGroup({name: 'Own child group'})).name, 'Own child group');
        await nested.save();
        await nested.close();
        assert.deepEqual(documentActions, ['make', 'make', 'save', 'close'].map(action => [child.documentId, action]));
    });
    assert.equal(returnedID, effect.id);
    assert.equal(notices.at(-1), effect.id);
    assert.throws(() => capture.name, /unavailable/);
    assert.equal(get(effect.id).name, effect.name);
    checkProperties(40);
    assert.deepEqual(await (await imaging.getPixels()).imageData.getData(), source);
    await assert.rejects(imaging.getPixels({layerID: effect.id}), /executeAsModal/);

    await Promise.all(['Queued A', 'Queued B'].map(name => core.executeAsModal(async () => {
        assert.equal(doc.activeLayers[0], effect);
        const previousOpacity = name === 'Queued A' ? 40 : 60;
        checkProperties(previousOpacity);
        assert.equal(get(returnedID).layerID, effect.id);
        doc.activeLayers = [effect];
        const selected = await edit({_obj: 'select', _target: [layerRef(effect.id)]});
        assert.deepEqual([selected.layer, ...selected.selected], [effect.id, effect.id]);
        effect.name = name;
        effect.opacity = name === 'Queued A' ? 60 : 80;
        const read = await imaging.getPixels({documentID: doc.id, layerID: returnedID});
        assert.deepEqual(await read.imageData.getData(), nativePixels);
        assert.equal(effect.name, name);
        context.window.event = {isTrusted: true, type: 'click'};
        try {
            assert.equal(doc.activeLayers[0], effect);
            checkProperties(previousOpacity);
        } finally { delete context.window.event; }
    })));
    checkProperties(80);
    effect.opacity = 70;
    // Explicit virtual edits apply to the captured pixels independently of the
    // native Smart Object's hidden visibility and its committed 80% opacity.
    assert.equal((await (await imaging.getPixels()).imageData.getData())[3], 179);
    await assert.rejects(core.executeAsModal(() => {}), /before editing the captured image/);
    effect.opacity = 80;
    assert.deepEqual(finishes, ['Own editable result', 'Queued A', 'Queued B']);
    assert.equal(new Set(writes.map(([, id]) => id)).size, 3, 'each Apply addressed a newly assigned worker ID');

    const editsBefore = writes.length;
    for (const method of ['createPixelLayer', 'createLayerGroup', 'save', 'close']) {
        const before = documentActions.length;
        await assert.rejects(core.executeAsModal(async () => {
            await Promise.all([edit({_obj: 'placedLayerEditContents'}), doc[method]()]);
        }), /document.*no longer active/, method);
        assert.equal(documentActions.length, before, method + ' must not reach the child');
    }
    await assert.rejects(core.executeAsModal(async () => {
        const opening = edit({_obj: 'placedLayerEditContents'});
        effect.name = 'Wrong document';
        await opening;
    }), /document.*no longer active/);
    await assert.rejects(core.executeAsModal(async () => {
        const deleting = effect.delete();
        effect.name = 'Deleted layer';
        await deleting;
    }), /referenced native layer is unavailable/);
    for (const stale of [contents, capture]) {
        await assert.rejects(core.executeAsModal(() => rename(stale.id, 'Wrong same-name layer')), /unavailable/);
    }
    // A new editable candidate is visible inside this operation but delivery fails.
    refuseFinish = true;
    await assert.rejects(core.executeAsModal(async () => {
        await effect.delete();
        await edit({_obj: 'newPlacedLayer'});
        undelivered = doc.activeLayers[0];
    }), /refused delivery/);
    refuseFinish = false;
    assert.throws(() => undelivered.name, /unavailable/);
    await assert.rejects(core.executeAsModal(() => rename(undelivered.id, 'Undelivered')), /unavailable/);
    assert.equal(writes.length, editsBefore);
    assert.equal(finishes.length, 3);
    assert.equal(effect.name, 'Queued B');

    // Commit a true replacement at the same name, then finish on pixels to return to the capture.
    let replacement;
    await core.executeAsModal(async () => {
        await effect.delete();
        await edit({_obj: 'newPlacedLayer'});
        replacement = doc.activeLayers[0];
    });
    assert.equal(replacement.name, 'Queued B');
    assert.throws(() => effect.name, /unavailable/);
    await assert.rejects(core.executeAsModal(() => rename(effect.id, 'Obsolete root')), /unavailable/);
    await core.executeAsModal(() => replacement.delete());
    assert.throws(() => replacement.name, /unavailable/);
    assert.equal(doc.activeLayers[0].id, capture.id);
    assert.equal(doc.activeLayers[0], capture);
    assert.equal(capture.opacity, 100);
    assert.equal(capture.visible, true);
    assert.equal(capture.blendMode, 'normal');
    assert.deepEqual(await (await imaging.getPixels({layerID: capture.id})).imageData.getData(), source);
}

async function checkReservedEditableDestination() {
    const key = 'fixture editor destination';
    const cases = [
        {name: 'open editable', opened: true, before: key, after: key, bound: true},
        {name: 'created editable', created: true, before: key, after: key, bound: true},
        {name: 'changed destination', opened: true, before: key, after: 'different destination'},
        {name: 'interactive reservation', opened: true, before: key, after: key, interactive: true},
        {name: 'virtual composite', opened: true},
        {name: 'lost destination', opened: true, before: key},
        {name: 'captured pixel', after: key}
    ];
    for (const scenario of cases) {
        let nextRaw = 40;
        let delivered = {...pixel, kind: scenario.opened ? 'Smart Object' : 'Pixel'};
        let main, current, ackKey = scenario.before;
        let rebuilding = false, acknowledge, release;
        const acknowledged = new Promise(resolve => { acknowledge = resolve; });
        const held = new Promise(resolve => { release = resolve; });
        const targeted = [];
        const hostState = (base, rows) => ({...base, layers: rows, activeLayer: rows[0].id, selectedLayers: [rows[0].id]});
        async function request(operation, {command, descriptor, options, phase}) {
            if (operation === 'actionRuntime') {
                if (rebuilding && phase === 'succeeded') {
                    rebuilding = false;
                    acknowledge();
                    await held;
                }
                return true;
            }
            assert.equal(operation, 'actionWorkspace');
            switch (command) {
            case 'begin':
                main = current = hostState(root, [{...delivered, id: nextRaw++}, {...pixel, id: nextRaw++}]);
                return {state: current};
            case 'step': {
                const selected = current.layers[0];
                if (descriptor._obj === 'placedLayerEditContents') {
                    current = hostState(child, [{...selected, kind: 'Pixel'}]);
                    return {state: current, result: {parentLayer: selected.id}};
                }
                if (descriptor._obj === 'close') {
                    current = main;
                    return {state: current};
                }
                assert.equal(current, main);
                if (['placedLayerConvertToLayers', 'newPlacedLayer'].includes(descriptor._obj)) {
                    const kind = descriptor._obj === 'newPlacedLayer' ? 'Smart Object' : 'Pixel';
                    const result = {...selected, id: nextRaw++, kind};
                    main = current = hostState(root, [result, ...current.layers.slice(1)]);
                    return {state: current, result: {layer: result.id}};
                }
                assert.deepEqual(copy(descriptor._target), [layerRef(selected.id)]);
                targeted.push(descriptor._obj);
                if (descriptor._obj === 'delete') main = current = hostState(root, current.layers.slice(1));
                else if (descriptor._obj === 'set') selected.name = descriptor.to.name;
                else assert.equal(descriptor._obj, 'select');
                return {state: current};
            }
            case 'readPixels':
                assert.equal(options.documentID, main.documentId);
                assert.equal(options.layerID, main.activeLayer);
                targeted.push('readPixels');
                return {width: 2, height: 2, components: 4, sourceBounds: {left: 0, top: 0, right: 2, bottom: 2}};
            case 'finish':
                delivered = {...main.layers[0]};
                return {editableLayer: {name: delivered.name, editorDestinationKey: ackKey}};
            case 'abort': return true;
            default: throw new Error('Unexpected workspace request ' + command);
            }
        }
        const context = vm.createContext({Uint8Array, setTimeout, window: {}, pluginCraftJob: {
            width: 2, height: 2, layerName: pixel.name, nativeActions: true, persistentApply: true, request,
            editableLayer: scenario.opened && {name: delivered.name},
            editorDestinationKey: scenario.opened ? scenario.before : undefined,
            readWorkspacePixels: async () => source,
            writeWorkspacePixels: async (_, options) => {
                assert.equal(options.documentID, main.documentId);
                assert.equal(options.layerID, main.activeLayer);
                targeted.push('writePixels');
                return {state: main};
            }
        }});
        vm.runInContext(fs.readFileSync(require.resolve('../PanelRuntime/photoshop.js'), 'utf8'), context);
        const {action, app, core, imaging} = context.pluginCraftPhotoshop;
        const doc = app.activeDocument;
        const click = fn => {
            context.window.event = {isTrusted: true, type: 'click'};
            try { return fn(); } finally { delete context.window.event; }
        };
        const get = (...refs) => action.batchPlay([{_obj: 'get', _target: refs}], {synchronousExecution: true})[0];
        const edit = async descriptor => {
            const [result] = await action.batchPlay([descriptor]);
            if (result._obj === 'error') throw new Error(result.message);
            return result;
        };
        const select = id => edit({_obj: 'select', _target: [layerRef(id)]});
        if (scenario.created) await core.executeAsModal(() => edit({_obj: 'newPlacedLayer'}));
        const handle = doc.activeLayers[0];
        rebuilding = true;
        ackKey = scenario.after;
        const rebuildingApply = click(() => core.executeAsModal(async () => {
            if (scenario.opened || scenario.created) await edit({_obj: 'placedLayerConvertToLayers'});
            await edit({_obj: 'newPlacedLayer'});
        }));
        await acknowledged;
        const prepared = click(() => {
            // Delivery has already changed sourceID. The foreign click still reads its
            // committed view, in both the DOM and the compound ActionJSON request.
            assert.equal(doc.activeLayers[0], handle);
            const direct = get(active('layer')).layerID;
            const compound = get({_ref: 'property', _property: 'layerID'}, active('layer'), documentRef(doc.id)).layerID;
            assert.equal(direct, handle.id);
            assert.equal(compound, handle.id);
            return core.executeAsModal(async (_, id) => {
                assert.notEqual(doc.activeLayers[0].id, id);
                await select(id);
                if (!scenario.bound) assert.fail('Unexpected binding for ' + scenario.name);
                assert.equal(get(layerRef(direct)).layerID, doc.activeLayers[0].id);
                assert.equal(get({_property: 'name'}, layerRef(id), documentRef(doc.id)).name, handle.name);
                await edit({_obj: 'placedLayerEditContents'});
                const inner = app.activeDocument;
                assert.equal(get(layerRef(id), documentRef(inner.id))._obj, 'error');
                assert.throws(() => { inner.activeLayers = [handle]; }, /unavailable/);
                await inner.close();
                doc.activeLayers = [handle];
                handle.name = 'Prepared update';
                const image = await imaging.getPixels({documentID: doc.id, layerID: id});
                assert.equal(handle.name, 'Prepared update');
                await imaging.putPixels({documentID: doc.id, layerID: id, imageData: image.imageData});
                await handle.delete();
                assert.equal(get(layerRef(id))._obj, 'error');
                await edit({_obj: 'newPlacedLayer'});
                assert.throws(() => handle.name, /unavailable/);
            }, {descriptor: compound, interactive: scenario.interactive === true});
        });
        // A second pre-existing reservation sees the same original destination even
        // after two successful reconstructions. This owner gets its own short-lived binding.
        const last = scenario.bound && click(() => core.executeAsModal(() => select(handle.id)));
        release();
        await rebuildingApply;
        if (scenario.bound) {
            await Promise.all([prepared, last]);
            assert.deepEqual(targeted, ['select', 'select', 'set', 'readPixels', 'writePixels', 'delete', 'select']);
        } else {
            await assert.rejects(prepared, /referenced native layer is unavailable/, scenario.name);
            assert.deepEqual(targeted, [], scenario.name);
        }
        assert.throws(() => handle.name, /unavailable/);
        await assert.rejects(click(() => core.executeAsModal(() => select(handle.id))), /referenced native layer is unavailable/);
    }
}

async function checkGeneratorSettingsPayload() {
    const effect = {...pixel, id: 3, kind: 'Smart Object'};
    const sibling = {...pixel, id: 2, name: 'Sibling'};
    const state = () => ({...root, activeLayer: effect.id, selectedLayers: [effect.id], layers: [effect, sibling]});
    const targets = [];
    const context = vm.createContext({Uint8Array, setTimeout, pluginCraftJob: {
        width: 2, height: 2, nativeActions: true, persistentApply: true, editableLayer: {name: effect.name},
        async request(operation, {command, descriptor, assetPath, assetFile}) {
            if (operation === 'actionRuntime' || command === 'abort') return true;
            if (command === 'begin') return {state: state()};
            if (command === 'finish') return {editableLayer: {name: effect.name, ...effect.actionProperties}};
            assert.equal(command, 'step');
            assert.equal(descriptor._obj, 'set');
            assert.equal(assetPath, undefined);
            assert.equal(assetFile, undefined);
            targets.push(copy(descriptor._target[1]));
            effect.actionProperties = {generatorSettings: copy(descriptor.to)};
            return {state: state()};
        }
    }});
    vm.runInContext(fs.readFileSync(require.resolve('../PanelRuntime/photoshop.js'), 'utf8'), context);
    const {action, app, core} = context.pluginCraftPhotoshop;
    const property = {_property: 'generatorSettings'};
    const named = {_ref: 'layer', _name: effect.name};
    const selectActive = active('layer');
    const apply = async descriptor => {
        const [result] = await action.batchPlay([descriptor]);
        if (result._obj === 'error') throw new Error(result.message);
    };
    await core.executeAsModal(async () => {
        const [opened, other] = app.activeDocument.layers;
        // Public 2 means effect, raw 2 means sibling. The target needs translation,
        // while the same number inside the property must round-trip unchanged.
        assert.deepEqual([opened.id, other.id], [sibling.id, effect.id]);
        const set = async (target, payload) => {
            await apply({_obj: 'set', _target: target, to: payload});
            const [read] = await action.batchPlay([{_obj: 'get', _target: [property, layerRef(opened.id)]}]);
            assert.deepEqual(copy(read.generatorSettings), payload);
        };
        await set([property, layerRef(opened.id)], {remembered: layerRef(opened.id)});
        await set([{_ref: 'property', ...property}, selectActive], {history: [layerRef(198001), documentRef(99000)]});
        await set([property, named], {_path: 'fixture history label', nested: {document: documentRef(app.activeDocument.id)}});
    });
    assert.deepEqual(targets, [layerRef(effect.id), selectActive, named]);
    await assert.rejects(core.executeAsModal(() => apply({_obj: 'set',
        _target: [property, layerRef(198001)], to: {stored: true}})), /referenced native layer is unavailable/);
    await assert.rejects(core.executeAsModal(() => apply({_obj: 'set', _target: [selectActive],
        to: {target: layerRef(198001)}})), /referenced native layer is unavailable/);
    await assert.rejects(core.executeAsModal(() => apply({_obj: 'set', _target: [selectActive],
        to: {_path: 'outside settings'}})), /does not accept this file reference/);
    assert.equal(targets.length, 3);
}

async function checkEditorHistorySync() {
    // Original synthetic fixture: the host's editor history returns to earlier delivered effects.
    const effect = {...pixel, id: 3, kind: 'Smart Object', name: 'Halftone'};
    const sibling = {...pixel, id: 2, name: 'Sibling'};
    let hostSettings = {preset: 'Marker'};
    const log = [];
    const replies = [];
    const state = () => ({...root, activeLayer: effect.id, selectedLayers: [effect.id],
        layers: [{...effect, actionProperties: {generatorSettings: copy(hostSettings)}}, sibling]});
    const listeners = {};
    const timers = [];
    let clock = 1000;
    let holdSync = null;
    const context = vm.createContext({Uint8Array, Date: {now: () => clock}, window: {},
        setTimeout: (callback, delay) => delay >= 150 ? timers.push([delay, callback]) : setTimeout(callback, delay),
        addEventListener: (type, listener) => { listeners[type] = listener; },
        pluginCraftJob: {
            width: 2, height: 2, nativeActions: true, persistentApply: true, editorHistorySync: true,
            editableLayer: {name: effect.name, generatorSettings: copy(hostSettings)}, editorDestinationKey: 'key B',
            async request(operation, {command, descriptor}) {
                if (operation === 'actionRuntime') return true;
                if (operation === 'editorHistorySync') {
                    log.push('sync');
                    if (holdSync) await holdSync;
                    const reply = replies.shift() ?? {state: 'unchanged'};
                    if (reply instanceof Error) throw reply;
                    if (reply.state === 'restored') hostSettings = copy(reply.editableLayer.generatorSettings);
                    return reply;
                }
                assert.equal(operation, 'actionWorkspace');
                log.push(command);
                if (command === 'abort') return true;
                if (command === 'begin') return {state: state()};
                if (command === 'finish') return {editableLayer: {name: effect.name, generatorSettings: copy(hostSettings)}};
                assert.equal(command, 'step');
                hostSettings = copy(descriptor.to);
                return {state: state()};
            }
        }});
    vm.runInContext(fs.readFileSync(require.resolve('../PanelRuntime/photoshop.js'), 'utf8'), context);
    const {action, app, core} = context.pluginCraftPhotoshop;
    const settingsOf = () => copy(action.batchPlay([{_obj: 'get', _target: [{_property: 'generatorSettings'},
        layerRef(app.activeDocument.activeLayers[0].id)]}], {synchronousExecution: true})[0].generatorSettings);
    // A panel that shows the selected effect's settings whenever it is told about a selection.
    const shown = [];
    let noticed;
    await action.addNotificationListener(['select'], () => {
        const layer = app.activeDocument.activeLayers[0];
        shown.push(layer.kind === 'smartObject' ? settingsOf().preset : 'captured ' + layer.name);
        noticed?.();
    });
    const notice = () => new Promise(resolve => { noticed = resolve; });
    await notice();
    assert.deepEqual(shown, ['Marker']);
    const choose = preset => core.executeAsModal(() => action.batchPlay([{_obj: 'set',
        _target: [{_ref: 'property', _property: 'generatorSettings'}, active('layer')], to: {preset}}]));
    // The worker's state on opening the restored effect, as the host passes it on.
    const restored = (preset, key) => ({state: 'restored', editableLayer: {name: effect.name, generatorSettings: {preset}},
        editorDestinationKey: key, editableLayerState: {...root, activeLayer: effect.id, selectedLayers: [effect.id],
            layers: [{...effect, actionProperties: {generatorSettings: {preset}}}, sibling]}});
    const runTimers = () => timers.splice(0).forEach(([, callback]) => callback());

    // Menu Undo while idle: the panel checks after PhotoCraft's next frame, then shows the
    // restored effect's settings without reopening.
    replies.push(restored('Midcentury', 'key A'));
    context.pluginCraftEditorHistoryChanged();
    assert.deepEqual(timers.map(([delay]) => delay), [150, 700]);
    const refreshed = notice();
    timers.shift()[1]();
    await refreshed;
    assert.deepEqual(shown, ['Marker', 'Midcentury']);
    assert.deepEqual(log, ['sync']);
    // The later check finds nothing new and changes nothing.
    timers.shift()[1]();
    await new Promise(resolve => setTimeout(resolve, 0));
    assert.deepEqual(log, ['sync', 'sync']);
    assert.deepEqual(shown, ['Marker', 'Midcentury']);

    // The next Apply checks again before its workspace begins, applies the chosen preset and
    // reports only its own result afterwards.
    log.length = 0;
    await choose('Moonlight');
    await new Promise(resolve => setTimeout(resolve, 0));
    assert.deepEqual(log, ['sync', 'begin', 'step', 'finish']);
    assert.equal(shown.at(-1), 'Moonlight');

    // An Undo detected only when the next Apply starts: the operation edits the restored effect,
    // and the panel's select notice describes the operation's result, not the undone version.
    log.length = 0;
    replies.push(restored('Original', 'key 0'));
    let seenInOperation;
    await core.executeAsModal(async () => {
        seenInOperation = settingsOf().preset;
        await action.batchPlay([{_obj: 'set', _target: [{_ref: 'property', _property: 'generatorSettings'},
            active('layer')], to: {preset: 'Pen'}}]);
    });
    await new Promise(resolve => setTimeout(resolve, 0));
    assert.equal(seenInOperation, 'Original');
    assert.deepEqual(log, ['sync', 'begin', 'step', 'finish']);
    assert.equal(shown.at(-1), 'Pen');

    // A burst of choices keeps one check before each Apply, in call order, and ends on the last.
    log.length = 0;
    await Promise.all(['Poster', 'Primary', 'Plastic'].map(choose));
    await new Promise(resolve => setTimeout(resolve, 0));
    assert.deepEqual(log, Array(3).fill(['sync', 'begin', 'step', 'finish']).flat());
    assert.equal(shown.at(-1), 'Plastic');

    // Pointer entry is throttled; a version the host does not recognise changes nothing.
    log.length = 0;
    const count = shown.length;
    replies.push({state: 'stale'});
    clock += 1000;
    listeners.pointerover({relatedTarget: null});
    listeners.pointerover({relatedTarget: null});
    listeners.focus();
    await new Promise(resolve => setTimeout(resolve, 0));
    assert.deepEqual(log, ['sync']);
    assert.equal(shown.length, count);
    assert.equal(settingsOf().preset, 'Plastic');

    // A failed check does not block the Apply; the host decides whether that Apply can run.
    log.length = 0;
    replies.push(new Error('PhotoCraft closed or timed out on the local connection.'));
    await choose('Orange');
    assert.deepEqual(log, ['sync', 'begin', 'step', 'finish']);

    // Menu Undo and Redo while a check is still running: their notices become one more check
    // after it, so the panel ends on the version the editor shows last.
    log.length = 0;
    let releaseSync;
    holdSync = new Promise(resolve => { releaseSync = resolve; });
    replies.push({state: 'unchanged'}, restored('Marker', 'key M'));
    context.pluginCraftEditorHistoryChanged();
    runTimers();
    context.pluginCraftEditorHistoryChanged();
    runTimers();
    await new Promise(resolve => setTimeout(resolve, 0));
    assert.deepEqual(log, ['sync']);
    const followed = notice();
    holdSync = null;
    releaseSync();
    await followed;
    assert.deepEqual(log, ['sync', 'sync']);
    assert.equal(shown.at(-1), 'Marker');
    assert.equal(settingsOf().preset, 'Marker');

    // The history moved while the host read the effect: it is asked again, a bounded number of times.
    log.length = 0;
    replies.push(...Array(6).fill({state: 'busy'}));
    context.pluginCraftEditorHistoryChanged();
    timers.splice(1);
    for (let round = 0; round < 8; round++) {
        runTimers();
        await new Promise(resolve => setTimeout(resolve, 0));
    }
    assert.deepEqual(log, Array(5).fill('sync'));
    replies.length = 0;

    // A restored reply without the worker's state cannot describe the restored root: nothing changes.
    const before = shown.length;
    replies.push({state: 'restored', editableLayer: {name: effect.name, generatorSettings: {preset: 'Unproven'}},
        editorDestinationKey: 'key U'});
    context.pluginCraftEditorHistoryChanged();
    runTimers();
    await new Promise(resolve => setTimeout(resolve, 0));
    assert.equal(shown.length, before);
    assert.equal(settingsOf().preset, 'Marker');

    // Undoing the first Apply on a pixel layer removes the effect: return to the captured layer.
    replies.push({state: 'reset'});
    const reset = notice();
    context.pluginCraftEditorHistoryChanged();
    timers.splice(0).forEach(([, callback]) => callback());
    await reset;
    assert.equal(app.activeDocument.activeLayers[0].kind, 'pixel');
    assert.equal(shown.at(-1), 'captured Active layer');
}

async function checkPreparedInputAcrossHistoryRestore() {
    // An independent click may prepare explicit IDs and settings while the idle history read
    // is in flight. Returning to an older version keeps the public ID, but rotates its key.
    for (const outcome of ['unchanged', 'restored', 'reset']) {
        let hostPreset = 'Marker', key = 'key Marker', calls = 0, syncCalls = 0;
        let started, release;
        const reading = new Promise(resolve => { started = resolve; });
        const held = new Promise(resolve => { release = resolve; });
        const timers = [], commands = [], phases = [];
        const hostState = () => ({...root, layers: [{...pixel, kind: 'Smart Object',
            actionProperties: {generatorSettings: {preset: hostPreset}}}]});
        const context = vm.createContext({Uint8Array, Date, window: {},
            setTimeout: (callback, delay) => delay >= 150 ? timers.push(callback) : setTimeout(callback, delay),
            addEventListener() {}, pluginCraftJob: {
                width: 2, height: 2, nativeActions: true, persistentApply: true, editorHistorySync: true,
                editableLayer: {name: pixel.name, generatorSettings: {preset: hostPreset}}, editorDestinationKey: key,
                async request(operation, {command, descriptor, phase, reason}) {
                    if (operation === 'actionRuntime') {
                        if (phase === 'cancelled') assert.equal(reason, 'historyChanged');
                        else assert.equal(reason, undefined);
                        phases.push(phase); return true;
                    }
                    if (operation === 'editorHistorySync') {
                        if (syncCalls++ > 0) return {state: 'unchanged'};
                        started();
                        await held;
                        if (outcome !== 'restored') return {state: outcome};
                        hostPreset = 'Midcentury'; key = 'key Midcentury';
                        return {state: 'restored', editorDestinationKey: key, editableLayerState: hostState(),
                            editableLayer: {name: pixel.name, generatorSettings: {preset: hostPreset}}};
                    }
                    assert.equal(operation, 'actionWorkspace');
                    commands.push(command);
                    if (command === 'begin') return {state: hostState()};
                    if (command === 'finish') return {editableLayer: {name: pixel.name,
                        generatorSettings: {preset: hostPreset}, editorDestinationKey: key}};
                    if (command === 'abort') return true;
                    assert.equal(command, 'step');
                    assert.deepEqual(copy(descriptor._target), [{_ref: 'property', _property: 'generatorSettings'}, layerRef(pixel.id)]);
                    hostPreset = descriptor.to.preset;
                    return {state: hostState()};
                }
            }});
        vm.runInContext(fs.readFileSync(require.resolve('../PanelRuntime/photoshop.js'), 'utf8'), context);
        const {action, app, core} = context.pluginCraftPhotoshop;
        const original = app.activeDocument.activeLayers[0];
        const chooseCurrent = () => {
            context.window.event = {isTrusted: true, type: 'click'};
            try {
                const id = app.activeDocument.activeLayers[0].id;
                const settings = copy(action.batchPlay([{_obj: 'get',
                    _target: [{_property: 'generatorSettings'}, layerRef(id)]}], {synchronousExecution: true})[0].generatorSettings);
                return core.executeAsModal(async () => {
                    calls++;
                    const [reply] = await action.batchPlay([{_obj: 'set',
                        _target: [{_ref: 'property', _property: 'generatorSettings'}, layerRef(id)], to: settings}]);
                    if (reply._obj === 'error') throw new Error(reply.message);
                }, {commandName: 'Own prepared preset'});
            } finally { delete context.window.event; }
        };
        context.pluginCraftEditorHistoryChanged();
        timers.shift()();
        timers.length = 0;
        await reading;
        const prepared = chooseCurrent();
        release();
        if (outcome === 'unchanged') {
            await prepared;
            assert.equal(calls, 1);
            assert.equal(hostPreset, 'Marker');
            assert.deepEqual(commands, ['begin', 'step', 'finish']);
        } else {
            await assert.rejects(prepared, /history changed before this Apply could run/, outcome);
            assert.equal(calls, 0, 'a stale prepared callback must not run');
            assert.deepEqual(commands, [], 'a stale prepared turn must not open or mutate a worker');
            assert.deepEqual(phases, ['begin', 'cancelled']);
            if (outcome === 'restored') {
                assert.equal(app.activeDocument.activeLayers[0], original, 'fresh uses keep the canonical handle');
                assert.equal(hostPreset, 'Midcentury');
                await chooseCurrent();
                assert.equal(calls, 1);
                assert.equal(hostPreset, 'Midcentury', 'fresh input reads the restored settings');
                assert.deepEqual(commands, ['begin', 'step', 'finish']);
            } else {
                assert.equal(app.activeDocument.activeLayers[0].kind, 'pixel');
            }
        }
    }
}

async function checkInputAfterUnshownHistoryRestore() {
    // Original synthetic fixture. The editor's history returns to an earlier delivered effect
    // before the click, but the panel has not shown that yet: no history notice reached it
    // ('preflight': the click's own check learns the restore), or its check was still reading the
    // restored effect when two clicks came ('checking'). Each click prepared its layer ID and
    // settings against the undone version, so neither its callback nor a worker sees it. The
    // panel shows the restored effect after the refused clicks; an automatic Apply from that
    // notice and the next click then edit the restored effect, once each, under its new key.
    for (const route of ['preflight', 'checking']) {
        let hostPreset = 'Marker', key = 'key Marker', undone = false, adopted = false;
        let syncStarted, releaseSync, noticed, autoApply = null;
        const started = new Promise(resolve => { syncStarted = resolve; });
        const held = new Promise(resolve => { releaseSync = resolve; });
        const events = [], outcomes = [], timers = [];
        const hostState = () => ({...root, layers: [{...pixel, kind: 'Smart Object',
            actionProperties: {generatorSettings: {preset: hostPreset}}}]});
        const context = vm.createContext({Uint8Array, Date, window: {},
            setTimeout: (callback, delay) => delay >= 150 ? timers.push(callback) : setTimeout(callback, delay),
            addEventListener() {}, pluginCraftJob: {
                width: 2, height: 2, nativeActions: true, persistentApply: true, editorHistorySync: true,
                editableLayer: {name: pixel.name, generatorSettings: {preset: hostPreset}}, editorDestinationKey: key,
                async request(operation, {command, descriptor, phase, reason}) {
                    if (operation === 'actionRuntime') {
                        if (phase === 'cancelled') assert.equal(reason, 'historyChanged');
                        else assert.equal(reason, undefined);
                        events.push('runtime ' + phase); return true;
                    }
                    if (operation === 'editorHistorySync') {
                        events.push('sync');
                        if (route === 'checking' && !adopted) { syncStarted(); await held; }
                        if (!undone || adopted) return {state: 'unchanged'};
                        adopted = true;
                        hostPreset = 'Midcentury'; key = 'key Midcentury';
                        return {state: 'restored', editorDestinationKey: key, editableLayerState: hostState(),
                            editableLayer: {name: pixel.name, generatorSettings: {preset: hostPreset}}};
                    }
                    assert.equal(operation, 'actionWorkspace');
                    events.push(command);
                    if (command === 'begin') return {state: hostState()};
                    if (command === 'finish') return {editableLayer: {name: pixel.name,
                        generatorSettings: {preset: hostPreset}, editorDestinationKey: key}};
                    if (command === 'abort') return true;
                    assert.equal(command, 'step');
                    assert.deepEqual(copy(descriptor._target), [{_ref: 'property', _property: 'generatorSettings'}, layerRef(pixel.id)]);
                    hostPreset = descriptor.to.preset;
                    return {state: hostState()};
                }
            }});
        vm.runInContext(fs.readFileSync(require.resolve('../PanelRuntime/photoshop.js'), 'utf8'), context);
        const {action, app, core} = context.pluginCraftPhotoshop;
        const original = app.activeDocument.activeLayers[0];
        const settingsOf = id => action.batchPlay([{_obj: 'get', _target: [{_property: 'generatorSettings'}, layerRef(id)]}],
            {synchronousExecution: true})[0].generatorSettings.preset;
        const apply = (id, preset) => core.executeAsModal(async () => {
            events.push('callback ' + preset);
            const [reply] = await action.batchPlay([{_obj: 'set',
                _target: [{_ref: 'property', _property: 'generatorSettings'}, layerRef(id)], to: {preset}}]);
            if (reply._obj === 'error') throw new Error(reply.message);
        }, {commandName: 'Own preset'});
        const click = preset => {
            context.window.event = {isTrusted: true, type: 'click'};
            try { return apply(app.activeDocument.activeLayers[0].id, preset); }
            finally { delete context.window.event; }
        };
        const settle = (preset, outcome) => outcome.then(() => outcomes.push('applied ' + preset), error => {
            assert.match(error.message, /history changed before this Apply could run/);
            outcomes.push('refused ' + preset);
        });
        // A panel that shows the selected effect's settings and, once, reapplies what it shows.
        await action.addNotificationListener(['select'], () => {
            const id = app.activeDocument.activeLayers[0].id;
            const shown = settingsOf(id);
            events.push('shown ' + shown);
            if (shown === 'Midcentury' && autoApply === null) autoApply = settle('Auto', apply(id, shown + ' auto'));
            noticed?.();
        });
        const notice = () => new Promise(resolve => { noticed = resolve; });
        const shown = async preset => { while (!events.includes('shown ' + preset)) await notice(); };
        await shown('Marker');
        events.length = 0;

        undone = true;
        let refused;
        if (route === 'preflight') {
            refused = [settle('Poster', click('Poster'))];
        } else {
            context.pluginCraftEditorHistoryChanged();
            timers.shift()();
            timers.length = 0;
            await started;
            refused = [settle('Poster', click('Poster')), settle('Pen', click('Pen'))];
            releaseSync();
        }
        await Promise.all(refused);
        const refusals = route === 'checking' ? ['refused Poster', 'refused Pen'] : ['refused Poster'];
        assert.deepEqual(outcomes, refusals, route);
        await shown('Midcentury');
        await autoApply;
        await shown('Midcentury auto');
        // Each refused click checks the history, then fails before its callback or any worker.
        const refusal = ['sync', 'runtime begin', 'runtime cancelled'];
        assert.deepEqual(events, [...(route === 'checking' ? ['sync'] : []), ...Array(refused.length).fill(refusal).flat(),
            'shown Midcentury', 'sync', 'runtime begin', 'begin', 'callback Midcentury auto', 'step', 'finish',
            'runtime succeeded', 'shown Midcentury auto'], route);
        assert.deepEqual(outcomes, [...refusals, 'applied Auto'], route);
        assert.equal(app.activeDocument.activeLayers[0], original, 'the restored effect keeps the canonical handle');

        events.length = 0;
        outcomes.length = 0;
        await settle('Poster', click('Poster'));
        await shown('Poster');
        assert.deepEqual(events, ['sync', 'runtime begin', 'begin', 'callback Poster', 'step', 'finish', 'runtime succeeded',
            'shown Poster'], route);
        assert.deepEqual(outcomes, ['applied Poster'], route);
        assert.equal(hostPreset, 'Poster');
        assert.equal(key, 'key Midcentury');
    }
}

async function checkEditorHistoryAppearance() {
    // Original synthetic fixture: two delivered effects with different appearances (worker bounds
    // are left, top, width, height). After Undo,
    // the panel describes the restored root itself, before any later worker opens it.
    const looks = {
        Opened: {opacity: 1, visible: true, blend: 'Normal', bounds: [0, 0, 2, 2], hasMask: false},
        A: {opacity: 0.4, visible: true, blend: 'multiply', bounds: [0, 0, 1, 2], hasMask: true},
        B: {opacity: 0.9, visible: false, blend: 'screen', bounds: [1, 0, 1, 2], hasMask: false}
    };
    let host = 'Opened';
    const hostState = preset => ({...root, activeLayer: 3, selectedLayers: [3], layers: [
        {...pixel, id: 3, kind: 'Smart Object', name: 'Halftone', ...looks[preset],
         actionProperties: {generatorSettings: {preset}, fillOpacity: 200}},
        {...pixel, id: 2, name: 'Sibling'}]});
    const replies = [];
    const timers = [];
    const log = [];
    const context = vm.createContext({Uint8Array, Date, window: {},
        setTimeout: (callback, delay) => delay >= 150 ? timers.push(callback) : setTimeout(callback, delay),
        addEventListener: () => {},
        pluginCraftJob: {
            width: 2, height: 2, nativeActions: true, persistentApply: true, editorHistorySync: true,
            editableLayer: {name: 'Halftone', generatorSettings: {preset: 'Opened'}}, editorDestinationKey: 'key 0',
            pixels: async () => source,
            async request(operation, {command, descriptor}) {
                if (operation === 'actionRuntime') return true;
                if (operation === 'editorHistorySync') return replies.shift() ?? {state: 'unchanged'};
                assert.equal(operation, 'actionWorkspace');
                log.push(command);
                if (command === 'abort') return true;
                if (command === 'begin') return {state: hostState(host)};
                if (command === 'finish') {
                    return {editableLayer: {name: 'Halftone', generatorSettings: {preset: host}, editorDestinationKey: 'key 0'}};
                }
                assert.equal(command, 'step');
                host = descriptor.to.preset;
                return {state: hostState(host)};
            }
        }});
    vm.runInContext(fs.readFileSync(require.resolve('../PanelRuntime/photoshop.js'), 'utf8'), context);
    const {action, app, core, imaging} = context.pluginCraftPhotoshop;
    const layer = () => app.activeDocument.activeLayers[0];
    const get = () => action.batchPlay([{_obj: 'get', _target: [layerRef(layer().id)]}], {synchronousExecution: true})[0];
    let noticed;
    await action.addNotificationListener(['select'], () => noticed?.());
    const notice = () => new Promise(resolve => { noticed = resolve; });
    const choose = preset => core.executeAsModal(() => action.batchPlay([{_obj: 'set',
        _target: [{_ref: 'property', _property: 'generatorSettings'}, active('layer')], to: {preset}}]));
    function looksLike(preset) {
        const look = looks[preset];
        const dom = layer(), read = get();
        assert.equal(read.generatorSettings.preset, preset);
        assert.equal(dom.opacity, look.opacity * 100);
        assert.equal(read.opacity, Math.round(look.opacity * 255));
        assert.equal(dom.visible, look.visible);
        assert.equal(read.visible, look.visible);
        assert.equal(dom.blendMode, look.blend === 'Normal' ? 'normal' : look.blend);
        assert.equal(dom.bounds.left, look.bounds[0]);
        assert.equal(read.bounds.right._value, look.bounds[0] + look.bounds[2]);
        assert.equal(read.hasUserMask, look.hasMask);
        assert.equal(read.fillOpacity, 200);
    }
    await choose('A');
    await choose('B');
    looksLike('B');
    const begins = log.filter(command => command === 'begin').length;

    // Undo to A: the restored root's own appearance, read from the worker's state.
    host = 'A';
    replies.push({state: 'restored', editableLayer: {name: 'Halftone', generatorSettings: {preset: 'A'}},
        editorDestinationKey: 'key A', editableLayerState: hostState('A')});
    const restored = notice();
    context.pluginCraftEditorHistoryChanged();
    timers.splice(0).forEach(callback => callback());
    await restored;
    assert.equal(log.filter(command => command === 'begin').length, begins, 'no worker opened the effect');
    looksLike('A');
    // Unqualified reads still composite the original capture with its own appearance.
    assert.deepEqual(await (await imaging.getPixels()).imageData.getData(), source);

    // An edit the panel did not deliver stays stale: nothing about the restored root changes.
    replies.push({state: 'stale'});
    context.pluginCraftEditorHistoryChanged();
    timers.splice(0).forEach(callback => callback());
    await new Promise(resolve => setTimeout(resolve, 0));
    looksLike('A');
}

async function main() {
    await checkEditableCapturePixels();
    await checkNativeResultIDs();
    await checkRetainedEditableLayer();
    await checkReservedEditableDestination();
    await checkGeneratorSettingsPayload();
    await checkEditorHistorySync();
    await checkPreparedInputAcrossHistoryRestore();
    await checkInputAfterUnshownHistoryRestore();
    await checkEditorHistoryAppearance();
    const requests = [];
    const pixelReads = [];
    const pixelWrites = [];
    let activeDocument;
    let open = false;
    let commits = 0;
    let aborts = 0;
    let expectedWriteOffset;
    let editableLayer;
    let releaseLayers = false;
    let placedAsset = false;
    let placementError;
    let capturedSource = false;
    const unsupportedNotices = [];
    let activePreviews = 0;
    let peakPreviews = 0;
    let previewRequests = 0;

    async function postMessage(message) {
        const {operation, params} = copy(message);
        if (operation === 'actionRuntime') return true;
        if (operation === 'unsupportedPhotoshopAction') {
            unsupportedNotices.push(params.name);
            return true;
        }
        if (operation === 'storageEntry') return null;
        if (operation === 'network') {
            const url = new URL(params.url);
            if (url.searchParams.has('thumbnail')) {
                previewRequests++;
                peakPreviews = Math.max(peakPreviews, ++activePreviews);
                await new Promise(resolve => setTimeout(resolve, 5));
                activePreviews--;
                return {status: 200, headers: {'content-type': 'image/png'},
                    base64: Buffer.from(source).toString('base64')};
            }
            assert.equal(params.url, 'https://example.invalid/download');
            return {status: 200, headers: {'content-type': 'application/octet-stream'}, transfer: {id: 'asset', size: source.length}};
        }
        if (operation === 'readByteTransfer') {
            assert.equal(params.id, 'asset');
            assert.equal(params.offset, 0);
            return {size: source.length, base64: Buffer.from(source).toString('base64')};
        }
        if (operation === 'releaseByteTransfer') {
            assert.equal(params.id, 'asset');
            return true;
        }
        if (operation === 'pixels') return {size: source.length, base64: Buffer.from(source).toString('base64')};
        if (operation === 'actionWorkspacePixels') {
            if (params.kind === 'read') {
                pixelReads.push(params);
                assert.equal(params.offset, 0);
                return {size: source.length, base64: Buffer.from(source).toString('base64')};
            }
            assert.equal(params.kind, 'write');
            assert.equal(params.offset, expectedWriteOffset);
            const bytes = Buffer.from(params.base64, 'base64');
            pixelWrites.push(bytes);
            expectedWriteOffset += bytes.length;
            return true;
        }
        assert.equal(operation, 'actionWorkspace');
        requests.push(params);
        switch (params.command) {
        case 'stagePlacement':
            assert.equal(open, false);
            assert.equal(params.descriptor._obj, 'placeEvent');
            assert.deepEqual(params.descriptor.null, {_kind: 'local', _path: ''});
            assert.deepEqual(params.assetFile, {path: 'download.jpg', temporary: true});
            open = true;
            if (placementError) throw placementError;
            placedAsset = true;
            return true;
        case 'begin':
            assert.equal(open, false);
            placedAsset = false;
            activeDocument = editableLayer ? {...root, layers: [{...pixel, kind: 'Smart Object', name: editableLayer.name,
                actionProperties: {generatorSettings: editableLayer.generatorSettings}}]} : root;
            open = true;
            return {state: activeDocument};
        case 'step': {
            assert.equal(open, true);
            const {descriptor, assetPath, assetFile} = params;
            switch (descriptor._obj) {
            case 'newPlacedLayer':
                assert.deepEqual(descriptor._target, [layerRef(7), documentRef(41)]);
                return {result: {layerID: 7}, state: {...root, layers: [{...pixel, kind: 'Smart Object'}]}};
            case 'placedLayerEditContents':
                activeDocument = child;
                return {result: {documentID: 42}, state: child};
            case 'placedLayerConvertToLayers':
                assert.equal(releaseLayers, true);
                activeDocument = root;
                return {result: {}, state: root};
            case 'get':
                assert.deepEqual(descriptor._target, [{_property: 'layerEffects'}, layerRef(7), documentRef(42)]);
                return {result: {layerEffects: {patternFill: {pattern: {name: 'Test', ID: 'ABCD'}}}}};
            case 'placeEvent':
                if (placementError) throw placementError;
                assert.deepEqual(descriptor.null, {_kind: 'local', _path: ''});
                if (assetFile) {
                    assert.deepEqual(assetFile, {path: 'download.jpg', temporary: true});
                    placedAsset = true;
                } else assert.equal(assetPath, 'Patterns/example.psd');
                return {result: {}, state: activeDocument};
            case 'close':
                assert.equal(descriptor.saving._value, 'yes');
                assert.equal(descriptor._target, undefined);
                activeDocument = root;
                return {result: {}, state: root};
            case 'forceFailure':
                throw new Error('Unsupported operation');
            default:
                throw new Error('Unsupported operation');
            }
        }
        case 'readPixels':
            assert.equal(open, true);
            assert.equal(params.options.documentID, 42);
            assert.equal(params.options.layerID, 7);
            assert.equal(params.options.componentSize, 8);
            return {width: 2, height: 2, components: 4, colorProfile: 'Display P3',
                sourceBounds: {left: 0, top: 0, right: 2, bottom: 2}};
        case 'beginPutPixels':
            assert.equal(open, true);
            assert.equal(params.options.documentID, 42);
            assert.equal(params.options.layerID, 7);
            assert.deepEqual(params.options.targetBounds, {left: 0, top: 0});
            expectedWriteOffset = 0;
            return true;
        case 'finishPutPixels':
            assert.equal(expectedWriteOffset, source.length);
            return {state: activeDocument};
        case 'finish':
            assert.equal(open, true);
            open = false;
            commits++;
            assert.equal(params.releaseLayers, releaseLayers ? true : undefined);
            if (placedAsset) return {placedAsset: true};
            if (capturedSource) return {capturedSource: true};
            return releaseLayers ? {releasedLayers: true} : editableLayer ? {editableLayer} : true;
        case 'abort':
            assert.equal(open, true);
            open = false;
            aborts++;
            return true;
        default:
            throw new Error('Unexpected request');
        }
    }

    const location = new URL('plugincraft://panel/index.html');
    const context = {
        window: {fetch, webkit: {messageHandlers: {pluginCraft: {postMessage}}}},
        location, URL, Request, Response, TextEncoder, TextDecoder, crypto: webcrypto, Uint8Array, atob, btoa, setTimeout,
        navigator: {language: 'en'}, pluginCraftConfig: {
            width: 2, height: 2, dpi: 96, documentName: 'Original document', layerName: 'Original',
            pluginID: 'test', nativeActions: true, persistentApply: true,
            assets: ['Patterns/example.psd'], panels: [{id: 'test'}], assetDownloadURL: 'https://example.invalid/download'
        }
    };
    vm.createContext(context);
    for (const file of ['bootstrap.js', 'photoshop.js', 'uxp.js']) {
        const path = require.resolve('../PanelRuntime/' + file);
        vm.runInContext(fs.readFileSync(path, 'utf8'), context, {filename: path});
    }
    assert.equal(context.pluginCraftBindPackageFileTokens, undefined);
    const {app, action, core, imaging, constants} = context.require('photoshop');
    const storage = context.require('uxp').storage.localFileSystem;
    const token = storage.createSessionToken(await storage.getEntryWithUrl('plugin:/Patterns/example.psd'));
    const original = app.activeDocument;
    const originalLayer = original.activeLayers[0];
    const getByName = {
        _obj: 'get', _target: [{_property: 'name'}, {_ref: 'layer', _name: 'Original'}]
    };
    assert.equal(app.activeDocument.mode, 'RGBColorMode');
    assert.equal(originalLayer.boundsNoEffects._right, 2);
    assert.deepEqual(copy(action.batchPlay([{_obj: 'get', _target: [active('document')]}], {
        synchronousExecution: true
    })[0].zoom), {_unit: 'percentUnit', _value: 100});
    assert.equal(action.batchPlay([getByName], {synchronousExecution: true})[0].name, 'Original');

    const makeSmart = {_obj: 'newPlacedLayer', _target: [layerRef(originalLayer.id), documentRef(original.id)]};
    await core.executeAsModal(async ({hostControl}) => {
        const suspension = await hostControl.suspendHistory({
            historyStateInfo: {target: [documentRef(original._id)], name: 'Reticulate'}
        });
        const [sourceInfo, smart, scratch] = await action.batchPlay([
            {_obj: 'get', _target: [active('layer')]}, makeSmart, {_obj: 'placedLayerEditContents'}
        ]);
        assert.equal(sourceInfo.layerID, originalLayer.id);
        assert.equal(smart.layerID, originalLayer.id);
        assert.notEqual(scratch.documentID, original.id);
        assert.equal(app.activeDocument.id, scratch.documentID);
        assert.equal(app.documents[0], original);
        assert.equal(app.documents[0].activeLayers[0], originalLayer);
        assert.equal(originalLayer.kind, constants.LayerKind.SMARTOBJECT);

        const nested = app.activeDocument;
        const derivedLayer = nested.activeLayers[0];
        assert.notEqual(derivedLayer.id, originalLayer.id);
        const [style] = await action.batchPlay([{_obj: 'get', _target: [
            {_property: 'layerEffects'}, layerRef(derivedLayer.id), documentRef(nested.id)
        ]}]);
        assert.equal(style.layerEffects.patternFill.pattern.ID, 'ABCD');

        const {imageData} = await imaging.getPixels({
            documentID: nested.id, layerID: derivedLayer.id, applyAlpha: false, bitDepth: 8
        });
        assert.deepEqual(await imageData.getData(), source);
        assert.equal(imageData.colorProfile, 'Display P3');
        await imaging.putPixels({documentID: nested.id, layerID: derivedLayer.id, imageData, targetBounds: {left: 0, top: 0}});
        await action.batchPlay([{_obj: 'placeEvent', null: {_kind: 'local', _path: token}}]);
        await nested.close(constants.SaveOptions.SAVECHANGES);
        assert.equal(app.documents.length, 1);
        assert.throws(() => nested.width, /document has closed/);
        await hostControl.resumeHistory(suspension);
    });
    assert.equal(app.activeDocument, original);
    assert.equal(originalLayer.kind, constants.LayerKind.PIXEL);
    assert.equal(commits, 1);
    assert.equal(pixelReads.length, 1);
    assert.deepEqual(Buffer.concat(pixelWrites), Buffer.from(source));

    await assert.rejects(core.executeAsModal(async () => {
        await action.batchPlay([makeSmart]);
        const [failure] = await action.batchPlay([{_obj: 'forceFailure'}]);
        assert.equal(failure._obj, 'error');
    }), /Unsupported operation/);
    assert.equal(commits, 1);
    assert.equal(aborts, 1);

    const stagedBeforeInvalidToken = requests.filter(row => row.assetPath).length;
    const forgedTokens = [
        '/Users/private/example.psd',
        storage.createSessionToken(await storage.getPluginFolder()),
        storage.createSessionToken(await storage.getDataFolder())
    ];
    for (const _path of forgedTokens) {
        await assert.rejects(core.executeAsModal(async () => {
            const [failure] = await action.batchPlay([{_obj: 'placeEvent', null: {_kind: 'local', _path}}]);
            assert.equal(failure._obj, 'error');
        }), /session token/);
    }
    assert.equal(aborts, 4);
    assert.equal(commits, 1);
    assert.equal(requests.filter(row => row.assetPath).length, stagedBeforeInvalidToken);
    assert.equal(requests.some(row => row.descriptor?.null?._path === token), false);
    editableLayer = {name: 'Editable result', generatorSettings: {amount: 40}};
    await core.executeAsModal(async () => {
        await action.batchPlay([makeSmart]);
        await core.executeAsModal(() => assert.equal(originalLayer.kind, constants.LayerKind.SMARTOBJECT));
    });
    assert.equal(commits, 2);
    assert.equal(originalLayer.kind, constants.LayerKind.SMARTOBJECT);
    assert.equal(originalLayer.name, editableLayer.name);
    const settings = {_obj: 'get', _target: [{_property: 'generatorSettings'}, layerRef(originalLayer.id)]};
    assert.deepEqual(copy(action.batchPlay([settings], {synchronousExecution: true})[0].generatorSettings), {amount: 40});
    const [appearance] = action.batchPlay([{_obj: 'get', _target: [layerRef(originalLayer.id)]}], {synchronousExecution: true});
    assert.deepEqual(copy(appearance.mode), {_enum: 'blendMode', _value: 'normal'});
    assert.equal(appearance.opacity, 255);
    assert.equal(appearance.fillOpacity, 255);
    await core.executeAsModal(async () => {
        assert.equal(original.activeLayers[0].id, originalLayer.id);
        assert.deepEqual(copy((await action.batchPlay([settings]))[0].generatorSettings), {amount: 40});
    });
    assert.equal(commits, 2);
    const reopened = vm.createContext({...context, window: {...context.window},
        pluginCraftConfig: {...context.pluginCraftConfig, editableLayer}});
    for (const file of ['bootstrap.js', 'photoshop.js', 'uxp.js']) {
        const path = require.resolve('../PanelRuntime/' + file);
        vm.runInContext(fs.readFileSync(path, 'utf8'), reopened, {filename: path});
    }
    const reopenedPS = reopened.require('photoshop');
    assert.equal(reopenedPS.app.activeDocument.activeLayers[0].name, editableLayer.name);
    const selectedOnOpen = new Promise(resolve => reopenedPS.action.addNotificationListener(['select'], resolve));
    assert.equal(await selectedOnOpen, 'select');
    const initial = reopenedPS.action.batchPlay([settings], {synchronousExecution: true});
    assert.deepEqual(copy(initial[0].generatorSettings), {amount: 40});
    await reopenedPS.core.executeAsModal(() => reopenedPS.action.batchPlay([makeSmart]));
    assert.equal(commits, 3);
    releaseLayers = true;
    const released = reopenedPS.app.activeDocument.activeLayers[0];
    await reopenedPS.core.executeAsModal(async ({hostControl}) => {
        const undo = await hostControl.suspendHistory({
            documentID: reopenedPS.app.activeDocument.id, name: 'Example Convert'
        });
        await reopenedPS.action.batchPlay([{_obj: 'placedLayerConvertToLayers'}]);
        await hostControl.resumeHistory(undo);
    }, {commandName: 'Example Apply Effects'});
    assert.equal(commits, 4);
    assert.throws(() => released.name, /unavailable/);
    await assert.rejects(reopenedPS.core.executeAsModal(() => {}), /finished applying/);
    releaseLayers = false;
    editableLayer = undefined;
    const placement = vm.createContext({...context, window: {...context.window}, pluginCraftConfig: {
        ...context.pluginCraftConfig, width: 6000, height: 4000, directPlacement: true
    }});
    for (const file of ['bootstrap.js', 'photoshop.js', 'uxp.js']) {
        const path = require.resolve('../PanelRuntime/' + file);
        vm.runInContext(fs.readFileSync(path, 'utf8'), placement, {filename: path});
    }
    const response = await placement.window.fetch('https://example.invalid/download');
    assert.deepEqual(new Uint8Array(await response.arrayBuffer()), source);
    const previews = Array.from({length: 15}, (_, index) => placement.window.fetch(
        `https://example.invalid/download?thumbnail=true&item=${index}`));
    const cancelled = new AbortController();
    const obsolete = placement.window.fetch('https://example.invalid/download?thumbnail=true&item=obsolete',
        {signal: cancelled.signal});
    cancelled.abort();
    await assert.rejects(obsolete, {name: 'AbortError'});
    for (const preview of await Promise.all(previews)) {
        assert.deepEqual(new Uint8Array(await preview.arrayBuffer()), source);
    }
    assert.equal(previewRequests, 15);
    assert.equal(peakPreviews, 4);
    const placementPS = placement.require('photoshop');
    const placementFS = placement.require('uxp').storage.localFileSystem;
    const tmp = await placementFS.getTemporaryFolder();
    const downloaded = placementFS.createSessionToken(await tmp.createFile('download.jpg'));
    for (let iteration = 0; iteration < 2; iteration++) {
        const before = requests.length;
        await placementPS.core.executeAsModal(async () => {
            const [outcome] = await placementPS.action.batchPlay([{_obj: 'placeEvent', null: {_kind:'local', _path: downloaded}}]);
            assert.notEqual(outcome._obj, 'error');
        });
        assert.deepEqual(requests.slice(before).map(request => request.command), ['stagePlacement', 'finish']);
        assert.equal(placementPS.app.activeDocument.activeLayers[0].kind, constants.LayerKind.PIXEL);
    }
    await assert.rejects(placementPS.core.executeAsModal(async () => {
        const [outcome] = await placementPS.action.batchPlay([{_obj: 'placeEvent', null: {_kind:'local', _path: downloaded}}]);
        assert.notEqual(outcome._obj, 'error');
        throw new Error('Cancel before finish.');
    }), /Cancel before finish/);
    assert.deepEqual(requests.slice(-2).map(request => request.command), ['stagePlacement', 'abort']);
    placementError = new Error('staged png dimensions 9000×9000 are outside placement limits');
    await assert.rejects(placementPS.core.executeAsModal(async () => {
        const [result] = await placementPS.action.batchPlay([{_obj: 'placeEvent', null: {_kind: 'local', _path: downloaded}}]);
        assert.equal(result.message, placementError.message);
    }), {message: placementError.message});
    assert.equal(requests.at(-1).command, 'abort');
    assert.ok(!unsupportedNotices.includes('placeEvent'));
    assert.equal(commits, 6);
    // A rendered composite still keeps its private editable source between Applies. If an
    // operation ends with pixels instead, the host explicitly resets the virtual selection;
    // neither a stale Smart Object kind nor its generator settings may survive that reset.
    const composite = vm.createContext({...context, window: {...context.window}});
    for (const file of ['bootstrap.js', 'photoshop.js', 'uxp.js']) {
        const path = require.resolve('../PanelRuntime/' + file);
        vm.runInContext(fs.readFileSync(path, 'utf8'), composite, {filename: path});
    }
    const compositePS = composite.require('photoshop');
    let observedKind;
    await compositePS.action.addNotificationListener(['select'], () => {
        observedKind = compositePS.app.activeDocument.activeLayers[0].kind;
    });
    editableLayer = {name: 'Private rendered effect', generatorSettings: {amount: 23}};
    await compositePS.core.executeAsModal(() => compositePS.action.batchPlay([makeSmart]));
    assert.equal(observedKind, constants.LayerKind.SMARTOBJECT);
    await compositePS.core.executeAsModal(async () => {
        const [metadata] = await compositePS.action.batchPlay([settings]);
        assert.deepEqual(copy(metadata.generatorSettings), {amount: 23});
        releaseLayers = true;
        await compositePS.action.batchPlay([{_obj: 'placedLayerConvertToLayers'}]);
        releaseLayers = false;
        capturedSource = true;
    });
    editableLayer = undefined;
    capturedSource = false;
    assert.equal(observedKind, constants.LayerKind.PIXEL);
    const [reset] = compositePS.action.batchPlay([{_obj: 'get', _target: [active('layer')]}], {synchronousExecution: true});
    assert.equal(reset.layerKind, 1);
    assert.equal(reset.generatorSettings, undefined);
    await compositePS.core.executeAsModal(() => compositePS.action.batchPlay([makeSmart]));

    // Returned ActionJSON must not alias the last successful metadata. A client commonly edits
    // a returned settings object to prepare its next Apply; even a fatal workspace failure must
    // leave the committed source kind/settings intact, and another Apply must work in this panel.
    const committedSettings = {amount: 30, channels: {red: [10, 20, 30], blue: {weight: 0.5}},
        steps: [{name: 'Own synthetic step', samples: [1, 2]}]};
    editableLayer = {name: 'Own editable rollback fixture', generatorSettings: copy(committedSettings)};
    const detached = vm.createContext({...context, window: {...context.window},
        pluginCraftConfig: {...context.pluginCraftConfig, editableLayer: copy(editableLayer)}});
    for (const file of ['bootstrap.js', 'photoshop.js', 'uxp.js']) {
        const path = require.resolve('../PanelRuntime/' + file);
        vm.runInContext(fs.readFileSync(path, 'utf8'), detached, {filename: path});
    }
    const detachedPS = detached.require('photoshop');
    const settingsGet = {_obj: 'get', _target: [{_property: 'generatorSettings'}, active('layer')]};
    const layerGet = {_obj: 'get', _target: [active('layer')]};
    const readSettings = () => detachedPS.action.batchPlay([settingsGet], {synchronousExecution: true})[0].generatorSettings;
    const mutateSettings = value => {
        value.amount = 99;
        value.channels.red[0] = 99;
        value.channels.blue.weight = 99;
        value.steps[0].samples.push(99);
        value.steps.push({name: 'Uncommitted step'});
    };
    mutateSettings(readSettings());
    assert.deepEqual(copy(readSettings()), committedSettings, 'a property read must return detached nested objects and arrays');
    const [wholeLayer] = detachedPS.action.batchPlay([layerGet], {synchronousExecution: true});
    mutateSettings(wholeLayer.generatorSettings);
    assert.deepEqual(copy(readSettings()), committedSettings, 'a complete layer descriptor must also be detached');

    const beforeFailure = commits;
    await assert.rejects(detachedPS.core.executeAsModal(async () => {
        const [nativeSettings] = await detachedPS.action.batchPlay([settingsGet]);
        mutateSettings(nativeSettings.generatorSettings);
        assert.deepEqual(copy(readSettings()), committedSettings, 'native workspace property replies must not alias its cached snapshot');
        const [nativeLayer] = await detachedPS.action.batchPlay([layerGet]);
        mutateSettings(nativeLayer.generatorSettings);
        assert.deepEqual(copy(readSettings()), committedSettings);
        const [failure] = await detachedPS.action.batchPlay([{_obj: 'forceFailure'}]);
        assert.equal(failure._obj, 'error');
    }), /Unsupported operation/);
    assert.equal(commits, beforeFailure, 'a refused operation is not delivered');
    assert.equal(detachedPS.app.activeDocument.activeLayers[0].kind, constants.LayerKind.SMARTOBJECT);
    assert.deepEqual(copy(readSettings()), committedSettings);

    const nextSettings = {...copy(committedSettings), amount: 45};
    await detachedPS.core.executeAsModal(async () => {
        assert.deepEqual(copy(readSettings()), committedSettings, 'the retry opens the last successful source');
        await detachedPS.action.batchPlay([makeSmart]);
        editableLayer = {name: 'Own editable rollback fixture', generatorSettings: copy(nextSettings)};
    });
    assert.equal(commits, beforeFailure + 1, 'a setting Apply after the refusal succeeds without reopening the panel');
    assert.deepEqual(copy(readSettings()), nextSettings, 'only the successful host result advances the cached settings');
    console.log('Native Photoshop modal routing, stable IDs, scoped PSD tokens, pixel transfers, and rollback passed.');
}

let finished = false;
main().then(() => { finished = true; }, error => { console.error(error); process.exitCode = 1; });
// A check that awaits an event which never comes leaves Node nothing to run, and it would exit 0.
process.on('exit', () => {
    if (!finished && !process.exitCode) {
        console.error('PanelNativeActions stopped before every check finished.');
        process.exitCode = 1;
    }
});
