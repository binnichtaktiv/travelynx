// SPDX-License-Identifier: AGPL-3.0-or-later
// Loaded only on the history page. Poll a queued/running job while visible,
// then stop completely. No polling for already finished or absent jobs.
document.addEventListener('DOMContentLoaded', function () {
	const root = document.getElementById('osm-job-status');
	if (!root || !root.dataset.url) return;

	let timer;
	let pending = false;
	let stopped = false;
	let lastHtml = root.innerHTML.trim();
	const statuses = ['none', 'queued', 'running', 'done', 'failed'];

	function active() {
		return ['queued', 'running'].includes(root.dataset.status);
	}

	function schedule(delay) {
		clearTimeout(timer);
		if (!stopped && active() && !document.hidden) timer = setTimeout(poll, delay);
	}

	async function poll() {
		if (pending || stopped || !active() || document.hidden) return;
		pending = true;
		let delay = 2000;
		const abort = new AbortController();
		const deadline = setTimeout(function () { abort.abort(); }, 10000);
		try {
			const response = await fetch(root.dataset.url, {
				credentials: 'same-origin', cache: 'no-store',
				headers: {Accept: 'application/json'}, signal: abort.signal
			});
			if (response.redirected || response.status === 401 || response.status === 403) {
				stopped = true;
				return;
			}
			if (!response.ok) throw new Error('Status unavailable');
			const result = await response.json();
			if (!statuses.includes(result.status) || typeof result.html !== 'string')
				throw new Error('Invalid status response');
			const html = result.html.trim();
			if (html !== lastHtml) {
				const focused = root.contains(document.activeElement) && document.activeElement.href;
				root.innerHTML = html;
				lastHtml = html;
				if (focused) {
					const replacement = Array.from(root.querySelectorAll('a')).find(a => a.href === focused);
					if (replacement) replacement.focus({preventScroll: true});
				}
			}
			root.dataset.status = result.status;
			if (!active()) {
				const notice = document.getElementById('osm-started-notice');
				if (notice) notice.remove();
			}
		} catch (_) {
			// A temporary network error must not clear the last valid result.
			delay = 15000;
		} finally {
			clearTimeout(deadline);
			pending = false;
			schedule(delay);
		}
	}

	document.addEventListener('visibilitychange', function () {
		clearTimeout(timer);
		if (!document.hidden && active()) poll();
	});
	schedule(2000);
});
