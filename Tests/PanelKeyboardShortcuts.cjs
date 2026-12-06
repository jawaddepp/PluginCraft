'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

// Own DOM event fixture: document shortcuts must reach the editor exactly once, while
// text entry (including shadow-DOM text fields) keeps WebKit's ordinary text Undo.
const listeners = new Map();
const requests = [];
const textCommands = [];
const context = vm.createContext({
    window: {fetch, webkit: {messageHandlers: {pluginCraft: {postMessage: message => {
        requests.push(JSON.parse(JSON.stringify(message)));
        return Promise.resolve(true);
    }}}}},
    pluginCraftConfig: {width: 1, height: 1, editorShortcuts: true},
    document: {addEventListener: (type, callback) => listeners.set(type, callback), execCommand: command => textCommands.push(command)},
    location: new URL('plugincraft://panel/index.html'), URL, Request, Response, TextEncoder, TextDecoder,
    Uint8Array, atob, btoa, setTimeout
});
vm.runInContext(fs.readFileSync(require.resolve('../PanelRuntime/bootstrap.js'), 'utf8'), context);

function key(path, overrides = {}) {
    const event = {isTrusted: true, metaKey: true, ctrlKey: false, altKey: false, shiftKey: false,
        key: 'z', isComposing: false, defaultPrevented: false, composedPath: () => path,
        preventDefault() { this.defaultPrevented = true; },
        stopImmediatePropagation() { this.stopped = true; }, ...overrides};
    listeners.get('keydown')(event);
    return event;
}

assert.equal(key([{tagName: 'BUTTON'}]).defaultPrevented, true);
assert.equal(key([{tagName: 'DIV'}], {key: 'Z', shiftKey: true}).stopped, true);
assert.deepEqual(requests, [
    {operation: 'editorHistory', params: {redo: false}},
    {operation: 'editorHistory', params: {redo: true}}
]);
for (const target of [
    {tagName: 'INPUT', type: 'text'}, {tagName: 'INPUT', type: 'number'}, {tagName: 'TEXTAREA'},
    {tagName: 'DIV', isContentEditable: true}, {tagName: 'SP-TEXTFIELD', getAttribute: name => name === 'role' ? 'textbox' : null}
]) assert.equal(key([target]).defaultPrevented, true);
assert.equal(key([{tagName: 'INPUT', type: 'text'}, {tagName: 'SP-TEXTFIELD'}]).defaultPrevented, true);
assert.equal(key([{tagName: 'TEXTAREA'}], {shiftKey: true}).defaultPrevented, true);
assert.deepEqual(textCommands, ['undo', 'undo', 'undo', 'undo', 'undo', 'undo', 'redo']);
for (const overrides of [{isTrusted: false}, {metaKey: false}, {altKey: true}, {ctrlKey: true}, {isComposing: true}, {key: 'x'}]) {
    assert.equal(key([{tagName: 'BUTTON'}], overrides).defaultPrevented, false);
}
assert.equal(requests.length, 2);

console.log('Panel document Undo/Redo routing and native text editing boundaries passed.');
