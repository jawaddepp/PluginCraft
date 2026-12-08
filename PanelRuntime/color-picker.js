(() => {
    'use strict';

    // Interactive color choice for the ActionJSON `showColorPicker` command.
    //
    // PluginCraft supports one explicit subset of that command:
    //   {_obj: 'showColorPicker', _target?: [{_ref: 'application'}],
    //    color: {_obj: 'RGBColor', red, grain | green, blue}, _options?}
    // Channels are finite numbers from 0 to 255 (sRGB); fractions are kept. `grain` is the
    // ActionJSON key for green; `green` is accepted as an alias, never both. `_options` may carry
    // the documented batchPlay keys `dialogOptions` and `suppressProgressBar`; the chooser is shown
    // in every case, because the command exists to show it. Any other field, color model (CMYK,
    // Lab, HSB, gray), alpha or value type is refused.
    //
    // The result carries `color` and `RGBFloatColor`, each an independent RGBColor with
    // fractional 0..255 red/grain/blue channels. Public Photoshop consumers read RGBFloatColor:
    // https://forums.creativeclouddeveloper.com/t/unable-to-show-the-color-picker/5007
    // Other Photoshop result fields and color models are not emitted by this RGB chooser.
    // Cancelling returns the batchPlay cancellation element documented by Adobe:
    // `{_obj: 'error', message, result: -128}` (`number` repeats it, as PluginCraft errors do).
    // https://developer.adobe.com/photoshop/uxp/2022/ps-reference/media/batchplay/
    //
    // The host request is `colorPicker` with `{id, red, green, blue}`. Its reply is
    // `{id, state: 'chosen', red, green, blue}` or `{id, state: 'cancelled'}`; anything else,
    // including a reply for another request ID, is refused.

    const actionName = 'showColorPicker';
    const cancelCode = -128;
    const operation = 'colorPicker';
    const maximumID = 2147483647;
    const descriptorFields = new Set(['_obj', '_target', 'color', '_options']);
    const optionFields = new Set(['dialogOptions', 'suppressProgressBar']);
    const dialogOptions = new Set(['silent', 'dontDisplay', 'display']);
    let nextID = 1;
    let open = false;

    const own = (object, key) => Object.prototype.hasOwnProperty.call(object, key);

    function plainObject(value) {
        if (!value || typeof value !== 'object' || Array.isArray(value)) return false;
        const prototype = Object.getPrototypeOf(value);
        return prototype === null || Object.prototype.toString.call(value) === '[object Object]';
    }

    function refuse(message) {
        throw new TypeError(message);
    }

    function channel(value, name) {
        if (typeof value !== 'number' || !Number.isFinite(value) || value < 0 || value > 255) {
            refuse(`The color's ${name} value must be a number from 0 to 255.`);
        }
        return value === 0 ? 0 : value;
    }

    function matches(descriptor) {
        return plainObject(descriptor) && descriptor._obj === actionName;
    }

    /// Returns the initial color `{red, green, blue}` or throws a TypeError naming the problem.
    function parseRequest(descriptor) {
        if (!matches(descriptor)) refuse('The descriptor is not a showColorPicker action.');
        for (const key of Object.keys(descriptor)) {
            if (!descriptorFields.has(key)) refuse(`The showColorPicker field ${String(key).slice(0, 64)} is not supported.`);
        }
        if (own(descriptor, '_target')) {
            const target = descriptor._target;
            if (!Array.isArray(target) || target.length !== 1 || !plainObject(target[0]) ||
                Object.keys(target[0]).length !== 1 || target[0]._ref !== 'application') {
                refuse('showColorPicker must target the application.');
            }
        }
        if (own(descriptor, '_options')) {
            const options = descriptor._options;
            if (!plainObject(options)) refuse('The showColorPicker options are invalid.');
            for (const key of Object.keys(options)) {
                if (!optionFields.has(key)) refuse('The showColorPicker options are invalid.');
            }
            if (own(options, 'dialogOptions') && !dialogOptions.has(options.dialogOptions)) {
                refuse('The showColorPicker options are invalid.');
            }
            if (own(options, 'suppressProgressBar') && typeof options.suppressProgressBar !== 'boolean') {
                refuse('The showColorPicker options are invalid.');
            }
        }
        const color = descriptor.color;
        if (!plainObject(color) || color._obj !== 'RGBColor') {
            refuse('showColorPicker needs an RGBColor; other color models are not supported.');
        }
        const hasGrain = own(color, 'grain');
        const hasGreen = own(color, 'green');
        if (hasGrain === hasGreen) refuse('The RGBColor needs one green value, named grain.');
        for (const key of Object.keys(color)) {
            if (!['_obj', 'red', 'blue', hasGrain ? 'grain' : 'green'].includes(key)) {
                refuse('The RGBColor has an unsupported field; only red, grain and blue are supported.');
            }
        }
        return Object.freeze({
            red: channel(color.red, 'red'),
            green: channel(hasGrain ? color.grain : color.green, 'green'),
            blue: channel(color.blue, 'blue')
        });
    }

    /// Validates the host reply for request `id`.
    function parseReply(reply, id) {
        if (!plainObject(reply) || reply.id !== id) refuse('The host returned an invalid color picker reply.');
        const keys = Object.keys(reply).sort().join(',');
        if (reply.state === 'cancelled' && keys === 'id,state') return Object.freeze({ state: 'cancelled' });
        if (reply.state === 'chosen' && keys === 'blue,green,id,red,state') {
            try {
                return Object.freeze({ state: 'chosen', color: Object.freeze({
                    red: channel(reply.red, 'red'), green: channel(reply.green, 'green'), blue: channel(reply.blue, 'blue')
                }) });
            } catch (_) { /* Report one reply error below. */ }
        }
        refuse('The host returned an invalid color picker reply.');
    }

    const rgbDescriptor = color => ({ _obj: 'RGBColor', red: color.red, grain: color.green, blue: color.blue });
    const result = color => ({ color: rgbDescriptor(color), RGBFloatColor: rgbDescriptor(color) });
    const cancelMessage = 'The color choice was cancelled.';
    const cancelled = () => ({ _obj: 'error', message: cancelMessage, result: cancelCode, number: cancelCode, actionName });
    const failure = error => ({ _obj: 'error',
        message: typeof error?.message === 'string' && error.message ? error.message.slice(0, 480) : 'The color picker could not open.',
        actionName });

    /// Shows the chooser for one showColorPicker descriptor and resolves to its batchPlay result
    /// element: the chosen color, the cancellation element, or an error element. It never rejects.
    /// `request(operation, params)` is the host bridge (default: pluginCraftJob.request).
    /// `suspendBusy()` may return a function; the chooser waits for the user, so the panel's busy
    /// state is suspended while it is open and that function is called once afterwards.
    async function run(descriptor, { request = globalThis.pluginCraftJob?.request, suspendBusy } = {}) {
        let initial;
        try { initial = parseRequest(descriptor); } catch (error) { return failure(error); }
        if (typeof request !== 'function') return failure(new Error('The color picker is unavailable in this panel host.'));
        if (open) return failure(new Error('A color picker is already open for this panel.'));
        open = true;
        const id = nextID;
        nextID = nextID >= maximumID ? 1 : nextID + 1;
        let resume = null;
        try {
            try {
                const value = typeof suspendBusy === 'function' ? suspendBusy() : null;
                if (typeof value === 'function') resume = value;
            } catch (_) { /* The busy state is presentation only. */ }
            const outcome = parseReply(await request(operation, { id, ...initial }), id);
            return outcome.state === 'chosen' ? result(outcome.color) : cancelled();
        } catch (error) {
            return failure(error);
        } finally {
            open = false;
            if (resume) { try { resume(); } catch (_) { /* Presentation only. */ } }
        }
    }

    /// Whether `value` is the cancellation element `run` returned.
    function isCancellation(value) {
        return plainObject(value) && value._obj === 'error' && value.result === cancelCode;
    }

    /// Whether an operation's rejection is the user's cancel rather than a failure. A -128
    /// `number` or `result` counts; the cancel message alone counts only after this operation
    /// received a cancellation element (`returnedCancellation`), as plug-ins often rethrow
    /// `new Error(result.message)`. Other errors are never treated as a cancel.
    function isCancellationError(error, returnedCancellation = false) {
        if (!error || (typeof error !== 'object' && typeof error !== 'function')) return false;
        if (error.number === cancelCode || error.result === cancelCode) return true;
        return returnedCancellation === true && error.message === cancelMessage;
    }

    Object.defineProperty(globalThis, 'pluginCraftColorPicker', {
        value: Object.freeze({ actionName, cancelCode, cancelMessage, operation, matches, parseRequest, parseReply,
            run, isCancellation, isCancellationError })
    });
})();
