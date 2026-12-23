// SPDX-License-Identifier: MIT
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');
const root = path.join(__dirname, '..');
const layout = fs.readFileSync(path.join(root, 'templates/layouts/default.html.ep'), 'utf8');
const hash = 'a83f21c91234567890ab';
const base = '/static/_assets/' + hash;
const themeScript = layout.match(/<script>\s*function addStyleSheet\([\s\S]*?<\/script>/)[0]
  .slice('<script>'.length, -'</script>'.length).replace('<%=$asset_base%>', base);
const registerScript = layout.match(/<script>\s*if \('serviceWorker' in navigator\)[\s\S]*?<\/script>/)[0]
  .slice('<script>'.length, -'</script>'.length).replace('<%= $av %>', hash);
const actions = fs.readFileSync(path.join(root, 'public/static/js/travelynx-actions.js'), 'utf8');
const setTheme = actions.match(/function setTheme\(theme\) \{[\s\S]*?\n\}/)[0];
let href = base + '/css/light.min.css', writes = 0, selected = null, theme = 'light', dark = true, registration = null;
const link = {getAttribute: () => href, set href(value) { href = value; writes++; }};
const context = vm.createContext({document: {
  getElementById: () => link, documentElement: {setAttribute: (_, v) => { selected = v; }}
}, localStorage: {getItem: () => theme, setItem: (key, v) => { if (key === "theme") theme = v; }},
window: {matchMedia: () => ({matches: dark}), addEventListener: (_, cb) => cb()},
navigator: {serviceWorker: {register: url => { registration = url; }}}});
vm.runInContext(themeScript, context);
assert.equal(writes, 0, 'matching CSS URL is not reassigned');
assert.equal(selected, 'light');
vm.runInContext(setTheme + '\nsetTheme("dark");', context);
assert.equal(href, base + '/css/dark.min.css');
assert.equal(selected, 'dark');
vm.runInContext('setTheme("default");', context);
assert.equal(href, base + '/css/dark.min.css');
assert.equal(writes, 1, 'already selected system theme does not reload CSS');
dark = false;
vm.runInContext('setTheme("default");', context);
assert.equal(href, base + '/css/light.min.css');
assert.equal(selected, 'light');
vm.runInContext(registerScript, context);
assert.equal(registration, '/service-worker.js?v=' + hash);
console.log('Asset client: 9 theme and registration checks passed');
