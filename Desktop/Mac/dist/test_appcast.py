#!/usr/bin/env python3
"""Focused tests for Adeck's Sparkle appcast generators."""

import os
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path


DIST = Path(__file__).resolve().parent
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
NS = {"sparkle": SPARKLE_NS}


class AppcastGeneratorTests(unittest.TestCase):
    def generate(
        self,
        channel: str,
        release_repository: str | None = None,
        extra_env: dict[str, str] | None = None,
    ) -> ET.Element:
        with tempfile.TemporaryDirectory() as temporary:
            workdir = Path(temporary)
            seed = DIST / f"appcast_{channel}_seed.xml"
            (workdir / "appcast.xml").write_bytes(seed.read_bytes())
            appcast = ET.parse(workdir / "appcast.xml")
            appcast.find("./channel/link").text = "https://github.com/tbruceyu/adeck"
            appcast.write(workdir / "appcast.xml", encoding="utf-8", xml_declaration=True)
            (workdir / "sign_update.txt").write_text(
                'sparkle:edSignature="test-signature" length="12345"\n',
                encoding="utf-8",
            )
            env = os.environ | {
                "ADECK_BUILD": "9001",
                "ADECK_COMMIT": "abcdef0",
                "ADECK_COMMIT_LONG": "abcdef0123456789abcdef0123456789abcdef01",
            }
            env.pop("ADECK_RELEASE_NOTES_HTML", None)
            env.pop("ADECK_RELEASE_NOTES_HTML_FILE", None)
            if release_repository is not None:
                env["ADECK_RELEASE_REPOSITORY"] = release_repository
            else:
                env.pop("ADECK_RELEASE_REPOSITORY", None)
            if extra_env:
                env.update(extra_env)
            if channel == "stable":
                env["ADECK_VERSION"] = "1.2.3"
            subprocess.run(
                ["python3", str(DIST / f"update_appcast_{'tag' if channel == 'stable' else 'tip'}.py")],
                cwd=workdir,
                env=env,
                check=True,
            )
            return ET.parse(workdir / "appcast_new.xml").getroot()

    def assert_enclosure(
        self,
        root: ET.Element,
        expected_repo: str,
        expected_url: str,
    ) -> None:
        self.assertEqual(
            root.findtext("./channel/link"),
            f"https://github.com/{expected_repo}",
        )
        item = root.find("./channel/item")
        self.assertIsNotNone(item)
        self.assertEqual(item.find("sparkle:version", NS).text, "9001")
        self.assertEqual(item.find("sparkle:minimumSystemVersion", NS).text, "14.0.0")
        enclosure = item.find("enclosure")
        self.assertEqual(enclosure.get("url"), expected_url)
        self.assertEqual(enclosure.get(f"{{{SPARKLE_NS}}}edSignature"), "test-signature")
        self.assertEqual(enclosure.get("length"), "12345")

    def test_stable_feed_defaults_to_official_repository(self) -> None:
        root = self.generate("stable")
        self.assert_enclosure(
            root,
            "tbruceyu/adeck",
            "https://github.com/tbruceyu/adeck/releases/download/v1.2.3/Adeck.zip",
        )

    def test_nightly_feed_defaults_to_official_repository(self) -> None:
        root = self.generate("tip")
        self.assert_enclosure(
            root,
            "tbruceyu/adeck",
            "https://github.com/tbruceyu/adeck/releases/download/nightly/Adeck-nightly.zip",
        )

    def test_standalone_feed_uses_standalone_repository(self) -> None:
        stable_root = self.generate("stable", "tbruceyu/adeck-standalone")
        self.assert_enclosure(
            stable_root,
            "tbruceyu/adeck-standalone",
            "https://github.com/tbruceyu/adeck-standalone/releases/download/v1.2.3/Adeck.zip",
        )
        tip_root = self.generate("tip", "tbruceyu/adeck-standalone")
        self.assert_enclosure(
            tip_root,
            "tbruceyu/adeck-standalone",
            "https://github.com/tbruceyu/adeck-standalone/releases/download/nightly/Adeck-nightly.zip",
        )

    def test_stable_feed_embeds_release_notes_html(self) -> None:
        highlights = "<h2>Highlights</h2><ul><li><strong>SSH</strong>: ControlMaster mux</li></ul>"
        root = self.generate(
            "stable",
            "tbruceyu/adeck-standalone",
            extra_env={"ADECK_RELEASE_NOTES_HTML": highlights},
        )
        description = root.findtext("./channel/item/description") or ""
        self.assertIn("<h2>Highlights</h2>", description)
        self.assertIn("ControlMaster mux", description)

    def test_stable_feed_reads_release_notes_html_file(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            notes_path = Path(temporary) / "notes.html"
            notes_path.write_text("<ul><li>Visual Agent split-pane</li></ul>", encoding="utf-8")
            root = self.generate(
                "stable",
                "tbruceyu/adeck-standalone",
                extra_env={"ADECK_RELEASE_NOTES_HTML_FILE": str(notes_path)},
            )
        description = root.findtext("./channel/item/description") or ""
        self.assertIn("Visual Agent split-pane", description)


if __name__ == "__main__":
    unittest.main()
