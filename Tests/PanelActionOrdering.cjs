'use strict';
// The panel runtime against a host that follows UXPPanelHost.handleActionWorkspace: one worker per
// operation, ended by any failed edit, kept after a failed read, requests owned by the operation
// that began it, and the first failure kept as the notice and as the reply to later requests.
// Covers what a plug-in sees when a step fails, when it continues after the failure, and when
// several Applies overlap (a burst of setting changes, or one made while a result is delivered).

const assert = require('node:assert/strict');
const { webcrypto } = require('node:crypto');
const fs = require('node:fs');
const vm = require('node:vm');

const REFUSED = 'too large to transform: the transformed layer "A" would be 9000 x 9000 px (309 MB), more than the 256 MB the Photoshop filter workspace allows for one transform result on this Mac; the document was not changed';
const CLOSED = 'The Photoshop action workspace has closed.';
const BUSY = 'The Photoshop action workspace is unavailable or busy.';
const copy = value => JSON.parse(JSON.stringify(value));
const tick = ms => new Promise(resolve => setTimeout(resolve, ms));

function makeHost({ failStep, workerDelay = 1, deliveryDelay = 1 } = {}) {
    const log = [];
    const notices = [];
    let workspace = null, owner = null, failure = null, inFlight = false, applyInFlight = false, generation = 0;
    let commits = 0;
    const layer = { id: 7, name: 'Result', kind: 'Smart Object', visible: true, opacity: 1, blend: 'Normal', bounds: [0, 0, 2, 2],
        actionProperties: { generatorSettings: { s: 1 } } };
    const state = { documentId: 41, name: 'Doc', width: 2, height: 2, resolution: 72, layers: [layer], activeLayer: 7, selectedLayers: [7] };
    async function actionWorkspace(params) {
        const entry = { command: params.command, obj: params.descriptor?._obj, tag: params.descriptor?.tag, owner: params.transaction };
        log.push(entry);
        if (params.transaction != null && owner != null && params.transaction !== owner && params.command !== 'begin') {
            entry.out = 'stale';
            if (params.command === 'abort') return true;
            throw new Error('This Photoshop operation has already ended.');
        }
        let current;
        try {
            if (inFlight || applyInFlight) throw new Error(BUSY);
            if (params.command === 'abort') { workspace = null; entry.out = 'ok'; return true; }
            if (params.command === 'begin') {
                if (workspace) throw new Error('The Photoshop action workspace needs a canvas of at most 16,777,216 pixels.');
                workspace = { id: ++generation, alive: true }; owner = params.transaction; failure = null;
            } else if (!workspace) {
                if (failure) { entry.out = 'first failure (no notice)'; throw Object.assign(new Error(failure), { quiet: true }); }
                throw new Error(CLOSED);
            }
            current = workspace;
        } catch (error) {
            if (!error.quiet) { notices.push(error.message); entry.out = 'ERR(sync,notice): ' + error.message; }
            throw error;
        }
        inFlight = true;
        await tick(workerDelay);
        let outcome = null;
        if (!current.alive) outcome = { message: CLOSED };
        else if (params.command === 'step') {
            const message = failStep?.(params.descriptor);
            // The worker keeps serving after a failed read and exits after a failed edit.
            if (message) outcome = { message, recoverable: params.descriptor._obj === 'get' };
            if (outcome && !outcome.recoverable) current.alive = false;
        }
        if (params.command === 'finish') current.alive = false;
        inFlight = false;
        if (workspace !== current) { entry.out = 'ERR(stale completion): ' + CLOSED; throw new Error(CLOSED); }
        if (outcome?.recoverable) { entry.out = 'ERR(read, kept): ' + outcome.message; throw new Error(outcome.message); }
        if (outcome) {
            workspace = null; failure = outcome.message; notices.push(outcome.message);
            entry.out = 'ERR(notice): ' + outcome.message;
            throw new Error(outcome.message);
        }
        if (params.command === 'finish') {
            workspace = null; applyInFlight = true;
            await tick(deliveryDelay);
            applyInFlight = false; entry.out = 'delivered'; commits++;
            return { editableLayer: { name: 'Result', generatorSettings: { s: 1 } } };
        }
        entry.out = 'ok';
        if (params.command === 'begin') return { state };
        return { result: params.descriptor._obj === 'get' ? { ok: 1 } : {}, state };
    }
    async function postMessage(message) {
        const { operation, params } = copy(message);
        if (operation === 'actionWorkspace') return actionWorkspace(params);
        if (operation === 'unsupportedPhotoshopAction') { notices.push('unsupported ' + params.name); return true; }
        if (operation === 'storageEntry') return null;
        if (operation === 'pixels') return { size: 16, base64: Buffer.alloc(16).toString('base64') };
        throw new Error('unexpected ' + operation);
    }
    const context = {
        window: { fetch, webkit: { messageHandlers: { pluginCraft: { postMessage } } } },
        location: new URL('plugincraft://panel/index.html'), URL, Request, Response, TextEncoder, TextDecoder, crypto: webcrypto,
        Uint8Array, atob, btoa, setTimeout, navigator: { language: 'en' },
        pluginCraftConfig: { width: 2, height: 2, dpi: 72, documentName: 'Doc', layerName: 'Result', pluginID: 't',
            nativeActions: true, persistentApply: true, assets: [], panels: [{ id: 't' }],
            editableLayer: { name: 'Result', generatorSettings: { s: 1 } } }
    };
    vm.createContext(context);
    for (const file of ['bootstrap.js', 'photoshop.js', 'uxp.js']) {
        const path = require.resolve('../PanelRuntime/' + file);
        vm.runInContext(fs.readFileSync(path, 'utf8'), context, { filename: path });
    }
    return { ps: context.require('photoshop'), log, notices, get commits() { return commits; } };
}

const op = (name, tag) => ({ _obj: name, _target: [{ _ref: 'layer', _enum: 'ordinal', _value: 'targetEnum' }], tag });
function playlist(n, special = {}) {
    return Array.from({ length: n }, (_, i) => op(i === 0 ? 'newPlacedLayer' : special[i] ?? 'set', i));
}

// The driver shape observed in the halftone panel: one awaited batchPlay per entry inside a
// suspended history, results not inspected, errors only logged.
async function apply(ps, ops, label, trace, options = {}) {
    try {
        await ps.core.executeAsModal(async ctx => {
            let suspension;
            try {
                suspension = await ctx.hostControl.suspendHistory({ documentID: ps.app.activeDocument.id, name: 'Halftone' });
                for (const entry of ops) {
                    const [result] = await ps.action.batchPlay([entry], { synchronousExecution: true, ...options });
                    if (result?._obj === 'error') trace.push(`${label}: step ${entry.tag} error "${result.message}"`);
                }
            } finally { if (suspension) await ctx.hostControl.resumeHistory(suspension); }
        }, { commandName: 'Halftone' });
        trace.push(`${label}: resolved`);
    } catch (error) { trace.push(`${label}: rejected "${error.message}"`); }
}

const steps = host => host.log.filter(e => e.command === 'step').map(e => `${e.owner}:${e.tag}`);

async function main() {
    const refuse = d => d._obj === 'transform' ? REFUSED : null;

    // The first failure is the notice and the reason the Apply fails; a retry runs again.
    {
        const host = makeHost({ failStep: refuse });
        const trace = [];
        await apply(host.ps, playlist(6, { 3: 'transform' }), 'apply', trace);
        await apply(host.ps, playlist(6, { 3: 'transform' }), 'retry', trace);
        assert.deepEqual(host.notices, [REFUSED, REFUSED]);
        assert.deepEqual(trace.filter(t => t.includes('rejected')), [`apply: rejected "${REFUSED}"`, `retry: rejected "${REFUSED}"`]);
        assert.equal(host.commits, 0);
        assert.equal(host.log.filter(e => e.command === 'begin').length, 2);
    }

    // A plug-in that continues after the failure (continueOnError, or its next awaited step) no
    // longer replaces the cause with "workspace has closed": later steps are not sent at all.
    {
        const host = makeHost({ failStep: refuse });
        const trace = [];
        await host.ps.core.executeAsModal(async () => {
            const results = await host.ps.action.batchPlay(playlist(6, { 3: 'transform' }), { continueOnError: true });
            trace.push(copy(results.map(r => r._obj === 'error' ? r.message : 'ok')));
        }, { commandName: 'Halftone' }).catch(error => trace.push('rejected ' + error.message));
        assert.deepEqual(trace[0], ['ok', 'ok', 'ok', REFUSED, REFUSED, REFUSED]);
        assert.equal(trace[1], 'rejected ' + REFUSED);
        assert.deepEqual(host.notices, [REFUSED]);
        assert.deepEqual(host.log.map(e => e.command), ['begin', 'step', 'step', 'step', 'step', 'abort']);
    }
    {
        const host = makeHost({ failStep: refuse });
        const trace = [];
        await apply(host.ps, playlist(6, { 3: 'transform' }), 'apply', trace, { synchronousExecution: false });
        assert.deepEqual(host.notices, [REFUSED]);
        assert.ok(trace.every(t => !t.includes(CLOSED)), trace.join('\n'));
    }

    // A failed read (a property PhotoCraft cannot report) leaves the workspace open: the plug-in
    // goes on and its result is applied once.
    {
        const host = makeHost({ failStep: d => d._obj === 'get' ? 'The requested property is unavailable.' : null });
        const trace = [];
        const ops = playlist(6);
        ops[2] = { _obj: 'get', _target: [{ _property: 'noSuchProperty' }, { _ref: 'layer', _enum: 'ordinal', _value: 'targetEnum' }], tag: 2 };
        await apply(host.ps, ops, 'apply', trace, { synchronousExecution: false });
        assert.deepEqual(trace, ['apply: step 2 error "The requested property is unavailable."', 'apply: resolved']);
        assert.deepEqual(host.notices, []);
        assert.equal(host.commits, 1);
    }

    // A second Apply made while the first is running waits for it: no step of one lands in the
    // other's workspace, each is applied once in call order, and a failure stays with its own Apply.
    for (const failing of [false, true]) {
        const host = makeHost({ failStep: failing ? refuse : null, workerDelay: 3 });
        const trace = [];
        const first = apply(host.ps, playlist(8, failing ? { 5: 'transform' } : {}), 'apply1', trace);
        await tick(8);
        const second = apply(host.ps, playlist(8), 'apply2', trace);
        await Promise.all([first, second]);
        const order = steps(host);
        const owners = [...new Set(order.map(s => s.split(':')[0]))];
        assert.equal(owners.length, 2, order.join(' '));
        const firstOwner = order.filter(s => s.startsWith(owners[0] + ':'));
        assert.deepEqual(order.slice(0, firstOwner.length), firstOwner, 'the second Apply starts after the first ends: ' + order.join(' '));
        assert.equal(host.commits, failing ? 1 : 2);
        assert.deepEqual(trace.filter(t => t.includes('resolved') || t.includes('rejected')),
            failing ? [`apply1: rejected "${REFUSED}"`, 'apply2: resolved'] : ['apply1: resolved', 'apply2: resolved']);
        assert.ok(host.log.every(e => !e.out?.startsWith('ERR(sync')), 'no busy or closed notices');
    }

    // One made while the previous result is delivered is applied after it rather than dropped.
    {
        const host = makeHost({ deliveryDelay: 30 });
        const trace = [];
        const first = apply(host.ps, playlist(4), 'apply1', trace);
        await tick(12);
        const second = apply(host.ps, playlist(4), 'apply2', trace);
        await Promise.all([first, second]);
        assert.deepEqual(trace, ['apply1: resolved', 'apply2: resolved']);
        assert.equal(host.commits, 2);
        assert.deepEqual(host.notices, []);
    }

    // A burst of five Applies: all run, one at a time, in order; the last settings are applied last.
    {
        const host = makeHost({ workerDelay: 2 });
        const trace = [];
        const runs = [];
        for (let i = 0; i < 5; i++) { runs.push(apply(host.ps, playlist(3), 'apply' + i, trace)); await tick(3); }
        await Promise.all(runs);
        assert.deepEqual(trace, ['apply0: resolved', 'apply1: resolved', 'apply2: resolved', 'apply3: resolved', 'apply4: resolved']);
        assert.equal(host.commits, 5);
        const owners = host.log.filter(e => e.command === 'finish').map(e => e.owner);
        assert.deepEqual(owners, [...owners].sort((a, b) => a - b));
    }

    // Nested executeAsModal still runs inside the operation: awaited from its own code, and even
    // started while one of its own requests is pending (it joins once the operation waits on it).
    {
        const host = makeHost();
        await host.ps.core.executeAsModal(async () => {
            await host.ps.action.batchPlay([op('newPlacedLayer', 0)]);
            await host.ps.core.executeAsModal(async () => { await host.ps.action.batchPlay([op('set', 1)]); });
            const [, nested] = await Promise.all([
                host.ps.action.batchPlay([op('set', 2)]),
                host.ps.core.executeAsModal(async ({ hostControl }) => {
                    const inner = await hostControl.suspendHistory({ documentID: host.ps.app.activeDocument.id, name: 'Inner' });
                    await host.ps.action.batchPlay([op('set', 3)]);
                    await hostControl.resumeHistory(inner);
                    return 'nested';
                })
            ]);
            assert.equal(nested, 'nested');
        }, { commandName: 'Outer' });
        assert.equal(host.commits, 1);
        assert.equal(new Set(host.log.map(e => e.owner)).size, 1, 'one operation, one workspace');
        assert.deepEqual(steps(host).map(s => s.split(':')[1]).sort(), ['0', '1', '2', '3']);
    }

    // An inner scope's history suspension no longer replaces the outer one.
    {
        const host = makeHost();
        await host.ps.core.executeAsModal(async ({ hostControl }) => {
            const outer = await hostControl.suspendHistory({ documentID: host.ps.app.activeDocument.id, name: 'Outer' });
            await host.ps.action.batchPlay([op('newPlacedLayer', 0)]);
            await host.ps.core.executeAsModal(async ({ hostControl: inner }) => {
                const id = await inner.suspendHistory({ documentID: host.ps.app.activeDocument.id, name: 'Inner' });
                await inner.resumeHistory(id);
            });
            await hostControl.resumeHistory(outer);
        });
        assert.equal(host.commits, 1);
    }
    console.log('Native action failures, recoverable reads, overlapping Applies, and nested operations passed.');
}

main().catch(error => { console.error(error); process.exitCode = 1; });
