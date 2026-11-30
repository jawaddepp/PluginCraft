(function () {
    'use strict';

    const job = globalThis.pluginCraftJob;
    const { width, height } = job;
    const colorProfile = 'sRGB IEC61966-2.1';
    const documentID = 1;
    const sourceID = 2;
    const canvas = rectangle(0, 0, width, height);
    const openDocuments = [];
    const images = new WeakMap();
    const handles = new Map();
    const constants = Object.freeze({
        ElementPlacement: Object.freeze({ PLACEBEFORE: 'placeBefore', PLACEAFTER: 'placeAfter' }),
        BlendMode: Object.freeze({ NORMAL: 'normal', MULTIPLY: 'multiply', LINEARDODGE: 'linearDodge',
            COLORDODGE: 'colorDodge', SATURATION: 'saturation', SCREEN: 'screen' }),
        LayerKind: Object.freeze({ PIXEL: 'pixel', GROUP: 'group', SOLIDCOLOR: 'solidColor' }),
        DocumentMode: Object.freeze({ RGB: 'RGBColor' }),
        BitsPerChannelType: Object.freeze({ EIGHT: 8 })
    });

    let nextLayerID = sourceID + 1;
    let nextHistoryID = 2;
    let roots = [sourceID];
    let selection = [sourceID];
    let pixelSelection = null;
    let sourcePromise;
    let transaction;
    let committed = false;
    let history = { id: 1, name: 'Open' };
    let records = new Map([[sourceID, newLayer(job.layerName || 'Active layer', 'pixel')]]);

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

    function state(id) {
        const layer = records.get(id);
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
        if (!transaction) handles.delete(id);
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

    function layerHandle(id) {
        if (handles.has(id)) return handles.get(id);
        const layer = {
            id,
            get name() { return state(id).name; }, set name(value) { state(id).name = String(value); },
            get visible() { return state(id).visible; }, set visible(value) { state(id).visible = Boolean(value); },
            get opacity() { return state(id).opacity; }, set opacity(value) {
                if (!Number.isFinite(value)) throw new Error('Invalid layer opacity.');
                state(id).opacity = Math.max(0, Math.min(100, value));
            },
            get blendMode() { return state(id).blendMode; }, set blendMode(value) {
                if (!Object.values(constants.BlendMode).includes(value)) throw new Error('Unsupported blend mode.');
                state(id).blendMode = value;
            },
            get kind() { return state(id).kind; },
            get isBackgroundLayer() { return false; },
            get bounds() { return { ...state(id).bounds }; },
            get boundsNoEffects() { return this.bounds; },
            get layers() { return state(id).children.map(layerHandle); },
            get parent() { const parent = state(id).parent; return parent == null ? null : layerHandle(parent); },
            async delete() { removeLayer(id); },
            async move(target, placement) { moveLayer(id, target.id, placement); }
        };
        handles.set(id, Object.freeze(layer));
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

    const document = {
        id: documentID,
        width, height,
        resolution: job.dpi || 72,
        name: job.documentName || 'Active document',
        bitsPerChannel: constants.BitsPerChannelType.EIGHT,
        mode: constants.DocumentMode.RGB,
        colorProfileName: colorProfile,
        get layers() { return roots.map(layerHandle); },
        get activeLayers() { return selection.map(layerHandle); },
        set activeLayers(layers) { selection = layers.map(layer => layer.id).filter(id => records.has(id)); },
        get activeHistoryState() { return history; },
        get historyStates() { return [history]; },
        async createPixelLayer(options = {}) { return createLayer(options.name || 'Layer', 'pixel'); },
        async createLayerGroup(options = {}) {
            const members = [...new Set((options.fromLayers || []).map(layer => layer.id))];
            for (const id of members) state(id);
            const group = createLayer(options.name || 'Group', 'group');
            const groupState = state(group.id);
            for (const id of members) {
                detach(id);
                state(id).parent = group.id;
                groupState.children.push(id);
            }
            return group;
        }
    };
    openDocuments.push(Object.freeze(document));

    function verifyDocument(id) {
        if (id != null && id !== documentID && !(Number.isInteger(id) && id < 0)) {
            throw new Error('Only the active document is available in the panel.');
        }
    }

    function imageData(data, w, h, components = 4) {
        const image = Object.freeze({
            width: w, height: h, components, componentSize: 8, isChunky: true,
            hasAlpha: components === 4, colorSpace: components === 1 ? 'Grayscale' : 'RGB',
            colorProfile: components === 1 ? 'Gray Gamma 2.2' : colorProfile,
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
            const layer = state(id);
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
    }

    const imaging = Object.freeze({
        async getPixels(options = {}) {
            verifyDocument(options.documentID);
            if (options.historyStateID != null || ![undefined, 8, -1].includes(options.componentSize)) {
                throw new Error('The panel can read current 8-bit pixels only.');
            }
            if (options.colorSpace && options.colorSpace !== 'RGB') throw new Error('Only RGB pixels are available.');
            const id = options.layerID;
            const tile = id == null ? { bytes: await renderLayers(roots, true), bounds: canvas, components: 4 }
                : state(id).pixels ?? (id === sourceID ? await sourcePixels() : null);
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
            verifyDocument(options.documentID);
            return pixelSelection ? readTile(pixelSelection, options) : null;
        },
        async getLayerMask(options) {
            verifyDocument(options.documentID);
            const tile = state(options.layerID).mask;
            if (!tile || (options.kind && options.kind !== 'user')) throw new Error('This layer has no pixel mask.');
            return readTile(tile, options);
        },
        async putLayerMask(options) {
            requireModal();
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

    function snapshot() {
        return { roots: roots.slice(), selection: selection.slice(), history, pixelSelection,
            records: new Map(Array.from(records, ([id, layer]) => [id, { ...layer, children: layer.children.slice() }])) };
    }

    function restore(saved) {
        ({ roots, selection, history, records, pixelSelection } = saved);
    }

    const core = Object.freeze({
        async executeAsModal(fn, options = {}) {
            if (transaction) throw new Error('A panel operation is already running.');
            if (committed) throw new Error('The panel has finished applying its result.');
            const saved = snapshot();
            const name = String(options.commandName || 'PluginCraft');
            const preview = /(?:^|\bcanvas )preview$/i.test(name);
            transaction = { preview, wrote: false, suspended: null, unsupportedAction: null };
            const hostControl = Object.freeze({
                async suspendHistory({ documentID: id, name: title }) {
                    verifyDocument(id);
                    const suspension = {
                        id: nextHistoryID++, saved: snapshot(), wrote: transaction.wrote,
                        unsupportedAction: transaction.unsupportedAction
                    };
                    transaction.suspended = suspension;
                    transaction.preview ||= /^(?:Filter Archive )?preview$/i.test(title || '');
                    return suspension.id;
                },
                async resumeHistory(id, commit = true) {
                    const suspension = transaction.suspended;
                    if (!suspension || suspension.id !== id) throw new Error('The history suspension is no longer active.');
                    if (!commit) {
                        restore(suspension.saved);
                        transaction.wrote = suspension.wrote;
                        transaction.unsupportedAction = suspension.unsupportedAction;
                    }
                    transaction.suspended = null;
                }
            });
            try {
                const result = await fn(Object.freeze({ hostControl, isCancelled: false, reportProgress() {} }), options.descriptor);
                if (transaction.unsupportedAction) throw new Error(transaction.unsupportedAction.message);
                if (transaction.suspended) throw new Error('The operation did not finish its history transaction.');
                if (transaction.wrote) {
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
                return result;
            } catch (error) {
                restore(saved);
                if (transaction.unsupportedAction && job.request) {
                    await job.request('unsupportedPhotoshopAction', {
                        name: transaction.unsupportedAction.name
                    }).catch(() => {});
                }
                throw error;
            } finally {
                transaction = null;
                for (const id of handles.keys()) {
                    if (!records.has(id)) handles.delete(id);
                }
            }
        }
    });

    const actionPixels = value => ({ _unit: 'pixelsUnit', _value: value });
    const actionEnum = (_enum, _value) => ({ _enum, _value });

    function activeReference(reference) {
        return reference._enum === 'ordinal' && reference._value === 'targetEnum' &&
            reference._id == null && reference._name == null && reference._index == null;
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
        if (documentReference && !(activeReference(documentReference) ||
            (documentReference._id === documentID && documentReference._enum == null &&
                documentReference._value == null && documentReference._name == null && documentReference._index == null))) {
            throw new Error('The requested Photoshop document is unavailable in this panel.');
        }

        let result;
        if (layerReference) {
            const id = activeReference(layerReference) ? selection[0] : layerReference._id;
            if (!Number.isInteger(id) || (layerReference._id != null &&
                (layerReference._enum != null || layerReference._value != null || layerReference._name != null || layerReference._index != null))) {
                throw new Error('The requested Photoshop layer reference is unavailable in this panel.');
            }
            const layer = state(id);
            const bounds = Object.fromEntries(Object.entries(layer.bounds).map(([key, value]) => [key, actionPixels(value)]));
            const group = layer.kind === 'group';
            result = {
                layerID: id, name: layer.name, visible: layer.visible, background: false,
                layerKind: group ? 7 : layer.kind === 'solidColor' ? 11 : 1,
                layerSection: actionEnum('layerSectionType', group ? 'layerSectionStart' : 'layerSectionContent'),
                bounds, boundsNoEffects: bounds, boundsNoMask: { ...layer.bounds },
                hasUserMask: Boolean(layer.mask)
            };
            if (property === 'json') {
                return { json: JSON.stringify({ id: documentID, name: document.name,
                    layers: [{ id, name: layer.name, type: group ? 'layerSection' : 'layer',
                        visible: layer.visible, bounds: { ...layer.bounds } }] }) };
            }
        } else if (documentReference) {
            result = {
                documentID, name: document.name, title: document.name,
                width: actionPixels(width), height: actionPixels(height),
                resolution: { _unit: 'densityUnit', _value: document.resolution },
                depth: document.bitsPerChannel, mode: actionEnum('documentMode', document.mode),
                profile: document.colorProfileName,
                center: { _obj: 'paint', horizontal: actionPixels(width / 2), vertical: actionPixels(height / 2) },
                zoom: Number.isFinite(job.zoom) && job.zoom > 0 ? job.zoom : 1,
                targetLayersIDs: selection.map(_id => ({ _ref: 'layer', _id })),
                numberOfLayers: records.size
            };
        } else {
            throw new Error('A Photoshop get action needs a layer or document reference.');
        }
        if (property == null) return result;
        if (Object.hasOwn(result, property)) return { [property]: result[property] };
        throw new Error('The requested Photoshop property is unavailable in this panel.');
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
                if (selection.length !== 1 || selection[0] !== sourceID) {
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
        const name = typeof descriptor._obj === 'string' && /^[A-Za-z][A-Za-z0-9]{0,63}$/.test(descriptor._obj)
            ? descriptor._obj : null;
        const message = name ? `The Photoshop action ${name} is unavailable in this panel host.`
            : 'The Photoshop action is unavailable in this panel host.';
        if (transaction && !transaction.unsupportedAction) transaction.unsupportedAction = { name, message };
        return { _obj: 'error', message, unsupported: true };
    }

    const action = Object.freeze({
        async addNotificationListener() {},
        async removeNotificationListener() {},
        async batchPlay(descriptors, options = {}) {
            const results = [];
            for (const descriptor of descriptors) {
                try { results.push(await playDescriptor(descriptor)); }
                catch (error) { results.push({ _obj: 'error', message: error.message }); }
                if (results.at(-1)._obj === 'error' && options.continueOnError !== true) break;
            }
            return results;
        },
    });

    globalThis.pluginCraftPhotoshop = Object.freeze({
        app: Object.freeze({ activeDocument: document, documents: Object.freeze(openDocuments) }),
        action, core, imaging, constants
    });
})();
