"""Gradle dependency verification for the signing-key release job (run: python3 -m unittest discover -s .github/workflow-tests).

The release job in ci.yml decodes the signing keystore before running Gradle,
so every dependency Gradle resolves must match a SHA-256 recorded in
android/gradle/verification-metadata.xml. Gradle enforces the file in strict
mode on every build; deleting it or setting a lenient/off verification mode
would silently switch the control off (SEC-12, #480).
"""

import pathlib
import unittest
import xml.etree.ElementTree as ET

ROOT = pathlib.Path(__file__).resolve().parents[2]
METADATA = ROOT / "android" / "gradle" / "verification-metadata.xml"
NS = {"v": "https://schema.gradle.org/dependency-verification"}


class GradleVerification(unittest.TestCase):
    def test_metadata_records_sha256_for_every_artifact(self):
        root = ET.parse(METADATA).getroot()
        self.assertEqual(root.findtext("v:configuration/v:verify-metadata", namespaces=NS), "true")
        self.assertTrue(root.findall("v:components/v:component", NS))
        for component in root.iterfind("v:components/v:component", NS):
            for artifact in component.iterfind("v:artifact", NS):
                with self.subTest(component=component.get("name"), artifact=artifact.get("name")):
                    self.assertIsNotNone(artifact.find("v:sha256", NS))

    def test_verification_mode_is_never_overridden(self):
        sources = [ROOT / "android" / "gradle.properties", *sorted((ROOT / ".github" / "workflows").glob("*.yml"))]
        for source in sources:
            with self.subTest(source=source.relative_to(ROOT)):
                text = source.read_text()
                self.assertNotIn("dependency-verification", text)
                self.assertNotIn("dependency.verification", text)


if __name__ == "__main__":
    unittest.main()
