(() => {
    'use strict';

    const defaults = `
        @layer plugincraft-panel-defaults {
            :root {
                color-scheme: light dark;
                --uxp-border-color: ButtonBorder;
            }
            :where(body) {
                margin: 0;
                color: CanvasText;
                background-color: Canvas;
                font: 13px system-ui, sans-serif;
            }
            :where(*, *::before, *::after) { box-sizing: border-box; }
            :where(uxp-panel) { display: block; }
            :where(button, input, select, textarea) { font: inherit; }

            @supports (scrollbar-color: auto) {
                :where(*) {
                    scrollbar-width: thin;
                    scrollbar-color: rgba(127, 127, 127, .7) transparent;
                }
            }
            @supports not (scrollbar-color: auto) {
                ::-webkit-scrollbar { width: 8px; height: 8px; }
                ::-webkit-scrollbar-track, ::-webkit-scrollbar-corner { background: transparent; }
                ::-webkit-scrollbar-thumb { background: rgba(127, 127, 127, .7); border-radius: 4px; }
            }
        }
    `;

    function fitMinorOverflow() {
        const style = document.createElement('style');
        document.head.prepend(style);
        let nextFrame = 0;

        function fit() {
            nextFrame = 0;
            style.textContent = '';
            const root = document.scrollingElement;
            const body = document.body;
            if (!root || !body || !root.clientWidth || root.scrollWidth <= root.clientWidth ||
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
        style.textContent = defaults;
        document.head.prepend(style);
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
