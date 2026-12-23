// SPDX-License-Identifier: MIT
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const source = fs.readFileSync(path.join(__dirname, '../public/static/js/navigation.js'), 'utf8');
const data = new Map();
const origin = 'https://example.invalid';
function page(pathname, {get = true, storage = true, type = 'navigate', state = null, backHref = '/history'} = {}) {
    const location = new URL(pathname, origin);
    const handlers = {};
    let backCalls = 0;
    const history = {
        state, length: 5,
        replaceState(value) { this.state = value; },
        back() { backCalls++; }
    };
    const anchor = (href, attrs = {}) => ({
        href: new URL(href, origin).href, target: attrs.target || '',
        hasAttribute: key => key in attrs
    });
    const back = anchor(backHref);
    vm.runInNewContext(source, {
        URL, location, history,
        document: {
            querySelector: selector => selector === '[data-navigation-back]' ? back : {dataset: {navigationGet: get ? '1' : '0'}},
            addEventListener: (key, fn) => { handlers[key] = fn; }
        },
        window: {addEventListener: (key, fn) => { handlers[key] = fn; }},
        performance: {getEntriesByType: () => [{type}]},
        sessionStorage: {
            getItem(key) { if (!storage) throw Error('Disabled'); return data.get(key); },
            removeItem: key => data.delete(key),
            setItem(key, value) { if (!storage) throw Error('Disabled'); data.set(key, value); }
        }
    });
    return {
        history,
        click(link, flags = {}) {
            let prevented = false;
            handlers.click({button: 0, target: {closest: () => link}, preventDefault() { prevented = true; }, ...flags});
            return prevented;
        },
        anchor, back, calls: () => backCalls,
        leave() { handlers.pagehide(); }
    };
}
let p = page('/history/2026');
assert.equal(p.click(p.anchor('/journey/42')), false);
p.leave();
p = page('/journey/42');
assert.equal(p.history.state.tlxInAppBack, true);
assert.equal(p.click(p.back), true);
assert.equal(p.calls(), 1);
assert.equal(data.size, 0);
p = page('/journey/42');
assert.equal(p.click(p.back), false, 'direct launch uses normal fallback');
p = page('/account/insight', {storage: false});
assert.equal(p.click(p.back), false, 'disabled storage uses fallback');
p = page('/journey/edit', {get: false, state: {tlxInAppBack: true}});
assert.equal(p.click(p.back), false, 'POST response does not use history.back');
for (const [url, attrs, flags] of [
    ['https://foreign.invalid/history', {}, {}],
    ['/recover/42/secret', {}, {}],
    ['/history/2026?filter=ICE', {}, {}],
    ['/history/2026', {download: ''}, {}],
    ['/history/2026', {target: '_blank'}, {}],
    ['/history/2026', {}, {ctrlKey: true}],
    ['/history/2026', {}, {defaultPrevented: true}],
]) {
    p = page('/account');
    p.click(p.anchor(url, attrs), flags);
    p.leave();
    assert.equal(data.size, 0, 'not an ordinary internal GET: ' + url);
}
p = page('/history/2026');
p.click(p.anchor('/journey/42'));
p.leave();
p = page('/account');
assert.equal(p.history.state, null, 'unexpected destination does not gain history state');
p = page('/history/2026');
p.click(p.anchor('/journey/42'));
p.leave();
p = page('/journey/42', {type: 'reload'});
assert.equal(p.history.state, null, 'reload does not gain history state');
for (const source of ['connect_from', 'repeat_from']) {
    p = page('/journey/42');
    p.click(p.anchor('/journey/add?' + source + '=42'));
    p.leave();
    assert.equal(data.size, 0, 'query form uses the explicit server return link');
    p = page('/journey/add?' + source + '=42', {backHref: '/journey/42'});
    assert.equal(p.click(p.back), false, 'source journey remains the normal link target');
    assert.equal(p.back.href, origin + '/journey/42');
    p = page('/journey/add', {get: false, backHref: '/journey/42'});
    assert.equal(p.click(p.back), false, 'template POST response uses source journey link');
    assert.equal(p.calls(), 0);
}
p = page('/account?token=secret');
p.click(p.anchor('/history'));
p.leave();
assert.equal(data.size, 0, 'credential contexts are excluded');
console.log('Navigation: internal history, direct-entry fallback, POST and unsafe-link checks passed');
