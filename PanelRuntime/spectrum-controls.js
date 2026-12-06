(function () {
    'use strict';

    const accessibilityAttributes = ['aria-label', 'aria-labelledby', 'aria-invalid', 'title', 'tabindex'];
    const sharedStyle = `
        :host { display: inline-block; min-width: 0; max-width: 100%; vertical-align: middle; }
        :host([hidden]) { display: none; }
        input { box-sizing: border-box; margin: 0; }
        input:focus-visible { outline: 2px solid Highlight; outline-offset: 2px; }
        input:disabled { opacity: .45; }
    `;

    class InputWidget extends HTMLElement {
        #input;

        constructor(markup) {
            super();
            const root = this.attachShadow({ mode: 'open', delegatesFocus: true });
            root.innerHTML = markup;
            this.#input = root.querySelector('input');
            for (const type of ['input', 'change']) {
                this.#input.addEventListener(type, event => {
                    this.reflectInput();
                    if (!event.composed || !event.bubbles) {
                        event.stopPropagation();
                        if (globalThis.pluginCraftJob?.forwardControlEvent) globalThis.pluginCraftJob.forwardControlEvent(this, event);
                        else this.dispatchEvent(new Event(type, { bubbles: true, composed: true }));
                    }
                });
            }
        }

        get input() { return this.#input; }
        get disabled() { return this.hasAttribute('disabled'); }
        set disabled(value) { this.toggleAttribute('disabled', Boolean(value)); }

        connectedCallback() { this.updateAccessibility(); }
        focus(options) { this.input.focus(options); }
        blur() { this.input.blur(); }

        updateAccessibility() {
            const referencedLabel = this.getAttribute('aria-labelledby')?.trim().split(/\s+/)
                .map(id => this.getRootNode().getElementById?.(id)?.textContent.trim())
                .filter(Boolean).join(' ');
            const attributes = {
                'aria-label': referencedLabel || this.getAttribute('aria-label'),
                'aria-invalid': this.getAttribute('aria-invalid') ?? (this.hasAttribute('invalid') ? 'true' : null),
                title: this.getAttribute('title'),
                tabindex: this.getAttribute('tabindex'),
            };
            for (const [name, value] of Object.entries(attributes)) {
                if (value == null) this.input.removeAttribute(name);
                else this.input.setAttribute(name, value);
            }
        }
    }

    class Checkbox extends InputWidget {
        static observedAttributes = ['checked', 'disabled', 'indeterminate', 'invalid', 'value', ...accessibilityAttributes];

        constructor() {
            super(`
                <style>
                    ${sharedStyle}
                    label { display: inline-flex; max-width: 100%; align-items: center; gap: .5em; overflow-wrap: anywhere; }
                    input { flex: none; accent-color: #b3b3b3; }
                </style>
                <label><input type="checkbox" part="input"><slot></slot></label>
            `);
        }

        get checked() { return this.input.checked; }
        set checked(value) { this.toggleAttribute('checked', Boolean(value)); }
        get indeterminate() { return this.input.indeterminate; }
        set indeterminate(value) { this.toggleAttribute('indeterminate', Boolean(value)); }
        get invalid() { return this.hasAttribute('invalid'); }
        set invalid(value) { this.toggleAttribute('invalid', Boolean(value)); }
        get value() { return this.input.value; }
        set value(value) { this.setAttribute('value', String(value)); }

        attributeChangedCallback(name, oldValue, value) {
            if (name === 'checked' || name === 'disabled' || name === 'indeterminate') {
                this.input[name] = value != null;
            } else if (name === 'value') {
                if (value == null) this.input.removeAttribute(name);
                else this.input.setAttribute(name, value);
            } else {
                this.updateAccessibility();
            }
        }

        click() {
            if (globalThis.pluginCraftJob?.withProgrammaticControlActivation) {
                return globalThis.pluginCraftJob.withProgrammaticControlActivation(() => this.input.click());
            }
            return this.input.click();
        }

        reflectInput() {
            this.toggleAttribute('checked', this.checked);
            this.toggleAttribute('indeterminate', this.indeterminate);
        }
    }

    class Slider extends InputWidget {
        static observedAttributes = ['min', 'max', 'step', 'value', 'disabled', 'label', 'show-value', 'value-label', 'aria-valuetext', ...accessibilityAttributes];

        #label;
        #value;

        constructor() {
            super(`
                <style>
                    ${sharedStyle}
                    label { display: block; }
                    .header { display: flex; justify-content: space-between; gap: .5em; }
                    [part="label"] { min-width: 0; overflow-wrap: anywhere; }
                    input {
                        display: block;
                        width: 100%;
                        height: 18px;
                        appearance: none;
                        background: transparent;
                        color: inherit;
                        cursor: pointer;
                    }
                    input::-webkit-slider-runnable-track {
                        height: 2px;
                        background: color-mix(in srgb, currentColor 24%, transparent);
                        border-radius: 1px;
                    }
                    input::-webkit-slider-thumb {
                        -webkit-appearance: none;
                        width: 14px;
                        height: 14px;
                        margin-top: -6px;
                        border: 2px solid currentColor;
                        border-radius: 50%;
                        background: Canvas;
                    }
                    input:disabled { cursor: default; }
                    [part="value"] { white-space: nowrap; font-variant-numeric: tabular-nums; }
                </style>
                <label>
                    <span class="header">
                        <span part="label"><slot name="label"><slot><span id="fallback-label"></span></slot></slot></span>
                        <span part="value" aria-hidden="true"></span>
                    </span>
                    <input type="range" part="input">
                </label>
            `);
            this.#label = this.shadowRoot.getElementById('fallback-label');
            this.#value = this.shadowRoot.querySelector('[part="value"]');
            this.updateValueLabel();
        }

        get value() { return this.input.valueAsNumber; }
        set value(value) { this.setAttribute('value', String(value)); }
        get min() { return Number(this.input.min || 0); }
        set min(value) { this.setAttribute('min', String(value)); }
        get max() { return Number(this.input.max || 100); }
        set max(value) { this.setAttribute('max', String(value)); }
        get step() { return this.input.step === 'any' ? 'any' : Number(this.input.step || 1); }
        set step(value) { this.setAttribute('step', String(value)); }
        get label() { return this.getAttribute('label') ?? ''; }
        set label(value) { this.setAttribute('label', String(value)); }
        get showValue() { return this.getAttribute('show-value') !== 'false'; }
        set showValue(value) { this.setAttribute('show-value', String(Boolean(value))); }
        get valueLabel() { return this.getAttribute('value-label') ?? ''; }
        set valueLabel(value) { this.setAttribute('value-label', String(value)); }

        attributeChangedCallback(name, oldValue, value) {
            switch (name) {
            case 'disabled':
                this.input.disabled = value != null;
                break;
            case 'min':
            case 'max':
            case 'step':
                if (value == null) this.input.removeAttribute(name);
                else this.input.setAttribute(name, value);
                this.input.value = this.getAttribute('value') ?? '';
                this.updateValueLabel();
                break;
            case 'value':
                this.input.value = value ?? '';
                this.updateValueLabel();
                break;
            case 'label':
                this.#label.textContent = this.label;
                break;
            case 'value-label':
            case 'show-value':
            case 'aria-valuetext':
                this.updateValueLabel();
                break;
            default:
                this.updateAccessibility();
            }
        }

        updateValueLabel() {
            const text = `${this.input.value}${this.valueLabel}`;
            this.#value.textContent = text;
            this.#value.hidden = !this.showValue;
            const accessibleText = this.getAttribute('aria-valuetext') ?? (this.valueLabel ? text : null);
            if (accessibleText == null) this.input.removeAttribute('aria-valuetext');
            else this.input.setAttribute('aria-valuetext', accessibleText);
        }

        reflectInput() { this.setAttribute('value', this.input.value); }
    }

    if (!customElements.get('sp-checkbox')) customElements.define('sp-checkbox', Checkbox);
    if (!customElements.get('sp-slider')) customElements.define('sp-slider', Slider);
})();
