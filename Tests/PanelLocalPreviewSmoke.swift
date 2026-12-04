// Run from the repository root with swift Tests/PanelLocalPreviewSmoke.swift.
import AppKit
import WebKit

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let config = WKWebViewConfiguration()
config.websiteDataStore = .nonPersistent()

func inject(_ source: String) {
    config.userContentController.addUserScript(WKUserScript(
        source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true
    ))
}

inject("""
globalThis.pluginCraftConfig = {pluginID:'com.sesohq.everythingpack',pluginVersion:'1.1.1'};
Object.defineProperty(globalThis, 'localStorage', {value:{}});
globalThis.fixture = {listed:0, attempted:[], active:0, maximum:0, originals:0};
globalThis.pluginCraftJob = {
    ...pluginCraftConfig,
    panels:[{id:'preview'}], assets:[], permissions:{localFileSystem:'request'},
    async readStorageBytes() { fixture.originals++; throw Error('Original was transferred'); },
    async request(operation, params) {
        if (operation === 'storagePickFolder') {
            return {id:'test-grant', name:'Catalog', nativePath:'/Catalog', url:'file:///Catalog'};
        }
        if (params.grant !== 'test-grant') throw Error('Invalid file scope');
        if (operation === 'storageEntry' && params.path === 'thumbnails') return 'folder';
        if (operation === 'storageList') {
            if (params.path === 'thumbnails') {
                fixture.listed++;
                return [{name:'01.WEBP',kind:'file'}, {name:'03.JPEG',kind:'file'}];
            }
            return Array.from({length:11}, (_, index) => ({name:'Image ' + (index + 1) + '.png', kind:'file'}));
        }
        if (operation === 'storagePreview') {
            fixture.attempted.push(params.path);
            fixture.maximum = Math.max(fixture.maximum, ++fixture.active);
            await new Promise(resolve => setTimeout(resolve, 10));
            fixture.active--;
            if (params.path === 'thumbnails/03.JPEG' || params.path === 'Image 11.png') throw Error('Corrupt image');
            return {base64:'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg=='};
        }
        throw Error('Unexpected operation: ' + operation);
    }
};
""")
for file in ["presentation", "uxp"] {
    inject(try String(contentsOfFile: "PanelRuntime/\(file).js", encoding: .utf8))
}

let html = """
<!doctype html><meta charset="utf-8">
<style>
    .group-content { display:grid; grid-template-columns:1fr 1fr; height:245px; overflow:auto; }
    .thumb-container { height:110px; position:relative; }
    img.thumb { width:100%; height:100%; object-fit:contain; }
</style>
<section data-group-name="Catalog"><div class="group-content"></div></section>
<script>
const storage = require('uxp').storage;
const previewMap = new WeakMap();
let directory;
const group = document.querySelector('.group-content');
const placeholder = 'data:image/svg+xml,<svg xmlns="http://www.w3.org/2000/svg" width="5" height="5"/>';
async function getLocalPackFolder() { return directory; }
async function loadThumbnailImage() { throw new ReferenceError("Can't find variable: requestKey"); }
const delay = () => new Promise(resolve => setTimeout(resolve, 40));
const ready = async (check, label) => {
    for (let attempt = 0; attempt < 75; attempt++) {
        if (check()) return;
        await delay();
    }
    throw Error('Preview did not finish: ' + label + ' (' + JSON.stringify(fixture) + ')');
};
function installTile(entry) {
    const box = document.createElement('div');
    box.className = 'thumb-container';
    const img = document.createElement('img');
    img.className = 'thumb';
    img.alt = entry.name;
    img.dataset.isLocalFile = 'true';
    img.dataset.loaded = '0';
    img.src = placeholder;
    previewMap.set(img, entry);
    box.append(img);
    group.append(box);
    // Mirror the pack's scheduled full-file fallback and reopen check.
    setTimeout(() => {
        if (img.dataset.loaded !== '1' || !img.dataset.blobUrl) {
            entry.read({format:storage.formats.binary}).catch(() => {});
        }
    }, 0);
}
async function verify() {
    directory = await storage.localFileSystem.getFolder();
    for (const entry of await directory.getEntries()) installTile(entry);
    const thumbnails = [...document.querySelectorAll('img.thumb')];
    const loaded = card => card.complete && card.naturalWidth === 1 && card.src.startsWith('blob:');
    await ready(() => loaded(thumbnails[0]) && loaded(thumbnails[2]), 'initial tiles');
    if (fixture.attempted.includes('Image 1.png') || !fixture.attempted.includes('thumbnails/01.WEBP') ||
        !fixture.attempted.includes('thumbnails/03.JPEG') || !fixture.attempted.includes('Image 3.png')) {
        throw Error('The saved thumbnail preference or corrupt-thumbnail fallback failed');
    }
    if (fixture.attempted.includes('Image 11.png')) throw Error('Loaded a distant off-screen thumbnail');
    for (const card of thumbnails) {
        group.scrollTop += card.getBoundingClientRect().top - group.getBoundingClientRect().top;
        await ready(() => loaded(card) || card.hasAttribute('data-plugincraft-preview-failed'), card.alt);
    }
    if (thumbnails.slice(0, -1).some(card => !loaded(card)) ||
        thumbnails.at(-1).nextElementSibling?.textContent !== 'Preview unavailable') {
        throw Error('Unexpected blank or failed tile');
    }
    const first = thumbnails[0];
    const retiredURL = first.src;
    group.scrollTop = 0;
    first.src = placeholder;
    first.dataset.loaded = '0';
    delete first.dataset.blobUrl;
    await ready(() => loaded(first) && first.src !== retiredURL, 'reopened tile');
    if (fixture.listed !== 1 || fixture.originals || fixture.maximum !== 2) {
        throw Error('Preview listing or transfer bounds were not respected');
    }
    let denied = false;
    try { await pluginCraftReadLocalPreview({url:'file:///ungranted.png'}); } catch { denied = true; }
    if (!denied) throw Error('A non-host file entry fetched a preview');
    const remoteBox = document.createElement('div');
    remoteBox.className = 'thumb-container';
    const remote = document.createElement('img');
    remote.className = 'thumb';
    remote.src = placeholder;
    remote.dataset.loaded = 'loading';
    remoteBox.append(remote);
    group.append(remoteBox);
    await ready(() => remote.complete, 'remote placeholder');
    let stopped;
    await loadThumbnailImage(remote, 'https://example.invalid/preview.png', {unobserve(image) { stopped = image; }});
    if (stopped !== remote || remote.dataset.loaded !== '0' ||
        remote.nextElementSibling?.textContent !== 'Preview unavailable') {
        throw Error('A failed remote preview stayed in the loading state');
    }
    return 'PASS';
}
</script>
"""

@MainActor
func verify() async throws {
    let frame = CGRect(x: 0, y: 0, width: 350, height: 360)
    let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
    let web = WKWebView(frame: frame, configuration: config)
    window.contentView = web
    web.loadHTMLString(html, baseURL: nil)
    for _ in 0..<200 {
        if !web.isLoading { break }
        try await Task.sleep(nanoseconds: 50_000_000)
    }
    let result = try await web.callAsyncJavaScript("return await verify();", arguments: [:], in: nil, contentWorld: .page)
    guard result as? String == "PASS" else { throw CocoaError(.validationMissingMandatoryProperty) }
    print("Catalog previews loaded while scrolling, recovered corrupt saved previews, and cleared failed remote loading state.")
}

Task { @MainActor in
    do { try await verify(); exit(0) }
    catch { print(error as NSError); exit(1) }
}
app.run()
