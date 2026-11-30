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

    let registration;
    let created = false;
    let shown = false;
    let lifecycle = Promise.resolve();

    function currentPanel() {
        const panels = registration?.panels;
        return panels && (job.panelID ? panels[job.panelID] : Object.values(panels)[0]);
    }

    function transition(work) {
        const action = lifecycle.then(work);
        lifecycle = action.catch(() => {});
        return action;
    }

    globalThis.pluginCraftShowPanel = () => transition(async () => {
        if (!registration) return false;
        if (shown) return true;
        const panel = currentPanel();
        if (!created) {
            await registration.plugin?.create?.();
            await panel?.create?.(document.body);
            created = true;
        }
        await panel?.show?.(document.body);
        document.dispatchEvent(new Event('uxpshowpanel'));
        shown = true;
        return true;
    });

    globalThis.pluginCraftHidePanel = () => transition(async () => {
        if (!shown) return false;
        const panel = currentPanel();
        await panel?.hide?.();
        document.dispatchEvent(new Event('uxphidepanel'));
        shown = false;
        return true;
    });

    globalThis.pluginCraftInvokePanelMenu = (id) => currentPanel()?.invokeMenu?.(id);

    const entrypoints = Object.freeze({
        setup(value) { registration = value; }
    });

    const uxp = Object.freeze({
        entrypoints,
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
