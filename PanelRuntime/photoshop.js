(function () {
    'use strict';

    const job = globalThis.pluginCraftJob;
    // PanelRuntime/color-picker.js loads before this file; absent, showColorPicker stays unsupported.
    const colorPicker = globalThis.pluginCraftColorPicker;
    const { width, height } = job;
    const colorProfile = 'sRGB IEC61966-2.1';
    const documentID = 1;
    const capturedSourceID = 2;
    let sourceID = capturedSourceID;
    const canvas = rectangle(0, 0, width, height);
    const images = new WeakMap();
    const handles = new Map();
    const constants = Object.freeze({
        ElementPlacement: Object.freeze({ PLACEBEFORE: 'placeBefore', PLACEAFTER: 'placeAfter' }),
        BlendMode: Object.freeze({ NORMAL: 'normal', MULTIPLY: 'multiply', LINEARDODGE: 'linearDodge',
            COLORDODGE: 'colorDodge', SATURATION: 'saturation', SCREEN: 'screen' }),
        LayerKind: Object.freeze({ PIXEL: 'pixel', GROUP: 'group', SOLIDCOLOR: 'solidColor', SMARTOBJECT: 'smartObject' }),
        DocumentMode: Object.freeze({ RGB: 'RGBColorMode' }),
        SaveOptions: Object.freeze({ SAVECHANGES: 'saveChanges', DONOTSAVECHANGES: 'doNotSaveChanges' }),
        BitsPerChannelType: Object.freeze({ EIGHT: 8 })
    });

    let nextLayerID = sourceID + 1;
    let nextDocumentID = documentID + 1;
    let nextHistoryID = 2;
    let roots = [sourceID];
    let selection = [sourceID];
    let pixelSelection = null;
    let sourcePromise;
    let transaction;
    let committed = false;
    // Every top-level operation owns its workspace requests; the host ignores a request from an
    // operation that already ended (a stale completion or an old abort).
    let nextOwner = 1;
    // Only cancellations created by this runtime change the host's failure presentation.
    const operationCancellations = new WeakMap();
    // Independent operations run one at a time in call order: each call reserves its turn when
    // it is made (see `executeAsModal`).
    let turns = Promise.resolve();
    let waitingOperations = 0;
    // Leave room for a short burst of preset changes without retaining an unbounded queue of
    // callbacks and their captured settings while the current Apply finishes.
    const maxWaitingOperations = 32;
    const idleWaiters = [];
    // A call made while the running operation waits on PhotoCraft is another Apply, unless that
    // operation then stays idle this long (its own code awaiting the call): it joins it then.
    const nestedCallGraceMs = 250;
    let resolvePackageFileToken;
    if (job.nativeActions) {
        globalThis.pluginCraftBindPackageFileTokens = resolver => { resolvePackageFileToken = resolver; };
    }
    let history = { id: 1, name: 'Open' };
    const capturedLayer = newLayer(job.layerName || 'Active layer', 'pixel');
    let committedSource = capturedLayer;
    let records = new Map([[sourceID, {...capturedLayer, children: []}]]);

    const notificationListeners = new Map();
    const pendingSelectionListeners = new Set();
    let selectionNoticeScheduled = false;
    function notifyEditableSelection(listener) {
        const events = notificationListeners.get(listener);
        if (!events?.has('select') && !events?.has('all')) return;
        pendingSelectionListeners.add(listener);
        flushEditableSelection();
    }

    function flushEditableSelection() {
        if (!pendingSelectionListeners.size || selectionNoticeScheduled) return;
        selectionNoticeScheduled = true;
        // Reservations precede the asynchronous nested/independent classification. Waiting on
        // their last turn covers that interval too; waitingOperations alone does not yet count it.
        const after = turns;
        after.then(() => {
            selectionNoticeScheduled = false;
            // A callback can reserve another turn before this microtask runs. Never let an older
            // successful result's selection event replace UI settings that turn has not used yet.
            if (transaction || waitingOperations !== 0 || turns !== after) {
                if (turns !== after) flushEditableSelection();
                return;
            }
            const listeners = [...pendingSelectionListeners];
            pendingSelectionListeners.clear();
            if (!records.has(sourceID)) return;
            for (const [index, listener] of listeners.entries()) {
                // A preceding listener may itself start an Apply. Unserved listeners follow
                // that turn rather than seeing metadata which it is about to replace.
                if (transaction || waitingOperations !== 0 || turns !== after) {
                    for (const pending of listeners.slice(index)) pendingSelectionListeners.add(pending);
                    flushEditableSelection();
                    return;
                }
                const events = notificationListeners.get(listener);
                if (!events?.has('select') && !events?.has('all')) continue;
                const descriptor = {_obj: 'select', _target: [{_ref: 'layer', _id: sourceID}], layerID: [sourceID]};
                try { Promise.resolve(listener('select', descriptor)).catch(() => {}); }
                catch (_) { /* One listener must not prevent delivery to the remaining listeners. */ }
            }
        });
    }
    let editableLayer = job.editableLayer;
    let editorDestination;
    function setSource(id, layer, destinationKey) {
        sourceID = id;
        committedSource = layer;
        editorDestination = typeof destinationKey === 'string' && destinationKey.length ? {id, key: destinationKey} : null;
        records = new Map([[id, {...layer, children: []}]]);
        roots = [id];
        selection = [id];
    }

    function isRootSmartObject(layer) {
        return layer?.kind === 'smartObject' && layer.parent === null;
    }

    function setEditableLayer(metadata, doc, destinationKey) {
        editableLayer = metadata;
        // Finish retains the active top-level Smart Object and begins the next worker on
        // that exact result index. Carry its public identity across that handoff only.
        const id = doc?.activeLayerID;
        const result = doc?.layers.get(id);
        const retained = doc?.id === documentID && isRootSmartObject(result);
        if (retained && doc.handles.has(id)) handles.set(id, doc.handles.get(id));
        const layer = retained ? result : committedSource;
        const actionProperties = {...layer.actionProperties};
        if (metadata.generatorSettings == null) delete actionProperties.generatorSettings;
        else actionProperties.generatorSettings = metadata.generatorSettings;
        setSource(retained ? id : sourceID, {...newLayer(metadata.name, 'smartObject'), ...layer,
            kind: 'smartObject', name: metadata.name, actionProperties}, destinationKey ?? (retained ? metadata.editorDestinationKey : null));
        if (retained) {
            // The native appearance belongs to the delivered result. Unqualified virtual
            // pixel reads still composite the original capture with its own appearance.
            records.get(id).captureAppearance = {visible: capturedLayer.visible, opacity: capturedLayer.opacity,
                blendMode: capturedLayer.blendMode};
        }
    }
    if (editableLayer) setEditableLayer(editableLayer, undefined, job.editorDestinationKey);

    // Undo and Redo in the editor can return the document to an earlier delivered result. The
    // host adopts only a version it delivered itself and re-exports that effect; the panel then
    // shows its settings and its own appearance, and the next Apply edits it. Each check runs in
    // the operation order. Returns the host's state, or 'failed' when nothing could be learned.
    async function synchronizeEditorHistory() {
        if (!job.editorHistorySync || committed) return 'unchanged';
        let reply;
        try { reply = await job.request('editorHistorySync', {}); }
        catch (_) { return 'failed'; /* The next Apply reports a document it cannot use. */ }
        if (committed) return 'unchanged';
        if (reply?.state === 'restored' && typeof reply.editableLayer?.name === 'string' &&
            typeof reply.editorDestinationKey === 'string') {
            // The worker's state is the restored root as the next Apply will open it: its
            // visibility, opacity, blending, bounds and mask, not the undone result's.
            let restored = null;
            try {
                const workspace = { documents: new Map(), documentAliases: new Map(), activeID: null };
                const doc = captureWorkspaceState(workspace, reply.editableLayerState);
                if (isRootSmartObject(doc.layers.get(doc.activeLayerID))) restored = doc;
            } catch (_) { /* Handled below. */ }
            if (!restored) {
                // The host already moved to the restored effect. Never bind references made
                // against the undone one, and never describe the effect with the wrong root.
                editorDestination = null;
                return 'failed';
            }
            setEditableLayer(reply.editableLayer, restored, reply.editorDestinationKey);
        } else if (reply?.state === 'reset') {
            editableLayer = null;
            setSource(capturedSourceID, capturedLayer);
        } else {
            return typeof reply?.state === 'string' ? reply.state : 'failed';
        }
        pixelSelection = null;
        for (const listener of notificationListeners.keys()) notifyEditableSelection(listener);
        return reply.state;
    }

    // Editor menu commands and the pointer entering the panel ask for a check. While a check or
    // an operation runs, a menu command's check is remembered once and runs after it, so an Undo
    // or Redo made meanwhile is never left behind; the throttled pointer and focus hints are
    // dropped then. A busy host is asked again a few times, not polled.
    const historySyncInterval = 250;
    const maxBusyHistorySyncs = 4;
    let idleHistorySync = null;
    let historySyncPending = false;
    let busyHistorySyncs = 0;
    let lastHistorySync = -Infinity;
    function requestIdleHistorySync(force) {
        if (!job.editorHistorySync || committed) return;
        if (idleHistorySync || transaction || waitingOperations !== 0) {
            if (force) historySyncPending = true;
            return;
        }
        if (!force && Date.now() - lastHistorySync < historySyncInterval) return;
        historySyncPending = false;
        lastHistorySync = Date.now();
        const previous = turns;
        let release;
        turns = new Promise(resolve => { release = resolve; });
        idleHistorySync = (async () => {
            let outcome = 'failed';
            try {
                await previous;
                while (transaction) await whenIdle();
                outcome = await synchronizeEditorHistory();
            } finally {
                idleHistorySync = null;
                release();
            }
            if (outcome === 'busy' && busyHistorySyncs < maxBusyHistorySyncs) {
                busyHistorySyncs++;
                setTimeout(() => requestIdleHistorySync(true), historySyncInterval);
            } else if (outcome !== 'busy') {
                busyHistorySyncs = 0;
            }
            if (historySyncPending) requestIdleHistorySync(true);
        })();
    }
    if (job.editorHistorySync) {
        // PhotoCraft runs a menu command on its next frame; check soon, and once more later.
        globalThis.pluginCraftEditorHistoryChanged = () => {
            for (const delay of [150, 700]) setTimeout(() => requestIdleHistorySync(true), delay);
        };
        globalThis.addEventListener?.('focus', () => requestIdleHistorySync(false));
        globalThis.addEventListener?.('pointerover', event => {
            if (event.relatedTarget == null) requestIdleHistorySync(false);
        }, true);
    }

    function rectangle(left, top, right, bottom) {
        return { left, top, right, bottom, width: right - left, height: bottom - top };
    }

    function requestedRectangle(area = canvas) {
        const left = Math.max(0, Math.round(area.left));
        const top = Math.max(0, Math.round(area.top));
        const right = Math.min(width, Math.round(area.right ?? area.left + area.width));
        const bottom = Math.min(height, Math.round(area.bottom ?? area.top + area.height));
        if (!(right > left && bottom > top)) throw new Error('The requested pixels are outside the canvas.');
        return rectangle(left, top, right, bottom);
    }

    function newLayer(name, kind) {
        return { name, kind, visible: true, opacity: 100, blendMode: 'normal', parent: null,
            children: [], bounds: canvas, pixels: null, mask: null, preview: false };
    }

    function domBounds(bounds) {
        const result = { ...bounds };
        // UXP also exposes underscore-prefixed coordinates on Bounds objects.
        for (const key of ['left', 'top', 'right', 'bottom', 'width', 'height']) {
            Object.defineProperty(result, '_' + key, { value: bounds[key] });
        }
        return result;
    }

    function state(id) {
        const layer = (committedReadState()?.records ?? records).get(id);
        if (!layer) throw new Error('The requested layer is unavailable.');
        return layer;
    }

    function children(parent) {
        return parent == null ? roots : state(parent).children;
    }

    function detach(id) {
        const siblings = children(state(id).parent);
        const index = siblings.indexOf(id);
        if (index !== -1) siblings.splice(index, 1);
    }

    function removeLayer(id) {
        const layer = state(id);
        for (const child of layer.children.slice()) removeLayer(child);
        detach(id);
        records.delete(id);
        if (!transaction && id !== capturedSourceID) handles.delete(id);
        selection = selection.filter(selected => selected !== id);
        if (!selection.length && roots.length) selection = [roots[0]];
    }

    function moveLayer(id, targetID, placement) {
        if (id === targetID) return;
        const parent = state(targetID).parent;
        for (let ancestor = parent; ancestor != null; ancestor = state(ancestor).parent) {
            if (ancestor === id) throw new Error('A layer cannot contain itself.');
        }
        detach(id);
        const siblings = children(parent);
        const offset = placement === constants.ElementPlacement.PLACEAFTER ? 1 : 0;
        siblings.splice(siblings.indexOf(targetID) + offset, 0, id);
        state(id).parent = parent;
    }

    function layerHandle(id, docID = documentID) {
        const doc = nativeDocument(docID);
        const cache = docID === documentID && (!doc || id === sourceID) ? handles : doc?.handles;
        if (!cache) throw new Error('The requested layer is unavailable.');
        if (cache.has(id)) return cache.get(id);
        const read = () => {
            const native = nativeDocument(docID);
            if (!native && docID === documentID) return state(id);
            const layer = native?.layers.get(workspaceLayerID(native, id));
            if (!layer) throw new Error('The requested layer is unavailable.');
            return layer;
        };
        const edit = (property, value, actionValue) => {
            const record = read();
            if (transaction) requireModal();
            if (nativeDocument(docID)) {
                void nativeDocumentAction({ _obj: 'set', _target: [{ _ref: 'layer', _id: id }],
                    to: { _obj: 'layer', [property]: actionValue }
                }, docID).catch(() => {});
            } else if (record.captureAppearance && Object.hasOwn(record.captureAppearance, property)) {
                record.captureAppearance = {...record.captureAppearance, [property]: value};
            }
            record[property] = value;
        };
        const layer = {
            id, _id: id,
            get name() { return read().name; }, set name(value) { edit('name', String(value), String(value)); },
            get visible() { return read().visible; }, set visible(value) { edit('visible', Boolean(value), Boolean(value)); },
            get opacity() { return read().opacity; }, set opacity(value) {
                if (!Number.isFinite(value)) throw new Error('Invalid layer opacity.');
                const opacity = Math.max(0, Math.min(100, value));
                edit('opacity', opacity, { _unit: 'percentUnit', _value: opacity });
            },
            get blendMode() { return read().blendMode; }, set blendMode(value) {
                if (!Object.values(constants.BlendMode).includes(value)) throw new Error('Unsupported blend mode.');
                edit('blendMode', value, { _enum: 'blendMode', _value: value });
            },
            get kind() { return read().kind; },
            get isBackgroundLayer() { return read().background ?? false; },
            get bounds() { return domBounds(read().bounds); },
            get boundsNoEffects() { return this.bounds; },
            get layers() {
                const layer = read();
                return layer.kind === 'group' ? layer.children.map(child => layerHandle(child, docID)) : undefined;
            },
            get parent() { const parent = read().parent; return parent == null ? null : layerHandle(parent, docID); },
            async delete() {
                read();
                if (transaction) requireModal();
                if (nativeDocument(docID)) {
                    await nativeDocumentAction({ _obj: 'delete', _target: [{ _ref: 'layer', _id: id }] }, docID);
                } else {
                    removeLayer(id);
                }
            },
            async move(target, placement) {
                read();
                if (transaction) requireModal();
                if (nativeDocument(docID)) throw new Error('Use a Photoshop move action in the native workspace.');
                moveLayer(id, target.id, placement);
            }
        };
        cache.set(id, Object.freeze(layer));
        return layer;
    }

    function createLayer(name, kind) {
        const id = nextLayerID++;
        const layer = newLayer(name, kind);
        layer.preview = Boolean(transaction?.preview);
        records.set(id, layer);
        roots.unshift(id);
        selection = [id];
        return layerHandle(id);
    }

    function documentHandle(id) {
        if (id === documentID && document) return document;
        const doc = nativeDocument(id);
        if (doc?.handle) return doc.handle;
        const getNative = () => {
            const current = nativeDocument(id);
            if (!current && id !== documentID) throw new Error('The native document has closed.');
            return current;
        };
        const handle = Object.freeze({
            id, _id: id,
            get width() { return getNative()?.width ?? width; },
            get height() { return getNative()?.height ?? height; },
            get resolution() { return getNative()?.resolution ?? job.dpi ?? 72; },
            get name() { return getNative()?.name ?? job.documentName ?? 'Active document'; },
            get bitsPerChannel() { return getNative()?.depth ?? constants.BitsPerChannelType.EIGHT; },
            get mode() { getNative(); return constants.DocumentMode.RGB; },
            get colorProfileName() { return getNative()?.profile ?? colorProfile; },
            get layers() { return (getNative()?.roots ?? committedReadState()?.roots ?? roots).map(layer => layerHandle(layer, id)); },
            get activeLayers() { return (getNative()?.selection ?? committedReadState()?.selection ?? selection).map(layer => layerHandle(layer, id)); },
            set activeLayers(layers) {
                const current = getNative();
                if (transaction) requireModal();
                if (current) {
                    if (layers.length !== 1) throw new Error('The native workspace requires one selected layer here.');
                    if (!current.layers.has(workspaceLayerID(current, layers[0].id))) throw new Error('The requested layer is unavailable.');
                    void nativeDocumentAction({ _obj: 'select', _target: [{ _ref: 'layer', _id: layers[0].id }],
                        makeVisible: false }, id).catch(() => {});
                    return;
                }
                const requested = layers.map(layer => layer.id);
                if (requested.some(layer => !records.has(layer))) throw new Error('The requested layer is unavailable.');
                selection = requested;
            },
            get activeHistoryState() { getNative(); return committedReadState()?.history ?? history; },
            get historyStates() { getNative(); return [committedReadState()?.history ?? history]; },
            async save() {
                requireActiveNativeDocument(id);
                await nativeDocumentAction({ _obj: 'save' }, id);
            },
            async close(saveOptions) {
                requireActiveNativeDocument(id);
                if (![undefined, constants.SaveOptions.SAVECHANGES, constants.SaveOptions.DONOTSAVECHANGES].includes(saveOptions)) {
                    throw new Error('Choose whether to save changes before closing Smart Object contents.');
                }
                const descriptor = { _obj: 'close' };
                if (saveOptions === constants.SaveOptions.SAVECHANGES) descriptor.saving = actionEnum('yesNo', 'yes');
                await nativeDocumentAction(descriptor, id);
            },
            async createPixelLayer(options = {}) {
                getNative();
                if (transaction) requireModal();
                if (getNative()) {
                    await nativeDocumentAction({ _obj: 'make', _target: [{ _ref: 'layer' }],
                        using: { _obj: 'layer', name: options.name || 'Layer' } }, id);
                    return this.activeLayers[0];
                }
                return createLayer(options.name || 'Layer', 'pixel');
            },
            async createLayerGroup(options = {}) {
                getNative();
                if (transaction) requireModal();
                const members = [...new Set((options.fromLayers || []).map(layer => layer.id))];
                if (getNative()) {
                    if (members.length > 1) throw new Error('Select group members before using the native group action.');
                    if (members.length) this.activeLayers = [layerHandle(members[0], id)];
                    await nativeDocumentAction({ _obj: 'make', _target: [{ _ref: 'layerSection' }],
                        from: { _ref: 'layer', ...actionEnum('ordinal', 'targetEnum') },
                        using: { _obj: 'layerSection', name: options.name || 'Group' } }, id);
                    return this.activeLayers[0];
                }
                for (const layer of members) state(layer);
                const group = createLayer(options.name || 'Group', 'group');
                const groupState = state(group.id);
                for (const layer of members) {
                    detach(layer);
                    state(layer).parent = group.id;
                    groupState.children.push(layer);
                }
                return group;
            }
        });
        if (doc) doc.handle = handle;
        return handle;
    }

    let document;
    document = documentHandle(documentID);

    function verifyDocument(id) {
        if (id != null && id !== documentID && !nativeDocument(id) && !(Number.isInteger(id) && id < 0)) {
            throw new Error('Only the active document is available in the panel.');
        }
    }

    const nativeTriggers = new Set([
        'newPlacedLayer', 'placedLayerEditContents', 'placedLayerMakeCopy',
        'placedLayerConvertToLayers', 'placeEvent', 'open'
    ]);
    const fileActions = new Set(['placeEvent', 'open', 'placedLayerReplaceContents']);
    const nativeKinds = Object.freeze({
        Pixel: 'pixel', Group: 'group', 'Smart Object': 'smartObject',
        Fill: 'solidColor', Adjustment: 'adjustment', Type: 'text', Shape: 'shape'
    });

    function foreignModalInput() {
        if (!transaction) return false;
        const input = trustedModalInput();
        return Boolean(input && transaction && !transaction.interactive && transaction.inputEvent !== input);
    }

    function committedReadState() {
        return foreignModalInput() ? transaction.saved : null;
    }

    function readWorkspace() {
        return foreignModalInput() ? null : transaction?.workspace;
    }

    function nativeDocument(id) {
        return readWorkspace()?.documents.get(id);
    }

    function workspaceLayerID(doc, id) {
        const binding = doc?.reservedRoot;
        return binding && binding.preparedID === id ? binding.openedID : id;
    }

    function nativeBounds(raw, children, documentBounds) {
        if (Array.isArray(raw) && raw.length === 4 && raw.every(Number.isFinite)) {
            const [x, y, w, h] = raw;
            return rectangle(x, y, x + w, y + h);
        }
        if (!children.length) return documentBounds;
        return children.reduce((bounds, child) => rectangle(
            Math.min(bounds.left, child.left), Math.min(bounds.top, child.top),
            Math.max(bounds.right, child.right), Math.max(bounds.bottom, child.bottom)
        ));
    }

    function captureWorkspaceState(workspace, snapshot) {
        const { documentId: rawID, width: w, height: h, activeLayer, layers } = snapshot ?? {};
        if (!Number.isSafeInteger(rawID) || !Number.isSafeInteger(w) || !Number.isSafeInteger(h) ||
            w < 1 || h < 1 || !Array.isArray(layers)) {
            throw new Error('PhotoCraft returned invalid native workspace metadata.');
        }

        let id = workspace.documentAliases.get(rawID);
        if (id === undefined) {
            id = workspace.documentAliases.size === 0 ? documentID : nextDocumentID++;
            if (id === documentID && (w !== width || h !== height || !Number.isSafeInteger(activeLayer))) {
                throw new Error('The native workspace opened a different source document.');
            }
            workspace.documentAliases.set(rawID, id);
            workspace.documents.set(id, {id, rawID, aliases: new Map(id === documentID ? [[activeLayer, sourceID]] : []),
                handles: new Map()});
        }
        const doc = workspace.documents.get(id);
        doc.width = w;
        doc.height = h;
        doc.name = snapshot.name;
        doc.resolution = snapshot.resolution;
        doc.profile = snapshot.colorProfileName ?? colorProfile;
        doc.depth = snapshot.depth;
        doc.layers = new Map();
        doc.rawLayerIDs = new Map();
        const documentBounds = rectangle(0, 0, w, h);

        function addLayer(raw, parent, depth) {
            if (!raw || !Number.isSafeInteger(raw.id) || depth > 64 || doc.layers.size > 65_536) {
                throw new Error('PhotoCraft returned an invalid native layer tree.');
            }
            const logicalID = doc.aliases.get(raw.id) ?? nextLayerID++;
            if (doc.layers.has(logicalID)) throw new Error('A native layer ID appeared twice.');
            doc.aliases.set(raw.id, logicalID);
            doc.rawLayerIDs.set(logicalID, raw.id);
            const layer = {name: raw.name, visible: raw.visible, opacity: raw.opacity * 100,
                blendMode: raw.blend === 'Normal' ? 'normal' : raw.blend,
                kind: nativeKinds[raw.kind] ?? raw.kind, parent,
                hasUserMask: raw.hasMask === true, background: raw.background === true,
                actionProperties: raw.actionProperties};
            doc.layers.set(logicalID, layer);
            layer.children = (raw.children ?? []).map(child => addLayer(child, logicalID, depth + 1));
            layer.bounds = nativeBounds(raw.bounds, layer.children.map(child => doc.layers.get(child).bounds), documentBounds);
            return logicalID;
        }

        doc.roots = layers.map(layer => addLayer(layer, null, 0));
        // Conversion, deletion or reparenting ends the reservation even if a later
        // snapshot happens to reuse the raw ID. Keep ordinary worker aliases exact.
        if (doc.reservedRoot && !isRootSmartObject(doc.layers.get(doc.reservedRoot.openedID))) {
            delete doc.reservedRoot;
        }
        doc.activeLayerID = doc.aliases.get(activeLayer);
        doc.selection = [...new Set([activeLayer, ...(snapshot.selectedLayers ?? [])])]
            .map(rawLayer => doc.aliases.get(rawLayer)).filter(layer => doc.layers.has(layer));
        workspace.activeID = id;
        return doc;
    }

    function verifyCapturedSource(modal) {
        const source = records.get(sourceID);
        if (modal.wrote || records.size !== 1 || !source || source.name !== committedSource.name ||
            source.visible !== committedSource.visible || source.opacity !== committedSource.opacity ||
            source.blendMode !== committedSource.blendMode || pixelSelection) {
            throw new Error('Start native Photoshop actions before editing the captured image in this modal operation.');
        }
    }

    async function startWorkspace(modal) {
        if (modal.workspace) return modal.workspace;
        verifyCapturedSource(modal);
        modal.workspaceAttempted = true;
        const response = await workspaceRequest(modal, { command: 'begin' });
        const { state: snapshot, result } = response;
        const workspace = { documents: new Map(), documentAliases: new Map(), activeID: null,
            historyCheckpoints: result?.historyCheckpoints === true && response.historyCheckpoints === true };
        const doc = captureWorkspaceState(workspace, snapshot);
        const prepared = modal.reservedDestination;
        if (prepared && prepared.key === editorDestination?.key && prepared.id !== sourceID &&
            doc.id === documentID && doc.activeLayerID === sourceID && isRootSmartObject(doc.layers.get(sourceID))) {
            doc.reservedRoot = {preparedID: prepared.id, openedID: sourceID};
        }
        modal.workspace = workspace;
        // Scopes opened before the first native action all share this unchanged native input.
        // Install their checkpoints before any queued action can mutate it. A scope whose own
        // boundary task is already queued belongs after the earlier tasks, so it is skipped here.
        for (const suspension of modal.suspensions) {
            if (!suspension.nativePending) await checkpointHistory(modal, suspension);
        }
        return workspace;
    }

    function copyWorkspace(workspace) {
        if (!workspace) return null;
        return {...workspace, documentAliases: new Map(workspace.documentAliases),
            documents: new Map(Array.from(workspace.documents, ([id, doc]) => [id, {...doc,
                aliases: new Map(doc.aliases), rawLayerIDs: new Map(doc.rawLayerIDs), handles: new Map(doc.handles),
                roots: doc.roots.slice(), selection: doc.selection.slice(),
                reservedRoot: doc.reservedRoot && {...doc.reservedRoot},
                layers: new Map(Array.from(doc.layers, ([layerID, layer]) => [layerID, {...layer,
                    children: layer.children.slice(), bounds: {...layer.bounds},
                    actionProperties: layer.actionProperties == null ? layer.actionProperties : JSON.parse(JSON.stringify(layer.actionProperties))
                }]))
            }]))};
    }

    async function checkpointHistory(modal, suspension) {
        if (suspension.nativeCheckpoint || !modal.workspace?.historyCheckpoints) return;
        await workspaceRequest(modal, {command: 'checkpoint', checkpointID: suspension.id});
        suspension.workspace = copyWorkspace(modal.workspace);
        suspension.nativeCheckpoint = true;
    }

    function workspaceRequest(modal, params) {
        return job.request('actionWorkspace', { ...params, transaction: modal.owner });
    }

    function workspaceTask(work) {
        requireModal();
        const modal = transaction;
        if (modal.finishing) return Promise.reject(new Error('The native Photoshop operation is finishing.'));
        modal.tasks++;
        modal.busy++;
        const next = modal.workspaceQueue.then(() => {
            if (modal.workspaceFailure) throw modal.workspaceFailure;
            return work(modal);
        });
        modal.workspaceQueue = next.then(() => {}, error => { modal.workspaceFailure ??= error; })
            .finally(() => { modal.busy--; });
        return next;
    }

    function referenceDocument(target, fallback) {
        const documentRef = Array.isArray(target) && target.find(ref => ref?._ref === 'document');
        if (!Number.isSafeInteger(documentRef?._id)) return fallback;
        const doc = nativeDocument(documentRef._id);
        if (!doc) throw new Error('The referenced native document is unavailable.');
        return doc;
    }

    function setsGeneratorSettings(descriptor) {
        if (descriptor._obj !== 'set' || !Array.isArray(descriptor._target) || descriptor._target.length !== 2 ||
            !descriptor.to || typeof descriptor.to !== 'object' || Array.isArray(descriptor.to)) return false;
        const [property, layer] = descriptor._target;
        if (property?._property !== 'generatorSettings' || layer?._ref !== 'layer') return false;
        if (Object.keys(property).length !== (property._ref === 'property' ? 2 : 1)) return false;
        const fields = Object.keys(layer).length;
        return (fields === 2 && (Number.isSafeInteger(layer._id) || typeof layer._name === 'string')) ||
            (fields === 3 && activeReference(layer));
    }

    function descriptorForWorkspace(descriptor, fallback) {
        let assetPath;
        let assetFile;
        const opaqueSettings = setsGeneratorSettings(descriptor);
        function translate(value, doc, depth) {
            if (depth > 64) throw new Error('The Photoshop descriptor is nested too deeply.');
            if (Array.isArray(value)) {
                const arrayDoc = referenceDocument(value, doc);
                return value.map(member => translate(member, arrayDoc, depth + 1));
            }
            if (!value || typeof value !== 'object') return value;
            const entries = [];
            for (const [key, child] of Object.entries(value)) {
                if (value === descriptor && key === 'to' && opaqueSettings) {
                    // The worker stores this plug-in JSON verbatim. A remembered ID or
                    // path is data here, while the layer in _target remains an action reference.
                    entries.push([key, child]);
                } else if (key === '_path') {
                    if (assetPath || assetFile || !fileActions.has(descriptor._obj)) {
                        throw new Error('The native operation does not accept this file reference.');
                    }
                    const asset = resolvePackageFileToken?.(child);
                    if (typeof asset === 'string') assetPath = asset;
                    else if (asset && descriptor._obj === 'placeEvent') assetFile = asset;
                    else throw new Error('Use a session token for a file this Photoshop operation can open.');
                    entries.push([key, '']);
                } else if (key === '_id' && Number.isSafeInteger(child) && value._ref === 'layer') {
                    const raw = doc.rawLayerIDs.get(workspaceLayerID(doc, child));
                    if (raw === undefined) throw new Error('The referenced native layer is unavailable.');
                    entries.push([key, raw]);
                } else if (key === '_id' && Number.isSafeInteger(child) && value._ref === 'document') {
                    const target = nativeDocument(child);
                    if (!target) throw new Error('The referenced native document is unavailable.');
                    entries.push([key, target.rawID]);
                } else {
                    entries.push([key, translate(child, doc, depth + 1)]);
                }
            }
            return Object.fromEntries(entries);
        }
        const nativeDescriptor = translate(descriptor, referenceDocument(descriptor._target, fallback), 0);
        return {descriptor: nativeDescriptor, ...(assetPath ? {assetPath} : {}), ...(assetFile ? {assetFile} : {})};
    }

    function workspaceResult(result, workspace, action, target, next) {
        if (!result || typeof result !== 'object' || Array.isArray(result)) return result ?? {};
        const projected = { ...result };
        const doc = action === 'get' ? target : next;
        function publicLayerID(raw, owner = doc) {
            const id = owner.aliases.get(raw);
            if (id === undefined) throw new Error('The native response referenced an unknown layer.');
            return id;
        }
        if (Number.isSafeInteger(result.documentID)) projected.documentID = workspace.documentAliases.get(result.documentID) ?? result.documentID;
        if (Number.isSafeInteger(result.layerID)) projected.layerID = publicLayerID(result.layerID);
        if (Number.isSafeInteger(result.layer)) {
            projected.layer = publicLayerID(result.layer);
            if (action === 'newPlacedLayer') projected.layerID = projected.layer;
        }
        if (action === 'placedLayerEditContents' && Number.isSafeInteger(result.parentLayer)) {
            projected.parentLayer = publicLayerID(result.parentLayer, target);
        }
        if (action === 'select' && Array.isArray(result.selected)) {
            projected.selected = result.selected.map(raw => publicLayerID(raw));
        }
        if ((action === 'copyToLayer' || action === 'rasterizeLayer') && Array.isArray(result.layers)) {
            projected.layers = result.layers.map(raw => publicLayerID(raw));
        }
        if (action === 'make' && typeof result.copy === 'boolean' &&
            Number.isSafeInteger(result.layer) && Number.isSafeInteger(result.to)) {
            projected.to = publicLayerID(result.to);
        }
        if (Array.isArray(result.targetLayersIDs)) {
            projected.targetLayersIDs = result.targetLayersIDs.map(item => item?._ref === 'layer'
                ? { ...item, _id: publicLayerID(item._id) } : item);
        }
        return projected;
    }

    async function stepWorkspace(descriptor, workspace) {
        const active = workspace.documents.get(workspace.activeID);
        const target = referenceDocument(descriptor._target, active);
        if (descriptor._obj === 'close' && target.id === documentID) {
            throw new Error('The workspace source document must stay open for Apply.');
        }
        const params = descriptorForWorkspace(descriptor, active);
        const { state, result } = await workspaceRequest(transaction, {command: 'step', ...params});
        if (descriptor._obj !== 'get' && result?._obj !== 'error') {
            markNativeChanged(transaction);
        }
        const next = state ? captureWorkspaceState(workspace, state) : active;
        if (descriptor._obj === 'close' && result?._obj !== 'error' && next.id !== target.id) {
            workspace.documents.delete(target.id);
            workspace.documentAliases.delete(target.rawID);
        }
        return workspaceResult(result, workspace, descriptor._obj, target, next);
    }

    // showColorPicker waits for the user's choice in the host. It reads and writes no document,
    // so it is not a worker step: it never marks nativeChanged, never fails the workspace, and a
    // cancel is Adobe's -128 batchPlay element rather than an unsupported action.
    async function showColorPicker(descriptor) {
        const modal = transaction;
        const result = await colorPicker.run(descriptor, { request: job.request });
        if (modal && colorPicker.isCancellation(result)) modal.colorPickerCancelled = true;
        return result;
    }

    function actionError(error, descriptor) {
        const actionName = safeActionName(descriptor?._obj);
        const message = typeof error?.message === 'string' ? error.message : 'The Photoshop action could not run.';
        return { _obj: 'error', message, actionName };
    }

    function safeActionName(value) {
        return typeof value === 'string' && /^[A-Za-z][A-Za-z0-9]{0,63}$/.test(value) ? value : null;
    }

    function runNativeBatch(descriptors, options, targetDocumentID) {
        return workspaceTask(async modal => {
            if (job.directPlacement && !modal.workspaceAttempted && descriptors.length === 1 &&
                descriptors[0]?._obj === 'placeEvent') {
                const descriptor = descriptors[0];
                const token = resolvePackageFileToken?.(descriptor.null?._path);
                if (token && typeof token === 'object') {
                    try {
                        verifyCapturedSource(modal);
                        const params = descriptorForWorkspace(descriptor, {id: documentID, rawLayerIDs: new Map()});
                        modal.workspaceAttempted = true;
                        await workspaceRequest(modal, {command: 'stagePlacement', ...params});
                        modal.placementStaged = true;
                        markNativeChanged(modal);
                        return [{}];
                    } catch (error) {
                        modal.workspaceFailure ??= error;
                        return [actionError(error, descriptor)];
                    }
                }
            }
            const workspace = modal.placementStaged ? null : await startWorkspace(modal);
            // The worker applies DOM mutations to its active document. A queued
            // contents-open/close may have changed that document since the handle was used.
            if (targetDocumentID != null && workspace?.activeID !== targetDocumentID) {
                throw new Error('The requested native document is no longer active.');
            }
            const results = [];
            for (const descriptor of descriptors) {
                let result;
                if (modal.workspaceFailure) {
                    // The workspace ended with that failure: later steps are not sent, and their
                    // results keep its cause rather than report the closed workspace.
                    results.push(actionError(modal.workspaceFailure, descriptor));
                    if (options.continueOnError !== true) break;
                    continue;
                }
                if (colorPicker?.matches(descriptor)) {
                    result = await showColorPicker(descriptor);
                    results.push(result);
                    if (result._obj === 'error' && options.continueOnError !== true) break;
                    continue;
                }
                try {
                    if (descriptor._obj === 'get') {
                        try { result = actionGet(descriptor); }
                        catch (error) {
                            if (!workspace) throw error;
                            result = await stepWorkspace(descriptor, workspace);
                        }
                    } else {
                        if (!workspace) throw new Error('Place a downloaded asset in its own Photoshop operation.');
                        result = await stepWorkspace(descriptor, workspace);
                    }
                } catch (error) { result = actionError(error, descriptor); }
                results.push(result);
                if (result._obj !== 'error') continue;
                if (descriptor?._obj !== 'get') {
                    const error = new Error(result.message || 'The native Photoshop action failed.');
                    modal.workspaceFailure ??= error;
                    // The host already reports native failures, including asset and decoder errors.
                }
                if (options.continueOnError !== true) break;
            }
            return results;
        });
    }

    function requireActiveNativeDocument(id) {
        if (transaction?.workspace?.activeID !== id) throw new Error('Select the Smart Object contents first.');
    }

    async function nativeDocumentAction(descriptor, targetDocumentID) {
        requireModal();
        if (!transaction.workspace) throw new Error('This action requires a native Photoshop workspace.');
        const [result] = await runNativeBatch([descriptor], {}, targetDocumentID);
        if (result._obj === 'error') throw new Error(result.message);
        return result;
    }

    function imageData(data, w, h, components = 4, profile = components === 1 ? 'Gray Gamma 2.2' : colorProfile) {
        const image = Object.freeze({
            width: w, height: h, components, componentSize: 8, isChunky: true,
            hasAlpha: components === 4, colorSpace: components === 1 ? 'Grayscale' : 'RGB',
            colorProfile: profile,
            pixelFormat: ['Grayscale', '', 'RGB', 'RGBA'][components - 1], type: 'image/uncompressed',
            async getData(options = {}) {
                if (options.chunky === false) throw new Error('Planar pixels are unavailable.');
                return new Uint8Array(imageBytes(image));
            },
            dispose() { images.delete(image); }
        });
        images.set(image, data);
        return image;
    }

    function imageBytes(image) {
        const bytes = images.get(image);
        if (!bytes) throw new Error('The image data is unavailable or disposed.');
        return bytes;
    }

    async function sourcePixels() {
        sourcePromise ??= Promise.resolve(job.pixels()).then(bytes => {
            if (!(bytes instanceof Uint8Array) || bytes.length !== width * height * 4) {
                throw new Error('PhotoCraft returned an invalid layer buffer.');
            }
            return { bytes, bounds: canvas, components: 4 };
        });
        return sourcePromise;
    }

    function dataArea(pixels, area, outputWidth, outputHeight) {
        const { bytes, bounds, components } = pixels;
        if (area.left === bounds.left && area.top === bounds.top && area.width === bounds.width
            && area.height === bounds.height && outputWidth === area.width && outputHeight === area.height) {
            return bytes;
        }
        const output = new Uint8Array(outputWidth * outputHeight * components);
        if (outputWidth === area.width && outputHeight === area.height) {
            const left = Math.max(area.left, bounds.left);
            const right = Math.min(area.right, bounds.right);
            if (right <= left) return output;
            for (let y = Math.max(area.top, bounds.top); y < Math.min(area.bottom, bounds.bottom); y++) {
                const start = ((y - bounds.top) * bounds.width + left - bounds.left) * components;
                output.set(bytes.subarray(start, start + (right - left) * components),
                    ((y - area.top) * outputWidth + left - area.left) * components);
            }
            return output;
        }
        for (let y = 0; y < outputHeight; y++) {
            const sourceY = area.top + Math.floor((y + 0.5) * area.height / outputHeight);
            if (sourceY < bounds.top || sourceY >= bounds.bottom) continue;
            for (let x = 0; x < outputWidth; x++) {
                const sourceX = area.left + Math.floor((x + 0.5) * area.width / outputWidth);
                if (sourceX < bounds.left || sourceX >= bounds.right) continue;
                const source = ((sourceY - bounds.top) * bounds.width + sourceX - bounds.left) * components;
                const target = (y * outputWidth + x) * components;
                for (let c = 0; c < components; c++) output[target + c] = bytes[source + c];
            }
        }
        return output;
    }

    function targetDimensions(area, requested) {
        if (!requested) return [area.width, area.height];
        const w = Math.max(1, Math.round(requested.width ?? requested.height * area.width / area.height));
        const h = Math.max(1, Math.round(requested.height ?? requested.width * area.height / area.width));
        if (!Number.isSafeInteger(w * h) || w * h > width * height) throw new Error('Unsupported preview dimensions.');
        return [w, h];
    }

    function readTile(tile, options) {
        const area = requestedRectangle(options.sourceBounds || canvas);
        const dimensions = targetDimensions(area, options.targetSize);
        return { imageData: imageData(dataArea(tile, area, ...dimensions), ...dimensions, tile.components),
            sourceBounds: area, level: 0 };
    }

    function tileFrom(image, origin) {
        const left = Math.round(origin?.left ?? 0);
        const top = Math.round(origin?.top ?? 0);
        if (!Number.isFinite(left) || !Number.isFinite(top)) throw new Error('Invalid pixel placement.');
        return { bytes: imageBytes(image), bounds: rectangle(left, top, left + image.width, top + image.height),
            components: image.components };
    }

    function colorAt(tile, x, y) {
        if (!tile) return 255;
        const area = tile.bounds;
        if (x < area.left || x >= area.right || y < area.top || y >= area.bottom) return 0;
        return tile.bytes[((y - area.top) * area.width + x - area.left) * tile.components];
    }

    function saturation(blended, red, green, blue) {
        const min = Math.min(red, green, blue);
        const spread = Math.max(red, green, blue) - min;
        const light = 0.3 * red + 0.59 * green + 0.11 * blue;
        if (!spread) return blended.fill(light);
        const sourceSaturation = Math.max(...blended) - Math.min(...blended);
        blended[0] = (red - min) * sourceSaturation / spread;
        blended[1] = (green - min) * sourceSaturation / spread;
        blended[2] = (blue - min) * sourceSaturation / spread;
        const shift = light - (0.3 * blended[0] + 0.59 * blended[1] + 0.11 * blended[2]);
        for (let i = 0; i < 3; i++) blended[i] += shift;
        const peak = Math.max(...blended);
        const low = Math.min(...blended);
        if (low < 0) for (let i = 0; i < 3; i++) blended[i] = light + (blended[i] - light) * light / (light - low);
        if (peak > 255) for (let i = 0; i < 3; i++) blended[i] = light + (blended[i] - light) * (255 - light) / (peak - light);
        return blended;
    }

    function compositeTile(output, layer, tile, empty) {
        if (!tile || !layer.opacity) return;
        const { bounds, bytes, components } = tile;
        if (empty && components === 4 && bounds.left === 0 && bounds.top === 0 && bounds.right === width
            && bounds.bottom === height && layer.opacity === 100 && layer.blendMode === 'normal' && !layer.mask) {
            output.set(bytes);
            return;
        }
        const blended = [0, 0, 0];
        for (let y = Math.max(0, bounds.top); y < Math.min(height, bounds.bottom); y++) {
            for (let x = Math.max(0, bounds.left); x < Math.min(width, bounds.right); x++) {
                const source = ((y - bounds.top) * bounds.width + x - bounds.left) * components;
                const alpha = (components === 4 ? bytes[source + 3] : 255) / 255
                    * (layer.opacity / 100) * (colorAt(layer.mask, x, y) / 255);
                if (alpha <= 0) continue;
                const offset = (y * width + x) * 4;
                if (alpha === 1 && layer.blendMode === 'normal') {
                    output[offset] = bytes[source];
                    output[offset + 1] = bytes[source + 1];
                    output[offset + 2] = bytes[source + 2];
                    output[offset + 3] = 255;
                    continue;
                }
                const priorAlpha = output[offset + 3] / 255;
                const nextAlpha = alpha + priorAlpha * (1 - alpha);
                if (layer.blendMode === 'saturation') {
                    for (let c = 0; c < 3; c++) blended[c] = bytes[source + c];
                    saturation(blended, output[offset], output[offset + 1], output[offset + 2]);
                }
                for (let c = 0; c < 3; c++) {
                    const back = output[offset + c];
                    const front = bytes[source + c];
                    let mixed = front;
                    switch (layer.blendMode) {
                    case 'multiply': mixed = front * back / 255; break;
                    case 'linearDodge': mixed = Math.min(255, front + back); break;
                    case 'colorDodge': mixed = back === 0 ? 0 : Math.min(255, back * 255 / (255 - front)); break;
                    case 'screen': mixed = 255 - (255 - front) * (255 - back) / 255; break;
                    case 'saturation': mixed = blended[c]; break;
                    }
                    output[offset + c] = Math.round((alpha * ((1 - priorAlpha) * front + priorAlpha * mixed)
                        + priorAlpha * (1 - alpha) * back) / nextAlpha);
                }
                output[offset + 3] = Math.round(nextAlpha * 255);
            }
        }
    }

    async function renderLayers(ids, includePreview) {
        const output = new Uint8Array(width * height * 4);
        let empty = true;
        for (let i = ids.length - 1; i >= 0; i--) {
            const id = ids[i];
            const record = state(id);
            const layer = record.captureAppearance ? {...record, ...record.captureAppearance} : record;
            if (!layer.visible || (!includePreview && layer.preview)) continue;
            const tile = layer.children.length
                ? { bytes: await renderLayers(layer.children, includePreview), bounds: canvas, components: 4 }
                : layer.pixels ?? (id === sourceID ? await sourcePixels() : null);
            compositeTile(output, layer, tile, empty);
            if (tile && layer.opacity) empty = false;
        }
        return output;
    }

    function requireModal() {
        if (!transaction) throw new Error('Pixel writes require executeAsModal.');
        if (foreignModalInput()) throw new Error('Start a separate modal operation before changing the document from a new input.');
        if (transaction.finishing) throw new Error('The native Photoshop operation is finishing.');
    }

    function nativeImageOptions(workspace, options) {
        if (!workspace) throw new Error('Place a downloaded asset in its own Photoshop operation.');
        const doc = options.documentID == null
            ? workspace.documents.get(workspace.activeID) : nativeDocument(options.documentID);
        if (!doc) throw new Error('The requested native document is unavailable.');
        const layerID = doc.rawLayerIDs.get(workspaceLayerID(doc, options.layerID));
        if (options.layerID != null && layerID === undefined) throw new Error('The requested native layer is unavailable.');
        return { documentID: doc.rawID, ...(layerID === undefined ? {} : { layerID }) };
    }

    function nativeGetPixels(options) {
        return workspaceTask(async modal => {
            const location = nativeImageOptions(modal.workspace, options);
            const { colorSpace, componentSize = options.bitDepth, applyAlpha, sourceBounds, targetSize } = options;
            const meta = await workspaceRequest(modal, { command: 'readPixels', options: {
                ...location, colorSpace, componentSize, applyAlpha, sourceBounds, targetSize
            }});
            const { width: w, height: h, components } = meta ?? {};
            if (!Number.isSafeInteger(w) || !Number.isSafeInteger(h) || w < 1 || h < 1 || w * h > 24_000_000 ||
                ![3, 4].includes(components)) {
                throw new Error('PhotoCraft returned invalid native pixel dimensions.');
            }
            const bytes = await job.readWorkspacePixels(w * h * components);
            if (bytes.length !== w * h * components) throw new Error('PhotoCraft returned a partial native pixel buffer.');
            const profile = typeof meta.colorProfile === 'string' ? meta.colorProfile : colorProfile;
            return { imageData: imageData(bytes, w, h, components, profile), sourceBounds: meta.sourceBounds, level: 0 };
        });
    }

    function nativePutPixels(options) {
        return workspaceTask(async modal => {
            const { imageData: input, targetBounds, replace } = options;
            const location = nativeImageOptions(modal.workspace, options);
            if (!location.layerID || ![3, 4].includes(input?.components)) {
                throw new Error('A native pixel write requires an RGB or RGBA image and destination layer.');
            }
            const outcome = await job.writeWorkspacePixels(imageBytes(input), {
                ...location, width: input.width, height: input.height, components: input.components, targetBounds, replace
            }, modal.owner);
            markNativeChanged(modal);
            if (outcome?.state) captureWorkspaceState(modal.workspace, outcome.state);
        });
    }

    function unsupportedNativeImaging(message) {
        const error = new Error(message);
        transaction.workspaceFailure ??= error;
        throw error;
    }

    const imaging = Object.freeze({
        async getPixels(options = {}) {
            if (foreignModalInput()) throw new Error('Read pixels in a separate modal operation from the new input.');
            if (transaction?.workspaceRequested) return nativeGetPixels(options);
            verifyDocument(options.documentID);
            if (options.historyStateID != null || ![undefined, 8, -1].includes(options.componentSize)) {
                throw new Error('The panel can read current 8-bit pixels only.');
            }
            if (options.colorSpace && options.colorSpace !== 'RGB') throw new Error('Only RGB pixels are available.');
            const id = options.layerID;
            if (id === sourceID && id !== capturedSourceID) {
                throw new Error('Read native pixels for this editable layer inside executeAsModal.');
            }
            const tile = id == null ? { bytes: await renderLayers(roots, true), bounds: canvas, components: 4 }
                : state(id).pixels ?? (id === capturedSourceID ? await sourcePixels() : null);
            if (!tile) throw new Error('This layer has no raster pixels.');
            return readTile(tile, options);
        },
        async createImageDataFromBuffer(bytes, options) {
            const { width: w, height: h, components } = options;
            if (!Number.isSafeInteger(w) || !Number.isSafeInteger(h) || w <= 0 || h <= 0
                || w * h > 24_000_000 || !(bytes instanceof Uint8Array) || ![1, 3, 4].includes(components)
                || options.chunky === false || w * h * components !== bytes.length) {
                throw new Error('Expected interleaved 8-bit image data.');
            }
            return imageData(new Uint8Array(bytes), w, h, components);
        },
        async putPixels(options) {
            requireModal();
            if (transaction.workspaceRequested) return nativePutPixels(options);
            verifyDocument(options.documentID);
            if (options.replace === false || ![3, 4].includes(options.imageData?.components)) {
                throw new Error('The panel can replace a pixel layer with RGB or RGBA data.');
            }
            const layer = state(options.layerID);
            layer.pixels = tileFrom(options.imageData, options.targetBounds);
            layer.bounds = layer.pixels.bounds;
            layer.preview = transaction.preview;
            transaction.wrote = true;
        },
        async getSelection(options = {}) {
            if (readWorkspace()) unsupportedNativeImaging('Native pixel masks are not available for this action.');
            verifyDocument(options.documentID);
            const view = committedReadState();
            const selected = view ? view.pixelSelection : pixelSelection;
            return selected ? readTile(selected, options) : null;
        },
        async getLayerMask(options) {
            if (readWorkspace()) unsupportedNativeImaging('Native pixel masks are not available for this action.');
            verifyDocument(options.documentID);
            const tile = state(options.layerID).mask;
            if (!tile || (options.kind && options.kind !== 'user')) throw new Error('This layer has no pixel mask.');
            return readTile(tile, options);
        },
        async putLayerMask(options) {
            requireModal();
            if (transaction.workspace) unsupportedNativeImaging('Native mask writes are not available for this action.');
            verifyDocument(options.documentID);
            if (options.replace === false || options.imageData?.components !== 1 || (options.kind && options.kind !== 'user')) {
                throw new Error('Expected replacement grayscale pixel mask data.');
            }
            const layer = state(options.layerID);
            layer.mask = tileFrom(options.imageData, options.targetBounds);
            layer.preview = transaction.preview;
            transaction.wrote = true;
        }
    });

    function selectedEditorDestination() {
        return editorDestination && selection[0] === editorDestination.id &&
            isRootSmartObject(records.get(editorDestination.id)) ? editorDestination : null;
    }

    function snapshot() {
        return { roots: roots.slice(), selection: selection.slice(), history, pixelSelection, editorDestination: selectedEditorDestination(),
            records: new Map(Array.from(records, ([id, layer]) => [id, { ...layer, children: layer.children.slice() }])) };
    }

    function markNativeChanged(modal) {
        modal.nativeChanged = true;
        modal.nativeMutationVersion++;
    }

    function restore(saved) {
        ({ roots, selection, history, records, pixelSelection } = saved);
    }

    function releasesLayerStructure(title) {
        return /(?:^|\s)(?:convert(?: to layers)?|remove(?: effect)?|consolidate)$/i.test(title || '');
    }

    // Whether a call made while `modal` runs is another, independent operation rather than one
    // made by `modal`'s own code. JavaScriptCore keeps no async context, so this watches what
    // `modal` does: a call that arrives while it waits on PhotoCraft comes from elsewhere (its
    // code is suspended on that request) unless, once the request is done, `modal` stays idle
    // for `nestedCallGraceMs`, which is what an operation awaiting this very call does.
    async function independentOf(modal) {
        await modal.workspaceQueue;
        if (transaction !== modal || modal.finishing) return true;
        const tasks = modal.tasks;
        await Promise.race([new Promise(resolve => setTimeout(resolve, nestedCallGraceMs)), whenIdle()]);
        return transaction !== modal || modal.finishing || modal.tasks !== tasks || modal.busy > 0;
    }

    function whenIdle() {
        return new Promise(resolve => idleWaiters.push(resolve));
    }

    async function runNested(fn, options) {
        const modal = transaction;
        const run = (async () => fn(modal.context, options.descriptor))();
        modal.joined.add(run);
        try { return await run; }
        catch (error) {
            modal.workspaceFailure ??= error;
            throw error;
        } finally {
            modal.joined.delete(run);
        }
    }

    const joinable = modal => modal?.context && modal.workspace && !modal.finishing;
    const modalInputTypes = new Set(['click', 'dblclick', 'auxclick', 'beforeinput', 'input', 'change',
        'keydown', 'keyup', 'pointerdown', 'pointermove', 'pointerup', 'pointercancel']);

    function trustedModalInput() {
        // DOM's legacy Window.event is current only during dispatch, and not inside shadow-tree
        // listeners. It supplies positive evidence for a new input, never general async context.
        // https://dom.spec.whatwg.org/#interface-window-extensions
        const activation = job.controlActivationOrigin?.();
        const dispatched = globalThis.window?.event;
        const event = activation ? activation.event : job.controlInputOrigin?.(dispatched) ?? dispatched;
        return event?.isTrusted === true && modalInputTypes.has(event.type) ? event : null;
    }

    const core = Object.freeze({
        // Adobe's core.isModal reports the executing modal scope, including its nested scopes;
        // reserving a future turn alone does not enter that state.
        // https://developer.adobe.com/photoshop/uxp/2022/ps-reference/media/photoshopcore/#ismodal
        get isModal() { return transaction != null; },
        async executeAsModal(fn, options = {}) {
            const inputEvent = trustedModalInput();
            options = snapshotBatchValue(options);
            const independentInput = inputEvent && transaction && !transaction.interactive && transaction.inputEvent !== inputEvent;
            // The click may have prepared an explicit ID against the last delivered effect.
            // Keep that exact destination with its own turn, including while delivery is
            // being acknowledged and foreign reads still see the previous snapshot.
            let reservedDestination;
            if (inputEvent && options.interactive !== true) {
                if (independentInput) reservedDestination = transaction.saved.editorDestination;
                else if (!transaction) reservedDestination = selectedEditorDestination();
            }
            const previous = turns;
            let release;
            turns = new Promise(resolve => { release = resolve; });
            let own = false;
            try {
                // A nested executeAsModal runs inside the operation that is running, sharing its
                // workspace, history and single result.
                if (!independentInput && joinable(transaction) && (transaction.busy === 0 || !await independentOf(transaction)) && joinable(transaction)) {
                    return await runNested(fn, options);
                }
                if (!independentInput && transaction?.context && !transaction.finishing && !transaction.workspace) {
                    // A running operation without a native workspace cannot share its state.
                    throw new Error('A panel operation is already running.');
                }
                // Another Apply (a burst of setting changes, or one made while the last result is
                // delivered) waits for the earlier ones instead of mixing its steps into theirs or
                // being dropped, so the latest settings are applied last.
                if (waitingOperations >= maxWaitingOperations) {
                    throw Object.assign(new Error('Too many Apply operations are waiting. Let the current changes finish, then try again.'), { number: 9 });
                }
                waitingOperations++;
                try { await previous; } finally { waitingOperations--; }
                while (transaction) await whenIdle();
                own = true;
                return await runOperation(fn, options, inputEvent, reservedDestination);
            } finally {
                // A call that did not run its own operation passes its turn on in order.
                if (own) release(); else previous.then(release);
            }
        }
    });

    async function runOperation(fn, options, inputEvent, reservedDestination) {
        if (committed) throw new Error('The panel has finished applying its result.');
        // This operation owns its turn, so nothing else changes the virtual document meanwhile.
        // Its check covers every earlier history notice; a busy host (the history moved during
        // the check) is asked again a few times before the Apply lets the host decide.
        if (job.editorHistorySync) {
            historySyncPending = false;
            for (let attempt = 0; attempt < 3 && await synchronizeEditorHistory() === 'busy'; attempt++);
            if (committed) throw new Error('The panel has finished applying its result.');
        }
        const saved = snapshot();
        const name = String(options.commandName || 'PluginCraft');
        const preview = /(?:^|\bcanvas )preview$/i.test(name);
        transaction = { owner: nextOwner++, inputEvent, interactive: options.interactive === true, saved, reservedDestination,
            preview, releaseLayers: releasesLayerStructure(name), wrote: false,
            suspensions: [], unsupportedAction: null, colorPickerCancelled: false,
            workspace: null, workspaceRequested: false, workspaceAttempted: false, workspaceFinished: false, nativeMutationVersion: 0,
            workspaceQueue: Promise.resolve(), workspaceFailure: null, tasks: 0, busy: 0, joined: new Set() };
        const modal = transaction;
        const reportRuntime = async (phase, error) => {
            if (!job.request) return;
            try {
                const message = typeof error?.message === 'string' ? error.message :
                    typeof error === 'string' ? error : 'The Photoshop operation could not finish.';
                await job.request('actionRuntime', {transaction: modal.owner, phase,
                    ...(phase === 'cancelled' ? {reason: operationCancellations.get(error)} : {}),
                    ...(phase === 'failed' ? {message: (message || 'The Photoshop operation could not finish.').slice(0, 480)} : {})});
            } catch (_) { /* Failure reporting must not change the operation's result. */ }
        };
        const requireHistoryOwner = () => {
            if (transaction !== modal || modal.finishing) throw new Error('The history suspension belongs to an ended operation.');
            if (foreignModalInput()) throw new Error('The history suspension belongs to another input operation.');
        };
        const captureHistoryScope = suspension => {
            Object.assign(suspension, {saved: snapshot(), wrote: modal.wrote,
                unsupportedAction: modal.unsupportedAction, nativeMutationVersion: modal.nativeMutationVersion,
                nativeChanged: modal.nativeChanged === true, preview: modal.preview, releaseLayers: modal.releaseLayers});
        };
        const hostControl = Object.freeze({
            async suspendHistory(options) {
                requireHistoryOwner();
                const id = options.documentID ?? options.historyStateInfo?.target?.find(ref => ref._ref === 'document')?._id;
                const title = options.name ?? options.historyStateInfo?.name;
                verifyDocument(id);
                if (modal.suspensions.length >= 32 || !Number.isSafeInteger(nextHistoryID)) {
                    throw new Error('The operation exceeded the supported history suspension limit.');
                }
                const nativePending = modal.workspaceRequested || modal.workspace != null;
                const suspension = {id: nextHistoryID++, nativePending, nativeCheckpoint: false};
                modal.suspensions.push(suspension);
                const capture = () => {
                    requireHistoryOwner();
                    verifyDocument(id);
                    captureHistoryScope(suspension);
                    modal.preview ||= /^(?:Filter Archive )?preview$/i.test(title || '');
                    modal.releaseLayers ||= releasesLayerStructure(title);
                };
                if (nativePending) {
                    // Queue the checkpoint at this call, before any later native action. An
                    // extra await before enqueueing would move the boundary past that action.
                    await workspaceTask(async () => {
                        capture();
                        await checkpointHistory(modal, suspension);
                        suspension.nativePending = false;
                    });
                } else {
                    // Virtual-only scopes retain their synchronous call-time boundary. If a
                    // native workspace starts later, startWorkspace installs their checkpoints.
                    capture();
                }
                return suspension.id;
            },
            async resumeHistory(id, commit = true) {
                requireHistoryOwner();
                const calledIndex = modal.suspensions.findIndex(suspension => suspension.id === id && !suspension.closing);
                if (calledIndex < 0) {
                    throw new Error('The history suspension is no longer active.');
                }
                const ending = commit ? [modal.suspensions[calledIndex]] : modal.suspensions.slice(calledIndex);
                for (const scope of ending) scope.closing = true;
                const resume = async () => {
                    requireHistoryOwner();
                    const index = modal.suspensions.findIndex(suspension => suspension.id === id);
                    if (index < 0) throw new Error('The history suspension is no longer active.');
                    const suspension = modal.suspensions[index];
                    if (!commit) {
                        if (suspension.nativeCheckpoint) {
                            const restored = await workspaceRequest(modal, {command: 'restoreCheckpoint', checkpointID: id});
                            requireHistoryOwner();
                            const workspace = copyWorkspace(suspension.workspace);
                            const expected = workspace?.documents.get(workspace.activeID);
                            if (!expected || restored?.state?.documentId !== expected.rawID ||
                                restored.state.width !== expected.width || restored.state.height !== expected.height) {
                                throw new Error('PhotoCraft restored a different native history checkpoint.');
                            }
                            // Keep IDs and pre-scope handles, discard aliases for anything created
                            // inside the scope, and refresh the restored active document metadata.
                            captureWorkspaceState(workspace, restored.state);
                            for (const [docID, doc] of workspace.documents) {
                                const live = modal.workspace.documents.get(docID);
                                if (!live || live.rawID !== doc.rawID) continue;
                                doc.handle ??= live.handle;
                                for (const [layerID, handle] of live.handles) {
                                    if (!doc.handles.has(layerID) && doc.layers.has(workspaceLayerID(doc, layerID))) {
                                        doc.handles.set(layerID, handle);
                                    }
                                }
                            }
                            modal.workspace = workspace;
                        } else if (modal.nativeMutationVersion !== suspension.nativeMutationVersion) {
                            // Older workers and direct asset placement have no reversible native
                            // checkpoint. They keep the conservative whole-operation refusal.
                            modal.workspaceFailure ??= new Error('The native Photoshop operation rolled back its history.');
                        }
                        restore(suspension.saved);
                        modal.wrote = suspension.wrote;
                        modal.unsupportedAction = suspension.unsupportedAction;
                        modal.nativeChanged = suspension.nativeChanged;
                        modal.preview = suspension.preview;
                        modal.releaseLayers = suspension.releaseLayers;
                    } else {
                        if (suspension.nativeCheckpoint) {
                            await workspaceRequest(modal, {command: 'releaseCheckpoint', checkpointID: id});
                            requireHistoryOwner();
                        }
                    }
                    // A later unawaited suspend belongs after this boundary, even if it was
                    // already reserved while this restore waited on an earlier worker step.
                    modal.suspensions = modal.suspensions.filter(scope => !ending.includes(scope));
                };
                // Register the restore/release before work issued after this call. The queue
                // also latches a checkpoint failure even if a plug-in catches its rejection.
                return modal.workspaceRequested || modal.workspace != null ? workspaceTask(resume) : resume();
            }
        });
        try {
            await reportRuntime('begin');
            // History restoration can retain the public layer ID while changing its version.
            // Reject the old prepared turn before its callback or worker can use stale settings.
            if (reservedDestination && reservedDestination.key !== editorDestination?.key) {
                const error = new Error('The referenced native layer is unavailable. PhotoCraft history changed before this Apply could run; choose the preset again.');
                operationCancellations.set(error, 'historyChanged');
                throw error;
            }
            if (editableLayer && job.nativeActions) {
                transaction.workspaceRequested = true;
                await startWorkspace(transaction);
            }
            transaction.context = Object.freeze({ hostControl, isCancelled: false, reportProgress() {} });
            const result = await fn(transaction.context, options.descriptor);
            // Calls that joined this operation finish before it does.
            while (transaction.joined.size) await Promise.allSettled([...transaction.joined]);
            transaction.finishing = true;
            await transaction.workspaceQueue;
            if (transaction.workspaceFailure) throw transaction.workspaceFailure;
            if (transaction.unsupportedAction) throw new Error(transaction.unsupportedAction.message);
            if (transaction.suspensions.length) throw new Error('The operation did not finish its history transaction.');
            if ((transaction.workspace || transaction.placementStaged) && transaction.nativeChanged && !transaction.preview) {
                const outcome = await workspaceRequest(transaction, {
                    command: 'finish', ...(transaction.releaseLayers ? { releaseLayers: true } : {})
                });
                if (outcome?.editableLayer) {
                    const workspace = transaction.workspace;
                    setEditableLayer(outcome.editableLayer, workspace?.documents.get(workspace.activeID));
                    transaction.notifySelection = true;
                }
                else if (outcome?.capturedSource === true) {
                    // A rendered operation that no longer ends in a Smart Object has no
                    // editable source to reopen. Keep the virtual document in step with the
                    // host's original capture instead of retaining obsolete generator settings.
                    editableLayer = null;
                    setSource(capturedSourceID, capturedLayer);
                    pixelSelection = null;
                    transaction.notifySelection = true;
                }
                else if (outcome?.releasedLayers === true) {
                    editableLayer = null;
                    editorDestination = null;
                    records.clear();
                    roots = [];
                    selection = [];
                    committed = true;
                }
                else if (outcome !== true && outcome?.placedAsset !== true) throw new Error('PhotoCraft did not apply the native workspace result.');
                transaction.workspaceFinished = true;
                if (!job.persistentApply) committed = true;
            } else if (transaction.wrote) {
                history = { id: nextHistoryID++, name };
                if (!transaction.preview) {
                    await job.commit(await renderLayers(roots, false));
                    if (job.persistentApply) {
                        // The editor owns the output layer. Keep the panel on its captured
                        // input so a second Apply uses that source and its current settings.
                        restore(saved);
                    } else {
                        committed = true;
                    }
                }
            }
            await reportRuntime('succeeded');
            return result;
        } catch (error) {
            transaction.finishing = true;
            restore(saved);
            // The user's Cancel in a host dialog ends the operation without a failure notice; its
            // staged native changes are aborted below like any rejected operation's. Only a -128
            // error, or the cancel message after this operation got a cancel, counts.
            if (colorPicker?.isCancellationError(error, modal.colorPickerCancelled) === true &&
                !modal.workspaceFailure && !modal.unsupportedAction) {
                operationCancellations.set(error, 'userCancelled');
            }
            if (transaction.unsupportedAction && job.request) {
                await job.request('unsupportedPhotoshopAction', {
                    name: transaction.unsupportedAction.name
                }).catch(() => {});
            }
            const failure = modal.workspaceFailure ?? modal.unsupportedAction ?? error;
            await reportRuntime(operationCancellations.has(failure) ? 'cancelled' : 'failed', failure);
            throw error;
        } finally {
            transaction.finishing = true;
            while (transaction.joined.size) await Promise.allSettled([...transaction.joined]);
            await transaction.workspaceQueue;
            if (transaction.workspaceAttempted && !transaction.workspaceFinished) {
                await workspaceRequest(transaction, { command: 'abort' }).catch(() => {});
            }
            const notifySelection = transaction.notifySelection;
            modal.suspensions.length = 0;
            modal.saved = null;
            transaction = null;
            if (notifySelection) {
                for (const listener of notificationListeners.keys()) notifyEditableSelection(listener);
            }
            flushEditableSelection();
            for (const id of handles.keys()) {
                if (id !== capturedSourceID && !records.has(id)) handles.delete(id);
            }
            for (const resume of idleWaiters.splice(0)) resume();
            // A history notice during this operation: check once it is the last one waiting.
            if (historySyncPending && waitingOperations === 0) setTimeout(() => requestIdleHistorySync(true), 0);
        }
    }

    const actionPixels = value => ({ _unit: 'pixelsUnit', _value: value });
    const actionEnum = (_enum, _value) => ({ _enum, _value });

    function activeReference(reference) {
        return reference._enum === 'ordinal' && reference._value === 'targetEnum' &&
            reference._id == null && reference._name == null && reference._index == null;
    }

    function actionLayerNamed(name, layerIDs, layers) {
        // ActionJSON resolves duplicate names from the bottom of the visual stack. Our DOM
        // arrays are top-first, with a group header before its children. Match the worker's
        // lookup without changing the DOM collection order or relying on Map insertion order.
        // https://forums.creativeclouddeveloper.com/t/batchplay-select-layer-doesnt-work-when-multiple-layers-have-the-same-name/2416
        const pending = layerIDs.map(id => [id, false]);
        while (pending.length) {
            const [id, visited] = pending.pop();
            const layer = layers.get(id);
            if (!layer) continue;
            if (visited) {
                if (layer.name === name) return id;
                continue;
            }
            pending.push([id, true]);
            for (const child of layer.children ?? []) pending.push([child, false]);
        }
    }

    function actionGet(descriptor) {
        const references = descriptor._target;
        if (!Array.isArray(references) || references.some(ref => !ref || typeof ref !== 'object')) {
            throw new Error('A Photoshop get action needs a layer or document reference.');
        }
        let layerReference, documentReference, property;
        for (const ref of references) {
            if (ref._ref === 'layer' && !layerReference) layerReference = ref;
            else if (ref._ref === 'document' && !documentReference) documentReference = ref;
            else if ((ref._ref == null || ref._ref === 'property') && property == null && typeof ref._property === 'string') {
                property = ref._property;
            } else throw new Error('The Photoshop get target is unavailable in this panel.');
        }
        const workspace = readWorkspace();
        const committedView = committedReadState();
        const activeID = workspace?.activeID ?? documentID;
        let id = activeID;
        if (documentReference && !activeReference(documentReference)) {
            id = documentReference._id;
            if (!Number.isSafeInteger(id) || documentReference._enum != null || documentReference._value != null ||
                documentReference._name != null || documentReference._index != null ||
                (workspace ? !nativeDocument(id) : id !== documentID)) {
                throw new Error('The requested Photoshop document is unavailable in this panel.');
            }
        }
        const current = nativeDocument(id);
        const layers = current?.layers ?? committedView?.records ?? records;
        const selected = current?.selection ?? committedView?.selection ?? selection;
        const doc = documentHandle(id);

        let result;
        if (layerReference) {
            const target = activeReference(layerReference) ? selected[0] : workspaceLayerID(current, layerReference._id) ??
                actionLayerNamed(layerReference._name, current?.roots ?? committedView?.roots ?? roots, layers);
            if (!Number.isSafeInteger(target) || (!activeReference(layerReference) &&
                (layerReference._enum != null || layerReference._value != null || layerReference._index != null ||
                    (layerReference._name != null && layerReference._id != null)))) {
                throw new Error('The requested Photoshop layer reference is unavailable in this panel.');
            }
            const layer = layers.get(target);
            if (!layer) throw new Error('The requested Photoshop layer is unavailable in this panel.');
            const bounds = Object.fromEntries(Object.entries(layer.bounds).map(([key, value]) => [key, actionPixels(value)]));
            const group = layer.kind === 'group';
            const kinds = { adjustment: 2, text: 3, shape: 4, smartObject: 5, group: 7, solidColor: 11 };
            result = {
                mode: actionEnum('blendMode', layer.blendMode),
                opacity: Math.round(layer.opacity * 255 / 100), fillOpacity: 255,
                ...layer.actionProperties, layerID: target, name: layer.name, visible: layer.visible,
                background: layer.background ?? false, layerKind: kinds[layer.kind] ?? 1,
                layerSection: actionEnum('layerSectionType', group ? 'layerSectionStart' : 'layerSectionContent'),
                bounds, boundsNoEffects: bounds, boundsNoMask: { ...layer.bounds },
                hasUserMask: layer.hasUserMask ?? Boolean(layer.mask)
            };
            if (property === 'json' && !Object.hasOwn(result, property)) {
                return { json: JSON.stringify({ id, name: doc.name,
                    layers: [{ id: target, name: layer.name, type: group ? 'layerSection' : 'layer',
                        visible: layer.visible, bounds: { ...layer.bounds } }] }) };
            }
        } else if (documentReference) {
            const zoom = Number.isFinite(job.zoom) && job.zoom > 0 ? job.zoom : 1;
            result = {
                documentID: id, name: doc.name, title: doc.name,
                width: actionPixels(doc.width), height: actionPixels(doc.height),
                resolution: { _unit: 'densityUnit', _value: doc.resolution },
                depth: doc.bitsPerChannel, mode: actionEnum('documentMode', 'RGBColor'),
                profile: doc.colorProfileName,
                center: { _obj: 'paint', horizontal: actionPixels(doc.width / 2), vertical: actionPixels(doc.height / 2) },
                zoom: job.nativeActions ? { _unit: 'percentUnit', _value: zoom * 100 } : zoom,
                targetLayersIDs: selected.map(_id => ({ _ref: 'layer', _id })),
                numberOfLayers: layers.size
            };
        } else {
            throw new Error('A Photoshop get action needs a layer or document reference.');
        }
        if (property != null) {
            if (!Object.hasOwn(result, property)) throw new Error('The requested Photoshop property is unavailable in this panel.');
            result = { [property]: result[property] };
        }
        // ActionJSON replies are values, not writable views onto the committed metadata or the
        // native workspace snapshot. Preparing new settings must not change either before a set
        // action succeeds, including when the subsequent Apply is refused and rolled back.
        return JSON.parse(JSON.stringify(result));
    }

    async function playDescriptor(descriptor) {
        if (descriptor._obj === 'get') return actionGet(descriptor);
        const target = descriptor._target?.find(item => item._ref === 'layer');
        const to = descriptor.to;
        if (descriptor._obj === 'set' && descriptor._target?.length === 1 &&
            descriptor._target[0]._ref === 'channel' && descriptor._target[0]._property === 'selection' &&
            to?._enum === 'ordinal' && to._value === 'none') {
            requireModal();
            pixelSelection = null;
            return {};
        }
        const from = descriptor.from;
        const using = descriptor.using;
        if (descriptor._obj === 'make' && descriptor._target?.length === 1 &&
            descriptor._target[0]._ref === 'layerSection' && from?._ref === 'layer' &&
            activeReference(from) && using?._obj === 'layerSection' && typeof using.name === 'string') {
            requireModal();
            if (selection.length !== 1 || state(selection[0]).parent != null) {
                throw new Error('This group action needs one selected top-level layer.');
            }
            const group = await document.createLayerGroup({ name: using.name, fromLayers: [layerHandle(selection[0])] });
            return { layerID: group.id };
        }
        if (descriptor._obj === 'select' && target?._id != null) {
            state(target._id);
            selection = [target._id];
            return {};
        }
        if (descriptor._obj === 'autoCutout') {
            try {
                requireModal();
                if (selection.length !== 1 || selection[0] !== capturedSourceID) {
                    throw new Error('Select Subject uses the captured source layer.');
                }
                const bytes = await job.subjectMask();
                if (!(bytes instanceof Uint8Array) || bytes.length !== width * height) {
                    throw new Error('The host returned an invalid subject mask.');
                }
                pixelSelection = { bytes, bounds: canvas, components: 1 };
                return {};
            } catch (error) {
                return { _obj: 'error', message: error.message };
            }
        }
        if (colorPicker?.matches(descriptor)) return showColorPicker(descriptor);
        const name = safeActionName(descriptor._obj);
        const message = name ? `The Photoshop action ${name} is unavailable in this panel host.`
            : 'The Photoshop action is unavailable in this panel host.';
        if (transaction && !transaction.unsupportedAction) transaction.unsupportedAction = { name, message };
        return { _obj: 'error', message, unsupported: true };
    }

    async function virtualBatch(descriptors, options) {
        const results = [];
        for (const descriptor of descriptors) {
            try { results.push(await playDescriptor(descriptor)); }
            catch (error) { results.push({ _obj: 'error', message: error.message }); }
            if (results.at(-1)._obj === 'error' && options.continueOnError !== true) break;
        }
        return results;
    }

    function snapshotBatchValue(value) {
        const active = new WeakSet();
        const copies = new WeakMap();
        function copy(value, depth) {
            if (value == null || typeof value === 'string' || typeof value === 'boolean') return value;
            if (typeof value === 'number' && Number.isFinite(value)) return value;
            if (typeof value !== 'object') throw new TypeError('Photoshop action inputs must contain JSON values.');
            if (depth > 64) throw new TypeError('The Photoshop descriptor is nested too deeply.');
            if (active.has(value)) throw new TypeError('Photoshop action inputs must not contain cycles.');
            if (copies.has(value)) return copies.get(value);
            if (!Array.isArray(value) && Object.prototype.toString.call(value) !== '[object Object]') {
                throw new TypeError('Photoshop action inputs must contain JSON objects and arrays.');
            }
            active.add(value);
            const result = Array.isArray(value) ? new Array(value.length) : {};
            copies.set(value, result);
            for (const [key, child] of Object.entries(value)) {
                Object.defineProperty(result, key, { value: copy(child, depth + 1), enumerable: true, writable: true, configurable: true });
            }
            active.delete(value);
            return result;
        }
        return copy(value, 0);
    }

    const action = Object.freeze({
        async addNotificationListener(events, listener) {
            if (!Array.isArray(events) || typeof listener !== 'function') return;
            const registered = notificationListeners.get(listener) ?? new Set();
            const alreadyObservedSelection = registered.has('select') || registered.has('all');
            for (const event of events) registered.add(event?.event ?? event);
            notificationListeners.set(listener, registered);
            if (editableLayer && !alreadyObservedSelection && (registered.has('select') || registered.has('all'))) {
                setTimeout(() => notifyEditableSelection(listener), 0);
            }
        },
        async removeNotificationListener(events, listener) {
            const registered = notificationListeners.get(listener);
            if (!registered) return;
            for (const event of events) registered.delete(event?.event ?? event);
            if (!registered.size) notificationListeners.delete(listener);
            if (!registered.has('select') && !registered.has('all')) pendingSelectionListeners.delete(listener);
        },
        batchPlay(descriptors, options = {}) {
            if (!Array.isArray(descriptors)) throw new TypeError('Photoshop actions must be an array of descriptors.');
            // The native command queue may wait behind another request. Capture each call's
            // values now, rather than reading settings objects the caller may subsequently edit.
            descriptors = descriptors.map(snapshotBatchValue);
            options = snapshotBatchValue(options);
            const foreignInput = foreignModalInput();
            if ((options.synchronousExecution === true || foreignInput) && descriptors.every(descriptor => descriptor?._obj === 'get')) {
                const results = [];
                for (const descriptor of descriptors) {
                    try { results.push(actionGet(descriptor)); }
                    catch (error) { results.push(actionError(error, descriptor)); }
                    if (results.at(-1)._obj === 'error' && options.continueOnError !== true) break;
                }
                return options.synchronousExecution === true ? results : Promise.resolve(results);
            }
            if (foreignInput) return Promise.reject(Object.assign(new Error('Start a separate modal operation before changing the document from a new input.'), {number: 9}));
            if (job.nativeActions && transaction &&
                (transaction.workspaceRequested || descriptors.some(descriptor => nativeTriggers.has(descriptor?._obj)))) {
                transaction.workspaceRequested = true;
                return runNativeBatch(descriptors, options);
            }
            return virtualBatch(descriptors, options);
        }
    });

    globalThis.pluginCraftPhotoshop = Object.freeze({
        app: Object.freeze({
            get activeDocument() { return documentHandle(readWorkspace()?.activeID ?? documentID); },
            get documents() {
                const docs = readWorkspace()?.documents;
                return docs ? [...docs.keys()].map(documentHandle) : [document];
            }
        }),
        action, core, imaging, constants
    });
})();
