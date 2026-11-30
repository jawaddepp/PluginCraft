import Foundation
import JavaScriptCore

private let maxPixels = 4_000_000
private let maxScriptBytes = 1_048_576
// JSON may escape each base64 slash and represent a script byte with a six-byte escape.
private let maxRequestBytes = 2 * 4 * ((maxPixels * 4 + 2) / 3) + 6 * maxScriptBytes + 16_384

private struct WorkerRequest: Decodable {
    let script: String
    let command: String
    let width: Int
    let height: Int
    let rgba: Data
}

private struct WorkerResponse: Encodable {
    let rgba: Data
}

private struct WorkerError: LocalizedError {
    let errorDescription: String?
    init(_ description: String) { errorDescription = description }
}

// All plugin-facing objects are JavaScript values. No native callback or object is exported.
private let runtime = #"""
(function (source, command, width, height, input) {
    'use strict';
    const Bytes = Uint8Array;
    const freeze = Object.freeze;
    const getOwn = Object.getOwnPropertyDescriptor;
    const invoke = Function.prototype.call.bind(Function.prototype.call);
    const then = Promise.prototype.then;
    const asString = String;
    const sliceText = Function.prototype.call.bind(String.prototype.slice);
    const integer = Number.isInteger;
    const count = width * height * 4;
    const profile = 'sRGB IEC61966-2.1';
    const bounds = freeze({left: 0, top: 0, right: width, bottom: height, width, height});
    const layer = freeze({id: 2, name: 'Active layer', bounds, boundsNoEffects: bounds, visible: true});
    const layers = freeze([layer]);
    const document = freeze({id: 1, name: 'Active document', width, height, activeLayers: layers, layers});
    const app = freeze({activeDocument: document, documents: freeze([document])});
    const pixelData = new WeakMap();
    const fetchPixels = pixelData.get.bind(pixelData);
    const storePixels = pixelData.set.bind(pixelData);
    const releasePixels = pixelData.delete.bind(pixelData);
    let currentPixels = input;
    let wrote = false;
    let modal = false;
    let handler;
    let receiver;
    let registered = false;
    let completion = null;

    function options(value, operation) {
        if (value === null || typeof value !== 'object' || Array.isArray(value)) {
            throw new Error(operation + ' expects an options object.');
        }
        return value;
    }

    function checkTarget(value, requireLayer) {
        const {documentID, layerID} = value;
        if (documentID !== undefined && documentID !== document.id && !(integer(documentID) && documentID < 0)) {
            throw new Error('This command can only access the active document.');
        }
        if ((requireLayer || layerID !== undefined) && layerID !== layer.id) {
            throw new Error('This command can only access the selected pixel layer.');
        }
    }

    function checkColor(value) {
        if (value.colorSpace !== undefined && value.colorSpace !== 'RGB') {
            throw new Error('PluginCraft supports the RGB color space for UXP commands.');
        }
        if (value.colorProfile !== undefined && value.colorProfile !== '' && value.colorProfile !== profile) {
            throw new Error('PluginCraft supports the sRGB IEC61966-2.1 color profile for UXP commands.');
        }
    }

    function checkFullBounds(value, operation) {
        const area = options(value, operation);
        const right = area.right === undefined ? area.width : area.right;
        const bottom = area.bottom === undefined ? area.height : area.bottom;
        if (area.left !== 0 || area.top !== 0 || right !== width || bottom !== height) {
            throw new Error(operation + ' supports the full canvas only.');
        }
    }

    function makeImage(bytes) {
        const image = freeze({
            width, height, hasAlpha: true, components: 4, componentSize: 8,
            colorSpace: 'RGB', colorProfile: profile, pixelFormat: 'RGBA',
            isChunky: true, type: 'image/uncompressed',
            async getData(value = {}) {
                if (options(value, 'getData').chunky === false) {
                    throw new Error('PluginCraft supports interleaved pixel data only.');
                }
                const saved = fetchPixels(image);
                if (saved === undefined) { throw new Error('The image data has been disposed.'); }
                return new Bytes(saved);
            },
            dispose() { releasePixels(image); }
        });
        storePixels(image, new Bytes(bytes));
        return image;
    }

    const imaging = freeze({
        async getPixels(value = {}) {
            options(value, 'getPixels');
            checkTarget(value, false);
            checkColor(value);
            if (value.sourceBounds !== undefined) { checkFullBounds(value.sourceBounds, 'getPixels'); }
            if (value.targetSize !== undefined) {
                const target = options(value.targetSize, 'getPixels targetSize');
                if ((target.width === undefined && target.height === undefined) ||
                    (target.width !== undefined && target.width !== width) ||
                    (target.height !== undefined && target.height !== height)) {
                    throw new Error('getPixels does not resize the selected layer in PluginCraft.');
                }
            }
            if ((value.componentSize !== undefined && value.componentSize !== 8 && value.componentSize !== -1) ||
                value.applyAlpha === true) {
                throw new Error('PluginCraft returns straight RGBA with 8-bit components.');
            }
            return {imageData: makeImage(currentPixels), sourceBounds: bounds, level: 0};
        },
        async createImageDataFromBuffer(bytes, value) {
            options(value, 'createImageDataFromBuffer');
            checkColor(value);
            if (!(bytes instanceof Bytes) || bytes.length !== count || value.width !== width ||
                value.height !== height || value.components !== 4 || value.chunky === false) {
                throw new Error('createImageDataFromBuffer expects a full-canvas interleaved RGBA Uint8Array.');
            }
            return makeImage(bytes);
        },
        async putPixels(value) {
            options(value, 'putPixels');
            if (!modal) { throw new Error('Call putPixels inside core.executeAsModal.'); }
            checkTarget(value, true);
            if (value.targetBounds !== undefined) {
                const origin = options(value.targetBounds, 'putPixels targetBounds');
                if (origin.left !== 0 || origin.top !== 0) { throw new Error('putPixels must start at the canvas origin.'); }
            }
            if (value.replace === false) { throw new Error('putPixels must replace the full selected layer.'); }
            const saved = fetchPixels(value.imageData);
            if (saved === undefined) { throw new Error('putPixels requires an active imageData from the imaging API.'); }
            currentPixels = new Bytes(saved);
            wrote = true;
        }
    });

    const core = freeze({
        async executeAsModal(fn, value = {}) {
            options(value, 'executeAsModal');
            if (typeof fn !== 'function') { throw new Error('executeAsModal requires a function.'); }
            if (modal || value.interactive === true) { throw new Error('PluginCraft supports one non-interactive modal operation at a time.'); }
            modal = true;
            try {
                return await fn(freeze({isCancelled: false, reportProgress() {}}), value.descriptor);
            } finally {
                modal = false;
            }
        }
    });

    function registerCommand(commands) {
        const entry = getOwn(options(commands, 'commands'), command)?.value;
        if (typeof entry === 'function') {
            handler = entry;
            receiver = undefined;
        } else if (entry !== null && typeof entry === 'object') {
            handler = getOwn(entry, 'run')?.value;
            receiver = entry;
        }
        if (typeof handler !== 'function') {
            throw new Error('The selected command was not registered as a JavaScript function.');
        }
    }

    const entrypoints = freeze({
        setup(value) {
            if (registered) { throw new Error('entrypoints.setup may be called once.'); }
            registerCommand(options(value, 'entrypoints.setup').commands);
            registered = true;
        }
    });
    const uxp = freeze({entrypoints});
    const photoshop = freeze({app, core, imaging});
    const console = freeze({log() {}, debug() {}, info() {}, warn() {}, error() {}});
    const require = (name) => {
        if (name === 'uxp') { return uxp; }
        if (name === 'photoshop') { return photoshop; }
        throw new Error('This UXP command can require only uxp and photoshop.');
    };

    function failure(error) {
        let message = 'The UXP command failed.';
        try { message = sliceText(asString(error), 0, 512); } catch (_) {}
        completion = {error: message};
    }
    const task = (async () => {
        const module = {exports: {}};
        const load = new Function('require', 'module', 'exports', 'console', "'use strict';\n" + source);
        load(require, module, module.exports, console);
        if (!registered) {
            const exported = module.exports?.commands;
            if (exported === undefined) { throw new Error('The plugin did not register a command.'); }
            registerCommand(exported);
        }
        await invoke(handler, receiver, freeze({type: 'uxpcommand', id: command, isCancelled: false}));
        if (modal) { throw new Error('The command finished before its executeAsModal operation.'); }
        if (!wrote) { throw new Error('The command finished without writing any pixels.'); }
    })();
    invoke(then, task, () => { completion = {rgba: currentPixels}; }, failure);
    return () => completion;
})
"""#

private func readRequest() throws -> WorkerRequest {
    var message = Data()
    let input = FileHandle.standardInput
    while let chunk = try input.read(upToCount: 65_536), !chunk.isEmpty {
        guard chunk.count <= maxRequestBytes - message.count else {
            throw WorkerError("The UXP worker request exceeded its size limit.")
        }
        message.append(chunk)
    }
    guard let request = try? JSONDecoder().decode(WorkerRequest.self, from: message) else {
        throw WorkerError("The UXP worker received an invalid request.")
    }
    guard request.width > 0, request.height > 0, request.height <= maxPixels / request.width,
          request.rgba.count == request.width * request.height * 4 else {
        throw WorkerError("Choose an RGBA image of at most four million pixels.")
    }
    guard (1...maxScriptBytes).contains(request.script.utf8.count),
          (1...1_024).contains(request.command.utf8.count) else {
        throw WorkerError("The UXP script or command name exceeds the worker's size limits.")
    }
    return request
}

private func run(_ request: WorkerRequest) throws -> Data {
    guard let context = JSContext(), let engine = context.jsGlobalContextRef,
          let start = context.evaluateScript(runtime) else {
        throw WorkerError("JavaScriptCore could not initialize the UXP worker.")
    }
    let length = request.rgba.count
    guard let bytes = JSObjectMakeTypedArray(engine, kJSTypedArrayTypeUint8Array, length, nil),
          let byteValue = JSValue(jsValueRef: bytes, in: context),
          let initial = JSObjectGetTypedArrayBytesPtr(engine, bytes, nil) else {
        throw WorkerError("JavaScriptCore could not allocate the input pixel buffer.")
    }
    request.rgba.copyBytes(to: initial.assumingMemoryBound(to: UInt8.self), count: length)
    guard let status = start.call(withArguments: [request.script, request.command, request.width, request.height, byteValue]),
          let response = status.call(withArguments: []), context.exception == nil else {
        throw WorkerError("JavaScriptCore could not run the UXP command.")
    }
    guard !response.isNull, !response.isUndefined else {
        throw WorkerError("The UXP command did not finish. PluginCraft supports asynchronous imaging calls without external events.")
    }
    if let failure = response.forProperty("error"), failure.isString, let message = failure.toString() {
        throw WorkerError(message)
    }
    guard let rgba = response.forProperty("rgba"), let ref = rgba.jsValueRef,
          JSValueGetTypedArrayType(engine, ref, nil) == kJSTypedArrayTypeUint8Array,
          JSObjectGetTypedArrayByteLength(engine, ref, nil) == length,
          JSObjectGetTypedArrayByteOffset(engine, ref, nil) == 0,
          let result = JSObjectGetTypedArrayBytesPtr(engine, ref, nil) else {
        throw WorkerError("The UXP command returned an invalid pixel buffer.")
    }
    return withExtendedLifetime(rgba) { Data(bytes: result, count: length) }
}

do {
    let result = try run(readRequest())
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    try FileHandle.standardOutput.write(contentsOf: encoder.encode(WorkerResponse(rgba: result)))
} catch {
    let scalars = error.localizedDescription.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
    let description = String(String.UnicodeScalarView(scalars.prefix(512)))
    try? FileHandle.standardError.write(contentsOf: Data((description + "\n").utf8))
    exit(1)
}
