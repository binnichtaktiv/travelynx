// SPDX-License-Identifier: AGPL-3.0-or-later
document.addEventListener('DOMContentLoaded', function () {
    const picker = document.getElementById('manual-templates');
    if (!picker) return;
    const cards = Array.from(picker.querySelectorAll('.tlx-manual-template'));
    const toggle = document.getElementById('manual-template-toggle');
    const templateId = document.getElementById('template_id');
    const remove = document.getElementById('delete_journey_template');
    const hint = document.getElementById('manual-template-hint');
    const mobile = window.matchMedia('(max-width: 600px)');
    let selected = cards.find(card => card.dataset.id === templateId.value);
    let expanded = false;

    const refresh = () => {
        // Keep at most three cards in the desktop preview, including the
        // selected card even if it is later in the saved list.
        const preview = cards.slice(0, 3);
        if (selected && !preview.includes(selected)) preview[preview.length - 1] = selected;
        cards.forEach(card => {
            card.setAttribute('aria-pressed', String(card === selected));
            card.hidden = !expanded && (mobile.matches ? card !== selected : !preview.includes(card));
        });
        templateId.value = selected ? selected.dataset.id : '';
        remove.hidden = !selected;
        remove.disabled = !selected;
        hint.hidden = !selected;
        toggle.hidden = !mobile.matches && cards.length <= 3;
        toggle.setAttribute('aria-expanded', String(expanded));
        toggle.querySelector('span').textContent = expanded ? toggle.dataset.collapse
            : selected ? toggle.dataset.switch : toggle.dataset.choose;
    };

    const fields = {
        train: 'train', dep_station: 'dep', arr_station: 'arr', operator: 'operator',
        time_quality: 'quality', route: 'route', comment: 'comment'
    };
    cards.forEach(card => card.addEventListener('click', () => {
        // Deselecting leaves entered data intact, just as choosing "no
        // template" did. Selecting never changes the journey's date or times.
        selected = selected === card ? undefined : card;
        if (selected) {
            for (const [id, key] of Object.entries(fields)) {
                const field = document.getElementById(id);
                const value = selected.dataset[key] || '';
                field.value = id === 'time_quality' && !['actual', 'timetable', 'estimated'].includes(value) ? 'timetable' : value;
            }
            if (selected.dataset.route || selected.dataset.comment) {
                document.querySelector('.tlx-manual-advanced').open = true;
            }
        }
        expanded = false;
        refresh();
        if (card.hidden) toggle.focus();
    }));
    toggle.addEventListener('click', () => {
        expanded = !expanded;
        refresh();
    });
    remove.addEventListener('click', event => {
        if (!selected || !window.confirm(remove.dataset.confirm)) event.preventDefault();
    });
    mobile.addEventListener('change', () => {
        expanded = false;
        refresh();
    });
    // Do not reload fields on initialization: a failed POST may have
    // retained manual changes made after a template was selected.
    refresh();
});
