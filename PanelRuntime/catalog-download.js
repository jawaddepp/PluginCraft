(() => {
    'use strict';
    const config = globalThis.pluginCraftConfig;
    if (config?.pluginID !== 'com.sesohq.everythingpack' || config.pluginVersion !== '1.1.1') return;

    const active = new Map();
    const packDownloads = new Map();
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
            incomplete: 'Download incomplete. Retry to get the remaining files.',
            saved: ''
        }[state.phase];
        const saved = state.totalCount
            ? `${state.savedCount} of ${state.totalCount} files saved`
            : state.savedCount ? `${state.savedCount} ${state.savedCount === 1 ? 'file' : 'files'} saved` : '';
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
            const visible = button.isConnected && (button.disabled || state.phase === 'incomplete');
            if (visible) {
                if (!state.anchor?.isConnected) state.anchor = anchorFor(button);
            }
            if (visible && state.anchor?.isConnected) {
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
        active.get(button)?.node.remove();
        const state = {...feedback(), anchor, catalog: packAssets(button)};
        active.set(button, state);
        const running = runningFeedback();
        if (running.length > 1) {
            // The vendor can start two jobs without exposing which button owns a GET.
            for (const entry of running) {
                entry.sharesMetrics = false;
                entry.phase = 'receiving';
                render(entry);
            }
        }
        render(state);
        observer.observe(document, {subtree: true, childList: true, attributes: true, attributeFilter: ['disabled']});
        queueMicrotask(reconcile);
    }, true);

    function runningFeedback() {
        return [...active.values()].filter(state => state.phase !== 'incomplete');
    }

    function currentWithMetrics() {
        const states = runningFeedback();
        return states.length === 1 && states[0].sharesMetrics ? states[0] : null;
    }

    function packData(name) {
        if (typeof allImageGroups === 'undefined' || !allImageGroups || !Object.hasOwn(allImageGroups, name)) return;
        return allImageGroups[name];
    }

    function packAssets(button) {
        if (!button.matches('.download-pack-btn')) return null;
        const name = button.closest('[data-group-name]')?.dataset.groupName;
        const assets = packData(name)?.images;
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

    const fileName = name => name.replace(/[<>:"/\\|?*]/g, '_').normalize('NFC');
    const headerFile = /^header(?:-thumbnail)?\./i;

    function catalogFiles(assets) {
        if (!Array.isArray(assets) || !assets.length) throw new Error('No files are listed for this pack.');
        const files = new Map();
        for (const asset of assets) {
            if (typeof asset?.name !== 'string' || !asset.name) throw new Error('The pack lists a file without a name.');
            const name = fileName(asset.name);
            if (headerFile.test(name)) continue;
            if (files.has(name)) {
                if (files.get(name).url !== asset.url) throw new Error('The pack lists different assets with the same filename.');
                continue;
            }
            files.set(name, {...asset, name});
        }
        if (!files.size) throw new Error('No files are listed for this pack.');
        return files;
    }

    async function folderNames(folder) {
        return new Set((await folder.getEntries())
            .filter(entry => entry.isFile && globalThis.pluginCraftListedFileSize?.(entry) !== 0)
            .map(entry => entry.name.normalize('NFC')));
    }

    async function subfolder(parent, name) {
        let found;
        try { found = await parent.getEntry(name); } catch { /* The folder still needs to be created. */ }
        if (!found) return parent.createFolder(name);
        if (!found.isFolder) throw new Error(`A file named "${name}" is in the way of the pack folder.`);
        return found;
    }

    async function forEachTransfer(files, signal, transfer) {
        const pending = files.values();
        async function run() {
            for (const file of pending) {
                signal.throwIfAborted();
                await transfer(file);
            }
        }
        await Promise.all([run(), run()]);
    }

    async function saveAsset(folder, asset, token, signal) {
        const original = new URL(asset.url);
        if (original.protocol !== 'https:') throw new Error('The pack lists an invalid download URL.');
        const endpoint = new URL(config.assetDownloadURL);
        endpoint.searchParams.set('url', original.href);
        const response = await fetch(endpoint, {headers: {Authorization: `Bearer ${token}`}, signal});
        if (response.status !== 200) throw new Error(`The download server returned HTTP ${response.status}.`);
        if (/^(?:text\/html|application\/(?:problem\+)?json)\b/i.test(response.headers.get('content-type') ?? '')) {
            throw new Error('The download server returned a message instead of a file.');
        }
        const bytes = await response.arrayBuffer();
        signal.throwIfAborted();
        if (!bytes.byteLength) throw new Error('The download server returned an empty file.');
        const file = await folder.createFile(asset.name, {overwrite: true});
        signal.throwIfAborted();
        const size = await file.write(bytes, {format: require('uxp').storage.formats.binary});
        if (size !== bytes.byteLength) throw new Error('The downloaded file could not be saved in full.');
    }

    function imageExtension(address) {
        try { return new URL(address).pathname.match(/\.(jpe?g|png|webp)$/i)?.[1].toLowerCase(); }
        catch { return null; }
    }

    async function saveSuppliedPreviews(folder, files, cover, token, signal) {
        const previews = new Map();
        for (const asset of files.values()) {
            const number = asset.name.match(/(\d+)\.[^.]+$/)?.[1];
            const extension = imageExtension(asset.thumbnailUrl);
            if (!number || !extension || extension === 'webp' || asset.thumbnailUrl === asset.url) continue;
            const name = `${Number(number)}.${extension}`;
            previews.set(name, {name, url: asset.thumbnailUrl});
        }
        try {
            if (previews.size) {
                const destination = await subfolder(folder, 'thumbnails');
                const existing = await folderNames(destination);
                const missing = [...previews.values()].filter(asset => !existing.has(asset.name));
                await forEachTransfer(missing, signal, async asset => {
                    try { await saveAsset(destination, asset, token, signal); }
                    catch { /* The local original remains available for the preview. */ }
                });
            }
            const extension = imageExtension(cover);
            if (extension) {
                const destination = await subfolder(folder, 'header');
                const name = `header.${extension}`;
                if (!(await folderNames(destination)).has(name)) {
                    await saveAsset(destination, {name, url: cover}, token, signal);
                }
            }
        } catch { /* Artwork does not determine whether the pack itself is complete. */ }
    }

    function packGroup(name) {
        return [...document.querySelectorAll('[data-group-name].group-container')]
            .find(group => group.dataset.groupName === name);
    }

    async function transferPack(name, assets, signal) {
        const files = catalogFiles(assets);
        const group = packGroup(name);
        const state = active.get(group?.querySelector('.download-pack-btn')) ?? feedback();
        state.sharesMetrics = false;
        state.totalCount = files.size;
        render(state);
        let optionalArtwork;
        try {
            let folder = await globalThis.getLocalPackFolder(name);
            if (!folder) {
                const packs = await globalThis.getOrCreatePacksFolder();
                if (!packs) throw new Error('Select a pack download folder first.');
                folder = await subfolder(packs, fileName(name));
            }
            const existing = await folderNames(folder);
            const missing = [...files.values()].filter(asset => !existing.has(asset.name));
            state.savedCount = files.size - missing.length;
            state.phase = 'receiving';
            render(state);
            if (missing.length) {
                const {authToken} = await globalThis.ensureAuthContext();
                if (!authToken) throw new Error('Sign in to download this pack.');
                let firstError;
                await forEachTransfer(missing, signal, async asset => {
                    try {
                        await saveAsset(folder, asset, authToken, signal);
                        state.savedCount++;
                        render(state);
                    } catch (error) { firstError ??= error; }
                });
                if (firstError) {
                    throw new Error(`${state.savedCount} of ${files.size} files saved. ${firstError.message}`);
                }
                const cover = packData(name)?.thumbnail ?? assets.find(asset => headerFile.test(asset.name))?.url;
                optionalArtwork = () => saveSuppliedPreviews(folder, files, cover, authToken, signal);
            }
            signal.throwIfAborted();
            const present = await folderNames(folder);
            state.savedCount = [...files.keys()].filter(file => present.has(file)).length;
            if (state.savedCount !== files.size) throw new Error('Some files could not be found in the pack folder.');
            const current = packGroup(name);
            if (current) {
                current.setAttribute('data-downloaded', 'true');
                await globalThis.loadLocalPackContent(name, current);
                current.querySelector('.download-pack-btn')?.remove();
                const toggle = current.querySelector('.group-toggle');
                if (toggle) toggle.style.display = 'flex';
            }
            // Optional artwork must not hold the pack open once the originals are verified.
            optionalArtwork?.().catch(() => {});
        } catch (error) {
            state.phase = 'incomplete';
            render(state);
            throw error;
        }
    }

    // Patch the two version-specific entry points after the authored script defines them.
    // The plug-in still chooses the save folder, supplies the authorized URLs and renders the pack.
    document.addEventListener('DOMContentLoaded', () => {
        if (!config.assetDownloadURL || !['downloadPack', 'isPackDownloaded', 'getLocalPackFolder',
            'getOrCreatePacksFolder', 'loadLocalPackContent', 'ensureAuthContext']
            .every(name => typeof globalThis[name] === 'function')) return;
        const originalDownloaded = globalThis.isPackDownloaded;
        globalThis.isPackDownloaded = async name => {
            const assets = packData(name)?.images;
            if (!assets) return originalDownloaded(name);
            try {
                const files = catalogFiles(assets);
                const folder = await globalThis.getLocalPackFolder(name);
                if (!folder) return false;
                const present = await folderNames(folder);
                return [...files.keys()].every(file => present.has(file));
            } catch { return false; }
        };
        const controller = new AbortController();
        window.addEventListener('pagehide', () => controller.abort(), {once: true});
        globalThis.downloadPack = (name, assets) => {
            const key = fileName(name).toLowerCase();
            let pending = packDownloads.get(key);
            if (!pending) {
                pending = transferPack(name, assets, controller.signal).finally(() => packDownloads.delete(key));
                packDownloads.set(key, pending);
            }
            return pending;
        };
    }, {once: true});

    Object.defineProperty(globalThis, 'pluginCraftAllowOptionalPreviewProbe', {
        value(address) {
            const state = currentWithMetrics();
            if (!state?.catalog) return true;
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
