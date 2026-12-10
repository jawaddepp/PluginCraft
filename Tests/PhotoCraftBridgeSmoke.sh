#!/bin/sh
set -eu

if [ "$#" -ne 1 ] || [ ! -x "$1" ]; then
    printf '%s\n' "Usage: $0 '/path/to/PhotoCraft with PluginCraft.app/Contents/MacOS/PhotoCraft'" >&2
    exit 2
fi
case "$1" in
    /*) editor=$1 ;;
    *) editor=$PWD/$1 ;;
esac
cd "$(dirname "$0")/.."

python3 - "$editor" <<'PY'
import hashlib
import hmac
import json
import os
from pathlib import Path
import secrets
import select
import socket
import socketserver
import struct
import subprocess
import sys
import tempfile
import threading
import time
import zlib


HARNESS = r'''
import CryptoKit
import Foundation

let args = CommandLine.arguments
if let timeout = ProcessInfo.processInfo.environment["PLUGINCRAFT_TEST_REPLY_TIMEOUT"].flatMap(Int.init) {
    PhotoCraftBridge.replyTimeout = timeout
}

/// Runs a Smart Object conversion in a composite workspace, as a Photoshop panel's Apply does.
/// The render-only finish keeps a private editable source without writing a discarded PSD.
func compositeWorkerApply(_ session: PhotoCraftBridge.LayerSession, executable: URL, conversions: Int = 1, invert: Bool = false) throws -> JSONValue {
    let source = session.actionSource()
    let worker = try NativeActionWorkspace(executable: executable, source: source)
    _ = try worker.perform([:], command: "begin")
    if source.layerIndex != nil {
        _ = try worker.perform(["descriptor": .object(["_obj": .string("placedLayerConvertToLayers")])], command: "step")
    }
    if invert {
        _ = try worker.perform(["descriptor": .object(["_obj": .string("invert")])], command: "step")
    }
    for _ in 0..<conversions {
        _ = try worker.perform(["descriptor": .object(["_obj": .string("newPlacedLayer")])], command: "step")
    }
    // Benchmarks compare the earlier finish, which also wrote a discarded PSD.
    let legacy = ProcessInfo.processInfo.environment["PLUGINCRAFT_BENCH_LEGACY_FINISH"] == "1"
    let started = Date()
    let result = try worker.perform(legacy ? ["preferLayeredResult": .boolean(false)] : ["renderOnly": .boolean(true), "retainEditableSource": .boolean(true)], command: "finish")
    let finish = Date().timeIntervalSince(started)
    guard let rendered = result.renderedFile, legacy || (result.editableResult != nil && result.releasedResult == nil) else {
        preconditionFailure("The composite finish did not retain its editable workspace.")
    }
    let written = try FileManager.default.contentsOfDirectory(atPath: rendered.deletingLastPathComponent().path)
    precondition(legacy || (!written.contains("result.psd") && written.contains("result.pcraft")), "\(written)")
    let delivered = Date()
    let value = try session.applyNative(result)
    precondition(session.editorDestinationKey() == nil)
    FileHandle.standardError.write(Data(String(format: "timing finish=%.3f deliver=%.3f\n", finish, Date().timeIntervalSince(delivered)).utf8))
    return value
}

func requireCompositeResult(_ value: JSONValue) {
    if case .boolean(true) = value { return }
    if case .object(let outcome) = value, outcome["editableLayer"] != nil || outcome["capturedSource"] != nil { return }
    preconditionFailure("Expected a separate RGB result.")
}

func placeAsset(_ session: PhotoCraftBridge.LayerSession, file: URL) throws -> JSONValue {
    try session.placeAsset(.init(path: file.lastPathComponent, data: Data(contentsOf: file), immutable: false))
}

func compositeSession(_ bridge: PhotoCraftBridge, maxPixels: Int) throws -> PhotoCraftBridge.LayerSession {
    do {
        return try bridge.prepareLayer(filterName: "Composite Test", maxPixels: maxPixels,
                                       allowsEditable: true, allowsCompositePreview: true)
    } catch let resolution as ReducedFilterResolution {
        return try bridge.prepareLayer(filterName: "Composite Test", maxPixels: maxPixels, approvedReduction: resolution,
                                       allowsEditable: true, allowsCompositePreview: true)
    }
}

func say(_ line: String) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }

func digest(_ file: URL) throws -> String {
    let pixels = try UXPPixels(input: file)
    return "\(pixels.width)x\(pixels.height):" + SHA256.hash(data: pixels.rgba).map { String(format: "%02x", $0) }.joined()
}

do {
    if args[1] == "--reply-numbers" {
        let data = Data("[9223372036854775808,9223372036854775807,true]".utf8)
        guard case .array(let values) = try JSONValue(foundation: JSONSerialization.jsonObject(with: data)),
              values.count == 3, case .number(let wide) = values[0],
              wide == 9_223_372_036_854_775_808.0,
              case .integer(Int64.max) = values[1], case .boolean(true) = values[2] else {
            preconditionFailure("Parsed worker replies changed the type or sign of a number.")
        }
    } else if args[1] == "--digest" {
        say(try digest(URL(fileURLWithPath: args[2])))
    } else if args[1] == "--read-result" || args[1] == "--sample-center" {
        let pixels = try UXPPixels(input: URL(fileURLWithPath: args[2]))
        if args[1] == "--read-result" { precondition(pixels.width == 1 && pixels.height == 1) }
        let start = ((pixels.height / 2) * pixels.width + pixels.width / 2) * 4
        print(pixels.rgba[start..<start + 4].map(String.init).joined(separator: ","))
    } else {
        let bridge = PhotoCraftBridge(port: UInt16(args[1])!, tokenFile: URL(fileURLWithPath: args[2]),
                                      workspace: URL(fileURLWithPath: args[3]))
        if args.count > 4, args[4] == "--composite-open" {
            let session = try bridge.prepareLayer(filterName: "Composite Test", maxPixels: 24_000_000,
                                                  allowsEditable: true, allowsCompositePreview: true)
            precondition(session.usesComposite && session.sourceContext?.label == "Visible composite")
            precondition(session.actionSource().layerIndex == nil)
            let pixels = try UXPPixels(input: session.input)
            let center = ((pixels.height / 2) * pixels.width + pixels.width / 2) * 4
            let sample = pixels.rgba[center..<center + 4].map(String.init).joined(separator: ",")
            FileHandle.standardOutput.write(Data((sample + "\n").utf8))
            if args.count > 5 {
                guard readLine() == "apply" else { exit(3) }
                requireCompositeResult(try compositeWorkerApply(session, executable: URL(fileURLWithPath: args[5])))
            }
        } else if args.count > 4, args[4] == "--composite-capture" {
            // Prepare only, for capture timing and interrupted-handoff cleanup.
            let started = Date()
            let session = try compositeSession(bridge, maxPixels: Int(args[5])!)
            let pixels = try UXPPixels(input: session.input)
            let center = ((pixels.height / 2) * pixels.width + pixels.width / 2) * 4
            say("\(pixels.width)x\(pixels.height) " + pixels.rgba[center..<center + 4].map(String.init).joined(separator: ","))
            say(String(format: "capture %.3f", Date().timeIntervalSince(started)))
        } else if args.count > 4, args[4] == "--composite-session" {
            // An interactive panel session: each line is one operation, and a failure keeps the session.
            let executable = URL(fileURLWithPath: args[5])
            let session = try compositeSession(bridge, maxPixels: args.count > 6 ? Int(args[6])! : 24_000_000)
            precondition(session.usesComposite && session.actionSource().layerIndex == nil)
            let pixels = try UXPPixels(input: session.input)
            let center = ((pixels.height / 2) * pixels.width + pixels.width / 2) * 4
            say(pixels.rgba[center..<center + 4].map(String.init).joined(separator: ","))
            say(session.sourceContext.map { "\($0.label)|\($0.help)" } ?? "none")
            sessionLoop: while let line = readLine() {
                let words = line.split(separator: " ", maxSplits: 1).map(String.init)
                do {
                    switch words.first {
                    case "apply", "apply-invert":
                        let conversions = words.count > 1 ? Int(words[1])! : 1
                        requireCompositeResult(try compositeWorkerApply(session, executable: executable, conversions: conversions,
                                                                       invert: words.first == "apply-invert"))
                    case "digest":
                        say(try digest(session.input))
                        continue
                    case "commit":
                        try FileManager.default.copyItem(at: session.input, to: session.output)
                        try session.apply()
                    case "place":
                        guard case .object(let outcome) = try placeAsset(session, file: URL(fileURLWithPath: words[1])),
                              case .boolean(true) = outcome["placedAsset"] else { preconditionFailure() }
                    case "quit":
                        // Return so the session releases its private folder.
                        break sessionLoop
                    default:
                        exit(3)
                    }
                    say("ok")
                } catch {
                    say("error: " + error.localizedDescription)
                }
            }
        } else if args.count > 4, args[4] == "--destination-identity" {
            let executable = URL(fileURLWithPath: args[5])
            let session = try bridge.prepareLayer(filterName: "Destination Identity", allowsEditable: true)
            precondition(session.editorDestinationKey() == nil)
            var firstKey: String?
            for turn in 0..<3 {
                let worker = try NativeActionWorkspace(executable: executable, source: session.actionSource())
                _ = try worker.perform([:], command: "begin")
                if turn > 0 {
                    _ = try worker.perform(["descriptor": .object(["_obj": .string("placedLayerConvertToLayers")])], command: "step")
                }
                _ = try worker.perform(["descriptor": .object(["_obj": .string("newPlacedLayer")])], command: "step")
                let result = try worker.perform(["preferLayeredResult": .boolean(true)], command: "finish")
                guard case .object(let outcome) = try session.applyNative(result),
                      case .object(let metadata) = outcome["editableLayer"],
                      case .string(let key) = metadata["editorDestinationKey"], UUID(uuidString: key) != nil else {
                    preconditionFailure("Expected an acknowledged editor destination.")
                }
                precondition(key == session.editorDestinationKey())
                if let firstKey { precondition(key == firstKey) } else { firstKey = key }
            }
            // A newly captured editing session must not authenticate references from the old panel.
            let reopened = try bridge.prepareLayer(filterName: "New Destination Session", allowsEditable: true)
            precondition(reopened.editorDestinationKey() != nil && reopened.editorDestinationKey() != firstKey)
            let worker = try NativeActionWorkspace(executable: executable, source: reopened.actionSource())
            _ = try worker.perform([:], command: "begin")
            _ = try worker.perform(["descriptor": .object(["_obj": .string("placedLayerConvertToLayers")])], command: "step")
            let released = try worker.perform(["releaseLayers": .boolean(true), "preferLayeredResult": .boolean(true)], command: "finish")
            guard case .object(let outcome) = try reopened.applyNative(released),
                  case .boolean(true) = outcome["releasedLayers"] else { preconditionFailure("Expected released layers.") }
            precondition(reopened.editorDestinationKey() == nil)
        } else if args.count > 4, args[4] == "--editable" {
            let executable = URL(fileURLWithPath: args[5])
            let revision = Int64(args[6])!
            let session = try bridge.prepareLayer(filterName: "Editable Test", allowsEditable: true)
            let source = session.actionSource()
            precondition((source.layerIndex != nil) == (revision > 1))
            if revision == 1 {
                let flatWorker = try NativeActionWorkspace(executable: executable, source: source)
                _ = try flatWorker.perform([:], command: "begin")
                let flat = try flatWorker.perform(["preferLayeredResult": .boolean(true)], command: "finish")
                precondition(flat.renderedFile?.pathExtension == "png" && flat.editableResult == nil)
            }
            let worker = try NativeActionWorkspace(executable: executable, source: source)
            let opened = try worker.perform([:], command: "begin")
            if revision > 1 {
                let layer = try NativeActionWorkspace.EditableLayer(state: opened.result?.state)
                if case .object(let settings) = layer.generatorSettings,
                   case .integer(let prior) = settings["revision"] {
                    precondition(prior == revision - 1)
                } else {
                    preconditionFailure("Saved generator settings were lost.")
                }
            } else {
                _ = try worker.perform(["descriptor": .object(["_obj": .string("newPlacedLayer")])], command: "step")
            }
            _ = try worker.perform(["descriptor": .object([
                "_obj": .string("set"),
                "_target": .array([
                    .object(["_ref": .string("property"), "_property": .string("generatorSettings")]),
                    .object(["_ref": .string("layer"), "_enum": .string("ordinal"), "_value": .string("targetEnum")])
                ]),
                "to": .object(["_obj": .string("generatorSettings"), "revision": .integer(revision)])
            ])], command: "step")
            if revision < 3 {
                let prefersLayers = revision == 2
                let result = try worker.perform(["preferLayeredResult": .boolean(prefersLayers)], command: "finish")
                precondition(result.editableResult?.source.file.pathExtension == (prefersLayers ? "pcraft" : "psd"))
                precondition((result.renderedFile == nil) == prefersLayers)
                guard case .object = try session.applyNative(result) else { preconditionFailure("Expected an editable result.") }
            }
        } else if args.count > 4, args[4] == "--place-asset" {
            let file = URL(fileURLWithPath: args[5])
            let composite = args.contains("--composite-selection")
            let session = try bridge.prepareLayer(filterName: "Placement Test", allowsEditable: true,
                                                  allowsCompositePreview: composite)
            precondition(session.usesComposite == composite)
            let coordinated = args.contains("--selection")
            for _ in 0..<2 {
                if coordinated {
                    FileHandle.standardOutput.write(Data("ready\n".utf8))
                    guard readLine() == "place" else { exit(3) }
                }
                let source = session.actionSource()
                precondition((source.layerIndex != nil) == args.contains("--smart-selection"))
                guard case .object(let outcome) = try placeAsset(session, file: file),
                      case .boolean(true) = outcome["placedAsset"] else { preconditionFailure("Expected an inserted asset.") }
            }
            if coordinated {
                FileHandle.standardOutput.write(Data("placed\n".utf8))
                guard readLine() == "filter" else { exit(3) }
                try FileManager.default.copyItem(at: session.input, to: session.output)
                try session.apply()
            }
        } else if args.count > 4, args[4] == "--release-effect" {
            let executable = URL(fileURLWithPath: args[5])
            let session = try bridge.prepareLayer(filterName: "Release Test", allowsEditable: true)
            let source = session.actionSource()
            precondition(source.layerIndex != nil)
            let worker = try NativeActionWorkspace(executable: executable, source: source)
            _ = try worker.perform([:], command: "begin")
            _ = try worker.perform(["descriptor": .object(["_obj": .string("placedLayerConvertToLayers")])], command: "step")
            _ = try worker.perform(["descriptor": .object([
                "_obj": .string("make"),
                "_target": .array([.object(["_ref": .string("layer")])]),
                "using": .object(["_obj": .string("layer"), "name": .string("Converted Ink")])
            ])], command: "step")
            let result = try worker.perform([
                "releaseLayers": .boolean(true), "preferLayeredResult": .boolean(true)
            ], command: "finish")
            precondition(result.releasedResult?.layerIndices == [0, 1] && result.editableResult == nil && result.renderedFile == nil)
            precondition(result.releasedResult?.file.pathExtension == "pcraft")
            guard case .object(let outcome) = try session.applyNative(result),
                  case .boolean(true) = outcome["releasedLayers"] else { preconditionFailure("Expected released layers.") }
        } else if args.count > 4, args[4] == "--capture-input" {
            let session = try bridge.prepareLayer(filterName: "Bridge Smoke Test")
            let image = try UXPPixels(input: session.input)
            print("\(image.width)x\(image.height)")
            print(image.rgba.map(String.init).joined(separator: ","))
        } else if args.count > 4, args[4] == "--region" {
            let geometry = args[5...].compactMap(Int.init)
            precondition(geometry.count == 9)
            let session = try bridge.prepareLayer(filterName: "Region Test", maxPixels: geometry[0])
            let image = try UXPPixels(input: session.input)
            precondition(session.sourceContext?.label == "Layer region" && session.resolution == 300)
            precondition(image.width == geometry[1] && image.height == geometry[2])
            let left = geometry[3], top = geometry[4], width = geometry[5], height = geometry[6]
            func pixel(_ x: Int, _ y: Int) -> [UInt8] {
                let index = (y * image.width + x) * 4
                return Array(image.rgba[index ..< index + 4])
            }
            precondition(pixel(left, top) == [255, 0, 0, 255])
            precondition(pixel(left + width - 1, top + height - 1) == [0, 0, 255, 128])
            precondition(pixel(left + 1, top + 1) == [0, 255, 0, 255])
            let x = geometry[7], y = geometry[8]
            precondition(pixel(x, y)[3] == 0)
            var pixels = image.rgba
            let index = (y * image.width + x) * 4
            pixels.replaceSubrange(index ..< index + 4, with: [255, 0, 255, 128])
            try image.save(rgba: pixels, output: session.output)
            FileHandle.standardOutput.write(Data("ready\n".utf8))
            guard readLine() == "apply" else { exit(3) }
            try session.apply()
        } else if args.count > 4, ["--formats", "--reduced"].contains(args[4]) {
            let session: PhotoCraftBridge.LayerSession
            if args[4] == "--reduced" {
                do {
                    _ = try bridge.prepareLayer(filterName: "Bridge Smoke Test", maxPixels: 24)
                    exit(4)
                } catch let resolution as ReducedFilterResolution {
                    session = try bridge.prepareLayer(filterName: "Bridge Smoke Test", maxPixels: 24,
                                                      approvedReduction: resolution)
                }
            } else {
                session = try bridge.prepareLayer(filterName: "Bridge Smoke Test")
            }
            let image = try UXPPixels(input: session.input)
            print("\(image.width)x\(image.height)")
            var pixels = image.rgba
            pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                for offset in stride(from: 0, to: bytes.count, by: 4) {
                    bytes[offset] = 128
                    bytes[offset + 1] = 128
                    bytes[offset + 2] = 128
                }
            }
            try image.save(rgba: pixels, output: session.output)
            try session.apply()
        } else if args.count > 4, args[4] == "--persistent" {
            let session = try bridge.prepareLayer(filterName: "Bridge Smoke Test")
            let image = try UXPPixels(input: session.input)
            precondition(image.width == 1 && image.height == 1)
            try image.save(rgba: Data([213, 100, 200, 128]), output: session.output)
            try session.apply()
            FileHandle.standardOutput.write(Data("applied\n".utf8))
            guard readLine() == "apply" else { exit(3) }
            try image.save(rgba: Data([37, 181, 62, 128]), output: session.output)
            try session.apply()
        } else {
            let applied = try bridge.processLayer(filterName: "Bridge Smoke Test") { input, output in
                let image = try UXPPixels(input: input)
                precondition(image.width == 1 && image.height == 1)
                try image.save(rgba: Data([213, 100, 200, 255]), output: output)
                FileHandle.standardOutput.write(Data("ready\n".utf8))
                return readLine() == "apply"
            }
            guard applied else { exit(3) }
        }
    }
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(2)
}
'''


def png_chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


def fixture(path, pixels=((40, 100, 200, 255),), height=1):
    row = bytes([0] + [channel for pixel in pixels for channel in pixel])
    path.write_bytes(b"\x89PNG\r\n\x1a\n"
                     + png_chunk(b"IHDR", struct.pack(">IIBBBBB", len(pixels), height, 8, 6, 0, 0, 0))
                     + png_chunk(b"sRGB", b"\0")
                     + png_chunk(b"IDAT", zlib.compress(row * height))
                     + png_chunk(b"IEND", b""))


class LostCommitReply(socketserver.StreamRequestHandler):
    def handle(self):
        with socket.create_connection(("127.0.0.1", self.server.editor_port), timeout=40) as editor, editor.makefile("rwb") as wire:
            while request := self.rfile.readline():
                wire.write(request)
                wire.flush()
                reply = wire.readline()
                if not reply:
                    return
                commit = json.loads(request)["params"].get("pluginCraftCommitID")
                if commit:
                    self.server.commits.append((json.loads(request)["params"], json.loads(reply)))
                    if len(self.server.commits) == 1:
                        # The editor sent success, but pretend the client lost this reply.
                        return
                self.wfile.write(reply)


class WithheldReply(socketserver.StreamRequestHandler):
    def handle(self):
        with socket.create_connection(("127.0.0.1", self.server.editor_port), timeout=60) as editor, editor.makefile("rwb") as wire:
            while request := self.rfile.readline():
                wire.write(request)
                wire.flush()
                reply = wire.readline()
                if not reply:
                    return
                params = json.loads(request).get("params", {})
                if not self.server.withheld and params.get("command") == self.server.withhold:
                    # PhotoCraft finished the command, but the client never receives the reply.
                    self.server.withheld.append(json.loads(reply))
                    while self.rfile.readline():
                        pass
                    return
                self.wfile.write(reply)


def control(port, token, method, params=None, *, expect_ok=True):
    # A connection per call keeps both the fixture and the bridge independent of idle timeouts.
    with socket.create_connection(("127.0.0.1", port), timeout=30) as conn, conn.makefile("rwb") as wire:
        def request(name, arguments, *, expect_ok=True):
            wire.write(json.dumps({"id": name, "method": name, "params": arguments}).encode() + b"\n")
            wire.flush()
            reply = json.loads(wire.readline())
            assert reply["id"] == name and reply["ok"] == expect_ok, reply
            return reply["result"] if expect_ok else reply["error"]

        nonce = secrets.token_hex(32)
        challenge = request("auth.challenge", {"clientNonce": nonce})
        server_nonce = challenge["serverNonce"]

        def proof(role):
            message = f"photocraft-control-v1 {role}\n{nonce}\n{server_nonce}".encode()
            return hmac.new(token.encode(), message, hashlib.sha256).hexdigest()

        assert hmac.compare_digest(challenge["serverProof"], proof("server"))
        request("auth", {"proof": proof("client")})
        return request(method, params or {}, expect_ok=expect_ok)


with tempfile.TemporaryDirectory(prefix="plugincraft-bridge-") as directory:
    root = Path(directory).resolve()
    exchange = root / "Exchange"
    exchange.mkdir()
    cases = {
        "Reselected.png": "reselect",
        "Unrelated.png": "visibility",
        "Edited.png": "pixels",
        "Reopened.png": "reopen",
    }
    persistent = "Persistent.png"
    editable = "Editable.png"
    placement = "Placement Canvas.png"
    selection_canvas = "Placement Selection.png"
    composite_canvas = "Composite Canvas.png"
    asset = "Amber Shape.png"
    for name in (*cases, persistent, editable):
        fixture(exchange / name)
    fixture(exchange / placement, pixels=((40,100,200,255),) * 64, height=64)
    fixture(exchange / selection_canvas, pixels=((40,100,200,255),) * 64, height=64)
    fixture(exchange / composite_canvas, pixels=((40,100,200,255),) * 64, height=64)
    fixture(exchange / asset, pixels=((237,147,18,255),) * 4097, height=4096)
    harness = root / "main.swift"
    harness.write_text(HARNESS)
    runner = root / "bridge-smoke"
    subprocess.run([
        "xcrun", "swiftc", "-O", "-swift-version", "6",
        "Sources/PhotoCraftBridge.swift", "Sources/UXPPixels.swift", "Sources/NativeActionWorkspace.swift",
        "Sources/CCXPackage.swift", "Shared/UXPWire.swift",
        harness, "-o", runner,
    ], check=True)
    subprocess.run([runner, "--reply-numbers"], check=True)

    token_file = root / "control.token"
    token = secrets.token_hex(32)
    with os.fdopen(os.open(token_file, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as handle:
        handle.write(token)
    with socket.socket() as reservation:
        reservation.bind(("127.0.0.1", 0))
        port = reservation.getsockname()[1]
    env = {key: value for key, value in os.environ.items()
           if not key.startswith(("PLUGINCRAFT_HOST_", "PHOTOCRAFT_CONTROL_TOKEN"))}
    env.update(PHOTOCRAFT_CONFIG_DIR=str(root / "Settings"),
               PLUGINCRAFT_HOST_COMMAND_FILE=str(exchange / "command"))
    # This isolated bridge fixture must not depend on an asynchronous update-service prompt.
    # Seed its own preferences before launch, so no startup check can race an Apply.
    settings = root / "Settings"
    settings.mkdir()
    (settings / "preferences.json").write_text(json.dumps({"general": {"automaticallyCheckUpdates": False}}))
    log_path = root / "editor.log"
    with log_path.open("w") as log:
        editor = subprocess.Popen([
            sys.argv[1], "--new-instance", "--control", str(port), "--control-token-file", token_file,
            "--automation-read-root", exchange, "--automation-write-root", exchange,
        ], env=env, stdout=log, stderr=subprocess.STDOUT)
    try:
        deadline = time.monotonic() + 30
        while True:
            assert editor.poll() is None, "The isolated PhotoCraft instance exited."
            try:
                control(port, token, "ui.inspect")
                break
            except ConnectionRefusedError:
                if time.monotonic() >= deadline:
                    raise
                time.sleep(0.1)

        def command(name, params=None):
            return control(port, token, "engine.execute", {"command": name, "params": params or {}})

        def document():
            return control(port, token, "ui.inspect")["document"]

        assert command("prefs.get", {"path": "general.automaticallyCheckUpdates"}) is False

        for name, change in cases.items():
            control(port, token, "app.open", {"path": name})
            source = document()["activeLayer"]
            unrelated = None
            if change == "visibility":
                unrelated = command("layer.duplicate", {"layer": source, "name": "Unrelated"})["layer"]
                command("layer.select", {"layer": source})
            base = document()
            with subprocess.Popen([runner, str(port), token_file, exchange], stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as run:
                try:
                    assert select.select([run.stdout], [], [], 40)[0], "Bridge did not open its filter callback."
                    ready = run.stdout.readline()
                    assert ready == "ready\n", run.stderr.read()
                    if change == "pixels":
                        command("image.adjustments.invert")
                    elif change == "visibility":
                        command("layer.setProps", {"layer": unrelated, "visible": False})
                    elif change == "reopen":
                        command("file.close", {"save": "ask"})
                        control(port, token, "app.open", {"path": name})
                    else:
                        command("layer.select", {"layer": source})
                    changed = document()
                    if change == "reopen":
                        assert changed["name"] == base["name"] and changed["history"] == base["history"], changed
                    else:
                        assert changed["revision"] > base["revision"] and changed["activeLayer"] == source, changed
                        if unrelated is not None:
                            before = {layer["id"]: layer for layer in base["layers"]}
                            current = {layer["id"]: layer for layer in changed["layers"]}
                            assert current[source] == before[source], changed
                            assert before[unrelated]["visible"] and not current[unrelated]["visible"], changed
                        else:
                            assert (changed["history"] != base["history"]) == (change == "pixels"), changed
                    _, error = run.communicate("apply\n", timeout=40)
                finally:
                    if run.poll() is None:
                        run.kill()
            after = document()
            if change in ("pixels", "reopen"):
                assert run.returncode == 2 and after == changed, (name, run.returncode, error, after)
            else:
                assert run.returncode == 0, (name, error)
                layers = after["layers"]
                assert len(layers) == len(changed["layers"]) + 1, after
                original_index = next(index for index, layer in enumerate(layers) if layer["id"] == source)
                assert original_index > 0 and not layers[original_index]["visible"], after
                result = layers[original_index - 1]
                assert result["id"] == after["activeLayer"] and result["name"].endswith("— Bridge Smoke Test"), after
                assert result["visible"], after
                if unrelated is not None:
                    other = next(layer for layer in layers if layer["id"] == unrelated)
                    assert not other["visible"], after
                verified = "Verified-" + name
                control(port, token, "app.save", {"path": verified})
                actual = subprocess.check_output([runner, "--read-result", exchange / verified], text=True)
                assert actual.strip() == "213,100,200,255", actual

        control(port, token, "app.open", {"path": persistent})
        source = document()["activeLayer"]
        unrelated = command("layer.duplicate", {"layer": source, "name": "Unrelated"})["layer"]
        command("layer.select", {"layer": source})
        with socketserver.ThreadingTCPServer(("127.0.0.1", 0), LostCommitReply) as proxy:
            proxy.editor_port = port
            proxy.commits = []
            thread = threading.Thread(target=proxy.serve_forever, daemon=True)
            thread.start()
            try:
                with subprocess.Popen([runner, str(proxy.server_address[1]), token_file, exchange, "--persistent"],
                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                      text=True) as run:
                    try:
                        assert select.select([run.stdout], [], [], 40)[0], "First persistent Apply did not finish."
                        assert run.stdout.readline() == "applied\n", run.stderr.read()
                        first = document()
                        other, first_result, original = first["layers"]
                        assert other["id"] == unrelated and other["visible"], first
                        assert first_result["id"] == first["activeLayer"] and first_result["visible"], first
                        assert original["id"] == source and not original["visible"], first
                        command("layer.setProps", {"layer": unrelated, "visible": False})
                        changed = document()
                        assert changed["revision"] > first["revision"] and not changed["layers"][0]["visible"], changed
                        _, error = run.communicate("apply\n", timeout=40)
                    finally:
                        if run.poll() is None:
                            run.kill()
            finally:
                proxy.shutdown()
                thread.join()
            final_state = control(port, token, "ui.inspect")
            assert len(proxy.commits) == 3, {
                "returncode": run.returncode,
                "stderr": error,
                "commitCount": len(proxy.commits),
                "commits": [{"commitID": params.get("pluginCraftCommitID"), "reply": reply}
                            for params, reply in proxy.commits],
                "firstDocument": first,
                "changedDocument": changed,
                "finalDocument": final_state.get("document"),
                "dialogs": final_state.get("dialogs"),
            }
            first_commit, replay, second_commit = proxy.commits
            assert first_commit[0] == replay[0] and first_commit[1]["result"] == replay[1]["result"], proxy.commits
            assert second_commit[0]["pluginCraftCommitID"] != first_commit[0]["pluginCraftCommitID"]
        assert run.returncode == 0, error
        after = document()
        other, second_result, previous_result, original = after["layers"]
        assert other["id"] == unrelated and not other["visible"], after
        assert previous_result["id"] == first_result["id"] and not previous_result["visible"], after
        assert original["id"] == source and not original["visible"], after
        assert second_result["id"] == after["activeLayer"] and second_result["id"] != first_result["id"], after
        assert second_result["name"] == first_result["name"] and second_result["visible"], after
        verified = "Verified-" + persistent
        control(port, token, "app.save", {"path": verified})
        actual = subprocess.check_output([runner, "--read-result", exchange / verified], text=True)
        *colors, alpha = map(int, actual.strip().split(","))
        assert alpha == 128 and all(abs(a - b) <= 1 for a, b in zip(colors, (37, 181, 62), strict=True)), actual

        control(port, token, "app.open", {"path": editable})
        source = document()["activeLayer"]
        editable_args = [runner, str(port), token_file, exchange, "--editable", sys.argv[1]]
        subprocess.run([*editable_args, "1"], check=True, timeout=75)
        first = document()
        effect, original = first["layers"]
        assert effect["kind"] == "Smart Object" and first["activeLayer"] == effect["id"], first
        assert original["id"] == source and not original["visible"], first
        subprocess.run([*editable_args, "2"], check=True, timeout=75)
        second = document()
        assert [layer["id"] for layer in second["layers"]] == [effect["id"], source], second
        assert second["activeLayer"] == effect["id"] and second["revision"] > first["revision"], second
        path = "Editable Reopen.psd"
        control(port, token, "app.save", {"path": path})
        command("file.close", {"save": "ask"})
        control(port, token, "app.open", {"path": path})
        assert len(document()["layers"]) == 2, document()
        subprocess.run([*editable_args, "3"], check=True, timeout=75)
        print("Editable Smart Object Apply kept its layer ID and retained settings after a PSD reopen.")
        before_release = document()
        release_args = [runner, str(port), token_file, exchange, "--release-effect", sys.argv[1]]
        subprocess.run(release_args, check=True, timeout=75)
        after = document()
        assert len(after["layers"]) == 3, after
        released, _, original = after["layers"]
        assert released["id"] == after["activeLayer"] == before_release["activeLayer"], after
        assert (released["name"], released["kind"]) == ("Converted Ink", "Pixel"), after
        assert original == before_release["layers"][-1], after
        command("edit.undo")
        restored = document()
        assert restored["layers"] == before_release["layers"], restored
        print("Releasing workspace layers preserved the source and restored the original effect with one Undo.")

        command("file.new", {"name": "Destination identity", "width": 2, "height": 2, "background": "white"})
        subprocess.run([runner, str(port), token_file, exchange, "--destination-identity", sys.argv[1]],
                       check=True, timeout=90)
        command("file.close", {"save": "discard"})
        print("Editor destination identity survived three rebuilt results, changed for a new session, and expired on release.")

        control(port, token, "app.open", {"path": placement})
        original = document()["layers"][0]
        subprocess.run([runner, str(port), token_file, exchange, "--place-asset", exchange / asset],
                       check=True, timeout=75)
        placed = document()
        layer_content = lambda layer: {key: value for key, value in layer.items() if key != "selected"}
        assert len(placed["layers"]) == 3 and layer_content(placed["layers"][-1]) == layer_content(original), placed
        assert all(layer["kind"] == "Smart Object" and layer["visible"] and layer["name"] == "Amber Shape"
                   and layer["smartSource"] == {"kind": "embedded", "fileName": asset}
                   for layer in placed["layers"][:-1]), placed
        command("edit.undo")
        undone = document()
        assert [layer_content(layer) for layer in undone["layers"]] == [
            layer_content(layer) for layer in placed["layers"][1:]], undone
        control(port, token, "app.save", {"path": "Placed-pixels.png"})
        actual = subprocess.check_output([runner, "--sample-center", exchange / "Placed-pixels.png"], text=True)
        assert actual.strip() == "237,147,18,255", actual
        print("Two 4097×4096 asset imports kept the original visible and produced separate embedded Smart Objects with Undo.")
        existing = undone["layers"][0]["id"]
        command("layer.select", {"layer": existing})
        subprocess.run([runner, str(port), token_file, exchange, "--place-asset", exchange / asset, "--smart-selection"],
                       check=True, timeout=75)
        smart_source = document()
        assert len(smart_source["layers"]) == 4 and smart_source["layers"][2]["id"] == existing, smart_source
        assert all(layer["kind"] == "Smart Object" for layer in smart_source["layers"][:3])

        control(port, token, "app.open", {"path": selection_canvas})
        original_id = document()["activeLayer"]
        with subprocess.Popen([runner, str(port), token_file, exchange, "--place-asset", exchange / asset, "--selection"],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as run:
            def checkpoint(expected):
                assert select.select([run.stdout], [], [], 45)[0], expected
                assert run.stdout.readline().strip() == expected, expected

            try:
                checkpoint("ready")
                command("image.adjustments.invert")
                other = command("layer.new.layer", {"name": "Other selection"})["layer"]
                command("layer.select", {"layer": original_id})
                command("layer.select", {"layer": other, "mode": "add"})
                assert set(document()["selectedLayers"]) == {original_id, other}
                run.stdin.write("place\n")
                run.stdin.flush()

                checkpoint("ready")
                first = document()
                assert first["layers"][0]["name"] == "Amber Shape"
                group = command("layer.groupLayers", {"layer": other, "name": "Assets"})["layer"]
                command("layer.setExpanded", {"layer": group, "expanded": True})
                command("layer.select", {"layer": other})
                run.stdin.write("place\n")
                run.stdin.flush()

                checkpoint("placed")
                nested = document()
                children = next(layer["children"] for layer in nested["layers"] if layer["id"] == group)
                assert children[0]["kind"] == "Smart Object" and children[0]["id"] == nested["activeLayer"], nested
                assert children[1]["id"] == other
                command("layer.select", {"layer": original_id})
                changed = document()
                _, error = run.communicate("filter\n", timeout=40)
                assert run.returncode == 2 and "pixels changed" in error and document() == changed, error
            finally:
                if run.poll() is None:
                    run.kill()
        print("Placement accepted multi-selection and nested layers, and did not make a stale filter snapshot current.")

        control(port, token, "app.open", {"path": composite_canvas})
        initial = control(port, token, "ui.inspect")["session"]
        original_index = initial["active"]
        base_layer = document()["activeLayer"]
        top = command("layer.duplicate", {"layer": base_layer, "name": "Masked Layer"})["layer"]
        command("image.adjustments.invert")
        command("layer.layerMask.revealAll")
        control(port, token, "app.open", {"path": "Verified-Persistent.png"})
        command("document.activate", {"document": original_index})
        composite_args = [runner, str(port), token_file, exchange, "--composite-open"]

        def check_preview(expected):
            before = document()
            original_tabs = control(port, token, "ui.inspect")["session"]
            result = subprocess.run(composite_args, capture_output=True, text=True, timeout=45)
            assert result.returncode == 0 and result.stdout.strip() == expected, (result.stderr, result.stdout, before)
            assert document() == before, document()
            assert control(port, token, "ui.inspect")["session"] == original_tabs

        check_preview("215,155,55,255")
        command("layer.setProps", {"layer": top, "visible": False})
        check_preview("40,100,200,255")
        command("layer.setProps", {"layer": top, "visible": True})
        group = command("layer.groupLayers", {"layer": top, "name": "Masked Group"})["layer"]
        check_preview("215,155,55,255")
        command("layer.setExpanded", {"layer": group, "expanded": True})
        command("layer.select", {"layer": top})
        check_preview("215,155,55,255")
        command("layer.select", {"layer": base_layer, "mode": "add"})
        check_preview("215,155,55,255")
        command("select.deselectLayers")
        check_preview("215,155,55,255")
        command("layer.newAdjustmentLayer.invert")
        check_preview("40,100,200,255")
        print("Composite panel capture preserved selection, history and the active tab for masked, hidden, grouped, multi-selected, deselected and adjustment layers.")

        for stale in (False, True):
            before = document()
            with subprocess.Popen([*composite_args, sys.argv[1]], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, text=True) as run:
                try:
                    assert select.select([run.stdout], [], [], 45)[0], "Waiting for composite preview"
                    assert run.stdout.readline().strip() == ("215,155,55,255" if stale else "40,100,200,255")
                    assert document() == before
                    if stale:
                        command("layer.setProps", {"layer": top, "visible": False})
                        changed = document()
                    _, error = run.communicate("apply\n", timeout=50)
                finally:
                    if run.poll() is None:
                        run.kill()
            if stale:
                assert run.returncode == 2 and "composite changed" in error and document() == changed, error
            else:
                assert run.returncode == 0, error
                separate = document()
                assert separate["name"].endswith("— Composite Test") and separate["path"] is None, separate
                assert (separate["mode"], separate["depth"], separate["width"], separate["height"]) == ("Rgb", 8, 64, 64), separate
                control(port, token, "app.save", {"path": "Composite-result.png"})
                actual = subprocess.check_output([runner, "--sample-center", exchange / "Composite-result.png"], text=True)
                assert actual.strip() == "40,100,200,255", actual
                command("document.activate", {"document": original_index})
                assert document() == before
                command("layer.setProps", {"layer": before["activeLayer"], "visible": False})
        print("Native composite Apply produced a separate RGB document, preserved the layer stack, and refused a stale composite.")

        # A content stamp also moves for changes outside the rendered image. Re-capture those
        # changes, but still refuse when a visibility edit changed the captured pixels.
        for change in ("deselect", "collapse", "hide-then-deselect"):
            command("file.new", {"name": "Composite Neutral " + change, "width": 64, "height": 48, "background": "white"})
            neutral_tab = control(port, token, "ui.inspect")["session"]["active"]
            paint = command("layer.new.layer", {"name": "Own swatch"})["layer"]
            command("select.rect", {"x": 8, "y": 8, "width": 48, "height": 32})
            command("edit.fill", {"contents": "color", "color": [0.2, 0.4, 0.8, 1.0]})
            command("select.deselect")
            neutral_group = command("layer.groupLayers", {"layer": paint, "name": "Own group"})["layer"]
            command("layer.setExpanded", {"layer": neutral_group, "expanded": True})
            if change != "collapse":
                command("select.rect", {"x": 1, "y": 1, "width": 8, "height": 8})
            with subprocess.Popen([*composite_args, sys.argv[1]], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, text=True) as run:
                try:
                    assert select.select([run.stdout], [], [], 45)[0], "Waiting for composite preview"
                    captured = run.stdout.readline().strip()
                    if change == "collapse":
                        command("layer.setExpanded", {"layer": neutral_group, "expanded": False})
                    else:
                        if change == "hide-then-deselect":
                            command("layer.setProps", {"layer": neutral_group, "visible": False})
                        command("select.deselect")
                    changed = document()
                    _, error = run.communicate("apply\n", timeout=60)
                finally:
                    if run.poll() is None:
                        run.kill()
            if change == "hide-then-deselect":
                assert run.returncode == 2 and "composite changed" in error and document() == changed, error
            else:
                assert run.returncode == 0, error
                control(port, token, "app.save", {"path": "Composite-neutral-" + change + ".png"})
                actual = subprocess.check_output([runner, "--sample-center", exchange / ("Composite-neutral-" + change + ".png")], text=True)
                assert actual.strip() == captured, (actual, captured)
                command("file.close", {"save": "discard"})
                command("document.activate", {"document": neutral_tab})
                assert document() == changed
            command("file.close", {"save": "discard"})
        command("document.activate", {"document": original_index})

        command("layer.select", {"layer": group})
        before = document()
        subprocess.run([runner, str(port), token_file, exchange, "--place-asset", exchange / asset, "--composite-selection"],
                       check=True, timeout=75)
        placed = document()
        group_index = next(index for index, layer in enumerate(placed["layers"]) if layer["id"] == group)
        children = placed["layers"][group_index]["children"]
        assert [layer["kind"] for layer in children[:2]] == ["Smart Object", "Smart Object"], placed
        assert children[0]["id"] == placed["activeLayer"]
        assert children[2:] == before["layers"][group_index]["children"], placed
        assert [layer_content(layer) for layer in placed["layers"] if layer["id"] != group] == [
            layer_content(layer) for layer in before["layers"] if layer["id"] != group], placed
        command("edit.undo")
        assert len(document()["layers"][group_index]["children"]) == len(children) - 1
        print("Asset placement from a composite panel inserted separate Smart Objects without modifying existing layers.")

        def session_rows():
            return control(port, token, "ui.inspect")["session"]["documents"]

        def tab_identities():
            state = control(port, token, "ui.inspect")
            rows = state["session"]["documents"]
            return [(row["name"], row["path"], row["revision"], stamp)
                    for row, stamp in zip(rows, state["pluginCraftOpenStamps"], strict=True)]

        def fill(color, rect=None):
            if rect:
                command("select.rect", {"x": rect[0], "y": rect[1], "width": rect[2], "height": rect[3]})
            command("edit.fill", {"contents": "color", "color": [*color, 1.0]})
            if rect:
                command("select.deselect")

        def flat_reference(mode, depth, color):
            # The same colour on one layer, converted the way the capture converts it.
            command("file.new", {"name": f"Reference {mode} {depth}", "width": 2, "height": 2,
                                 "mode": mode, "depth": depth, "background": "white"})
            fill(color)
            if depth != 8:
                command("image.mode.bits8")
            if mode != "rgb":
                command("image.mode.rgb", {"profile": "srgb"})
            control(port, token, "app.save", {"path": "Reference.png"})
            sample = subprocess.check_output([runner, "--sample-center", exchange / "Reference.png"], text=True).strip()
            command("file.close", {"save": "discard"})
            return list(map(int, sample.split(",")))

        # Colour models and depths: each capture is one merged layer in the document's own model,
        # then one resize and conversion. Hidden layers stay out and the source is untouched.
        blue = [0.2, 0.4, 0.8]
        for mode, depth, reduced in (("rgb", 16, False), ("rgb", 32, False), ("gray", 16, False), ("cmyk", 8, False),
                                     ("cmyk", 16, True), ("lab", 8, False), ("lab", 16, True)):
            expected = flat_reference(mode, depth, blue)
            command("file.new", {"name": f"Composite {mode} {depth}", "width": 64, "height": 48,
                                 "mode": mode, "depth": depth, "background": "white"})
            command("layer.new.layer", {"name": "Paint"})
            fill(blue, (8, 8, 48, 32))
            command("layer.layerMask.revealAll")
            hidden = command("layer.new.layer", {"name": "Hidden"})["layer"]
            fill([1.0, 0.0, 0.0])
            command("layer.setProps", {"layer": hidden, "visible": False})
            command("select.rect", {"x": 1, "y": 1, "width": 3, "height": 3})
            before, tabs = document(), tab_identities()
            result = subprocess.run([runner, str(port), token_file, exchange, "--composite-capture", "768" if reduced else "24000000"],
                                    capture_output=True, text=True, timeout=90)
            assert result.returncode == 0, (mode, depth, result.stderr)
            size, sample = result.stdout.splitlines()[0].split()
            assert size == ("32x24" if reduced else "64x48"), (mode, depth, result.stdout)
            actual = list(map(int, sample.split(",")))
            assert all(abs(a - b) <= 1 for a, b in zip(actual, expected, strict=True)), (mode, depth, actual, expected)
            assert document() == before and tab_identities() == tabs, (mode, depth)
            command("file.close", {"save": "discard"})
        print("Visible composites of RGB16/32, Gray16, CMYK8/16 and Lab8/16 documents, full and reduced, kept the visible colours, skipped hidden layers and left the source unchanged.")

        # The image is larger than the reduced panel preview, so a preview-based
        # placement would shrink it. Center it at full size on the original canvas.
        smaller_asset = exchange / "Wide Asset.png"
        fixture(smaller_asset, pixels=((237, 147, 18, 255),) * 80, height=60)
        for mode, depth in (("rgb", 8), ("rgb", 16), ("gray", 16), ("cmyk", 16), ("lab", 16)):
            command("file.new", {"name": f"Reduced Place {mode} {depth}", "width": 96, "height": 80,
                                 "mode": mode, "depth": depth, "background": "white"})
            command("layer.new.layer", {"name": "Masked Paint"})
            fill(blue, (8, 8, 48, 32))
            command("layer.layerMask.revealAll")
            before = document()
            result = subprocess.run([runner, str(port), token_file, exchange, "--composite-session", sys.argv[1], "1920"],
                                    input=f"digest\nplace {smaller_asset}\nquit\n", capture_output=True, text=True, timeout=90)
            assert result.returncode == 0, (mode, depth, result.stderr)
            _, label, digest_value, outcome = result.stdout.strip().splitlines()
            assert label.startswith("Visible composite|") and digest_value.startswith("48x40:") and outcome == "ok", result.stdout
            after = document()
            assert (after["mode"], after["depth"]) == (before["mode"], before["depth"]), after
            placed = after["layers"][0]
            assert placed["bounds"] == [8, 10, 80, 60], placed
            assert placed["smartSource"] == {"kind": "embedded", "fileName": smaller_asset.name}, placed
            assert list(map(layer_content, after["layers"][1:])) == list(map(layer_content, before["layers"])), after
            command("edit.undo")
            assert list(map(layer_content, document()["layers"])) == list(map(layer_content, before["layers"]))
            command("file.close", {"save": "discard"})
        print("Reduced previews placed embedded assets at full size on the original RGB, Gray, CMYK and Lab canvases and undid each placement in one step.")

        def composite_label(timeout=60):
            with subprocess.Popen([runner, str(port), token_file, exchange, "--composite-session", sys.argv[1]],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as run:
                try:
                    assert select.select([run.stdout], [], [], timeout)[0], run.stderr.read()
                    run.stdout.readline()
                    label = run.stdout.readline().strip()
                    run.communicate("quit\n", timeout=30)
                finally:
                    if run.poll() is None:
                        run.kill()
            assert run.returncode == 0 and label.startswith("Visible composite|"), label
            return label.split("|", 1)[1]

        command("file.new", {"name": "Composite Reasons", "width": 64, "height": 48, "background": "white"})
        paint = command("layer.new.layer", {"name": "Paint"})["layer"]
        fill(blue, (8, 8, 48, 32))
        command("select.rect", {"x": 2, "y": 2, "width": 8, "height": 8})
        help_text = composite_label()
        assert "because the canvas has an active selection" in help_text and "separate RGB document" in help_text, help_text
        assert "Each Apply adds an Undo step" in help_text and "edited or saved result stays open" in help_text, help_text
        command("select.deselect")
        command("select.editInQuickMaskMode", {"on": True})
        assert "because Quick Mask is on" in composite_label()
        command("select.editInQuickMaskMode", {"on": False})
        command("layer.setProps", {"layer": paint, "visible": False})
        assert "because the selected layer is hidden" in composite_label()
        command("layer.setProps", {"layer": paint, "visible": True})
        command("layer.groupLayers", {"layer": paint, "name": "Reasons"})
        assert "because a group is selected" in composite_label()
        command("file.close", {"save": "discard"})
        command("file.new", {"name": "Oversized Smart Object", "width": 4097, "height": 4096, "background": "white"})
        command("layer.new.layer", {"name": "Paint"})
        fill(blue, (100, 100, 400, 400))
        command("layer.smartObjects.convertToSmartObject")
        assert "the limit for Smart Object editing" in composite_label(timeout=120)
        command("file.close", {"save": "discard"})
        print("The Visible composite help explained a canvas selection, Quick Mask, a hidden layer, a group and an oversized Smart Object.")

        # One panel session: repeated Apply replaces only an untouched result, placement returns from
        # that result to the original, and a stale Apply leaves every tab as it was.
        command("file.new", {"name": "Composite Session", "width": 64, "height": 48, "background": "white"})
        paint = command("layer.new.layer", {"name": "Paint"})["layer"]
        fill(blue, (8, 8, 48, 32))
        command("layer.layerMask.revealAll")
        command("select.rect", {"x": 2, "y": 2, "width": 8, "height": 8})
        original = document()
        original_tab = control(port, token, "ui.inspect")["session"]["active"]
        with subprocess.Popen([runner, str(port), token_file, exchange, "--composite-session", sys.argv[1]],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as run:
            def step(line, expect="ok"):
                run.stdin.write(line + "\n")
                run.stdin.flush()
                assert select.select([run.stdout], [], [], 90)[0], (line, run.stderr.read())
                answer = run.stdout.readline().strip()
                assert answer == expect if expect == "ok" else answer.startswith("error:") and expect in answer, (line, answer)
                return answer

            def results():
                return [row for row in session_rows() if row["name"] == "Composite Session — Composite Test"]

            def original_document():
                state = control(port, token, "ui.inspect")
                return state["document"] if state["session"]["active"] == original_tab else None

            def result_sample(label):
                before = document()
                filename = "Composite-history-" + label + ".png"
                # app.save to PNG is the scoped flat-export copy path, not Save As.
                control(port, token, "app.save", {"path": filename})
                assert document() == before, "A flat PNG export changed the result document."
                return subprocess.check_output([runner, "--sample-center", exchange / filename], text=True).strip()

            try:
                assert select.select([run.stdout], [], [], 60)[0], run.stderr.read()
                capture = run.stdout.readline().strip()
                run.stdout.readline()
                rows = len(session_rows())
                step("apply")
                assert len(results()) == 1 and len(session_rows()) == rows + 1
                active = control(port, token, "ui.inspect")
                assert active["document"]["name"] == "Composite Session — Composite Test" and active["document"]["path"] is None
                assert (active["document"]["mode"], active["document"]["depth"], len(active["document"]["layers"])) == ("Rgb", 8, 1)
                assert active["document"]["canUndo"], active
                command("edit.undo")
                baseline_result = document()
                assert len(baseline_result["layers"]) == 1 and baseline_result["layers"][0]["visible"]
                assert baseline_result["canRedo"], baseline_result
                command("edit.redo")
                assert len(document()["layers"]) == 1
                control(port, token, "app.save", {"path": "Composite-session-result.png"})
                saved = subprocess.check_output([runner, "--sample-center", exchange / "Composite-session-result.png"], text=True).strip()
                assert saved == capture, (saved, capture)
                run.stdin.write("digest\n")
                run.stdin.flush()
                assert select.select([run.stdout], [], [], 30)[0]
                captured = run.stdout.readline().strip()
                result_digest = subprocess.check_output([runner, "--digest", exchange / "Composite-session-result.png"], text=True).strip()
                assert captured == result_digest and captured.startswith("64x48:"), (captured, result_digest)
                command("file.close", {"save": "discard"})
                command("document.activate", {"document": original_tab})
                assert document() == original
                step("apply-invert")
                inverse = ",".join(str(255 - int(value)) if index < 3 else value
                                   for index, value in enumerate(capture.split(",")))
                assert result_sample("first") == inverse
                initial_result_id = document()["activeLayer"]
                step("apply-invert")
                assert len(results()) == 1 and len(session_rows()) == rows + 1, session_rows()
                repeated = document()
                assert len(repeated["layers"]) == 1 and repeated["canUndo"], repeated
                assert repeated["activeLayer"] == initial_result_id and result_sample("second") == capture
                result_state = control(port, token, "ui.inspect")
                result_open_stamp = result_state["pluginCraftOpenStamps"][result_state["session"]["active"]]
                command("edit.undo")
                assert len(document()["layers"]) == 1 and result_sample("undo-once") == inverse
                command("edit.undo")
                assert len(document()["layers"]) == 1 and not document()["canUndo"] and result_sample("undo-twice") == capture
                command("edit.redo")
                assert result_sample("redo-once") == inverse
                command("edit.redo")
                assert document()["layers"] == repeated["layers"] and result_sample("redo-twice") == capture
                result_state = control(port, token, "ui.inspect")
                assert result_state["pluginCraftOpenStamps"][result_state["session"]["active"]] == result_open_stamp
                command("image.adjustments.invert")
                edited = document()
                step("commit")
                assert len(results()) == 2 and len(session_rows()) == rows + 2, session_rows()
                command("document.activate", {"document": original_tab})
                assert document() == original
                print("Repeated composite Apply kept one result and its Undo/Redo history, kept an edited one, and matched the captured pixels exactly.")

                step("apply")
                assert len(results()) == 2
                step("place " + str(exchange / asset))
                placed = original_document()
                assert placed is not None, "Placement did not return to the original document."
                assert placed["layers"][0]["kind"] == "Smart Object" and placed["layers"][0]["id"] == placed["activeLayer"]
                assert list(map(layer_content, placed["layers"][1:])) == list(map(layer_content, original["layers"])), placed
                untouched = next(index for index, row in enumerate(session_rows())
                                 if row["name"] == "Composite Session — Composite Test" and row["revision"] != edited["revision"])
                command("document.activate", {"document": untouched})
                tabs = tab_identities()
                active = control(port, token, "ui.inspect")["session"]["active"]
                step("apply", "composite changed")
                step("commit", "composite changed")
                assert tab_identities() == tabs and control(port, token, "ui.inspect")["session"]["active"] == active
                other = next(index for index, row in enumerate(session_rows()) if row["name"] == "Verified-Persistent.png")
                command("document.activate", {"document": other})
                unrelated = document()
                step("place " + str(exchange / asset), "Return to the document")
                assert document() == unrelated and tab_identities() == tabs
                run.communicate("quit\n", timeout=30)
            finally:
                if run.poll() is None:
                    run.kill()
        for index in sorted((i for i, row in enumerate(session_rows()) if row["name"] == "Composite Session — Composite Test"), reverse=True):
            command("file.close", {"document": index, "save": "discard"})
        print("Placement returned from the composite result to the original, and stale Apply or misplaced placement changed no tab.")

        # A flat PNG export is not an edit. Before it saves, PhotoCraft 0.24.5 writes the Layer Mask
        # Display Options into the result: a new content version without a history step. The next
        # Apply still updates that untouched result, here from a reduced capture whose delivery was
        # resized. An edit, a Save As, or Undo and Redo after an export keep the result as it is.
        command("file.new", {"name": "Export Session", "width": 96, "height": 80, "background": "white"})
        command("layer.new.layer", {"name": "Paint"})
        fill(blue, (24, 20, 48, 40))
        command("layer.layerMask.revealAll")
        export_name = "Export Session — Composite Test (reduced resolution)"

        def near(sample, expected):
            # The reduced delivery is resized back to the canvas; the centre is inside one colour.
            pairs = list(zip(map(int, sample.split(",")), map(int, expected.split(",")), strict=True))
            return all(abs(a - b) <= 1 for a, b in pairs)

        def export_results():
            state = control(port, token, "ui.inspect")
            return [(row["index"], row["path"], row["revision"], row["dirty"], opened, content)
                    for row, opened, content in zip(state["session"]["documents"], state["pluginCraftOpenStamps"],
                                                    state["pluginCraftContentStamps"], strict=True)
                    if row["name"] == export_name or row["path"] == "Export Result.psd"]

        def active_result():
            state = control(port, token, "ui.inspect")
            active = state["session"]["active"]
            row = state["session"]["documents"][active]
            assert row["name"] == export_name and row["path"] is None, row
            return (active, row["path"], row["revision"], row["dirty"], state["pluginCraftOpenStamps"][active],
                    state["pluginCraftContentStamps"][active])

        def flat_export(label):
            before, version = document(), active_result()
            control(port, token, "app.save", {"path": "Export-" + label + ".png"})
            assert document() == before, "A flat PNG export changed the result document."
            after = active_result()
            assert after[:5] == version[:5], (version, after)
            return version, after, subprocess.check_output(
                [runner, "--sample-center", exchange / ("Export-" + label + ".png")], text=True).strip()

        with subprocess.Popen([runner, str(port), token_file, exchange, "--composite-session", sys.argv[1], "1920"],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as run:
            try:
                assert select.select([run.stdout], [], [], 60)[0], run.stderr.read()
                export_capture = run.stdout.readline().strip()
                export_label = run.stdout.readline()
                assert export_label.startswith("Visible composite|"), (export_label, run.stderr.read())
                export_inverse = ",".join(str(255 - int(value)) if index < 3 else value
                                          for index, value in enumerate(export_capture.split(",")))
                step("apply-invert")
                applied, exported, sample = flat_export("first")
                assert near(sample, export_inverse), (sample, export_inverse)
                # The case this covers: the export made a new content version at the same revision.
                assert exported[5] != applied[5], (applied, exported)
                result_layer = document()["activeLayer"]
                # The panel's workspace continues from its last result, so a second invert restores the capture.
                step("apply-invert")
                assert len(export_results()) == 1, export_results()
                updated = active_result()
                assert updated[4] == applied[4] and updated[2] > applied[2], (applied, updated)
                assert document()["activeLayer"] == result_layer, (document(), result_layer)
                second = flat_export("second")[2]
                assert near(second, export_capture) and document()["canUndo"], (second, export_capture)
                command("edit.undo")
                undone = flat_export("undone")[2]
                assert near(undone, export_inverse), (undone, export_inverse)

                # An edit after an export: the next Apply creates a new result beside it.
                command("edit.redo")
                command("image.adjustments.invert")
                edited = active_result()
                step("apply-invert")
                assert len(export_results()) == 2 and edited in export_results(), export_results()

                # A Save As after an export: the saved result stays as saved.
                flat_export("before-save-as")
                control(port, token, "app.save", {"path": "Export Result.psd"})
                saved = [entry for entry in export_results() if entry[1] == "Export Result.psd"]
                assert len(saved) == 1 and not saved[0][3], export_results()
                step("apply-invert")
                assert len(export_results()) == 3 and saved[0] in export_results(), export_results()

                # Undo and Redo after an export return the same pixels at a later revision.
                flat_export("before-undo-redo")
                command("edit.undo")
                command("edit.redo")
                redone = active_result()
                step("apply-invert")
                assert len(export_results()) == 4 and redone in export_results(), export_results()
                assert edited in export_results() and saved[0] in export_results(), export_results()
                run.communicate("quit\n", timeout=30)
            finally:
                if run.poll() is None:
                    run.kill()
        for index in sorted((entry[0] for entry in export_results()), reverse=True):
            command("file.close", {"document": index, "save": "discard"})
        export_original = next(i for i, row in enumerate(session_rows()) if row["name"] == "Export Session")
        command("file.close", {"document": export_original, "save": "discard"})
        print("A flat PNG export left the composite result reusable, also from a reduced capture, while an edit, a Save As, or Undo and Redo after an export kept it open beside a new result.")

        # Three nested Smart Objects of 4096×4096 noise would need a PSD above the 384 MiB transfer
        # limit. The render-only finish delivers the exact pixels without writing one.
        noise = exchange / "Noise 4096.png"
        compressor, rows = zlib.compressobj(1), []
        for _ in range(4096):
            channels = os.urandom(4096 * 3)
            row = bytearray(b"\xff" * (4096 * 4))
            row[0::4], row[1::4], row[2::4] = channels[0::3], channels[1::3], channels[2::3]
            rows.append(compressor.compress(b"\0" + bytes(row)))
        rows.append(compressor.flush())
        noise.write_bytes(b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", struct.pack(">IIBBBBB", 4096, 4096, 8, 6, 0, 0, 0))
                          + png_chunk(b"sRGB", b"\0") + png_chunk(b"IDAT", b"".join(rows)) + png_chunk(b"IEND", b""))
        del rows
        control(port, token, "app.open", {"path": noise.name})
        command("select.rect", {"x": 0, "y": 0, "width": 16, "height": 16})
        noise_tabs = len(session_rows())
        for legacy in (True, False):
            env = {**os.environ, "PLUGINCRAFT_BENCH_LEGACY_FINISH": "1" if legacy else "0"}
            with subprocess.Popen([runner, str(port), token_file, exchange, "--composite-session", sys.argv[1]], env=env,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as run:
                try:
                    assert select.select([run.stdout], [], [], 90)[0], run.stderr.read()
                    run.stdout.readline()
                    run.stdout.readline()
                    output, error = run.communicate("apply 3\ndigest\nquit\n", timeout=180)
                finally:
                    if run.poll() is None:
                        run.kill()
            answer, captured = output.splitlines()[:2]
            if legacy:
                assert answer.startswith("error:") and "layered result too large" in answer, (answer, error)
                assert len(session_rows()) == noise_tabs
            else:
                assert answer == "ok", (answer, error)
                control(port, token, "app.save", {"path": "Noise-result.png"})
                result_digest = subprocess.check_output([runner, "--digest", exchange / "Noise-result.png"], text=True).strip()
                assert captured == result_digest and captured.startswith("4096x4096:"), (captured, result_digest)
                assert len(session_rows()) == noise_tabs + 1
                command("file.close", {"save": "discard"})
        command("file.close", {"document": next(i for i, row in enumerate(session_rows()) if row["name"] == noise.name), "save": "discard"})
        noise.unlink()
        print("A render-only composite Apply delivered exact 4096×4096 pixels where the PSD transfer would exceed its limit.")

        # A lost reply during capture leaves no temporary document, and unrelated tabs survive,
        # including a user tab with a PluginCraft-like name.
        command("file.new", {"name": "Interrupted Capture", "width": 96, "height": 64, "background": "white"})
        command("layer.new.layer", {"name": "Paint"})
        fill(blue, (8, 8, 48, 32))
        command("layer.new.layer", {"name": "Second"})
        fill([0.9, 0.7, 0.1], (40, 20, 30, 30))
        command("select.rect", {"x": 2, "y": 2, "width": 8, "height": 8})
        decoy = "PluginCraft Input 00000000-0000-0000-0000-000000000000"
        command("image.duplicate", {"name": decoy})
        command("document.activate", {"document": next(i for i, row in enumerate(session_rows()) if row["name"] == "Interrupted Capture")})
        source_doc = document()
        for withhold in ("image.imageSize", "image.duplicate"):
            tabs = sorted(tab_identities())
            with socketserver.ThreadingTCPServer(("127.0.0.1", 0), WithheldReply) as proxy:
                proxy.editor_port = port
                proxy.withhold = withhold
                proxy.withheld = []
                thread = threading.Thread(target=proxy.serve_forever, daemon=True)
                thread.start()
                try:
                    started = time.monotonic()
                    result = subprocess.run([runner, str(proxy.server_address[1]), token_file, exchange, "--composite-capture", "1536"],
                                            capture_output=True, text=True, timeout=60,
                                            env={**os.environ, "PLUGINCRAFT_TEST_REPLY_TIMEOUT": "3"})
                finally:
                    proxy.shutdown()
                    thread.join()
            assert result.returncode == 2 and proxy.withheld and proxy.withheld[0]["ok"], (withhold, result.stdout, result.stderr, proxy.withheld)
            assert time.monotonic() - started < 30
            assert sorted(tab_identities()) == tabs, (withhold, tab_identities(), tabs)
            command("document.activate", {"document": next(i for i, row in enumerate(session_rows()) if row["name"] == "Interrupted Capture")})
            assert document() == source_doc
        assert sum(row["name"] == decoy for row in session_rows()) == 1
        for name in ("Interrupted Capture", decoy):
            command("file.close", {"document": next(i for i, row in enumerate(session_rows()) if row["name"] == name), "save": "discard"})
        print("A lost reply during a reduced composite capture closed only PluginCraft's temporary document.")

        def run_format(name, mode, depth, makes_rgb_document=False):
            if makes_rgb_document:
                control(port, token, "app.open", {"path": name})
            else:
                command("file.new", {"name": name, "width": 1, "height": 1,
                                     "mode": mode.lower(), "depth": depth, "background": "white"})
            before = document()
            assert (before["mode"], before["depth"]) == (mode, depth), before
            result = subprocess.run([runner, str(port), token_file, exchange, "--formats"],
                                    capture_output=True, text=True, timeout=90)
            assert result.returncode == 0 and result.stdout.strip() == "1x1", (name, result.stderr)
            after = document()
            if makes_rgb_document:
                assert (after["mode"], after["depth"], after["path"]) == ("Rgb", 8, None), after
                state = control(port, token, "ui.inspect")
                original = next(row for row in state["session"]["documents"] if row["name"] == name)
                assert original["revision"] == before["revision"], original
                result_index = state["session"]["active"]
                assert state["session"]["documents"][result_index]["dirty"], state
                # Check the unsaved-work protection without depending on whether the
                # desktop's close dialog has rendered during this automation session.
                refused = control(port, token, "engine.execute", {
                    "command": "file.close", "params": {"document": result_index, "save": "ask"},
                }, expect_ok=False)
                assert "unsaved changes" in str(refused), (name, refused)
                assert document() == after
                verified = "Verified-" + name + ".png"
                control(port, token, "app.save", {"path": verified})
                actual = subprocess.check_output([runner, "--read-result", exchange / verified], text=True)
                assert actual.strip() == "128,128,128,255", actual
            else:
                assert (after["mode"], after["depth"]) == (mode, depth), after
                assert after["layers"][-1]["id"] == before["activeLayer"], after
                assert after["activeLayer"] != before["activeLayer"] and len(after["layers"]) == 2, after
                if depth == 32 and mode in ("Rgb", "Grayscale"):
                    command("layer.duplicate", {"document": "new", "documentName": "HDR verification"})
                    command("image.mode.bits8")
                    command("image.mode.rgb", {"profile": "srgb"})
                    verified = "Verified-" + name + ".png"
                    control(port, token, "app.save", {"path": verified})
                    actual = subprocess.check_output([runner, "--read-result", exchange / verified], text=True)
                    assert all(abs(a - b) <= 2 for a, b in zip(map(int, actual.strip().split(",")), (128, 128, 128, 255))), actual
                    command("file.close", {"save": "discard"})
            rows = control(port, token, "ui.inspect")["session"]["documents"]
            assert not any(r["name"].startswith(("PluginCraft Input ", "PluginCraft Color ")) for r in rows), rows

        run_format("RGB16", "Rgb", 16)
        run_format("RGB32", "Rgb", 32)
        run_format("Gray32", "Grayscale", 32)
        run_format("CMYK16", "Cmyk", 16)
        run_format("Lab8", "Lab", 8)
        cli = Path(os.environ.get("PLUGINCRAFT_TEST_CLI", Path(sys.argv[1]).with_name("photocraft-cli")))
        if cli.is_file():
            flat_modes = {
                "Indexed": ["--cmd", "image.mode.indexedColor"],
                "Bitmap": ["--cmd", "image.mode.grayscale", "--cmd", "image.mode.bitmap",
                           "--params", '{"method":"threshold"}'],
                "Duotone": ["--cmd", "image.mode.grayscale", "--cmd", "image.mode.duotone"],
                "Multichannel": ["--cmd", "image.mode.multichannel"],
            }
            for mode, operations in flat_modes.items():
                name = f"{mode}.psd"
                subprocess.run([cli, "run", "--new", '{"width":1,"height":1,"background":"white"}',
                                *operations, "--out", exchange / name], check=True, capture_output=True, text=True)
                run_format(name, mode, 8, True)
            print("Indexed Color, Bitmap, Duotone and Multichannel got separate RGB documents.")

            # Each pixel has ink in exactly one plate. With the custom display colours, a
            # rendered composite can never be mistaken for RGB's three-plane reinterpretation.
            plates = exchange / "SpotPlates.png"
            fixture(plates, ((0, 255, 255, 255), (255, 0, 255, 255), (255, 255, 0, 255)))
            for depth in (8, 16):
                name = f"CustomSpots{depth}.psd"
                operations = ["--cmd", "image.mode.multichannel"]
                if depth == 16:
                    operations += ["--cmd", "image.mode.bits16"]
                for index, color in enumerate(("#e42e9a", "#12f164", "#375dcb")):
                    operations += ["--cmd", "channel.options", "--params",
                                   json.dumps({"channel": index, "color": color, "solidity": 100})]
                subprocess.run([cli, "run", plates, "--no-gpu", *operations, "--out", exchange / name],
                               check=True, capture_output=True, text=True)
                control(port, token, "app.open", {"path": name})
                before = document()
                assert (before["mode"], before["depth"]) == ("Multichannel", depth), before
                result = subprocess.run([runner, str(port), token_file, exchange, "--capture-input"],
                                        capture_output=True, text=True, timeout=90)
                assert result.returncode == 0, (name, result.stderr)
                assert result.stdout.splitlines() == ["3x1", "228,46,154,255,18,241,100,255,55,93,203,255"], result.stdout
                assert document() == before
            print("Multichannel filter input kept the exact rendered custom spot colours at 8 and 16 bits.")

        def region_case(canvas, layer, position, area, marker, limit, move=False, reduce=False, depth=8, change_background=False):
            w, h = layer
            x, y = position
            rx, ry, rw, rh = area
            # A real RGBA image with different corner markers detects flips, shifts and resampling.
            row = bytes([0]) + bytes((0, 255, 0, 255)) * w
            first = row[:1] + bytes((255, 0, 0, 255)) + row[5:]
            last = row[:-4] + bytes((0, 0, 255, 128))
            rgba = first + row * (h - 2) + last
            path = exchange / "Region.png"
            path.write_bytes(b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0))
                             + png_chunk(b"sRGB", b"\0") + png_chunk(b"IDAT", zlib.compress(rgba)) + png_chunk(b"IEND", b""))
            del rgba
            command("file.new", {"name": "Layer region", "width": canvas[0], "height": canvas[1],
                                 "resolution": 300, "mode": "rgb", "depth": depth, "background": "white"})
            destination = control(port, token, "ui.inspect")["session"]["active"]
            control(port, token, "app.open", {"path": path.name})
            state = control(port, token, "ui.inspect")
            imported = state["session"]["active"]
            command("layer.copyToDocument", {"source": imported, "document": destination,
                                             "layers": [state["document"]["activeLayer"]], "offset": [x, y]})
            command("file.close", {"document": imported, "save": "discard"})
            before = document()
            assert before["layers"][0]["bounds"] == [x, y, w, h], before
            assert before["resolution"] == 300, before
            docs = control(port, token, "ui.inspect")["session"]["documents"]
            if reduce:
                result = subprocess.run([runner, str(port), token_file, exchange, "--reduced"],
                                        capture_output=True, text=True, timeout=90)
                assert result.returncode == 0 and result.stdout.strip() == "6x4", result.stderr
                after = document()
                filtered, source, background = after["layers"]
                assert filtered["bounds"] == [x, y, w, h] and "reduced resolution" in filtered["name"], filtered
                assert not source["visible"] and background == before["layers"][1], after
                command("file.close", {"save": "discard"})
                return
            args = [limit, rw, rh, x - rx, y - ry, w, h, marker[0] - rx, marker[1] - ry]
            with subprocess.Popen([runner, str(port), token_file, exchange, "--region", *map(str, args)],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as run:
                try:
                    assert select.select([run.stdout], [], [], 180)[0], "Region input timed out"
                    assert run.stdout.readline() == "ready\n", run.stderr.read()
                    assert document() == before
                    if change_background:
                        background_id = before["layers"][1]["id"]
                        command("layer.setProps", {"layer": background_id, "visible": False})
                        command("layer.setProps", {"layer": background_id, "visible": True})
                    if move:
                        command("layer.translate", {"dx": 1, "dy": 0})
                        changed = document()
                    _, error = run.communicate("apply\n", timeout=180)
                finally:
                    if run.poll() is None:
                        run.kill()
            after = document()
            if move:
                assert run.returncode == 2 and "bounds changed" in error and after == changed, (after, error)
            else:
                assert run.returncode == 0, error
                assert (after["width"], after["height"], after["resolution"]) == (*canvas, 300), after
                result, source, background = after["layers"]
                assert background == before["layers"][1] and result["visible"] and not source["visible"], after
                assert result["bounds"] == [min(x, marker[0]), min(y, marker[1]),
                                            max(x + w, marker[0] + 1) - min(x, marker[0]),
                                            max(y + h, marker[1] + 1) - min(y, marker[1])], result
                sample = command("document.sampleColor", {"x": marker[0], "y": marker[1], "sampleLayer": "current"})
                assert all(abs(a - b) < 0.005 for a, b in zip(sample, [1, 0, 1, 128/255], strict=True)), sample
            assert len(control(port, token, "ui.inspect")["session"]["documents"]) == len(docs)
            assert not any(item.is_dir() for item in exchange.iterdir()), list(exchange.iterdir())
            command("file.close", {"save": "discard"})

        region_case((5400, 7200), (4530, 2660), (261, 1338), (133, 1210, 4786, 2916), (260, 1338), 24_000_000)
        region_case((640, 640), (9, 6), (-3, 0), (-3, 0, 137, 134), (6, 0), 200_000)
        region_case((640, 640), (9, 6), (631, 633), (503, 505, 137, 135), (630, 632), 200_000, change_background=True)
        region_case((640, 640), (9, 6), (300, 300), (297, 297, 15, 12), (299, 299), 180, move=True)
        region_case((640, 640), (9, 6), (300, 300), (172, 172, 265, 262), (299, 299), 200_000, depth=32)
        region_case((640, 640), (9, 6), (300, 300), (300, 300, 9, 6), (300, 300), 24, reduce=True)
        print("Native layer regions retained RGBA, integer placement, off-canvas pixels and effect margins on Apply.")

        fixture(exchange / "Reduced.png")
        control(port, token, "app.open", {"path": "Reduced.png"})
        command("image.imageSize", {"width": 20, "height": 12})
        before = document()
        result = subprocess.run([runner, str(port), token_file, exchange, "--reduced"],
                                capture_output=True, text=True, timeout=90)
        assert result.returncode == 0 and result.stdout.strip() == "6x3", result.stderr
        after = document()
        assert (after["width"], after["height"]) == (20, 12), after
        assert after["layers"][-1]["id"] == before["activeLayer"] and not after["layers"][-1]["visible"], after
        assert after["activeLayer"] != before["activeLayer"] and "reduced resolution" in after["layers"][0]["name"], after
        rows = control(port, token, "ui.inspect")["session"]["documents"]
        assert not any(r["name"].startswith("PluginCraft Input ") or r["name"] == "result.png" for r in rows), rows

        print("PhotoCraft applied exact RGBA after reselecting or hiding another layer, and rejected stale output after editing the source or reopening the file.")
        print("Two Applies preserved alpha, retained both results, and replayed a lost commit reply without a duplicate.")
        print("Layered modes retained their canvas and format, and RGB/Gray HDR results retained their midtones.")
        print("A reduced-resolution filter result was scaled back to the original canvas and temporary documents were closed.")
    except Exception:
        print(log_path.read_text(), file=sys.stderr)
        raise
    finally:
        if editor.poll() is None:
            editor.terminate()
            try:
                editor.wait(timeout=5)
            except subprocess.TimeoutExpired:
                editor.kill()
                editor.wait()
PY
