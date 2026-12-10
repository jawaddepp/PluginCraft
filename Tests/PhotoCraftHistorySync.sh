#!/bin/sh
# Drives PhotoCraftBridge.LayerSession against a synthetic PhotoCraft control server that models
# documents, guarded commands, Smart Object replacement, Undo and Redo. It needs no editor app.
# PLUGINCRAFT_HISTORY_STAMPS=fresh models an editor whose content stamps change on every Undo.
# With a patched editor executable as the argument, the history cases instead run against an
# isolated instance of that editor, with its own native action worker producing every result.
set -eu
editor=
if [ "$#" -gt 1 ] || { [ "$#" -eq 1 ] && [ ! -x "$1" ]; }; then
    printf '%s\n' "Usage: $0 ['/path/to/PhotoCraft with PluginCraft.app/Contents/MacOS/PhotoCraft']" >&2
    exit 2
fi
if [ "$#" -eq 1 ]; then
    case "$1" in
        /*) editor=$1 ;;
        *) editor=$PWD/$1 ;;
    esac
fi
cd "$(dirname "$0")/.."

if [ -z "$editor" ]; then
python3 - "${PLUGINCRAFT_HISTORY_STAMPS:-stable}" "${PLUGINCRAFT_HISTORY_BASELINE:-0}" <<'PY'
import contextlib
import hashlib
import hmac
import json
import os
from pathlib import Path
import secrets
import signal
import socket
import socketserver
import struct
import subprocess
import sys
import tempfile
import threading
import weakref
import zlib

STAMP_MODE = sys.argv[1]
BASELINE = sys.argv[2] == "1"
assert STAMP_MODE in ("stable", "fresh")

HARNESS = r'''
import Foundation

let args = CommandLine.arguments
let bridge = PhotoCraftBridge(port: UInt16(args[1])!, tokenFile: URL(fileURLWithPath: args[2]),
                              workspace: URL(fileURLWithPath: args[3]))
let scenario = args[4]
let exchange = URL(fileURLWithPath: args[3])

func say(_ line: String) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }
func wait(_ step: String) {
    say(step)
    guard readLine() == "go" else { exit(3) }
}

/// A worker's finished editable result: one embedded Smart Object with these generator settings.
func answer(_ preset: String, size: [Int]) throws -> NativeActionWorkspace.Answer {
    let file = exchange.appendingPathComponent("worker-\(UUID().uuidString).pcraft")
    let layer: [String: Any] = ["kind": "Smart Object", "name": "Halftone", "settings": ["preset": preset]]
    try JSONSerialization.data(withJSONObject: ["width": size[0], "height": size[1], "layers": [layer]]).write(to: file)
    let state: [String: Any] = ["activeLayer": 1, "layers": [["id": 1, "kind": "Smart Object", "name": "Halftone",
                                                               "actionProperties": ["generatorSettings": ["preset": preset]]]]]
    return NativeActionWorkspace.Answer(result: nil, editableResult: .init(
        source: .init(file: file, layerIndex: 0), layer: try NativeActionWorkspace.EditableLayer(state: state)))
}

/// Set by `sync-interrupted <step>`: the next effect read waits there, as when more Undo or Redo
/// arrives while a large effect is still being read.
nonisolated(unsafe) var interruptRead: String?

/// Reads an exported source the way a worker's `begin` would report its active Smart Object.
func metadata(_ source: NativeActionWorkspace.Source) throws -> NativeActionWorkspace.EditableLayer {
    if let step = interruptRead {
        interruptRead = nil
        wait(step)
    }
    let data = try JSONSerialization.jsonObject(with: Data(contentsOf: source.file)) as! [String: Any]
    let layers = data["layers"] as! [[String: Any]]
    let layer = layers[source.layerIndex!]
    var properties: [String: Any] = [:]
    properties["generatorSettings"] = layer["settings"]
    return try NativeActionWorkspace.EditableLayer(state: ["activeLayer": 1, "layers": [
        ["id": 1, "kind": layer["kind"]!, "name": layer["name"]!, "actionProperties": properties]]])
}

func preset(_ value: JSONValue) -> String? {
    guard case .object(let outcome) = value, case .object(let layer)? = outcome["editableLayer"],
          case .object(let settings)? = layer["generatorSettings"], case .string(let name)? = settings["preset"] else { return nil }
    return name
}

func apply(_ session: PhotoCraftBridge.LayerSession, _ name: String) -> String {
    do {
        let value = try session.applyNative(try answer(name, size: [8, 8]))
        return "applied \(preset(value) ?? "?")"
    } catch {
        return "error \(error.localizedDescription)"
    }
}

#if HISTORY_SYNC
func sync(_ session: PhotoCraftBridge.LayerSession) -> String {
    do {
        switch try session.synchronizeHistory(readEffect: { .init(layer: try metadata($0), state: nil) }) {
        case .unchanged: return "sync unchanged"
        case .pending: return "sync pending"
        case .stale: return "sync stale"
        case .busy: return "sync busy"
        case .reset: return "sync reset key=\(session.editorDestinationKey() == nil ? "none" : "set")"
        case .restored(let effect, let key):
            guard key == session.editorDestinationKey(), UUID(uuidString: key) != nil else { return "sync bad-key" }
            let layer = effect.layer
            var name = "?"
            if case .object(let settings)? = layer.generatorSettings, case .string(let value)? = settings["preset"] { name = value }
            return "sync restored \(name)"
        }
    } catch {
        return "sync error \(error.localizedDescription)"
    }
}
#else
func sync(_ session: PhotoCraftBridge.LayerSession) -> String { "sync unavailable" }
#endif

do {
    let session = try bridge.prepareLayer(filterName: "History Test", allowsEditable: true)
    var keys: [String?] = [session.editorDestinationKey()]
    for line in args[5...] {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        switch parts[0] {
        case "apply": say(apply(session, parts[1]))
        case "sync": say(sync(session))
        case "sync-interrupted":
            interruptRead = parts[1]
            say(sync(session))
        case "key":
            let key = session.editorDestinationKey()
            say("key \(key == nil ? "none" : keys.contains(key) ? "old" : "new")")
            keys.append(key)
        case "source":
            let source = session.actionSource()
            var name = "flat"
            if source.layerIndex != nil {
                name = "?"
                if let layer = try? metadata(source), case .object(let settings)? = layer.generatorSettings,
                   case .string(let value)? = settings["preset"] { name = value }
            }
            say("source \(name)")
        case "format":
            // The editable source the next Apply's worker opens: its document format and layer.
            let source = session.actionSource()
            say("format \(source.layerIndex == nil ? "flat" : "\(source.file.pathExtension) \(source.layerIndex!)")")
        default: wait(line)
        }
    }
    say("done")
} catch {
    say("fatal \(error.localizedDescription)")
    exit(1)
}
'''

def png(width, height):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xffffffff)
    raw = b"".join(b"\0" + bytes((90, 120, 150, 255)) * width for _ in range(height))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


class State:
    """An immutable document version. Python identity stands in for the editor's Arc identity."""
    def __init__(self, layers):
        self.layers = tuple(dict(layer) for layer in layers)


class Doc:
    def __init__(self, model, name, path, size, layers, active):
        model.opens += 1
        self.open_stamp = model.opens
        self.name, self.path, self.size = name, path, size
        self.revision, self.dirty = 1, path is None
        self.state = State(layers)
        self.mask_overlay_own = False
        self.active_layer, self.selected = active, [active] if active is not None else []
        self.undo, self.redo = [], []

    def commit(self, layers, active):
        self.undo.append((self.state, self.active_layer))
        self.redo.clear()
        self.state = State(layers)
        self.active_layer, self.selected = active, [active]
        self.revision += 1
        self.dirty = True


class Model:
    def __init__(self, exchange):
        self.exchange = exchange
        self.lock = threading.RLock()
        self.opens = 0
        self.ids = 100
        self.stamp_counter = 0
        self.stamps = {}
        self.docs = []
        self.active = None
        # The format of each Smart Object snapshot the bridge saved, and whether the next one is
        # larger than the 384 MiB transfer budget.
        self.snapshots = []
        self.oversize = False
        # Duplicates of the effect report no Smart Object source, as an unknown source would.
        self.unreported_copies = False

    def new_id(self):
        self.ids += 1
        return self.ids

    def stamp(self, doc):
        entries = [(ref, stamp) for ref, stamp in self.stamps.get(doc.open_stamp, []) if ref() is not None]
        for ref, stamp in entries:
            if ref() is doc.state:
                break
        else:
            self.stamp_counter += 1
            stamp = self.stamp_counter
            entries.append((weakref.ref(doc.state), stamp))
        if STAMP_MODE == "fresh":
            entries = [(ref, value) for ref, value in entries if ref() is doc.state]
        self.stamps[doc.open_stamp] = entries
        return stamp

    def inspect(self):
        rows = [{"index": i, "name": d.name, "path": d.path, "width": d.size[0], "height": d.size[1],
                 "revision": d.revision, "dirty": d.dirty} for i, d in enumerate(self.docs)]
        document = {}
        if self.active is not None:
            d = self.docs[self.active]
            document = {"name": d.name, "mode": "Rgb", "depth": 8, "resolution": 72.0, "hasSelection": False,
                        "quickMask": False, "channels": {"target": {"kind": "composite"}, "selectedColors": None},
                        "activeLayer": d.active_layer, "selectedLayers": d.selected,
                        "layers": [self.public(layer) for layer in d.state.layers]}
        return {"session": {"documents": rows, "active": self.active}, "document": document,
                "view": {"zoom": 1.0}, "dialogs": [], "pluginCraftGuardVersion": 1,
                "pluginCraftOpenStamps": [d.open_stamp for d in self.docs],
                "pluginCraftContentStamps": [self.stamp(d) for d in self.docs]}

    @staticmethod
    def public(layer):
        row = {"id": layer["id"], "name": layer["name"], "kind": layer["kind"], "visible": layer.get("visible", True),
               "blend": "Normal", "clipped": False, "opacity": 1.0, "fill": 1.0, "hasMask": False, "hasVectorMask": False}
        if layer["kind"] == "Smart Object" and layer.get("source", "embedded") is not None:
            # As PhotoCraft reports it; a layer embedded in a PSD also reports "embedded".
            row["smartSource"] = {"kind": layer.get("source", "embedded")}
        return row

    def verify(self, guard):
        changed = "The PhotoCraft document or selection changed during the PluginCraft handoff."
        if "active" in guard and guard["active"] != self.active:
            raise ValueError(changed)
        if "activeLayer" in guard:
            current = self.docs[self.active].active_layer if self.active is not None else None
            if guard["activeLayer"] != current:
                raise ValueError(changed)
        for expected in guard["documents"]:
            if not 0 <= expected["index"] < len(self.docs):
                raise ValueError(changed)
            d = self.docs[expected["index"]]
            if (d.open_stamp != expected["openStamp"] or d.revision != expected["revision"]
                    or self.stamp(d) != expected["contentStamp"]):
                raise ValueError(changed)

    def close(self, index):
        del self.docs[index]
        if not self.docs:
            self.active = None
        elif self.active == index:
            self.active = min(index, len(self.docs) - 1)
        elif self.active > index:
            self.active -= 1

    def execute(self, name, p):
        if name == "actions.list":
            return {"recording": None}
        if name == "document.activate":
            self.active = p["document"]
            return {}
        if name == "file.close":
            self.close(p["document"])
            return {}
        if name == "layer.duplicate":
            source = self.docs[self.active]
            layer = dict(next(l for l in source.state.layers if l["id"] == p["layer"]), id=self.new_id())
            if self.unreported_copies:
                layer["source"] = None
            self.docs.append(Doc(self, p["documentName"], None, source.size, [layer], layer["id"]))
            self.active = len(self.docs) - 1
            return {"document": self.active, "layer": layer["id"]}
        if name == "layer.copyToDocument":
            source, target = self.docs[p["source"]], self.docs[p["document"]]
            copied = [dict(next(l for l in source.state.layers if l["id"] == i)) for i in p["layers"]]
            layers = [dict(l) for l in target.state.layers]
            hidden = set(p.get("pluginCraftHideLayers") or [])
            for layer in layers:
                if layer["id"] in hidden:
                    layer["visible"] = False
            replace = p.get("pluginCraftReplaceLayer")
            if replace is not None:
                index = next(i for i, l in enumerate(layers) if l["id"] == replace)
                layers[index] = dict(copied[0], id=replace, name=p.get("name") or copied[0]["name"])
                ids = [replace]
            else:
                ids = []
                for layer in copied:
                    layer.update(id=self.new_id(), name=p.get("name") or layer["name"], visible=True)
                    ids.append(layer["id"])
                layers = list(reversed(copied)) + layers
            target.commit(layers, ids[-1])
            self.active = p["document"]
            return {"layers": ids}
        raise ValueError(f"Unsupported synthetic command {name}")

    def handle(self, method, p):
        with self.lock:
            if method == "ui.inspect":
                return self.inspect()
            guard = p.get("pluginCraftGuard")
            if guard is not None:
                self.verify(guard)
            if method == "engine.execute":
                result = self.execute(p["command"], p.get("params", {}))
            elif method == "app.open":
                path = os.path.realpath(p["path"])
                data = json.loads(Path(path).read_text())
                layers = [dict(l, id=self.new_id()) for l in data["layers"]]
                self.docs.append(Doc(self, Path(path).name, path, [data["width"], data["height"]], layers, layers[0]["id"]))
                self.active = len(self.docs) - 1
                result = {"path": path, "document": self.active}
            elif method == "app.save":
                d = self.docs[self.active]
                if not d.mask_overlay_own:
                    # As PhotoCraft 0.24.5, a document's first save writes its Layer Mask Display
                    # Options into it: a new content version that is not a history step, so the
                    # revision and unsaved state stay as they were.
                    d.mask_overlay_own = True
                    d.state = State(d.state.layers)
                path = Path(p["path"])
                if path.suffix == ".png":
                    path.write_bytes(png(*d.size))
                else:
                    # The editor picks the document format from the extension.
                    path.write_text(json.dumps({"format": path.suffix, "width": d.size[0], "height": d.size[1],
                                                "layers": list(d.state.layers)}))
                    if self.oversize:
                        os.truncate(path, 384 * 1024 * 1024 + 1)
                    self.snapshots.append(path.suffix)
                    d.path, d.dirty = os.path.realpath(path), False
                result = {}
            else:
                raise ValueError(f"Unsupported synthetic method {method}")
            if guard is not None:
                result["pluginCraftState"] = self.inspect()
            return result

    # Editor-side actions the user takes between panel operations.
    def undo(self, index=0):
        with self.lock:
            d = self.docs[index]
            state, active = d.undo.pop()
            d.redo.append((d.state, d.active_layer))
            d.state, d.active_layer, d.selected = state, active, [active]
            d.revision += 1

    def redo(self, index=0):
        with self.lock:
            d = self.docs[index]
            state, active = d.redo.pop()
            d.undo.append((d.state, d.active_layer))
            d.state, d.active_layer, d.selected = state, active, [active]
            d.revision += 1

    def paint(self, index=0):
        """An ordinary edit: a new pixel layer above the selection, then reselect the effect."""
        with self.lock:
            d = self.docs[index]
            effect = d.active_layer
            d.commit([{"id": self.new_id(), "name": "Paint", "kind": "Pixel"}] + list(d.state.layers), effect)

    def edit_effect(self, index=0):
        """Changes the effect itself outside PluginCraft (a different Smart Object source)."""
        with self.lock:
            d = self.docs[index]
            layers = [dict(l, settings={"preset": "Outside"}) if l["id"] == d.active_layer else dict(l) for l in d.state.layers]
            d.commit(layers, d.active_layer)

    def select_other(self, index=0):
        with self.lock:
            d = self.docs[index]
            other = next(l["id"] for l in d.state.layers if l["id"] != d.active_layer)
            d.active_layer, d.selected = other, [other]
            d.revision += 1

    def reselect(self, layer_id, index=0):
        with self.lock:
            d = self.docs[index]
            d.active_layer, d.selected = layer_id, [layer_id]
            d.revision += 1

    def reopen(self, index=0):
        with self.lock:
            d = self.docs[index]
            fresh = Doc(self, d.name, d.path, d.size, d.state.layers, d.active_layer)
            fresh.dirty = False
            self.docs[index] = fresh


def serve(model, token):
    class Handler(socketserver.StreamRequestHandler):
        def handle(self):
            nonce = None
            server_nonce = secrets.token_hex(32)
            authenticated = False
            for line in self.rfile:
                request = json.loads(line)
                method, params = request["method"], request.get("params") or {}
                try:
                    if method == "auth.challenge":
                        nonce = params["clientNonce"]
                        message = f"photocraft-control-v1 server\n{nonce}\n{server_nonce}".encode()
                        result = {"serverNonce": server_nonce,
                                  "serverProof": hmac.new(token.encode(), message, hashlib.sha256).hexdigest()}
                    elif method == "auth":
                        message = f"photocraft-control-v1 client\n{nonce}\n{server_nonce}".encode()
                        if not hmac.compare_digest(params["proof"], hmac.new(token.encode(), message, hashlib.sha256).hexdigest()):
                            raise ValueError("bad proof")
                        authenticated, result = True, {}
                    elif not authenticated:
                        raise ValueError("unauthenticated")
                    else:
                        result = model.handle(method, params)
                    reply = {"id": request["id"], "ok": True, "result": result}
                except Exception as error:  # Every refusal is a control error reply, as in PhotoCraft.
                    reply = {"id": request["id"], "ok": False, "error": str(error)}
                self.wfile.write(json.dumps(reply).encode() + b"\n")
                self.wfile.flush()

    class Server(socketserver.ThreadingTCPServer):
        daemon_threads = True
        allow_reuse_address = True

    server = Server(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


SCENARIO_SECONDS = float(os.environ.get("PLUGINCRAFT_HISTORY_SCENARIO_SECONDS", "180"))


def descendants(pid):
    found = []
    for child in subprocess.run(["pgrep", "-P", str(pid)], capture_output=True, text=True).stdout.split():
        found += [int(child), *descendants(int(child))]
    return found


def stop(process):
    """Stops only this scenario's runner, its process group, and the workers it started."""
    if process.poll() is not None:
        return []
    stopped = [*descendants(process.pid), process.pid]
    for pid in stopped:
        with contextlib.suppress(ProcessLookupError, PermissionError):
            os.kill(pid, signal.SIGKILL)
    with contextlib.suppress(ProcessLookupError, PermissionError):
        os.killpg(process.pid, signal.SIGKILL)
    process.wait()
    return stopped


@contextlib.contextmanager
def scenario_deadline(process, name, lines):
    """Ends a scenario that stops making progress, so a hung runner or worker fails the gate promptly."""
    expired = threading.Event()
    stopped = []

    def expire():
        expired.set()
        stopped.extend(stop(process))

    timer = threading.Timer(SCENARIO_SECONDS, expire)
    timer.daemon = True
    timer.start()
    try:
        yield
    finally:
        timer.cancel()
        stop(process)
        if expired.is_set():
            raise AssertionError(f"{name}: no result within {SCENARIO_SECONDS:g}s; stopped its runner and workers "
                                 f"(pids {stopped}). Output so far: {lines}")


with tempfile.TemporaryDirectory(prefix="plugincraft-history-") as directory:
    root = Path(directory).resolve()
    exchange = root / "Exchange"
    exchange.mkdir(mode=0o700)
    (root / "main.swift").write_text(HARNESS)
    runner = root / "history-sync"
    flags = [] if BASELINE else ["-D", "HISTORY_SYNC"]
    subprocess.run(["xcrun", "swiftc", "-O", "-swift-version", "6", *flags,
                    "Sources/PhotoCraftBridge.swift", "Sources/UXPPixels.swift", "Sources/NativeActionWorkspace.swift",
                    "Sources/CCXPackage.swift", "Shared/UXPWire.swift", root / "main.swift", "-o", runner], check=True)
    token = secrets.token_hex(32)
    token_file = root / "control.token"
    token_file.write_text(token)
    token_file.chmod(0o600)

    def run(name, layers, steps, actions=None, status=0, setup=None):
        model = Model(exchange)
        model.docs.append(Doc(model, "Canvas.png", str(exchange / "Canvas.png"), [8, 8], layers, layers[0]["id"]))
        model.docs[0].dirty = False
        model.active = 0
        if setup:
            setup(model)
        server = serve(model, token)
        try:
            lines = []
            with subprocess.Popen([runner, str(server.server_address[1]), token_file, exchange, name, *steps],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
                                  start_new_session=True) as process, scenario_deadline(process, name, lines):
                for line in process.stdout:
                    line = line.rstrip("\n")
                    lines.append(line)
                    if line in (actions or {}):
                        actions[line](model)
                        process.stdin.write("go\n")
                        process.stdin.flush()
                assert process.wait() == status, lines
        finally:
            server.shutdown()
            server.server_close()
        history = [len(d.undo) for d in model.docs]
        assert len(model.docs) == 1, f"{name}: temporary documents stayed open: {[d.name for d in model.docs]}"
        return [line for line in lines if line not in (actions or {})], history[0], model

    smart = [{"id": 1, "name": "Photo", "kind": "Smart Object", "settings": {"preset": "Original"}},
             {"id": 2, "name": "Background", "kind": "Pixel"}]
    undo = {"undo": lambda m: m.undo(), "redo": lambda m: m.redo(), "undo2": lambda m: (m.undo(), m.undo())}

    if BASELINE:
        # Reproduces the observed failure on the unmodified bridge: Apply after an Undo.
        lines, steps, _ = run("baseline", smart, ["apply Midcentury", "apply Marker", "undo", "apply Moonlight"], undo)
        print(f"baseline[{STAMP_MODE}]: {lines} history={steps}")
        assert lines[:2] == ["applied Midcentury", "applied Marker"], lines
        assert lines[2].startswith("error The document changed in PhotoCraft. Reopen the panel"), lines
        assert steps == 1, "a refused Apply must not add history"
        sys.exit(0)

    results = {}

    def case(name, layers, steps, actions, expected, history, status=0, setup=None):
        lines, undo_steps, model = run(name, layers, steps, actions, status, setup)
        expected = expected + ["done"] if status == 0 else expected
        assert lines == expected, f"{name}[{STAMP_MODE}]:\n  got      {lines}\n  expected {expected}"
        assert undo_steps == history, f"{name}: history depth {undo_steps}, expected {history}"
        results[name] = "ok"
        return model

    # The temporary input document gets a new content version from PluginCraft's own save of it,
    # with the same revision and unsaved state; it must still be closed (`run` counts documents).
    case("saved-input-closed", [{"id": 1, "name": "Photo", "kind": "Pixel"}], ["apply Midcentury"], undo,
         ["applied Midcentury"], 1)

    if STAMP_MODE == "fresh":
        # Without stable history versions, the bridge must keep refusing exactly as before.
        case("fresh-undo", smart, ["apply Midcentury", "apply Marker", "undo", "sync", "apply Moonlight"], undo,
             ["applied Midcentury", "applied Marker", "sync stale",
              "error The document changed in PhotoCraft. Reopen the panel to use the current version."], 1)
    else:
        # In-place Applies keep the opening key. Undo restores the earlier effect: the panel learns
        # its settings, a new key revokes old
        # references, the next Apply edits that version in place and adds exactly one step.
        case("undo-then-apply", smart,
             ["apply Midcentury", "apply Marker", "key", "undo", "sync", "key", "source", "sync", "apply Moonlight", "source"], undo,
             ["applied Midcentury", "applied Marker", "key old", "sync restored Midcentury", "key new", "source Midcentury",
              "sync unchanged", "applied Moonlight", "source Moonlight"], 2)
        # Redo returns to the newer version the same way, and so does a round trip.
        case("undo-redo", smart,
             ["apply Midcentury", "apply Marker", "undo", "sync", "redo", "sync", "apply Pen"], undo,
             ["applied Midcentury", "applied Marker", "sync restored Midcentury", "sync restored Marker", "applied Pen"], 3)
        # More Undo or Redo while the restored effect is read: nothing is adopted, and the next
        # check follows the version the editor shows last, never the one it showed before.
        case("redo-during-read", smart,
             ["apply Midcentury", "apply Marker", "undo", "key", "sync-interrupted redo", "key", "source", "sync", "key",
              "apply Pen"], undo,
             ["applied Midcentury", "applied Marker", "key old", "sync busy", "key old", "source Marker",
              "sync unchanged", "key old", "applied Pen"], 3)
        case("undo-during-read", smart,
             ["apply Midcentury", "apply Marker", "apply Pen", "undo", "key", "sync-interrupted undo", "key", "sync", "key",
              "source", "apply Moonlight"], undo,
             ["applied Midcentury", "applied Marker", "applied Pen", "key old", "sync busy", "key old",
              "sync restored Midcentury", "key new", "source Midcentury", "applied Moonlight"], 2)
        # Undoing every Apply returns to the captured Smart Object and its own settings.
        case("undo-first-apply", smart,
             ["apply Midcentury", "apply Marker", "undo2", "sync", "apply Moonlight"], undo,
             ["applied Midcentury", "applied Marker", "sync restored Original", "applied Moonlight"], 1)
        # A burst of Applies with syncs between them never rewinds the session.
        burst = []
        for name in ("Poster", "Primary", "Pluribus", "Plastic", "Pen", "Sequence", "Orange", "White", "Duotone", "Midcentury"):
            burst += ["sync", f"apply {name}"]
        case("burst", smart, burst, undo, [x for n in ("Poster", "Primary", "Pluribus", "Plastic", "Pen", "Sequence",
                                                        "Orange", "White", "Duotone", "Midcentury")
                                           for x in ("sync unchanged", f"applied {n}")], 10)
        # Any other edit after the Undo is not this session's history: nothing changes and Apply refuses.
        refusal = "error The document changed in PhotoCraft. Reopen the panel to use the current version."
        case("edit-after-undo", smart, ["apply Midcentury", "apply Marker", "edit", "sync", "apply Moonlight"],
             {"edit": lambda m: (m.undo(), m.paint())},
             ["applied Midcentury", "applied Marker", "sync stale", refusal], 2)
        case("effect-edited", smart, ["apply Midcentury", "edit", "sync", "apply Moonlight"],
             {"edit": lambda m: m.edit_effect()}, ["applied Midcentury", "sync stale", refusal], 2)
        case("reopened", smart, ["apply Midcentury", "apply Marker", "reopen", "sync", "apply Moonlight"],
             {"reopen": lambda m: (m.undo(), m.reopen())},
             ["applied Midcentury", "applied Marker", "sync unchanged",
              "error PhotoCraft could not verify the original document. Open the filter again to use the current layer."], 0)
        # A different selection defers recovery; reselecting the effect lets it finish.
        case("wrong-selection", smart,
             ["apply Midcentury", "apply Marker", "other", "sync", "apply Moonlight", "back", "sync", "apply Moonlight"],
             {"other": lambda m: (m.undo(), m.select_other()), "back": lambda m: m.reselect(1)},
             ["applied Midcentury", "applied Marker", "sync pending", refusal, "sync restored Midcentury", "applied Moonlight"], 2)
        # From a pixel layer, undoing the first Apply removes the effect: reset to the captured layer,
        # and the next Apply makes a new effect rather than addressing the undone layer.
        pixel = [{"id": 1, "name": "Photo", "kind": "Pixel"}]
        case("pixel-first-apply", pixel,
             ["apply Midcentury", "apply Marker", "undo2", "sync", "source", "apply Moonlight", "source"], undo,
             ["applied Midcentury", "applied Marker", "sync reset key=none", "source flat", "applied Moonlight",
              "source Moonlight"], 1)

        # An embedded Smart Object, including one embedded in a PSD, is snapshotted in PhotoCraft's
        # native format when the panel opens and after each history restore, so its contents are
        # never converted to PSB again. Each restore makes its own fresh export.
        model = case("native-snapshots", smart,
                     ["format", "apply Midcentury", "apply Marker", "undo", "sync", "format", "source", "redo", "sync",
                      "format", "undo", "sync", "format", "apply Moonlight", "format"], undo,
                     ["format pcraft 0", "applied Midcentury", "applied Marker", "sync restored Midcentury",
                      "format pcraft 0", "source Midcentury", "sync restored Marker", "format pcraft 0",
                      "sync restored Midcentury", "format pcraft 0", "applied Moonlight", "format pcraft 0"], 2)
        assert model.snapshots == [".pcraft"] * 4, model.snapshots
        # When the duplicate does not report embedded contents, the PSD export remains the fallback.
        model = case("unreported-source", smart,
                     ["format", "apply Midcentury", "apply Marker", "undo", "sync", "format", "apply Moonlight"], undo,
                     ["format psd 0", "applied Midcentury", "applied Marker", "sync restored Midcentury", "format psd 0",
                      "applied Moonlight"], 2, setup=lambda m: setattr(m, "unreported_copies", True))
        assert model.snapshots == [".psd", ".psd"], model.snapshots
        # A linked Smart Object is still refused before anything is exported.
        linked = [dict(smart[0], source="linked"), smart[1]]
        model = case("linked-source", linked, [], undo,
                     ["fatal Editable Photoshop actions need an embedded Smart Object in an 8-bit RGB document."], 0, status=1)
        assert model.snapshots == [], model.snapshots
        # A snapshot above the transfer budget is refused, removed and never adopted, when the panel
        # opens and after a restore; the next check exports the version again.
        too_large = "The editable Smart Object source exceeds the supported transfer size."
        case("oversized-snapshot", smart, [], undo, [f"fatal {too_large}"], 0, status=1,
             setup=lambda m: setattr(m, "oversize", True))

        def oversized_undo(m):
            m.undo()
            m.oversize = True
            m.history_files = set(exchange.rglob("history-*"))

        def no_new_history_files(m):
            assert set(exchange.rglob("history-*")) == m.history_files, set(exchange.rglob("history-*")) - m.history_files

        model = case("oversized-restore", smart,
                     ["apply Midcentury", "apply Marker", "big", "sync", "leftover", "key", "source", "fits", "sync", "key",
                      "apply Moonlight"],
                     {"big": oversized_undo, "leftover": no_new_history_files,
                      "fits": lambda m: setattr(m, "oversize", False)},
                     ["applied Midcentury", "applied Marker", f"sync error {too_large}", "key old", "source Marker",
                      "sync restored Midcentury", "key new", "applied Moonlight"], 2)
        assert model.snapshots == [".pcraft"] * 3, model.snapshots
    print(f"PhotoCraftHistorySync[{STAMP_MODE}]: {', '.join(results)}")
PY
exit 0
fi

python3 - "$editor" <<'PY'
import contextlib
import hashlib
import hmac
import json
import os
from pathlib import Path
import secrets
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import zlib

EDITOR = sys.argv[1]

HARNESS = r'''
import CryptoKit
import Foundation

let args = CommandLine.arguments
func say(_ line: String) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }

if args[1] == "--digest" {
    let pixels = try UXPPixels(input: URL(fileURLWithPath: args[2]))
    say("\(pixels.width)x\(pixels.height):" + SHA256.hash(data: pixels.rgba).map { String(format: "%02x", $0) }.joined())
    exit(0)
}

if args[1] == "--sample-center" {
    let pixels = try UXPPixels(input: URL(fileURLWithPath: args[2]))
    let start = ((pixels.height / 2) * pixels.width + pixels.width / 2) * 4
    say(pixels.rgba[start..<start + 4].map(String.init).joined(separator: ","))
    exit(0)
}

let bridge = PhotoCraftBridge(port: UInt16(args[1])!, tokenFile: URL(fileURLWithPath: args[2]),
                              workspace: URL(fileURLWithPath: args[3]))
let executable = URL(fileURLWithPath: args[4])

func wait(_ step: String) {
    say(step)
    guard readLine() == "go" else { exit(3) }
}

func preset(_ settings: JSONValue?) -> String {
    if case .object(let values)? = settings, case .string(let name)? = values["preset"] { return name }
    return "?"
}

/// Opens an exported effect exactly as the panel host does: the worker's `begin` reports it.
func effect(_ source: NativeActionWorkspace.Source) throws -> PhotoCraftBridge.LayerSession.RestoredEffect {
    let workspace = try NativeActionWorkspace(executable: executable, source: source)
    let state = try workspace.perform([:], command: "begin").result?.state
    return .init(layer: try NativeActionWorkspace.EditableLayer(state: state), state: state)
}

/// The restored root layer's opacity as the worker reports it, which the panel shows.
func rootOpacity(_ state: Any?) -> String {
    guard let document = state as? [String: Any], let active = document["activeLayer"] as? NSNumber,
          let layers = document["layers"] as? [[String: Any]],
          let root = layers.first(where: { ($0["id"] as? NSNumber) == active }),
          let opacity = root["opacity"] as? NSNumber else { return "?" }
    return String(Int((opacity.doubleValue * 100).rounded()))
}

typealias WorkerState = [String: Any]

struct Failure: LocalizedError { let errorDescription: String? }

func step(_ worker: NativeActionWorkspace, _ descriptor: [String: JSONValue]) throws -> WorkerState {
    try worker.perform(["descriptor": .object(descriptor)], command: "step").result?.state as? WorkerState ?? [:]
}

func number(_ value: Any?) -> Int64 { (value as? NSNumber)?.int64Value ?? -1 }

func layerIDs(_ state: WorkerState, kind: String) -> [Int64] {
    (state["layers"] as? [[String: Any]] ?? []).filter { $0["kind"] as? String == kind }.map { number($0["id"]) }
}

/// Replaces a layer with generated dots: random colours, each pixel opaque or clear, from `seed`.
func writeDots(_ worker: NativeActionWorkspace, _ state: WorkerState, layer: Int64, seed: UInt64) throws -> WorkerState {
    let width = number(state["width"]), height = number(state["height"])
    var bytes = Data(count: Int(width * height * 4))
    var value = seed &* 0x9E37_79B9_7F4A_7C15 | 1
    bytes.withUnsafeMutableBytes { raw in
        for index in 0..<raw.count {
            value ^= value << 13
            value ^= value >> 7
            value ^= value << 17
            raw[index] = index % 4 == 3 ? (value & 1 == 0 ? 0 : 255) : UInt8(truncatingIfNeeded: value >> 24)
        }
    }
    return try worker.perform(["options": .object([
        "documentID": .integer(number(state["documentId"])), "layerID": .integer(layer),
        "width": .integer(width), "height": .integer(height), "components": .integer(4), "replace": .boolean(true)
    ])], command: "writePixels", upload: bytes).result?.state as? WorkerState ?? [:]
}

func saveAndClose(_ worker: NativeActionWorkspace) throws {
    _ = try step(worker, ["_obj": .string("save")])
    _ = try step(worker, ["_obj": .string("close")])
}

let editContents: [String: JSONValue] = ["_obj": .string("placedLayerEditContents"), "forceNotify": .boolean(true)]

/// `+nest`: the new effect's contents get two dot layers and a nested Smart Object with three more.
func nest(_ worker: NativeActionWorkspace) throws {
    var state = try step(worker, editContents)
    state = try writeDots(worker, state, layer: number(state["activeLayer"]), seed: 11)
    state = try step(worker, ["_obj": .string("copyToLayer")])
    state = try writeDots(worker, state, layer: number(state["activeLayer"]), seed: 12)
    _ = try step(worker, ["_obj": .string("copyToLayer")])
    _ = try step(worker, ["_obj": .string("newPlacedLayer")])
    state = try step(worker, editContents)
    state = try writeDots(worker, state, layer: number(state["activeLayer"]), seed: 13)
    for seed in UInt64(14)...15 {
        state = try step(worker, ["_obj": .string("copyToLayer")])
        state = try writeDots(worker, state, layer: number(state["activeLayer"]), seed: seed)
    }
    try saveAndClose(worker)
    try saveAndClose(worker)
}

/// `+dotsN`: edits the nested Smart Object inside the effect and rewrites one of its layers,
/// chosen by N, so the result also depends on the version the edit started from.
func editNested(_ worker: NativeActionWorkspace, seed: UInt64) throws {
    let outer = try step(worker, editContents)
    guard let nested = layerIDs(outer, kind: "Smart Object").first else { throw Failure(errorDescription: "No nested Smart Object.") }
    _ = try step(worker, ["_obj": .string("select"), "_target": .array([.object(["_ref": .string("layer"), "_id": .integer(nested)])])])
    let inner = try step(worker, editContents)
    let layers = layerIDs(inner, kind: "Pixel")
    guard layers.count == 3 else { throw Failure(errorDescription: "The nested Smart Object has \(layers.count) layers.") }
    _ = try writeDots(worker, inner, layer: layers[Int(seed % 3)], seed: seed)
    try saveAndClose(worker)
    try saveAndClose(worker)
}

/// One panel Apply through the native worker. From a pixel layer, the first one inverts the
/// pixels and wraps them in a new Smart Object; every Apply stores its preset as generator settings.
/// `Name@40` also gives the effect 40% opacity. Only a first Apply carries it into the editor: a later
/// Apply replaces the effect in place and keeps the editor layer's own appearance.
/// `+nest`, `+dotsN` and `+rewrap` (Convert to Layers, then a new Smart Object) edit the contents
/// first; such an Apply also reports the size of the worker's native transfer.
func apply(_ session: PhotoCraftBridge.LayerSession, _ request: String) -> String {
    var edits = request.split(separator: "+").map(String.init)
    let parts = edits.removeFirst().split(separator: "@").map(String.init)
    let name = parts[0]
    do {
        let source = session.actionSource()
        let worker = try NativeActionWorkspace(executable: executable, source: source)
        _ = try worker.perform([:], command: "begin")
        if source.layerIndex == nil {
            _ = try worker.perform(["descriptor": .object(["_obj": .string("invert")])], command: "step")
            _ = try worker.perform(["descriptor": .object(["_obj": .string("newPlacedLayer")])], command: "step")
        }
        for edit in edits {
            if edit == "nest" {
                try nest(worker)
            } else if edit.hasPrefix("dots"), let seed = UInt64(edit.dropFirst(4)) {
                try editNested(worker, seed: seed)
            } else if edit == "rewrap" {
                _ = try step(worker, ["_obj": .string("placedLayerConvertToLayers")])
                _ = try step(worker, ["_obj": .string("newPlacedLayer")])
            } else {
                return "error unknown edit \(edit)"
            }
        }
        _ = try worker.perform(["descriptor": .object([
            "_obj": .string("set"),
            "_target": .array([
                .object(["_ref": .string("property"), "_property": .string("generatorSettings")]),
                .object(["_ref": .string("layer"), "_enum": .string("ordinal"), "_value": .string("targetEnum")])
            ]),
            "to": .object(["_obj": .string("generatorSettings"), "preset": .string(name)])
        ])], command: "step")
        if parts.count > 1, let opacity = Int64(parts[1]) {
            _ = try worker.perform(["descriptor": .object([
                "_obj": .string("set"),
                "_target": .array([.object(["_ref": .string("layer"), "_enum": .string("ordinal"), "_value": .string("targetEnum")])]),
                "to": .object(["_obj": .string("layer"), "opacity": .object(["_unit": .string("percentUnit"), "_value": .integer(opacity)])])
            ])], command: "step")
        }
        let result = try worker.perform(["preferLayeredResult": .boolean(true)], command: "finish")
        let bytes = try result.editableResult.map { try $0.source.file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1 }
        guard case .object(let outcome) = try session.applyNative(result), case .object(let layer)? = outcome["editableLayer"] else {
            return "applied ?"
        }
        return "applied \(preset(layer["generatorSettings"]))" + (edits.isEmpty ? "" : " bytes=\(bytes ?? -1)")
    } catch {
        return "error \(error.localizedDescription)"
    }
}

func sync(_ session: PhotoCraftBridge.LayerSession) -> String {
    do {
        switch try session.synchronizeHistory(readEffect: effect) {
        case .unchanged: return "sync unchanged"
        case .pending: return "sync pending"
        case .stale: return "sync stale"
        case .busy: return "sync busy"
        case .reset: return "sync reset key=\(session.editorDestinationKey() == nil ? "none" : "set")"
        case .restored(let restored, let key):
            guard key == session.editorDestinationKey(), UUID(uuidString: key) != nil else { return "sync bad-key" }
            return "sync restored \(preset(restored.layer.generatorSettings)) opacity=\(rootOpacity(restored.state))"
        }
    } catch {
        return "sync error \(error.localizedDescription)"
    }
}

do {
    let session = try bridge.prepareLayer(filterName: "History Test", allowsEditable: true)
    var keys: [String?] = [session.editorDestinationKey()]
    for line in args[5...] {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        switch parts[0] {
        case "apply": say(apply(session, parts[1]))
        case "sync": say(sync(session))
        case "key":
            let key = session.editorDestinationKey()
            say("key \(key == nil ? "none" : keys.contains(key) ? "old" : "new")")
            keys.append(key)
        case "source":
            let source = session.actionSource()
            var name = "flat"
            if source.layerIndex != nil { name = (try? effect(source)).map { preset($0.layer.generatorSettings) } ?? "?" }
            say("source \(name)")
        case "format":
            let source = session.actionSource()
            say("format \(source.layerIndex == nil ? "flat" : "\(source.file.pathExtension) \(source.layerIndex!)")")
        default: wait(line)
        }
    }
    say("done")
} catch {
    say("fatal \(error.localizedDescription)")
    exit(1)
}
'''


def png_chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


ORIGINAL = (40, 100, 200, 255)


def fixture(path, size=4):
    row = bytes([0] + list(ORIGINAL) * size)
    if size > 4:
        # A larger canvas: a horizontal gradient, so a misplaced or resampled result changes pixels.
        row = bytes([0]) + b"".join(bytes((x * 255 // size, 100, 200, 255)) for x in range(size))
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0))
                     + png_chunk(b"sRGB", b"\0") + png_chunk(b"IDAT", zlib.compress(row * size)) + png_chunk(b"IEND", b""))


def control(port, token, method, params=None, *, expect_ok=True):
    with socket.create_connection(("127.0.0.1", port), timeout=60) as conn, conn.makefile("rwb") as wire:
        def request(name, arguments, *, expect_ok=True):
            wire.write(json.dumps({"id": name, "method": name, "params": arguments}).encode() + b"\n")
            wire.flush()
            reply = json.loads(wire.readline())
            assert reply["id"] == name and reply["ok"] == expect_ok, reply
            return reply["result"] if expect_ok else reply["error"]

        nonce = secrets.token_hex(32)
        challenge = request("auth.challenge", {"clientNonce": nonce})

        def proof(role):
            message = f"photocraft-control-v1 {role}\n{nonce}\n{challenge['serverNonce']}".encode()
            return hmac.new(token.encode(), message, hashlib.sha256).hexdigest()

        assert hmac.compare_digest(challenge["serverProof"], proof("server"))
        request("auth", {"proof": proof("client")})
        return request(method, params or {}, expect_ok=expect_ok)


SCENARIO_SECONDS = float(os.environ.get("PLUGINCRAFT_HISTORY_SCENARIO_SECONDS", "180"))


def descendants(pid):
    found = []
    for child in subprocess.run(["pgrep", "-P", str(pid)], capture_output=True, text=True).stdout.split():
        found += [int(child), *descendants(int(child))]
    return found


def stop(process):
    """Stops only this scenario's runner, its process group, and the workers it started."""
    if process.poll() is not None:
        return []
    stopped = [*descendants(process.pid), process.pid]
    for pid in stopped:
        with contextlib.suppress(ProcessLookupError, PermissionError):
            os.kill(pid, signal.SIGKILL)
    with contextlib.suppress(ProcessLookupError, PermissionError):
        os.killpg(process.pid, signal.SIGKILL)
    process.wait()
    return stopped


@contextlib.contextmanager
def scenario_deadline(process, name, lines):
    """Ends a scenario that stops making progress, so a hung runner or worker fails the gate promptly."""
    expired = threading.Event()
    stopped = []

    def expire():
        expired.set()
        stopped.extend(stop(process))

    timer = threading.Timer(SCENARIO_SECONDS, expire)
    timer.daemon = True
    timer.start()
    try:
        yield
    finally:
        timer.cancel()
        stop(process)
        if expired.is_set():
            raise AssertionError(f"{name}: no result within {SCENARIO_SECONDS:g}s; stopped its runner and workers "
                                 f"(pids {stopped}). Output so far: {lines}")


with tempfile.TemporaryDirectory(prefix="plugincraft-history-editor-") as directory:
    root = Path(directory).resolve()
    exchange = root / "Exchange"
    exchange.mkdir(mode=0o700)
    (root / "main.swift").write_text(HARNESS)
    runner = root / "history-editor"
    subprocess.run(["xcrun", "swiftc", "-O", "-swift-version", "6",
                    "Sources/PhotoCraftBridge.swift", "Sources/UXPPixels.swift", "Sources/NativeActionWorkspace.swift",
                    "Sources/CCXPackage.swift", "Shared/UXPWire.swift", root / "main.swift", "-o", runner], check=True)
    token = secrets.token_hex(32)
    token_file = root / "control.token"
    with os.fdopen(os.open(token_file, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as handle:
        handle.write(token)
    with socket.socket() as reservation:
        reservation.bind(("127.0.0.1", 0))
        port = reservation.getsockname()[1]
    env = {key: value for key, value in os.environ.items() if not key.startswith(("PLUGINCRAFT_", "PHOTOCRAFT_"))}
    settings = root / "Settings"
    settings.mkdir()
    (settings / "preferences.json").write_text(json.dumps({"general": {"automaticallyCheckUpdates": False}}))
    env.update(PHOTOCRAFT_CONFIG_DIR=str(settings), PLUGINCRAFT_HOST_COMMAND_FILE=str(exchange / "command"))
    log_path = root / "editor.log"
    with log_path.open("w") as log:
        editor = subprocess.Popen([EDITOR, "--new-instance", "--control", str(port), "--control-token-file", token_file,
                                   "--automation-read-root", exchange, "--automation-write-root", exchange],
                                  env=env, stdout=log, stderr=subprocess.STDOUT)
    results = []
    opacities = []
    # The native transfer of the latest captured effect's first Apply, made from a pixel layer.
    captured = {}
    try:
        deadline = time.monotonic() + 30
        while True:
            assert editor.poll() is None, "The isolated PhotoCraft instance exited."
            try:
                control(port, token, "ui.inspect")
                break
            except ConnectionRefusedError:
                assert time.monotonic() < deadline, "The isolated PhotoCraft instance did not answer."
                time.sleep(0.1)

        def command(name, params=None):
            return control(port, token, "engine.execute", {"command": name, "params": params or {}})

        def inspect():
            return control(port, token, "ui.inspect")

        def document():
            return inspect()["document"]

        def stack():
            return [(layer["id"], layer["kind"], layer["visible"]) for layer in document()["layers"]]

        def depth():
            return len(document()["history"]) - 1

        def effect_opacity():
            doc = document()
            layer = next(layer for layer in doc["layers"] if layer["id"] == doc["activeLayer"])
            return round(layer["opacity"] * 100)

        def run(steps, actions=None):
            lines = []
            # The runner's diagnostics go to a file, so a chatty failure cannot block its output pipe.
            with (root / "runner.err").open("w+") as errors, \
                    subprocess.Popen([runner, str(port), token_file, exchange, EDITOR, *steps], stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=errors, text=True, start_new_session=True) as process, \
                    scenario_deadline(process, " / ".join(steps), lines):
                for line in process.stdout:
                    line = line.rstrip("\n")
                    if line == "opacity":
                        # The restored root the panel is told about has the editor's own appearance.
                        restored = lines[-1]
                        assert restored.startswith("sync restored ") and restored.endswith(f" opacity={effect_opacity()}"), \
                            (restored, effect_opacity())
                        lines[-1] = restored.rsplit(" opacity=", 1)[0]
                        opacities.append(effect_opacity())
                        process.stdin.write("go\n")
                        process.stdin.flush()
                    elif line in (actions or {}):
                        actions[line]()
                        process.stdin.write("go\n")
                        process.stdin.flush()
                    else:
                        lines.append(line)
                status = process.wait()
                errors.seek(0)
                assert status == 0, (lines, errors.read())
            return [line.rsplit(" opacity=", 1)[0] if line.startswith("sync restored ") else line for line in lines]

        def open_canvas(name, smart, size=4, original="Original@40"):
            # Each case gets its own file and tab; the previous case's tab is discarded first.
            while inspect()["session"]["documents"]:
                command("file.close", {"document": 0, "save": "discard"})
            fixture(exchange / name, size)
            control(port, token, "app.open", {"path": name})
            if smart:
                # The captured effect: a first Apply on the pixel layer, by an earlier panel session.
                # It has a non-default appearance, which every restored version must report.
                lines = run([f"apply {original}"])
                assert len(lines) == 2 and lines[0].split(" bytes=")[0] == "applied Original" and lines[1] == "done", lines
                if " bytes=" in lines[0]:
                    captured["bytes"] = int(lines[0].rsplit(" bytes=", 1)[1])
                assert effect_opacity() == 40, effect_opacity()
            assert len(inspect()["session"]["documents"]) == 1, inspect()["session"]
            return depth(), stack(), document()["activeLayer"]

        def undo():
            command("edit.undo")

        def redo():
            command("edit.redo")

        refusal = "error The document changed in PhotoCraft. Reopen the panel to use the current version."

        def case(name, smart, steps, actions, expected, history):
            start, layers, effect = open_canvas(f"{name}.png", smart)
            state = {"start": start, "layers": layers, "effect": effect}
            bound = {marker: (lambda act=act: act(state)) for marker, act in actions.items()}
            lines = run(steps, bound)
            assert lines == expected + ["done"], f"{name}:\n  got      {lines}\n  expected {expected + ['done']}"
            assert depth() == start + history, f"{name}: history depth {depth()}, expected {start + history}"
            assert len(inspect()["session"]["documents"]) == 1, f"{name}: temporary documents stayed open"
            results.append(name)
            return state

        undo_actions = {"undo": lambda s: undo(), "redo": lambda s: redo(), "undo2": lambda s: (undo(), undo())}

        # Two Applies, Undo, and the panel follows: the earlier effect is restored with a new key,
        # and the next Apply edits that version in place, adding exactly one step.
        case("undo-then-apply", True,
             ["apply Midcentury", "apply Marker", "key", "undo", "sync", "opacity", "key", "source", "sync",
              "apply Moonlight", "source"],
             undo_actions,
             ["applied Midcentury", "applied Marker", "key old", "sync restored Midcentury", "key new", "source Midcentury",
              "sync unchanged", "applied Moonlight", "source Moonlight"], 2)
        case("undo-redo", True,
             ["apply Midcentury", "apply Marker", "undo", "sync", "opacity", "redo", "sync", "opacity", "apply Pen"],
             undo_actions,
             ["applied Midcentury", "applied Marker", "sync restored Midcentury", "sync restored Marker", "applied Pen"], 3)
        # Several Undos back to the captured effect: its own settings come back.
        case("multi-undo", True,
             ["apply Midcentury", "apply Marker", "apply Pen", "undo2", "sync", "undo", "sync", "apply Moonlight"],
             {"undo": lambda s: undo(), "undo2": lambda s: (undo(), undo())},
             ["applied Midcentury", "applied Marker", "applied Pen", "sync restored Midcentury", "sync restored Original",
              "applied Moonlight"], 1)

        # Undoing the first Apply on a pixel layer removes the effect and shows the source again.
        def undone_to_source(s):
            undo()
            undo()
            assert stack() == s["layers"] and depth() == s["start"], (stack(), s)

        pixel = case("pixel-first-apply", False,
                     ["apply Midcentury", "apply Marker", "undone", "sync", "source", "apply Moonlight", "source"],
                     {"undone": undone_to_source},
                     ["applied Midcentury", "applied Marker", "sync reset key=none", "source flat", "applied Moonlight",
                      "source Moonlight"], 1)
        layers = stack()
        assert len(layers) == len(pixel["layers"]) + 1 and layers[0][1] == "Smart Object" and layers[0][2], layers
        assert all(not visible for _, _, visible in layers[1:]), layers
        control(port, token, "app.save", {"path": "pixel-applied.png"})
        undo()
        assert stack() == pixel["layers"], stack()
        control(port, token, "app.save", {"path": "pixel-undone.png"})
        applied, undone = (subprocess.check_output([runner, "--sample-center", exchange / name], text=True).strip()
                           for name in ("pixel-applied.png", "pixel-undone.png"))
        assert undone == ",".join(map(str, ORIGINAL)) and applied != undone, (applied, undone)

        # Any other edit after Undo is not this session's history: nothing changes and Apply refuses.
        def paint(s):
            undo()
            effect = document()["activeLayer"]
            # A new layer is one step; selecting a layer is not a history step in PhotoCraft.
            command("layer.new.layer", {"name": "Paint"})
            command("layer.select", {"layer": effect})

        case("edit-after-undo", True, ["apply Midcentury", "apply Marker", "edit", "sync", "apply Moonlight"],
             {"edit": paint}, ["applied Midcentury", "applied Marker", "sync stale", refusal], 2)
        case("effect-edited", True, ["apply Midcentury", "edit", "sync", "apply Moonlight"],
             {"edit": lambda s: command("layer.setProps", {"layer": document()["activeLayer"], "name": "Outside"})},
             ["applied Midcentury", "sync stale", refusal], 2)

        # A different selection defers recovery; reselecting the effect lets it finish.
        def select_other(s):
            undo()
            other = next(layer_id for layer_id, _, _ in stack() if layer_id != s["effect"])
            command("layer.select", {"layer": other})

        case("wrong-selection", True,
             ["apply Midcentury", "apply Marker", "other", "sync", "apply Moonlight", "back", "sync", "apply Moonlight"],
             {"other": select_other, "back": lambda s: command("layer.select", {"layer": s["effect"]})},
             ["applied Midcentury", "applied Marker", "sync pending", refusal, "sync restored Midcentury", "applied Moonlight"], 2)

        # Reopening the file is another document, even after an Undo: nothing to follow, and Apply refuses.
        def reopen(s):
            undo()
            command("file.close", {"document": 0, "save": "discard"})
            control(port, token, "app.open", {"path": "reopened.png"})

        start, _, _ = open_canvas("reopened.png", True)
        lines = run(["apply Midcentury", "apply Marker", "reopen", "sync", "apply Moonlight"], {"reopen": lambda: reopen(None)})
        assert lines[:3] == ["applied Midcentury", "applied Marker", "sync unchanged"] and lines[4:] == ["done"], lines
        assert lines[3].startswith("error "), lines
        assert depth() == 0 and len(stack()) == 1, (depth(), stack())
        results.append("reopened")

        # Own nested Smart Objects with generated dot layers. The captured effect and each restored
        # one are snapshotted natively, so every later Apply (a nested edit, or Convert to Layers and
        # a new Smart Object) has a native transfer the size of the captured effect's own first Apply,
        # which no snapshot touched, and matches the same Apply without the Undo: the same pixels and
        # settings, the editor's 40% opacity, an editable embedded Smart Object. A PSD snapshot
        # instead converted the nested contents to PSB, and the next transfer carried them twice.
        def nested(name, steps, actions, history):
            start, _, _ = open_canvas(f"{name}.png", True, size=512, original="Original@40+nest")
            reference = captured.pop("bytes")
            lines = run(steps, actions)
            assert depth() == start + history, f"{name}: history depth {depth()}, expected {start + history}"
            assert len(inspect()["session"]["documents"]) == 1, f"{name}: temporary documents stayed open"
            doc = document()
            top = doc["layers"][0]
            assert top["id"] == doc["activeLayer"] and top["kind"] == "Smart Object" and top["visible"], top
            assert top["smartSource"]["kind"] == "embedded" and effect_opacity() == 40, (top, effect_opacity())
            control(port, token, "app.save", {"path": f"{name}-final.png"})
            digest = subprocess.check_output([runner, "--digest", exchange / f"{name}-final.png"], text=True).strip()
            sizes = [int(line.rsplit(" bytes=", 1)[1]) for line in lines if " bytes=" in line]
            for size in sizes:
                same_size(f"{name} transfers {sizes}", size, reference)
            lines = [line.split(" bytes=")[0] for line in lines]
            results.append(name)
            return lines, sizes, digest

        def same_size(label, actual, expected):
            # Compression and tile order may differ slightly; a duplicated source would add megabytes.
            assert abs(actual - expected) <= expected * 0.02 + 65_536, f"{label}: {actual} bytes, expected about {expected}"

        undo_only = {"undo": undo, "undo2": lambda: (undo(), undo())}
        plain, plain_sizes, plain_digest = nested(
            "nested-no-undo", ["apply Midcentury+dots1", "apply Final+dots3", "source"], {}, 2)
        assert plain == ["applied Midcentury", "applied Final", "source Final", "done"], plain
        restored, restored_sizes, restored_digest = nested(
            "nested-undo-apply",
            ["apply Midcentury+dots1", "apply Marker+dots2", "key", "undo", "sync", "opacity", "key", "format",
             "apply Final+dots3", "source"], undo_only, 2)
        assert restored == ["applied Midcentury", "applied Marker", "key old", "sync restored Midcentury", "key new",
                            "format pcraft 0", "applied Final", "source Final", "done"], restored
        multi, multi_sizes, multi_digest = nested(
            "nested-multi-undo",
            ["apply Midcentury+dots1", "apply Marker+dots2", "apply Pen+dots4", "undo2", "sync", "opacity", "format",
             "apply Final+dots3", "source"], undo_only, 2)
        assert multi == ["applied Midcentury", "applied Marker", "applied Pen", "sync restored Midcentury",
                         "format pcraft 0", "applied Final", "source Final", "done"], multi
        rewrapped, rewrapped_sizes, rewrapped_digest = nested(
            "rewrap-no-undo", ["apply Midcentury+dots1", "apply Final+rewrap", "source"], {}, 2)
        assert rewrapped == ["applied Midcentury", "applied Final", "source Final", "done"], rewrapped
        restored_rewrap, restored_rewrap_sizes, restored_rewrap_digest = nested(
            "rewrap-undo-apply",
            ["apply Midcentury+dots1", "apply Marker+dots2", "undo", "sync", "opacity", "apply Final+rewrap", "source"],
            undo_only, 2)
        assert restored_rewrap == ["applied Midcentury", "applied Marker", "sync restored Midcentury", "applied Final",
                                   "source Final", "done"], restored_rewrap

        assert plain_digest == restored_digest == multi_digest, (plain_digest, restored_digest, multi_digest)
        assert rewrapped_digest == restored_rewrap_digest, (rewrapped_digest, restored_rewrap_digest)
        same_size("nested edit after Undo", restored_sizes[-1], plain_sizes[-1])
        same_size("nested edit after two Undos", multi_sizes[-1], plain_sizes[-1])
        same_size("Convert to Layers and a new Smart Object after Undo", restored_rewrap_sizes[-1], rewrapped_sizes[-1])
        print(f"Nested native transfers without/after Undo: edit {plain_sizes[-1]}/{restored_sizes[-1]}/{multi_sizes[-1]}, "
              f"rewrap {rewrapped_sizes[-1]}/{restored_rewrap_sizes[-1]} bytes")

        # The same effect saved in a PSD and opened again: PhotoCraft reports it as embedded, with
        # the PSD's uuid, and its contents are PSB. Its native snapshot keeps those contents, and the
        # Apply after Undo matches the same Apply without the Undo.
        def psd_origin(name, steps, actions):
            open_canvas(f"{name}.png", True, size=512, original="Original@40+nest")
            reference = captured.pop("bytes")
            control(port, token, "app.save", {"path": f"{name}.psd"})
            while inspect()["session"]["documents"]:
                command("file.close", {"document": 0, "save": "discard"})
            control(port, token, "app.open", {"path": f"{name}.psd"})
            top = document()["layers"][0]
            assert top["kind"] == "Smart Object" and top["smartSource"]["kind"] == "embedded" and "uuid" in top["smartSource"], top
            if document()["activeLayer"] != top["id"]:
                command("layer.select", {"layer": top["id"]})
            start = depth()
            lines = run(steps, actions)
            assert depth() == start + 2, f"{name}: history depth {depth()}, expected {start + 2}"
            assert len(inspect()["session"]["documents"]) == 1, f"{name}: temporary documents stayed open"
            doc = document()
            top = doc["layers"][0]
            assert top["id"] == doc["activeLayer"] and top["kind"] == "Smart Object" and top["visible"], top
            assert top["smartSource"]["kind"] == "embedded" and effect_opacity() == 40, (top, effect_opacity())
            control(port, token, "app.save", {"path": f"{name}-final.png"})
            digest = subprocess.check_output([runner, "--digest", exchange / f"{name}-final.png"], text=True).strip()
            sizes = [int(line.rsplit(" bytes=", 1)[1]) for line in lines if " bytes=" in line]
            for size in sizes:
                same_size(f"{name} transfers {sizes}", size, reference)
            results.append(name)
            return [line.split(" bytes=")[0] for line in lines], sizes, digest

        psd_plain, psd_plain_sizes, psd_plain_digest = psd_origin(
            "psd-origin-no-undo", ["format", "apply Midcentury+dots1", "apply Final+dots3", "source"], {})
        assert psd_plain == ["format pcraft 0", "applied Midcentury", "applied Final", "source Final", "done"], psd_plain
        psd_restored, psd_restored_sizes, psd_restored_digest = psd_origin(
            "psd-origin-undo-apply",
            ["format", "apply Midcentury+dots1", "apply Marker+dots2", "key", "undo", "sync", "opacity", "key", "format",
             "apply Final+dots3", "source"], undo_only)
        assert psd_restored == ["format pcraft 0", "applied Midcentury", "applied Marker", "key old", "sync restored Midcentury",
                                "key new", "format pcraft 0", "applied Final", "source Final", "done"], psd_restored
        print(f"PSD-origin native transfers: without Undo {psd_plain_sizes}, after Undo {psd_restored_sizes}", flush=True)
        assert psd_plain_digest == psd_restored_digest, (psd_plain_digest, psd_restored_digest)
        same_size("PSD-origin nested edit after Undo", psd_restored_sizes[-1], psd_plain_sizes[-1])
    finally:
        if editor.poll() is None:
            editor.terminate()
            try:
                editor.wait(timeout=10)
            except subprocess.TimeoutExpired:
                editor.kill()
                editor.wait()
    # Delivered versions differed in appearance, and each restored root matched the editor's.
    # The editor layer keeps the captured 40%, never the default, and the panel is told the same.
    assert opacities == [40] * 7, opacities
    print(f"PhotoCraftHistorySync[editor]: {', '.join(results)}; restored opacities {opacities}")
PY
