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
import Foundation

let args = CommandLine.arguments
do {
    if args[1] == "--reply-numbers" {
        let data = Data("[9223372036854775808,9223372036854775807,true]".utf8)
        guard case .array(let values) = try JSONValue(foundation: JSONSerialization.jsonObject(with: data)),
              values.count == 3, case .number(let wide) = values[0],
              wide == 9_223_372_036_854_775_808.0,
              case .integer(Int64.max) = values[1], case .boolean(true) = values[2] else {
            preconditionFailure("Parsed worker replies changed the type or sign of a number.")
        }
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
                let worker = try NativeActionWorkspace(executable: URL(fileURLWithPath: args[5]), source: session.actionSource())
                _ = try worker.perform([:], command: "begin")
                _ = try worker.perform(["descriptor": .object(["_obj": .string("newPlacedLayer")])], command: "step")
                let result = try worker.perform(["preferLayeredResult": .boolean(false)], command: "finish")
                precondition(result.renderedFile != nil && result.editableResult != nil)
                guard case .boolean(true) = try session.applyNative(result) else {
                    preconditionFailure("Expected a separate RGB result.")
                }
            }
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
            let executable = URL(fileURLWithPath: args[5])
            let file = URL(fileURLWithPath: args[6])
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
                let worker = try NativeActionWorkspace(executable: executable, source: source)
                _ = try worker.perform([:], command: "begin")
                let descriptor: [String: JSONValue] = [
                    "_obj": .string("placeEvent"), "null": .object(["_kind": .string("local"), "_path": .string("")]),
                    "freeTransformCenterState": .object(["_enum": .string("quadCenterState"), "_value": .string("QCSAverage")]),
                    "offset": .object(["_obj": .string("offset"),
                        "horizontal": .object(["_unit": .string("pixelsUnit"), "_value": .integer(0)]),
                        "vertical": .object(["_unit": .string("pixelsUnit"), "_value": .integer(0)])]),
                    "_options": .object(["dialogOptions": .string("dontDisplay")])
                ]
                _ = try worker.perform(["descriptor": .object(descriptor), "assetName": .string(file.lastPathComponent)], command: "step",
                    asset: .init(path: file.lastPathComponent, data: try Data(contentsOf: file), immutable: false))
                let result = try worker.perform(["preferLayeredResult": .boolean(true)], command: "finish")
                guard case .object(let outcome) = try session.applyNative(result, placingAsset: true),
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


def control(port, token, method, params=None):
    # A connection per call keeps both the fixture and the bridge independent of idle timeouts.
    with socket.create_connection(("127.0.0.1", port), timeout=30) as conn, conn.makefile("rwb") as wire:
        def request(name, arguments):
            wire.write(json.dumps({"id": name, "method": name, "params": arguments}).encode() + b"\n")
            wire.flush()
            reply = json.loads(wire.readline())
            assert reply["id"] == name and reply["ok"], reply
            return reply["result"]

        nonce = secrets.token_hex(32)
        challenge = request("auth.challenge", {"clientNonce": nonce})
        server_nonce = challenge["serverNonce"]

        def proof(role):
            message = f"photocraft-control-v1 {role}\n{nonce}\n{server_nonce}".encode()
            return hmac.new(token.encode(), message, hashlib.sha256).hexdigest()

        assert hmac.compare_digest(challenge["serverProof"], proof("server"))
        request("auth", {"proof": proof("client")})
        return request(method, params or {})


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

        control(port, token, "app.open", {"path": placement})
        original = document()["layers"][0]
        subprocess.run([runner, str(port), token_file, exchange, "--place-asset", sys.argv[1], exchange / asset],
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
        subprocess.run([runner, str(port), token_file, exchange, "--place-asset", sys.argv[1], exchange / asset, "--smart-selection"],
                       check=True, timeout=75)
        smart_source = document()
        assert len(smart_source["layers"]) == 4 and smart_source["layers"][2]["id"] == existing, smart_source
        assert all(layer["kind"] == "Smart Object" for layer in smart_source["layers"][:3])

        control(port, token, "app.open", {"path": selection_canvas})
        original_id = document()["activeLayer"]
        with subprocess.Popen([runner, str(port), token_file, exchange, "--place-asset", sys.argv[1], exchange / asset, "--selection"],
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

        command("layer.select", {"layer": group})
        before = document()
        subprocess.run([runner, str(port), token_file, exchange, "--place-asset", sys.argv[1],
                        exchange / asset, "--composite-selection"], check=True, timeout=75)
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
                control(port, token, "ui.menu.invoke", {"id": "file.close"})
                assert any(dialog["id"] == "discard" for dialog in control(port, token, "ui.inspect")["dialogs"])
                control(port, token, "ui.dialog.cancel", {"dialog": "discard"})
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
            assert not any(item.is_dir() for item in exchange.iterdir())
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
