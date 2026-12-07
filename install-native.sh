#!/bin/sh
set -eu

usage() {
    cat <<'EOF'
Usage: ./install-native.sh [--app PATH | --version VERSION] [--install-dir DIR] [--check]

Build PhotoCraft with PluginCraft from a supported upstream source release.
The default install folder is ~/Applications. Use the same command to rebuild.

  --app PATH         Read the version from a specific official PhotoCraft.app.
  --version VERSION  Build a supported version without an installed PhotoCraft.
  --install-dir DIR  Install the separate application in this folder.
  --check            Report compatibility and the install path without building.
EOF
}

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$2/Contents/Info.plist" 2>/dev/null; }

source_root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
official_app=
version=
install_dir="$HOME/Applications"
check=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --app|--version|--install-dir)
            [ "$#" -ge 2 ] && [ -n "$2" ] || fail "Missing value for $1."
            case "$1" in
                --app) official_app=$2 ;;
                --version) version=$2 ;;
                --install-dir) install_dir=$2 ;;
            esac
            shift 2
            ;;
        --check) check=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) fail "Unknown option $1. Run ./install-native.sh --help." ;;
    esac
done
[ "$(uname -s)" = Darwin ] || fail "The PluginCraft installer requires macOS."
[ -z "$official_app" ] || [ -z "$version" ] || fail "Choose either --app or --version."

if [ -z "$version" ]; then
    if [ -z "$official_app" ]; then
        official_app=/Applications/PhotoCraft.app
        if [ ! -d "$official_app" ]; then official_app="$HOME/Applications/PhotoCraft.app"; fi
    fi
    [ "$(plist CFBundleIdentifier "$official_app")" = ai.storyteller.photocraft ] ||
        fail "Could not find an official PhotoCraft app at $official_app. Pass --app PATH or --version VERSION."
    version=$(plist CFBundleShortVersionString "$official_app") ||
        fail "Could not read the version from $official_app."
fi

record=$(awk -F '\t' -v selected="$version" '$1 == selected && NF == 4 { print; count++ } END { if (count != 1) exit 1 }' \
    "$source_root/NativeHost/SupportedVersions.tsv") ||
    fail "No reviewed source patch for PhotoCraft $version is bundled here. The graphical PluginCraft patcher checks published compatible builds automatically."
upstream_commit=$(printf '%s\n' "$record" | cut -f 2)
patch_name=$(printf '%s\n' "$record" | cut -f 3)
patch_sha=$(printf '%s\n' "$record" | cut -f 4)
[ "$patch_name" = "PhotoCraft-v$version.patch" ] || fail 'The source compatibility record is invalid.'
patch="$source_root/NativeHost/$patch_name"
[ -r "$patch" ] || fail "The PluginCraft source package is missing the patch for PhotoCraft $version."
[ "$(/usr/bin/shasum -a 256 "$patch" | cut -d ' ' -f 1)" = "$patch_sha" ] || fail 'The bundled source patch failed verification.'
app_name="PhotoCraft with PluginCraft.app"
if [ "$check" -eq 1 ]; then
    printf 'PhotoCraft %s is supported at source commit %s.\nInstall path: %s/%s\n' "$version" "$upstream_commit" "$install_dir" "$app_name"
    exit 0
fi

command -v git >/dev/null || fail "Install Git through the Xcode command-line tools."
command -v cargo >/dev/null && cargo --version >/dev/null ||
    fail "Install Rust 1.95 or newer and add Cargo to PATH."
/usr/bin/xcrun --find swiftc >/dev/null && /usr/bin/xcrun --find clang >/dev/null ||
    fail "Install Xcode or its command-line tools with Swift 6."

# Keep the app swap on one volume and outside any existing .app bundle.
case "$install_dir/" in *.app/*) fail "Choose an install folder outside an application bundle." ;; esac
mkdir -p -- "$install_dir"
install_dir=$(CDPATH= cd -- "$install_dir" && pwd -P)
case "$install_dir/" in *.app/*) fail "Choose an install folder outside an application bundle." ;; esac
destination="$install_dir/$app_name"
assert_replaceable() {
    [ ! -L "$destination" ] || fail "Choose an install folder without an app symlink at $destination."
    [ ! -e "$destination" ] || [ "$(plist CFBundleIdentifier "$destination")" = org.plugincraft.photocraft ] ||
        fail "An unrelated item already exists at $destination."
    executable="$destination/Contents/MacOS/PhotoCraft"
    if [ -f "$executable" ] && /usr/sbin/lsof -t "$executable" >/dev/null 2>&1; then
        fail "Save your work and quit the app at $destination before replacing it."
    fi
}
assert_replaceable

umask 077
stage=$(mktemp -d "$install_dir/.plugincraft-stage.XXXXXXXX")
lock=
backup=
cleanup() {
    if [ -n "$backup" ] && [ -d "$backup/$app_name" ] && [ ! -e "$destination" ] && [ ! -L "$destination" ]; then
        mv "$backup/$app_name" "$destination" || printf 'Previous app is at %s.\n' "$backup/$app_name" >&2
    fi
    if [ -n "$lock" ]; then rmdir "$lock" || :; fi
    rm -rf -- "$stage"
}
trap cleanup 0
trap 'exit 1' HUP INT TERM

checkout="$stage/photocraft"
printf 'Fetching PhotoCraft v%s source…\n' "$version"
git -c advice.detachedHead=false clone --quiet --depth 1 --single-branch --branch "v$version" https://github.com/storytold/photocraft.git "$checkout"
[ "$(git -C "$checkout" rev-parse HEAD)" = "$upstream_commit" ] ||
    fail "The upstream v$version tag did not resolve to the reviewed source commit."
git -C "$checkout" apply --check --unidiff-zero "$patch" ||
    fail "Could not apply the PluginCraft patch to the selected PhotoCraft source."
git -C "$checkout" apply --unidiff-zero "$patch"

# Isolate the native builder's intermediate files from the source tree and other builds.
builder="$stage/plugincraft"
mkdir "$builder"
cp "$source_root/build-native.sh" "$source_root/Info.plist" "$source_root/LICENSE" "$builder/"
cp -R "$source_root/NativeHost" "$source_root/PanelRuntime" "$source_root/Shared" "$source_root/Sources" "$builder/"
staged_app="$stage/$app_name"
# Build-script outputs can contain absolute paths to this temporary checkout.
CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$stage/target}" \
    CARGO_NET_GIT_FETCH_WITH_CLI="${CARGO_NET_GIT_FETCH_WITH_CLI:-true}" \
    PLUGINCRAFT_NATIVE_BUNDLE="$staged_app" "$builder/build-native.sh" "$checkout"
[ "$(plist CFBundleIdentifier "$staged_app")" = org.plugincraft.photocraft ] &&
    [ "$(plist CFBundleShortVersionString "$staged_app")" = "$version" ] ||
    fail "The staged app's identity or version does not match the selected build."
/usr/bin/codesign --verify --deep --strict "$staged_app"

swap_lock="$install_dir/.plugincraft-install.lock"
mkdir "$swap_lock" || fail "Could not lock $install_dir for the app swap."
lock=$swap_lock
assert_replaceable
if [ -d "$destination" ]; then
    backup=$(mktemp -d "$install_dir/.plugincraft-backup.XXXXXXXX")
    mv "$destination" "$backup/$app_name"
fi
mv "$staged_app" "$destination"
printf 'Installed %s\n' "$destination"
if [ -n "$backup" ]; then printf 'Previous build retained at %s\n' "$backup/$app_name"; fi
