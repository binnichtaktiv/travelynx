/* SPDX-License-Identifier: AGPL-3.0-or-later
 * Local compatibility patch for bundled Materialize 1.0.0.
 * CVE-2019-11002 / CVE-2019-11003 / CVE-2022-25349.
 * The application treats station labels and tooltip text as plain text.
 * Load synchronously immediately after the vendor bundle.
 */
(function () {
    'use strict';

    function highlight(label, query) {
        const span = document.createElement('span');
        const index = label.toLowerCase().indexOf(query.toLowerCase());
        if (index < 0 || !query.length) {
            span.textContent = label;
            return span;
        }
        const match = document.createElement('span');
        match.className = 'highlight';
        match.textContent = label.slice(index, index + query.length);
        span.append(document.createTextNode(label.slice(0, index)), match,
            document.createTextNode(label.slice(index + query.length)));
        return span;
    }

    // The original implementation concatenates labels into HTML twice
    // (initial rendering and highlighting). Never parse a label as HTML.
    M.Autocomplete.prototype._renderDropdown = function (data, query) {
        this._resetAutocomplete();
        this.count = 0;
        const entries = [];
        for (const key of Object.keys(data)) {
            if (!key.toLowerCase().includes(query)) continue;
            if (this.count >= this.options.limit) break;
            entries.push({key, data: data[key]});
            this.count++;
        }
        if (this.options.sortFunction) {
            entries.sort((a, b) => this.options.sortFunction(
                a.key.toLowerCase(), b.key.toLowerCase(), query.toLowerCase()));
        }
        for (const entry of entries) {
            const row = document.createElement('li');
            if (typeof entry.data === 'string' && entry.data) {
                try {
                    const url = new URL(entry.data, document.baseURI);
                    if (url.protocol === 'https:' || url.protocol === 'http:') {
                        const img = document.createElement('img');
                        img.className = 'right circle';
                        img.src = url.href;
                        row.appendChild(img);
                    }
                } catch (_) {
                    // Ignore a malformed optional image URL.
                }
            }
            row.appendChild(highlight(entry.key, query));
            this.container.appendChild(row);
        }
    };

    // Preserve the internal method for callers outside _renderDropdown.
    M.Autocomplete.prototype._highlight = function (query, item) {
        const row = item[0] || item;
        const label = row.textContent;
        const image = row.querySelector('img');
        row.replaceChildren();
        if (image) row.appendChild(image);
        row.appendChild(highlight(label, query));
    };

    // No application tooltip requires HTML. Apply the same text-only
    // contract to creation and subsequent updates.
    M.Tooltip.prototype._appendTooltipEl = function () {
        const tooltip = document.createElement('div');
        tooltip.className = 'material-tooltip';
        this.tooltipEl = tooltip;
        const content = document.createElement('div');
        content.className = 'tooltip-content';
        content.textContent = this.options.html;
        tooltip.appendChild(content);
        document.body.appendChild(tooltip);
    };
    M.Tooltip.prototype._updateTooltipContent = function () {
        this.tooltipEl.querySelector('.tooltip-content').textContent = this.options.html;
    };
}());
