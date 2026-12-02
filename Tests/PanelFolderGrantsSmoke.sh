#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

work=$(mktemp -d "${TMPDIR:-/tmp}/plugincraft-folder-grants.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
cat > "$work/main.swift" <<'SWIFT'
import Foundation

func rejects(_ operation: () throws -> Any) {
    do {
        _ = try operation()
        fatalError("An unapproved folder grant was resolved")
    } catch {}
}

let root = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
let storage = root.appendingPathComponent("Host/Folder Grants")
let picked = root.appendingPathComponent("Selected # %@ 素材", isDirectory: true)
let documents = FileManager.default
try documents.createDirectory(at: picked, withIntermediateDirectories: false)
let first = PanelFolderGrants(directory: storage, fingerprint: "panel-a")
let saved = try first.grant(picked)
let repeated = try first.grant(picked)
precondition(repeated.id == saved.id)

let reopened = PanelFolderGrants(directory: storage, fingerprint: "panel-a")
let restored = try reopened.resolve(id: saved.id)
precondition(restored.root.path == saved.root.path && restored.inode == saved.inode && restored.device == saved.device)
let raw = try reopened.resolve(fileURL: "file:" + saved.root.path)
precondition(raw.0.id == saved.id && raw.1.isEmpty)
let encodedChild = saved.root.appendingPathComponent("A file #%.png").absoluteString
let child = try reopened.resolve(fileURL: encodedChild)
precondition(child.0.id == saved.id && child.1 == "A file #%.png" && encodedChild.contains("%23"))

let rawPrefix = "file:" + saved.root.path
let encodedRoot = saved.root.absoluteString
let encodedPrefix = encodedRoot.hasSuffix("/") ? encodedRoot : encodedRoot + "/"
for rejected in [rawPrefix + "-sibling/file.txt", rawPrefix + "/../file.txt", rawPrefix + "/./file.txt",
                 encodedPrefix + "%2e%2e/file.txt", encodedPrefix + "bad%2fseparator", encodedPrefix + "%00file.txt",
                 "file://example.invalid" + saved.root.path, "https://example.invalid/", "file:////tmp"] {
    rejects { try reopened.resolve(fileURL: rejected) }
}
rejects { try reopened.grant(root) }
rejects { try reopened.grant(storage) }

let other = PanelFolderGrants(directory: storage, fingerprint: "panel-b")
rejects { try other.resolve(id: saved.id) }
rejects { try other.resolve(fileURL: rawPrefix) }

let moved = root.appendingPathComponent("Moved", isDirectory: true)
try documents.moveItem(at: picked, to: moved)
try documents.createDirectory(at: picked, withIntermediateDirectories: false)
rejects { try reopened.resolve(fileURL: rawPrefix) }
if let movedGrant = try? reopened.resolve(id: saved.id) {
    precondition(movedGrant.root.path == moved.path)
}
print("Selected folder grants persist per plug-in and reject traversal, other panels, and replacement folders.")
SWIFT

xcrun swiftc -swift-version 6 -warnings-as-errors -target "$(uname -m)-apple-macos13.0" \
    Sources/PanelFolderGrants.swift "$work/main.swift" -o "$work/check"
"$work/check" "$work"
