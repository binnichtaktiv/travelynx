#!/usr/bin/env python3
"""Check an HTTPS Travelynx deployment without cookies, login or writes."""
# SPDX-License-Identifier: AGPL-3.0-or-later
import argparse
import http.client
from http.cookies import SimpleCookie, CookieError
import ssl
import sys
from urllib.parse import urlsplit, urljoin


def fetch(url):
    endpoint = urlsplit(url)
    connection = (http.client.HTTPSConnection(endpoint.hostname, endpoint.port,
                                            timeout=15, context=ssl.create_default_context())
                  if endpoint.scheme == "https"
                  else http.client.HTTPConnection(endpoint.hostname, endpoint.port, timeout=15))
    try:
        # Never submit credentials, follow redirects, or persist cookies.
        connection.request("GET", endpoint.path or "/", headers={
            "User-Agent": "travelynx-proxy-check/1", "Cache-Control": "no-cache"})
        response = connection.getresponse()
        return response.status, response.headers
    finally:
        connection.close()


def cookie_checks(headers):
    sessions = []
    for value in headers.get_all("Set-Cookie", []):
        try:
            cookie = SimpleCookie()
            cookie.load(value)
        except CookieError:
            continue
        if "mojolicious" in cookie:
            sessions.append(cookie["mojolicious"])
    # Do not print or return cookie values.
    if not sessions:
        return [("Session cookie present", False)]
    return [
        ("Session cookie present", True),
        ("Secure", all(c["secure"] for c in sessions)),
        ("HttpOnly", all(c["httponly"] for c in sessions)),
        ("SameSite Lax/Strict", all(c["samesite"].lower() in ("lax", "strict") for c in sessions)),
        ("Host-only (no Domain attribute)", all(not c["domain"] for c in sessions)),
        ("Path /", all(c["path"] == "/" for c in sessions)),
    ]


def private_cache(headers):
    # no-store is essential; private alone still allows browser caching.
    values = ",".join(headers.get_all("Cache-Control", [])).lower().split(",")
    return "no-store" in {v.strip() for v in values}


def https_redirect(status, headers, http_url, origin):
    try:
        target = urlsplit(urljoin(http_url, headers.get("Location", "")))
        expected = urlsplit(origin)
        return (status in (301, 302, 307, 308) and target.scheme == "https"
                and target.hostname == expected.hostname
                and (target.port or 443) == (expected.port or 443)
                and target.username is None and target.password is None)
    except ValueError:
        return False


def hsts_enabled(headers):
    for part in headers.get("Strict-Transport-Security", "").split(";"):
        key, sep, value = part.strip().partition("=")
        if sep and key.lower() == "max-age":
            return value.isdecimal() and int(value) > 0
    return False


def frame_protected(headers):
    if headers.get("X-Frame-Options", "").upper() in ("DENY", "SAMEORIGIN"):
        return True
    csp = headers.get("Content-Security-Policy", "").lower()
    return any(p.strip() in ("frame-ancestors 'none'", "frame-ancestors 'self'")
               for p in csp.split(";"))


def audit(origin):
    endpoint = urlsplit(origin)
    # HTTP always uses the ordinary port 80. The HTTPS origin can use a
    # non-default port, e.g. for a deliberately published test instance.
    host = endpoint.hostname
    if ":" in host:
        host = f"[{host}]"
    http_url = f"http://{host}/login"
    failures = 0

    def report(label, success, advisory=False):
        nonlocal failures
        if success:
            print(f"OK: {label}")
        elif advisory:
            print(f"WARNING: Check not passed: {label}")
        else:
            print(f"ERROR: {label}")
            failures += 1

    try:
        status, headers = fetch(http_url)
        report("HTTP redirects to the same HTTPS host",
               https_redirect(status, headers, http_url, origin))
        report("No session cookie over HTTP",
               not any(v.split(";", 1)[0].strip().lower().startswith("mojolicious=")
                       for v in headers.get_all("Set-Cookie", [])))
    except (OSError, http.client.HTTPException):
        # A closed HTTP port is acceptable, but cannot prove a redirect.
        report("HTTP port unreachable; redirect could not be verified", False, advisory=True)

    try:
        status, headers = fetch(origin + "/login")
    except (OSError, http.client.HTTPException):
        report("HTTPS connection with valid certificate", False)
        return 1
    report("HTTPS connection with valid certificate", True)
    report("Login page returns HTTP 200", status == 200)
    for label, success in cookie_checks(headers):
        report(label, success)
    report("Login: Cache-Control no-store", private_cache(headers))
    report("HSTS enabled", hsts_enabled(headers), advisory=True)
    report("X-Content-Type-Options nosniff",
           headers.get("X-Content-Type-Options", "").lower() == "nosniff", advisory=True)
    report("Frame protection (X-Frame-Options or CSP)",
           frame_protected(headers), advisory=True)
    report("Referrer-Policy set", bool(headers.get("Referrer-Policy")), advisory=True)
    try:
        status, headers = fetch(origin + "/account/export")
        report("Private account export denied without login", status in (401, 403))
        report("Account export: Cache-Control no-store", private_cache(headers))
    except (OSError, http.client.HTTPException):
        report("Account export can be checked", False)
    print("Required checks:", "passed" if not failures else f"{failures} failure(s)")
    return int(bool(failures))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("origin", help="HTTPS base URL, e.g. https://train.example.org")
    args = parser.parse_args()
    try:
        endpoint = urlsplit(args.origin)
        port = endpoint.port
        if (endpoint.scheme != "https" or not endpoint.hostname or endpoint.username is not None
                or endpoint.password is not None or endpoint.path not in ("", "/")
                or endpoint.query or endpoint.fragment or port == 0):
            raise ValueError
    except ValueError:
        parser.error("Use an HTTPS origin without a path, query or credentials")
    return audit(args.origin.rstrip("/"))


if __name__ == "__main__":
    sys.exit(main())
