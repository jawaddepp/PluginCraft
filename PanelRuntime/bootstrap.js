(() => {
    'use strict';
    const bridge = window.webkit.messageHandlers.pluginCraft;
    const nativeFetch = window.fetch.bind(window);
    const chunkSize = 256 * 1024;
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

    async function readChunks(operation, params) {
        const first = await request(operation, { ...params, offset: 0, length: chunkSize });
        const result = new Uint8Array(first.size);
        let bytes = decode(first.base64);
        let offset = 0;
        while (true) {
            if (!bytes.length && offset < result.length) throw new Error('Incomplete host data.');
            result.set(bytes, offset);
            offset += bytes.length;
            if (offset === result.length) return result;
            const next = await request(operation, { ...params, offset, length: chunkSize });
            bytes = decode(next.base64);
        }
    }

    const config = globalThis.pluginCraftConfig;
    const job = Object.freeze({
        ...config,
        baseURL: location.origin === 'null' ? `${location.protocol}//${location.host}/` : `${location.origin}/`,
        request,
        pixels: () => readChunks('pixels', {}),
        subjectMask: () => readChunks('subjectMask', {}),
        asset: path => readChunks('assetRead', { path }),
        async commit(bytes) {
            if (!(bytes instanceof Uint8Array) || bytes.length !== config.width * config.height * 4) {
                throw new Error('The panel returned an invalid RGBA buffer.');
            }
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

    window.fetch = async (resource, init) => {
        const url = new URL(resource instanceof Request ? resource.url : String(resource), location.href);
        if (url.protocol === location.protocol && url.host === location.host) {
            const data = await job.asset(decodeURIComponent(url.pathname.slice(1)));
            return new Response(data);
        }
        if (url.protocol !== 'https:') return nativeFetch(resource, init);
        const outgoing = new Request(resource instanceof Request ? resource : url.href, init);
        const body = outgoing.body ? await outgoing.text() : null;
        const result = await request('network', {
            url: outgoing.url, method: outgoing.method,
            headers: Object.fromEntries(outgoing.headers), body,
        });
        return new Response(result.base64 ? decode(result.base64) : null, { status: result.status, headers: result.headers });
    };
})();
