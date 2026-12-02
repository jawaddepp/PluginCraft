(() => {
    'use strict';
    const config = globalThis.pluginCraftConfig;
    if (config?.pluginID !== 'com.sesohq.everythingpack' || config.pluginVersion !== '1.1.1') return;

    const active = new Map();
    const observer = new MutationObserver(reconcile);
    const numbers = new Intl.NumberFormat(undefined, {maximumFractionDigits: 1});
    let style;

    function anchorFor(button) {
        if (button.matches('.download-pack-btn')) return button.closest('.group-header');
        const row = button.closest('.item-row');
        if (row?.parentElement.matches('.psd-pack-list')) {
            // This catalog lays out template tiles in pairs. Keep the pair intact.
            const rows = [...row.parentElement.children].filter(node => node.matches('.item-row'));
            const index = rows.indexOf(row);
            return rows[index + (index % 2 === 0 ? 1 : 0)] ?? row;
        }
        return row;
    }

    function panelStyle() {
        if (style) return;
        style = document.createElement('style');
        style.textContent = `
            .plugincraft-catalog-download {
                display: flex;
                flex: 0 0 100%;
                flex-wrap: wrap;
                gap: 4px 8px;
                align-items: center;
                min-inline-size: 0;
                inline-size: 100%;
                box-sizing: border-box;
                padding: 6px 10px;
                border-block-start: 1px solid rgb(255 255 255 / 15%);
                background: var(--bg-card, #262626);
                color: var(--text-white, #f5f5f5);
                font: 12px/1.35 system-ui, sans-serif;
                overflow-wrap: anywhere;
            }
            .plugincraft-catalog-download progress {
                appearance: none;
                flex: 1 1 60px;
                min-inline-size: 36px;
                block-size: 8px;
                border: none;
                border-radius: 4px;
                overflow: hidden;
            }
            .plugincraft-catalog-download progress::-webkit-progress-bar { background: #555; }
            .plugincraft-catalog-download progress::-webkit-progress-value { background: #6bd481; }
            .plugincraft-catalog-download-measure {
                display: flex;
                flex: 1 1 64px;
                gap: 6px;
                align-items: center;
                min-inline-size: fit-content;
            }
            .plugincraft-catalog-download [hidden] { display: none; }
        `;
        document.head.append(style);
    }

    function feedback() {
        const node = document.createElement('div');
        node.className = 'plugincraft-catalog-download';
        const status = document.createElement('span');
        status.setAttribute('role', 'status');
        status.setAttribute('aria-atomic', 'true');
        const progress = document.createElement('progress');
        progress.setAttribute('aria-label', 'Current file download');
        const measure = document.createElement('span');
        measure.setAttribute('aria-hidden', 'true');
        const metrics = document.createElement('span');
        metrics.className = 'plugincraft-catalog-download-measure';
        metrics.append(progress, measure);
        node.append(status, metrics);
        return {node, status, progress, measure, metrics, savedCount: 0, phase: 'loading', sharesMetrics: true};
    }

    function render(state) {
        const label = {
            loading: 'Starting download…',
            receiving: 'Downloading…',
            ready: 'Saving file…',
            previews: 'Finishing previews…',
            error: 'Could not download the current file.',
            saved: ''
        }[state.phase];
        const saved = state.savedCount ? `${state.savedCount} ${state.savedCount === 1 ? 'file' : 'files'} saved` : '';
        const message = [saved, label].filter(Boolean).join(' · ');
        if (state.status.textContent !== message) state.status.textContent = message;

        const receiving = state.sharesMetrics && state.phase === 'receiving';
        const received = receiving && Number.isSafeInteger(state.received) && state.received >= 0 ? state.received : null;
        const total = Number.isSafeInteger(state.total) && state.total > 0 ? state.total : null;
        const determinate = received !== null && total !== null && received <= total;
        state.progress.hidden = !determinate;
        if (determinate) {
            state.progress.max = total;
            state.progress.value = received;
        }
        let measure = '';
        if (determinate) measure = `${Math.floor(received * 100 / total)}%`;
        else if (received >= 1_000_000) measure = `${numbers.format(received / 1_000_000)} MB received`;
        else if (received >= 1_000) measure = `${numbers.format(received / 1_000)} kB received`;
        if (state.measure.textContent !== measure) state.measure.textContent = measure;
        state.metrics.hidden = !measure;
    }

    function reconcile() {
        for (const [button, state] of active) {
            if (button.isConnected && button.disabled) {
                if (!state.anchor?.isConnected) state.anchor = anchorFor(button);
            }
            if (button.isConnected && button.disabled && state.anchor?.isConnected) {
                if (!state.node.isConnected) {
                    panelStyle();
                    state.anchor.after(state.node);
                }
                continue;
            }
            active.delete(button);
            state.node.remove();
        }
        if (!active.size) observer.disconnect();
    }

    document.addEventListener('click', event => {
        const button = event.target instanceof Element && event.target.closest('button');
        if (!button || button.disabled || button.textContent.trim() !== 'Download' ||
            !button.matches('.download-pack-btn, .thumb-container > .download-btn')) return;
        const anchor = anchorFor(button);
        if (!anchor) return;
        reconcile();
        const state = {...feedback(), anchor, catalog: packAssets(button)};
        active.set(button, state);
        if (active.size > 1) {
            // The vendor can start two jobs without exposing which button owns a GET.
            for (const entry of active.values()) {
                entry.sharesMetrics = false;
                entry.phase = 'receiving';
                render(entry);
            }
        }
        render(state);
        observer.observe(document, {subtree: true, childList: true, attributes: true, attributeFilter: ['disabled']});
        queueMicrotask(reconcile);
    }, true);

    function currentWithMetrics() {
        const state = active.values().next().value;
        return active.size === 1 && state.sharesMetrics ? state : null;
    }

    function packAssets(button) {
        if (!button.matches('.download-pack-btn') || typeof allImageGroups === 'undefined') return null;
        const name = button.closest('[data-group-name]')?.dataset.groupName;
        const assets = allImageGroups?.[name]?.images;
        if (!Array.isArray(assets)) return null;
        const urls = new Set();
        const numbers = new Set();
        for (const asset of assets) {
            for (const address of [asset?.url, asset?.thumbnailUrl]) {
                try { if (address) urls.add(new URL(address).href); } catch { /* No valid catalog URL. */ }
            }
            for (const number of String(asset?.name ?? '').match(/\d+/g) ?? []) numbers.add(Number(number));
        }
        return {urls, numbers, speculativeRequests: 0, started: null};
    }

    Object.defineProperty(globalThis, 'pluginCraftAllowOptionalPreviewProbe', {
        value(address) {
            if (active.size !== 1) return true;
            const state = active.values().next().value;
            if (!state.catalog) return true;
            let target;
            try { target = new URL(address); } catch { return true; }
            const match = /\/thumbnails\/([1-9]\d{0,2})\.(?:jpg|png|jpeg)$/i.exec(target.pathname);
            const catalog = state.catalog;
            if (!match || catalog.urls.has(target.href) || catalog.numbers.has(Number(match[1]))) return true;
            // Version 1.1.1 guesses up to 300 unlisted URLs after the files are saved.
            // Keep the authored file and named-thumbnail downloads outside this budget.
            if (state.savedCount > 0 && state.phase !== 'previews') {
                state.phase = 'previews';
                render(state);
            }
            catalog.started ??= Date.now();
            if (catalog.speculativeRequests >= 12 || Date.now() - catalog.started >= 8_000) return false;
            catalog.speculativeRequests++;
            return true;
        }
    });

    document.addEventListener('plugincraft-asset-progress', event => {
        const state = currentWithMetrics();
        if (!state) return;
        const {id, phase, received, total} = event.detail ?? {};
        if ((typeof id !== 'string' || !id) && !Number.isSafeInteger(id)) return;
        if (!['loading', 'receiving', 'ready', 'error'].includes(phase)) return;
        if (phase === 'loading') {
            if (state.id === id) return;
            state.id = id;
        } else if (state.id !== id || state.phase === 'saved' || state.phase === 'error') {
            return;
        }
        Object.assign(state, {phase, received, total});
        render(state);
    });

    document.addEventListener('plugincraft-asset-saved', event => {
        const state = currentWithMetrics();
        if (!state || state.id == null || state.id !== event.detail?.id ||
            state.phase === 'saved' || state.phase === 'error') return;
        state.savedCount++;
        state.phase = 'saved';
        render(state);
    });
})();
