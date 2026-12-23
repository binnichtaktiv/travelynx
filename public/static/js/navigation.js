/* Prefer the previous in-app GET page. Always have a normal link fallback,
 * including direct launches, POST responses and installations without storage. */
(function () {
    "use strict";
    const key = "tlx-navigation-pending";
    const stateKey = "tlxInAppBack";
    const main = document.querySelector("main[data-navigation-get]");
    const back = document.querySelector("[data-navigation-back]");
    if (!main) return;

    // Exclude API actions, downloads and credential/token paths. Only
    // ordinary HTML links are eligible; query links use the static fallback.
    const safePaths = [
        /^\/$/,
        /^\/account(?:\/(?:name|mail|password|language|privacy|profile|social(?:\/[a-z_-]+)?|hooks|insight|traewelling|select_backend))?$/,
        /^\/history(?:\/(?:\d{4}(?:\/(?:\d{1,2}|review))?|map|commute|sorted))?$/,
        /^\/journey\/(?:\d+(?:\/route-correction)?|add|comment|visibility)$/,
        /^\/(?:checkin\/add|s\/[^/]+|cancelled|fgr|about|legend|changelog|api)$/,
        /^\/p\/[a-zA-Z0-9_-]+(?:\/j\/\d+)?$/,
        /^\/status\/[a-zA-Z0-9_-]+$/
    ];
    const safePage = path => safePaths.some(pattern => pattern.test(path));

    let pending = null;
    const canTrack = main.dataset.navigationGet === "1" && safePage(location.pathname) &&
        ![...new URL(location.href).searchParams.keys()].some(key => /token|secret|password|signature|share/i.test(key));
    try {
        const previous = JSON.parse(sessionStorage.getItem(key) || "null");
        sessionStorage.removeItem(key);
        const navigation = performance.getEntriesByType("navigation")[0];
        if (canTrack && previous && navigation?.type === "navigate" &&
            previous.path === location.pathname && !location.search &&
            Date.now() >= previous.at && Date.now() - previous.at < 30000) {
            history.replaceState({...history.state, [stateKey]: true}, "");
        }
    } catch (error) {
        // Storage or history can be unavailable in private browsing.
    }

    document.addEventListener("click", event => {
        pending = null;
        if (event.defaultPrevented || event.button !== 0 || event.metaKey ||
            event.ctrlKey || event.shiftKey || event.altKey) return;
        const link = event.target.closest("a[href]");
        if (!link || link.hasAttribute("download") ||
            (link.target && link.target !== "_self")) return;
        if (link === back) {
            if (canTrack && history.state?.[stateKey] && history.length > 1) {
                event.preventDefault();
                history.back();
            }
            return;
        }
        if (!canTrack) return;
        const next = new URL(link.href, location.href);
        if (next.origin !== location.origin || !safePage(next.pathname) ||
            next.search || next.hash || next.pathname === location.pathname) return;
        pending = next.pathname;
    });
    document.addEventListener("submit", () => { pending = null; });
    window.addEventListener("pagehide", () => {
        if (!pending) return;
        try {
            sessionStorage.setItem(key, JSON.stringify({path: pending, at: Date.now()}));
        } catch (error) {
            // The server-rendered link remains usable.
        }
        pending = null;
    });
})();
