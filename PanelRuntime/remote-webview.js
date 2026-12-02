(() => {
    'use strict';
    const job = globalThis.pluginCraftJob;
    if (!job?.permissions?.webview) return;

    const entries = new Map();
    let nextID = 1;
    let scheduled = false;
    let style;
    const observeSize = new ResizeObserver(schedule);

    function schedule() {
        if (scheduled) return;
        scheduled = true;
        setTimeout(update, 0);
    }

    function notify(node, type, url, code = 0, message = '') {
        const event = new Event(type);
        Object.assign(event, {url, code, message});
        node.dispatchEvent(event);
    }

    function status(entry, message) {
        if (message) {
            entry.status.textContent = message;
            if (!entry.status.isConnected) entry.node.append(entry.status);
        } else {
            entry.status.remove();
        }
    }

    function entryFor(node) {
        const previous = entries.get(node);
        if (previous) return previous;
        const descriptor = Object.getOwnPropertyDescriptor(node, 'src');
        if (!descriptor || (descriptor.configurable && 'value' in descriptor)) {
            const source = node.getAttribute('src') ?? descriptor?.value;
            Object.defineProperty(node, 'src', {
                configurable: true,
                get() { return this.getAttribute('src') ?? ''; },
                set(value) { this.setAttribute('src', String(value)); }
            });
            if (source != null && !node.hasAttribute('src')) node.src = source;
        }
        const label = document.createElement('span');
        label.className = 'plugincraft-webview-status';
        label.setAttribute('role', 'status');
        const entry = {node, id: String(nextID++), status: label};
        entries.set(node, entry);
        observeSize.observe(node);
        return entry;
    }

    function dimension(node, name) {
        const value = node.getAttribute(name)?.trim();
        const css = value && /^\d+(?:\.\d+)?(?:px|%)?$/.test(value)
            ? /(?:px|%)$/.test(value) ? value : `${value}px`
            : name === 'width' ? '300px' : '150px';
        const property = `--plugincraft-webview-${name}`;
        if (node.style.getPropertyValue(property) !== css) node.style.setProperty(property, css);
    }

    function geometry(node) {
        const computed = getComputedStyle(node);
        if (computed.visibility !== 'visible' || !node.getClientRects().length) return;
        const rect = node.getBoundingClientRect();
        const border = name => parseFloat(computed[`border${name}Width`]) || 0;
        const left = rect.left + border('Left');
        const top = rect.top + border('Top');
        const right = rect.right - border('Right');
        const bottom = rect.bottom - border('Bottom');
        let clipX = Math.max(0, left), clipY = Math.max(0, top);
        let clipRight = Math.min(innerWidth, right), clipBottom = Math.min(innerHeight, bottom);
        for (let ancestor = node.parentElement; ancestor && ancestor !== document.documentElement; ancestor = ancestor.parentElement) {
            const {overflowX, overflowY} = getComputedStyle(ancestor);
            if (overflowX === 'visible' && overflowY === 'visible') continue;
            const bounds = ancestor.getBoundingClientRect();
            if (overflowX !== 'visible') {
                const start = bounds.left + ancestor.clientLeft;
                clipX = Math.max(clipX, start);
                clipRight = Math.min(clipRight, start + ancestor.clientWidth);
            }
            if (overflowY !== 'visible') {
                const start = bounds.top + ancestor.clientTop;
                clipY = Math.max(clipY, start);
                clipBottom = Math.min(clipBottom, start + ancestor.clientHeight);
            }
        }
        if (clipRight - clipX < 1 || clipBottom - clipY < 1) return;
        const hit = document.elementFromPoint((clipX + clipRight) / 2, (clipY + clipBottom) / 2);
        if (!node.contains(hit)) return;
        return {x: left, y: top, width: right - left, height: bottom - top, clipX, clipY,
            clipWidth: clipRight - clipX, clipHeight: clipBottom - clipY, viewportWidth: innerWidth};
    }

    function send(entry, parameters) {
        const signature = JSON.stringify(parameters);
        if (signature === entry.lastRequest) return;
        entry.lastRequest = signature;
        job.request('remoteWebView', {id: entry.id, ...parameters}).catch(() => {
            if (parameters.command !== 'show' || entry.url !== parameters.url || !entry.node.isConnected) return;
            entry.failed = true;
            const message = 'This embedded page could not be opened.';
            status(entry, message);
            notify(entry.node, 'loaderror', entry.url, -1, message);
        });
    }

    function update() {
        scheduled = false;
        for (const [node, entry] of entries) {
            if (node.isConnected) continue;
            observeSize.unobserve(node);
            entries.delete(node);
            send(entry, {command: 'remove'});
        }
        const nodes = document.querySelectorAll('webview');
        if (!nodes.length) return;
        if (!style) {
            style = document.createElement('style');
            style.textContent = `
                @layer plugincraft-embedded-webview {
                    :where(webview) { display: block; overflow: hidden;
                        width: var(--plugincraft-webview-width, 300px);
                        height: var(--plugincraft-webview-height, 150px); }
                    :where(.plugincraft-webview-status) {
                        display: grid; place-items: center; block-size: 100%;
                        padding: 12px; color: inherit; font: 13px/1.4 system-ui, sans-serif;
                        text-align: center; overflow-wrap: anywhere; }
                }`;
            document.head?.append(style);
        }
        for (const node of nodes) {
            const entry = entryFor(node);
            const url = node.getAttribute('src') || String(node.src || '');
            if (entry.url !== url) {
                if (entry.url) send(entry, {command: 'remove'});
                entry.url = url;
                entry.failed = false;
                status(entry, url ? 'Loading embedded page…' : '');
            }
            if (!url || entry.failed) continue;
            dimension(node, 'width');
            dimension(node, 'height');
            const bounds = geometry(node);
            if (bounds) send(entry, {command: 'show', url, ...bounds});
            else if (entry.lastRequest) send(entry, {command: 'hide'});
        }
    }

    Object.defineProperty(globalThis, 'pluginCraftRemoteWebViewEvent', {
        value(id, url, type, code, message) {
            const entry = [...entries.values()].find(candidate => candidate.id === id);
            if (!entry || !entry.node.isConnected || entry.url !== url) return;
            if (type === 'loaderror') {
                entry.failed = true;
                status(entry, message);
                send(entry, {command: 'remove'});
            } else {
                status(entry, type === 'loadstart' ? 'Loading embedded page…' : '');
            }
            notify(entry.node, type, url, code, message);
        }
    });

    new MutationObserver(schedule).observe(document, {childList: true, subtree: true, attributes: true,
        attributeFilter: ['src', 'width', 'height', 'hidden', 'class', 'style']});
    window.addEventListener('resize', schedule);
    document.addEventListener('scroll', schedule, {capture: true, passive: true});
    schedule();
})();
