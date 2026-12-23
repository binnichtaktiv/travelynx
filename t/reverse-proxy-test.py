"""Offline proxy check regressions; no network or private cookie values."""
# SPDX-License-Identifier: AGPL-3.0-or-later
import contextlib
from email.message import Message
import importlib.util
import io
from pathlib import Path
import unittest
from unittest import mock

spec = importlib.util.spec_from_file_location(
    "proxy", Path(__file__).resolve().parents[1] / "scripts/check-reverse-proxy.py")
proxy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(proxy)


def headers(*pairs):
    result = Message()
    for key, value in pairs:
        result[key] = value
    return result


class ProxyTest(unittest.TestCase):
    def fixtures(self):
        return [
            (301, headers(("Location", "https://train.example/login"))),
            (200, headers(
                ("Cache-Control", "private, no-store"),
                ("Set-Cookie", "theme=dark; Path=/"),
                ("Set-Cookie", "mojolicious=fixture-secret; Path=/; Secure; HttpOnly; SameSite=Lax"),
                ("Strict-Transport-Security", "max-age=31536000"),
                ("X-Frame-Options", "SAMEORIGIN"),
                ("X-Content-Type-Options", "nosniff"),
                ("Referrer-Policy", "strict-origin"))),
            (401, headers(("Cache-Control", "private, no-store"))),
        ]

    def audit(self, replies):
        with mock.patch.object(proxy, "fetch", side_effect=replies) as fetch:
            with contextlib.redirect_stdout(io.StringIO()) as out:
                status = proxy.audit("https://train.example")
            self.assertEqual(fetch.call_count, 3)
        self.assertNotIn("fixture-secret", out.getvalue())
        return status, out.getvalue()

    def test_good_deployment(self):
        status, out = self.audit(self.fixtures())
        self.assertEqual(status, 0)
        self.assertIn("passed", out)
        self.assertNotIn("WARNING", out)

    def test_missing_hsts_is_reported_as_warning(self):
        responses = self.fixtures()
        del responses[1][1]["Strict-Transport-Security"]
        status, out = self.audit(responses)
        self.assertEqual(status, 0)
        self.assertIn("WARNING: Check not passed: HSTS enabled", out)
        self.assertIn("Required checks: passed", out)

    def test_bad_deployment(self):
        responses = self.fixtures()
        responses[0][1].replace_header("Location", "https://other.invalid/login")
        responses[1][1].replace_header("Cache-Control", "public, max-age=60")
        responses[2] = (200, headers())
        status, out = self.audit(responses)
        self.assertEqual(status, 1)
        self.assertIn("Account export", out)
        self.assertIn("ERROR", out)

    def test_insecure_cookie_and_duplicate(self):
        cookie = headers(
            ("Set-Cookie", "mojolicious=fixture-secret; SameSite=None; Domain=example.org; Path=/"),
            ("Set-Cookie", "mojolicious=fixture-secret; Secure; HttpOnly; SameSite=Lax; Path=/"))
        checks = dict(proxy.cookie_checks(cookie))
        for key in ("Secure", "HttpOnly", "SameSite Lax/Strict", "Host-only (no Domain attribute)"):
            self.assertFalse(checks[key])

    def test_tls_failure(self):
        with mock.patch.object(proxy, "fetch", side_effect=[
                (301, headers(("Location", "https://train.example/login"))), OSError("TLS")]):
            with contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertEqual(proxy.audit("https://train.example"), 1)
        self.assertIn("HTTPS connection", out.getvalue())

    def test_no_follow_and_no_credentials(self):
        with mock.patch.object(proxy.http.client, "HTTPSConnection") as ctor:
            conn = ctor.return_value
            conn.getresponse.return_value.status = 302
            conn.getresponse.return_value.headers = headers(("Location", "https://other.invalid"))
            proxy.fetch("https://train.example/login")
            args, kwargs = conn.request.call_args
            self.assertEqual(args, ("GET", "/login"))
            self.assertNotIn("Cookie", kwargs["headers"])
            self.assertNotIn("Authorization", kwargs["headers"])
            self.assertEqual(ctor.call_count, 1)
            conn.close.assert_called_once()


if __name__ == "__main__":
    unittest.main()
