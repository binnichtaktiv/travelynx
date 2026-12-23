// SPDX-License-Identifier: AGPL-3.0-or-later
document.addEventListener('DOMContentLoaded', function () {
	const list = document.getElementById('osm-via-list');
	const template = document.getElementById('osm-via-template');
	const add = document.getElementById('osm-via-add');
	const segment = document.getElementById('segment');
	if (!list || !template || !add || !segment) return;

	function renumber() {
		const rows = Array.from(list.children);
		rows.forEach(function (row, index) {
			const input = row.querySelector('input');
			const label = row.querySelector('label');
			const remove = row.querySelector('.tlx-osm-via-remove');
			input.id = 'via-' + index;
			input.required = index === 0 && segment.selectedOptions[0].dataset.saved !== '1';
			label.htmlFor = input.id;
			label.textContent = list.dataset.viaLabel + ' ' + (index + 1);
			remove.setAttribute('aria-label', list.dataset.viaRemove.replace('%s', String(index + 1)));
			// Keep at least one editable field.
			remove.disabled = rows.length === 1;
		});
	}

	// Reuse the dataset already loaded by the normal autocomplete endpoint.
	function addRow(value, options) {
		const row = template.content.firstElementChild.cloneNode(true);
		const input = row.querySelector('input');
		input.value = value;
		list.appendChild(row);
		renumber();
		if (options) M.Autocomplete.init(input, options);
		return input;
	}

	function destroyRow(row) {
		const instance = M.Autocomplete.getInstance(row.querySelector('input'));
		if (instance) {
			// Materialize 1.0 does not destroy its underlying dropdown.
			instance.close();
			instance.dropdown.destroy();
			instance.destroy();
		}
		row.remove();
	}

	function autocompleteOptions() {
		const existing = M.Autocomplete.getInstance(list.querySelector('input'));
		return existing && existing.options;
	}

	add.addEventListener('click', function () {
		addRow('', autocompleteOptions()).focus();
	});

	segment.addEventListener('change', function () {
		const options = autocompleteOptions();
		const names = JSON.parse(segment.selectedOptions[0].dataset.vias);
		Array.from(list.children).forEach(destroyRow);
		(names.length ? names : ['']).forEach(function (name) {
			addRow(name, options);
		});
	});

	list.addEventListener('click', function (event) {
		const button = event.target.closest('.tlx-osm-via-remove');
		if (!button || list.children.length <= 1) return;
		const row = button.closest('.tlx-osm-via-row');
		const next = row.nextElementSibling || row.previousElementSibling;
		destroyRow(row);
		renumber();
		next.querySelector('input').focus();
	});

	renumber();
});
