// Run from the repository root with swift Tests/PanelCatalogDownloadSmoke.swift.
// Pass a directory to keep the narrow and wide offscreen WebKit snapshots.
import AppKit
import WebKit

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let directory = CommandLine.arguments.dropFirst().first.map { URL(fileURLWithPath: $0) }
if let directory { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
let configuration = WKWebViewConfiguration()
configuration.websiteDataStore = .nonPersistent()
let script = try String(contentsOfFile: "PanelRuntime/catalog-download.js", encoding: .utf8)
configuration.userContentController.addUserScript(WKUserScript(
    source: "window.pluginCraftConfig = {pluginID:'com.sesohq.everythingpack',pluginVersion:'1.1.1'};\n" + script,
    injectionTime: .atDocumentStart, forMainFrameOnly: true
))

let catalog = """
<!doctype html>
<meta charset="utf-8">
<style>
    body { margin: 0; padding: 16px; background: #151515; color: #f5f5f5; font: 13px system-ui; }
    .group-container { margin-bottom: 12px; border-radius: 10px; overflow: hidden; background: #262626; }
    .group-header { display: flex; min-height: 50px; padding: 0 10px; align-items: center; justify-content: space-between; }
    .psd-pack-list { display: flex; flex-wrap: wrap; }
    .item-row { box-sizing: border-box; flex: 0 0 50%; width: 50%; aspect-ratio: 1; padding: 4px; overflow: hidden; }
    .thumb-container { position: relative; width: 100%; height: 100%; overflow: hidden; background: #414141; border-radius: 6px; }
    .item-name-overlay { position: absolute; inset: auto auto 30px 6px; }
    .download-btn { position: absolute; inset: auto 4px 4px auto; }
    button { border: 0; background: #49784c; color: white; border-radius: 4px; padding: 4px 6px; }
    button:disabled { background: #37603a; }
</style>
<main>
    <section class="group-container" data-group-name="Pattern Pack"><header class="group-header">Pattern Pack<button id="pack" class="download-pack-btn">Download</button></header></section>
    <section class="group-container"><header class="group-header">Ink Pack<button id="ink" class="download-pack-btn">Download</button></header></section>
    <section class="group-container">
        <header class="group-header">Templates</header>
        <div class="psd-pack-list">
            <div class="item-row"><div class="thumb-container"><span class="item-name-overlay">Layout A</span><button id="template" class="download-btn">Download</button></div></div>
            <div class="item-row" id="pair"><div class="thumb-container"><span class="item-name-overlay">Layout B</span><button id="open" class="download-btn">Open</button></div></div>
        </div>
    </section>
</main>
<script>
    const template = document.getElementById('template');
    const pack = document.getElementById('pack');
    const ink = document.getElementById('ink');
    const pair = document.getElementById('pair');
    const openButton = document.getElementById('open');
    const previews = 'https://assets.example.invalid/packs/Pattern/thumbnails/';
    let allImageGroups = {'Pattern Pack': {images: [{name:'Pattern 40.png',
        url:'https://assets.example.invalid/packs/Pattern/original.png', thumbnailUrl:previews + '42.jpg'}]}};
    let authorClicks = 0;
    for (const button of [template, pack, ink]) {
        button.onclick = () => {
            authorClicks++;
            button.disabled = true;
            button.textContent = 'Downloading…';
        };
    }
    const settle = () => new Promise(resolve => setTimeout(resolve, 0));
    const feedback = () => [...document.querySelectorAll('.plugincraft-catalog-download')];
    const label = node => node.querySelector('[role="status"]').textContent;
    const progress = (id, phase, received, total) => document.dispatchEvent(new CustomEvent(
        'plugincraft-asset-progress', {detail: {id, phase, received, total}}
    ));
    const saved = id => document.dispatchEvent(new CustomEvent('plugincraft-asset-saved', {detail: {id, bytes: 100}}));
    const check = (condition, message) => { if (!condition) throw Error(message); };

    async function startTemplate() {
        const before = template.closest('.item-row').getBoundingClientRect();
        const paired = pair.getBoundingClientRect();
        template.click();
        await settle();
        const after = template.closest('.item-row').getBoundingClientRect();
        const node = feedback()[0];
        check(authorClicks === 1 && template.disabled, 'The author handler did not run');
        check(node.previousElementSibling === pair && after.y === before.y && pair.getBoundingClientRect().y === paired.y,
            'Progress moved a tile or broke the template pair');
        check(node.getBoundingClientRect().top >= pair.getBoundingClientRect().bottom - 0.5 &&
            document.documentElement.scrollWidth <= document.documentElement.clientWidth + 1,
            'Progress overlapped the cards or overflowed');
        check(node.querySelector('[role="status"]').getAttribute('aria-atomic') === 'true',
            'The progress message was not announced as one update');
        progress(1, 'loading');
        progress(1, 'receiving', 250, 1000);
        const bar = node.querySelector('progress');
        check(!bar.hidden && bar.value === 250 && bar.max === 1000 && node.textContent.includes('25%'),
            'Progress did not reflect measured bytes');
    }

    async function finishChecks() {
        const node = feedback()[0];
        progress(1, 'receiving', 420000, null);
        check(node.querySelector('progress').hidden && node.textContent.includes('420 kB received'),
            'Unknown total presented as a percentage');
        progress(1, 'ready');
        saved('missing');
        check(label(node) === 'Saving file…', 'An unrelated save changed the status');
        saved(1);
        saved(1);
        check(label(node) === '1 file saved', 'One confirmed save was counted more than once');
        progress(2, 'loading');
        saved(2);
        progress(2, 'receiving', 500, 1000);
        progress(2, 'ready');
        check(label(node) === '2 files saved', 'A delayed progress event overwrote the verified save');
        progress('failure', 'loading');
        progress('failure', 'error');
        progress('failure', 'ready');
        check(label(node).includes('Could not download'), 'The failure was silent');
        template.disabled = false;
        await settle();
        check(!feedback().length, 'The completed button kept its status');
        openButton.click();
        await settle();
        check(!feedback().length, 'Open was mistaken for a download');

        pack.click();
        await settle();
        check(feedback()[0].previousElementSibling === pack.closest('.group-header'), 'Pack status was inside the control row');
        for (let index = 1; index <= 12; index++) {
            check(pluginCraftAllowOptionalPreviewProbe(previews + index + '.jpg'), 'The optional probe budget ended early');
        }
        check(!pluginCraftAllowOptionalPreviewProbe(previews + '13.jpg'), 'Unlisted thumbnail guesses were unbounded');
        check(pluginCraftAllowOptionalPreviewProbe(previews + '42.jpg') &&
            pluginCraftAllowOptionalPreviewProbe(previews + '40.png') &&
            pluginCraftAllowOptionalPreviewProbe(allImageGroups['Pattern Pack'].images[0].url),
            'The speculative budget blocked listed assets or a thumbnail with a matching asset number');
        progress(3, 'loading');
        progress(3, 'receiving', 30, 100);
        ink.click();
        await settle();
        progress(4, 'loading');
        progress(4, 'receiving', 87, 100);
        check(feedback().length === 2 && feedback().every(item => item.querySelector('progress').hidden),
            'Per-file percentages were attributed to simultaneous author jobs');
        pack.remove();
        await settle();
        check(feedback().length === 1, 'Status survived its removed button');
        ink.disabled = false;
        await settle();
        check(!feedback().length, 'Status survived the last re-enabled button');
        check(pluginCraftAllowOptionalPreviewProbe(previews + '13.jpg'), 'A completed download kept its lookup limit');
    }
</script>
"""

@MainActor
func evaluate(_ script: String, in webView: WKWebView) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        webView.callAsyncJavaScript(script, arguments: [:], in: nil, in: .page) { result in
            continuation.resume(with: result.map { _ in () })
        }
    }
}

@MainActor
func run() async throws {
    for width in [228, 350, 540] {
        let frame = CGRect(x: 0, y: 0, width: width, height: 500)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let webView = WKWebView(frame: frame, configuration: configuration)
        window.contentView = webView
        webView.loadHTMLString(catalog, baseURL: nil)
        for _ in 0..<100 {
            if !webView.isLoading { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try await evaluate("await startTemplate()", in: webView)
        if let directory {
            let snapshot = try await webView.takeSnapshot(configuration: nil)
            guard let data = snapshot.tiffRepresentation,
                  let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            try png.write(to: directory.appendingPathComponent("catalog-download-\(width).png"))
        }
        try await evaluate("await finishChecks()", in: webView)
        print("Passed WebKit download feedback checks at \(width)px.")
    }
}

Task { @MainActor in
    do { try await run(); exit(0) }
    catch { print(error as NSError); exit(1) }
}
app.run()
