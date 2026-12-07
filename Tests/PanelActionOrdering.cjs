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

function makeHost({ stateAfterStep, failStep, workerDelay = 1, deliveryDelay = 1, requestGate, deliveryGate,
    settingsForResult = () => ({ s: 1 }), nativeActions = true, runtimeBridgeFailure = false } = {}) {
    const log = [];
    const notices = [];
    const runtimeReports = [];
    let runtimeOwner = null, runtimeEnded = false, firstFailure = null, visibleNotice = null;
    const noteFailure = message => {
        notices.push(message);
        if (runtimeOwner != null && !runtimeEnded) firstFailure ??= message;
        visibleNotice = firstFailure ?? message;
    };
    let workspace = null, owner = null, failure = null, inFlight = false, applyInFlight = false, generation = 0;
    let commits = 0;
    const layer = { id: 7, name: 'Result', kind: 'Smart Object', visible: true, opacity: 1, blend: 'Normal', bounds: [0, 0, 2, 2],
        actionProperties: { generatorSettings: { s: 1 } } };
    const state = { documentId: 41, name: 'Doc', width: 2, height: 2, resolution: 72, layers: [layer], activeLayer: 7, selectedLayers: [7] };
    async function actionWorkspace(params) {
        const entry = { command: params.command, obj: params.descriptor?._obj, tag: params.descriptor?.tag, owner: params.transaction };
        if (params.descriptor) entry.descriptor = copy(params.descriptor);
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
            if (!error.quiet) { noteFailure(error.message); entry.out = 'ERR(sync,notice): ' + error.message; }
            throw error;
        }
        inFlight = true;
        await tick(workerDelay);
        await requestGate?.(params);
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
            workspace = null; failure = outcome.message; noteFailure(outcome.message);
            entry.out = 'ERR(notice): ' + outcome.message;
            throw new Error(outcome.message);
        }
        if (params.command === 'finish') {
            workspace = null; applyInFlight = true;
            await deliveryGate?.(params);
            await tick(deliveryDelay);
            applyInFlight = false; entry.out = 'delivered'; commits++;
            const settings = settingsForResult(log, params);
            layer.actionProperties.generatorSettings = copy(settings);
            return { editableLayer: { name: 'Result', generatorSettings: copy(settings) } };
        }
        entry.out = 'ok';
        if (params.command === 'begin') return { state };
        return { result: params.descriptor._obj === 'get' ? { ok: 1 } : {}, state: stateAfterStep?.(params, state, layer) ?? state };
    }
    async function postMessage(message) {
        const { operation, params } = copy(message);
        if (operation === 'actionRuntime') {
            runtimeReports.push(params);
            if (runtimeBridgeFailure) throw new Error('Own unavailable notice bridge');
            const {transaction: id, phase, message: text} = params;
            if (phase === 'begin') {
                if (runtimeOwner != null && id <= runtimeOwner) return false;
                runtimeOwner = id; runtimeEnded = false; firstFailure = null; visibleNotice = null;
                return true;
            }
            if (id !== runtimeOwner || runtimeEnded) return false;
            runtimeEnded = true;
            if (phase === 'succeeded') { firstFailure = null; visibleNotice = null; }
            else if (firstFailure == null) { firstFailure = text; visibleNotice = text; }
            return true;
        }
        if (operation === 'actionWorkspace') return actionWorkspace(params);
        if (operation === 'unsupportedPhotoshopAction') { noteFailure('unsupported ' + params.name); return true; }
        if (operation === 'storageEntry') return null;
        if (operation === 'pixels') return { size: 16, base64: Buffer.alloc(16).toString('base64') };
        throw new Error('unexpected ' + operation);
    }
    const context = {
        window: { fetch, webkit: { messageHandlers: { pluginCraft: { postMessage } } } },
        location: new URL('plugincraft://panel/index.html'), URL, Request, Response, TextEncoder, TextDecoder, crypto: webcrypto,
        Uint8Array, atob, btoa, setTimeout, navigator: { language: 'en' },
        pluginCraftConfig: { width: 2, height: 2, dpi: 72, documentName: 'Doc', layerName: 'Result', pluginID: 't',
            nativeActions, persistentApply: true, assets: [], panels: [{ id: 't' }],
            editableLayer: { name: 'Result', generatorSettings: { s: 1 } } }
    };
    vm.createContext(context);
    for (const file of ['bootstrap.js', 'photoshop.js', 'uxp.js']) {
        const path = require.resolve('../PanelRuntime/' + file);
        vm.runInContext(fs.readFileSync(path, 'utf8'), context, { filename: path });
    }
    return { context, ps: context.require('photoshop'), log, notices, runtimeReports,
        report: params => postMessage({operation: 'actionRuntime', params}), get visibleNotice() { return visibleNotice; },
        setInputEvent(event) { context.window.event = event; }, get commits() { return commits; } };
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
const settingsForPreset = (log, params) => ({ s: log.filter(e => e.command === 'step' && e.owner === params.transaction).at(-1).tag });
const readPreset = ps => ps.action.batchPlay([{ _obj: 'get',
    _target: [{ _property: 'generatorSettings' }, { _ref: 'layer', _enum: 'ordinal', _value: 'targetEnum' }]
}], { synchronousExecution: true })[0].generatorSettings.s;
const childState = (tag, state, layer) => ({ ...state, documentId: tag + 55, name: 'Temporary ' + tag,
    activeLayer: tag + 81, selectedLayers: [tag + 81],
    layers: [{ ...layer, id: tag + 81, name: 'Layer ' + tag, actionProperties: { generatorSettings: { s: 0 } } }] });

function installOwnedControls(context) {
    // This is an event-policy unit fixture using our actual widget constructors, not a claim
    // that these model events are physical browser input. The offscreen probe checks WebKit.
    class TestEvent {
        constructor(type, options = {}) { Object.assign(this, {type, isTrusted: false, eventPhase: 0, currentTarget: null}, options); }
        stopPropagation() { this.stopped = true; }
    }
    class Element {
        listeners = new Map();
        attrs = new Map();
        addEventListener(type, listener) { this.listeners.set(type, listener); }
        dispatchEvent(event) {
            event.currentTarget = this; event.eventPhase = 2;
            const previous = context.window.event;
            context.window.event = event;
            try {
                this.listeners.get(event.type)?.(event);
                const host = this.getRootNode?.().host;
                if (host && event.composed && event.bubbles && !event.stopped) host.dispatchEvent(event);
            } finally { context.window.event = previous; event.currentTarget = null; event.eventPhase = 0; }
        }
        attachShadow() {
            const children = new Map();
            this.shadowRoot = {host: this, append(...elements) { for (const element of elements) { children.set(element.localName, element); element.getRootNode = () => this; } },
                querySelector(type) { if (!children.has(type)) { const element = new Element(); element.localName = type; this.append(element); } return children.get(type); }};
            return this.shadowRoot;
        }
        click() {
            for (const type of ['input', 'change']) this.dispatchEvent(new TestEvent(type, {isTrusted: true, bubbles: true, composed: type === 'input'}));
        }
        toggleAttribute(key, value) { if (value) this.attrs.set(key, ''); else this.attrs.delete(key); }
        setAttribute(key, value) { this.attrs.set(key, value); }
    }
    context.Event = TestEvent;
    context.HTMLElement = Element;
    const classes = new Map();
    context.customElements = {get: name => classes.get(name), define: (name, constructor) => classes.set(name, constructor)};
    context.document = {createElement(name) { const element = new Element(); element.localName = name; return element; }};
    for (const name of ['spectrum-textfield', 'spectrum-controls']) {
        const path = require.resolve('../PanelRuntime/' + name + '.js');
        vm.runInContext(fs.readFileSync(path, 'utf8'), context, {filename: path});
    }
    return { TestEvent, create(name) { const widget = new (classes.get(name))(); widget.localName = name; return widget; } };
}

async function checkOwnedControlOrigins() {
    const host = makeHost({ stateAfterStep: (p, state, layer) => p.descriptor.tag === 100 ? childState(100, state, layer) : state });
    const { context, ps } = host;
    const { TestEvent, create } = installOwnedControls(context);
    let entered, release;
    const ready = new Promise(resolve => { entered = resolve; });
    const held = new Promise(resolve => { release = resolve; });
    const running = ps.core.executeAsModal(async () => { await ps.action.batchPlay([op('set', 100)]); entered(); await held; });
    await ready;
    for (const name of ['sp-checkbox', 'sp-textfield']) {
        const widget = create(name);
        const input = widget.shadowRoot.querySelector('input');
        const observed = [];
        let forwarded;
        widget.addEventListener('change', event => { forwarded = event; observed.push([event.isTrusted, ps.app.activeDocument.name, readPreset(ps)]); });
        input.dispatchEvent(new TestEvent('change', {isTrusted: true, bubbles: true, composed: false}));
        widget.dispatchEvent(forwarded);
        input.dispatchEvent(new TestEvent('change', {bubbles: true, composed: false}));
        assert.deepEqual(observed, [[false, 'Doc', 1], [false, 'Temporary 100', 0], [false, 'Temporary 100', 0]],
            'only our forwarding of a currently dispatching genuine source retains input ownership');
    }
    release(); await running;
}

async function checkProgrammaticControlActivation() {
    // Own control constructors model both browser paths: a composed native input and a
    // non-composed change forwarded by our widget. The real offscreen WebKit probe checks
    // that input.click() produces these events; this fixture checks their modal ownership.
    for (const kind of ['input', 'change']) for (const beganFromInput of [false, true]) {
        const host = makeHost({stateAfterStep: (p, state, layer) => p.descriptor.tag === 100 ? childState(100, state, layer) : state});
        const {TestEvent, create} = installOwnedControls(host.context);
        const checkbox = create('sp-checkbox');
        let nested, called = false;
        checkbox.addEventListener(kind, () => {
            called = true;
            assert.equal(host.ps.app.activeDocument.name, 'Temporary 100', 'a programmatic activation reads its caller’s working state');
            nested = host.ps.core.executeAsModal(() => host.ps.action.batchPlay([op('set', 101)]));
        });
        if (beganFromInput) host.setInputEvent(new TestEvent('click', {isTrusted: true}));
        const running = host.ps.core.executeAsModal(async () => {
            await host.ps.action.batchPlay([op('set', 100)]);
            checkbox.click();
            assert.equal(called, true);
            await nested;
        });
        host.setInputEvent(null);
        let timeout;
        try {
            await Promise.race([running, new Promise((_, reject) => {
                timeout = setTimeout(() => reject(new Error('Programmatic checkbox activation must not wait behind its own modal operation.')), 1000);
            })]);
        } finally { clearTimeout(timeout); }
        assert.equal(host.commits, 1, 'awaited input/change handlers remain in their caller’s workspace');
        assert.deepEqual(steps(host), ['1:100', '1:101']);
        assert.equal(host.ps.core.isModal, false);
        assert.equal(host.context.pluginCraftJob.controlActivationOrigin(), null);
    }

    // A programmatic activation inside a genuinely new input inherits that input, including
    // reentrant activation of another control. It still queues independently of the older A.
    {
        const host = makeHost({stateAfterStep: (p, state, layer) => p.descriptor.tag === 100 ? childState(100, state, layer) : state});
        const {TestEvent, create} = installOwnedControls(host.context);
        const first = create('sp-checkbox'), second = create('sp-checkbox');
        let entered, release, next;
        const ready = new Promise(resolve => { entered = resolve; });
        const held = new Promise(resolve => { release = resolve; });
        const running = host.ps.core.executeAsModal(async () => {
            await host.ps.action.batchPlay([op('set', 100)]); entered(); await held;
        });
        await ready;
        first.addEventListener('input', () => second.click());
        second.addEventListener('change', () => {
            assert.equal(host.ps.app.activeDocument.name, 'Doc', 'the distinct input reads committed state through nested control activations');
            next = host.ps.core.executeAsModal(() => host.ps.action.batchPlay([op('set', 1)]));
        });
        host.setInputEvent(new TestEvent('click', {isTrusted: true}));
        first.click();
        host.setInputEvent(null);
        assert.ok(next);
        assert.equal(host.context.pluginCraftJob.controlActivationOrigin(), null);
        release(); await Promise.all([running, next]);
        assert.equal(host.commits, 2);
        assert.deepEqual(steps(host), ['1:100', '2:1']);
    }

    // Exceptions restore both a nested activation scope and an outer scope whose authoritative
    // origin is null. A standalone widget without the bootstrap helper retains native click().
    {
        const host = makeHost();
        const {TestEvent, create} = installOwnedControls(host.context);
        const first = create('sp-checkbox'), throwing = create('sp-checkbox');
        const job = host.context.pluginCraftJob;
        throwing.addEventListener('input', () => { throw new Error('Own control handler failure'); });
        first.addEventListener('input', () => {
            assert.throws(() => throwing.click(), /Own control handler failure/);
            assert.equal(job.controlActivationOrigin().event, null, 'nested failure restores the original null input context');
            throw new Error('Own outer handler failure');
        });
        assert.throws(() => first.click(), /Own outer handler failure/);
        assert.equal(job.controlActivationOrigin(), null);
        const next = create('sp-checkbox'), current = new TestEvent('click', {isTrusted: true});
        next.addEventListener('change', () => { assert.equal(job.controlActivationOrigin().event, current); });
        host.setInputEvent(current); next.click(); host.setInputEvent(null);
        assert.equal(job.controlActivationOrigin(), null, 'a later activation does not inherit a failed scope');
        const legacyContext = vm.createContext({window: {}});
        const {create: createLegacy} = installOwnedControls(legacyContext);
        const legacy = createLegacy('sp-checkbox'), events = [];
        legacy.addEventListener('input', () => events.push('input'));
        legacy.addEventListener('change', () => events.push('change'));
        legacy.click();
        assert.deepEqual(events, ['input', 'change']);
    }
}

async function checkAwaitedDialogApply() {
    // An interactive operation shows a dialog and waits for its Apply button. The event
    // arrives from outside the running callback. Queuing it behind the outer turn deadlocks.
    for (const deferred of [false, true]) {
        const host = makeHost();
        let show, close;
        const shown = new Promise(resolve => { show = resolve; });
        const closed = new Promise(resolve => { close = resolve; });
        const dialog = { localName: 'dialog' };
        const button = { localName: 'button', parentElement: dialog };
        host.setInputEvent({ type: 'click', isTrusted: true, target: { localName: 'button' } });
        const outer = host.ps.core.executeAsModal(async () => {
            await host.ps.action.batchPlay([op('set', 'opened')]);
            show();
            await closed;
            await host.ps.action.batchPlay([op('set', 'closed')]);
        }, { commandName: 'Own dialog', interactive: true });
        host.setInputEvent(null);
        await shown;
        host.setInputEvent({ type: 'click', isTrusted: true, target: button, composedPath: () => [button, dialog] });
        const confirm = (async () => {
            if (deferred) await new Promise(resolve => host.context.setTimeout(resolve, 0));
            await host.ps.core.executeAsModal(() => host.ps.action.batchPlay([op('set', 'confirmed')]),
                { commandName: 'Own dialog confirmation' });
            close();
        })();
        host.setInputEvent(null);
        await Promise.all([outer, confirm]);
        assert.equal(host.commits, 1);
        assert.deepEqual(steps(host), ['1:opened', '1:confirmed', '1:closed']);
    }
}

async function checkPaintOwnership() {
    // Original two-swatch fixture. Fold only delivered native descriptors: callback completion
    // alone doesn't establish which fill the host committed with the layer's settings.
    // A distinct noninteractive input has our independent-Apply guarantee. Interactive or
    // dispatch-ended callers have no equivalent causal identity: nested scopes share state.
    // Do not demand separate snapshots for an arbitrary same-plugin global invocation.
    // https://developer.adobe.com/photoshop/uxp/2022/ps-reference/media/executeasmodal
    const swatches = [{ s: 1, fill: 'black' }, { s: 2, fill: 'white' }];
    for (const mode of ['noninteractive click', 'interactive click', 'click after timer']) {
        const host = makeHost();
        let entered, release;
        const ready = new Promise(resolve => { entered = resolve; });
        const held = new Promise(resolve => { release = resolve; });
        const choose = async (swatch, first) => {
            if (mode === 'click after timer') await new Promise(resolve => host.context.setTimeout(resolve, 0));
            const set = { _obj: 'set', _target: [{ _property: 'generatorSettings' }, { _ref: 'layer', _enum: 'ordinal', _value: 'targetEnum' }],
                to: { _obj: 'generatorSettings', s: swatch.s } };
            const fill = { _obj: 'fill', using: { _enum: 'fillContents', _value: swatch.fill } };
            const result = host.ps.core.executeAsModal(async () => {
                if (first) {
                    await host.ps.action.batchPlay([set]);
                    entered();
                    await held;
                    await host.ps.action.batchPlay([fill]);
                } else {
                    await host.ps.action.batchPlay([set, fill]);
                }
            }, { commandName: `Own swatch ${swatch.s}`, interactive: mode === 'interactive click' });
            if (!first) release();
            await result;
        };
        const click = (swatch, first) => {
            host.setInputEvent({ type: 'click', isTrusted: true, target: { localName: 'button' } });
            try { return choose(swatch, first); }
            finally { host.setInputEvent(null); }
        };
        const first = click(swatches[0], true);
        await ready;
        await Promise.all([first, click(swatches[1], false)]);
        const edits = host.log.filter(e => e.command === 'step' && e.out === 'ok');
        const label = edit => edit.obj === 'set' ? `set:${edit.descriptor.to.s}` : `fill:${edit.descriptor.using._value}`;
        assert.deepEqual(edits.map(label).sort(), ['fill:black', 'fill:white', 'set:1', 'set:2'],
            `${mode}: every successful settings and pixel edit reaches the worker exactly once`);
        for (const swatch of swatches) {
            assert.ok(edits.findIndex(e => label(e) === `set:${swatch.s}`) <
                edits.findIndex(e => label(e) === `fill:${swatch.fill}`),
            `${mode}: each callback's awaited settings write precedes its fill`);
        }
        const deliveries = host.log.filter(e => e.command === 'finish' && e.out === 'delivered');
        const owners = new Set(deliveries.map(e => e.owner));
        assert.equal(owners.size, deliveries.length, `${mode}: each workspace is delivered once`);
        assert.ok(edits.every(e => owners.has(e.owner)), `${mode}: no successful edit is left in an undelivered workspace`);
        const results = deliveries.map(commit => {
            const edits = host.log.filter(e => e.owner === commit.owner && e.command === 'step' && e.out === 'ok');
            return { s: edits.findLast(e => e.obj === 'set')?.descriptor.to.s,
                fill: edits.findLast(e => e.obj === 'fill')?.descriptor.using._value };
        });
        if (mode === 'noninteractive click') {
            assert.deepEqual(results, swatches, 'identified independent Applies preserve each settings/pixel pair in order');
        } else {
            // If these calls join, B completes its writes before the held A resumes its fill.
            // If a future host can distinguish their scopes, separate deliveries are valid too.
            assert.ok(results.length === 1 || results.length === 2, `${mode}: both callbacks finish`);
            assert.deepEqual(results, results.length === 1 ? [{ s: 2, fill: 'black' }] : swatches,
                `${mode}: delivery contains the final state implied by its awaited native writes`);
        }
    }
}

async function main() {
    // ActionJSON name references search the visual stack from the bottom, independently of
    // the active layer and Map insertion order. Native snapshots arrive top-first; nested
    // children below a group header must be visited before that header when searching upward.
    {
        let includeBottomSibling = true;
        const host = makeHost({stateAfterStep: (_, state, layer) => ({...state, layers: [layer,
            {...layer, id: 20, name: 'Own duplicate', kind: 'Group', opacity: .9, children: [
                {...layer, id: 21, name: 'Own duplicate', opacity: .75},
                {...layer, id: 22, name: 'Own duplicate', opacity: .25}
            ]},
            ...(includeBottomSibling ? [{...layer, id: 23, name: 'Own duplicate', opacity: .1}] : [])
        ]})});
        const named = {_obj: 'get', _target: [{_property: 'opacity'}, {_ref: 'layer', _name: 'Own duplicate'}]};
        await host.ps.core.executeAsModal(async () => {
            await host.ps.action.batchPlay([op('set', 0)]);
            assert.equal(host.ps.action.batchPlay([named], {synchronousExecution: true})[0].opacity, 26,
                'the bottom matching sibling wins while another layer is active');
            const parent = host.ps.app.activeDocument.layers.find(layer => layer.kind === 'group');
            const byID = {_obj: 'get', _target: [{_property: 'opacity'}, {_ref: 'layer', _id: parent.id}]};
            assert.equal(host.ps.action.batchPlay([byID], {synchronousExecution: true})[0].opacity, 230,
                'an explicit target ID remains exact even when its name is duplicated');
            includeBottomSibling = false;
            await host.ps.action.batchPlay([op('set', 1)]);
            const [nested] = await host.ps.action.batchPlay([named]);
            assert.equal(nested.opacity, 64, 'the lowest child wins before the matching parent header');
        });
    }
    {
        const host = makeHost();
        const doc = host.ps.app.activeDocument;
        const older = await doc.createPixelLayer({name: 'Own moved duplicate'});
        older.opacity = 35;
        const newer = await doc.createPixelLayer({name: 'Own moved duplicate'});
        newer.opacity = 70;
        await newer.move(older, host.ps.constants.ElementPlacement.PLACEAFTER);
        doc.activeLayers = [older];
        const [named] = host.ps.action.batchPlay([{_obj: 'get', _target: [
            {_property: 'opacity'}, {_ref: 'layer', _name: 'Own moved duplicate'}
        ]}], {synchronousExecution: true});
        assert.equal(named.opacity, 179, 'virtual name reads follow the moved stack, not creation order');
    }
    const refuse = d => d._obj === 'transform' ? REFUSED : null;
    await checkOwnedControlOrigins();
    await checkProgrammaticControlActivation();

    // A panel can ignore executeAsModal's rejection. A callback-side SDK failure must still
    // reach its notice, including without a native worker; the next successful operation clears
    // it, while delayed reports from older or already completed owners cannot change the UI.
    for (const nativeActions of [false, true]) {
        const host = makeHost({nativeActions});
        await host.ps.core.executeAsModal(() => { throw new Error('Own SDK callback failure'); }).catch(() => {});
        assert.equal(host.visibleNotice, 'Own SDK callback failure');
        assert.deepEqual(host.runtimeReports.map(report => report.phase), ['begin', 'failed']);
        await host.ps.core.executeAsModal(async () => {});
        assert.equal(host.visibleNotice, null);
        await host.report({transaction: 1, phase: 'failed', message: 'Own late error'});
        await host.report({transaction: 1, phase: 'begin'});
        await host.report({transaction: 2, phase: 'failed', message: 'Own already completed error'});
        assert.equal(host.visibleNotice, null, 'old failures cannot resurrect a notice after success');
        await host.ps.core.executeAsModal(() => { throw 'Own newer failure'; }).catch(() => {});
        await host.report({transaction: 2, phase: 'succeeded'});
        await host.report({transaction: 3, phase: 'failed', message: 'Own duplicate wrapper'});
        assert.equal(host.visibleNotice, 'Own newer failure');
        assert.equal(host.commits, 0);
    }

    // The first native cause is already visible when a panel wraps it in its own exception.
    // Reporting the callback rejection must neither replace it nor add another native notice.
    {
        const host = makeHost({failStep: () => REFUSED});
        await assert.rejects(host.ps.core.executeAsModal(async () => {
            const [result] = await host.ps.action.batchPlay([op('transform', 1)]);
            assert.equal(result._obj, 'error');
            throw new Error('Own generic Apply wrapper');
        }), /Own generic Apply wrapper/);
        assert.equal(host.visibleNotice, REFUSED);
        assert.equal(host.runtimeReports.at(-1).message, REFUSED.slice(0, 480));
        assert.deepEqual(host.notices, [REFUSED]);
        await host.report({transaction: 1, phase: 'failed', message: 'Own later wrapper'});
        assert.equal(host.visibleNotice, REFUSED);
    }

    // Reports carry a bounded reason rather than a stack trace, and an unavailable notice
    // bridge is best effort: it cannot turn a successful Apply into an error or mask a failure.
    {
        const host = makeHost({nativeActions: false});
        await host.ps.core.executeAsModal(() => { throw new Error('x'.repeat(1000)); }).catch(() => {});
        assert.equal(host.runtimeReports.at(-1).message.length, 480);
        const unavailable = makeHost({runtimeBridgeFailure: true});
        await unavailable.ps.core.executeAsModal(() => unavailable.ps.action.batchPlay([op('set', 1)]));
        assert.equal(unavailable.commits, 1);
        await assert.rejects(unavailable.ps.core.executeAsModal(() => { throw new Error('Own actual failure'); }), /Own actual failure/);
    }

    // The public modal state remains true through awaits and nested scopes, and clears after
    // either success or failure, so a UI can defer another change until its Apply has ended.
    {
        const host = makeHost();
        assert.equal(host.ps.core.isModal, false);
        await host.ps.core.executeAsModal(async () => {
            assert.equal(host.ps.core.isModal, true);
            await host.ps.action.batchPlay([op('newPlacedLayer', 0)]);
            assert.equal(host.ps.core.isModal, true);
            await host.ps.core.executeAsModal(async () => {
                assert.equal(host.ps.core.isModal, true);
            });
            assert.equal(host.ps.core.isModal, true);
        });
        assert.equal(host.ps.core.isModal, false);
        await assert.rejects(host.ps.core.executeAsModal(async () => {
            assert.equal(host.ps.core.isModal, true);
            throw new Error('Own controlled failure');
        }), /Own controlled failure/);
        assert.equal(host.ps.core.isModal, false);
        await host.ps.core.executeAsModal(async () => {
            assert.equal(host.ps.core.isModal, true);
        });
        assert.equal(host.ps.core.isModal, false);
    }

    // A new input can read settings before it requests a modal scope. It sees the last committed
    // document, not another operation's temporary contents; rejected writes cannot poison A.
    {
        const host = makeHost({ stateAfterStep: (p, state, layer) => p.descriptor.tag === 100 ? childState(100, state, layer) : state });
        let entered, release;
        const ready = new Promise(resolve => { entered = resolve; });
        const held = new Promise(resolve => { release = resolve; });
        const first = host.ps.core.executeAsModal(async () => {
            await host.ps.action.batchPlay([op('set', 100)]);
            assert.equal(host.ps.app.activeDocument.name, 'Temporary 100');
            assert.equal(readPreset(host.ps), 0);
            entered(); await held;
            await host.ps.action.batchPlay([op('set', 101)]);
        });
        await ready;
        host.setInputEvent({ type: 'click', isTrusted: true });
        const captured = [host.ps.app.activeDocument.name, readPreset(host.ps)];
        assert.deepEqual(captured, ['Doc', 1]);
        assert.equal(host.ps.app.documents.length, 1);
        assert.equal(host.ps.app.activeDocument.activeLayers[0].kind, 'smartObject');
        const pendingRead = host.ps.action.batchPlay([{ _obj: 'get',
            _target: [{ _property: 'generatorSettings' }, { _ref: 'layer', _enum: 'ordinal', _value: 'targetEnum' }] }]);
        const selectionRead = host.ps.imaging.getSelection();
        const maskRead = host.ps.imaging.getLayerMask({ layerID: 2 }).catch(error => error.message);
        const pixelRead = host.ps.imaging.getPixels().catch(error => error.message);
        const refusedWrite = host.ps.action.batchPlay([op('unknownAction', 9)]).catch(error => error.number);
        const second = host.ps.core.executeAsModal(() => host.ps.action.batchPlay([op('set', captured[1])]));
        host.setInputEvent(null);
        assert.deepEqual(copy((await pendingRead)[0].generatorSettings), { s: 1 });
        assert.equal(await selectionRead, null);
        assert.match(await maskRead, /no pixel mask/);
        assert.match(await pixelRead, /separate modal/);
        assert.equal(await refusedWrite, 9);
        release();
        await Promise.all([first, second]);
        assert.equal(host.commits, 2);
        assert.deepEqual(steps(host), ['1:100', '1:101', '2:1']);
        assert.deepEqual(host.notices, []);
    }

    // Only the main document and captured source have panel-stable IDs. A handle retained from
    // A cannot alias B's new contents or enqueue a mutation that aborts B's valid operation.
    {
        const host = makeHost({ stateAfterStep: (p, state, layer) => [100, 200].includes(p.descriptor.tag) ? childState(p.descriptor.tag, state, layer) : state });
        const main = host.ps.app.activeDocument, source = main.activeLayers[0];
        let oldDocument, oldLayer;
        const ids = [];
        for (const tag of [100, 200]) await host.ps.core.executeAsModal(async () => {
            assert.equal(host.ps.app.activeDocument, main);
            assert.equal(main.activeLayers[0], source);
            await host.ps.action.batchPlay([op('set', tag)]);
            const doc = host.ps.app.activeDocument, layer = doc.activeLayers[0];
            ids.push([doc.id, layer.id]);
            if (tag === 100) { oldDocument = doc; oldLayer = layer; }
            else {
                assert.throws(() => oldDocument.name, /closed/);
                assert.throws(() => oldDocument.mode, /closed/);
                assert.throws(() => oldDocument.activeHistoryState, /closed/);
                assert.throws(() => oldLayer.kind, /unavailable/);
                assert.throws(() => { oldLayer.opacity = 50; }, /unavailable/);
                await assert.rejects(oldLayer.delete(), /unavailable/);
                await assert.rejects(oldDocument.close(), /first/);
                assert.equal(host.log.some(row => row.obj === 'delete'), false, 'expired DOM writes never reach the worker');
            }
            await host.ps.action.batchPlay([op('set', tag + 1)]);
        });
        assert.deepEqual([main.id, source.id], [1, 2]);
        assert.notEqual(ids[0][0], ids[1][0]);
        assert.notEqual(ids[0][1], ids[1][1]);
        const selected = main.activeLayers.map(layer => layer.id);
        assert.throws(() => { main.activeLayers = [oldLayer]; }, /unavailable/);
        assert.deepEqual(main.activeLayers.map(layer => layer.id), selected, 'a stale argument cannot clear the virtual selection');
        main.activeLayers = [];
        assert.equal(main.activeLayers.length, 0, 'an explicitly empty virtual selection remains supported');
        main.activeLayers = [source];
        assert.equal(host.commits, 2);
        assert.deepEqual(host.notices, []);
    }

    // Retained history controls must not restore an ended operation's snapshot over a newer
    // successful result, nor may they suspend history while an operation is delivering.
    {
        const host = makeHost({ settingsForResult: settingsForPreset });
        let expired, oldID;
        await assert.rejects(host.ps.core.executeAsModal(async ({ hostControl }) => {
            expired = hostControl;
            oldID = await hostControl.suspendHistory({ documentID: 1, name: 'Own cancelled scope' });
            throw new Error('Own cancelled scope');
        }), /Own cancelled scope/);
        await host.ps.core.executeAsModal(() => host.ps.action.batchPlay([op('set', 7)]));
        await assert.rejects(expired.resumeHistory(oldID, false), /ended operation/);
        await assert.rejects(expired.suspendHistory({ documentID: 1, name: 'Expired' }), /ended operation/);
        assert.equal(readPreset(host.ps), 7);
        let entered, release, finishing;
        const ready = new Promise(resolve => { entered = resolve; });
        const held = new Promise(resolve => { release = resolve; });
        const delivering = makeHost({ deliveryGate: async () => { entered(); await held; } });
        const applied = delivering.ps.core.executeAsModal(async ({ hostControl }) => {
            finishing = hostControl;
            const id = await hostControl.suspendHistory({ documentID: 1, name: 'Own delivery' });
            await delivering.ps.action.batchPlay([op('set', 1)]);
            await hostControl.resumeHistory(id);
        });
        await ready;
        await assert.rejects(finishing.suspendHistory({ documentID: 1, name: 'Too late' }), /ended operation/);
        release(); await applied;
        assert.equal(delivering.commits, 1);
    }

    // A batch is a value at invocation, even when another native request holds the worker.
    // A different trusted input is positive evidence of an independent operation, including
    // while the older callback awaits its own external work with no native request pending.
    // These are explicit event-policy fixtures; the separate offscreen WebKit probe establishes
    // Window.event's dispatch-only and shadow-tree limits, not physical input provenance here.
    for (const phase of ['external', 'native', 'delivery']) {
        let entered, release;
        const ready = new Promise(resolve => { entered = resolve; });
        const held = new Promise(resolve => { release = resolve; });
        const host = makeHost({
            requestGate: phase === 'native' ? async params => {
                if (params.transaction === 1 && params.command === 'step' && params.descriptor.tag === 0) { entered(); await held; }
            } : undefined,
            deliveryGate: phase === 'delivery' ? async params => {
                if (params.transaction === 1) { entered(); await held; }
            } : undefined });
        host.setInputEvent({ type: 'click', isTrusted: true });
        const first = host.ps.core.executeAsModal(async () => {
            await host.ps.action.batchPlay([op('set', 0)]);
            if (phase === 'external') { entered(); await held; }
            await host.ps.action.batchPlay([op('set', 1)]);
        });
        host.setInputEvent(null);
        await ready;
        let secondStarted = false;
        host.setInputEvent({ type: 'click', isTrusted: true });
        assert.equal(host.ps.core.isModal, true, 'the public modal state stays global across inputs');
        const second = host.ps.core.executeAsModal(async () => {
            secondStarted = true;
            await host.ps.action.batchPlay([op('set', 2)]);
        });
        host.setInputEvent(null);
        await tick(0);
        assert.equal(secondStarted, false, phase + ': a new input cannot borrow the paused operation');
        release();
        await Promise.all([first, second]);
        assert.equal(host.commits, 2);
        assert.deepEqual(steps(host), ['1:0', '1:1', '2:2']);
        assert.equal(host.ps.core.isModal, false);
    }

    // Null events remain the existing async-nesting case. The original dispatch, script events
    // and non-input UA events do not become a new user Apply; interactive scopes allow UI nesting.
    for (const mode of ['same event', 'async no event', 'script click', 'UA load', 'interactive input']) {
        const host = makeHost();
        const origin = { type: 'click', isTrusted: true };
        host.setInputEvent(origin);
        const outer = host.ps.core.executeAsModal(async () => {
            await host.ps.action.batchPlay([op('set', 0)]);
            await tick(0);
            const event = mode === 'same event' ? origin : mode === 'script click' ? { type: 'click', isTrusted: false } :
                mode === 'UA load' ? { type: 'load', isTrusted: true } : mode === 'interactive input' ? { type: 'input', isTrusted: true } : null;
            host.setInputEvent(event);
            const inner = host.ps.core.executeAsModal(async () => {
                await tick(0);
                await host.ps.action.batchPlay([op('set', 1)]);
            });
            host.setInputEvent(null);
            await inner;
        }, { interactive: mode === 'interactive input' });
        host.setInputEvent(null);
        await outer;
        assert.equal(host.commits, 1, mode + ': legitimate nested calls share one result');
        assert.deepEqual(steps(host), ['1:0', '1:1']);
    }

    // Modal options and their descriptor are captured before waiting for a prior delivery.
    // Editing them later cannot turn Apply into Preview, change its data or permit UI nesting.
    {
        let entered, release;
        const ready = new Promise(resolve => { entered = resolve; });
        const held = new Promise(resolve => { release = resolve; });
        const host = makeHost({ deliveryGate: async params => {
            if (params.transaction === 1) { entered(); await held; }
        } });
        const first = host.ps.core.executeAsModal(() => host.ps.action.batchPlay([op('set', 0)]));
        await ready;
        const options = { commandName: 'Own Apply', interactive: false, descriptor: { value: 1, samples: [1, 2] } };
        let follow, followStarted = false;
        const second = host.ps.core.executeAsModal(async (_context, descriptor) => {
            assert.deepEqual(copy(descriptor), { value: 1, samples: [1, 2] });
            host.setInputEvent({ type: 'input', isTrusted: true });
            follow = host.ps.core.executeAsModal(async () => {
                followStarted = true;
                await host.ps.action.batchPlay([op('set', 2)]);
            });
            host.setInputEvent(null);
            await tick(0);
            assert.equal(followStarted, false, 'the original noninteractive option still governs the queued callback');
            await host.ps.action.batchPlay([op('set', 1)]);
        }, options);
        options.commandName = 'Canvas Preview';
        options.interactive = true;
        options.descriptor.value = 99;
        options.descriptor.samples[0] = 99;
        release();
        await Promise.all([first, second]);
        await follow;
        assert.equal(host.commits, 3, 'the queued command retains Apply semantics, with its follow-up in another operation');
        assert.deepEqual(steps(host), ['1:0', '2:1', '3:2']);
        await assert.rejects(host.ps.core.executeAsModal(() => {}, { descriptor: { compute: () => 1 } }), /must contain JSON values/);
        const cyclic = {};
        cyclic.self = cyclic;
        await assert.rejects(host.ps.core.executeAsModal(() => {}, cyclic), /must not contain cycles/);
        await host.ps.core.executeAsModal(() => host.ps.action.batchPlay([op('set', 3)]));
        assert.equal(host.commits, 4, 'invalid modal options cannot reserve a stranded turn');
    }

    // A batch is a value at invocation, even when another native request holds the worker.
    // Preparing the next preset by reusing descriptors must not edit this queued request.
    {
        let entered, release;
        const ready = new Promise(resolve => { entered = resolve; });
        const held = new Promise(resolve => { release = resolve; });
        const received = [];
        const host = makeHost({ requestGate: async params => {
            if (params.command !== 'step') return;
            received.push(copy(params.descriptor));
            if (params.descriptor.tag === 0) { entered(); await held; }
        } });
        await host.ps.core.executeAsModal(async () => {
            const first = host.ps.action.batchPlay([op('set', 0)]);
            await ready;
            const shared = [1, 2];
            const descriptor = { ...op('set', 1),
                _target: [{ _ref: 'property', _property: 'generatorSettings' }, op('set', 1)._target[0]],
                to: { _obj: 'generatorSettings', preset: { name: 'Before', weights: shared, repeated: shared } } };
            const descriptors = [descriptor];
            const queued = host.ps.action.batchPlay(descriptors, {});
            descriptor.tag = 99;
            descriptor.to.preset.name = 'After';
            shared[0] = 99;
            descriptors.push(op('set', 2));
            release();
            await first;
            await queued;
        });
        assert.deepEqual(received.map(d => d.tag), [0, 1], 'the descriptor array and each descriptor are captured at invocation');
        assert.deepEqual(received[1].to.preset, { name: 'Before', weights: [1, 2], repeated: [1, 2] });
        assert.equal(host.commits, 1);
    }

    for (const continueOnError of [false, true]) {
        let entered, release;
        const ready = new Promise(resolve => { entered = resolve; });
        const held = new Promise(resolve => { release = resolve; });
        const host = makeHost({ failStep: refuse, requestGate: async params => {
            if (params.command === 'step' && params.descriptor.tag === 0) { entered(); await held; }
        } });
        let results;
        await assert.rejects(host.ps.core.executeAsModal(async () => {
            const first = host.ps.action.batchPlay([op('set', 0)]);
            await ready;
            const options = { continueOnError };
            const queued = host.ps.action.batchPlay([op('transform', 1), op('set', 2)], options);
            options.continueOnError = !continueOnError;
            release();
            await first;
            results = await queued;
        }), { message: REFUSED });
        assert.equal(results.length, continueOnError ? 2 : 1, 'the invocation fixes the queued error policy');
        assert.ok(results.every(result => result.message === REFUSED));
        assert.deepEqual(host.notices, [REFUSED]);
        assert.equal(host.commits, 0);
    }

    // A cyclic call is refused before it is admitted, so a caller that catches the input error
    // can still perform a valid edit in the same modal scope.
    {
        const host = makeHost();
        await host.ps.core.executeAsModal(async () => {
            const descriptor = op('set', 0);
            descriptor.to = descriptor;
            assert.throws(() => host.ps.action.batchPlay([descriptor]), /must not contain cycles/);
            const options = {};
            options.self = options;
            assert.throws(() => host.ps.action.batchPlay([op('set', 0)], options), /must not contain cycles/);
            assert.equal(steps(host).length, 0, 'invalid inputs must not reach the native worker');
            await host.ps.action.batchPlay([op('set', 1)]);
        });
        assert.deepEqual(steps(host).map(s => s.split(':')[1]), ['1']);
        assert.equal(host.commits, 1);
        assert.deepEqual(host.notices, []);
    }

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

    // Eleven independent Applies arriving at a native await or during delivery keep their own
    // workspaces and settle in call order. A failure in the middle must not discard later work.
    // Explicit gates establish the arrival phase without depending on wall-clock timing.
    for (const phase of ['native', 'delivery']) {
        let entered, release;
        const ready = new Promise(resolve => { entered = resolve; });
        const held = new Promise(resolve => { release = resolve; });
        const host = makeHost({ failStep: refuse,
            requestGate: phase === 'native' ? async params => {
                if (params.transaction === 1 && params.command === 'step' && params.descriptor.tag === 0) {
                    entered(); await held;
                }
            } : undefined,
            deliveryGate: phase === 'delivery' ? async params => {
                if (params.transaction === 1) { entered(); await held; }
            } : undefined });
        const trace = [];
        const runs = [apply(host.ps, playlist(5), 'apply0', trace)];
        await ready;
        for (let i = 1; i <= 10; i++) {
            runs.push(apply(host.ps, playlist(3, i === 5 ? { 1: 'transform' } : {}), 'apply' + i, trace));
        }
        release();
        await Promise.all(runs);
        assert.deepEqual(trace.filter(t => t.includes('resolved') || t.includes('rejected')),
            Array.from({ length: 11 }, (_, i) => i === 5 ? `apply5: rejected "${REFUSED}"` : `apply${i}: resolved`), phase);
        assert.equal(host.commits, 10, phase);
        assert.deepEqual(host.notices, [REFUSED], phase);
        const owners = host.log.filter(e => e.command === 'begin').map(e => e.owner);
        assert.equal(new Set(owners).size, 11, phase + ': each Apply owns its workspace');
        const order = steps(host);
        const grouped = owners.flatMap(owner => order.filter(step => step.startsWith(owner + ':')));
        assert.deepEqual(order, grouped, phase + ': independent step streams must never interleave');
        assert.ok(host.log.every(e => !e.out?.startsWith('ERR(sync')), phase + ': no busy or closed notice replaces the cause');
    }

    // The larger queue stays bounded. Capacity refusals have the documented modal-collision
    // error number, settle their turns, and leave later Applies able to run after the burst.
    {
        let entered, release;
        const ready = new Promise(resolve => { entered = resolve; });
        const held = new Promise(resolve => { release = resolve; });
        const host = makeHost({ settingsForResult: settingsForPreset, deliveryGate: async params => {
            if (params.transaction === 1) { entered(); await held; }
        } });
        const selections = [];
        await host.ps.action.addNotificationListener(['select'], () => { selections.push(readPreset(host.ps)); });
        await tick(0);
        selections.length = 0;
        const first = host.ps.core.executeAsModal(async () => { await host.ps.action.batchPlay([op('set', 0)]); });
        await ready;
        const refused = [];
        const runs = Array.from({ length: 40 }, (_, i) => host.ps.core.executeAsModal(async () => {
            await host.ps.action.batchPlay([op('set', i + 1)]);
        }).then(() => true, error => { refused.push(error); return false; }));
        await tick(0);
        assert.ok(refused.length > 0, 'a large burst must meet a finite admission bound');
        assert.ok(refused.every(error => error.number === 9), 'capacity refusals identify a modal collision');
        release();
        await first;
        const results = await Promise.all(runs);
        assert.ok(results.some(Boolean), 'work within the bound is not discarded');
        assert.equal(host.commits, 1 + results.filter(Boolean).length);
        await tick(0);
        assert.deepEqual(selections, [readPreset(host.ps)], 'overflow cannot strand the last successful selection event');
        const before = host.commits;
        await host.ps.core.executeAsModal(async () => { await host.ps.action.batchPlay([op('set', 100)]); });
        assert.equal(host.commits, before + 1, 'a rejected turn cannot strand the queue');
        assert.equal(selections.at(-1), 100);
        assert.deepEqual(host.notices, []);
    }

    // Selection observers often reload the just-committed settings into the UI. While later
    // callbacks still need the user's new UI state, an earlier result must not overwrite it.
    // The native phase also covers reserved calls not yet counted by waitingOperations.
    for (const phase of ['native', 'delivery']) {
        let entered, release;
        const ready = new Promise(resolve => { entered = resolve; });
        const held = new Promise(resolve => { release = resolve; });
        const host = makeHost({ settingsForResult: settingsForPreset,
            requestGate: phase === 'native' ? async params => {
                if (params.transaction === 1 && params.command === 'step') { entered(); await held; }
            } : undefined,
            deliveryGate: phase === 'delivery' ? async params => {
                if (params.transaction === 1) { entered(); await held; }
            } : undefined });
        let choice = 1;
        const selections = [], requested = [];
        await host.ps.action.addNotificationListener(['select'], () => {
            choice = readPreset(host.ps); selections.push(choice);
        });
        await tick(0);
        assert.deepEqual(selections, [1], 'a newly opened editable panel still observes its initial selection');
        selections.length = 0;
        const execute = () => host.ps.core.executeAsModal(async () => {
            requested.push(choice);
            await host.ps.action.batchPlay([op('set', choice)]);
        });
        const runs = [execute()];
        await ready;
        for (let i = 2; i <= 10; i++) { choice = i; runs.push(execute()); }
        release();
        await Promise.all(runs);
        await tick(0);
        assert.equal(requested.at(-1), 10, phase + ': the last queued callback must use the newest UI choice');
        assert.equal(readPreset(host.ps), 10, phase + ': the committed result follows that choice');
        assert.equal(choice, 10);
        assert.equal(host.commits, 10);
        assert.deepEqual(selections, [10], phase + ': queued results publish only their final selected settings');
        choice = 12;
        await execute();
        assert.deepEqual(selections, [10, 12], 'a later standalone Apply still publishes its selection immediately');
    }

    // A later failure does not discard an earlier pending success. It publishes that last
    // successful metadata once, and the next setting Apply works without reopening the panel.
    for (const failsLast of [false, true]) {
        let entered, release;
        const ready = new Promise(resolve => { entered = resolve; });
        const held = new Promise(resolve => { release = resolve; });
        const host = makeHost({ settingsForResult: settingsForPreset, failStep: refuse,
            deliveryGate: async params => { if (params.transaction === 1) { entered(); await held; } } });
        const selections = [];
        await host.ps.action.addNotificationListener(['select'], () => { selections.push(readPreset(host.ps)); });
        await tick(0);
        selections.length = 0;
        const execute = value => host.ps.core.executeAsModal(async () => {
            const failed = value === 5 || (failsLast && value === 10);
            await host.ps.action.batchPlay([op(failed ? 'transform' : 'set', value)]);
        }).then(() => true, error => { assert.equal(error.message, REFUSED); return false; });
        const runs = [execute(1)];
        await ready;
        for (let i = 2; i <= 10; i++) runs.push(execute(i));
        release();
        const results = await Promise.all(runs);
        await tick(0);
        const latest = failsLast ? 9 : 10;
        assert.deepEqual(selections, [latest]);
        assert.equal(readPreset(host.ps), latest);
        assert.equal(host.commits, results.filter(Boolean).length);
        assert.deepEqual(host.notices, Array(failsLast ? 2 : 1).fill(REFUSED));
        await execute(11);
        assert.deepEqual(selections, [latest, 11]);
        assert.equal(host.ps.core.isModal, false);
    }

    // Registration during a burst waits for its final state. Unregistering cancels a pending
    // initial notification, and one listener's exception cannot silence another listener.
    {
        let entered, release;
        const ready = new Promise(resolve => { entered = resolve; });
        const held = new Promise(resolve => { release = resolve; });
        const host = makeHost({ settingsForResult: settingsForPreset,
            deliveryGate: async params => { if (params.transaction === 1) { entered(); await held; } } });
        const first = [], added = [], removed = [];
        const a = () => { first.push(readPreset(host.ps)); };
        const b = () => { added.push(readPreset(host.ps)); };
        const c = () => { removed.push(readPreset(host.ps)); };
        await host.ps.action.addNotificationListener(['select'], a);
        await tick(0);
        const execute = value => host.ps.core.executeAsModal(async () => { await host.ps.action.batchPlay([op('set', value)]); });
        const runs = [execute(2)];
        await ready;
        runs.push(execute(3));
        await host.ps.action.addNotificationListener(['select'], () => { throw new Error('Own listener failure'); });
        await host.ps.action.addNotificationListener(['select'], b);
        await host.ps.action.addNotificationListener(['select'], c);
        await tick(0);
        assert.deepEqual(first, [1]);
        assert.deepEqual(added, []);
        await host.ps.action.removeNotificationListener(['select'], c);
        release();
        await Promise.all(runs);
        await tick(0);
        assert.deepEqual(first, [1, 3]);
        assert.deepEqual(added, [3]);
        assert.deepEqual(removed, []);
        const standalone = [];
        await host.ps.action.addNotificationListener(['select'], () => { standalone.push(readPreset(host.ps)); });
        await tick(0);
        assert.deepEqual(standalone, [3]);
        assert.deepEqual(first, [1, 3], 'initial registration notifies only the newly registered listener');
    }

    // A listener can reserve a new Apply synchronously. Later listeners wait for that new
    // result instead of receiving the older event after the UI has already requested a change.
    {
        const host = makeHost({ settingsForResult: settingsForPreset });
        const first = [], second = [];
        let reentry;
        const execute = value => host.ps.core.executeAsModal(async () => { await host.ps.action.batchPlay([op('set', value)]); });
        await host.ps.action.addNotificationListener(['select'], () => {
            const value = readPreset(host.ps); first.push(value);
            if (value === 2 && !reentry) reentry = execute(3);
        });
        await host.ps.action.addNotificationListener(['select'], () => { second.push(readPreset(host.ps)); });
        await tick(0);
        first.length = second.length = 0;
        await execute(2);
        await tick(0);
        assert.ok(reentry, 'the first observer started its controlled follow-up Apply');
        await reentry;
        await tick(0);
        assert.deepEqual(first, [2, 3]);
        assert.deepEqual(second, [3], 'the unserved observer must see only the latest result');
        assert.equal(host.commits, 2);
    }

    // Nested executeAsModal still runs inside the operation: awaited from its own code, and even
    // started while one of its own requests is pending (it joins once the operation waits on it).
    {
        const host = makeHost();
        await host.ps.core.executeAsModal(async () => {
            await host.ps.action.batchPlay([op('newPlacedLayer', 0)]);
            await tick(0);
            await host.ps.core.executeAsModal(async () => { await tick(0); await host.ps.action.batchPlay([op('set', 1)]); });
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
    // Node can exit successfully with an unsettled Promise and no pending I/O.
    let watchdog;
    try {
        await Promise.race([(async () => { await checkAwaitedDialogApply(); await checkPaintOwnership(); })(),
            new Promise((_, reject) => {
                watchdog = setTimeout(() => reject(new Error('A modal ownership test did not settle.')), 5000);
            })]);
    } finally { clearTimeout(watchdog); }
    console.log('Native action failures, recoverable reads, overlapping Applies, and nested operations passed.');
}

main().catch(error => { console.error(error); process.exitCode = 1; });
