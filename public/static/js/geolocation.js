/*
 * Copyright (C) 2020 Birte Kristina Friesel
 *
 * SPDX-License-Identifier: AGPL-3.0-or-later
 */
$(document).ready(function() {
	const getPlaceholder = function() {
		return $('div.geolocation div.progress');
	}
	const showError = function(header, message, code) {
		const errnode = $(document.createElement('div'));
		errnode.attr('class', 'error');
		errnode.text(message);

		const headnode = $(document.createElement('strong'));
		headnode.text(header + ' ');
		errnode.prepend(headnode);

		$('div.geolocation').append(errnode);

		getPlaceholder().remove();
	};

	const processResult = function(data) {
		if (data.error) {
			showError(tlxText("backend-error","Backend error:"), data.error, null);
		} else if (data.candidates.length == 0) {
			showError(tlxText("no-stations","No stations found within 70 km"), '', null);
		} else {
			const res = $(document.createElement('p'));
			$.each(data.candidates, function(i, candidate) {
				let node;

				if (candidate.dbris) {
					const eva = candidate.eva,
						name = candidate.name,
						dbris = candidate.dbris,
						distance = candidate.distance.toFixed(1);
					node = $('<a class="tablerow" href="/s/' + eva + '?dbris=' + dbris + '"><span>' + name + '</span><span class="distance">' + distance + ' km</span></a>');
				} else if (candidate.efa) {
					const eva = candidate.eva,
						name = candidate.name,
						efa = candidate.efa,
						distance = candidate.distance.toFixed(1);

					node = $('<a class="tablerow" href="/s/' + eva + '?efa=' + efa + '"><span>' + name + '</span><span class="distance">' + distance + ' km</span></a>');
				} else if (candidate.hafas) {
					const eva = candidate.eva,
						name = candidate.name,
						hafas = candidate.hafas,
						distance = candidate.distance.toFixed(1);

					node = $('<a class="tablerow" href="/s/' + eva + '?hafas=' + hafas + '"><span>' + name + '</span><span class="distance">' + distance + ' km</span></a>');
				} else if (candidate.motis) {
					const { id, name, motis } = candidate;

					node = $('<a class="tablerow" href="/s/' + id + '?motis=' + motis + '"><span>' + name + '</span></a>');
				} else {
					const eva = candidate.eva,
						name = candidate.name,
						distance = candidate.distance.toFixed(1);

					node = $('<a class="tablerow" href="/s/' + eva + '"><span>' + name + '</span><span class="distance">' + distance + ' km</span></a>');
				}

				node.click(function() {
					$('nav .preloader-wrapper').addClass('active');
				});
				res.append(node);
			});
			getPlaceholder().replaceWith(res);
		}
	};

	const processLocation = function(loc) {
		const backend = $('div.geolocation').data('backend');
		$.post('/geolocation', {lon: loc.coords.longitude, lat: loc.coords.latitude, backend: backend}, processResult);
	};

	const processError = function(error) {
		if (error.code == error.PERMISSION_DENIED) {
			showError(tlxText("location-denied","Location request unavailable."), tlxText("location-permission","Browser permission may be missing or Android Location Services may be disabled."), 'geolocation.error.PERMISSION_DENIED');
		} else if (error.code == error.POSITION_UNAVAILABLE) {
			showError(tlxText("location-failed","Could not determine location"), tlxText("location-unavailable","(Service unavailable)"), 'geolocation.error.POSITION_UNAVAILABLE');
		} else if (error.code == error.TIMEOUT) {
			showError(tlxText("location-failed","Could not determine location"), '(Timeout)', 'geolocation.error.TIMEOUT');
		} else {
			showError(tlxText("location-failed","Could not determine location"), tlxText("location-unknown","(Unknown error)"), 'unknown geolocation.error code');
		}
	};

	const geoLocationButton = $('div.geolocation > .request');
	const recentStops = geoLocationButton.data('recent');
	const getGeoLocation = function() {
		geoLocationButton.replaceWith($('<p class="geolocationhint">' + tlxText("nearby","Nearby stations:") + '</p><div class="progress"><div class="indeterminate"></div></div>'));
		navigator.geolocation.getCurrentPosition(processLocation, processError);
	}

	if (geoLocationButton.length) {
		if (navigator.geolocation) {
			if (navigator.permissions) {
				navigator.permissions.query({ name:'geolocation' }).then(function(value) {
					if (value.state === 'prompt') {
						geoLocationButton.on('click', getGeoLocation);
					} else {
						// User either rejected or granted permission. User wont get prompted and we can show stations/error
						getGeoLocation();
					}
				});
			} else {
				geoLocationButton.on('click', getGeoLocation);
			}
		} else {
			showError(tlxText("location-unsupported","This browser does not support location requests"), '', null);
		}
	}
});
