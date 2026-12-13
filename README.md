# PluginCraft

PluginCraft runs supported Photoshop UXP commands and HTML panels directly from CCX packages. It returns the result to PhotoCraft over its authenticated local control API.

## Quick start on macOS

1. Download `PluginCraft-v0.4.24-Patcher-arm64.zip` from the [latest PluginCraft release](https://github.com/jawaddepp/PluginCraft/releases/latest). Unzip it on an Apple silicon Mac with macOS 13 or newer. Keep this patcher: it can find compatible support for other official PhotoCraft versions automatically.
2. Save your work and quit **PhotoCraft**. Open **PhotoCraft PluginCraft Patcher** and click **Apply Patch**. It detects the exact installed build and uses its bundled support or downloads a matching verified package from PluginCraft's GitHub releases. You can cancel preparation before patching begins. The default target is `/Applications/PhotoCraft.app`; use **Choose App…** for another copy in a folder you can write to.
3. Open **PhotoCraft** at its usual location. Its icon, bundle ID, and settings are preserved. If **Allow Agent Control** is disabled in PhotoCraft under **Preferences → Integrations**, enable it and relaunch PhotoCraft to use PluginCraft.

The patcher verifies the official app and keeps the original bundle in a hidden backup folder next to it. To undo the patch, quit PhotoCraft, open the patcher again, select the same app, and click **Restore**. Restore works offline, including with backups made by earlier patchers. Restore before applying an official PhotoCraft update.

If you use a patcher from PluginCraft 0.4.17 or earlier, download the new patcher once. Keep that copy for later PhotoCraft updates; it can retrieve newly qualified support without replacing the patcher itself.

To update PluginCraft on the same PhotoCraft version, quit PhotoCraft and open the new patcher. Click **Restore** and **Done**. Open the new patcher again and click **Apply Patch** to install the update.

If you've already updated PhotoCraft itself, quit it and open the same patcher. It looks for support matching the new version and executable fingerprint. Each PhotoCraft version has its own backup folder, preserving earlier backups. If support has not passed qualification yet, the patcher explains this and leaves the app unchanged. The small universal download retrieves support online. Larger version-labelled downloads bundle one payload for offline installation and can fetch support for other versions through the same interface.

The v0.4.24 offline package upgrades **Path Blur** with Photoshop-style interactive blue/red canvas controls, curved cubic Bézier streamlines, multiple paths, **Centered Blur**, **End Point Speed**, **Edit Blur Shapes**, **Custom** and **Rear Sync Flash** modes, progressive **Taper**, procedural **Grain** (`Amount`, `Size`, `Roughness`, `Color`, `Highlights`), and Smart Object boundary-clipping fixes for PhotoCraft **0.24.6**, alongside compact Tilt-Shift controls, distortion, laptop panel expansion, and native color-preview rollback. On earlier PhotoCraft versions, the universal patcher retrieves their latest separately qualified package, which may have an earlier PluginCraft version.

Compatibility releases are prepared automatically. The workflow is scheduled to check for a new stable PhotoCraft release every half hour, but GitHub can delay or skip runs for hours. A reviewed integration repair on `main` also triggers qualification; a manual dispatch can start it if GitHub misses the trigger. Discovery and publication use Linux runners, while the native qualification runs on a Mac. The workflow ports the reviewed integration onto the new official source, builds it, and requires automated worker, bridge, dock-layout, installer recovery, signature, and package checks before publication. Source conflicts require a reviewed port; conflicts or failed checks stop publication. Failed build gates are named in the run summary, with conflict paths and a diff in the diagnostics artifact; other validation failures appear in the job log. A qualified payload is still required for each exact build; the universal interface does not guarantee compatibility with an unreleased version.

Terminal, Xcode, and Rust are unnecessary for the graphical patcher. The patcher and modified app use local signatures. If macOS blocks either one and you trust the download, use **System Settings → Privacy & Security → Open Anyway** after the initial open attempt. Restoring puts the original Developer ID–signed app back in place. The release page includes `SHA256SUMS.txt`. [Apple’s first-open instructions](https://support.apple.com/en-us/102445)

### Path Blur (Blur Gallery)

In PhotoCraft 0.24.6, choose **Filter → Blur Gallery → Path Blur…**. The docked right-hand panel provides **Mode** (**Custom** and **Rear Sync Flash**), **Speed** (up to 2000 px), **Taper**, **Centered Blur**, context-sensitive **End Point Speed** (controlling the selected Start or End pin), **Edit Blur Shapes**, multi-path controls, and an expanded **Grain** section (**Amount**, **Size**, **Roughness**, **Color**, **Highlights**). Drag endpoints or the midpoint dot on the canvas to rotate or bend a cubic Bézier blur path, drag on empty canvas to create additional paths, or enable **Edit Blur Shapes** to stretch and steer the red velocity arrows directly on the canvas. Path Blur samples premultiplied alpha across the full output extent without clipping to Smart Object bounds, and works non-destructively with Smart Objects, Smart Filters, Gradient Maps, and Layer Masks.

### Tilt-Shift distortion

In PhotoCraft 0.24.6, choose **Filter → Blur Gallery → Tilt-Shift**. **Distortion** ranges from −100% to +100%: positive values add radial zoom streaks around the pin, and negative values add curved streaks. Zero preserves the original blur. **Symmetric Distortion** applies the effect on both sides of the focus band. When it is off, the lower side is affected; at +90° it is the right side and at −90° it is the left. PhotoCraft wraps the band angle at vertical, which switches that one-sided zone.

The compact control panel stays at the right edge, leaving the live canvas and band handles visible. Blur appears once; **Band position** expands the precise geometry fields when needed. Preview, Cancel and OK stay in the footer. An open native plug-in panel temporarily yields its space while Tilt-Shift is open and returns afterwards without reloading its page. Both distortion controls work with Preview, Cancel, Undo/Redo and Smart Filters saved in native `.pcraft` projects. On very short windows the body scrolls while the footer stays available. The separately qualified PhotoCraft 0.24.5 package retains the earlier control layout. This is PhotoCraft's independently designed distortion renderer, following the signed zoom/spin control convention. It does not claim Photoshop pixel parity.

### Export for social media and the web

In patched PhotoCraft, choose **File → Export → Export for Social & Web…**. This built-in tool exports the complete visible project, including groups and effects. It prepares a separate snapshot and keeps the document, its layers, selection, history, and saved path unchanged.

1. Choose a destination and placement: Instagram, Facebook, Telegram, or Web. Check the pixel dimensions and choose padding, a centre crop, or fitting the complete image. Upscaling is off by default.
2. Choose **Lossless** for PNG or lossless WebP, or **Smaller file** for a smaller JPEG or WebP. Check **Before compression** and **Exported image** to compare the prepared image with a decoded copy of the actual export. The displayed file size is the encoded file's byte count. Large comparison previews are labelled as reduced previews.
3. Expand **Advanced settings** when you need transparency, a background colour, colour-profile options, or a target file size. A target that cannot be reached is reported explicitly. Lossless encoding preserves the prepared raster; resizing, cropping, colour conversion and conversion to a format's supported bit depth can still change the source image.
4. Click **Export…** and choose a file. Preview work runs in the background and can be cancelled. If the source changes, refresh its snapshot before exporting.

With a target file size, **Maximum quality** is the upper bound: JPEG and WebP can search down to quality 1 for a result that fits the target. Inspect the decoded preview before accepting a low quality. Resizing keeps the document's canvas edges, preserving existing transparency without adding a translucent border to an opaque image.

Social presets are export starting points. Upload clients and platforms can resize or recompress images after upload; no export setting guarantees that they will keep the bytes unchanged. Telegram's original-file option should be sent **as a file**, rather than as a photo, to avoid Telegram photo compression. [Telegram's quality options](https://telegram.org/faq#q-how-do-i-send-photos-in-full-quality)

The Instagram feed presets follow its published photo proportions, while story and Facebook portrait presets use practical dimensions informed by Meta's image-ad guidance. Advertising placements and ordinary posts can have different requirements. The selected dimensions remain editable. [Instagram photos](https://help.instagram.com/1631821640426723), [Meta story guidance](https://www.facebook.com/business/ads-guide/update/image/instagram-story/outcome-engagement), [Meta feed guidance](https://www.facebook.com/business/ads-guide/update/image)

The exporter uses PhotoCraft's native PNG, JPEG and WebP encoders. It does not require FFmpeg or a separate installation. Development checks can use FFmpeg independently to inspect and decode generated test exports; FFmpeg is not bundled with the patcher.

### Build a separate app from source

1. Use macOS 13 or newer and install Xcode or the Xcode Command Line Tools with Swift 6. Run `xcode-select --install` if the tools are missing. Install Rust 1.95 or newer and confirm that `cargo --version` works in Terminal. [Install Rust](https://rustup.rs/)
2. Download and extract the source ZIP labelled for your PhotoCraft version from [GitHub Releases](https://github.com/jawaddepp/PluginCraft/releases), then open Terminal in the extracted folder. Newly qualified versions have a `PhotoCraft-<version>-source.zip` in their compatibility release. To get the current source with Git, run:

   ```sh
   git clone --depth 1 https://github.com/jawaddepp/PluginCraft.git
   cd PluginCraft
   ```

3. Build and launch. The first build needs internet access and can take several minutes.

   ```sh
   ./install-native.sh --version 0.24.6
   open "$HOME/Applications/PhotoCraft with PluginCraft.app"
   ```

### Use Filter Archive inside PhotoCraft

1. Open an image in the patched **PhotoCraft**. For a result on a new layer in the same document, select one visible, top-level pixel layer with Normal blending and full opacity and fill. Clear any canvas selection and use a layer without masks, clipping, or styles. On other selections, PluginCraft can open the panel using the visible composite.
2. Choose **Filter → Plug-ins → Open Photoshop CCX…** and select your original `Filter-Archive.ccx`. The panel opens on the right. Sign in to SesoHQ if prompted. PhotoCraft saves a copy of the CCX in its plug-in library. To open it again, choose its name from the same menu entry. Use **Add CCX…** for another plug-in or a newer version. **Remove…** clears the selected saved copy. The patched PhotoCraft and the separate source-built app share the library in `~/Library/Application Support/PluginCraft`. The first time the separate app opens the library, it copies plug-ins saved by earlier versions of that app from its own settings folder. Those earlier copies remain in place.
3. The panel starts in a compact layout. Click the diagonal arrows to put the preview, filters, and settings side by side. On a laptop-sized window, the expanded panel temporarily covers part of the editor; click the same button to return to the compact layout. On a wider window, it stays docked beside the canvas. Click the chevron to collapse the panel and give the canvas more room. The filter catalog’s grid button switches to two columns. In **Rim Light**, drag the light handle in the preview to change its direction.
4. Click **Apply to new layer**. With a supported pixel layer, RGB, Grayscale, CMYK, and Lab documents receive a result layer in the document's colour mode and bit depth. Each Apply is one undo step. PluginCraft keeps the source and earlier results from the same session as hidden layers to preserve transparency. Visible composite previews and Bitmap, Indexed Color, Duotone, and Multichannel documents open the result in a separate unsaved RGB document. Save the document as a PhotoCraft project to keep the layers.

Plugins process a temporary 8-bit RGB copy. The filtered result has the input precision of that copy, even when the destination uses 16 or 32 bits per channel. The embedded panel processes up to 24 million pixels at full resolution. On a larger canvas, PluginCraft can use the selected pixel layer’s region with up to 128 pixels of padding on each side. The panel labels that view **Layer region**. Effects are clipped at the region’s edges, and the result returns to the same position on the original canvas.

When the area the filter needs still exceeds the budget, choose **Open at Reduced Resolution** to process a smaller temporary copy. PhotoCraft restores the result to its original size, with possible loss of fine detail. The budget uses pixel dimensions. PhotoCraft’s own resampling memory budget also applies.

For automatic subject selection on an opaque image, Rim Light uses Apple Vision on macOS 14 or newer. For macOS 13, use a cutout layer with transparency. Get Filter Archive separately from SesoHQ.

### Check source-build compatibility

Run `./install-native.sh --check` to compare your official PhotoCraft version with the bundled source patches. Pass `--app "/path/to/PhotoCraft.app"` to check a different official copy. The source registry pins PhotoCraft 0.23.1, 0.24.1, 0.24.2, 0.24.3, 0.24.4, 0.24.5, and 0.24.6 to immutable upstream commits and patch hashes. The graphical patcher also searches published compatibility releases.

Native workspace checkpoints are included in the 0.24.3, 0.24.4, 0.24.5, and 0.24.6 source integrations. The older source baselines retain the conservative refusal when a discarded preview contains native edits.

The 0.24.3 source integration also restores the canvas pins for Field, Iris, Spin and Tilt-Shift Blur. Enable **View → Show → Edit Pins** to show them; dragging a pin or its handles updates the dialog's geometry fields. Pins belong to the active document's primary canvas. This backports [PhotoCraft's upstream repair #21940](https://github.com/storytold/photocraft/pull/21940) by Dan (Bobderto) and David Mann. Path Blur controls are outside this repair. PhotoCraft 0.24.4 and later include the repair upstream; their PluginCraft patches preserve the official canvas-pin implementation.

To update a separate source-built app, save your work, quit **PhotoCraft with PluginCraft**, and run the installer from the newer PluginCraft source.

### Build from a local PhotoCraft checkout

```sh
git clone --depth 1 --branch v0.24.6 https://github.com/storytold/photocraft.git ../PhotoCraft-PluginCraft &&
test "$(git -C ../PhotoCraft-PluginCraft rev-parse HEAD)" = 3d66f4ef4448acd3ff969884df052d4b8cacf2f7 &&
git -C ../PhotoCraft-PluginCraft apply --check --unidiff-zero "$PWD/NativeHost/PhotoCraft-v0.24.6.patch" &&
git -C ../PhotoCraft-PluginCraft apply --unidiff-zero "$PWD/NativeHost/PhotoCraft-v0.24.6.patch" &&
./build-native.sh ../PhotoCraft-PluginCraft &&
open '.build/PhotoCraft with PluginCraft.app'
```

To package an in-place patch on Apple silicon, build the reference app above and compile the patcher's interface. The packaging step needs only the system `gzip`: format 2 packages carry the complete patched executable as one deterministic gzip member. Published format 1 (bsdiff) packages still install and restore.

```sh
xcrun swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos13.0 -O \
  NativeHost/InPlacePatcher.swift NativeHost/PatchResolver.swift -lz -o .build/PluginCraftPatcher
./make-in-place-patch.sh /Applications/PhotoCraft.app \
  '.build/PhotoCraft with PluginCraft.app' .build/PluginCraftPatcher .build/patcher
```

Run `./Tests/InPlacePatchSmoke.sh /Applications/PhotoCraft.app '.build/patcher/PhotoCraft PluginCraft Patcher.app'` to test failed patch recovery, Apply, and Restore on a disposable copy.

## Standalone PluginCraft app

Requires macOS 13 or newer and PhotoCraft 0.23.1. Building from source requires the Swift 6 toolchain included with Xcode or its command-line tools.

1. Run `./build.sh` and open `.build/PluginCraft.app`.
2. If local control has been disabled in PhotoCraft, enable **Allow agent control** in its integration preferences. Save and quit any regular PhotoCraft session, then choose **Open PhotoCraft** from the PluginCraft menu to start it with the local connection.
3. Select a visible, normal pixel layer in an 8-bit RGB document. Choose **Open CCX Panel…** or **Run CCX Command…** from PluginCraft, or use the equivalent command in PhotoCraft’s **Services** menu. If macOS hides the Service, enable it under **System Settings → Keyboard → Keyboard Shortcuts → Services**. Use the patched editor for the expanded colour-mode workflow.

PluginCraft adds the result above the selected layer and hides the original so semitransparent pixels do not composite twice. With PhotoCraft’s default history settings, undo twice to restore the original state. PhotoCraft’s read and write roots are limited to PluginCraft’s private exchange folder. In the patched and separate PhotoCraft apps, each launch creates its own exchange folder and removes it after PhotoCraft quits, including after a crash. A second running copy keeps its own folder. Use a plain top-level pixel layer without a canvas selection, masks, clipping, or styles.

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

The HTML host supports CCX packages with multiple non-native panels, a 24-megapixel RGBA8 canvas, virtual Photoshop layers and preview writes, and plugin-private settings scoped to the package contents. Use the panel selector in the header to choose a panel. Packages with their own separate mounts can open a companion panel below the main controls, with independent scrolling for each. SesoHQ sign-in uses the manifest-declared vendor HTTPS service through the host. Filter Archive’s Rim Light direction controls and repeated layer output were verified in the embedded panel. For an opaque source image, the host uses Apple Vision on macOS 14 or newer for Rim Light’s subject mask. Other licensed effects may use UXP APIs outside the supported subset.

When a panel declares a UXP flyout menu, its header shows a **Panel menu** button. The menu uses the plug-in’s labels, submenus, check marks, and enabled states. Choosing an item calls the plug-in’s handler for the active panel.

Panel defaults use the system font, colors, compact scrollbars, and keyboard focus outlines. Panels can override these defaults with their own CSS. Everything Pack 1.1.1 also has a layout correction for its catalog tabs, toolbar icons, and template buttons at narrow dock widths. Inside PhotoCraft, **Command+V** and **Control+V** paste into the focused panel. Clicking the canvas returns keyboard control to PhotoCraft.

Panel scripts can also use CommonJS `require` for JavaScript and JSON files bundled in the same CCX. The synchronous loader preloads up to 16 MiB of UTF-8 module sources. Regular HTML script tags can load from the package’s full asset budget. `localStorage` is scoped to the package and persists up to 256 KiB of settings across panel launches.

The UXP storage bridge supports scoped entry URLs, session tokens, and `Folder.getEntries()` for bundled and plug-in data folders. Panels can create data folders and text file entries with `Folder.createEntry()` and read bundled PSD and RAW templates on demand. Panels that declare local file system access can use `getFolder()` to choose a folder in the macOS picker and reopen that folder by file URL. The macOS panel runtime provides `os.platform()` and `os.homedir()`. The home path resolves to the panel's own data directory, including `Library/Application Support`.

Everything Pack uses its own purchase verification and asset service. PluginCraft reuses HTTPS connections and retries a transient asset request once. The Everything Pack 1.1.1 catalog downloads up to two files at a time and shows how many catalog files are saved. If a pack is incomplete, pressing **Download** again fetches only the missing or empty files. Downloads support files up to 64 MiB each. Supplied cover art and thumbnails can finish after the pack is ready. If a saved thumbnail is missing or unreadable, PluginCraft can generate a small preview from the authorized local original.

Validated online previews are cached within the active license session. The cache honors the asset response's freshness settings for up to 24 hours and can reuse previews after restarting PhotoCraft. The public Inspo page opens in an isolated WebKit view with approved manifest domains and retains its scroll position when switching tabs.

In the embedded host, a standalone Place operation inserts a downloaded PNG, JPEG, or PSD as a Smart Object on the original RGB, Grayscale, CMYK, or Lab canvas. Placement works from a reduced or composite panel preview and preserves existing layers. The asset is centered and fits down only when larger than the canvas. One Undo removes the insertion. PNG and JPEG placement retains the original encoded bytes and supports source images up to 67,108,864 pixels. PSD placement supports up to 16,777,216 pixels. The separate Photoshop action to open a downloaded PSD as a new document is unavailable.

HTML panels can also open on group layers, masked layers, multiple layers, a canvas selection, Quick Mask, and documents with no layer selected. If the selection cannot be used as a filter source, PluginCraft labels the panel **Visible composite** and captures the visible canvas. The heading's help text gives the reason, such as an active selection, a hidden layer, a linked Smart Object, or a canvas above the 16,777,216-pixel Smart Object editing limit. Apply opens the filtered snapshot as a separate unsaved RGB document and leaves the original layer stack untouched. Each Apply is one Undo step, including the first Apply. With focus in the embedded panel, ⌘Z and ⇧⌘Z use the editor’s native Undo and Redo; editable text fields keep their own text history. Repeated Apply updates the same result layer while the result is exactly as PluginCraft left it, preserving the result document and its Undo/Redo history. An edited or saved result stays open, and the next Apply opens another document. If PhotoCraft reports a changed source, PluginCraft rechecks the captured pixels while that document is active. Deselecting or expanding a group can continue when the capture is unchanged. A changed capture is refused; reopen the panel to use the current canvas. A changed source on another tab is refused before switching tabs.

Downloaded assets still insert into the original RGB8 document within the placement limits, using PhotoCraft’s usual layer placement rules. When the latest composite result is in front, placing an asset switches back to the original document. From any other tab, switch back to the document where you opened the panel first.

For RGB, Grayscale, and Lab documents, the capture renders the visible layers once in horizontal bands, in the document’s own colour mode, then resizes and converts that single layer. The extra memory is one canvas-sized layer at the document’s bit depth plus one render band of about 128 MB, regardless of the number of layers. In local tests of 8-bit and 16-bit RGB, Grayscale, and Lab documents at full resolution, the capture matched PhotoCraft’s own PNG export within two levels per channel. CMYK documents still convert each layer to RGB before compositing, because compositing on the inks changes the colours of the RGB result. On a 6000 × 4000 test document with 10 or 11 layers, a reduced capture took about 0.5 seconds in 8-bit RGB, 1.2 seconds in 16-bit Grayscale, 5 seconds in 16-bit Lab, and 6 seconds in 16-bit CMYK. PhotoCraft stops responding to input for part of that time. A composite Apply displays rendered pixels and writes no layered PSD. When the panel returns a Smart Object, PluginCraft retains a private native source for the next operation, so repeated Apply uses the same layer kind and settings. This private source does not change the original document or make the rendered result an editable Smart Object after the panel closes.

When an Apply or a placement cannot finish, the panel shows the reason with a **Dismiss** button, even if the plug-in ignores the error. This includes exceptions raised inside the SDK's modal callback before a native command starts. A later wrapper error cannot replace the first native cause, and a late report from an older operation cannot clear the current notice. Examples include an open PhotoCraft dialog or a changed document. The panel keeps its settings, so you can retry. The next operation clears the notice.

Opaque captured images enter the private workspace as ordinary pixel layers, so grouping and moving the capture do not inherit a locked Background from image import. The original editor document is unchanged.

Successful guarded native handoffs request one physical canvas paint, including result replacement, asset placement and result-tab activation. Undo and Redo also request a physical paint after restoring history. Hidden-logic regression tests verify these requests without a screenshot or input forcing the paint; refused guards and replayed commits do not create a continuous paint loop. A fully covered macOS window may keep its WindowServer snapshot until it is uncovered.

Adjustment compatibility validates noninteractive Action Manager metadata, brightness legacy mode, monochrome and RGB channel-mixer rows, and RGB/composite levels. Black & White accepts fractional RGB tint colours through the registered engine command without rounding them to hexadecimal bytes. Unsupported actions, fields and workspace restrictions name the action or refused field. Generic ActionJSON refusals include a bounded outline of descriptor fields and class, reference, property and unit identifiers; other values appear only as JSON types. Background-fill Offset on a group applies to its pixel and Smart Object members in one undoable edit, keeping masks and the layer tree. Groups with nothing to move succeed without adding an edit. Hidden members participate, and an unsupported generated member is refused even when hidden. Regression checks use original synthetic images and descriptors; they do not establish support for every vendor preset.

ActionJSON property reads return detached values. Preparing a preset by changing a returned settings object cannot alter the last successful settings or the workspace snapshot, including when Apply fails. The next successful delivery advances the cached settings.

Background-filled Offset also works on editable Smart Objects in an 8-bit RGB workspace without a pixel selection. It adds a native Offset Smart Filter with transparent exposed edges and preserves the embedded source, placement, existing filters, and Undo/Redo. Native transfer and PSD saving retain the filter for a later Apply. Pixel layers keep their existing background-fill behavior. Unsupported layer kinds are named in the error.

Offset on a group applies to its pixel and Smart Object members, including nested groups, as one undoable edit. Masks stay in place. Locked or unsupported members refuse the whole step without partial changes; an empty or uniform group succeeds without adding a history step.

The application-targeted `showColorPicker` action accepts an sRGB `RGBColor` with numeric red, green (`grain` or `green`), and blue channels from 0 to 255. A native sheet provides a hue wheel with a saturation and brightness plane, current/new color comparison, and precise HSB, RGB and hexadecimal fields. Untouched fractional channels are preserved. Confirming returns independent `color` and `RGBFloatColor` RGB descriptors with fractional 0–255 channels; Cancel returns an error element with `result: -128`. Choosing a color alone does not edit the document or add history. Other color models and alpha are refused.

When both the host and worker advertise history checkpoints, suspended history scopes can discard temporary native edits. Each checkpoint retains the workspace's documents, selections, Smart Object contents and settings through the engine's shared undo storage; restoring it preserves edits made before the scope and discards edits made inside it. Up to 32 checkpoints may be live, and their retained pixels count toward the existing worker memory budget. A discarded color preview can therefore return the chosen color without delivering its temporary edits, then apply that color normally. Scope boundaries follow call order even for queued actions. Discarding a scope also ends its preview-only delivery mode, including for virtual pixel edits. A failed restore or an earlier worker failure still aborts delivery and keeps its original cause. Older hosts or workers and direct asset placement retain the conservative refusal for a discarded native mutation.

ActionJSON layer-name references search from the bottom of the visual stack, including inside groups. Cached property reads follow the same rule as native mutations, so an older preview with a duplicate name cannot intercept an update intended for a lower processing layer. Explicit layer IDs remain exact; PhotoCraft's native command-name lookup keeps its existing rules. This compatibility rule follows a [firsthand duplicate-name report on Adobe's developer forum](https://forums.creativeclouddeveloper.com/t/batchplay-select-layer-doesnt-work-when-multiple-layers-have-the-same-name/2416); extending the same visual order to nested groups is our consistent adapter policy.

Selection refreshes wait until reserved modal operations finish. An intermediate Apply therefore cannot reload older settings over a newer preset choice while more Applies are waiting. Listeners receive the final committed selection, including when a later operation fails.

Each `batchPlay` call also captures its descriptors and options immediately. Later changes to the caller's objects cannot change queued actions or their error policy. Cyclic or unsupported non-JSON values are refused before a native request starts.

A distinct trusted, noninteractive input can prepare a reference to the last committed effect while an earlier Apply is still running. If the host confirms that Apply rebuilt the same editor destination, that reference remains usable for the reserved turn. The binding ends with that turn and is revoked if its reopened root is removed, converted, or reparented. It does not revive stale references in later calls or references to other documents. Generator settings are stored as opaque plug-in JSON: remembered references and paths inside those settings are data, while the action's actual target is still checked.

New user input identified during WebKit event dispatch reads the last completed operation's document, selection, and settings while it waits for its own turn. Temporary document and layer handles do not alias unrelated objects in a later workspace. Expired handles and history controls reject changes before they can affect another operation. The SDK's Spectrum controls preserve the origin of a genuine input only while forwarding that input; replaying an old event does not acquire it. Existing virtual document setup outside a modal operation remains supported.

Calling a checkbox's `click()` method inherits the caller's synchronous input scope, including an absent input origin. Browser-generated input and change events from that activation therefore keep legitimate nested modal calls inside their owner. This scope ends when the synchronous activation returns.

Texturelabs Retratone 1.0.6 activated through its official Verify form inside PhotoCraft. Reopening the package after restarting PhotoCraft retained activation. The original Presets button opens a separate gallery under the main panel. With an 8-bit RGB source at native resolution, Apply creates an editable Smart Object and hides the source underneath it. Move the Scale slider to update the existing object. To resume editing, save as PSD, select the Smart Object after reopening the document, and open the original CCX again.

Undo and Redo within the current panel session can return to an earlier delivered effect and its settings. With that effect selected, the next Apply uses the restored version. An Apply prepared before the panel received the restored state is cancelled before its callback or worker runs; a status notice asks you to choose the preset again. Unrelated edits and documents reopened outside the session still require reopening the panel. After a panel has opened in an editor window, canvas-focused history shortcuts keep working when that panel is hidden, collapsed, or closed. The route follows the keyboard layout's Command-key mapping; text fields keep their own Undo.

While an operation or history synchronization takes longer than 0.35 seconds, a small spinner follows the pointer over the panel's host window. It takes no input and stops on completion, cancellation or failure. It hides outside that window, when another window covers the pointer, and while a dialog waits for input. Reduce Motion keeps the indicator still.

The patched editor runs supported Photoshop Smart Object, layer style, and imaging actions in a disposable native engine session. Its RGB8 workspace supports up to 16,777,216 pixels and 384 MiB per layered result. The guarded handoff uses a private PhotoCraft bundle and updates only the selected effect after the workspace completes. Retratone settings persist in PhotoCraft's PSD metadata.

Retratone's Scale setting below 31 temporarily doubles each halftone layer's width and height. On canvases of about 6 megapixels and larger, the temporary layer could exceed the transform pixel limit in v0.4.10. The workspace now checks the estimated output bytes before allocating a transform and reports the dimensions and memory required when it exceeds the transform budget. It checks resident memory after each action and ends Apply if the worker is over its limit. Loading a large source or running a single action can still cause memory pressure.

Offline replays on a 4096 × 4096 image measured a peak worker memory footprint of about 5.1 GB with Scale below 31. At Scale 31 or higher, the peak fell from 9.3 GB in v0.4.10 to about 5.0 GB. Rendered pixels matched v0.4.10 in cases that already worked and matched a full-resolution reference in the low-Scale cases that previously failed.

When an Apply fails, the notice and the plug-in see the first error, even if the plug-in sends more steps after it. A property PhotoCraft cannot report fails only that request, as in Photoshop. A distinct trusted control input starting a noninteractive Apply waits for the preceding operation, preserving its own settings and pixels in call order. Nested `executeAsModal` calls share their parent's workspace. Interactive input and calls made after input dispatch ends do not provide enough information to distinguish a separate Apply from an awaited nested callback. Those calls can share the running workspace; they do not receive an independent document snapshot per invocation. The runtime also uses a 250 ms idle check when a call arrives during native work. Plug-in authors must sequence independent work explicitly when using these paths. See Adobe's [modal execution contract](https://developer.adobe.com/photoshop/uxp/2022/ps-reference/media/executeasmodal) for nested scopes and interactive mode.

PluginCraft 0.4.6 passed Apply for all 13 Retratone patterns and all 100 built-in presets on an RGB8 test image. The tests also covered editing after reopening a PSD, all three alpha modes on a transparent image, Hide and Show, Pause and Resume, Remove Effect, and Convert to Layers. Remove and Convert preserve the source and can be undone in one step. They close the panel so a new panel opening can capture the resulting selection. Leave Retratone's Single History setting enabled for Convert to Layers. Testing covers one selected effect at a time and does not establish pixel parity with Photoshop.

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

Run `./Tests/CCXSmoke.sh` to test valid and malformed packages. Pass a local `.ccx` path as an optional argument to inspect it in the same run. Run `./Tests/UXPSmoke.sh` to verify direct command execution and `./Tests/PanelSmoke.sh` to verify packaged HTML and exact RGBA output in WebKit. Run `node Tests/PanelNativeActions.cjs` to check Smart Object routing, scoped tokens, pixel exchange, and rollback. Run `node Tests/PanelKeyboardShortcuts.cjs` to check document Undo/Redo routing and text-editing boundaries. The shell tests require Python 3 and Swift 6. The panel test opens a window in the macOS desktop session.

Run `swift Tests/PanelControlLayout.swift` from the repository root to check panel layout and control interactions at widths from 240 to 540 pixels. Pass a directory to save WebKit snapshots.

Run `./Tests/PhotoCraftBridgeSmoke.sh "$HOME/Applications/PhotoCraft with PluginCraft.app/Contents/MacOS/PhotoCraft"` to verify repeated Apply in one session, including after reselecting the source or changing another layer's visibility. The test uses an isolated PhotoCraft session and also verifies that source pixel edits and reopening the same file reject stale output.

Run `./Tests/PhotoCraftHistorySync.sh` for the isolated history-server regression. Pass the patched editor executable as its argument to test actual native Undo/Redo, restored settings, and the next Apply with an empty private support directory. Its generated nested Smart Objects also check exact pixels, editability, and transfer-size parity after Undo and a PSD reopen. `./Tests/EditorPanelDockKeys.sh` checks paired native key routing and text-entry boundaries with an original AppKit fixture. These tests need a macOS desktop session. `./Tests/InPlacePatchFormatSmoke.sh stock-app format2-patcher-app [format1-patcher-app]` checks payload rejection, exact installation and offline Restore on disposable copies without launching the editor.

Run `./Tests/PanelFeedbackLogic.sh` for headless color-entry, cancellation, notice-owner and busy-pointer checks. `node Tests/PanelColorPicker.cjs` and `node Tests/PanelColorPickerIntegration.cjs` check descriptor validation, mixed batches, cancellation and document-history isolation. `node Tests/PanelNativeHistory.cjs` checks native preview rollback, repeated chosen/cancelled colors, nested scopes, pixel writes, Smart Object contents and handle identity against a stateful own host. `./Tests/PanelBusyPointerWindow.sh` exercises the indicator's native child window and needs a desktop session.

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
