/* SPDX-License-Identifier: AGPL-3.0-or-later */
/* Journey markers for the existing Leaflet map. */
(function () {
    'use strict';

    const labels = {
        start: tlxText("map-start",tlxText("map-start","Start")),
        stop: tlxText("map-stop","Intermediate stop"),
        end: tlxText("map-end","Destination"),
        now: tlxText("map-now","Estimated train position")
    };

    function valid(latlon) {
        return Array.isArray(latlon) && latlon.length === 2 &&
            latlon.every(v => v !== null && v !== undefined && v !== '' &&
                Number.isFinite(Number(v))) &&
            Math.abs(latlon[0]) <= 90 && Math.abs(latlon[1]) <= 180;
    }

    function icon(item) {
        const node = document.createElement('span');
        node.className = 'tlx-map-symbol is-' + item.kind;
        node.setAttribute('aria-hidden', 'true');
        if (item.kind === 'start' || item.kind === 'now') {
            const glyph = document.createElement('i');
            glyph.className = 'material-icons';
            if (item.kind === 'start') {
                glyph.textContent = Number.isFinite(item.bearing) ? 'navigation' : 'radio_button_checked';
                if (Number.isFinite(item.bearing)) {
                    glyph.style.transform = 'rotate(' + item.bearing + 'deg)';
                }
            } else {
                glyph.textContent = 'directions_railway';
            }
            node.appendChild(glyph);
        } else if (item.kind === 'end') {
            const flag = document.createElement('span');
            flag.className = 'tlx-map-flag';
            node.appendChild(flag);
        }
        return node;
    }

    function popup(items) {
        const content = document.createElement('div');
        content.className = 'tlx-map-popup';
        for (const item of items) {
            const row = document.createElement('div');
            const title = document.createElement('strong');
            title.textContent = labels[item.kind] || '';
            if (title.textContent) {
                row.appendChild(title);
            }
            const name = document.createElement('div');
            name.textContent = item.name || '';
            row.appendChild(name);
            content.appendChild(row);
        }
        return content;
    }

    function add(map, stops, positions) {
        const byLocation = new Map();
        const items = (stops || []).concat((positions || []).map(position => ({
            kind: 'now', latlon: position[0], name: position[1]
        })));

        for (const item of items) {
            if (!labels[item.kind] || !valid(item.latlon) || !item.name) {
                continue;
            }
            // Coincident boarding, alighting or live position: one location,
            // multiple symbols and a combined popup, never hide one behind another.
            const key = item.latlon.map(Number).join(',');
            if (!byLocation.has(key)) {
                byLocation.set(key, []);
            }
            byLocation.get(key).push(item);
        }

        for (const group of byLocation.values()) {
            const distinct = group.filter((item, index) =>
                group.findIndex(other => other.kind === item.kind) === index);
            const primary = distinct.filter(item => item.kind !== 'stop');
            const symbols = primary.length ? primary : distinct;
            const size = primary.length ? 32 : 24;
            const width = size * symbols.length;
            const html = document.createElement('span');
            html.className = 'tlx-map-symbols';
            for (const item of symbols) {
                html.appendChild(icon(item));
            }
            const title = group.map(item => labels[item.kind] + ': ' + item.name).join(' / ');
            L.marker(group[0].latlon, {
                icon: L.divIcon({
                    className: 'tlx-map-marker',
                    html: html,
                    iconSize: [width, size],
                    iconAnchor: [width / 2, size / 2],
                    popupAnchor: [0, -size / 2]
                }),
                title: title,
                zIndexOffset: group.some(item => item.kind === 'now') ? 1000 :
                    (primary.length ? 500 : 0)
            }).bindPopup(popup(group)).addTo(map);
        }
    }

    function addLegacyStations(map, stations) {
        for (const station of stations) {
            if (!valid(station[0]) || !station[1]) {
                continue;
            }
            L.circle(station[0], {
                color: '#f03', opacity: 0.7,
                fillColor: '#f03', fillOpacity: 0.2, radius: 200
            }).bindPopup(popup([{name: station[1]}])).addTo(map);
        }
    }

    window.tlxMapMarkers = {add, addLegacyStations};
})();
