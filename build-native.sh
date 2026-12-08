#!/bin/sh
set -eu
cd "$(dirname "$0")"

editor=$(CDPATH= cd -- "${1:-../PhotoCraft-PluginCraft}" && pwd)
version=$(awk '
  /^\[workspace\.package\]$/ { package = 1; next }
  package && /^\[/ { exit }
  package && $1 == "version" && $2 == "=" { gsub(/"/, "", $3); print $3; exit }
' "$editor/Cargo.toml")
case "$version" in
  ''|*[!0-9.]*) printf '%s\n' "Could not read the PhotoCraft release version." >&2; exit 1 ;;
esac
build_number=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' Info.plist)
work="$PWD/.build/native-host"
bundle="${PLUGINCRAFT_NATIVE_BUNDLE:-$PWD/.build/PhotoCraft with PluginCraft.app}"
mkdir -p "$work" "$bundle/Contents/MacOS" "$bundle/Contents/Frameworks" "$bundle/Contents/Resources/PanelRuntime"
target="$(uname -m)-apple-macos13.0"
library="$work/libPluginCraftHost.dylib"
/usr/bin/xcrun clang -arch "$(uname -m)" -mmacosx-version-min=13.0 -c NativeHost/install.c -o "$work/install.o"
/usr/bin/xcrun swiftc -O -swift-version 6 -parse-as-library -emit-library -target "$target" \
  Shared/UXPWire.swift Sources/CCXPackage.swift Sources/PhotoCraftBridge.swift Sources/UXPPanelHost.swift Sources/PanelNetworkPolicy.swift Sources/EditorPanelDock.swift \
  Sources/PanelRemoteWebView.swift Sources/PanelPreviewCache.swift Sources/PanelHTTPTransfer.swift \
  Sources/UXPPixels.swift Sources/NativeActionWorkspace.swift Sources/SavedCCXLibrary.swift Sources/PanelFolderGrants.swift \
  NativeHost/EmbeddedPhotoCraft.swift NativeHost/SavedCCXPicker.swift Sources/PanelColorPicker.swift "$work/install.o" -o "$library" \
  -Xlinker -install_name -Xlinker @rpath/libPluginCraftHost.dylib

(
  cd "$editor"
  export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$editor/target}"
  # The native action worker uses this same binary for every filter update.
  # Keep release optimizations enabled while allowing the compiler to parallelize the build.
  export CARGO_PROFILE_RELEASE_CODEGEN_UNITS="${CARGO_PROFILE_RELEASE_CODEGEN_UNITS:-16}"
  export CARGO_PROFILE_RELEASE_LTO="${CARGO_PROFILE_RELEASE_LTO:-false}"
  if [ -z "${CARGO_ENCODED_RUSTFLAGS:-}${RUSTFLAGS:-}" ]; then
    # Keep local home-directory paths out of distributed binaries.
    export CARGO_ENCODED_RUSTFLAGS="--remap-path-prefix=$HOME=/build"
  fi
  cargo rustc --release --locked -p photocraft --bin photocraft --features plugincraft,heif -- \
    -C "link-arg=-Wl,-needed_library,$library" -C 'link-arg=-Wl,-rpath,@executable_path/../Frameworks'
  cp "$CARGO_TARGET_DIR/release/photocraft" "$bundle/Contents/MacOS/PhotoCraft"
)
cp "$library" "$bundle/Contents/Frameworks/libPluginCraftHost.dylib"
cp PanelRuntime/*.js "$bundle/Contents/Resources/PanelRuntime/"
cp NativeHost/launch.sh "$bundle/Contents/MacOS/PluginCraftLaunch"
chmod +x "$bundle/Contents/MacOS/PluginCraftLaunch"
resources="$bundle/Contents/Resources"
cp LICENSE "$resources/LICENSE-PluginCraft"
cp "$editor/NOTICE" "$editor/LICENSE-MIT" "$editor/LICENSE-APACHE" "$editor/ATTRIBUTION.md" \
  "$editor/assets/fonts/"OFL-*.txt "$editor/assets/icons/"LICENSE-*.txt \
  "$editor/assets/dict/LICENSE-SCOWL.txt" "$editor/crates/algo/data/LICENSE-libfacedetection.txt" \
  "$editor/crates/ui-egui/src/LICENSE-solarized.txt" "$resources/"

cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>PhotoCraft with PluginCraft</string>
  <key>CFBundleDisplayName</key><string>PhotoCraft with PluginCraft</string>
  <key>CFBundleIdentifier</key><string>org.plugincraft.photocraft</string>
  <key>CFBundleExecutable</key><string>PluginCraftLaunch</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>$build_number</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
/usr/bin/plutil -lint "$bundle/Contents/Info.plist"
/usr/bin/codesign --force --sign - "$bundle/Contents/Frameworks/libPluginCraftHost.dylib"
/usr/bin/codesign --force --sign - "$bundle/Contents/MacOS/PhotoCraft"
/usr/bin/codesign --force --sign - "$bundle"
/usr/bin/codesign --verify --deep --strict "$bundle"
printf '%s\n' "$bundle"
