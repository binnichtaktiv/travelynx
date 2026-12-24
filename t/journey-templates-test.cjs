// SPDX-License-Identifier: AGPL-3.0-or-later
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const source = fs.readFileSync('public/static/js/journey-templates.js', 'utf8');

function fixture({mobile = false, picked = '', count = 5} = {}) {
    let focused, allowDelete = false, confirmationCount = 0;
    function element(dataset = {}) {
        return {
            dataset, hidden: false, disabled: false, value: '', attributes: {},
            listeners: {},
            addEventListener(name, fn) { this.listeners[name] = fn; },
            setAttribute(name, value) { this.attributes[name] = value; },
            focus() { focused = this; },
            click() {
                let prevented = false;
                this.listeners.click({preventDefault() { prevented = true; }});
                return prevented;
            }
        };
    }
    const cards = Array.from({length: count}, (_, i) => element({
        id: String(i + 1), train: 'RE 6 ' + (100 + i), dep: 'Dortmund Hbf',
        arr: 'Essen Hbf', operator: 'Example operator', quality: 'actual',
        route: i === 4 ? 'Bochum Hbf' : '', comment: i === 4 ? 'Example comment' : ''
    }));
    const nodes = {
        'manual-templates': {querySelectorAll: () => cards},
        'template_id': {value: picked},
        'delete_journey_template': element({confirm: 'Delete this template?'}),
        'manual-template-hint': element(),
        'manual-template-toggle': element({choose: 'Choose', switch: 'Switch', collapse: 'Collapse'})
    };
    const caption = {};
    nodes['manual-template-toggle'].querySelector = () => caption;
    const fieldIds = ['train', 'dep_station', 'arr_station', 'operator', 'time_quality',
        'route', 'comment', 'journey_date', 'departure_time', 'arrival_time',
        'sched_departure', 'rt_departure', 'sched_arrival', 'rt_arrival'];
    fieldIds.forEach(id => nodes[id] = {value: 'entered ' + id});
    const advanced = {open: false};
    const media = {matches: mobile, addEventListener(name, fn) { this.change = fn; }};
    const document = {
        getElementById: id => nodes[id],
        querySelector: () => advanced,
        addEventListener: (name, fn) => fn()
    };
    const window = {
        matchMedia: () => media,
        confirm(message) {
            assert.equal(message, 'Delete this template?');
            confirmationCount++;
            return allowDelete;
        }
    };
    vm.runInNewContext(source, {document, window});
    return {
        cards, nodes, caption, advanced, media, fieldIds,
        visible: () => cards.filter(c => !c.hidden).map(c => c.dataset.id),
        focused: () => focused,
        confirmCount: () => confirmationCount,
        approve: () => allowDelete = true
    };
}
const f = fixture();
const {cards, nodes, caption, advanced, media} = f;
const toggle = nodes['manual-template-toggle'];
const remove = nodes['delete_journey_template'];
assert.deepEqual(f.visible(), ['1', '2', '3']);
assert.equal(remove.hidden, true);
assert.equal(remove.disabled, true);
assert.equal(caption.textContent, 'Choose');
assert.equal(nodes.train.value, 'entered train', 'initialization must not overwrite edits');
toggle.click();
assert.deepEqual(f.visible(), ['1', '2', '3', '4', '5']);
assert.equal(toggle.attributes['aria-expanded'], 'true');
cards[4].click();
assert.deepEqual(f.visible(), ['1', '2', '5'], 'collapsed desktop list retains selected template');
assert.equal(cards[4].attributes['aria-pressed'], 'true');
assert.equal(nodes.template_id.value, '5');
assert.equal(nodes.train.value, 'RE 6 104');
assert.equal(nodes.dep_station.value, 'Dortmund Hbf');
assert.equal(nodes.arr_station.value, 'Essen Hbf');
assert.equal(nodes.operator.value, 'Example operator');
assert.equal(nodes.time_quality.value, 'actual');
assert.equal(nodes.route.value, 'Bochum Hbf');
assert.equal(nodes.comment.value, 'Example comment');
assert.equal(advanced.open, true);
for (const id of f.fieldIds.slice(7)) assert.equal(nodes[id].value, 'entered ' + id, 'preserve ' + id);
assert.equal(remove.hidden, false);
assert.equal(remove.disabled, false);
assert.equal(remove.click(), true, 'cancel prevents deletion');
f.approve();
assert.equal(remove.click(), false, 'confirmed deletion can submit');
assert.equal(f.confirmCount(), 2);

media.matches = true;
media.change();
assert.deepEqual(f.visible(), ['5']);
assert.equal(caption.textContent, 'Switch');
toggle.click();
assert.deepEqual(f.visible(), ['1', '2', '3', '4', '5']);
cards[1].click();
assert.deepEqual(f.visible(), ['2']);
assert.equal(nodes.template_id.value, '2');
assert.equal(nodes.route.value, '', 'the new template replaces the previous route');
cards[1].click();
assert.deepEqual(f.visible(), []);
assert.equal(f.focused(), toggle, 'focus stays accessible when a selected card is hidden');
assert.equal(remove.disabled, true);
assert.equal(nodes.template_id.value, '');
assert.equal(nodes.train.value, 'RE 6 101', 'deselection does not erase the form');

const restored = fixture({mobile: true, picked: '4', count: 20});
assert.deepEqual(restored.visible(), ['4']);
assert.equal(restored.nodes.train.value, 'entered train', 'rendered validation errors retain user edits');
restored.nodes['manual-template-toggle'].click();
assert.equal(restored.visible().length, 20, 'every saved template remains reachable');
const short = fixture({count: 3});
assert.equal(short.nodes['manual-template-toggle'].hidden, true);
assert.deepEqual(short.visible(), ['1', '2', '3']);
console.log('Journey templates: desktop/mobile selection, 20 templates, retained times and edited fields, deletion confirmation passed.');
