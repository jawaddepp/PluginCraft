(() => {
    'use strict';

    const defaults = `
        @layer plugincraft-panel-defaults {
            :root {
                color-scheme: light dark;
                --uxp-border-color: ButtonBorder;
                --uxp-host-background-color: Canvas;
                --uxp-host-text-color: CanvasText;
                --uxp-host-border-color: ButtonBorder;
                --uxp-host-font-size: 13px;
                --uxp-host-font-size-smaller: 11px;
                --uxp-host-font-size-larger: 15px;
            }
            :where(body) {
                margin: 0;
                color: CanvasText;
                background-color: Canvas;
                font: 13px system-ui, sans-serif;
            }
            :where(body[data-plugincraft-stacked-panels]) {
                --plugincraft-scrollbar-track: #f2f2f2;
                background-color: var(--plugincraft-scrollbar-track);
            }
            @media (prefers-color-scheme: dark) {
                :where(body[data-plugincraft-stacked-panels]) { --plugincraft-scrollbar-track: #505050; }
            }
            :where(*, *::before, *::after) { box-sizing: border-box; }
            :where(uxp-panel) { display: block; }
            :where(button, input, select, textarea) { font: inherit; }
            :where(button, input, select, textarea):where(:focus-visible) {
                outline: 2px solid Highlight;
                outline-offset: 1px;
            }

            @supports (scrollbar-color: auto) {
                :where(*) {
                    scrollbar-width: thin;
                    scrollbar-color: rgba(127, 127, 127, .7) var(--plugincraft-scrollbar-track, transparent);
                }
            }
            @supports not (scrollbar-color: auto) {
                ::-webkit-scrollbar { width: 8px; height: 8px; }
                ::-webkit-scrollbar-track, ::-webkit-scrollbar-corner {
                    background: var(--plugincraft-scrollbar-track, transparent);
                }
                ::-webkit-scrollbar-thumb { background: rgba(127, 127, 127, .7); border-radius: 4px; }
            }
        }

        [data-plugincraft-inactive] { display: none !important; }
        [data-plugincraft-panel-stack] {
            position: fixed;
            inset: 0;
            display: flex;
            flex-direction: column;
            overflow: hidden;
            background-color: inherit;
        }
        [data-plugincraft-panel-stack] > [data-plugincraft-panel-surface] {
            display: flex;
            flex: 1 1 0;
            flex-direction: column;
            min-height: 0;
        }
        [data-plugincraft-panel-stack] > [data-plugincraft-panel-surface]:not(:first-child) {
            flex: 0 1 clamp(140px, 33%, 380px);
        }
        [data-plugincraft-panel-title] {
            flex: none;
            border-block: 1px solid var(--uxp-border-color);
            padding: 6px 10px;
            font-size: 11px;
            font-weight: 600;
        }
        [data-plugincraft-panel-viewport] {
            flex: 1 1 0;
            min-height: 0;
            overflow: auto;
            overscroll-behavior: contain;
        }
        [data-plugincraft-panel-viewport] > uxp-panel {
            display: block;
            position: relative;
            height: 100%;
            isolation: isolate;
        }
    `;

    // This release authors sub-3px tabs for a different renderer. Lay the
    // toolbar out in normal flow so the actions also fit at its docked width.
    const everythingPackControls = `
        .header:has(> .nav-tabs) { padding-inline: 20px; }
        .header-left > .logo { margin-inline-start: 0; }
        #content.content-area { margin-inline-end: 0; }
        .header > .nav-tabs {
            position: static;
            transform: none;
            flex-wrap: wrap;
            justify-content: center;
        }
        .nav-tabs > .nav-tab {
            font-size: 11px;
            min-height: 26px;
            padding: 2px 8px;
        }
        .header > .header-right { margin-right: 0; }
        .header-right .control-btn { width: 32px; height: 32px; }
        .header-right .control-btn > div { scale: .62; }
        @media (min-width: 480px) {
            .header:has(> .nav-tabs) {
                display: grid;
                grid-template-columns: minmax(0, 1fr) auto minmax(0, 1fr);
            }
            .header > .header-right { justify-self: end; }
        }
        @media (max-width: 479px) {
            .header:has(> .nav-tabs) { flex-wrap: wrap; row-gap: 6px; }
            .header > .nav-tabs { flex-basis: 100%; order: 1; }
        }
        #content.content-area:has(> .inspo-wrapper) { overflow: hidden; }
        .inspo-wrapper > .inspo-frame { min-height: 0; }
        /* Inline bottom/auto-height on text actions coexists with a top inset
           from the square icon button class. Release just the opposite edge. */
        .thumb-container > button.download-btn[style*="bottom"] {
            top: auto;
            max-inline-size: calc(100% - 8px);
        }
        .thumb-container > .item-name-overlay:has(~ button.download-btn[style*="bottom"]) {
            margin-bottom: 30px;
        }
        .thumb-container > img[data-plugincraft-preview-failed] { visibility: hidden; }
        .thumb-container > .plugincraft-preview-label {
            position: absolute;
            inset: 0 0 32px;
            display: grid;
            place-items: center;
            padding: 8px;
            color: #d2d2d2;
            font: 11px/1.4 system-ui, sans-serif;
            text-align: center;
            pointer-events: none;
        }
    `;

    function installPackPreviewFallback() {
        const labels = new WeakMap();
        function update(event) {
            const image = event.target;
            if (!(image instanceof HTMLImageElement) || !image.matches('.thumb-container > img.thumb')) return;
            const existing = labels.get(image);
            if (event.type === 'load') {
                existing?.remove();
                labels.delete(image);
                image.removeAttribute('data-plugincraft-preview-failed');
                return;
            }
            if (existing) return;
            image.setAttribute('data-plugincraft-preview-failed', '');
            const label = document.createElement('span');
            label.className = 'plugincraft-preview-label';
            label.textContent = 'Preview unavailable';
            image.after(label);
            labels.set(image, label);
        }
        document.addEventListener('error', update, true);
        document.addEventListener('load', update, true);
    }

    let actionError;
    globalThis.pluginCraftShowActionError = (title, message) => {
        actionError?.remove();
        const notice = document.createElement('div');
        notice.style.cssText = 'position:fixed;inset:8px 8px auto;z-index:2147483647;';
        const root = notice.attachShadow({mode:'closed'});
        root.innerHTML = `
            <style>
                section {
                    display: grid;
                    grid-template-columns: minmax(0, 1fr) auto;
                    gap: 4px 10px;
                    padding: 10px;
                    background: Canvas;
                    color: CanvasText;
                    border: 1px solid ButtonBorder;
                    border-radius: 6px;
                    font: 12px/1.4 system-ui, sans-serif;
                }
                strong, p { overflow-wrap: anywhere; }
                p { grid-column: 1; margin: 0; }
                button {
                    grid-area: 1 / 2 / span 2;
                    align-self: start;
                    background: ButtonFace;
                    color: ButtonText;
                    border: 1px solid ButtonBorder;
                    border-radius: 4px;
                    font: inherit;
                    min-height: 24px;
                }
            </style>
            <section role="alert"><strong></strong><p></p><button type="button">Dismiss</button></section>
        `;
        root.querySelector('strong').textContent = title;
        root.querySelector('p').textContent = message;
        root.querySelector('button').addEventListener('click', () => {
            notice.remove();
            if (actionError === notice) actionError = null;
        });
        document.body.append(notice);
        actionError = notice;
    };
    globalThis.pluginCraftClearActionError = () => {
        actionError?.remove();
        actionError = null;
    };

    function fitMinorOverflow() {
        const style = document.createElement('style');
        document.head.prepend(style);
        let nextFrame = 0;

        function fit() {
            nextFrame = 0;
            style.textContent = '';
            const root = document.scrollingElement;
            const body = document.body;
            if (!root || !body || !root.clientWidth || body.hasAttribute('data-plugincraft-stacked-panels') ||
                root.scrollWidth <= root.clientWidth ||
                getComputedStyle(root).overflowX === 'scroll' || getComputedStyle(body).overflowX === 'scroll') return;
            const scale = (root.clientWidth - 2) / root.scrollWidth;
            // Fit small document overflow only. Keep genuinely wide content scrollable
            // and respect a package that already defines its own zoom.
            const authoredZoom = getComputedStyle(root).zoom;
            if (scale < .85 || (authoredZoom !== '1' && authoredZoom !== 'normal')) return;
            style.textContent = `@layer plugincraft-panel-defaults { :root { zoom: ${scale} } }`;
            if (root.scrollWidth > root.clientWidth) style.textContent = '';
        }

        function scheduleFit() {
            if (!nextFrame) nextFrame = requestAnimationFrame(fit);
        }
        window.addEventListener('load', scheduleFit, {once: true});
        window.addEventListener('resize', scheduleFit);
        document.addEventListener('uxpshowpanel', scheduleFit);
    }

    function install() {
        if (!document.head) return false;
        const style = document.createElement('style');
        const config = globalThis.pluginCraftConfig;
        const compactPack = config?.pluginID === 'com.sesohq.everythingpack' && config.pluginVersion === '1.1.1';
        style.textContent = defaults + (compactPack ? everythingPackControls : '');
        document.head.prepend(style);
        if (compactPack) installPackPreviewFallback();
        fitMinorOverflow();
        return true;
    }

    if (!install()) {
        const observer = new MutationObserver(() => {
            if (install()) observer.disconnect();
        });
        observer.observe(document, {childList: true, subtree: true});
    }
})();
