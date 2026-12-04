(() => {
    'use strict';

    const job = globalThis.pluginCraftJob;
    const request = (operation, params) => job.request(operation, params);
    const formats = Object.freeze({ utf8: Symbol('utf8'), binary: Symbol('binary') });
    const types = Object.freeze({ file: Symbol('file'), folder: Symbol('folder') });
    const assets = new Set(job.assets);
    // This macOS host projects each plugin's own data directory as a virtual home.
    const virtualHome = '/Users/PluginCraft';
    const homeUrl = 'file://' + virtualHome;
    const os = Object.freeze({ platform: () => 'darwin', homedir: () => virtualHome });
    const entryRecords = new WeakMap();
    const sessionEntries = new Map();
    const sessionEntryLimit = 4096;
    const binaryFileLimit = 64 * 1024 * 1024;
    const arrayBufferLength = Object.getOwnPropertyDescriptor(ArrayBuffer.prototype, 'byteLength').get;

    function registerEntry(entry, fileReference, listedSize) {
        entryRecords.set(entry, { fileReference, listedSize });
        return Object.freeze(entry);
    }

    function createSessionToken(entry) {
        const record = entryRecords.get(entry);
        if (!record) throw new TypeError('A session token requires an entry from this plugin.');
        if (record.token) return record.token;
        if (sessionEntries.size >= sessionEntryLimit) throw new Error('The plugin reached its session token limit.');
        do {
            const bytes = crypto.getRandomValues(new Uint8Array(24));
            record.token = Array.from(bytes, byte => byte.toString(16).padStart(2, '0')).join('');
        } while (sessionEntries.has(record.token));
        sessionEntries.set(record.token, entry);
        return record.token;
    }

    function pathFor(folder, name) {
        if (typeof name !== 'string' || !name || /[\x00-\x1f\x7f:\\]/.test(name) ||
            name.split('/').some(part => !part || part === '.' || part === '..')) {
            throw new Error('Invalid plugin file path.');
        }
        return folder ? `${folder}/${name}` : name;
    }

    function basename(path) {
        return path.split('/').pop();
    }

    function entryUrl(scheme, path) {
        return scheme + ':/' + path.split('/').map(encodeURIComponent).join('/');
    }

    function textValue(value, options) {
        if (typeof value !== 'string' || options?.format === formats.binary || options?.append) {
            throw new Error('This UXP host supports replacing text data.');
        }
        return value;
    }

    function binaryView(value) {
        if (ArrayBuffer.isView(value)) {
            return new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
        }
        let size;
        try {
            size = arrayBufferLength.call(value);
        } catch {
            throw new TypeError('Binary file data must be an ArrayBuffer or an array buffer view.');
        }
        return new Uint8Array(value, 0, size);
    }

    function dataScope(inHome = false) {
        return {
            access: null,
            locate(path) {
                if (!inHome) return { name: basename(path), nativePath: 'plugin-data:/' + path, url: entryUrl('plugin-data', path) };
                const suffix = path ? '/' + path : '';
                return {
                    name: basename(path || virtualHome), nativePath: virtualHome + suffix,
                    url: homeUrl + suffix.split('/').map(encodeURIComponent).join('/')
                };
            }
        };
    }

    const temporaryScope = {
        access: { temporary: true },
        locate(path) {
            return { name: basename(path), nativePath: 'plugin-temp:/' + path, url: entryUrl('plugin-temp', path) };
        }
    };

    function fileInScope(path, scope, listedSize) {
        const params = Object.freeze({ path, ...scope.access });
        return registerEntry({
            ...scope.locate(path), isEntry: true, isFile: true, isFolder: false,
            async read(options) {
                if (options?.format === formats.binary) {
                    const bytes = await job.readStorageBytes(params);
                    const { buffer, byteOffset, byteLength } = bytes;
                    return byteOffset === 0 && byteLength === buffer.byteLength
                        ? buffer : buffer.slice(byteOffset, byteOffset + byteLength);
                }
                const value = await request('storageRead', params);
                if (typeof value !== 'string') throw new Error('Plugin data file was not found.');
                return value;
            },
            async write(value, options) {
                if (options?.format === formats.binary) {
                    if (options.append) throw new Error('Binary file writes replace the file.');
                    const bytes = binaryView(value);
                    const size = bytes.byteLength;
                    if (size > binaryFileLimit) throw new Error('Plugin binary files are limited to 64 MiB.');
                    await job.writeStorageBytes(bytes.slice(), params, bytes.buffer);
                    return size;
                }
                const contents = textValue(value, options);
                await request('storageWrite', { ...params, value: contents });
                return contents.length;
            },
            async delete() {
                await request('storageRemove', params);
            }
        }, scope.access ? params : undefined, listedSize);
    }

    if (job.pluginID === 'com.sesohq.everythingpack' && job.pluginVersion === '1.1.1') {
        Object.defineProperty(globalThis, 'pluginCraftListedFileSize', {
            value: entry => entryRecords.get(entry)?.listedSize
        });
        Object.defineProperty(globalThis, 'pluginCraftReadLocalPreview', {
            async value(entry) {
                const params = entryRecords.get(entry)?.fileReference;
                if (typeof params?.grant !== 'string') throw new Error('A preview requires a granted file entry.');
                const {base64} = await request('storagePreview', params);
                if (typeof base64 !== 'string' || !base64 || base64.length > 4 * Math.ceil(1_048_576 / 3)) {
                    throw new Error('Invalid local preview data.');
                }
                const bytes = Uint8Array.from(atob(base64), character => character.charCodeAt(0));
                return new Blob([bytes], {type: 'image/png'});
            }
        });
    }

    function folderInScope(path, scope) {
        const requestChild = (operation, child) => request(operation, { path: child, ...scope.access });
        const folder = {
            ...scope.locate(path), isEntry: true, isFolder: true, isFile: false,
            async getEntries() {
                const entries = await requestChild('storageList', path);
                return entries.map(({ name, kind, size }) => {
                    const child = pathFor(path, name);
                    const bytes = typeof size === 'string' && /^\d+$/.test(size) ? Number(size) : undefined;
                    return kind === 'folder' ? folderInScope(child, scope) : fileInScope(child, scope, bytes);
                });
            },
            async getEntry(name) {
                const child = pathFor(path, name);
                const kind = await requestChild('storageEntry', child);
                if (kind === 'file') return fileInScope(child, scope);
                if (kind === 'folder') return folderInScope(child, scope);
                throw new Error('Plugin data entry was not found.');
            },
            async createEntry(name, options) {
                const { type = types.file } = options ?? {};
                if (type === types.folder) return folder.createFolder(name);
                if (type === types.file) return folder.createFile(name, options);
                throw new TypeError('Invalid plugin entry type.');
            },
            async createFolder(name) {
                const child = pathFor(path, name);
                await requestChild('storageCreateFolder', child);
                return folderInScope(child, scope);
            },
            async createFile(name, options) {
                const child = pathFor(path, name);
                const kind = await requestChild('storageEntry', child);
                if (kind === 'folder') throw new Error('Plugin data entry is a folder.');
                if (kind === 'file' && !options?.overwrite) {
                    throw new Error('Plugin data file already exists.');
                }
                return fileInScope(child, scope);
            }
        };
        return registerEntry(folder);
    }

    function pickedEntry({ id, path = '', name, nativePath, url, kind = 'folder' }) {
        if (typeof id !== 'string' || !id || typeof path !== 'string' || typeof name !== 'string' ||
            typeof nativePath !== 'string' || typeof url !== 'string' || !['file', 'folder'].includes(kind)) {
            throw new TypeError('Invalid selected folder entry.');
        }
        const scope = {
            access: { grant: id },
            locate(child) {
                if (child === path) return { name, nativePath, url };
                const suffix = child.slice(path ? path.length + 1 : 0);
                return {
                    name: basename(suffix),
                    nativePath: nativePath.replace(/\/$/, '') + '/' + suffix,
                    url: url.replace(/\/$/, '') + '/' + suffix.split('/').map(encodeURIComponent).join('/')
                };
            }
        };
        return kind === 'folder' ? folderInScope(path, scope) : fileInScope(path, scope);
    }

    function canUseFilePicker() {
        return ['request', 'fullAccess'].includes(job.permissions?.localFileSystem);
    }

    function pluginEntry(path = '', folder = true) {
        const entry = {
            name: basename(path), isEntry: true, isFolder: folder, isFile: !folder,
            nativePath: `plugin:/${path}`,
            get url() { return entryUrl('plugin', path); }
        };
        if (folder) {
            entry.getEntries = async () => {
                const children = new Map();
                const prefix = path ? path + '/' : '';
                for (const member of assets) {
                    if (!member.startsWith(prefix)) continue;
                    const suffix = member.slice(prefix.length);
                    const slash = suffix.indexOf('/');
                    const name = slash < 0 ? suffix : suffix.slice(0, slash);
                    if (name && !children.has(name)) {
                        children.set(name, pluginEntry(prefix + name, slash >= 0));
                    }
                }
                return Array.from(children.values());
            };
            entry.getEntry = async (name) => {
                const child = pathFor(path, name);
                if (assets.has(child)) return pluginEntry(child, false);
                for (const member of assets) {
                    if (member.startsWith(`${child}/`)) return pluginEntry(child, true);
                }
                throw new Error('Plugin asset was not found.');
            };
        }
        if (!folder) {
            entry.read = async (options) => {
                const bytes = await job.asset(path);
                return options?.format === formats.binary ? bytes.buffer : new TextDecoder().decode(bytes);
            };
        }
        return registerEntry(entry, folder ? undefined : path);
    }

    if (typeof globalThis.pluginCraftBindPackageFileTokens === 'function') {
        const bind = globalThis.pluginCraftBindPackageFileTokens;
        delete globalThis.pluginCraftBindPackageFileTokens;
        bind(token => entryRecords.get(sessionEntries.get(token))?.fileReference);
    }

    let homePreparation;
    function prepareHome() {
        homePreparation ??= request('storagePrepareHome', {}).catch(error => {
            homePreparation = undefined;
            throw error;
        });
        return homePreparation;
    }

    const localFileSystem = Object.freeze({
        async getDataFolder() { return folderInScope('', dataScope()); },
        async getPluginFolder() { return pluginEntry(); },
        async getTemporaryFolder() { return folderInScope('', temporaryScope); },
        async getFolder() {
            if (!canUseFilePicker()) throw new Error('This plugin has not requested access to the folder dialog.');
            const entry = await request('storagePickFolder', {});
            return entry == null ? null : pickedEntry(entry);
        },
        createSessionToken,
        getEntryForSessionToken(token) {
            const entry = sessionEntries.get(token);
            if (!entry) throw new Error('Invalid plugin session token.');
            return entry;
        },
        async getEntryWithUrl(url) {
            if (typeof url !== 'string') throw new Error('Invalid plugin file URL.');
            const inHome = url.startsWith('file:');
            let path, root;
            if (inHome) {
                const base = url.startsWith('file:///') ? homeUrl : 'file:' + virtualHome;
                if (url !== base && !url.startsWith(base + '/')) {
                    if (!canUseFilePicker()) throw new Error('File URL is outside the virtual plugin home.');
                    const entry = await request('storageResolvePickedEntry', { url });
                    if (!entry) throw new Error('The selected folder entry was not found.');
                    return pickedEntry(entry);
                }
                path = url.slice(base.length + 1);
                root = folderInScope('', dataScope(true));
            } else {
                const prefix = /^(plugin|plugin-data|plugin-temp):\//.exec(url);
                if (!prefix) throw new Error('Unsupported plugin file URL.');
                path = url.slice(prefix[0].length);
                if (prefix[1] === 'plugin') root = pluginEntry();
                else root = folderInScope('', prefix[1] === 'plugin-temp' ? temporaryScope : dataScope());
            }
            if (!path) {
                if (inHome) await prepareHome();
                return root;
            }
            if (path.startsWith('/') || /[?#]/.test(path)) throw new Error('Invalid plugin file URL.');
            // Validate the original segments before any URL parser can normalize dot segments.
            const folderOnly = path.endsWith('/');
            const segments = (folderOnly ? path.slice(0, -1) : path).split('/').map(segment => {
                const name = decodeURIComponent(segment);
                if (name.includes('/')) throw new Error('Invalid plugin file URL.');
                return name;
            });
            const relativePath = pathFor('', segments.join('/'));
            if (inHome) await prepareHome();
            const entry = await root.getEntry(relativePath);
            if (folderOnly && !entry.isFolder) throw new Error('Plugin entry is not a folder.');
            return entry;
        },
        async getFileForSaving(suggestedName) {
            if (!canUseFilePicker()) {
                throw new Error('This plugin has not requested access to the save dialog.');
            }
            const suggested = pathFor('', suggestedName);
            if (suggested.includes('/')) throw new Error('Choose a file name for the save dialog.');
            let name = suggested;
            return registerEntry({
                get name() { return name; },
                isEntry: true, isFile: true, isFolder: false,
                async write(value, options) {
                    const data = textValue(value, options);
                    const saved = await request('saveFile', { suggestedName: suggested, data });
                    if (!saved) throw new Error('The save was canceled.');
                    if (typeof saved === 'string') name = saved;
                    return data.length;
                }
            });
        }
    });

    const shell = Object.freeze({
        async openExternal(value) {
            const url = new URL(value);
            const scheme = url.protocol.slice(0, -1);
            if (!['https', 'mailto'].includes(scheme) || !job.permissions?.launchProcess?.schemes?.includes(scheme)) {
                throw new Error('This plugin cannot open the requested address.');
            }
            if (!await request('openExternal', { url: url.href })) {
                throw new Error('The address could not be opened.');
            }
        }
    });

    const menuItemLimit = 128;
    const menuDepthLimit = 4;
    const menuTextLimit = 512;
    const menuTextEncoder = new TextEncoder();
    const panelMenus = new Map(job.panels.map(({id}) => [id, []]));
    const menuCollections = new WeakMap();
    const pendingMenuUpdates = new Set();

    function isMenuText(value) {
        return typeof value === 'string' && value.length > 0 && value.length <= menuTextLimit &&
            !/[\x00-\x1f\x7f\uD800-\uDFFF]/u.test(value) && menuTextEncoder.encode(value).length <= menuTextLimit;
    }

    function readMenuItem(value, depth, budget) {
        const id = typeof value === 'string' ? value : value?.id;
        const title = typeof value === 'string' ? value : value?.label ?? id;
        if (id === '-' || title === '-') {
            return {id: '-', title: '-', enabled: false, checked: false, children: []};
        }
        if (!isMenuText(id) || !isMenuText(title) || budget.ids.has(id)) return null;
        budget.ids.add(id);
        return {
            id, title, enabled: value?.enabled !== false, checked: value?.checked === true,
            children: readMenu(value?.submenu, depth + 1, budget)
        };
    }

    function readMenu(values, depth, budget) {
        const items = [];
        if (!Array.isArray(values) || depth >= menuDepthLimit) return items;
        for (let index = 0; index < values.length && budget.remaining > 0; index++) {
            budget.remaining--;
            const item = readMenuItem(values[index], depth, budget);
            if (item) items.push(item);
        }
        return items;
    }

    function insertBudget(items, replaced, budget) {
        for (const item of items) {
            if (item === replaced) continue;
            budget.remaining--;
            if (item.id !== '-') budget.ids.add(item.id);
            insertBudget(item.children, replaced, budget);
        }
    }

    function visibleMenu(panelID) {
        return panelID === shownID ? panelMenus.get(panelID) ?? [] : [];
    }

    function menuChanged(panelID) {
        if (panelID !== shownID || pendingMenuUpdates.has(panelID)) return;
        pendingMenuUpdates.add(panelID);
        queueMicrotask(() => {
            pendingMenuUpdates.delete(panelID);
            if (panelID !== shownID) return;
            const hasMenu = visibleMenu(panelID).some(item => item.id !== '-');
            void request('panelMenuChanged', {panelID, hasMenu}).catch(() => {});
        });
    }

    function menuCollection(panelID, items, depth = 0) {
        const existing = menuCollections.get(items);
        if (existing) return existing;
        const itemHandles = new WeakMap();

        function itemHandle(item) {
            if (!item) return undefined;
            const existing = itemHandles.get(item);
            if (existing) return existing;
            function update(key, value) {
                if (item.id === '-' || item[key] === value) return;
                item[key] = value;
                menuChanged(panelID);
            }
            const handle = Object.freeze({
                id: item.id,
                get label() { return item.title; },
                set label(value) {
                    if (!isMenuText(value) || value === '-') throw new TypeError('Invalid panel menu label.');
                    update('title', value);
                },
                get enabled() { return item.enabled; },
                set enabled(value) { update('enabled', Boolean(value)); },
                get checked() { return item.checked; },
                set checked(value) { update('checked', Boolean(value)); },
                get submenu() { return menuCollection(panelID, item.children, depth + 1); },
                get parent() { return collection; },
                remove() {
                    const index = items.indexOf(item);
                    if (index >= 0) collection.removeAt(index);
                }
            });
            itemHandles.set(item, handle);
            return handle;
        }

        const collection = Object.freeze({
            get size() { return items.length; },
            getItem(id) {
                for (const item of items) {
                    if (item.id === id) return itemHandle(item);
                    if (item.children.length === 0) continue;
                    const child = itemHandle(item).submenu.getItem(id);
                    if (child) return child;
                }
                return undefined;
            },
            getItemAt(index) { return Number.isInteger(index) ? itemHandle(items[index]) : undefined; },
            insertAt(index, value) {
                if (!Number.isInteger(index) || index < 0 || index > items.length) {
                    throw new RangeError('Invalid panel menu index.');
                }
                const budget = {remaining: menuItemLimit - 1, ids: new Set()};
                insertBudget(panelMenus.get(panelID), items[index], budget);
                if (depth >= menuDepthLimit || budget.remaining < 0) throw new RangeError('Panel menu is too large.');
                const item = readMenuItem(value, depth, budget);
                if (!item) throw new TypeError('Invalid or duplicate panel menu item.');
                items[index] = item;
                menuChanged(panelID);
            },
            removeAt(index) {
                if (!Number.isInteger(index) || index < 0 || index >= items.length) {
                    throw new RangeError('Invalid panel menu index.');
                }
                items.splice(index, 1);
                menuChanged(panelID);
            }
        });
        menuCollections.set(items, collection);
        return collection;
    }

    function canInvokeMenuItem(items, itemID) {
        return items.some(item => item.enabled && (item.children.length > 0 ?
            canInvokeMenuItem(item.children, itemID) : item.id === itemID));
    }

    const firstID = job.panels[0].id;
    const infos = new Map(job.panels.map(({id, label}) => [id, Object.freeze({
        id, label, title: label, menuItems: menuCollection(id, panelMenus.get(id))
    })]));
    const plugin = Object.freeze({
        id: job.pluginID, name: job.pluginName, version: job.pluginVersion, enabled: true,
        manifest: Object.freeze({ panels: job.panels.map(({id, label}) => ({panelId: id, label})) }),
        async showPanel(id) { await request('showPanel', {id}); }
    });
    const pluginManager = Object.freeze({
        plugins: Object.freeze(job.permissions?.ipc?.enablePluginCommunication === true ? [plugin] : [])
    });

    let registration;
    let pluginCreated = false;
    const roots = new Map();
    const surfaces = new Map();
    const created = new Set();
    const visible = new Set();
    let shownID = null;
    let lastID = firstID;
    let lifecycle = Promise.resolve();

    function prepareStack() {
        const mounts = new Map();
        for (const element of document.body.children) {
            if (!infos.has(element.id) || ['script', 'style', 'template', 'uxp-panel'].includes(element.localName)) continue;
            if (mounts.has(element.id)) return false;
            mounts.set(element.id, element);
        }
        if (mounts.size !== infos.size) return false;

        // Distinct authored mounts can be docked together. The host node is
        // separate from the content so show(node) can append the same mount.
        const stack = document.createElement('div');
        stack.setAttribute('data-plugincraft-panel-stack', '');
        for (const [id, info] of infos) {
            const surface = document.createElement('section');
            surface.setAttribute('data-plugincraft-panel-surface', '');
            surface.setAttribute('aria-label', info.label);
            if (id !== firstID) {
                const title = document.createElement('div');
                title.setAttribute('data-plugincraft-panel-title', '');
                title.textContent = info.label;
                surface.append(title);
            }
            const viewport = document.createElement('div');
            viewport.setAttribute('data-plugincraft-panel-viewport', '');
            const root = document.createElement('uxp-panel');
            root.setAttribute('panelid', id);
            root.append(mounts.get(id));
            viewport.append(root);
            surface.append(viewport);
            surface.toggleAttribute('data-plugincraft-inactive', true);
            stack.append(surface);
            roots.set(id, root);
            surfaces.set(id, surface);
        }
        document.body.append(stack);
        document.body.setAttribute('data-plugincraft-stacked-panels', '');
        request('stackedPanelLayout', {}).catch(() => {});
        return true;
    }

    function prepareRoots() {
        if (roots.size) return;
        const declared = new Map(Array.from(document.querySelectorAll('uxp-panel[panelid]'),
            root => [root.getAttribute('panelid'), root]));
        if (infos.size > 1 && declared.size === 0 && prepareStack()) return;
        const primary = declared.get(firstID) ?? document.body;
        roots.set(firstID, primary);
        if (infos.size === 1) return;
        for (const id of infos.keys()) {
            if (id === firstID) continue;
            const root = declared.get(id) ?? document.createElement('uxp-panel');
            root.setAttribute('panelid', id);
            root.toggleAttribute('data-plugincraft-inactive', true);
            // Keep an author's markup in place unless hiding the primary root would hide it too.
            if (!root.isConnected || primary.contains(root)) primary.after(root);
            roots.set(id, root);
        }
    }

    function handlers(id) {
        const panels = registration?.panels;
        return panels && Object.hasOwn(panels, id) ? panels[id] : undefined;
    }

    function panelEvent(id, type) {
        return Object.assign(new Event(type, {bubbles: true}), {
            panelId: id, panel: infos.get(id), node: roots.get(id), eventName: type
        });
    }

    async function invoke(id, name) {
        const panel = handlers(id);
        const handler = typeof panel === 'function' && name === 'show' ? panel : panel?.[name];
        if (!handler) return;
        const argument = job.manifestVersion < 5 ? panelEvent(id, 'uxp' + name + 'panel') : roots.get(id);
        await handler.call(infos.get(id), argument);
    }

    function transition(work) {
        const action = lifecycle.then(work);
        lifecycle = action.catch(() => {});
        return action;
    }

    async function hideRoot(id) {
        await invoke(id, 'hide');
        const root = roots.get(id);
        root.dispatchEvent(panelEvent(id, 'uxphidepanel'));
        if (infos.size > 1) (surfaces.get(id) ?? root).toggleAttribute('data-plugincraft-inactive', true);
        visible.delete(id);
    }

    async function showRoot(id) {
        if (!created.has(id)) {
            await invoke(id, 'create');
            created.add(id);
        }
        await invoke(id, 'show');
        visible.add(id);
        roots.get(id).dispatchEvent(panelEvent(id, 'uxpshowpanel'));
    }

    async function hide() {
        const wasVisible = visible.size > 0;
        for (const id of visible) await hideRoot(id);
        shownID = null;
        return wasVisible;
    }

    globalThis.pluginCraftShowPanel = (id = lastID) => transition(async () => {
        if (!infos.has(id)) throw new Error('Unknown panel entrypoint.');
        if (shownID === id) return true;
        prepareRoots();
        const next = new Set(surfaces.size ? [firstID, id] : [id]);
        shownID = null;
        for (const key of visible) {
            if (!next.has(key)) await hideRoot(key);
        }
        if (infos.size > 1) {
            for (const [key, root] of roots) {
                (surfaces.get(key) ?? root).toggleAttribute('data-plugincraft-inactive', !next.has(key));
            }
        }
        if (!pluginCreated) {
            const hooks = registration?.plugin;
            const create = typeof hooks === 'function' ? hooks : hooks?.create;
            await create?.call(plugin);
            pluginCreated = true;
        }
        lastID = id;
        for (const key of next) {
            if (!visible.has(key)) await showRoot(key);
        }
        shownID = id;
        return true;
    });

    globalThis.pluginCraftHidePanel = () => transition(hide);
    globalThis.pluginCraftDestroyPanels = () => transition(async () => {
        await hide();
        for (const id of created) await invoke(id, 'destroy');
        if (pluginCreated) await registration?.plugin?.destroy?.call(plugin);
    });

    globalThis.pluginCraftPanelMenu = (panelID) => JSON.stringify(visibleMenu(panelID));
    globalThis.pluginCraftInvokePanelMenu = async (panelID, itemID) => {
        await lifecycle;
        const invokeMenu = handlers(panelID)?.invokeMenu;
        if (typeof invokeMenu !== 'function' || !canInvokeMenuItem(visibleMenu(panelID), itemID)) return false;
        await invokeMenu.call(infos.get(panelID), itemID);
        return true;
    };

    const entrypoints = Object.freeze({
        _pluginInfo: Object.freeze({ id: plugin.id }),
        setup(value) {
            registration = value;
            for (const [id, items] of panelMenus) {
                const menu = readMenu(handlers(id)?.menuItems, 0, {remaining: menuItemLimit, ids: new Set()});
                items.splice(0, items.length, ...menu);
            }
            if (shownID !== null) menuChanged(shownID);
        },
        getPanel(id) { return infos.get(id) ?? null; }
    });

    const uxp = Object.freeze({
        entrypoints, pluginManager,
        host: Object.freeze({ name: 'PluginCraft', uiLocale: navigator.language || 'en' }),
        // The panel-only nested webview API introduced in UXP 8 isn't part of this shim.
        versions: Object.freeze({ uxp: '7.0.0-pluginCraft' }),
        storage: Object.freeze({ formats, types, localFileSystem, localStorage: globalThis.localStorage }),
        shell
    });

    const moduleSources = new Map(Object.entries(job.modules ?? {}));
    const loadedModules = new Map();

    function callingScriptPath() {
        const page = new URL(location.href);
        const script = new URL(document.currentScript?.src || page.href, page);
        if (script.protocol !== page.protocol || script.host !== page.host) {
            throw new Error('Only packaged scripts can require local UXP modules.');
        }
        return decodeURIComponent(script.pathname.slice(1));
    }

    function resolveModule(name, caller) {
        const parts = caller.split('/');
        parts.pop();
        for (const part of name.split('/')) {
            if (!part || part === '.') continue;
            if (part === '..') {
                if (!parts.length) throw new Error('A UXP module path cannot leave its package.');
                parts.pop();
            } else {
                parts.push(part);
            }
        }
        const path = parts.join('/');
        const folder = path ? `${path}/` : '';
        const directoryOnly = name.endsWith('/') || /(?:^|\/)\.{1,2}$/.test(name);
        const candidates = path && !directoryOnly ? [path, `${path}.js`, `${path}.json`] : [];
        candidates.push(`${folder}index.js`, `${folder}index.json`);
        const match = candidates.find(candidate => /\.(?:js|json)$/i.test(candidate) &&
            typeof moduleSources.get(candidate) === 'string');
        if (!match) throw new Error(`UXP package module not found: ${name}`);
        return match;
    }

    function requireModule(name, caller) {
        if (name === 'os') return os;
        if (name === 'uxp') return uxp;
        if (name === 'photoshop') return globalThis.pluginCraftPhotoshop;
        if (typeof name !== 'string') throw new TypeError('A UXP module name must be a string.');
        if (!/^\.{1,2}(?:\/|$)/.test(name) || /[\x00-\x1f\x7f:\\]/.test(name)) {
            throw new Error(`Unsupported UXP module: ${name}`);
        }
        const path = resolveModule(name, caller ?? callingScriptPath());
        if (loadedModules.has(path)) return loadedModules.get(path).exports;

        const module = {exports: {}};
        loadedModules.set(path, module);
        try {
            const source = moduleSources.get(path).replace(/^\uFEFF/, '');
            if (path.toLowerCase().endsWith('.json')) {
                module.exports = JSON.parse(source);
            } else {
                const run = new Function('exports', 'require', 'module', '__filename', '__dirname',
                    source.replace(/^#![^\r\n]*/, ''));
                const folderEnd = path.lastIndexOf('/');
                const dirname = folderEnd < 0 ? '.' : path.slice(0, folderEnd);
                const requireFromModule = dependency => requireModule(dependency, path);
                run.call(module.exports, module.exports, requireFromModule, module, path, dirname);
            }
            return module.exports;
        } catch (error) {
            loadedModules.delete(path);
            throw error;
        }
    }

    globalThis.pluginCraftUXP = uxp;
    globalThis.require = name => requireModule(name);
})();
