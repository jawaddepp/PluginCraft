'use strict';

// Headless checks for PanelRuntime/color-picker.js: the supported showColorPicker subset, the host
// reply contract, cancellation and the busy suspension. Run: node Tests/PanelColorPicker.cjs

const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

const path = require.resolve('../PanelRuntime/color-picker.js');

function load(job) {
    const context = vm.createContext({ ...(job ? { pluginCraftJob: job } : {}) });
    vm.runInContext(fs.readFileSync(path, 'utf8'), context, { filename: path });
    return context.pluginCraftColorPicker;
}

const observed = (color = { _obj: 'RGBColor', red: 12, grain: 34.5, blue: 255 }) =>
    ({ _obj: 'showColorPicker', _target: [{ _ref: 'application' }], color });
const plain = value => JSON.parse(JSON.stringify(value));
// The runtime runs in its own realm, so match its TypeError by name.
const typeError = error => error?.name === 'TypeError';

function checkRequests() {
    const picker = load();
    assert.deepEqual(plain(picker.parseRequest(observed())), { red: 12, green: 34.5, blue: 255 });
    assert.deepEqual(plain(picker.parseRequest({ _obj: 'showColorPicker', color: { _obj: 'RGBColor', red: 0, green: 1, blue: 2 } })),
        { red: 0, green: 1, blue: 2 }, 'green alias, no _target');
    assert.deepEqual(plain(picker.parseRequest({ ...observed(), _options: { dialogOptions: 'display', suppressProgressBar: true } })),
        { red: 12, green: 34.5, blue: 255 }, 'documented _options keys');
    assert.equal(Object.is(picker.parseRequest(observed({ _obj: 'RGBColor', red: -0, grain: 0, blue: 0 })).red, 0), true, '-0 is 0');
    assert.equal(picker.matches(observed()), true);
    assert.equal(picker.matches({ _obj: 'get' }), false);
    assert.equal(picker.matches(null), false);

    const refused = [
        ['boolean channel', observed({ _obj: 'RGBColor', red: true, grain: 0, blue: 0 })],
        ['string channel', observed({ _obj: 'RGBColor', red: '12', grain: 0, blue: 0 })],
        ['NaN', observed({ _obj: 'RGBColor', red: NaN, grain: 0, blue: 0 })],
        ['Infinity', observed({ _obj: 'RGBColor', red: 0, grain: Infinity, blue: 0 })],
        ['above 255', observed({ _obj: 'RGBColor', red: 0, grain: 0, blue: 255.5 })],
        ['below 0', observed({ _obj: 'RGBColor', red: -1, grain: 0, blue: 0 })],
        ['unit value', observed({ _obj: 'RGBColor', red: { _unit: 'percentUnit', _value: 5 }, grain: 0, blue: 0 })],
        ['missing blue', observed({ _obj: 'RGBColor', red: 0, grain: 0 })],
        ['missing green', observed({ _obj: 'RGBColor', red: 0, blue: 0 })],
        ['grain and green', observed({ _obj: 'RGBColor', red: 0, grain: 0, green: 0, blue: 0 })],
        ['alpha', observed({ _obj: 'RGBColor', red: 0, grain: 0, blue: 0, alpha: 1 })],
        ['CMYK', observed({ _obj: 'CMYKColorClass', cyan: 0, magenta: 0, yellowColor: 0, black: 0 })],
        ['Lab', observed({ _obj: 'labColor', luminance: 50, a: 0, b: 0 })],
        ['no color', { _obj: 'showColorPicker', _target: [{ _ref: 'application' }] }],
        ['array color', observed([0, 0, 0])],
        ['document target', { ...observed(), _target: [{ _ref: 'document', _id: 1 }] }],
        ['two targets', { ...observed(), _target: [{ _ref: 'application' }, { _ref: 'application' }] }],
        ['extra target key', { ...observed(), _target: [{ _ref: 'application', _id: 1 }] }],
        ['extra field', { ...observed(), title: 'Pick' }],
        ['unknown option', { ...observed(), _options: { other: true } }],
        ['bad dialog option', { ...observed(), _options: { dialogOptions: 'always' } }],
        ['bad progress option', { ...observed(), _options: { suppressProgressBar: 1 } }],
        ['other action', { _obj: 'set' }]
    ];
    for (const [name, descriptor] of refused) {
        assert.throws(() => picker.parseRequest(descriptor), typeError, name);
    }
}

function checkReplies() {
    const picker = load();
    assert.deepEqual(plain(picker.parseReply({ id: 3, state: 'chosen', red: 1.25, green: 2, blue: 3 }, 3)),
        { state: 'chosen', color: { red: 1.25, green: 2, blue: 3 } });
    assert.deepEqual(plain(picker.parseReply({ id: 3, state: 'cancelled' }, 3)), { state: 'cancelled' });
    for (const reply of [
        null, true, [], { id: 4, state: 'cancelled' }, { state: 'cancelled' }, { id: 3, state: 'canceled' },
        { id: 3, state: 'cancelled', red: 1 }, { id: 3, state: 'chosen', red: 1, green: 2 },
        { id: 3, state: 'chosen', red: 1, green: 2, blue: 300 }, { id: 3, state: 'chosen', red: 1, green: false, blue: 3 },
        { id: 3, state: 'chosen', red: 1, green: 2, blue: 3, alpha: 1 }, { id: '3', state: 'cancelled' }
    ]) {
        assert.throws(() => picker.parseReply(reply, 3), typeError, JSON.stringify(reply));
    }
}

async function checkRun() {
    const calls = [];
    let reply = (operation, params) => ({ id: params.id, state: 'chosen', red: 200.5, green: 100, blue: 0 });
    const job = { request: async (operation, params) => { calls.push([operation, plain(params)]); return reply(operation, params); } };
    const picker = load(job);

    // Both public result keys keep fractional 0..255 channels without sharing mutable state.
    const chosen = await picker.run(observed());
    assert.deepEqual(plain(chosen), {
        color: { _obj: 'RGBColor', red: 200.5, grain: 100, blue: 0 },
        RGBFloatColor: { _obj: 'RGBColor', red: 200.5, grain: 100, blue: 0 }
    });
    chosen.color.red = 0;
    assert.equal(chosen.RGBFloatColor.red, 200.5);
    chosen.RGBFloatColor.blue = 255;
    assert.equal(chosen.color.blue, 0);
    assert.deepEqual(calls.at(-1), ['colorPicker', { id: 1, red: 12, green: 34.5, blue: 255 }]);

    // Cancel is Adobe's -128 batchPlay element, not an unsupported-action error.
    reply = (operation, params) => ({ id: params.id, state: 'cancelled' });
    const cancelled = await picker.run(observed());
    assert.deepEqual(plain(cancelled), { _obj: 'error', message: 'The color choice was cancelled.', result: -128,
        number: -128, actionName: 'showColorPicker' });
    assert.equal(picker.isCancellation(cancelled), true);
    assert.equal(cancelled.unsupported, undefined);
    assert.equal(calls.at(-1)[1].id, 2, 'each request has its own ID');

    // A reply for another request, a malformed reply and a host error are error elements.
    reply = (operation, params) => ({ id: params.id + 1, state: 'cancelled' });
    let failed = await picker.run(observed());
    assert.equal(failed._obj, 'error');
    assert.equal(failed.result, undefined);
    assert.equal(failed.message, 'The host returned an invalid color picker reply.');
    reply = () => { throw new Error('Close the open dialog, then choose the color again.'); };
    failed = await picker.run(observed());
    assert.deepEqual(plain(failed), { _obj: 'error', actionName: 'showColorPicker',
        message: 'Close the open dialog, then choose the color again.' });
    assert.equal(picker.isCancellation(failed), false);

    // Invalid input never reaches the host.
    const before = calls.length;
    failed = await picker.run(observed({ _obj: 'RGBColor', red: 0, grain: 0, blue: 256 }));
    assert.equal(failed._obj, 'error');
    assert.equal(calls.length, before);

    // One picker at a time; the busy state is suspended while it waits and resumed once.
    let release;
    const events = [];
    reply = (operation, params) => new Promise(resolve => { release = () => resolve({ id: params.id, state: 'cancelled' }); });
    const suspendBusy = () => { events.push('suspend'); return () => events.push('resume'); };
    const first = picker.run(observed(), { request: job.request, suspendBusy });
    await new Promise(resolve => setImmediate(resolve));
    const second = await picker.run(observed(), { request: job.request, suspendBusy });
    assert.equal(second.message, 'A color picker is already open for this panel.');
    assert.deepEqual(events, ['suspend']);
    release();
    assert.equal((await first).result, -128);
    assert.deepEqual(events, ['suspend', 'resume']);

    // A throwing busy hook does not stop the choice; resume runs after a host failure too.
    reply = () => { throw new Error('closed'); };
    const resumed = [];
    await picker.run(observed(), { request: job.request, suspendBusy: () => () => resumed.push(true) });
    assert.deepEqual(resumed, [true]);
    reply = (operation, params) => ({ id: params.id, state: 'cancelled' });
    assert.equal((await picker.run(observed(), { request: job.request, suspendBusy: () => { throw new Error('x'); } })).result, -128);

    // Without a host bridge the action reports that it is unavailable.
    assert.equal((await load().run(observed())).message, 'The color picker is unavailable in this panel host.');

    // Only the user's cancel is classified as one.
    assert.equal(picker.isCancellationError({ number: -128 }), true);
    assert.equal(picker.isCancellationError({ result: -128 }), true);
    assert.equal(picker.isCancellationError(new Error(picker.cancelMessage)), false, 'message alone needs a returned cancel');
    assert.equal(picker.isCancellationError(new Error(picker.cancelMessage), true), true);
    assert.equal(picker.isCancellationError(new Error('Disk full'), true), false);
    assert.equal(picker.isCancellationError(Object.assign(new Error('x'), { number: 9 }), true), false);
    assert.equal(picker.isCancellationError(null, true), false);
    assert.equal(picker.isCancellationError('The color choice was cancelled.', true), false);

    // The global cannot be replaced or changed by a panel.
    assert.throws(() => { 'use strict'; picker.run = null; }, TypeError);
}

(async () => {
    checkRequests();
    checkReplies();
    await checkRun();
    console.log('PanelColorPicker: all checks passed');
})().catch(error => {
    console.error(error);
    process.exitCode = 1;
});
