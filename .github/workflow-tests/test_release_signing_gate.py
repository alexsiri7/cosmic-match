"""Release builds fail without android/key.properties (run: python3 -m unittest discover -s .github/workflow-tests).

A release build used to fall back silently to the debug signing config when
key.properties was absent, shipping a debug-signed artifact (SEC-13, #481).
CI always writes key.properties before its release builds, so it never
exercises the missing-file path; these checks guard the build script instead.
"""

import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
BUILD_SCRIPT = ROOT / "android" / "app" / "build.gradle.kts"


def block_after(text, opener):
    """Return the brace-delimited body that follows the first match of opener."""
    match = re.search(opener, text)
    if match is None:
        return None
    start = text.index("{", match.end() - 1)
    depth = 0
    for i in range(start, len(text)):
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                return text[start + 1 : i]
    return None


class ReleaseSigningGate(unittest.TestCase):
    def setUp(self):
        self.script = BUILD_SCRIPT.read_text()

    def test_release_build_type_always_uses_release_signing(self):
        build_types = block_after(self.script, r"\bbuildTypes\s*\{")
        self.assertIsNotNone(build_types)
        release = block_after(build_types, r"\brelease\s*\{")
        self.assertIsNotNone(release)
        assignments = re.findall(r"^\s*signingConfig\s*=\s*(.+)$", release, re.MULTILINE)
        self.assertEqual(assignments, ['signingConfigs.getByName("release")'])
        self.assertNotIn('getByName("debug")', self.script)

    def test_pre_release_build_fails_without_key_properties(self):
        gate = block_after(self.script, r'tasks\.matching\s*\{\s*it\.name\s*==\s*"preReleaseBuild"\s*\}\.configureEach\s*\{')
        self.assertIsNotNone(gate, "preReleaseBuild key.properties gate is missing")
        self.assertRegex(gate, r"=\s*keyPropertiesFile\b")
        do_first = block_after(gate, r"\bdoFirst\s*\{")
        self.assertIsNotNone(do_first)
        self.assertRegex(do_first, r"if\s*\(\s*!\s*\w+\.exists\(\)\s*\)\s*\{\s*throw\s+GradleException\(")


if __name__ == "__main__":
    unittest.main()
