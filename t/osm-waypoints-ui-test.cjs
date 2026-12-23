// SPDX-License-Identifier: AGPL-3.0-or-later
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const listeners = {};
const list = {
	dataset: {viaLabel: "Via station", viaRemove: "Remove via station %s"},
	children: [],
	querySelector() { return this.children[0].input; },
	appendChild(row) { this.children.push(row); },
	addEventListener(event, fn) { listeners[event] = fn; }
};
let focused, closed = 0, destroyed = 0, dropdowns = 0;
const instances = new Map();
const data = { Bochum: null, Essen: null };
const options = {data, minLength: 3, limit: 50};
function makeRow() {
	const row = {
		input: {value:'', focus() { focused = this; }},
		label: {},
		button: {setAttribute(key, value) { this[key] = value; }, closest() { return row; }},
		querySelector(sel) { return {'input':this.input, 'label':this.label, '.tlx-osm-via-remove':this.button}[sel]; },
		get nextElementSibling() {return list.children[list.children.indexOf(this)+1];},
		get previousElementSibling() {return list.children[list.children.indexOf(this)-1];},
		remove() {list.children.splice(list.children.indexOf(this),1);}
	};
	return row;
}
const init = (input, config) => {
	instances.set(input, {options: config, close() {closed++;}, dropdown: {destroy() {dropdowns++;}}, destroy() {destroyed++;instances.delete(input);}});
};
list.appendChild(makeRow());
init(list.children[0].input, options);
const template = {content:{firstElementChild:{cloneNode:makeRow}}};
const add = {addEventListener(_, fn) { listeners.add = fn; }};
const segment = {
	selectedOptions: [{dataset:{saved:'0', vias:'[]'}}],
	addEventListener(event, fn) { listeners.segment = fn; }
};
const document = {getElementById(id) { return {'osm-via-list':list,'osm-via-template':template,'osm-via-add':add,'segment':segment}[id]; },addEventListener(_,fn){fn();}};
vm.runInNewContext(fs.readFileSync('public/static/js/osm-correction.js','utf8'), {document,M:{Autocomplete:{getInstance:input=>instances.get(input),init}}});
assert.equal(list.children[0].button.disabled,true);
for(let i=1;i<=25;i++) {
	list.children[i-1].input.value='Station '+i;
	listeners.add();
	assert.equal(focused,list.children[i].input);
}
list.children[25].input.value='Station 26';
assert.equal(list.children.length,26);
assert.equal(instances.size,26);
assert.ok([...instances.values()].every(x => x.options.data === data));
const remove = (i) => listeners.click({target:{closest:()=>list.children[i].button}});
remove(0); remove(10); remove(list.children.length-1);
assert.equal(list.children.length,23);
assert.equal(destroyed,3); assert.equal(closed,3); assert.equal(dropdowns,3);
assert.equal(list.children[0].input.value,'Station 2');
assert.equal(list.children[10].input.value,'Station 13');
for (const [i,row] of list.children.entries()) {
	assert.equal(row.input.id,'via-'+i);
	assert.equal(row.label.htmlFor,row.input.id);
	assert.equal(row.label.textContent, "Via station " + (i+1));
	assert.equal(row.button["aria-label"], "Remove via station " + (i+1));
	assert.equal(row.input.required,i===0);
}
while(list.children.length>1) remove(1);
assert.equal(list.children[0].button.disabled,true);
assert.equal(instances.size,1);
remove(0);
assert.equal(list.children.length,1);
console.log('Dynamic waypoint logic: added 25 fields, removed arbitrary fields, preserved input order, reused shared autocomplete data, cleaned up all removed instances.');

segment.selectedOptions = [{dataset:{saved:'1', vias:JSON.stringify(['Dortmund','Gelsenkirchen','Duisburg'])}}];
listeners.segment();
assert.equal(list.children.length,3);
assert.deepEqual(list.children.map(row=>row.input.value),['Dortmund','Gelsenkirchen','Duisburg']);
assert.equal(list.children[0].input.required,false);
assert.equal(instances.size,3);
assert.ok([...instances.values()].every(x => x.options.data === data));
segment.selectedOptions = [{dataset:{saved:'0', vias:'[]'}}];
listeners.segment();
assert.equal(list.children.length,1);
assert.equal(list.children[0].input.value,'');
assert.equal(list.children[0].input.required,true);
assert.equal(instances.size,1);
console.log('Segment switching: restored saved waypoints, fresh segment blank, previous instances destroyed.');
