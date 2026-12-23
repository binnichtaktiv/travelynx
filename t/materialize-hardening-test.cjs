// SPDX-License-Identifier: AGPL-3.0-or-later
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

class Element {
    constructor(tag, text = '') { this.tag = tag; this.children = []; this.text = text; }
    appendChild(child) { this.children.push(child); return child; }
    append(...children) { for (const child of children) this.appendChild(child); }
    replaceChildren(...children) { this.children = children; this.text = ''; }
    querySelector(selector) {
        const match = node => selector.startsWith('.') ? node.className === selector.slice(1) : node.tag === selector;
        for (const child of this.children) {
            if (match(child)) return child;
            const found = child.querySelector(selector);
            if (found) return found;
        }
        return null;
    }
    get textContent() { return this.text + this.children.map(child => child.textContent).join(''); }
    set textContent(value) { this.text = String(value); this.children = []; }
    set innerHTML(_) { throw Error('untrusted HTML sink'); }
}
const document = {
    baseURI: 'https://example.invalid/',
    body: new Element('body'),
    createElement: tag => new Element(tag),
    createTextNode: text => new Element('#text', text)
};
const M = {Autocomplete: function(){}, Tooltip: function(){}};
const root = path.join(__dirname, '../public/static/js');
vm.runInNewContext(fs.readFileSync(path.join(root, 'materialize-hardening.js'), 'utf8'),
    {document, M, URL});
const input = new M.Autocomplete();
input._resetAutocomplete = () => input.container.replaceChildren();
input.container = new Element('ul');
input.options = {limit: 50, sortFunction: (a, b) => a.localeCompare(b)};
const label = 'Duis<img src=x onerror=alert(1)>burg & Hbf';
input._renderDropdown({[label]: null, 'Duisburg': null}, 'duis');
assert.equal(input.container.children.length, 2);
const row = input.container.children.find(item => item.textContent === label);
assert.ok(row);
assert.equal(row.querySelector('img'), null);
assert.equal(row.querySelector('.highlight').textContent, 'Duis');
input._highlight('burg', [row]);
assert.equal(row.textContent, label);
assert.equal(row.querySelector('.highlight').textContent, 'burg');
input._renderDropdown({'hasOwnProperty': null}, 'has');
assert.equal(input.container.children[0].textContent, 'hasOwnProperty');
input._renderDropdown({'Duisburg': 'javascript:alert(1)'}, 'duis');
assert.equal(input.container.querySelector('img'), null);
input._renderDropdown({'Duisburg': '/icon.png'}, 'duis');
assert.equal(input.container.querySelector('img').src, 'https://example.invalid/icon.png');
input.options.limit = 1;
input._renderDropdown({'Duisburg': null, 'Duisburg Hbf': null}, 'duis');
assert.equal(input.container.children.length, 1);
input._renderDropdown({'Duisburg': null}, 'duis');
assert.equal(input.container.children.length, 1, 're-render does not consume previous limit');
const tip = new M.Tooltip();
tip.options = {html: label};
tip._appendTooltipEl();
assert.equal(tip.tooltipEl.querySelector('.tooltip-content').textContent, label);
assert.equal(tip.tooltipEl.querySelector('img'), null);
tip.options.html = '<b>updated</b>';
tip._updateTooltipContent();
assert.equal(tip.tooltipEl.querySelector('.tooltip-content').textContent, '<b>updated</b>');
for (const suffix of ['', '.min']) {
    const source = fs.readFileSync(path.join(root, 'travelynx-actions' + suffix + '.js'), 'utf8');
    assert.match(source, /tlxText\(["\']copied["\'],\s*["\'][^"\']*["\']\)\s*\+\s*htmlText\(/);
}
console.log('Materialize autocomplete, tooltip and share toast hardening: OK');
