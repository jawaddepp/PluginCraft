import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct PhotoCraftBridge {
    let port: UInt16
    let tokenFile: URL
    let workspace: URL
    var allowsLegacyControl = false

    /// The filter writes its result to the second URL and returns false when cancelled.
    /// Only a completed, validated result reaches the original document.
    func processLayer(filterName: String, maxPixels: Int? = nil, filter: (URL, URL) throws -> Bool) throws -> Bool {
        let session = try prepareLayer(filterName: filterName, maxPixels: maxPixels)
        guard try filter(session.input, session.output) else { return false }
        try session.apply()
        return true
    }

    func prepareLayer(filterName: String, maxPixels: Int? = nil,
                      approvedReduction: ReducedFilterResolution? = nil, allowsEditable: Bool = false,
                      allowsCompositePreview: Bool = false) throws -> LayerSession {
        let control = try PhotoCraftControl(port: port, tokenFile: tokenFile, allowsLegacyControl: allowsLegacyControl)
        let initial = try control.snapshot()
        if allowsCompositePreview, initial.active == nil {
            throw BridgeFailure("Open a document in PhotoCraft before opening a plug-in.")
        }
        let original = try initial.requireActive()
        let format = try initial.filterFormat()
        guard initial.supportsGuards || format.supportsLayers else {
            throw BridgeFailure("Open this document in the patched PhotoCraft app to deliver a separate RGB result.")
        }
        try control.requireIdleActions()
        guard original.size.allSatisfy({ $0 > 0 }) else { throw BridgeFailure("PhotoCraft did not report valid canvas dimensions.") }
        if let maxPixels, maxPixels < 1 { throw BridgeFailure("The filter's pixel limit is invalid.") }
        let fitsWorkspace = original.size[1] <= NativeActionWorkspace.maxPixels / original.size[0]
        let source: (id: UInt64?, name: String)?
        var compositeReason: String?
        do {
            let layer = try initial.validateSource(allowsEditable: allowsEditable)
            if allowsEditable, !fitsWorkspace, initial.layer(layer.id)?["kind"] as? String == "Smart Object" {
                throw BridgeFailure("Editing a Smart Object through Photoshop actions requires a canvas of at most \(NativeActionWorkspace.maxPixels.formatted()) pixels.")
            }
            source = layer
        } catch is BridgeFailure where initial.supportsGuards && allowsCompositePreview {
            source = nil
            compositeReason = initial.compositeReason(allowsEditable: allowsEditable, fitsWorkspace: fitsWorkspace)
        }
        let usesComposite = source == nil
        let maxPixels = if usesComposite, allowsEditable {
            maxPixels.map { min($0, NativeActionWorkspace.maxPixels) }
        } else { maxPixels }
        let sourceLayerID = source?.id
        let selectedSmartObject = allowsEditable && initial.layer(sourceLayerID)?["kind"] as? String == "Smart Object"
        if let approvedReduction, !approvedReduction.matches(original, layer: sourceLayerID) {
            throw BridgeFailure("The active document changed while choosing the filter resolution. Open the filter again.")
        }
        let region = format.supportsLayers ? maxPixels.flatMap {
            FilterRegion(snapshot: initial, layer: sourceLayerID, canvas: original.size, limit: $0)
        } : nil
        let nativeSize = region?.size ?? original.size
        let width = nativeSize[0]
        let height = nativeSize[1]
        let processingSize: [Int]
        if let maxPixels, height > maxPixels / width {
            let scale = sqrt(Double(maxPixels) / Double(width) / Double(height))
            let scaledWidth = max(1, min(maxPixels, Int(Double(width) * scale)))
            let scaledHeight = max(1, min(maxPixels / scaledWidth, Int(Double(height) * scale)))
            processingSize = [scaledWidth, scaledHeight]
            guard approvedReduction?.processing == processingSize else {
                throw ReducedFilterResolution(source: original, layer: sourceLayerID, processing: processingSize,
                                              regionSize: region?.size, limit: maxPixels)
            }
        } else {
            processingSize = nativeSize
        }

        let transaction = UUID().uuidString
        let folder = workspace.appendingPathComponent(transaction, isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        let reducedLabel = processingSize == nativeSize ? "" : " (reduced resolution)"
        let exactSource = format.mode == "Rgb" && format.depth == 8 && processingSize == nativeSize
        let session = LayerSession(bridge: self, folder: folder, original: original, layerID: sourceLayerID,
                                   processingSize: processingSize, region: region, format: format, exactSource: exactSource,
                                   resolution: (initial.document["resolution"] as? Double).flatMap { $0.isFinite && $0 > 0 ? $0 : nil },
                                   sourceName: source?.name ?? "Visible composite", sourceZoom: initial.zoom,
                                   resultName: "\(source?.name ?? original.name) — \(filterName)\(reducedLabel)",
                                   compositeReason: compositeReason,
                                   supportsEditable: allowsEditable && initial.supportsGuards && exactSource)

        try exportLayer(sourceLayerID, from: original, format: format, size: processingSize, region: region,
                        to: session.input, using: control, usesComposite: usesComposite)
        if usesComposite {
            let restored = try control.activateOriginal(original, layerID: nil, lastResult: nil, requiresFilterSource: false)
            guard try restored.requireActive().identifiesOriginalVersion(as: original) else {
                throw BridgeFailure("The document changed while capturing its visible layers. Open the plug-in again.")
            }
        } else if selectedSmartObject, let sourceLayerID {
            let snapshot = try exportSmartObject(sourceLayerID, from: original, editorRow: initial.layer(sourceLayerID),
                                                 format: format, named: "initial", in: session.folder, using: control)
            let restored = try control.activateOriginal(original, layerID: sourceLayerID, lastResult: nil, allowsEditable: true)
            guard try restored.requireActive().identifiesOriginalVersion(as: original) else {
                throw BridgeFailure("The Smart Object changed while opening the filter. Open it again.")
            }
            session.loadEditableSource(layer: sourceLayerID, file: snapshot)
        } else {
            _ = try verifiedTarget(original, layerID: sourceLayerID, input: session.input,
                                   exactSource: exactSource, region: region, using: control)
        }
        return session
    }

    final class LayerSession: @unchecked Sendable {
        let input: URL
        let output: URL
        let resolution: Double?
        let sourceName: String
        let documentName: String
        let sourceZoom: Double?
        private let bridge: PhotoCraftBridge
        fileprivate let folder: URL
        private let layerID: UInt64?
        private let processingSize: [Int]
        private let region: FilterRegion?
        var sourceContext: (label: String, help: String)? {
            if let compositeReason {
                return ("Visible composite", Self.compositeHelp(reason: compositeReason))
            }
            return region.map { ("Layer region", "Effects are limited to \($0.size[0]) × \($0.size[1]) px at X \($0.x), Y \($0.y).") }
        }

        /// The panel's help text for a visible-composite capture. Keep it in sync with the README.
        static func compositeHelp(reason: String) -> String {
            "PluginCraft is using the visible composite because \(reason). Apply opens the filtered snapshot as a separate RGB document " +
                "and leaves the original layers unchanged. Each Apply adds an Undo step in that result. An edited or saved result stays open when the next result is created. " +
                "Downloaded assets are placed in the original document."
        }
        private let format: FilterDocumentFormat
        private let exactSource: Bool
        private let resultName: String
        private let compositeReason: String?
        var usesComposite: Bool { compositeReason != nil }
        let supportsEditable: Bool
        private let applyLock = NSLock()
        // These values change only while applyLock is held.
        private var baseline: PhotoCraftTab
        private var lastResult: UInt64?
        private var editableLayerID: UInt64?
        // Attests continuity of this session's confirmed editor destination, independently
        // of IDs assigned while a worker unpacks and rebuilds its temporary layer tree.
        private var editableDestinationKey: String?
        private var nativeSource: NativeActionWorkspace.Source?
        // Document versions this session confirmed itself: the opening state and each delivered
        // result. Undo and Redo return to one of them only through the editor's own history.
        private var checkpoints: [EditorCheckpoint] = []
        private static let checkpointLimit = 64
        // The separate RGB document from the latest composite Apply, as PluginCraft left it.
        private var compositeResult: PhotoCraftTab?
        private var compositeResultLayer: UInt64?
        // The result's inspected document and a private copy of the pixels delivered into it,
        // with which `reconfirmedCompositeResult` recognizes a version that only a save created.
        private var compositeResultDocument: [String: Any]?
        private var compositeDelivered: URL?

        fileprivate init(bridge: PhotoCraftBridge, folder: URL, original: PhotoCraftTab, layerID: UInt64?,
                         processingSize: [Int], region: FilterRegion?, format: FilterDocumentFormat, exactSource: Bool,
                         resolution: Double?, sourceName: String, sourceZoom: Double?, resultName: String,
                         compositeReason: String?, supportsEditable: Bool) {
            self.bridge = bridge
            self.folder = folder
            self.baseline = original
            self.layerID = layerID
            self.processingSize = processingSize
            self.region = region
            self.format = format
            self.exactSource = exactSource
            self.resolution = resolution
            self.sourceName = sourceName
            documentName = original.name
            self.sourceZoom = sourceZoom
            self.resultName = resultName
            self.compositeReason = compositeReason
            self.supportsEditable = supportsEditable
            input = folder.appendingPathComponent("source.png")
            output = folder.appendingPathComponent("result.png")
            if supportsEditable && compositeReason == nil { recordCheckpoint(original, effect: nil) }
        }

        /// One document version that this session produced or opened on, and the editable effect
        /// layer it holds (`nil` when no effect exists yet, as before the first Apply on a pixel layer).
        private struct EditorCheckpoint {
            let openStamp: UInt64
            let contentStamp: UInt64
            let effect: UInt64?
        }

        /// The restored effect as the native worker opens it: its name and generator settings,
        /// and the worker's document state, from which the panel takes the root layer's own
        /// appearance (visibility, opacity, blending, bounds, mask) instead of the undone one's.
        struct RestoredEffect: @unchecked Sendable {
            let layer: NativeActionWorkspace.EditableLayer
            /// The worker's `begin` state, immutable JSON as the worker reported it.
            let state: Any?
        }

        /// The panel's view of the editor after a history change, from `synchronizeHistory`.
        enum HistorySync: Sendable {
            /// The document is the version the session already follows, or is not the active tab.
            case unchanged
            /// A version of this session's history, but the effect layer is not the sole selection.
            case pending
            /// Not a version this session confirmed: an Apply refuses until the panel reopens.
            case stale
            /// An Apply or another synchronization is running, or the editor's history moved while
            /// the effect was exported. Nothing was adopted; check again.
            case busy
            /// The editor's history returned to before the first effect existed.
            case reset
            /// The editor's history returned to this effect; it has a new destination key.
            case restored(RestoredEffect, String)
        }

        // Called with applyLock held, or from init.
        private func recordCheckpoint(_ tab: PhotoCraftTab, effect: UInt64?) {
            guard let open = tab.openStamp, let content = tab.contentStamp else { return }
            checkpoints.removeAll { $0.openStamp == open && $0.contentStamp == content }
            checkpoints.append(EditorCheckpoint(openStamp: open, contentStamp: content, effect: effect))
            if checkpoints.count > Self.checkpointLimit { checkpoints.removeFirst(checkpoints.count - Self.checkpointLimit) }
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        fileprivate func loadEditableSource(layer: UInt64, file: URL) {
            applyLock.withLock {
                editableLayerID = layer
                editableDestinationKey = UUID().uuidString
                nativeSource = NativeActionWorkspace.Source(file: file, layerIndex: 0)
                recordCheckpoint(baseline, effect: layer)
            }
        }

        /// Follows Undo and Redo in the editor. PhotoCraft gives a history version its content
        /// stamp back when that exact version returns, so only a version this session confirmed
        /// itself matches a checkpoint; any other edit stays stale. The restored Smart Object is
        /// exported again, as when the panel opens, so the next Apply edits what the user sees.
        /// Each check makes a fresh guarded export; an earlier session file is never reused.
        /// `readEffect` opens the exported effect as the next Apply's worker would.
        func synchronizeHistory(
            readEffect: (NativeActionWorkspace.Source) throws -> RestoredEffect
        ) throws -> HistorySync {
            guard !usesComposite, supportsEditable else { return .unchanged }
            guard applyLock.try() else { return .busy }
            defer { applyLock.unlock() }
            let control = try PhotoCraftControl(port: bridge.port, tokenFile: bridge.tokenFile, allowsLegacyControl: false)
            let current = try control.snapshot()
            guard current.supportsGuards, !current.hasDialog, let shown = current.active,
                  shown.identifiesSameDocument(as: baseline), !shown.identifiesOriginalVersion(as: baseline) else {
                return .unchanged
            }
            guard let open = shown.openStamp, let content = shown.contentStamp,
                  let checkpoint = checkpoints.last(where: { $0.openStamp == open && $0.contentStamp == content }),
                  try current.filterFormat() == format, (current.document["resolution"] as? Double) == resolution else {
                return .stale
            }
            guard let effect = checkpoint.effect else {
                if let nativeSource { try? FileManager.default.removeItem(at: nativeSource.file) }
                nativeSource = nil
                editableLayerID = nil
                editableDestinationKey = nil
                lastResult = nil
                baseline = shown
                return .reset
            }
            guard (try? current.validateSource(layerID: effect, allowsEditable: true)) != nil,
                  current.layer(effect)?["kind"] as? String == "Smart Object" else { return .pending }
            try control.requireIdleActions()
            var exported: URL?
            var adopted = false
            defer { if !adopted, let exported { try? FileManager.default.removeItem(at: exported) } }
            let file = try bridge.exportSmartObject(effect, from: shown, editorRow: current.layer(effect), format: format,
                                                    named: "history-\(UUID().uuidString)", in: folder, using: control)
            exported = file
            let confirmed = try control.activateOriginal(shown, layerID: effect, lastResult: nil, allowsEditable: true)
            let restored = try confirmed.requireActive()
            // The history moved during the export: not an unknown edit, so check again.
            guard restored.identifiesOriginalVersion(as: shown) else { return .busy }
            let source = NativeActionWorkspace.Source(file: file, layerIndex: 0)
            let effectState = try readEffect(source)
            // Reading a large effect takes time, and more Undo or Redo can arrive meanwhile. Adopt
            // it only if the editor still shows the exact version that was exported.
            let settled = try control.snapshot()
            guard !settled.hasDialog, let latest = settled.active, latest.identifiesOriginalVersion(as: restored),
                  (try? settled.validateSource(layerID: effect, allowsEditable: true)) != nil else { return .busy }
            if let nativeSource { try? FileManager.default.removeItem(at: nativeSource.file) }
            nativeSource = source
            adopted = true
            editableLayerID = effect
            // References the panel prepared against the undone version must not address this one.
            let key = UUID().uuidString
            editableDestinationKey = key
            lastResult = nil
            baseline = latest
            return .restored(effectState, key)
        }

        func editorDestinationKey() -> String? {
            applyLock.withLock {
                !usesComposite && editableLayerID != nil ? editableDestinationKey : nil
            }
        }

        func actionSource() -> NativeActionWorkspace.Source {
            applyLock.withLock { nativeSource ?? NativeActionWorkspace.Source(file: input) }
        }

        func placeAsset(_ asset: NativeActionWorkspace.Asset) throws -> JSONValue {
            guard applyLock.try() else { throw BridgeFailure("An Apply operation is already in progress.") }
            defer { applyLock.unlock() }
            let name = (asset.path as NSString).lastPathComponent
            let extensionName = (name as NSString).pathExtension.lowercased()
            guard !asset.immutable, name.utf8.count <= 255, !name.contains("\\"),
                  name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
                  ["psd", "png", "jpg", "jpeg"].contains(extensionName),
                  (1...64 * 1_024 * 1_024).contains(asset.data.count) else {
                throw BridgeFailure("Place a PSD, PNG, or JPEG image of up to 64 MiB from the panel's download folder.")
            }

            let stage = folder.appendingPathComponent("place-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: stage) }
            let file = stage.appendingPathComponent(name)
            try asset.data.write(to: file, options: .withoutOverwriting)

            let control = try PhotoCraftControl(port: bridge.port, tokenFile: bridge.tokenFile, allowsLegacyControl: false)
            try control.requireIdleActions()
            let active = try control.snapshot()
            guard active.supportsGuards else { throw BridgeFailure("Placing a plug-in asset needs the matching PhotoCraft patch.") }
            let shown = try active.requireActive()
            let current: PhotoCraftSnapshot
            if shown.identifiesSameDocument(as: baseline) {
                current = active
            } else if let compositeResult, shown.identifiesSameDocument(as: compositeResult) {
                current = try control.activateOriginal(baseline, layerID: nil, lastResult: nil, requiresFilterSource: false)
            } else {
                throw BridgeFailure("Return to the document where you opened the panel before placing an asset.")
            }
            let target = try current.requireActive()
            guard try current.filterFormat().supportsLayers else {
                throw BridgeFailure("Place an asset in an RGB, Grayscale, CMYK, or Lab document.")
            }
            let reply = try control.guardedCommand("file.placeEmbedded", ["path": file.path, "pluginCraftPlaceAsset": true],
                                                   active: target, layer: current.activeLayer, requireLayerMatch: true, commitID: UUID())
            let after = try control.state(after: reply)
            guard let edited = after.active, edited.identifiesSameDocument(as: target), edited.revision > target.revision,
                  let placed = reply["layer"] as? UInt64, placed == after.activeLayer,
                  let layer = after.layer(placed, includingGroups: true), layer["kind"] as? String == "Smart Object",
                  (layer["smartSource"] as? [String: Any])?["kind"] as? String == "embedded" else {
                throw BridgeFailure("PhotoCraft could not confirm placement of the embedded asset.")
            }
            // The original capture stays stale if an edit preceded placement. A composite capture
            // also becomes stale when its visible layers change.
            if !usesComposite, target.identifiesOriginalVersion(as: baseline) {
                baseline = edited
                if supportsEditable { recordCheckpoint(edited, effect: editableLayerID) }
            }
            return .object(["placedAsset": .boolean(true)])
        }

        func applyNative(_ answer: NativeActionWorkspace.Answer) throws -> JSONValue {
            if usesComposite {
                guard let rendered = answer.renderedFile else { throw BridgeFailure("The Photoshop action returned no image.") }
                let retained: NativeActionWorkspace.Source?
                if let source = answer.editableResult?.source {
                    let staged = folder.appendingPathComponent("composite-editable-\(UUID().uuidString).\(source.file.pathExtension)")
                    try FileManager.default.moveItem(at: source.file, to: staged)
                    retained = NativeActionWorkspace.Source(file: staged, layerIndex: source.layerIndex)
                } else {
                    retained = nil
                }
                var committed = false
                defer { if !committed, let retained { try? FileManager.default.removeItem(at: retained.file) } }
                try FileManager.default.copyItem(at: rendered, to: output)
                defer { try? FileManager.default.removeItem(at: output) }
                try apply()
                applyLock.withLock {
                    if let nativeSource { try? FileManager.default.removeItem(at: nativeSource.file) }
                    nativeSource = retained
                }
                committed = true
                if let editable = answer.editableResult?.layer {
                    var metadata: [String: JSONValue] = ["name": .string(editable.name)]
                    metadata["generatorSettings"] = editable.generatorSettings
                    return .object(["editableLayer": .object(metadata)])
                }
                return .object(["capturedSource": .boolean(true)])
            }
            if !usesComposite, let editable = answer.editableResult, let index = editable.source.layerIndex, supportsEditable {
                try applyLayered(file: editable.source.file, indices: [index], editable: editable.layer)
                let settings = editable.layer.generatorSettings
                var layer: [String: JSONValue] = ["name": .string(editable.layer.name)]
                layer["generatorSettings"] = settings
                if let key = editorDestinationKey() { layer["editorDestinationKey"] = .string(key) }
                return .object(["editableLayer": .object(layer)])
            }
            if !usesComposite, let released = answer.releasedResult, supportsEditable {
                try applyLayered(file: released.file, indices: released.layerIndices, editable: nil)
                return .object(["releasedLayers": .boolean(true)])
            }
            guard let file = answer.renderedFile else { throw BridgeFailure("The Photoshop action returned no image.") }
            try FileManager.default.copyItem(at: file, to: output)
            defer { try? FileManager.default.removeItem(at: output) }
            try apply()
            return .boolean(true)
        }

        private func applyLayered(file: URL, indices: [Int], editable: NativeActionWorkspace.EditableLayer?) throws {
            guard applyLock.try() else { throw BridgeFailure("An Apply operation is already in progress.") }
            defer { applyLock.unlock() }
            let existingEffect = editableLayerID
            guard editable != nil || existingEffect != nil else {
                throw BridgeFailure("Only a captured Smart Object can be released into layers.")
            }
            let control = try PhotoCraftControl(port: bridge.port, tokenFile: bridge.tokenFile, allowsLegacyControl: false)
            try control.requireIdleActions()
            let current: PhotoCraftSnapshot
            if let existingEffect {
                current = try control.activateOriginal(baseline, layerID: existingEffect, lastResult: nil, allowsEditable: true,
                                                       requiresOriginalVersion: true)
                guard try current.requireActive().identifiesOriginalVersion(as: baseline) else {
                    throw BridgeFailure("The Smart Object changed in PhotoCraft. Reopen the panel to edit the current version.")
                }
            } else {
                current = try bridge.verifiedTarget(baseline, layerID: layerID, lastResult: lastResult,
                                                    input: input, exactSource: exactSource, region: region, using: control)
            }
            let target = try current.requireActive()
            guard try current.filterFormat() == format, (current.document["resolution"] as? Double) == resolution else {
                throw BridgeFailure("PhotoCraft could not verify the Smart Object's destination.")
            }
            let staged = folder.appendingPathComponent("editable-\(UUID().uuidString).\(file.pathExtension)")
            // The finished worker's result is owned by this session and consumed once.
            try FileManager.default.moveItem(at: file, to: staged)
            var retained = false
            defer { if !retained { try? FileManager.default.removeItem(at: staged) } }

            let response = try control.openScratch(staged, active: target, layer: current.activeLayer)
            let resultPath = response["path"] as? String ?? staged.resolvingSymlinksInPath().path
            let imported = try control.state(after: response)
            let scratch = imported.active?.path == resultPath ? imported.active : nil
            defer { control.closeScratch(scratch) }
            let layers = Array(imported.topLevelLayers.reversed())
            guard let opened = scratch, opened.size == processingSize,
                  !indices.isEmpty, indices.allSatisfy(layers.indices.contains), imported.tabs.contains(target) else {
                throw BridgeFailure("PhotoCraft could not load the layered filter result.")
            }
            let outputs = indices.compactMap { layers[$0]["id"] as? UInt64 }
            guard outputs.count == indices.count,
                  let lastIndex = indices.last,
                  editable == nil || (indices.count == 1 && layers[lastIndex]["kind"] as? String == "Smart Object" &&
                      (layers[lastIndex]["smartSource"] as? [String: Any])?["kind"] as? String == "embedded") else {
                throw BridgeFailure("PhotoCraft could not verify the layered filter result.")
            }
            let hidden = existingEffect == nil ? [layerID, lastResult].compactMap { $0 } : []
            let (copied, after) = try control.copyLayers(outputs, from: opened, to: target, name: editable?.name,
                                                         offset: region?.offset, hiding: hidden,
                                                         replacing: editable != nil ? existingEffect : nil,
                                                         releasing: editable == nil ? existingEffect : nil,
                                                         sourceSelection: imported.activeLayer, commitID: UUID())
            guard let edited = after.active, edited.identifiesSameDocument(as: target), edited.revision > target.revision,
                  let active = copied.last, after.activeLayer == active, (existingEffect ?? active) == active,
                  copied.allSatisfy({ after.layer($0) != nil }),
                  editable == nil || after.layer(active)?["kind"] as? String == "Smart Object" else {
                throw BridgeFailure("PhotoCraft could not confirm the layered filter result.")
            }
            if let nativeSource { try? FileManager.default.removeItem(at: nativeSource.file) }
            nativeSource = editable.map { _ in NativeActionWorkspace.Source(file: staged, layerIndex: lastIndex) }
            retained = nativeSource != nil
            editableLayerID = editable.map { _ in active }
            if editable == nil {
                editableDestinationKey = nil
            } else if existingEffect == nil {
                editableDestinationKey = UUID().uuidString
            }
            baseline = edited
            recordCheckpoint(edited, effect: editableLayerID)
        }

        func apply() throws {
            guard applyLock.try() else { throw BridgeFailure("An Apply operation is already in progress.") }
            defer {
                try? FileManager.default.removeItem(at: output)
                applyLock.unlock()
            }
            guard editableLayerID == nil else {
                throw BridgeFailure("This operation did not return an editable Smart Object.")
            }
            try bridge.validatePNG(output, size: processingSize)
            // Start each Apply with a fresh connection because PhotoCraft closes idle sockets.
            let control = try PhotoCraftControl(port: bridge.port, tokenFile: bridge.tokenFile,
                                                allowsLegacyControl: bridge.allowsLegacyControl)
            try control.requireIdleActions()
            if usesComposite {
                try applyComposite(using: control)
                if let nativeSource { try? FileManager.default.removeItem(at: nativeSource.file) }
                nativeSource = nil
                return
            }
            let current = try bridge.verifiedTarget(baseline, layerID: layerID, lastResult: lastResult,
                                                    input: input, exactSource: exactSource, region: region, using: control)
            let target = try current.requireActive()
            guard try current.filterFormat() == format, (current.document["resolution"] as? Double) == resolution else {
                throw BridgeFailure("The source document format changed. Open the filter again.")
            }

            // RGB and grayscale 32-bit documents store linear-light samples. Go through a
            // 16-bit duplicate with the destination profile so PhotoCraft converts the
            // result's colour first, then linearizes it with the native depth command.
            let colorDraftName = "PluginCraft Color \(UUID().uuidString)"
            var colorDraft: PhotoCraftTab?
            var colorLayer: UInt64?
            defer { control.closeScratch(colorDraft) }
            let deliversSeparateDocument = !format.supportsLayers
            if !deliversSeparateDocument, format.needsLinearResult {
                let (draft, id, _) = try bridge.duplicateLayer(layerID, from: target, selected: current.activeLayer,
                                                              named: colorDraftName, format: format, using: control)
                colorDraft = draft
                colorLayer = id
                let working = try region.map { try control.cropScratch(draft, layer: id, to: $0) } ?? draft
                colorDraft = working
                colorDraft = try control.editScratch(working, layer: id, "image.mode.bits16").requireActive()
            }

            let response = try control.openScratch(output, documents: [target],
                                                   active: colorDraft ?? target, layer: colorLayer ?? current.activeLayer)
            let resultPath = response["path"] as? String ?? output.resolvingSymlinksInPath().path
            var scratchResult: PhotoCraftTab?
            defer { control.closeScratch(scratchResult) }
            let ready = try control.state(after: response)
            if ready.active?.path == resultPath { scratchResult = ready.active }
            guard let result = ready.active, result.path == resultPath, result.size == processingSize,
                  let resultLayer = ready.activeLayer, ready.tabs.contains(target) else {
                throw BridgeFailure("PhotoCraft could not confirm where the filtered layer should go.")
            }
            let nativeSize = region?.size ?? target.size
            let workingResult = if processingSize == nativeSize { result } else {
                try control.resizeScratch(result, layer: resultLayer, to: nativeSize)
            }
            scratchResult = workingResult
            if deliversSeparateDocument {
                let delivered = try control.guardedCommand("image.duplicate", ["name": resultName, "pluginCraftUnsaved": true],
                                                           documents: [target], active: workingResult, layer: resultLayer,
                                                           commitID: UUID())
                let finished = try control.state(after: delivered)
                guard let created = finished.active, created.name == resultName, created.dirty,
                      created.openStamp != workingResult.openStamp, created.path == nil, created.size == target.size else {
                    throw BridgeFailure("PhotoCraft could not confirm the separate RGB result document.")
                }
                return
            }
            let outputTab: PhotoCraftTab
            let outputLayer: UInt64
            if let draft = colorDraft {
                let (copied, state) = try control.copyLayer(resultLayer, from: workingResult, to: draft, name: resultName)
                let checked = try state.requireActive()
                colorDraft = checked
                outputTab = try control.editScratch(checked, layer: copied, "image.mode.bits32").requireActive()
                colorDraft = outputTab
                outputLayer = copied
            } else {
                outputTab = workingResult
                outputLayer = resultLayer
            }
            let previous = lastResult.flatMap { id in current.topLevelLayers.contains { $0["id"] as? UInt64 == id } ? id : nil }
            let hideLayers = [layerID, previous].compactMap { $0 }
            let (copiedLayer, after) = try control.copyLayer(outputLayer, from: outputTab, to: target, name: resultName,
                                                             offset: region?.offset,
                                                             hiding: hideLayers, commitID: UUID())
            guard let edited = after.active, edited.index == target.index,
                  edited.matchesLocation(of: target), edited.openStamp == target.openStamp,
                  edited.revision > target.revision,
                  after.activeLayer == copiedLayer,
                  hideLayers.allSatisfy({ id in after.topLevelLayers.contains { $0["id"] as? UInt64 == id && $0["visible"] as? Bool == false } }) else {
                throw BridgeFailure("The result was copied, but PhotoCraft could not confirm the destination. Check the open documents.")
            }
            baseline = edited
            lastResult = copiedLayer
        }

        /// Captures the visible composite of `target`, a newer version of the session's document,
        /// and returns its confirmed state when the capture equals the session's input. Only the
        /// tab the user is viewing is captured, so a refusal changes no tab. Called with applyLock held.
        private func reverifiedComposite(_ target: PhotoCraftTab, in current: PhotoCraftSnapshot,
                                         using control: PhotoCraftControl) throws -> PhotoCraftSnapshot {
            let stale = BridgeFailure("The visible composite changed while the plug-in was open. Reopen it to capture the updated document.")
            guard current.active == target, try current.filterFormat() == format,
                  (current.document["resolution"] as? Double).flatMap({ $0.isFinite && $0 > 0 ? $0 : nil }) == resolution else {
                throw stale
            }
            let fresh = folder.appendingPathComponent("current-composite-\(UUID().uuidString).png")
            defer { try? FileManager.default.removeItem(at: fresh) }
            try bridge.exportLayer(nil, from: target, format: format, size: processingSize, region: region,
                                   to: fresh, using: control, usesComposite: true)
            let confirmed = try control.activateOriginal(target, layerID: nil, lastResult: nil, requiresFilterSource: false)
            guard try confirmed.requireActive().identifiesOriginalVersion(as: target) else {
                throw BridgeFailure("The document changed while PluginCraft checked its visible layers. Run the filter again.")
            }
            guard try UXPPixels(input: input).rgba == UXPPixels(input: fresh).rgba else { throw stale }
            baseline = target
            return confirmed
        }

        /// Keeps an unfiltered RGB history baseline, so every Apply can be
        /// undone without changing the source document or discarding earlier result history.
        private func applyComposite(using control: PhotoCraftControl) throws {
            var current = try control.snapshot()
            guard !current.hasDialog else {
                throw BridgeFailure("Close the open PhotoCraft dialog before applying the filter.")
            }
            let candidates = current.tabs.filter { $0.identifiesSameDocument(as: baseline) }
            guard candidates.count == 1, var target = candidates.first else {
                throw BridgeFailure("The document where you opened the panel is no longer open. Reopen the plug-in on the current document.")
            }
            if !target.identifiesOriginalVersion(as: baseline) {
                // A newer version of the same document (for example after Deselect or expanding a
                // group). Accept it only if capturing it again yields exactly the pixels the plug-in
                // received, which is what reopening the panel would capture.
                current = try reverifiedComposite(target, in: current, using: control)
                target = try current.requireActive()
            }
            guard let shown = current.active else { throw BridgeFailure("Open the document where you opened the panel.") }
            let response = try control.openScratch(output, documents: [target], active: shown, layer: current.activeLayer)
            let resultPath = response["path"] as? String ?? output.resolvingSymlinksInPath().path
            var scratchResult: PhotoCraftTab?
            defer { control.closeScratch(scratchResult) }
            let ready = try control.state(after: response)
            if ready.active?.path == resultPath { scratchResult = ready.active }
            guard let result = ready.active, result.path == resultPath, result.size == processingSize,
                  let resultLayer = ready.activeLayer, ready.tabs.contains(target) else {
                throw BridgeFailure("PhotoCraft could not open the filtered composite.")
            }
            let workingResult = processingSize == target.size ? result :
                try control.resizeScratch(result, layer: resultLayer, to: target.size)
            scratchResult = workingResult
            let resultTarget: PhotoCraftTab
            let resultTargetLayer: UInt64
            var baselineScratch: PhotoCraftTab?
            var uncommittedResult: PhotoCraftTab?
            defer {
                control.closeScratch(baselineScratch)
                control.closeScratch(uncommittedResult)
            }
            if let previous = compositeResult, let layer = compositeResultLayer,
               let reusable = try reconfirmedCompositeResult(previous, layer: layer, keeping: [target],
                                                             returningTo: workingResult, using: control) {
                resultTarget = reusable
                resultTargetLayer = layer
            } else {
                // Start the result's history on the captured input, never on the already-filtered
                // output. Resizing this one RGB layer also covers reduced/non-RGB captures.
                let opened = try control.openScratch(input, documents: [target], active: workingResult, layer: resultLayer)
                let state = try control.state(after: opened)
                let inputPath = opened["path"] as? String ?? input.resolvingSymlinksInPath().path
                guard let baseline = state.active, baseline.path == inputPath, baseline.size == processingSize,
                      let baselineLayer = state.activeLayer else {
                    throw BridgeFailure("PhotoCraft could not open the unfiltered result baseline.")
                }
                baselineScratch = baseline
                let sized = processingSize == target.size ? baseline :
                    try control.resizeScratch(baseline, layer: baselineLayer, to: target.size)
                baselineScratch = sized
                let delivered = try control.guardedCommand("image.duplicate", ["name": resultName, "pluginCraftUnsaved": true],
                                                           documents: [target], active: sized, layer: baselineLayer,
                                                           commitID: UUID())
                let finished = try control.state(after: delivered)
                guard let created = finished.active, created.name == resultName, created.dirty,
                      created.openStamp != sized.openStamp, created.path == nil, created.size == target.size,
                      let createdLayer = finished.activeLayer else {
                    throw BridgeFailure("PhotoCraft could not confirm the separate RGB result document.")
                }
                uncommittedResult = created
                resultTarget = created
                resultTargetLayer = createdLayer
            }
            let active = try control.snapshot()
            let shownResult = try active.requireActive()
            if !shownResult.identifiesOriginalVersion(as: workingResult) {
                _ = try control.guardedCommand("document.activate", ["document": workingResult.index],
                                                documents: [target, resultTarget, workingResult], active: shownResult)
            }
            let (copied, after) = try control.copyLayer(resultLayer, from: workingResult, to: resultTarget, name: resultName,
                                                        replacing: resultTargetLayer, guardedDocuments: [target], commitID: UUID())
            guard let created = after.active, created.identifiesSameDocument(as: resultTarget),
                  created.revision > resultTarget.revision, after.activeLayer == copied, copied == resultTargetLayer,
                  after.topLevelLayers.count == 1, after.topLevelLayers[0]["kind"] as? String == "Pixel" else {
                throw BridgeFailure("PhotoCraft could not confirm the undoable composite result.")
            }
            compositeResult = created
            compositeResultLayer = copied
            compositeResultDocument = after.document
            let delivered = folder.appendingPathComponent("delivered-result.png")
            try? FileManager.default.removeItem(at: delivered)
            compositeDelivered = (try? FileManager.default.copyItem(at: output, to: delivered)) == nil ? nil : delivered
            uncommittedResult = nil
        }

        /// The previous composite result, when the next Apply may replace its layer: the tab is
        /// still exactly as PluginCraft left it. Before a save, PhotoCraft 0.24.5 writes the Layer
        /// Mask Display Options into the document (also for a flat PNG copy): a new content version
        /// that is not a history step, so its revision and unsaved state stay. Such a version is
        /// accepted only when no history step, Undo, Redo, selection change or Save As followed
        /// (same open document, location, revision and unsaved state), PhotoCraft still reports the
        /// document exactly as it confirmed it after the delivery, and its visible composite equals
        /// pixel for pixel a PhotoCraft rendering of the pixels delivered into it. Otherwise the
        /// tab counts as edited and stays open beside a new result. Leaves `working` active again
        /// whenever it checked a new version. Called with applyLock held.
        private func reconfirmedCompositeResult(_ previous: PhotoCraftTab, layer: UInt64,
                                                keeping documents: [PhotoCraftTab], returningTo working: PhotoCraftTab,
                                                using control: PhotoCraftControl) throws -> PhotoCraftTab? {
            let current = try control.snapshot()
            let versions = current.tabs.filter {
                $0.identifiesSameDocument(as: previous) && $0.revision == previous.revision && $0.dirty == previous.dirty
            }
            guard versions.count == 1, let candidate = versions.first else { return nil }
            if candidate.identifiesOriginalVersion(as: previous) { return candidate }
            guard previous.openStamp != nil, previous.contentStamp != nil, candidate.contentStamp != nil,
                  let delivered = compositeDelivered, let confirmedDocument = compositeResultDocument else { return nil }
            let kept = documents + [working]
            let changed = BridgeFailure("A PhotoCraft document changed while PluginCraft checked the previous result. Run the filter again.")
            defer {
                if let now = try? control.snapshot(), let shown = now.active, shown != working, !now.hasDialog {
                    _ = try? control.guardedCommand("document.activate", ["document": working.index],
                                                    documents: kept, active: shown)
                }
            }
            let shown = try current.requireActive()
            let viewing = shown == candidate ? current :
                try control.state(after: control.guardedCommand("document.activate", ["document": candidate.index],
                                                                documents: kept + [candidate], active: shown))
            guard viewing.active == candidate, viewing.activeLayer == layer, !viewing.hasDialog,
                  NSDictionary(dictionary: viewing.document).isEqual(to: confirmedDocument) else {
                return nil
            }
            let check = UUID().uuidString
            let shownFile = folder.appendingPathComponent("result-check-\(check).png")
            let referenceFile = folder.appendingPathComponent("result-reference-\(check).png")
            defer {
                try? FileManager.default.removeItem(at: shownFile)
                try? FileManager.default.removeItem(at: referenceFile)
            }
            try bridge.exportLayer(nil, from: candidate, selected: layer, format: viewing.filterFormat(), size: candidate.size,
                                   region: nil, to: shownFile, using: control, usesComposite: true)
            // The reference takes the path the delivery took: the delivered file opened in
            // PhotoCraft and, for a reduced capture, resized the same way to the result's size.
            let before = try control.snapshot()
            let opened = try control.openScratch(delivered, documents: kept + [candidate],
                                                 active: before.requireActive(), layer: before.activeLayer)
            let referencePath = opened["path"] as? String ?? delivered.resolvingSymlinksInPath().path
            var reference: PhotoCraftTab?
            defer { control.closeScratch(reference) }
            let state = try control.state(after: opened)
            if state.active?.path == referencePath { reference = state.active }
            guard let unsized = reference, unsized.size == processingSize, let referenceLayer = state.activeLayer else {
                throw BridgeFailure("PhotoCraft could not open the delivered result for comparison.")
            }
            let sized = processingSize == candidate.size ? unsized :
                try control.resizeScratch(unsized, layer: referenceLayer, to: candidate.size)
            reference = sized
            try bridge.exportLayer(nil, from: sized, selected: referenceLayer, format: state.filterFormat(), size: candidate.size,
                                   region: nil, to: referenceFile, using: control, usesComposite: true)
            let after = try control.snapshot()
            let checked = after.tabs.filter {
                $0.identifiesOriginalVersion(as: candidate) && $0.revision == candidate.revision && $0.dirty == candidate.dirty
            }
            guard checked.count == 1, kept.allSatisfy(after.tabs.contains) else { throw changed }
            guard try UXPPixels(input: shownFile).rgba == UXPPixels(input: referenceFile).rgba else { return nil }
            return checked[0]
        }
    }

    /// The snapshot format for a Smart Object's editable source. PhotoCraft's native document keeps
    /// embedded contents as they are, including the PSB contents of a layer embedded in a PSD.
    /// A PSD export converts them into PSB again and carries any linked files of their own into
    /// the next transfer, so it remains only the fallback when either row does not report
    /// embedded contents. `editorRow` is the effect in the editor; `copyRow` is its duplicate.
    private static func snapshotExtension(editorRow: [String: Any]?, copyRow: [String: Any]?) -> String {
        let embedded = { (row: [String: Any]?) in
            row?["kind"] as? String == "Smart Object" && (row?["smartSource"] as? [String: Any])?["kind"] as? String == "embedded"
        }
        return embedded(editorRow) && embedded(copyRow) ? "pcraft" : "psd"
    }

    /// Exports one Smart Object as a single-layer document `<name>.pcraft` or `<name>.psd` in `folder`
    /// through a fresh disposable duplicate, and returns the confirmed file.
    private func exportSmartObject(_ layer: UInt64, from target: PhotoCraftTab, editorRow: [String: Any]?,
                                   format: FilterDocumentFormat, named name: String, in folder: URL,
                                   using control: PhotoCraftControl) throws -> URL {
        let (scratch, id, copyRow) = try duplicateLayer(layer, from: target, selected: layer,
                                                        named: "PluginCraft Smart Object \(UUID().uuidString)",
                                                        format: format, using: control)
        var disposable = scratch
        defer { control.closeScratch(disposable) }
        let file = folder.appendingPathComponent(name)
            .appendingPathExtension(Self.snapshotExtension(editorRow: editorRow, copyRow: copyRow))
        var confirmed = false
        defer { if !confirmed { try? FileManager.default.removeItem(at: file) } }
        do {
            _ = try control.guardedCall("app.save", ["path": file.path, "wait": true], active: scratch, layer: id)
        } catch {
            disposable = control.savedScratch(scratch) ?? scratch
            throw error
        }
        let refreshed = try control.snapshot()
        let path = file.resolvingSymlinksInPath().path
        guard let saved = refreshed.tabs.first(where: {
            $0.openStamp == scratch.openStamp && $0.revision == scratch.revision && $0.size == scratch.size &&
            $0.path.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == path && !$0.dirty
        }) else {
            throw BridgeFailure("PhotoCraft could not confirm the exported Smart Object source.")
        }
        disposable = saved
        let attributes = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink == false,
              let bytes = attributes.fileSize, (1...NativeActionWorkspace.maxLayeredBytes).contains(bytes) else {
            throw BridgeFailure("The editable Smart Object source exceeds the supported transfer size.")
        }
        confirmed = true
        return file
    }

    private func verifiedTarget(_ original: PhotoCraftTab, layerID: UInt64?, lastResult: UInt64? = nil,
                                input: URL, exactSource: Bool, region: FilterRegion?,
                                using control: PhotoCraftControl) throws -> PhotoCraftSnapshot {
        let selection = try control.activateOriginal(original, layerID: layerID, lastResult: lastResult)
        let current = try selection.requireActive()
        if current.identifiesOriginalVersion(as: original) { return selection }
        guard exactSource else {
            throw BridgeFailure("The original document changed after the temporary filter copy was made. Open the filter again.")
        }

        // A visibility change on another layer changes the document but may leave the source
        // intact. Compare the pixels the plug-in actually received before accepting a newer edit.
        if let region, let layerID, !region.matchesSourceBounds(selection, layer: layerID) {
            throw BridgeFailure("The original layer’s bounds changed while the filter was open. Open the filter again.")
        }
        let fresh = input.deletingLastPathComponent().appendingPathComponent("current-source.png")
        try exportLayer(layerID, from: current, selected: selection.activeLayer, format: selection.filterFormat(),
                        size: region?.size ?? original.size, region: region, to: fresh, using: control)
        let confirmed = try control.activateOriginal(current, layerID: layerID, lastResult: lastResult)
        guard try confirmed.requireActive().identifiesOriginalVersion(as: current) else {
            throw BridgeFailure("The document changed while PhotoCraft checked the original layer. Run the filter again.")
        }
        guard try UXPPixels(input: input).rgba == UXPPixels(input: fresh).rgba else {
            throw BridgeFailure("The original layer’s pixels changed while the filter was open. Run it again on the updated layer.")
        }
        return confirmed
    }

    private func exportLayer(_ layerID: UInt64?, from original: PhotoCraftTab, selected: UInt64? = nil,
                             format: FilterDocumentFormat, size: [Int], region: FilterRegion?, to file: URL,
                             using control: PhotoCraftControl, usesComposite: Bool = false) throws {
        let draftName = "PluginCraft Input \(UUID().uuidString)"
        var disposableDraft: PhotoCraftTab?
        defer { control.closeScratch(disposableDraft) }
        let (scratch, originalLayer, duplicatedSource) = try duplicateLayer(layerID, from: original, selected: selected ?? layerID,
                                                                           named: draftName, format: format, using: control,
                                                                           compositeSize: usesComposite ? size : nil)
        var working = scratch
        disposableDraft = working
        var duplicatedLayer = originalLayer
        if duplicatedSource?["visible"] as? Bool == false, let duplicatedLayer {
            working = try control.editScratch(working, layer: duplicatedLayer, "layer.setProps",
                                              ["layer": duplicatedLayer, "visible": true]).requireActive()
            disposableDraft = working
        }
        if let region {
            working = try control.cropScratch(working, layer: duplicatedLayer, to: region)
            disposableDraft = working
        }
        if working.size != size {
            working = try control.resizeScratch(working, layer: duplicatedLayer, to: size)
            disposableDraft = working
        }
        if format.depth != 8 {
            working = try control.editScratch(working, layer: duplicatedLayer, "image.mode.bits8").requireActive()
            disposableDraft = working
        }
        // PNG exports render Multichannel with its ink colors. RGB mode conversion can instead
        // assign exactly three ink plates to RGB components, changing the visible image.
        if format.mode != "Rgb" && format.mode != "Multichannel" {
            let converted = try control.editScratch(working, layer: duplicatedLayer, "image.mode.rgb",
                                                     ["profile": "srgb"], replacesLayer: !format.supportsLayers)
            working = try converted.requireActive()
            disposableDraft = working
            duplicatedLayer = converted.activeLayer
        }
        // Cleanup follows the version the save leaves, which can differ from `working` (`savedScratch`).
        defer { disposableDraft = control.savedScratch(working) ?? working }
        _ = try control.guardedCall("app.save", ["path": file.path], active: working, layer: duplicatedLayer)
        try validatePNG(file, size: size)
    }

    private func duplicateLayer(_ layerID: UInt64?, from original: PhotoCraftTab, selected: UInt64?,
                                named name: String, format: FilterDocumentFormat, using control: PhotoCraftControl,
                                compositeSize: [Int]? = nil) throws -> (PhotoCraftTab, UInt64?, [String: Any]?) {
        let duplicate: [String: Any]
        do {
            duplicate = if format.supportsLayers, let layerID {
                try control.guardedCommand("layer.duplicate", ["layer": layerID, "document": "new", "documentName": name],
                                           active: original, layer: selected)
            } else if compositeSize != nil, format.mergesNativeComposite {
                // One merged layer in the document's own colour model, rendered in bands. The
                // later resize and conversions then process one surface instead of every layer.
                try control.guardedCommand("image.duplicate", ["name": name, "pluginCraftComposite": true],
                                           active: original, layer: selected)
            } else {
                try control.guardedCommand("image.duplicate", ["name": name], active: original, layer: selected)
            }
        } catch {
            control.closeUnconfirmedScratch(named: name)
            throw error
        }
        let draft = try control.state(after: duplicate)
        let failure = BridgeFailure("The active document changed during the handoff. Run the filter again.")
        guard let scratch = draft.active, scratch.name == name,
              scratch.index == duplicate["document"] as? Int else { throw failure }
        if compositeSize != nil || format.mode == "Multichannel" { return (scratch, draft.activeLayer, nil) }
        guard let layer = draft.activeLayer,
              !format.supportsLayers || layer == duplicate["layer"] as? UInt64,
              let source = draft.topLevelLayers.first(where: { $0["id"] as? UInt64 == layer }) else {
            throw failure
        }
        return (scratch, layer, source)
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
            throw BridgeFailure("The filter handoff needs an 8-bit PNG at \(size[0]) × \(size[1]) pixels.")
        }
    }
}

/// Coordinates are in document pixels and may extend outside the visible canvas.
private struct FilterRegion {
    let x: Int
    let y: Int
    let size: [Int]
    let sourceBounds: [Int]
    var offset: [Int] { [x, y] }

    init?(snapshot: PhotoCraftSnapshot, layer: UInt64?, canvas: [Int], limit: Int) {
        guard canvas[1] > limit / canvas[0], snapshot.supportsGuards, let layer,
              let bounds = Self.bounds(in: snapshot, layer: layer) else { return nil }
        let left = bounds[0], top = bounds[1], right = left + bounds[2], bottom = top + bounds[3]
        // Leave up to 128 native pixels for glows and other effects. Shrink the padding
        // before shrinking the source, and retain source pixels that overhang the canvas.
        func padded(_ margin: Int) -> (Int, Int, Int, Int) {
            let x = left - min(margin, max(0, left))
            let y = top - min(margin, max(0, top))
            let w = right + min(margin, max(0, canvas[0] - right)) - x
            let h = bottom + min(margin, max(0, canvas[1] - bottom)) - y
            return (x, y, w, h)
        }
        var low = 0, high = 128
        while low < high {
            let mid = (low + high + 1) / 2
            let (_, _, w, h) = padded(mid)
            if h <= limit / w { low = mid } else { high = mid - 1 }
        }
        let (x, y, w, h) = padded(low)
        guard x != 0 || y != 0 || [w, h] != canvas else { return nil }
        self.x = x
        self.y = y
        size = [w, h]
        sourceBounds = bounds
    }

    private static func bounds(in snapshot: PhotoCraftSnapshot, layer: UInt64) -> [Int]? {
        guard let row = snapshot.topLevelLayers.first(where: { $0["id"] as? UInt64 == layer }),
              row["transparentOutsideBounds"] as? Bool == true,
              let bounds = row["bounds"] as? [Int], bounds.count == 4,
              bounds[2] > 0, bounds[3] > 0 else { return nil }
        return bounds
    }

    func matchesSourceBounds(_ snapshot: PhotoCraftSnapshot, layer: UInt64) -> Bool {
        Self.bounds(in: snapshot, layer: layer) == sourceBounds
    }
}

struct ReducedFilterResolution: LocalizedError {
    fileprivate let source: PhotoCraftTab
    fileprivate let layer: UInt64?
    let processing: [Int]
    fileprivate let regionSize: [Int]?
    fileprivate let limit: Int

    var errorDescription: String? {
        let size = regionSize ?? source.size
        let area = regionSize == nil ? "canvas" : "selected layer area"
        return "The \(size[0]) × \(size[1]) \(area) contains \((size[0] * size[1]).formatted()) pixels. PluginCraft can process up to \(limit.formatted()) pixels at full resolution."
    }

    var recoverySuggestion: String? {
        "Filter a temporary \(processing[0]) × \(processing[1]) copy and enlarge the result back to its original dimensions. Fine detail in the result may differ."
    }

    fileprivate func matches(_ document: PhotoCraftTab, layer id: UInt64?) -> Bool {
        layer == id && document.identifiesOriginalVersion(as: source)
    }
}

private struct BridgeFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private struct BridgeConnectionFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private struct FilterDocumentFormat: Equatable {
    let mode: String
    let depth: Int

    var supportsLayers: Bool { ["Rgb", "Grayscale", "Cmyk", "Lab"].contains(mode) }
    /// Whether a merged composite in the document's own model keeps the colours of PhotoCraft's
    /// RGB export. CMYK composites on its inks, which differs, so its layers convert one by one.
    var mergesNativeComposite: Bool { ["Rgb", "Grayscale", "Lab"].contains(mode) }
    var needsLinearResult: Bool { depth == 32 && (mode == "Rgb" || mode == "Grayscale") }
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
    let zoom: Double?
    let hasDialog: Bool
    let supportsGuards: Bool

    var activeLayer: UInt64? { document["activeLayer"] as? UInt64 }
    var topLevelLayers: [[String: Any]] { document["layers"] as? [[String: Any]] ?? [] }
    func layer(_ id: UInt64?, includingGroups: Bool = false) -> [String: Any]? {
        guard let id else { return nil }
        var pending = topLevelLayers
        while let layer = pending.popLast() {
            if layer["id"] as? UInt64 == id { return layer }
            if includingGroups, let children = layer["children"] as? [[String: Any]] {
                pending.append(contentsOf: children)
            }
        }
        return nil
    }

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
        zoom = ((data["view"] as? [String: Any])?["zoom"] as? Double).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        hasDialog = !(data["dialogs"] as? [Any] ?? []).isEmpty
        supportsGuards = data["pluginCraftGuardVersion"] as? Int == 1
    }

    func requireActive() throws -> PhotoCraftTab {
        guard let active else { throw BridgeFailure("Open a document in PhotoCraft and select a pixel layer.") }
        guard !hasDialog else { throw BridgeFailure("Close the open PhotoCraft dialog before running the filter.") }
        return active
    }

    func filterFormat() throws -> FilterDocumentFormat {
        guard let mode = document["mode"] as? String,
              let depth = document["depth"] as? Int, [1, 8, 16, 32].contains(depth) else {
            throw BridgeFailure("PhotoCraft did not report a supported colour mode and bit depth.")
        }
        let format = FilterDocumentFormat(mode: mode, depth: depth)
        guard format.supportsLayers || mode == "Multichannel" ||
              (["Indexed", "Bitmap", "Duotone"].contains(mode) && topLevelLayers.count == 1) else {
            throw BridgeFailure("This colour mode needs a single pixel layer to make a separate RGB result document.")
        }
        return format
    }

    /// Why `validateSource` refused the selection, phrased to follow "because".
    func compositeReason(allowsEditable: Bool, fitsWorkspace: Bool) -> String {
        if document["quickMask"] as? Bool == true { return "Quick Mask is on" }
        if document["hasSelection"] as? Bool == true { return "the canvas has an active selection" }
        let channels = document["channels"] as? [String: Any]
        if (channels?["target"] as? [String: Any])?["kind"] as? String != "composite" || !(channels?["selectedColors"] is NSNull) {
            return "a single channel or mask is targeted instead of the colour composite"
        }
        guard let activeLayer else { return "no layer is selected" }
        if (document["selectedLayers"] as? [UInt64])?.count ?? 0 > 1 { return "several layers are selected" }
        let layers = topLevelLayers
        guard let index = layers.firstIndex(where: { $0["id"] as? UInt64 == activeLayer }) else {
            return layer(activeLayer, includingGroups: true) == nil ? "no layer is selected" : "the selected layer is inside a group"
        }
        let row = layers[index]
        let kind = row["kind"] as? String ?? "Layer"
        if kind == "Smart Object" {
            guard allowsEditable else { return "the selected layer is a Smart Object" }
            if (row["smartSource"] as? [String: Any])?["kind"] as? String != "embedded" {
                return "the selected Smart Object is linked rather than embedded"
            }
            if document["mode"] as? String != "Rgb" || document["depth"] as? Int != 8 {
                return "Smart Object editing needs an 8-bit RGB document"
            }
            if !fitsWorkspace {
                return "the canvas is larger than \(NativeActionWorkspace.maxPixels.formatted()) pixels, the limit for Smart Object editing"
            }
            return "the selected Smart Object cannot be edited directly"
        }
        if kind == "Group" { return "a group is selected" }
        if kind != "Pixel" { return "the selected layer is not a pixel layer" }
        if row["visible"] as? Bool != true { return "the selected layer is hidden" }
        return "the selected layer has a mask, clipping, layer effects, or non-Normal blending or opacity"
    }

    func validateSource(layerID: UInt64? = nil, lastResult: UInt64? = nil,
                        allowsEditable: Bool = false) throws -> (id: UInt64?, name: String) {
        let format = try filterFormat()
        if format.mode == "Multichannel" {
            guard document["hasSelection"] as? Bool == false, document["quickMask"] as? Bool == false else {
                throw BridgeFailure("Deselect the canvas before filtering the multichannel composite.")
            }
            return (nil, document["name"] as? String ?? "Multichannel")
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
        if allowsEditable, layer["kind"] as? String == "Smart Object" {
            guard format.mode == "Rgb", format.depth == 8,
                  (layer["smartSource"] as? [String: Any])?["kind"] as? String == "embedded" else {
                throw BridgeFailure("Editable Photoshop actions need an embedded Smart Object in an 8-bit RGB document.")
            }
            return (sourceID, layer["name"] as? String ?? "Smart Object")
        }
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

extension PhotoCraftBridge {
    /// Seconds to wait for each PhotoCraft control reply. Tests shorten it to simulate a lost reply.
    nonisolated(unsafe) static var replyTimeout = 65
}

private final class PhotoCraftControl {
    private var fd: Int32
    private var nextID = 0
    private var pending = Data()
    private let port: UInt16
    private let tokenFile: URL
    private let allowsLegacyControl: Bool
    private var supportsGuards: Bool?
    /// A reply was lost or arrived out of order, so later replies on this socket can't be matched.
    private var desynchronized = false
    /// A scratch edit whose reply was lost. PhotoCraft may still have completed it.
    private var uncertainEdit: PhotoCraftTab?

    init(port: UInt16, tokenFile: URL, allowsLegacyControl: Bool) throws {
        self.port = port
        self.tokenFile = tokenFile
        self.allowsLegacyControl = allowsLegacyControl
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
            var timeout = timeval(tv_sec: max(1, PhotoCraftBridge.replyTimeout), tv_usec: 0)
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
        guard !desynchronized else {
            throw BridgeConnectionFailure("The local connection to PhotoCraft was interrupted.")
        }
        nextID += 1
        var request = try JSONSerialization.data(withJSONObject: ["id": nextID, "method": method, "params": params])
        request.append(10)
        let reply: [String: Any]
        do {
            reply = try exchange(request)
        } catch {
            desynchronized = true
            throw error
        }
        guard reply["ok"] as? Bool == true else {
            throw BridgeFailure(reply["error"] as? String ?? "PhotoCraft could not complete \(method).")
        }
        return reply["result"] as? [String: Any] ?? [:]
    }

    private func exchange(_ request: Data) throws -> [String: Any] {        try request.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard let start = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.send(fd, start.advanced(by: offset), bytes.count - offset, 0)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw BridgeConnectionFailure("The local connection to PhotoCraft was interrupted.") }
                offset += count
            }
        }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while pending.firstIndex(of: 10) == nil {
            let count = Darwin.recv(fd, &buffer, buffer.count, 0)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw BridgeConnectionFailure("PhotoCraft closed or timed out on the local connection.") }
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
        return reply
    }

    func command(_ command: String, _ params: [String: Any] = [:]) throws -> [String: Any] {
        try call("engine.execute", ["command": command, "params": params])
    }

    func snapshot() throws -> PhotoCraftSnapshot {
        let snapshot = PhotoCraftSnapshot(try call("ui.inspect"))
        guard snapshot.supportsGuards || allowsLegacyControl else {
            throw BridgeFailure("This PluginCraft host needs the matching PhotoCraft patch. Update the patch and reopen PhotoCraft.")
        }
        supportsGuards = snapshot.supportsGuards
        return snapshot
    }

    func state(after response: [String: Any]) throws -> PhotoCraftSnapshot {
        if supportsGuards == false { return try snapshot() }
        guard let state = response["pluginCraftState"] as? [String: Any] else {
            throw BridgeFailure("PhotoCraft did not return its verified document state.")
        }
        return PhotoCraftSnapshot(state)
    }

    func guardedCommand(_ name: String, _ params: [String: Any], documents: [PhotoCraftTab] = [],
                        active: PhotoCraftTab? = nil, layer: UInt64? = nil,
                        requireLayerMatch: Bool = false,
                        commitID: UUID? = nil) throws -> [String: Any] {
        try guardedCall("engine.execute", ["command": name, "params": params],
                        documents: documents, active: active, layer: layer, requireLayerMatch: requireLayerMatch, commitID: commitID)
    }

    func guardedCall(_ name: String, _ params: [String: Any], documents: [PhotoCraftTab] = [],
                     active: PhotoCraftTab? = nil, layer: UInt64? = nil,
                     requireLayerMatch: Bool = false,
                     commitID: UUID? = nil) throws -> [String: Any] {
        var expected = documents
        if let active, !expected.contains(active) { expected.append(active) }
        if supportsGuards == nil { _ = try snapshot() }
        let failure = BridgeFailure("A PhotoCraft document changed during the handoff. Open the filter again.")
        guard !expected.isEmpty else { throw failure }
        if supportsGuards == false {
            let current = try snapshot()
            guard !current.hasDialog, expected.allSatisfy(current.tabs.contains),
                  active == nil || active == current.active,
                  (layer == nil && !requireLayerMatch) || layer == current.activeLayer else { throw failure }
            return try call(name, params)
        }
        let stamps: [[String: Any]] = try expected.map { tab in
            guard let open = tab.openStamp, let content = tab.contentStamp else { throw failure }
            return ["index": tab.index, "openStamp": open, "contentStamp": content, "revision": tab.revision]
        }
        var guardParams: [String: Any] = ["documents": stamps]
        guardParams["active"] = active?.index
        guardParams["activeLayer"] = layer.map { $0 as Any } ?? (requireLayerMatch ? NSNull() : nil)
        var guarded = params
        guarded["pluginCraftGuard"] = guardParams
        guarded["pluginCraftCommitID"] = commitID?.uuidString
        do {
            return try call(name, guarded)
        } catch let error as BridgeConnectionFailure where commitID != nil {
            guard let retry = try? PhotoCraftControl(port: port, tokenFile: tokenFile, allowsLegacyControl: false) else {
                throw error
            }
            swap(&fd, &retry.fd)
            swap(&nextID, &retry.nextID)
            swap(&pending, &retry.pending)
            swap(&desynchronized, &retry.desynchronized)
            return try call(name, guarded)
        }
    }

    func requireIdleActions() throws {
        let actions = try command("actions.list")
        guard actions["recording"] is NSNull else {
            throw BridgeFailure("Stop recording the PhotoCraft Action before running the filter.")
        }
    }

    func activateOriginal(_ original: PhotoCraftTab, layerID: UInt64?, lastResult: UInt64?,
                          allowsEditable: Bool = false, requiresFilterSource: Bool = true,
                          requiresOriginalVersion: Bool = false) throws -> PhotoCraftSnapshot {
        let current = try snapshot()
        guard !current.hasDialog else {
            throw BridgeFailure("A PhotoCraft dialog interrupted Apply. Close it and run the filter again.")
        }
        let candidates = current.tabs.filter { $0.identifiesSameDocument(as: original) }
        guard candidates.count == 1, let target = candidates.first else {
            throw BridgeFailure("PhotoCraft could not verify the original document. Open the filter again to use the current layer.")
        }
        // Refuse a stale result before switching away from the tab the user is viewing.
        guard !requiresOriginalVersion || target.identifiesOriginalVersion(as: original) else {
            throw BridgeFailure("The document changed in PhotoCraft. Reopen the panel to use the current version.")
        }
        let confirmed = if current.active == target { current } else {
            try state(after: guardedCommand("document.activate", ["document": target.index],
                                            documents: [target], active: current.active))
        }
        guard let active = confirmed.active, active.index == target.index, !confirmed.hasDialog,
              active.identifiesSameDocument(as: original) else {
            throw BridgeFailure("The original PhotoCraft document is no longer available. Run the filter again.")
        }
        if requiresFilterSource {
            _ = try confirmed.validateSource(layerID: layerID, lastResult: lastResult, allowsEditable: allowsEditable)
        }
        return confirmed
    }

    /// Opens a file from PluginCraft's private folder as a temporary document.
    func openScratch(_ file: URL, documents: [PhotoCraftTab] = [], active: PhotoCraftTab, layer: UInt64?) throws -> [String: Any] {
        do {
            return try guardedCall("app.open", ["path": file.path], documents: documents, active: active, layer: layer)
        } catch {
            closeUnconfirmedScratch(path: file.path)
            throw error
        }
    }

    /// Closes a temporary document only while it is exactly as PluginCraft last left it. After a
    /// lost reply, cleanup uses a new connection and also accepts the one edit that was in flight.
    func closeScratch(_ scratch: PhotoCraftTab?) {
        guard let scratch, let control = cleanupConnection() else { return }
        let edited = uncertainEdit.flatMap { $0.openStamp == scratch.openStamp && desynchronized ? $0 : nil }
        control.closeOwned { tab in
            if tab.identifiesOriginalVersion(as: scratch) && tab.revision == scratch.revision && tab.dirty == scratch.dirty {
                return true
            }
            guard let edited, let stamp = edited.openStamp else { return false }
            return tab.openStamp == stamp && tab.name == edited.name && tab.path == edited.path && tab.revision == edited.revision + 1
        }
    }

    /// Closes a temporary document whose creating command's reply was lost. Only PluginCraft's
    /// own command can create a tab with this unique name or a path in its private folder, and
    /// PhotoCraft's first revision means nothing has edited it since it opened.
    func closeUnconfirmedScratch(named name: String? = nil, path: String? = nil) {
        guard desynchronized, name != nil || path != nil, let control = cleanupConnection() else { return }
        let resolved = path.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        control.closeOwned { tab in
            guard tab.revision == 1 else { return false }
            if let name, tab.name == name, tab.path == nil { return true }
            return resolved != nil && tab.path.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == resolved
        }
    }

    /// The temporary document as PluginCraft's own save of it left it. Before writing the file,
    /// PhotoCraft 0.24.5 stores the document's Layer Mask Display Options in it: a new content
    /// version that is not a history step, so its revision and unsaved state stay. The tab must
    /// still be the same open document with the same name, location, size, revision and unsaved
    /// state; anything else is not this save's result, and the caller keeps its earlier tab.
    func savedScratch(_ scratch: PhotoCraftTab) -> PhotoCraftTab? {
        guard let stamp = scratch.openStamp, let control = cleanupConnection(),
              let current = try? control.snapshot() else { return nil }
        let matches = current.tabs.filter {
            $0.openStamp == stamp && $0.matchesLocation(of: scratch) && $0.revision == scratch.revision && $0.dirty == scratch.dirty
        }
        return matches.count == 1 ? matches.first : nil
    }

    private func cleanupConnection() -> PhotoCraftControl? {
        guard desynchronized else { return self }
        return try? PhotoCraftControl(port: port, tokenFile: tokenFile, allowsLegacyControl: allowsLegacyControl)
    }

    private func closeOwned(where owned: (PhotoCraftTab) -> Bool) {
        guard let current = try? snapshot(), !current.hasDialog else { return }
        let matches = current.tabs.filter(owned)
        guard matches.count == 1, let tab = matches.first else { return }
        _ = try? guardedCommand("file.close", ["document": tab.index, "save": tab.dirty ? "discard" : "ask"],
                                documents: [tab])
    }

    func cropScratch(_ scratch: PhotoCraftTab, layer: UInt64?, to region: FilterRegion) throws -> PhotoCraftTab {
        try editScratch(scratch, layer: layer, "image.crop",
                        ["x": region.x, "y": region.y, "width": region.size[0], "height": region.size[1],
                         "deleteCroppedPixels": false], newSize: region.size).requireActive()
    }

    func resizeScratch(_ scratch: PhotoCraftTab, layer: UInt64?, to size: [Int]) throws -> PhotoCraftTab {
        try editScratch(scratch, layer: layer, "image.imageSize",
                        ["width": size[0], "height": size[1], "resample": "bicubic"], newSize: size).requireActive()
    }

    func editScratch(_ scratch: PhotoCraftTab, layer: UInt64?, _ method: String,
                     _ args: [String: Any] = [:], newSize: [Int]? = nil,
                     replacesLayer: Bool = false) throws -> PhotoCraftSnapshot {
        uncertainEdit = scratch
        let reply = try guardedCommand(method, args, active: scratch, layer: layer)
        uncertainEdit = nil
        let response = try state(after: reply)
        guard let updated = response.active, updated.index == scratch.index, updated.name == scratch.name,
              updated.path == scratch.path, updated.openStamp == scratch.openStamp,
              updated.size == (newSize ?? scratch.size), updated.revision == scratch.revision + 1,
              (replacesLayer || layer == nil || response.activeLayer == layer), !response.hasDialog else {
            throw BridgeFailure("The temporary filter document changed during the handoff.")
        }
        return response
    }

    func copyLayer(_ id: UInt64, from source: PhotoCraftTab, to destination: PhotoCraftTab, name: String,
                   offset: [Int]? = nil, hiding: [UInt64] = [], replacing: UInt64? = nil,
                   sourceSelection: UInt64? = nil, guardedDocuments: [PhotoCraftTab] = [], commitID: UUID? = nil) throws -> (UInt64, PhotoCraftSnapshot) {
        let (copied, state) = try copyLayers([id], from: source, to: destination, name: name,
                                             offset: offset, hiding: hiding, replacing: replacing,
                                             sourceSelection: sourceSelection, guardedDocuments: guardedDocuments, commitID: commitID)
        guard let result = copied.first else { throw BridgeFailure("PhotoCraft did not copy the filter layer.") }
        return (result, state)
    }

    func copyLayers(_ ids: [UInt64], from source: PhotoCraftTab, to destination: PhotoCraftTab, name: String? = nil,
                    offset: [Int]? = nil, hiding: [UInt64] = [], replacing: UInt64? = nil, releasing: UInt64? = nil,
                    sourceSelection: UInt64? = nil, guardedDocuments: [PhotoCraftTab] = [], commitID: UUID? = nil) throws -> ([UInt64], PhotoCraftSnapshot) {
        var params: [String: Any] = [
            "source": source.index, "document": destination.index, "layers": ids,
        ]
        params["name"] = name
        params["offset"] = offset
        if supportsGuards == nil { _ = try snapshot() }
        if supportsGuards == true && !hiding.isEmpty { params["pluginCraftHideLayers"] = hiding }
        if let replacing {
            guard supportsGuards == true else { throw BridgeFailure("Updating a plug-in result requires the matching PhotoCraft patch.") }
            params["pluginCraftReplaceLayer"] = replacing
        }
        if let releasing {
            guard supportsGuards == true else { throw BridgeFailure("Releasing Smart Object layers requires the matching PhotoCraft patch.") }
            params["pluginCraftReleaseLayer"] = releasing
        }
        let copied = try guardedCommand("layer.copyToDocument", params, documents: [destination] + guardedDocuments, active: source,
                                        layer: sourceSelection ?? ids.first, commitID: commitID)
        guard let layers = copied["layers"] as? [UInt64], layers.count == ids.count, let result = layers.last else {
            throw BridgeFailure("PhotoCraft could not verify the copied filter layers.")
        }
        var current = try state(after: copied)
        if supportsGuards == false {
            for id in hiding where current.topLevelLayers.contains(where: { $0["id"] as? UInt64 == id && $0["visible"] as? Bool == true }) {
                let active = try current.requireActive()
                guard active.index == destination.index, active.matchesLocation(of: destination),
                      current.activeLayer == result else {
                    throw BridgeFailure("PhotoCraft could not verify the destination for the copied filter layer.")
                }
                let response = try guardedCommand("layer.setProps", ["layer": id, "visible": false],
                                                  active: active, layer: result)
                current = try state(after: response)
            }
        }
        return (layers, current)
    }
}
