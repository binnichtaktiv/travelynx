// SPDX-License-Identifier: AGPL-3.0-or-later
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');
const window = {};
const calls = [];
const document = {
    createElement(tag) {
        return {
            tag, children: [], style: {}, className: '', textContent: '',
            setAttribute() {},
            appendChild(node) { this.children.push(node); },
            set innerHTML(_) { throw Error('untrusted popup HTML'); }
        };
    }
};
function layer(latlon, options) {
    const item = {latlon, options, bindPopup(popup) {this.popup = popup; return this;},
        addTo(map) {calls.push(this); return this;}};
    return item;
}
const L = {marker: layer, circle: layer, divIcon: options => options};
vm.runInNewContext(fs.readFileSync(path.join(__dirname, '../public/static/js/map-markers.js'), 'utf8'),
    {window, L, document, tlxText: (key, fallback) => fallback});
const {add, addLegacyStations} = window.tlxMapMarkers;
const evil = '<img src=x onerror=alert(1)>';
add({}, [
    {kind:'start', latlon:[52,8], name:evil, bearing:90},
    {kind:'end', latlon:[52,9], name:'Ziel'},
    {kind:'stop', latlon:[52,8.5], name:'Mitte'},
    {kind:'stop', latlon:[null,8], name:'Invalid'}
], [[[52,8], 'RE 6'], [[0,0], 'ICE 1'], [[], 'Invalid']]);
assert.equal(calls.length, 4);
const [start, end, stop, zero] = calls;
assert.equal(start.options.icon.html.children[0].children[0].style.transform, 'rotate(90deg)');
assert.equal(start.options.icon.html.children[1].children[0].textContent, 'directions_railway');
assert.equal(start.popup.children.length, 2, 'coincident current position keeps start visible');
assert.equal(start.popup.children[0].children[1].textContent, evil, 'station label is text');
assert.equal(end.options.icon.html.children[0].children[0].className, 'tlx-map-flag');
assert.equal(stop.options.icon.iconSize[0], 24, 'intermediate stop has usable touch target');
assert.equal(zero.latlon[0], 0);
calls.length = 0;
add({}, [
    {kind:'start', latlon:[52,8], bearing:null, name:'Ring'},
    {kind:'end', latlon:[52,8], name:'Ring'}
], []);
assert.equal(calls.length,1, 'coincident endpoints can both be inspected');
assert.equal(calls[0].options.icon.html.children.length,2);
assert.equal(calls[0].options.icon.html.children[0].children[0].textContent, 'radio_button_checked');
calls.length = 0;
addLegacyStations({}, [[[51,8], evil], [null,'Bad']]);
assert.equal(calls.length,1);
assert.equal(calls[0].options.radius,200, 'aggregate map stays unchanged');
assert.equal(calls[0].popup.children[0].children[0].textContent,evil);
console.log('Map marker tests passed');
