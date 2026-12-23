// SPDX-License-Identifier: MIT
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const root = path.join(__dirname, '..');
for (const suffix of ['', '.min']) {
  const script = fs.readFileSync(path.join(root, 'public/static/js/travelynx-actions' + suffix + '.js'), 'utf8');
  let posted, removed = 0, shown = 0, toast, forced = 0;
  let document = {};
  const $ = value => {
    if (value === document) return {ready() {}};
    if (value === 'meta[name=csrf-token]') return {
      attr(name) {
        assert.equal(name, 'content');
        return 'masked-session-token';
      }
    };
    return {remove() { removed++; }};
  };
  $.post = (url, data, callback) => { posted = {url, data: {...data}, callback}; return {fail(fn) { posted.fail = fn; }}; };
  const ctx = vm.createContext({document, $, tlxText: (key, fallback) => fallback, M: {toast(options) { toast = options.html; }}});
  vm.runInContext(script, ctx);
  const link = {data() {return undefined;}, hide() {}, after() {}, append() {}, show() {shown++;}};
  for (const action of ['checkin', 'checkout', 'delete', 'undo']) {
    ctx.tvly_run(link, {action, id: 12});
    assert.equal(posted.url, '/action');
    assert.equal(posted.data.action, action);
    assert.equal(posted.data.id, 12);
    assert.equal(posted.data.csrf_token, 'masked-session-token');
    posted.callback({success: 0, error: '<img src=x>'});
    assert.match(toast, /&lt;img src=x&gt;/);
    assert.doesNotMatch(toast, /<img/);
  }
  assert.equal(removed, 4);
  assert.equal(shown, 4);
  ctx.tvly_run(link, {action: "checkout"}, () => forced++);
  posted.fail();
  assert.equal(removed, 5);
  assert.equal(shown, 5);
  assert.equal(forced, 0);
  assert.equal(ctx.htmlText('<b>&"'), '&lt;b&gt;&amp;&quot;');
  console.log('Browser actions' + (suffix || ' (source)') + ': CSRF token and error recovery checked');
}
