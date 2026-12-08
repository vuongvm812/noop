"""The `.noopbak` settings whitelist must be the same on both platforms.

Parses the Swift `BackupSettings.whitelist` and the Kotlin `BackupSettingsCodec.WHITELIST` literals and
fails on any difference in keys or JSON kinds.
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SWIFT = ROOT / "Packages/WhoopStore/Sources/WhoopStore/BackupSettings.swift"
KOTLIN = ROOT / "android/app/src/main/java/com/noop/data/BackupSettings.kt"


def block(text: str, opening: str, closing: str) -> str:
    start = text.index(opening) + len(opening)
    body = text[start:text.index(closing, start)]
    return "\n".join(line for line in body.splitlines() if not line.strip().startswith("//"))


def entries(body: str, pattern: str) -> dict:
    found = {}
    for line in filter(str.strip, body.splitlines()):
        match = re.fullmatch(pattern, line.strip())
        if match is None:
            raise AssertionError(f"whitelist line this test cannot read (use a literal key): {line.strip()}")
        key, kind = match.group(1), match.group(2).lower()
        if key in found:
            raise AssertionError(f"duplicate whitelist key: {key}")
        found[key] = kind
    return found


def swift_whitelist() -> dict:
    body = block(SWIFT.read_text(encoding="utf-8"), "public static let whitelist: [String: Kind] = [\n", "\n    ]")
    return entries(body, r'"([^"]+)": \.(int|double|string),')


def kotlin_whitelist() -> dict:
    body = block(KOTLIN.read_text(encoding="utf-8"), "val WHITELIST: Map<String, Kind> = linkedMapOf(\n", "\n    )")
    return entries(body, r'"([^"]+)" to Kind\.(INT|DOUBLE|STRING),')


class BackupSettingsParityTest(unittest.TestCase):
    def test_whitelists_are_identical(self):
        swift, kotlin = swift_whitelist(), kotlin_whitelist()
        self.assertEqual(sorted(set(swift) - set(kotlin)), [], "keys only in the Swift whitelist")
        self.assertEqual(sorted(set(kotlin) - set(swift)), [], "keys only in the Kotlin whitelist")
        self.assertEqual(swift, kotlin, "JSON kinds differ")

    def test_parser_sees_the_lists(self):
        self.assertIn("profile.weightKg", swift_whitelist())
        self.assertIn("journal.catalog", kotlin_whitelist())

    def test_no_secret_looking_key(self):
        secret = re.compile(r"token|password|secret|apikey|api_key|authheader|baseurl", re.IGNORECASE)
        self.assertEqual([k for k in swift_whitelist() if secret.search(k)], [])


if __name__ == "__main__":
    unittest.main()
