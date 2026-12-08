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

function load({ native, answer }) {
    const log = [];
    async function request(operation, params) {
        if (operation === 'colorPicker') { log.push(['picker', params.red]); return answer(params); }
        if (operation === 'actionRuntime') { log.push(['runtime', params.phase + (params.reason ? ':' + params.reason : '')]); return true; }
        if (operation === 'unsupportedPhotoshopAction') { log.push(['unsupported', params.name]); return true; }
        assert.equal(operation, 'actionWorkspace');
        log.push([params.command, params.descriptor?.to?.name ?? params.descriptor?._obj]);
        if (params.command === 'begin') return { state };
        if (params.command === 'step') return { state, result: {} };
        if (params.command === 'finish') return { capturedSource: true };
        return true;
    }
    const job = { width: 2, height: 2, request, ...(native ? { nativeActions: true, persistentApply: true, editableLayer: { name: 'Original' } } : {}),
        pixels: async () => new Uint8Array(16), commit: async () => true };
    const context = vm.createContext({ Uint8Array, setTimeout, setImmediate, pluginCraftJob: job });
    vm.runInContext(fs.readFileSync(pickerPath, 'utf8'), context, { filename: pickerPath });
    vm.runInContext(fs.readFileSync(sdkPath, 'utf8'), context, { filename: sdkPath });
    return { ps: context.pluginCraftPhotoshop, log };
}
const chosen = params => ({ id: params.id, state: 'chosen', red: 10.5, green: 20, blue: 30 });
const cancel = params => ({ id: params.id, state: 'cancelled' });
const plain = v => JSON.parse(JSON.stringify(v));
const color = { color: { _obj: 'RGBColor', red: 10.5, grain: 20, blue: 30 } };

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

    console.log('sdk-hook-sim: all scenarios passed');
})().catch(e => { console.error(e); process.exitCode = 1; });
