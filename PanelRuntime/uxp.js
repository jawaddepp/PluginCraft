(() => {
    'use strict';

    const job = globalThis.pluginCraftJob;
    const request = (operation, params) => job.request(operation, params);
    const formats = Object.freeze({ utf8: Symbol('utf8'), binary: Symbol('binary') });
    const assets = new Set(job.assets);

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

    function textValue(value, options) {
        if (typeof value !== 'string' || options?.format === formats.binary || options?.append) {
            throw new Error('This UXP host supports replacing text data.');
        }
        return value;
    }

    function fileInData(path) {
        return Object.freeze({
            name: basename(path), isFile: true, isFolder: false,
            nativePath: `plugin-data:/${path}`,
            async read(options) {
                const value = await request('storageRead', { path });
                if (typeof value !== 'string') throw new Error('Plugin data file was not found.');
                return options?.format === formats.binary ? new TextEncoder().encode(value).buffer : value;
            },
            async write(value, options) {
                const contents = textValue(value, options);
                await request('storageWrite', { path, value: contents });
                return contents.length;
            },
            async delete() {
                await request('storageRemove', { path });
            }
        });
    }

    function folderInData(path = '') {
        return Object.freeze({
            name: basename(path), isFolder: true, isFile: false,
            nativePath: `plugin-data:/${path}`,
            async getEntry(name) {
                const child = pathFor(path, name);
                if (typeof await request('storageRead', { path: child }) !== 'string') {
                    throw new Error('Plugin data file was not found.');
                }
                return fileInData(child);
            },
            async createFile(name, options) {
                const child = pathFor(path, name);
                if (!options?.overwrite && typeof await request('storageRead', { path: child }) === 'string') {
                    throw new Error('Plugin data file already exists.');
                }
                return fileInData(child);
            }
        });
    }

    function pluginEntry(path = '', folder = true) {
        const entry = {
            name: basename(path), isFolder: folder, isFile: !folder,
            nativePath: `plugin:/${path}`
        };
        if (folder) {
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
        return Object.freeze(entry);
    }

    const localFileSystem = Object.freeze({
        async getDataFolder() { return folderInData(); },
        async getPluginFolder() { return pluginEntry(); },
        async getFileForSaving(suggestedName) {
            const permission = job.permissions?.localFileSystem;
            if (permission !== 'request' && permission !== 'fullAccess') {
                throw new Error('This plugin has not requested access to the save dialog.');
            }
            const suggested = pathFor('', suggestedName);
            if (suggested.includes('/')) throw new Error('Choose a file name for the save dialog.');
            let name = suggested;
            return Object.freeze({
                get name() { return name; },
                isFile: true, isFolder: false,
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

    const firstID = job.panels[0].id;
    const infos = new Map(job.panels.map(({id, label}) => [id, Object.freeze({id, label, title: label})]));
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
    const created = new Set();
    let shownID = null;
    let lastID = firstID;
    let lifecycle = Promise.resolve();

    function prepareRoots() {
        if (roots.size) return;
        const declared = new Map(Array.from(document.querySelectorAll('uxp-panel[panelid]'),
            root => [root.getAttribute('panelid'), root]));
        const primary = declared.get(firstID) ?? document.body;
        roots.set(firstID, primary);
        if (infos.size === 1) return;
        const style = document.createElement('style');
        style.textContent = 'uxp-panel { display: block } [data-plugincraft-inactive] { display: none !important }';
        document.head.appendChild(style);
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

    async function hide() {
        if (shownID === null) return false;
        const id = shownID;
        await invoke(id, 'hide');
        const root = roots.get(id);
        root.dispatchEvent(panelEvent(id, 'uxphidepanel'));
        if (infos.size > 1) root.toggleAttribute('data-plugincraft-inactive', true);
        shownID = null;
        return true;
    }

    globalThis.pluginCraftShowPanel = (id = lastID) => transition(async () => {
        if (!infos.has(id)) throw new Error('Unknown panel entrypoint.');
        if (shownID === id) return true;
        prepareRoots();
        await hide();
        if (infos.size > 1) {
            for (const [key, root] of roots) root.toggleAttribute('data-plugincraft-inactive', key !== id);
        }
        if (!pluginCreated) {
            const hooks = registration?.plugin;
            const create = typeof hooks === 'function' ? hooks : hooks?.create;
            await create?.call(plugin);
            pluginCreated = true;
        }
        if (!created.has(id)) {
            await invoke(id, 'create');
            created.add(id);
        }
        lastID = id;
        await invoke(id, 'show');
        shownID = id;
        roots.get(id).dispatchEvent(panelEvent(id, 'uxpshowpanel'));
        return true;
    });

    globalThis.pluginCraftHidePanel = () => transition(hide);
    globalThis.pluginCraftDestroyPanels = () => transition(async () => {
        await hide();
        for (const id of created) await invoke(id, 'destroy');
        if (pluginCreated) await registration?.plugin?.destroy?.call(plugin);
    });

    globalThis.pluginCraftInvokePanelMenu = (item) =>
        handlers(shownID)?.invokeMenu?.call(infos.get(shownID), item);

    const entrypoints = Object.freeze({
        setup(value) { registration = value; },
        getPanel(id) { return infos.get(id) ?? null; }
    });

    const uxp = Object.freeze({
        entrypoints, pluginManager,
        host: Object.freeze({ name: 'PluginCraft', uiLocale: navigator.language || 'en' }),
        // The panel-only nested webview API introduced in UXP 8 isn't part of this shim.
        versions: Object.freeze({ uxp: '7.0.0-pluginCraft' }),
        storage: Object.freeze({ formats, localFileSystem }),
        shell
    });
    globalThis.pluginCraftUXP = uxp;
    globalThis.require = (name) => {
        if (name === 'uxp') return uxp;
        if (name === 'photoshop') return globalThis.pluginCraftPhotoshop;
        throw new Error(`Unsupported UXP module: ${name}`);
    };
})();
