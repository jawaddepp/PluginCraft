(() => {
    'use strict';
    if (customElements.get('sp-textfield')) return;

    class TextField extends HTMLElement {
        static observedAttributes = ['value', 'type', 'placeholder', 'disabled', 'readonly', 'required',
                                     'maxlength', 'minlength', 'label', 'aria-label', 'aria-invalid', 'invalid'];
        #input;

        constructor() {
            super();
            const root = this.attachShadow({ mode: 'open', delegatesFocus: true });
            const style = document.createElement('style');
            style.textContent = `
                :host { display: inline-flex; flex-direction: column; inline-size: 100%;
                        min-inline-size: 0; max-inline-size: 100%; box-sizing: border-box; vertical-align: middle; font: inherit; }
                :host([hidden]) { display: none; }
                input { box-sizing: border-box; inline-size: 100%; min-inline-size: 0;
                        font: inherit; padding: 5px 8px; color: FieldText; background: Field;
                        border: 1px solid ButtonBorder; border-radius: 4px; }
                input:focus-visible { outline: 2px solid Highlight; outline-offset: 1px; }
                input:disabled { opacity: 0.6; }
                :host([quiet]) input { border-width: 0 0 1px; border-radius: 0; }
                :host([invalid]) input { border-color: #db525b; }
            `;
            const label = document.createElement('slot');
            label.name = 'label';
            label.addEventListener('slotchange', () => this.#syncLabel());

            this.#input = document.createElement('input');
            this.#input.autocomplete = 'off';
            this.#input.setAttribute('part', 'input');
            this.#input.addEventListener('change', event => {
                event.stopPropagation();
                if (globalThis.pluginCraftJob?.forwardControlEvent) globalThis.pluginCraftJob.forwardControlEvent(this, event);
                else this.dispatchEvent(new Event('change', { bubbles: true, composed: true }));
            });
            root.append(style, label, this.#input);
        }

        get value() { return this.#input.value; }
        set value(value) { this.#input.value = value == null ? '' : String(value); }
        get disabled() { return this.hasAttribute('disabled'); }
        set disabled(disabled) { this.toggleAttribute('disabled', Boolean(disabled)); }
        get type() { return this.#input.type; }
        set type(type) { this.setAttribute('type', type); }
        focus(options) { this.#input.focus(options); }
        blur() { this.#input.blur(); }
        select() { this.#input.select(); }

        attributeChangedCallback(name, previous, value) {
            if (name === 'value') this.value = value;
            else if (name === 'aria-invalid' || name === 'invalid') {
                const invalid = this.getAttribute('aria-invalid') ?? (this.hasAttribute('invalid') ? 'true' : null);
                if (invalid == null) this.#input.removeAttribute('aria-invalid');
                else this.#input.setAttribute('aria-invalid', invalid);
            } else if (name === 'label' || name === 'aria-label') this.#syncLabel();
            else if (value === null) this.#input.removeAttribute(name);
            else this.#input.setAttribute(name, value);
            if (name === 'placeholder') this.#syncLabel();
        }

        #syncLabel() {
            const label = this.querySelector('[slot="label"]')?.textContent?.trim();
            const description = this.getAttribute('aria-label') || this.getAttribute('label') ||
                label || this.getAttribute('placeholder');
            if (description) this.#input.setAttribute('aria-label', description);
            else this.#input.removeAttribute('aria-label');
        }
    }

    customElements.define('sp-textfield', TextField);
})();
