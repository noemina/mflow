import base64
import os
import runpy
import subprocess
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch
import xml.etree.ElementTree as ET

import changelog as log


class HistoryTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(temp.name)
        log.output("git", "init", "-q")
        self.folder = Path("changelog.d")
        self.folder.mkdir()
        self.first = self.folder / "a.md"
        self.first.write_text("- One\n- Two\n")
        self.commit()
        log.output("git", "tag", "v1+1")

    def commit(self):
        log.output("git", "add", ".")
        log.output("git", "-c", "user.name=Tester", "-c", "user.email=test@example.org",
                   "-c", "commit.gpgsign=false", "commit", "-qm", "Test")

    def test_first_release_and_rewording(self):
        self.assertEqual(log.notes(None, "HEAD"), "- One\n- Two")
        self.first.write_text("- One\n- Last\n")
        self.commit()
        self.first.write_text("- Local\n")
        self.assertEqual(log.notes("v1+1", "HEAD"), "- Last")

    def test_rename_deletion_and_failed_publication(self):
        self.first.rename(self.folder / "b.md")
        self.commit()
        self.assertEqual(log.notes("v1+1", "HEAD"), "")
        (self.folder / "b.md").unlink()
        (self.folder / "new.md").write_text("- New\n")
        self.commit()
        log.output("git", "tag", "v1+2")
        base = log.baseline([("v1+1", "")], "HEAD")
        self.assertEqual(log.notes(base, "HEAD"), "- New")

    @patch("changelog.published", return_value=[("v1+1", "")])
    def test_cleanup_preserves_unreleased_changes(self, _):
        new = self.folder / "new.md"
        new.write_text("- Keep\n")
        self.first.write_text("- Edited\n")
        log.clear_published()
        self.assertTrue(self.first.exists())
        self.first.write_text("- One\n- Two\n")
        log.clear_published()
        self.assertFalse(self.first.exists())
        self.assertTrue(new.exists())

    def test_invalid_fragment(self):
        self.first.write_text("Missing bullet\n")
        self.commit()
        with self.assertRaises(SystemExit):
            log.notes("v1+1", "HEAD")


class FeedTests(unittest.TestCase):
    def test_feed(self):
        with tempfile.TemporaryDirectory() as folder:
            asset = Path(folder) / "MFlow-v1+10.dmg"
            asset.write_bytes(b"abc")
            notes = log.body("v1+9", "v1+10", "- **New** & <script>bad</script>")
            history = [("v1+10", notes), ("v1+9", "- Earlier")]
            feed = ET.fromstring(log.appcast("v1+10", asset, "signature", history, "26.0"))
        item = feed.find("channel/item")
        self.assertEqual(item.findtext(f"{{{log.SPARKLE}}}version"), "10")
        self.assertEqual(item.findtext(f"{{{log.SPARKLE}}}minimumSystemVersion"), "26.0")
        enclosure = item.find("enclosure")
        self.assertEqual(enclosure.get("length"), "3")
        self.assertEqual(enclosure.get(f"{{{log.SPARKLE}}}edSignature"), "signature")
        self.assertTrue(enclosure.get("url").endswith("/v1%2B10/MFlow-v1%2B10.dmg"))
        html = item.findtext("description")
        self.assertIn("<strong>New</strong>", html)
        self.assertNotIn("<script>", html)
        self.assertLess(html.index('data-sparkle-version="10"'), html.index('data-sparkle-version="9"'))
        self.assertIn("sparkle-installed-version ~ section", html)
        self.assertIn("/compare/v1+9...v1+10", html)

    def test_sparkle_signatures_with_disposable_seed(self):
        tools = Path("DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin")
        if not (tools / "sign_update").exists():
            self.skipTest("Resolve Sparkle in DerivedData to test its signing binary")
        publish = runpy.run_path("Scripts/publish-release.py")
        seed = base64.b64encode(os.urandom(32)).decode() + "\n"
        sign = publish["sign_update"]
        with tempfile.TemporaryDirectory() as folder, patch.dict(sign.__globals__, {"sparkle_key": lambda _: seed}):
            asset = Path(folder) / "MFlow-v1+2.dmg"
            asset.write_bytes(b"test archive")
            feed = sign(tools, {"SUPublicEDKey": "test", "LSMinimumSystemVersion": "26.0"},
                        asset, "v1+2", [("v1+2", "- Fixture")])
            feed.write_bytes(feed.read_bytes().replace(b"Fixture", b"Changed"))
            result = subprocess.run([tools / "sign_update", "--ed-key-file", "-", "--verify", feed],
                                    input=seed, text=True, capture_output=True)
            self.assertNotEqual(result.returncode, 0)


class SigningTests(unittest.TestCase):
    def test_signing_requires_isolated_1password_read_and_matching_key(self):
        key = runpy.run_path("Scripts/publish-release.py")["sparkle_key"]
        read = Mock(return_value=base64.b64encode(os.urandom(32)).decode())
        derive = Mock(return_value=subprocess.CompletedProcess([], 0, stdout=b"another key"))
        credentials = {"OP_SERVICE_ACCOUNT_TOKEN": "test", "OP_SESSION_test": "test", "OP_CONNECT_TOKEN": "test"}
        with patch.dict(os.environ, credentials), patch.dict(key.__globals__, output=read, run=derive):
            with self.assertRaisesRegex(SystemExit, "does not match"):
                key("expected key")
        args, kwargs = read.call_args
        self.assertEqual(args, ("op", "read", "--cache=false", "op://Private/MFlow Sparkle/password"))
        self.assertTrue(kwargs["start_new_session"])
        self.assertTrue(credentials.keys().isdisjoint(kwargs["env"]))
