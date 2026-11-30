# PluginCraft

PluginCraft runs a subset of Photoshop UXP commands directly from CCX packages and supports SesoHQ Filter Archive 1.7.0 through the vendor’s signed panel. Both routes return the result as a new PhotoCraft layer over its authenticated local control API.

## Run locally

Requires macOS 13 or newer and PhotoCraft 0.23.1. Building from source requires the Swift 6 toolchain included with Xcode or its command-line tools.

1. Run `./build.sh` and open `.build/PluginCraft.app`.
2. If local control has been disabled in PhotoCraft, enable **Allow agent control** in its integration preferences. Save and quit any regular PhotoCraft session, then choose **Open PhotoCraft** from the PluginCraft menu to start it with the local connection.
3. Select a visible, normal 8-bit RGB pixel layer. Choose **PhotoCraft → Services → PluginCraft: Run CCX Command…** or **Run CCX Command…** from the PluginCraft menu bar item. Choose your CCX and select a command if the package contains several. If macOS hides the Service, enable it under **System Settings → Keyboard → Keyboard Shortcuts → Services**.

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

## Filter Archive

Filter Archive’s CCX declares an HTML panel. Use **Choose Filter Archive ZIP…** once with `Filter-Archive-for-Affinity.zip` from your purchase, then choose **Run Filter Archive…** or **PhotoCraft → Services → PluginCraft: Filter Archive**. PluginCraft verifies and runs the signed vendor panel as a separate process. Sign in there if prompted, then apply the filter.

## Inspect a CCX package

Choose **PluginCraft → Inspect CCX…** from the macOS menu bar. PluginCraft reads the package manifest and shows its Adobe host requirements, entry point types, declared permissions, and available execution route. The inspection does not run the package’s code or install it in Adobe Creative Cloud.

Filter Archive 1.7.0 is recognized and offers **Choose Companion ZIP…**. The signed macOS panel from your purchase still does the filtering. Other CCX packages can be inspected, including packages that declare native UXP add-ons.

The same report is available as JSON for development and testing.

```sh
./build.sh
./.build/PluginCraft.app/Contents/MacOS/PluginCraft --inspect-ccx /path/to/plugin.ccx
```

Run `./Tests/CCXSmoke.sh` to test valid and malformed packages. Pass a local `.ccx` path as an optional argument to inspect it in the same run. Run `./Tests/UXPSmoke.sh` to verify direct execution, RGBA output, failure handling, and the deadline. The tests require Python 3 and Swift 6.

Run `./Tests/UXPBenchmark.sh` to measure the Invert example through the CLI, including PNG decoding and encoding. It reports medians on fixed test images. Use `--large` to include a 6000 × 4000 canvas or pass the executable from another PluginCraft build to measure it with the same inputs.

## Compatibility

| Package or host interface | Status |
| --- | --- |
| SesoHQ Filter Archive for Affinity 1.7.0, signed macOS panel | First adapter |
| Photoshop `.ccx` / UXP | Manifest inspection and direct execution for a subset of JavaScript imaging commands |
| Adobe CEP / ExtendScript | Requires a separate panel host and scripting bridge |
| Native `.8BF` and `.plugin` | Requires a native filter ABI host per OS and CPU architecture |
| PhotoCraft `.wasm` | Authored against PhotoCraft’s own filter ABI. A port requires the filter implementation or an equivalent implementation |

The PhotoCraft bridge handles documents, layers and the exchange directory. Each adapter takes an image and returns the filtered image or cancellation. Future adapters can reuse the same PhotoCraft connection while implementing only the runtime they need. [PhotoCraft control protocol](https://github.com/storytold/photocraft/blob/v0.23.1/docs/control-protocol.md) · [PhotoCraft WebAssembly API](https://github.com/storytold/photocraft/blob/v0.23.1/docs/plugins.md) · [Adobe Photoshop UXP API](https://developer.adobe.com/photoshop/uxp/2021/ps_reference/)

The MIT license covers PluginCraft source. Filter Archive remains SesoHQ software and requires its own license. PluginCraft does not bundle or redistribute it. [SesoHQ Filter Archive](https://sesohq.com/pages/affinity-filter-gallery)
