#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

python3 - "$work" <<'PY'
import json
import sys
from pathlib import Path
from zipfile import ZipFile

work = Path(sys.argv[1])
for filename, package_id, name, version in (
    ('first', 'org.plugincraft.library.first', 'Zeta', '1.0.0'),
    ('update', 'org.plugincraft.library.first', 'Zeta Updated', '2.0.0'),
    ('second', 'org.plugincraft.library.second', 'Alpha', '1.0.0'),
):
    with ZipFile(work / (filename + '.ccx'), 'w') as archive:
        archive.writestr('manifest.json', json.dumps({
            'id': package_id, 'name': name, 'version': version, 'manifestVersion': 5,
            'main': 'index.html', 'host': {'app': 'PS', 'minVersion': '24.0.0'},
            'entrypoints': [{'id': 'panel', 'type': 'panel', 'label': name}],
        }))
        archive.writestr('index.html', '<p>' + name + '</p>')
PY

cat > "$work/main.swift" <<'SWIFT'
import Foundation

let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let store = root.appendingPathComponent("Saved Plug-ins", isDirectory: true)
let library = SavedCCXLibrary(directory: store)
let manager = FileManager.default
let first = root.appendingPathComponent("first.ccx")
let update = root.appendingPathComponent("update.ccx")
let second = root.appendingPathComponent("second.ccx")
let panel = try CCXPackage.loadPanel(first)
let upgradedPanel = try CCXPackage.loadPanel(update)

let empty = try library.entries()
precondition(empty.isEmpty)
try library.save(first, panel: panel)
let initial = try library.entries()
precondition(initial.count == 1 && initial[0].name == "Zeta" && initial[0].version == "1.0.0")
let saved = initial[0].url
let savedBytes = try Data(contentsOf: saved)
let firstBytes = try Data(contentsOf: first)
precondition(savedBytes == firstBytes && saved != first)
let concurrentCopy = root.appendingPathComponent("other-instance.ccx")
try manager.moveItem(at: first, to: concurrentCopy)
let reopened = try CCXPackage.loadPanel(saved)
precondition(reopened.fingerprint == panel.fingerprint)

do {
    try library.save(update, panel: panel)
    fatalError("A changed package was saved under the existing name.")
} catch {
    let retained = try Data(contentsOf: saved)
    precondition(retained == savedBytes)
}
try library.save(update, panel: upgradedPanel)
do {
    _ = try library.load(initial[0])
    fatalError("Opened an update using a stale picker selection.")
} catch {}
do {
    try library.remove(initial[0])
    fatalError("Removed an update using a stale confirmation.")
} catch {}
// Two app instances updating one ID must leave a complete, openable package.
DispatchQueue.concurrentPerform(iterations: 8) { index in
    let isUpdate = index.isMultiple(of: 2)
    try! SavedCCXLibrary(directory: store).save(isUpdate ? update : concurrentCopy, panel: isUpdate ? upgradedPanel : panel)
}
let raced = try library.entries()
precondition(raced.count == 1)
let winner = try library.load(raced[0])
precondition([panel.fingerprint, upgradedPanel.fingerprint].contains(winner.fingerprint))
try library.save(update, panel: upgradedPanel)
try library.save(second, panel: CCXPackage.loadPanel(second))

// A corrupt file and alias in the private directory do not prevent valid plugins from opening.
try Data("bad archive".utf8).write(to: store.appendingPathComponent("broken.ccx"))
try manager.createSymbolicLink(at: store.appendingPathComponent("alias.ccx"), withDestinationURL: update)

let restarted = SavedCCXLibrary(directory: store)
let entries = try restarted.entries()
precondition(entries.map(\.name) == ["Alpha", "Zeta Updated"])
precondition(entries[1].url == saved && entries[1].version == "2.0.0")
let upgraded = try restarted.load(entries[1])
precondition(upgraded.fingerprint == upgradedPanel.fingerprint)

do {
    try SavedCCXLibrary(directory: root.appendingPathComponent("different-library")).remove(entries[1])
    fatalError("A different library accepted a managed entry that it does not own.")
} catch {
    precondition(manager.fileExists(atPath: saved.path))
}
try restarted.remove(entries[1])
let remaining = try restarted.entries()
precondition(remaining.map(\.name) == ["Alpha"] && manager.fileExists(atPath: update.path))
let isolated = SavedCCXLibrary.current()
let isolatedBefore = try isolated.entries()
precondition(isolatedBefore.isEmpty)
try isolated.save(update, panel: upgradedPanel)
let isolatedAfter = try isolated.entries()
precondition(isolatedAfter.map(\.name) == ["Zeta Updated"])
let isolatedDirectory = isolatedAfter[0].url.deletingLastPathComponent()
precondition(isolatedDirectory.path.hasSuffix("/Profile/PluginCraft/Saved Plug-ins"))

// Both launchers set the same support folder, so the in-place and separate apps share one library.
// Plug-ins saved by earlier separate-app builds in its settings folder are imported once.
let shared = root.appendingPathComponent("Support", isDirectory: true)
let legacyProfile = shared.appendingPathComponent("PhotoCraft Host/Settings", isDirectory: true)
let legacyStore = legacyProfile.appendingPathComponent("PluginCraft/Saved Plug-ins", isDirectory: true)
let inPlace = ["PLUGINCRAFT_SUPPORT_DIR": shared.path]
let separate = ["PLUGINCRAFT_SUPPORT_DIR": shared.path, "PHOTOCRAFT_CONFIG_DIR": legacyProfile.path]
try SavedCCXLibrary(directory: legacyStore).save(second, panel: CCXPackage.loadPanel(second))
try SavedCCXLibrary(directory: legacyStore).save(update, panel: upgradedPanel)
// The shared library already has an older Zeta. An import must not replace the user's entry.
try SavedCCXLibrary.current(inPlace).save(concurrentCopy, panel: panel)
func files(_ directory: URL) throws -> [String: Data] {
    var result: [String: Data] = [:]
    for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
        result[name] = try Data(contentsOf: directory.appendingPathComponent(name))
    }
    return result
}
let legacyBefore = try files(legacyStore)
let fromSeparate = try SavedCCXLibrary.current(separate).entries()
precondition(fromSeparate.map { "\($0.name) \($0.version)" } == ["Alpha 1.0.0", "Zeta 1.0.0"], "\(fromSeparate.map(\.name))")
let fromInPlace = try SavedCCXLibrary.current(inPlace).entries()
precondition(fromInPlace.map(\.url) == fromSeparate.map(\.url))
let sharedStore = shared.resolvingSymlinksInPath().appendingPathComponent("Saved Plug-ins").path + "/"
precondition(fromInPlace.allSatisfy { $0.url.path.hasPrefix(sharedStore) }, "\(fromInPlace.map(\.url.path))")
do { let ok = try files(legacyStore) == legacyBefore; precondition(ok, "The import changed the earlier library.") }
do { let ok = try SavedCCXLibrary.current(inPlace).load(fromInPlace[1]).fingerprint == panel.fingerprint; precondition(ok) }
// Removing an imported plug-in is not undone by the next launch of the separate app.
try SavedCCXLibrary.current(separate).remove(fromSeparate[0])
do { let ok = try SavedCCXLibrary.current(separate).entries().map(\.name) == ["Zeta"]; precondition(ok) }
do { let ok = try SavedCCXLibrary.current(inPlace).entries().map(\.name) == ["Zeta"]; precondition(ok) }
do { let ok = try files(legacyStore) == legacyBefore; precondition(ok) }
// Concurrent first launches import once and leave complete packages.
let raceRoot = root.appendingPathComponent("Race", isDirectory: true)
let raceLegacy = raceRoot.appendingPathComponent("Profile", isDirectory: true)
try SavedCCXLibrary(directory: raceLegacy.appendingPathComponent("PluginCraft/Saved Plug-ins")).save(second, panel: CCXPackage.loadPanel(second))
let raceEnvironment = ["PLUGINCRAFT_SUPPORT_DIR": raceRoot.appendingPathComponent("Shared").path, "PHOTOCRAFT_CONFIG_DIR": raceLegacy.path]
DispatchQueue.concurrentPerform(iterations: 6) { _ in
    precondition(try! SavedCCXLibrary.current(raceEnvironment).entries().map(\.name) == ["Alpha"])
}
print("Saved CCX library verified persistence, original bytes, atomic replacement, managed removal, and one library for both launchers with a one-time, non-destructive import.")
SWIFT

xcrun swiftc -swift-version 6 -warnings-as-errors Sources/CCXPackage.swift Sources/SavedCCXLibrary.swift \
    "$work/main.swift" -o "$work/check"
PHOTOCRAFT_CONFIG_DIR="$work/Profile" "$work/check" "$work"
