'use strict';
// Original SDK integration fixture: loads the production color picker and Photoshop runtime.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const [pickerPath = require.resolve('../PanelRuntime/color-picker.js'), sdkPath = require.resolve('../PanelRuntime/photoshop.js')] = process.argv.slice(2);

const pixel = { id: 3, name: 'Original', kind: 'Smart Object', visible: true, opacity: 1, blend: 'Normal', bounds: [0, 0, 2, 2] };
const state = { documentId: 0, name: 'Doc', width: 2, height: 2, resolution: 96, layers: [pixel], activeLayer: 3, selectedLayers: [3] };
const pick = (red = 1, grain = 2, blue = 3) => ({ _obj: 'showColorPicker', _target: [{ _ref: 'application' }], color: { _obj: 'RGBColor', red, grain, blue } });
const setA = { _obj: 'set', _target: [{ _ref: 'layer', _enum: 'ordinal', _value: 'targetEnum' }], to: { _obj: 'layer', name: 'A' } };
const setB = { ...setA, to: { _obj: 'layer', name: 'B' } };

function load({ native, answer, stepResult = {} }) {
    const log = [];
    async function request(operation, params) {
        if (operation === 'colorPicker') { log.push(['picker', params.red]); return answer(params); }
        if (operation === 'actionRuntime') { log.push(['runtime', params.phase + (params.reason ? ':' + params.reason : '')]); return true; }
        if (operation === 'unsupportedPhotoshopAction') { log.push(['unsupported', params.name]); return true; }
        assert.equal(operation, 'actionWorkspace');
        log.push([params.command, params.descriptor?.to?.name ?? params.descriptor?._obj]);
        if (params.command === 'begin') return { state };
        if (params.command === 'step') return { state, result: stepResult };
        if (params.command === 'finish') return { capturedSource: true };
        return true;
    }
    const job = { width: 2, height: 2, request, ...(native ? { nativeActions: true, persistentApply: true, editableLayer: { name: 'Original' } } : {}),
        writeWorkspacePixels: async () => { log.push(['writePixels']); return {state}; },
        pixels: async () => new Uint8Array(16), commit: async () => true };
    const context = vm.createContext({ Uint8Array, setTimeout, setImmediate, pluginCraftJob: job });
    vm.runInContext(fs.readFileSync(pickerPath, 'utf8'), context, { filename: pickerPath });
    vm.runInContext(fs.readFileSync(sdkPath, 'utf8'), context, { filename: sdkPath });
    return { ps: context.pluginCraftPhotoshop, log };
}
const chosen = params => ({ id: params.id, state: 'chosen', red: 10.5, green: 20, blue: 30 });
const cancel = params => ({ id: params.id, state: 'cancelled' });
const plain = v => JSON.parse(JSON.stringify(v));
const rgb = { _obj: 'RGBColor', red: 10.5, grain: 20, blue: 30 };
const color = { color: {...rgb}, RGBFloatColor: {...rgb} };

(async () => {
    // A. Virtual, outside a modal operation.
    let { ps, log } = load({ native: false, answer: chosen });
    assert.deepEqual(plain(await ps.action.batchPlay([pick()])), [color]);
    assert.deepEqual(log, [['picker', 1]]);

    // B. Virtual modal, cancel, the plug-in continues: success, no unsupported, no failure.
    ({ ps, log } = load({ native: false, answer: cancel }));
    const out = await ps.core.executeAsModal(async () => ps.action.batchPlay([pick(), setA]));
    assert.equal(out.length, 1, 'cancel stops the batch without continueOnError');
    assert.equal(out[0].result, -128);
    assert.deepEqual(log, [['runtime', 'begin'], ['picker', 1], ['runtime', 'succeeded']]);

    // C. Plug-in rethrows the cancel message: rejected with its error, phase cancelled, no banner.
    ({ ps, log } = load({ native: false, answer: cancel }));
    await assert.rejects(ps.core.executeAsModal(async () => {
        const [r] = await ps.action.batchPlay([pick()]);
        if (r._obj === 'error') throw new Error(r.message);
    }), /cancelled/);
    assert.deepEqual(log, [['runtime', 'begin'], ['picker', 1], ['runtime', 'cancelled:userCancelled']]);

    // D. An unrelated failure after a cancel is still a failure.
    ({ ps, log } = load({ native: false, answer: cancel }));
    await assert.rejects(ps.core.executeAsModal(async () => { await ps.action.batchPlay([pick()]); throw new Error('Disk full'); }), /Disk full/);
    assert.deepEqual(log.at(-1), ['runtime', 'failed']);

    // E. Native workspace: order preserved, picker is not a worker step.
    ({ ps, log } = load({ native: true, answer: chosen }));
    const ordered = await ps.core.executeAsModal(async () => ps.action.batchPlay([setA, pick(7), setB]));
    assert.deepEqual(plain(ordered), [{}, color, {}]);
    assert.deepEqual(log, [['runtime', 'begin'], ['begin', undefined], ['step', 'A'], ['picker', 7], ['step', 'B'], ['finish', undefined], ['runtime', 'succeeded']]);

    // F. Native, color only: no finish (no document change or history), workspace aborted, success.
    ({ ps, log } = load({ native: true, answer: chosen }));
    assert.deepEqual(plain(await ps.core.executeAsModal(async () => ps.action.batchPlay([pick()]))), [color]);
    assert.deepEqual(log, [['runtime', 'begin'], ['begin', undefined], ['picker', 1], ['runtime', 'succeeded'], ['abort', undefined]]);

    // G. Native cancel: stops the batch; continueOnError runs the rest and its change still applies.
    ({ ps, log } = load({ native: true, answer: cancel }));
    let res = await ps.core.executeAsModal(async () => ps.action.batchPlay([pick(), setB]));
    assert.equal(res.length, 1);
    assert.equal(log.some(e => e[0] === 'step' || e[0] === 'finish'), false);
    ({ ps, log } = load({ native: true, answer: cancel }));
    res = await ps.core.executeAsModal(async () => ps.action.batchPlay([pick(), setB], { continueOnError: true }));
    assert.equal(res.length, 2);
    assert.deepEqual(log.slice(2), [['picker', 1], ['step', 'B'], ['finish', undefined], ['runtime', 'succeeded']]);

    // H. Native: staged change, then the user cancels and the plug-in throws: aborted, no banner.
    ({ ps, log } = load({ native: true, answer: cancel }));
    await assert.rejects(ps.core.executeAsModal(async () => {
        await ps.action.batchPlay([setA]);
        const [r] = await ps.action.batchPlay([pick()]);
        if (r._obj === 'error') throw new Error(r.message);
    }));
    assert.deepEqual(log, [['runtime', 'begin'], ['begin', undefined], ['step', 'A'], ['picker', 1], ['runtime', 'cancelled:userCancelled'], ['abort', undefined]]);
    assert.equal(log.some(e => e[0] === 'unsupported' || e[0] === 'finish'), false);

    // I. A chooser/read-only history scope can be discarded without failing its chosen result.
    // Editable modal entry starts a workspace, but begin is not a document mutation.
    for (const native of [false, true]) {
        ({ ps, log } = load({ native, answer: chosen }));
        const picked = await ps.core.executeAsModal(async ({hostControl}) => {
            const id = await hostControl.suspendHistory({documentID: ps.app.activeDocument.id, name: 'Choose ink'});
            const [reply] = await ps.action.batchPlay([pick()]);
            await hostControl.resumeHistory(id, false);
            return reply;
        });
        assert.deepEqual(plain(picked), color);
        assert.equal(log.some(e => e[0] === 'finish'), false, 'picking a color makes no document history');
        assert.equal(log.some(e => e[0] === 'runtime' && e[1] === 'failed'), false);
        // The consumer receives the chosen channels and uses them in the following Apply.
        if (native) {
            const {red, grain, blue} = picked.RGBFloatColor;
            const to = { _obj: 'layer', name: `Chosen ${red}/${grain}/${blue}` };
            await ps.core.executeAsModal(() => ps.action.batchPlay([{...setA, to}]));
            assert.ok(log.some(e => e[0] === 'step' && e[1] === 'Chosen 10.5/20/30'));
            assert.equal(log.filter(e => e[0] === 'finish').length, 1);
        }
    }

    // J. An earlier native edit survives discarding a later, read-only nested scope.
    ({ ps, log } = load({ native: true, answer: chosen }));
    await ps.core.executeAsModal(async ({hostControl}) => {
        await ps.action.batchPlay([setA]);
        const outer = await hostControl.suspendHistory({documentID: ps.app.activeDocument.id, name: 'Read only outer'});
        const inner = await hostControl.suspendHistory({documentID: ps.app.activeDocument.id, name: 'Choose only'});
        await ps.action.batchPlay([pick()]);
        await hostControl.resumeHistory(inner, false);
        await hostControl.resumeHistory(outer, false);
    });
    assert.equal(log.filter(e => e[0] === 'finish').length, 1);
    assert.equal(log.some(e => e[0] === 'runtime' && e[1] === 'failed'), false);

    // K. A mutation inside a discarded native scope must still refuse the whole operation.
    ({ ps, log } = load({ native: true, answer: chosen }));
    await assert.rejects(ps.core.executeAsModal(async ({hostControl}) => {
        const id = await hostControl.suspendHistory({documentID: ps.app.activeDocument.id, name: 'Mutating'});
        await ps.action.batchPlay([setA]);
        await hostControl.resumeHistory(id, false);
    }), /rolled back its history/);
    assert.equal(log.some(e => e[0] === 'finish'), false);
    assert.deepEqual(log.at(-1), ['abort', undefined]);

    // M. Cancel followed by a read-only rollback retains the user's cancellation classification.
    ({ ps, log } = load({ native: true, answer: cancel }));
    await assert.rejects(ps.core.executeAsModal(async ({hostControl}) => {
        const id = await hostControl.suspendHistory({documentID: ps.app.activeDocument.id, name: 'Cancel choice'});
        const [reply] = await ps.action.batchPlay([pick()]);
        await hostControl.resumeHistory(id, false);
        throw new Error(reply.message);
    }), /cancelled/);
    assert.ok(log.some(e => e[0] === 'runtime' && e[1] === 'cancelled:userCancelled'));
    assert.equal(log.some(e => e[0] === 'finish' || (e[0] === 'runtime' && e[1] === 'failed')), false);

    // N. A get-only scope is read-only even when it asks the native worker for a property.
    ({ ps, log } = load({ native: true, answer: chosen }));
    await ps.core.executeAsModal(async ({hostControl}) => {
        const id = await hostControl.suspendHistory({documentID: ps.app.activeDocument.id, name: 'Inspect'});
        await ps.action.batchPlay([{_obj: 'get', _target: [{_property: 'ownProbe'}, {_ref: 'layer', _enum: 'ordinal', _value: 'targetEnum'}]}]);
        await hostControl.resumeHistory(id, false);
    });
    assert.ok(log.some(e => e[0] === 'step' && e[1] === 'get'));
    assert.equal(log.some(e => e[0] === 'finish' || (e[0] === 'runtime' && e[1] === 'failed')), false);

    // O. Work queued before suspendHistory belongs outside its read-only span and still applies.
    ({ ps, log } = load({ native: true, answer: chosen }));
    await ps.core.executeAsModal(async ({hostControl}) => {
        ps.action.batchPlay([setA]);
        const id = await hostControl.suspendHistory({documentID: ps.app.activeDocument.id, name: 'After queued edit'});
        await ps.action.batchPlay([pick()]);
        await hostControl.resumeHistory(id, false);
    });
    assert.equal(log.filter(e => e[0] === 'finish').length, 1);
    assert.equal(log.some(e => e[0] === 'runtime' && e[1] === 'failed'), false);

    // P. A failed worker step cannot be hidden by a rollback or replaced by its generic message.
    ({ ps, log } = load({ native: true, answer: chosen, stepResult: {_obj: 'error', message: 'Own worker failure'} }));
    await assert.rejects(ps.core.executeAsModal(async ({hostControl}) => {
        const id = await hostControl.suspendHistory({documentID: ps.app.activeDocument.id, name: 'Failing edit'});
        await ps.action.batchPlay([setA]);
        await hostControl.resumeHistory(id, false);
    }), /Own worker failure/);
    assert.equal(log.some(e => e[0] === 'finish'), false);
    assert.deepEqual(log.at(-1), ['abort', undefined]);

    // L. Unawaited native work queued inside a scope is settled before rollback is evaluated.
    ({ ps, log } = load({ native: true, answer: chosen }));
    await assert.rejects(ps.core.executeAsModal(async ({hostControl}) => {
        const id = await hostControl.suspendHistory({documentID: ps.app.activeDocument.id, name: 'Queued mutation'});
        ps.action.batchPlay([setB]);
        await hostControl.resumeHistory(id, false);
    }), /rolled back its history/);
    assert.equal(log.some(e => e[0] === 'finish'), false);
    assert.deepEqual(log.at(-1), ['abort', undefined]);

    // Q. A suspension starts at its call, including when the caller does not await it.
    // Earlier queued work belongs outside; work queued after the call belongs inside.
    for (const priorQueued of [false, true]) {
        ({ ps, log } = load({ native: true, answer: chosen }));
        await assert.rejects(ps.core.executeAsModal(async ({hostControl}) => {
            if (priorQueued) ps.action.batchPlay([setA]);
            const suspended = hostControl.suspendHistory({documentID: ps.app.activeDocument.id, name: 'Call boundary'});
            const later = ps.action.batchPlay([setB]);
            const id = await suspended;
            await later;
            await hostControl.resumeHistory(id, false);
        }), /rolled back its history/);
        assert.equal(log.some(e => e[0] === 'finish'), false, 'an inside mutation cannot escape its discarded scope');
    }

    // R. Resume ends the scope at its call; later native work remains outside and applies.
    for (const pendingRead of [false, true]) {
        ({ ps, log } = load({ native: true, answer: chosen }));
        await ps.core.executeAsModal(async ({hostControl}) => {
            const id = await hostControl.suspendHistory({documentID: ps.app.activeDocument.id, name: 'Read-only boundary'});
            if (pendingRead) ps.action.batchPlay([pick()]);
            const resumed = hostControl.resumeHistory(id, false);
            const later = ps.action.batchPlay([setB]);
            await resumed;
            await later;
        });
        assert.equal(log.filter(e => e[0] === 'finish').length, 1);
        assert.equal(log.some(e => e[0] === 'runtime' && e[1] === 'failed'), false);
    }

    // S. Virtual history keeps its synchronous boundary: later refusals cannot be erased.
    ({ ps, log } = load({ native: false, answer: chosen }));
    await assert.rejects(ps.core.executeAsModal(async ({hostControl}) => {
        const id = await hostControl.suspendHistory({documentID: ps.app.activeDocument.id, name: 'Virtual boundary'});
        const resumed = hostControl.resumeHistory(id, false);
        await ps.action.batchPlay([setA]); // This set is unsupported by the virtual fixture.
        await resumed;
    }), /The Photoshop action set is unavailable/);
    ({ ps, log } = load({ native: false, answer: chosen }));
    await ps.core.executeAsModal(async ({hostControl}) => {
        const suspended = hostControl.suspendHistory({documentID: ps.app.activeDocument.id, name: 'Virtual discard'});
        await ps.action.batchPlay([setA]);
        await hostControl.resumeHistory(await suspended, false);
    });

    // T. Native pixel writes count as mutations, so discarding their scope aborts delivery.
    ({ ps, log } = load({ native: true, answer: chosen }));
    await assert.rejects(ps.core.executeAsModal(async ({hostControl}) => {
        const id = await hostControl.suspendHistory({documentID: ps.app.activeDocument.id, name: 'Pixel write'});
        const doc = ps.app.activeDocument;
        const imageData = await ps.imaging.createImageDataFromBuffer(new Uint8Array(16), {width: 2, height: 2, components: 4});
        await ps.imaging.putPixels({documentID: doc.id, layerID: doc.activeLayers[0].id, imageData});
        await hostControl.resumeHistory(id, false);
    }), /rolled back its history/);
    assert.ok(log.some(e => e[0] === 'writePixels'));
    assert.equal(log.some(e => e[0] === 'finish'), false);
    assert.deepEqual(log.at(-1), ['abort', undefined]);

    console.log('sdk-hook-sim: all scenarios passed');
})().catch(e => { console.error(e); process.exitCode = 1; });
