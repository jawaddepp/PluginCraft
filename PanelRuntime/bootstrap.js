(() => {
    'use strict';
    const bridge = window.webkit.messageHandlers.pluginCraft;
    const nativeFetch = window.fetch.bind(window);
    const chunkSize = 256 * 1024;
    const fileChunkSize = 1024 * 1024;
    const binaryLimit = 64 * 1024 * 1024;
    const request = (operation, params = {}) => bridge.postMessage({ operation, params });
    const decode = base64 => {
        if (typeof Uint8Array.fromBase64 === 'function') return Uint8Array.fromBase64(base64);
        const text = atob(base64);
        const bytes = new Uint8Array(text.length);
        for (let index = 0; index < text.length; index++) bytes[index] = text.charCodeAt(index);
        return bytes;
    };
    const encode = bytes => {
        if (typeof bytes.toBase64 === 'function') return bytes.toBase64();
        let string = '';
        for (let index = 0; index < bytes.length; index += 8_192) {
            string += String.fromCharCode(...bytes.subarray(index, index + 8_192));
        }
        return btoa(string);
    };

    async function readChunks(operation, params, expectedSize, signal, length = chunkSize) {
        signal?.throwIfAborted();
        const first = await request(operation, { ...params, offset: 0, length });
        if (expectedSize !== undefined && first.size !== expectedSize) throw new Error('Invalid native pixel buffer length.');
        const result = new Uint8Array(first.size);
        let bytes = decode(first.base64);
        let offset = 0;
        while (true) {
            signal?.throwIfAborted();
            if (!bytes.length && offset < result.length) throw new Error('Incomplete host data.');
            result.set(bytes, offset);
            offset += bytes.length;
            if (offset === result.length) return result;
            const next = await request(operation, { ...params, offset, length });
            bytes = decode(next.base64);
        }
    }

    async function readTransfer({id, size}, signal) {
        if (typeof id !== 'string' || !Number.isSafeInteger(size) || size < 0 || size > binaryLimit) {
            throw new Error('Invalid panel byte transfer.');
        }
        try {
            return size ? await readChunks('readByteTransfer', {id}, size, signal, fileChunkSize) : new Uint8Array();
        } finally {
            await request('releaseByteTransfer', {id}).catch(() => {});
        }
    }

    function networkQueue(limit) {
        const waiting = [];
        let running = 0;
        function startNext() {
            while (running < limit && waiting.length) waiting.shift()();
        }
        return (work, signal) => new Promise((resolve, reject) => {
            signal?.throwIfAborted();
            if (waiting.length >= 256) {
                reject(new Error('Too many queued panel network requests.'));
                return;
            }
            function abort() {
                const index = waiting.indexOf(start);
                if (index >= 0) waiting.splice(index, 1);
                reject(signal.reason);
            }
            function start() {
                running++;
                // Keep the slot until the host request and any byte transfer finish.
                work().then(resolve, reject).finally(() => {
                    signal?.removeEventListener('abort', abort);
                    running--;
                    startNext();
                });
            }
            signal?.addEventListener('abort', abort, {once: true});
            waiting.push(start);
            startNext();
        });
    }

    function installLocalStorage(initial) {
        const byteLimit = 256 * 1024;
        const entryLimit = 512;
        const encoder = new TextEncoder();
        const fits = items => items.size <= entryLimit &&
            encoder.encode(JSON.stringify([...items])).byteLength <= byteLimit;
        let entries = new Map(Array.isArray(initial) && initial.length <= entryLimit ?
            initial.filter(pair => Array.isArray(pair) && pair.length === 2 &&
                typeof pair[0] === 'string' && typeof pair[1] === 'string') : []);
        if (!fits(entries)) entries.clear();

        let pending = Promise.resolve();
        function persist(update) {
            // Keep synchronous reads consistent while sending disk mutations in call order.
            pending = pending.then(() => request('webStorageUpdate', update)).catch(() => {});
        }

        const methods = Object.freeze({
            [Symbol.toStringTag]: 'Storage',
            get length() { return entries.size; },
            key(index) {
                if (arguments.length === 0) throw new TypeError('Storage.key requires an index.');
                return [...entries.keys()][+index >>> 0] ?? null;
            },
            getItem(key) {
                if (arguments.length === 0) throw new TypeError('Storage.getItem requires a key.');
                return entries.get(`${key}`) ?? null;
            },
            setItem(key, value) {
                if (arguments.length < 2) throw new TypeError('Storage.setItem requires a key and a value.');
                const name = `${key}`;
                const text = `${value}`;
                if (entries.get(name) === text) return;
                const tooLarge = () => new DOMException('The panel storage quota was exceeded.', 'QuotaExceededError');
                if (name.length + text.length > byteLimit) throw tooLarge();
                const next = new Map(entries).set(name, text);
                if (!fits(next)) throw tooLarge();
                entries = next;
                persist({kind: 'set', key: name, value: text});
            },
            removeItem(key) {
                if (arguments.length === 0) throw new TypeError('Storage.removeItem requires a key.');
                const name = `${key}`;
                if (entries.delete(name)) persist({kind: 'remove', key: name});
            },
            clear() {
                if (entries.size === 0) return;
                entries.clear();
                persist({kind: 'clear'});
            }
        });

        const named = (target, key) => typeof key === 'string' && !Reflect.has(target, key);
        const storage = new Proxy(Object.create(methods), {
            get(target, key, receiver) {
                return named(target, key) ? entries.get(key) : Reflect.get(target, key, receiver);
            },
            set(target, key, value) {
                if (typeof key !== 'string') return false;
                methods.setItem(key, value);
                return true;
            },
            deleteProperty(target, key) {
                if (named(target, key)) methods.removeItem(key);
                return true;
            },
            has(target, key) { return Reflect.has(target, key) || entries.has(key); },
            ownKeys(target) { return [...entries.keys()].filter(key => named(target, key)); },
            getOwnPropertyDescriptor(target, key) {
                if (!named(target, key) || !entries.has(key)) return undefined;
                return {value: entries.get(key), writable: true, enumerable: true, configurable: true};
            },
            defineProperty() { return false; },
            preventExtensions() { return false; },
            setPrototypeOf() { return false; }
        });
        Object.defineProperty(globalThis, 'localStorage', {get: () => storage, configurable: true, enumerable: true});
        return () => pending;
    }

    const {webStorage, ...config} = globalThis.pluginCraftConfig;
    const downloadBuffers = new WeakMap();
    // Saved-file reads and downloads draw from the same native buffer allowance.
    const fileTransfers = networkQueue(2);
    if (config.assetDownloadURL) {
        Object.defineProperty(globalThis, 'pluginCraftAssetProgress', {
            value(id, phase, received, total) {
                document.dispatchEvent(new CustomEvent('plugincraft-asset-progress', {detail: {id, phase, received, total}}));
            }
        });
    }
    const finishStorageWrites = installLocalStorage(webStorage);
    const controlInputOrigins = new WeakMap();
    const controlActivationOrigins = [];
    const ownedControlNames = new Set(['sp-checkbox', 'sp-slider', 'sp-textfield']);
    function controlInputOrigin(event) {
        const entry = controlInputOrigins.get(event);
        return entry && entry.original.currentTarget === entry.input && entry.original.eventPhase !== 0 ? entry.original : null;
    }
    function withProgrammaticControlActivation(callback) {
        // A native input's programmatic click can emit trusted input/change events. They belong
        // to the caller of our control, including when that caller has no input event at all.
        // This scope is synchronous; it neither creates nor retains async ownership.
        const dispatched = window.event;
        const origin = controlActivationOrigins.at(-1) ?? Object.freeze({event: controlInputOrigin(dispatched) ?? dispatched ?? null});
        controlActivationOrigins.push(origin);
        try { return callback(); }
        finally { controlActivationOrigins.pop(); }
    }
    function forwardControlEvent(host, original) {
        const forwarded = new Event(original.type, {bubbles: true, composed: true});
        const input = host.shadowRoot?.querySelector('input');
        if (original instanceof Event && original.isTrusted && original.eventPhase !== 0 &&
            ['input', 'change'].includes(original.type) && ownedControlNames.has(host.localName) &&
            original.currentTarget === input && input?.getRootNode() === host.shadowRoot) {
            controlInputOrigins.set(forwarded, {original, input});
        }
        host.dispatchEvent(forwarded);
    }
    const job = Object.freeze({
        ...config,
        baseURL: location.origin === 'null' ? `${location.protocol}//${location.host}/` : `${location.origin}/`,
        request,
        forwardControlEvent,
        controlInputOrigin,
        withProgrammaticControlActivation,
        controlActivationOrigin: () => controlActivationOrigins.at(-1) ?? null,
        pixels: () => readChunks('pixels', {}),
        subjectMask: () => readChunks('subjectMask', {}),
        asset: path => readChunks('assetRead', { path }),
        async readStorageBytes(params) {
            return fileTransfers(async () => readTransfer(await request('storageBeginReadBytes', params)));
        },
        async writeStorageBytes(bytes, params, sourceBuffer) {
            if (bytes.byteLength > binaryLimit) throw new Error('This panel file is larger than 64 MiB.');
            const id = await request('storageBeginWriteBytes', {...params, size: bytes.byteLength});
            try {
                for (let offset = 0; offset < bytes.length; offset += fileChunkSize) {
                    await request('storageWriteBytesChunk', {id, offset, base64: encode(bytes.subarray(offset, offset + fileChunkSize))});
                }
                await request('storageFinishWriteBytes', {id});
                const downloadID = downloadBuffers.get(sourceBuffer);
                if (downloadID) {
                    downloadBuffers.delete(sourceBuffer);
                    document.dispatchEvent(new CustomEvent('plugincraft-asset-saved', {
                        detail: {id: downloadID, bytes: bytes.byteLength}
                    }));
                }
            } catch (error) {
                await request('storageAbortWriteBytes', {id}).catch(() => {});
                throw error;
            }
        },
        readWorkspacePixels: size => readChunks('actionWorkspacePixels', { kind: 'read' }, size),
        async writeWorkspacePixels(bytes, options, transaction) {
            await request('actionWorkspace', { command: 'beginPutPixels', options, transaction });
            for (let offset = 0; offset < bytes.length; offset += chunkSize) {
                await request('actionWorkspacePixels', {
                    kind: 'write', offset, base64: encode(bytes.subarray(offset, offset + chunkSize))
                });
            }
            return request('actionWorkspace', { command: 'finishPutPixels', transaction });
        },
        async commit(bytes) {
            if (!(bytes instanceof Uint8Array) || bytes.length !== config.width * config.height * 4) {
                throw new Error('The panel returned an invalid RGBA buffer.');
            }
            await finishStorageWrites();
            await request('beginCommit');
            try {
                for (let offset = 0; offset < bytes.length; offset += chunkSize) {
                    await request('commitChunk', { offset, base64: encode(bytes.subarray(offset, offset + chunkSize)) });
                }
                await request('finishCommit');
            } catch (error) {
                await request('abortCommit').catch(() => {});
                throw error;
            }
        },
    });
    Object.defineProperty(globalThis, 'pluginCraftJob', { value: job });

    if (config.editorShortcuts) {
        const editsText = node => {
            if (node?.isContentEditable) return true;
            if (node?.readOnly || node?.disabled) return false;
            const tag = node?.tagName?.toLowerCase();
            if (['textarea', 'sp-textfield', 'sp-number-field'].includes(tag)) return true;
            if (tag === 'input') return !['button', 'submit', 'reset', 'checkbox', 'radio', 'range', 'color', 'file', 'hidden', 'image'].includes(node.type);
            return ['textbox', 'searchbox', 'spinbutton'].includes(node?.getAttribute?.('role'));
        };
        globalThis.document?.addEventListener('keydown', event => {
            if (!event.isTrusted || !event.metaKey || event.ctrlKey || event.altKey || event.isComposing ||
                event.defaultPrevented || event.key?.toLowerCase() !== 'z') return;
            if (event.composedPath().some(editsText)) {
                // Use WebKit's editing history, not the editor's image history. The native
                // menu can otherwise take this shortcut while a panel text field has focus.
                if (typeof document.execCommand === 'function') {
                    event.preventDefault();
                    event.stopImmediatePropagation();
                    document.execCommand(event.shiftKey ? 'redo' : 'undo');
                }
                return;
            }
            event.preventDefault();
            event.stopImmediatePropagation();
            request('editorHistory', {redo: event.shiftKey}).catch(() => {});
        }, true);
    }

    const requests = networkQueue(4);
    let nextNetworkID = 0;
    window.fetch = async (resource, init) => {
        const url = new URL(resource instanceof Request ? resource.url : String(resource), location.href);
        if (url.protocol === location.protocol && url.host === location.host) {
            const data = await job.asset(decodeURIComponent(url.pathname.slice(1)));
            return new Response(data);
        }
        if (url.protocol !== 'https:') return nativeFetch(resource, init);
        const outgoing = new Request(resource instanceof Request ? resource : url.href, init);
        const endpoint = new URL(outgoing.url);
        const download = outgoing.method === 'GET' && config.assetDownloadURL === endpoint.origin + endpoint.pathname &&
            !endpoint.searchParams.getAll('thumbnail').includes('true');
        if (download && globalThis.pluginCraftAllowOptionalPreviewProbe?.(endpoint.searchParams.get('url')) === false) {
            throw new DOMException('The optional thumbnail lookup reached its limit.', 'AbortError');
        }
        const queue = download ? fileTransfers : requests;
        return queue(async () => {
            const body = outgoing.body ? await outgoing.text() : null;
            outgoing.signal.throwIfAborted();
            const result = await request('network', {
                url: outgoing.url, method: outgoing.method,
                headers: Object.fromEntries(outgoing.headers), body, redirect: outgoing.redirect, cache: outgoing.cache,
                progressID: download ? String(++nextNetworkID) : null,
            });
            const data = result.transfer ? await readTransfer(result.transfer, outgoing.signal) :
                result.base64 ? decode(result.base64) : null;
            outgoing.signal.throwIfAborted();
            const response = new Response(data, { status: result.status, headers: result.headers });
            if (typeof result.progressID === 'string' && response.ok) {
                const read = response.arrayBuffer.bind(response);
                Object.defineProperty(response, 'arrayBuffer', {async value() {
                    const buffer = await read();
                    downloadBuffers.set(buffer, result.progressID);
                    return buffer;
                }});
            }
            return response;
        }, outgoing.signal);
    };
})();
