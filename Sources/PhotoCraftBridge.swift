import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct PhotoCraftBridge {
    let port: UInt16
    let tokenFile: URL
    let workspace: URL

    /// The filter writes its result to the second URL and returns false when cancelled.
    /// Only a completed, validated result reaches the original document.
    func processLayer(filterName: String, maxPixels: Int? = nil, filter: (URL, URL) throws -> Bool) throws -> Bool {
        let session = try prepareLayer(filterName: filterName, maxPixels: maxPixels)
        guard try filter(session.input, session.output) else { return false }
        try session.apply()
        return true
    }

    func prepareLayer(filterName: String, maxPixels: Int? = nil) throws -> LayerSession {
        let control = try PhotoCraftControl(port: port, tokenFile: tokenFile)
        let initial = try control.snapshot()
        let original = try initial.requireActive()
        if let maxPixels {
            guard original.size.count == 2, original.size[0] > 0, original.size[1] > 0,
                  original.size[1] <= maxPixels / original.size[0] else {
                throw BridgeFailure("The canvas exceeds the supported limit of \(maxPixels.formatted()) pixels.")
            }
        }
        let (sourceLayerID, name) = try initial.validateSource()
        try control.requireIdleActions()

        let transaction = UUID().uuidString
        let folder = workspace.appendingPathComponent(transaction, isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        let session = LayerSession(bridge: self, folder: folder, original: original, layerID: sourceLayerID,
                                   resultName: "\(name) — \(filterName)")

        try exportLayer(sourceLayerID, size: original.size, to: session.input, using: control)
        _ = try verifiedTarget(original, layerID: sourceLayerID, input: session.input, using: control)
        return session
    }

    final class LayerSession: @unchecked Sendable {
        let input: URL
        let output: URL
        private let bridge: PhotoCraftBridge
        private let folder: URL
        private let layerID: UInt64
        private let resultName: String
        private let applyLock = NSLock()
        // Both values are changed only while applyLock is held.
        private var baseline: PhotoCraftTab
        private var lastResult: UInt64?

        fileprivate init(bridge: PhotoCraftBridge, folder: URL, original: PhotoCraftTab, layerID: UInt64, resultName: String) {
            self.bridge = bridge
            self.folder = folder
            self.baseline = original
            self.layerID = layerID
            self.resultName = resultName
            input = folder.appendingPathComponent("source.png")
            output = folder.appendingPathComponent("result.png")
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        func apply() throws {
            guard applyLock.try() else { throw BridgeFailure("An Apply operation is already in progress.") }
            defer {
                try? FileManager.default.removeItem(at: output)
                applyLock.unlock()
            }
            try bridge.validatePNG(output, size: baseline.size)
            // Start each Apply with a fresh connection because PhotoCraft closes idle sockets.
            let control = try PhotoCraftControl(port: bridge.port, tokenFile: bridge.tokenFile)
            try control.requireIdleActions()
            let target = try bridge.verifiedTarget(baseline, layerID: layerID, lastResult: lastResult,
                                                   input: input, using: control)
            let response = try control.call("app.open", ["path": output.path])
            let resultPath = response["path"] as? String ?? output.resolvingSymlinksInPath().path
            defer { control.closeScratch(path: resultPath) }
            let ready = try control.snapshot()
            guard let result = ready.active, result.path == resultPath, result.size == baseline.size,
                  let resultLayer = ready.activeLayer, ready.tabs.contains(target) else {
                throw BridgeFailure("PhotoCraft could not confirm where the filtered layer should go.")
            }
            let copy = try control.command("layer.copyToDocument", [
                "source": result.index, "document": target.index, "layers": [resultLayer], "name": resultName,
            ])
            let after = try control.snapshot()
            guard let edited = after.active, edited.index == target.index,
                  edited.matchesLocation(of: target), edited.openStamp == target.openStamp,
                  edited.revision == target.revision + 1,
                  let copiedLayers = copy["layers"] as? [UInt64], copiedLayers.count == 1,
                  let copiedLayer = copiedLayers.first, after.activeLayer == copiedLayer,
                  let source = after.topLevelLayers.first(where: { $0["id"] as? UInt64 == layerID }) else {
                throw BridgeFailure("The result was copied, but PhotoCraft could not confirm the destination. Check the open documents.")
            }
            // Retain the source and hide it so semitransparent pixels don't composite twice.
            if source["visible"] as? Bool == true {
                _ = try control.command("layer.setProps", ["layer": layerID, "visible": false])
            }
            // Use the exact post-copy baseline when already hidden. When we hid it, confirm
            // our own single extra edit before treating the new version as verified.
            let confirmed = try control.snapshot()
            let revision = edited.revision + (source["visible"] as? Bool == true ? 1 : 0)
            if let current = confirmed.active, current.index == edited.index,
               current.openStamp == edited.openStamp, current.matchesLocation(of: edited),
               current.revision == revision, confirmed.activeLayer == copiedLayer {
                baseline = current
            }
            lastResult = copiedLayer
        }
    }

    private func verifiedTarget(_ original: PhotoCraftTab, layerID: UInt64, lastResult: UInt64? = nil, input: URL,
                                using control: PhotoCraftControl) throws -> PhotoCraftTab {
        let current = try control.activateOriginal(original, layerID: layerID, lastResult: lastResult)
        if current.identifiesOriginalVersion(as: original) { return current }

        // A visibility change on another layer changes the document but may leave the source
        // intact. Compare the pixels the plug-in actually received before accepting a newer edit.
        let fresh = input.deletingLastPathComponent().appendingPathComponent("current-source.png")
        try exportLayer(layerID, size: original.size, to: fresh, using: control)
        let confirmed = try control.activateOriginal(current, layerID: layerID, lastResult: lastResult)
        guard confirmed.identifiesOriginalVersion(as: current) else {
            throw BridgeFailure("The document changed while PhotoCraft checked the original layer. Run the filter again.")
        }
        guard try UXPPixels(input: input).rgba == UXPPixels(input: fresh).rgba else {
            throw BridgeFailure("The original layer’s pixels changed while the filter was open. Run it again on the updated layer.")
        }
        return confirmed
    }

    private func exportLayer(_ layerID: UInt64, size: [Int], to file: URL,
                             using control: PhotoCraftControl) throws {
        // Duplicating to New captures just this layer and keeps the original document's history.
        let draftName = "PluginCraft Input \(UUID().uuidString)"
        var revealedDraft: PhotoCraftTab?
        defer { control.closeScratch(named: draftName, discardIfUnchanged: revealedDraft) }
        let duplicate = try control.command("layer.duplicate", [
            "layer": layerID,
            "document": "new",
            "documentName": draftName,
        ])
        let draft = try control.snapshot()
        guard let scratch = draft.active, scratch.name == draftName,
              scratch.index == duplicate["document"] as? Int,
              let duplicatedLayer = draft.activeLayer, duplicatedLayer == duplicate["layer"] as? UInt64,
              let duplicatedSource = draft.topLevelLayers.first(where: { $0["id"] as? UInt64 == duplicatedLayer }) else {
            throw BridgeFailure("The active document changed during the handoff. Run the filter again.")
        }
        if duplicatedSource["visible"] as? Bool == false {
            _ = try control.command("layer.setProps", ["layer": duplicatedLayer, "visible": true])
            let revealed = try control.snapshot()
            guard let updated = revealed.active, updated.matchesLocation(of: scratch), updated.openStamp == scratch.openStamp,
                  updated.revision == scratch.revision + 1, revealed.activeLayer == duplicatedLayer else {
                throw BridgeFailure("The temporary source changed during the handoff. Run the filter again.")
            }
            revealedDraft = updated
        }
        _ = try control.call("app.save", ["path": file.path])
        try validatePNG(file, size: size)
    }

    private func validatePNG(_ file: URL, size: [Int]) throws {
        guard let image = CGImageSourceCreateWithURL(file as CFURL, nil),
              CGImageSourceGetType(image) as String? == UTType.png.identifier,
              CGImageSourceGetCount(image) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              [width, height] == size,
              properties[kCGImagePropertyDepth] as? Int == 8 else {
            throw BridgeFailure("The handoff needs an 8-bit PNG at the original canvas size.")
        }
    }
}

private struct BridgeFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private struct PhotoCraftTab: Equatable {
    let index: Int
    let name: String
    let path: String?
    let size: [Int]
    let revision: UInt64
    let dirty: Bool
    let contentStamp: UInt64?
    let openStamp: UInt64?

    init?(_ data: [String: Any], contentStamp: UInt64?, openStamp: UInt64?) {
        guard let index = data["index"] as? Int, let name = data["name"] as? String,
              let width = data["width"] as? Int, let height = data["height"] as? Int,
              let revision = data["revision"] as? UInt64, let dirty = data["dirty"] as? Bool else {
            return nil
        }
        self.index = index
        self.name = name
        path = data["path"] as? String
        size = [width, height]
        self.revision = revision
        self.dirty = dirty
        self.contentStamp = contentStamp
        self.openStamp = openStamp
    }

    func matchesLocation(of original: PhotoCraftTab) -> Bool {
        name == original.name && path == original.path && size == original.size
    }

    func identifiesSameDocument(as original: PhotoCraftTab) -> Bool {
        guard matchesLocation(of: original) else { return false }
        if let expected = original.openStamp { return openStamp == expected }
        return isSameVersion(as: original)
    }

    func identifiesOriginalVersion(as original: PhotoCraftTab) -> Bool {
        identifiesSameDocument(as: original) && isSameVersion(as: original)
    }

    private func isSameVersion(as original: PhotoCraftTab) -> Bool {
        if let expected = original.contentStamp { return contentStamp == expected }
        return revision == original.revision
    }
}

private struct PhotoCraftSnapshot {
    let tabs: [PhotoCraftTab]
    let active: PhotoCraftTab?
    let document: [String: Any]
    let hasDialog: Bool

    var activeLayer: UInt64? { document["activeLayer"] as? UInt64 }
    var topLevelLayers: [[String: Any]] { document["layers"] as? [[String: Any]] ?? [] }

    init(_ data: [String: Any]) {
        let session = data["session"] as? [String: Any] ?? [:]
        let rows = session["documents"] as? [[String: Any]] ?? []
        let contentStamps = data["pluginCraftContentStamps"] as? [UInt64]
        let openStamps = data["pluginCraftOpenStamps"] as? [UInt64]
        let tabs = rows.enumerated().compactMap { offset, row in
            PhotoCraftTab(row, contentStamp: contentStamps?.count == rows.count ? contentStamps?[offset] : nil,
                          openStamp: openStamps?.count == rows.count ? openStamps?[offset] : nil)
        }
        let activeIndex = session["active"] as? Int
        self.tabs = tabs
        active = tabs.first { $0.index == activeIndex }
        document = data["document"] as? [String: Any] ?? [:]
        hasDialog = !(data["dialogs"] as? [Any] ?? []).isEmpty
    }

    func requireActive() throws -> PhotoCraftTab {
        guard let active else { throw BridgeFailure("Open a document in PhotoCraft and select a pixel layer.") }
        guard !hasDialog else { throw BridgeFailure("Close the open PhotoCraft dialog before running the filter.") }
        return active
    }

    func validateSource(layerID: UInt64? = nil, lastResult: UInt64? = nil) throws -> (id: UInt64, name: String) {
        guard document["mode"] as? String == "Rgb", document["depth"] as? Int == 8 else {
            throw BridgeFailure("PluginCraft currently supports 8-bit RGB PhotoCraft documents.")
        }
        let channels = document["channels"] as? [String: Any]
        let target = channels?["target"] as? [String: Any]
        guard document["hasSelection"] as? Bool == false, document["quickMask"] as? Bool == false,
              target?["kind"] as? String == "composite", channels?["selectedColors"] is NSNull else {
            throw BridgeFailure("Deselect the canvas selection and target the RGB composite before running the filter.")
        }
        guard let activeLayer,
              document["selectedLayers"] as? [UInt64] == [activeLayer] else {
            throw BridgeFailure("Select one visible pixel layer outside a group.")
        }
        let sourceID = layerID ?? activeLayer
        let layers = topLevelLayers
        guard activeLayer == sourceID || (activeLayer == lastResult && layers.contains(where: { $0["id"] as? UInt64 == activeLayer })) else {
            throw BridgeFailure("Select the original layer or the last filter result before applying again.")
        }
        guard let index = layers.firstIndex(where: { $0["id"] as? UInt64 == sourceID }) else {
            throw BridgeFailure("The original pixel layer is unavailable.")
        }
        let layer = layers[index]
        guard layer["kind"] as? String == "Pixel", layer["visible"] as? Bool == true || lastResult != nil else {
            throw BridgeFailure("Select one visible pixel layer outside a group.")
        }
        let hasClippedLayerAbove = index > 0 && layers[index - 1]["clipped"] as? Bool == true
        guard layer["blend"] as? String == "Normal", layer["clipped"] as? Bool == false,
              layer["opacity"] as? Double == 1, layer["fill"] as? Double == 1,
              !hasClippedLayerAbove, layer["hasMask"] as? Bool == false, layer["hasVectorMask"] as? Bool == false,
              layer["advancedBlending"] == nil, layer["blendIf"] == nil, layer["effects"] == nil,
              layer["video"] == nil else {
            throw BridgeFailure("Use a plain pixel layer with Normal blending and full opacity, without masks, clipping, or layer effects.")
        }
        return (sourceID, layer["name"] as? String ?? "Layer")
    }
}

private final class PhotoCraftControl {
    private var fd: Int32
    private var nextID = 0
    private var pending = Data()

    init(port: UInt16, tokenFile: URL) throws {
        let token: String
        do {
            token = try String(contentsOf: tokenFile, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        } catch {
            throw BridgeFailure("Start PhotoCraft from PluginCraft before running a filter.")
        }
        guard token.utf8.count == 64, token.utf8.allSatisfy(Self.isHex) else {
            throw BridgeFailure("PluginCraft's PhotoCraft control token is invalid.")
        }
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { throw BridgeFailure("Could not create a local connection to PhotoCraft.") }
        fd = socket
        do {
            var enabled: Int32 = 1
            var timeout = timeval(tv_sec: 65, tv_usec: 0)
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled))) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0 else {
                throw BridgeFailure("Could not configure the local PhotoCraft connection.")
            }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else {
                throw BridgeFailure("Could not connect to PhotoCraft. Open it with the PluginCraft launcher.")
            }
            try authenticate(token: token)
        } catch {
            Darwin.close(socket)
            fd = -1
            throw error
        }
    }

    deinit { if fd >= 0 { Darwin.close(fd) } }

    private static func isHex(_ value: UInt8) -> Bool {
        (48...57).contains(value) || (97...102).contains(value)
    }

    private func authenticate(token: String) throws {
        var generator = SystemRandomNumberGenerator()
        let nonce = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }.joined()
        let challenge = try call("auth.challenge", ["clientNonce": nonce])
        let key = SymmetricKey(data: Data(token.utf8))
        guard let serverNonce = challenge["serverNonce"] as? String, serverNonce.utf8.count == 64,
              serverNonce.utf8.allSatisfy(Self.isHex), let rawProof = challenge["serverProof"] as? String,
              rawProof.utf8.count == 64, rawProof.utf8.allSatisfy(Self.isHex) else {
            throw BridgeFailure("The local server did not provide a valid PhotoCraft challenge.")
        }
        let proof = Data(stride(from: 0, to: 64, by: 2).compactMap { offset -> UInt8? in
            let start = rawProof.index(rawProof.startIndex, offsetBy: offset)
            return UInt8(rawProof[start..<rawProof.index(start, offsetBy: 2)], radix: 16)
        })
        let serverMessage = Data("photocraft-control-v1 server\n\(nonce)\n\(serverNonce)".utf8)
        guard HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: serverMessage, using: key) else {
            throw BridgeFailure("Could not verify that the local server belongs to PluginCraft's PhotoCraft session.")
        }
        let clientMessage = Data("photocraft-control-v1 client\n\(nonce)\n\(serverNonce)".utf8)
        let clientProof = HMAC<SHA256>.authenticationCode(for: clientMessage, using: key)
            .map { String(format: "%02x", $0) }.joined()
        _ = try call("auth", ["proof": clientProof])
    }

    func call(_ method: String, _ params: [String: Any] = [:]) throws -> [String: Any] {
        nextID += 1
        var request = try JSONSerialization.data(withJSONObject: ["id": nextID, "method": method, "params": params])
        request.append(10)
        try request.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard let start = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.send(fd, start.advanced(by: offset), bytes.count - offset, 0)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw BridgeFailure("The local connection to PhotoCraft was interrupted.") }
                offset += count
            }
        }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while pending.firstIndex(of: 10) == nil {
            let count = Darwin.recv(fd, &buffer, buffer.count, 0)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw BridgeFailure("PhotoCraft closed or timed out on the local connection.") }
            pending.append(contentsOf: buffer.prefix(count))
            guard pending.count <= 32 * 1024 * 1024 else {
                throw BridgeFailure("PhotoCraft's reply exceeded the supported size.")
            }
        }
        guard let end = pending.firstIndex(of: 10) else {
            throw BridgeFailure("PhotoCraft returned an incomplete control reply.")
        }
        let line = Data(pending[..<end])
        pending.removeSubrange(...end)
        guard let reply = try JSONSerialization.jsonObject(with: line) as? [String: Any],
              reply["id"] as? Int == nextID else {
            throw BridgeFailure("PhotoCraft returned an unexpected control reply.")
        }
        guard reply["ok"] as? Bool == true else {
            throw BridgeFailure(reply["error"] as? String ?? "PhotoCraft could not complete \(method).")
        }
        return reply["result"] as? [String: Any] ?? [:]
    }

    func command(_ command: String, _ params: [String: Any] = [:]) throws -> [String: Any] {
        try call("engine.execute", ["command": command, "params": params])
    }

    func snapshot() throws -> PhotoCraftSnapshot { PhotoCraftSnapshot(try call("ui.inspect")) }

    func requireIdleActions() throws {
        let actions = try command("actions.list")
        guard actions["recording"] is NSNull else {
            throw BridgeFailure("Stop recording the PhotoCraft Action before running the filter.")
        }
    }

    func activateOriginal(_ original: PhotoCraftTab, layerID: UInt64, lastResult: UInt64?) throws -> PhotoCraftTab {
        let current = try snapshot()
        guard !current.hasDialog else {
            throw BridgeFailure("A PhotoCraft dialog interrupted Apply. Close it and run the filter again.")
        }
        let candidates = current.tabs.filter { $0.identifiesSameDocument(as: original) }
        guard candidates.count == 1, let target = candidates.first else {
            throw BridgeFailure("PhotoCraft could not verify the original document. Open the filter again to use the current layer.")
        }
        if current.active != target {
            _ = try command("document.activate", ["document": target.index])
        }
        let confirmed = try snapshot()
        guard let active = confirmed.active, active.index == target.index, !confirmed.hasDialog,
              active.identifiesSameDocument(as: original) else {
            throw BridgeFailure("The original PhotoCraft document is no longer available. Run the filter again.")
        }
        _ = try confirmed.validateSource(layerID: layerID, lastResult: lastResult)
        return active
    }

    func closeScratch(named name: String? = nil, path: String? = nil, discardIfUnchanged: PhotoCraftTab? = nil) {
        guard let current = try? snapshot(), !current.hasDialog,
              let scratch = current.tabs.first(where: {
                  (!$0.dirty || $0 == discardIfUnchanged) && ($0.name == name || ($0.path != nil && $0.path == path))
              }) else { return }
        _ = try? command("file.close", ["document": scratch.index, "save": scratch.dirty ? "discard" : "ask"])
    }
}
