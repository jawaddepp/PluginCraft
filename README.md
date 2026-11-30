# PluginCraft

PluginCraft runs supported Photoshop UXP commands and HTML panels directly from CCX packages. Both routes return the result as a new PhotoCraft layer over its authenticated local control API.

## Quick start on macOS

The installer builds a separate **PhotoCraft with PluginCraft** app in `~/Applications`. It fetches and patches PhotoCraft 0.23.1 during the build. Your official PhotoCraft app can stay installed alongside it.

1. Use macOS 13 or newer and install Xcode or the Xcode Command Line Tools with Swift 6. Run `xcode-select --install` if the tools are missing. Install Rust 1.95 or newer and confirm that `cargo --version` works in Terminal. [Install Rust](https://rustup.rs/)
2. Download and extract `PluginCraft-v0.4.0-source.zip` from [GitHub Releases](https://github.com/jawaddepp/PluginCraft/releases/tag/v0.4.0), then open Terminal in the extracted folder. To get the same source with Git, run:

   ```sh
   git clone --branch v0.4.0 --depth 1 https://github.com/jawaddepp/PluginCraft.git
   cd PluginCraft
   ```

3. Build and launch. The first build needs internet access and can take several minutes.

   ```sh
   ./install-native.sh --version 0.23.1
   open "$HOME/Applications/PhotoCraft with PluginCraft.app"
   ```

### Use Filter Archive inside PhotoCraft

1. Open an image in **PhotoCraft with PluginCraft**. Select one visible, top-level pixel layer in an 8-bit RGB document with a canvas up to 4 megapixels. Use Normal blending and full opacity and fill, with no active canvas selection, layer masks, clipping, or styles.
2. Choose **Filter → Plug-ins → Open Photoshop CCX…** and select your original `Filter-Archive.ccx` directly. The panel opens on the right. Sign in to SesoHQ if prompted.
3. Click the diagonal arrows in the dock header for the wide layout. If the preview, filters, and settings are stacked, widen the PhotoCraft window. The filter catalog’s grid button switches to two columns. In **Rim Light**, drag the light handle in the preview to change its direction.
4. Click **Apply to new layer**. The result appears as a new PhotoCraft layer and the original layer is kept with its visibility turned off. Leave the panel open to adjust the filter and apply it again. Toggle the visibility of earlier result layers to compare passes. Save your work as a PhotoCraft project to keep the layers.

For automatic subject selection on an opaque image, Rim Light uses Apple Vision on macOS 14 or newer. For macOS 13, use a cutout layer with transparency. The release contains the installer and source patch. Get Filter Archive separately from SesoHQ.

### Check compatibility or reinstall

Run `./install-native.sh --check` to compare your official PhotoCraft version with the supported patch. Pass `--app "/path/to/PhotoCraft.app"` to check a different official copy. The explicit `--version 0.23.1` install command works even if you have a newer official app or have yet to install one.

To update PluginCraft, save your work, quit **PhotoCraft with PluginCraft**, and run the installer from the newer PluginCraft source. Support for each new PhotoCraft version requires a matching patch.

### Build from a local PhotoCraft checkout

```sh
git clone --depth 1 --branch v0.23.1 https://github.com/storytold/photocraft.git ../PhotoCraft-PluginCraft
git -C ../PhotoCraft-PluginCraft apply --unidiff-zero "$PWD/NativeHost/PhotoCraft-v0.23.1.patch"
./build-native.sh ../PhotoCraft-PluginCraft
open '.build/PhotoCraft with PluginCraft.app'
```

## Standalone PluginCraft app

Requires macOS 13 or newer and PhotoCraft 0.23.1. Building from source requires the Swift 6 toolchain included with Xcode or its command-line tools.

1. Run `./build.sh` and open `.build/PluginCraft.app`.
2. If local control has been disabled in PhotoCraft, enable **Allow agent control** in its integration preferences. Save and quit any regular PhotoCraft session, then choose **Open PhotoCraft** from the PluginCraft menu to start it with the local connection.
3. Select a visible, normal 8-bit RGB pixel layer. Choose **Open CCX Panel…** or **Run CCX Command…** from PluginCraft, or use the equivalent command in PhotoCraft’s **Services** menu. If macOS hides the Service, enable it under **System Settings → Keyboard → Keyboard Shortcuts → Services**.

PluginCraft adds the result above the selected layer and hides the original so semitransparent pixels do not composite twice. With PhotoCraft’s default history settings, undo twice to restore the original state. PhotoCraft’s read and write roots are limited to PluginCraft’s private exchange folder. Use a plain top-level pixel layer without a canvas selection, masks, clipping, or styles.

## Direct UXP command host

The runtime loads a single UTF-8 JavaScript entry file from a Photoshop CCX and supports command registration through `module.exports.commands` or `require("uxp").entrypoints.setup({ commands })`. It exposes one active layer, `core.executeAsModal`, and selected `imaging` methods for same-size RGBA8 edits on a canvas of up to 24 million pixels. Pass the active layer’s ID explicitly to `getPixels` and `putPixels`. Composite and historical reads require additional host support. The JavaScriptCore worker exchanges raw RGBA8 with PluginCraft in a separate macOS `sandbox-exec` process with a 12-second deadline. The worker’s API has no filesystem, network, relative module loader, timers, or UI. HTML panels, native UXP add-ons, and Photoshop’s wider document and automation APIs require additional host support. [Adobe command registration](https://developer.adobe.com/uxp/guides/how-to/add-commands/) · [Photoshop Imaging API](https://developer.adobe.com/photoshop/uxp/2022/ps-reference/media/imaging)

Build the included example and use `.build/Invert.ccx` in **Run CCX Command…**.

```sh
./build.sh
(cd Examples/Invert && zip -j ../../.build/Invert.ccx manifest.json main.js)
```

The command line can run the same CCX on an 8-bit RGB PNG, with an optional final command ID for packages that contain several commands.

```sh
./.build/PluginCraft.app/Contents/MacOS/PluginCraft --run-ccx .build/Invert.ccx input.png result.png
```

## Standalone HTML panels and Filter Archive

Choose **Run Filter Archive…** or **PhotoCraft → Services → PluginCraft: Filter Archive**, then select the original `Filter-Archive.ccx` from your purchase once. PluginCraft opens the original HTML, scripts, and bundled assets in a local WebKit window. Sign in through the panel’s original SesoHQ flow. Apply returns the panel’s result as one PhotoCraft layer. The Affinity package remains available through **Run Filter Archive (Affinity ZIP)…**.

The HTML host supports one non-native panel per CCX, a 4-megapixel RGBA8 canvas, virtual Photoshop layers and preview writes, and plugin-private settings scoped to the package contents. SesoHQ sign-in uses the manifest-declared vendor HTTPS service through the host. Filter Archive’s Rim Light direction controls and repeated layer output were verified in the embedded panel. For an opaque source image, the host uses Apple Vision on macOS 14 or newer for Rim Light’s subject mask. Compatibility with other licensed effects and nested vendor webviews is unverified.

Open a panel with a local PNG to test outside PhotoCraft. Exit status 3 means the panel was closed without applying.

```sh
./.build/PluginCraft.app/Contents/MacOS/PluginCraft --open-ccx-panel /path/to/panel.ccx input.png result.png
```

## Inspect a CCX package

Choose **PluginCraft → Inspect CCX…** from the macOS menu bar. PluginCraft reads the package manifest and shows its Adobe host requirements, entry point types, declared permissions, and available execution route. The inspection does not run the package’s code or install it in Adobe Creative Cloud.

Filter Archive 1.7.0 is recognized and offers **Open Panel…**. Packages that declare native UXP add-ons can be inspected for compatibility.

The same report is available as JSON for development and testing.

```sh
./build.sh
./.build/PluginCraft.app/Contents/MacOS/PluginCraft --inspect-ccx /path/to/plugin.ccx
```

Run `./Tests/CCXSmoke.sh` to test valid and malformed packages. Pass a local `.ccx` path as an optional argument to inspect it in the same run. Run `./Tests/UXPSmoke.sh` to verify direct command execution and `./Tests/PanelSmoke.sh` to verify packaged HTML and exact RGBA output in WebKit. The tests require Python 3 and Swift 6. The panel test opens a window in the macOS desktop session.

Run `./Tests/PhotoCraftBridgeSmoke.sh "$HOME/Applications/PhotoCraft with PluginCraft.app/Contents/MacOS/PhotoCraft"` to verify repeated Apply in one session, including after reselecting the source or changing another layer's visibility. The test uses an isolated PhotoCraft session and also verifies that source pixel edits and reopening the same file reject stale output.

Run `./Tests/UXPBenchmark.sh` to measure the Invert example through the CLI, including PNG decoding and encoding. It reports medians on fixed test images. Use `--large` to include a 6000 × 4000 canvas or pass the executable from another PluginCraft build to measure it with the same inputs.

## Compatibility

| Package or host interface | Status |
| --- | --- |
| SesoHQ Filter Archive 1.7.0 | Direct CCX panel and optional signed Affinity adapter |
| Photoshop `.ccx` / UXP | Manifest inspection and direct execution for a subset of JavaScript imaging commands |
| Photoshop UXP HTML panels | Direct panel hosting with a limited UXP and Photoshop API surface |
| Adobe CEP / ExtendScript | Requires a separate panel host and scripting bridge |
| Native `.8BF` and `.plugin` | Requires a native filter ABI host per OS and CPU architecture |
| PhotoCraft `.wasm` | Authored against PhotoCraft’s own filter ABI. A port requires the filter implementation or an equivalent implementation |

The PhotoCraft bridge handles documents, layers and the exchange directory. Each adapter takes an image and returns the filtered image or cancellation. Future adapters can reuse the same PhotoCraft connection while implementing only the runtime they need. [PhotoCraft control protocol](https://github.com/storytold/photocraft/blob/v0.23.1/docs/control-protocol.md) · [PhotoCraft WebAssembly API](https://github.com/storytold/photocraft/blob/v0.23.1/docs/plugins.md) · [Adobe Photoshop UXP API](https://developer.adobe.com/photoshop/uxp/2021/ps_reference/)

The MIT license covers PluginCraft source. Filter Archive remains SesoHQ software and requires its own license. PluginCraft does not bundle or redistribute it. [SesoHQ Filter Archive](https://sesohq.com/pages/affinity-filter-gallery)
