#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Offline catalog and browser localization consistency tests."""

import json
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]
LOCALES = ROOT / "share/locales"


def catalog(path):
    result = {}
    for key, value in re.findall(
        r'^msgid ("[^\n]*")\nmsgstr ("[^\n]*")', path.read_text(), re.M
    ):
        key, value = json.loads(key), json.loads(value)
        if key in result:
            raise AssertionError(f"Duplicate translation key: {path.name}: {key}")
        if key:
            result[key] = value
    return result


class LocalizationTest(unittest.TestCase):
    def setUp(self):
        self.de = catalog(LOCALES / "de_DE.po")
        self.en = catalog(LOCALES / "en_US.po")

    def test_supported_catalogs(self):
        self.assertEqual({p.name for p in LOCALES.glob("*.po")}, {"de_DE.po", "en_US.po"})
        self.assertEqual(self.de.keys(), self.en.keys())
        self.assertEqual(self.de.keys(), catalog(LOCALES / "template.pot").keys())
        self.assertTrue(all(self.de.values()))
        self.assertTrue(all(self.en.values()))

    def test_train_line_label_has_no_parentheses(self):
        self.assertEqual(self.de["ui.journey-overview.line"], "Linie")
        self.assertEqual(self.en["ui.journey-overview.line"], "Line")

    def test_placeholder_parity(self):
        for key in self.de:
            if key.startswith(("ui.", "mail.")):
                self.assertEqual(self.de[key].count("%s"), self.en[key].count("%s"), key)

    def test_literal_keys_exist(self):
        for folder, pattern in [("templates", "*.ep"), ("lib", "*.pm")]:
            for path in (ROOT / folder).rglob(pattern):
                for key in re.findall(r"\bL\(\s*'([^']+)'\s*\)", path.read_text()):
                    if not key.endswith("."):
                        self.assertIn(key, self.en, f"{path}: {key}")

    def test_browser_source_and_minified_keys(self):
        for filename in ("travelynx-actions", "geolocation"):
            js = ROOT / "public/static/js"

            def keys(path):
                return set(re.findall(r"tlxText\(['\"]([^'\"]+)['\"]", path.read_text()))

            source_keys = keys(js / (filename + ".js"))
            self.assertEqual(source_keys, keys(js / (filename + ".min.js")))
            for key in source_keys:
                self.assertIn("ui.js." + key, self.en)

    def test_us_spelling(self):
        for text in self.en.values():
            self.assertNotRegex(text, r"(?i)\b(?:cancelled|travelling|travelled|colour|favourite|centre|licence|behaviour)\b")


if __name__ == "__main__":
    unittest.main()
