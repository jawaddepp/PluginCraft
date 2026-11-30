# PluginCraft

PluginCraft brings supported Photoshop-era filters into a PhotoCraft workflow. The first adapter runs SesoHQ Filter Archive 1.7.0 on macOS through the vendor’s signed panel and returns the result as a new PhotoCraft layer. The filter opens in its own window. Image exchange runs automatically over PhotoCraft’s authenticated local control API.

## Run locally

Requires macOS 13 or newer, PhotoCraft 0.23.1, and your original `Filter-Archive-for-Affinity.zip` from SesoHQ. Building from source requires the Swift 6 toolchain included with Xcode or its command-line tools.

1. Run `./build.sh` and open `.build/PluginCraft.app`.
2. From the PluginCraft menu in the macOS menu bar, choose **Choose Filter Archive ZIP** once. If local control has been disabled in PhotoCraft, enable **Allow agent control** in PhotoCraft’s integration preferences. Save and quit any regular PhotoCraft session, then choose **Open PhotoCraft** from the PluginCraft menu to start it with the local connection.
3. Select a visible, normal 8-bit RGB pixel layer in PhotoCraft. Choose **PhotoCraft → Services → PluginCraft: Filter Archive** or **Run Filter Archive** from the PluginCraft menu bar item. If macOS hides the Service, enable it under **System Settings → Keyboard → Keyboard Shortcuts → Services**.
4. Sign in in the vendor panel if prompted, then apply the filter. PhotoCraft adds the result above the selected layer and hides the original so semitransparent pixels do not composite twice. With PhotoCraft’s default history settings, undo twice to restore the original state.

Use the bundled installer ZIP for this version. PluginCraft extracts and verifies the vendor panel locally, and starts it as a separate process. PhotoCraft’s read and write roots are limited to PluginCraft’s private exchange folder. The original layer stays editable. Selection-dependent, masked, styled, grouped, or otherwise composited layers are outside the first adapter’s scope.

## Inspect a CCX package

Choose **PluginCraft → Inspect CCX…** from the macOS menu bar. PluginCraft reads the package manifest and shows its Adobe host requirements, entry point types, declared permissions, and available execution route. The inspection does not run the package’s code or install it in Adobe Creative Cloud.

Filter Archive 1.7.0 is recognized and offers **Choose Companion ZIP…**. The signed macOS panel from your purchase still does the filtering. Other CCX packages can be inspected, including packages that declare native UXP add-ons.

The same report is available as JSON for development and testing.

```sh
./build.sh
./.build/PluginCraft.app/Contents/MacOS/PluginCraft --inspect-ccx /path/to/plugin.ccx
```

Run `./Tests/CCXSmoke.sh` to test valid and malformed synthetic packages. Pass a local `.ccx` path as an optional argument to inspect it in the same test run. The tests require Python 3 and Swift 6.

## Compatibility

| Package or host interface | Status |
| --- | --- |
| SesoHQ Filter Archive for Affinity 1.7.0, signed macOS panel | First adapter |
| Photoshop `.ccx` / UXP | Manifest inspection and execution-route detection. General execution requires a UXP runtime and Photoshop API implementation |
| Adobe CEP / ExtendScript | Requires a separate panel host and scripting bridge |
| Native `.8BF` and `.plugin` | Requires a native filter ABI host per OS and CPU architecture |
| PhotoCraft `.wasm` | Authored against PhotoCraft’s own filter ABI. A port requires the filter implementation or an equivalent implementation |

The PhotoCraft bridge handles documents, layers and the exchange directory. Each adapter takes an image and returns the filtered image or cancellation. Future adapters can reuse the same PhotoCraft connection while implementing only the runtime they need. [PhotoCraft control protocol](https://github.com/storytold/photocraft/blob/v0.23.1/docs/control-protocol.md) · [PhotoCraft WebAssembly API](https://github.com/storytold/photocraft/blob/v0.23.1/docs/plugins.md) · [Adobe Photoshop UXP API](https://developer.adobe.com/photoshop/uxp/2021/ps_reference/)

The MIT license covers PluginCraft source. Filter Archive remains SesoHQ software and requires its own license. PluginCraft does not bundle or redistribute it. [SesoHQ Filter Archive](https://sesohq.com/pages/affinity-filter-gallery)
