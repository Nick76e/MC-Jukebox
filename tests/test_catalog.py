"""Run with python3 -B -m unittest discover -s tests -p 'test_catalog.py'."""

from contextlib import redirect_stderr
from io import StringIO
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from tools.catalog import PART_BYTES, RATES, build_catalog


class CatalogTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.songs = self.root / "Songs"
        self.songs.mkdir()

    def add_song(self, slug="one", **changes):
        folder = self.songs / slug
        folder.mkdir(exist_ok=True)
        data = dict(version=1, title="One", author="Artist", duration=9 / 48000,
                    sampleRate=48000, samples=9, parts=1)
        data.update(changes)
        (folder / "metadata.json").write_text(json.dumps(data), encoding="utf-8")
        (folder / "0001.dfpwm").write_bytes(b"\x00\xff")
        return folder

    def scan(self):
        warnings = StringIO()
        with redirect_stderr(warnings):
            catalog = build_catalog(self.root)
        self.warnings = warnings.getvalue()
        self.assertEqual(catalog["version"], 1)
        return catalog["songs"]

    def test_empty_or_deleted_library(self):
        self.songs.rmdir()
        self.assertEqual(self.scan(), [])
        self.songs.mkdir()
        (self.songs / ".gitkeep").touch()
        self.assertEqual(self.scan(), [])
        self.assertFalse(self.warnings)

    def test_stable_order_and_revisions(self):
        folder = self.add_song("a", title="Zéro")
        self.add_song("z", title="abc", author="Johnny")
        self.add_song("y", title="ABC", author="anna")
        self.add_song("x", title="abc", author="Anna")
        songs = self.scan()
        self.assertEqual([s["id"] for s in songs], ["x", "y", "z", "a"])
        self.assertEqual(songs[-1]["title"], "Zéro")
        self.assertEqual(songs, self.scan())
        old = songs[-1]["revision"]
        self.assertRegex(old, r"^[0-9a-f]{16}$")
        (folder / "0001.dfpwm").write_bytes(b"\x01\xff")
        new = self.scan()[-1]["revision"]
        self.assertNotEqual(old, new)
        self.add_song("a", title="Zéro", author="Changed")
        self.assertNotEqual(old, self.scan()[-1]["revision"])

    def test_all_rates_and_part_boundaries(self):
        for rate in RATES:
            for samples in (PART_BYTES * 8, PART_BYTES * 8 + 1):
                with self.subTest(rate=rate, samples=samples):
                    parts = 1 + (samples - 1) // (PART_BYTES * 8)
                    folder = self.add_song(sampleRate=rate, samples=samples,
                                           duration=samples / rate, parts=parts)
                    (folder / "0001.dfpwm").write_bytes(bytes(PART_BYTES))
                    tail = folder / "0002.dfpwm"
                    if parts == 2:
                        self.assertEqual(self.scan(), [])
                        self.assertIn("0002.dfpwm", self.warnings)
                        tail.write_bytes(b"x")
                    [entry] = self.scan()
                    self.assertEqual(entry["parts"], parts)
                    self.assertEqual(entry["duration"], samples / rate)
                    tail.unlink(missing_ok=True)

    def test_invalid_metadata_does_not_block_valid_tracks(self):
        self.add_song("good")
        for change in (
            dict(version=True), dict(artist="bad", author=" "), dict(title="x" * 121),
            dict(author="a\nb"), dict(title="\udbff"), dict(title=None),
            dict(sampleRate=44100), dict(samples=17, duration=17 / 48000),
            dict(samples=0), dict(samples=9.0), dict(parts=2), dict(parts=10_000),
            dict(duration=float("nan")), dict(duration=1), dict(duration=False),
        ):
            with self.subTest(change=change):
                self.add_song("bad", **change)
                self.assertEqual([s["id"] for s in self.scan()], ["good"])
                self.assertIn("bad", self.warnings)
        path = self.songs / "bad" / "metadata.json"
        for content in (b"{", b"\xff", b"[]", b"{}", bytes(16385)):
            path.write_bytes(content)
            self.assertEqual([s["id"] for s in self.scan()], ["good"])
            self.assertIn("bad", self.warnings)

    @unittest.skipIf(os.name == "nt", "uses POSIX filenames and symbolic links")
    def test_unsafe_inputs_and_warning_escaping(self):
        good = self.add_song("good")
        (self.songs / "alias").symlink_to(good)
        part = self.add_song("linked") / "0001.dfpwm"
        part.unlink()
        part.symlink_to(good / part.name)
        self.add_song("bad%0A\n::error::name")
        with patch.dict(os.environ, GITHUB_ACTIONS="true"):
            self.assertEqual([s["id"] for s in self.scan()], ["good"])
        lines = self.warnings.splitlines()
        self.assertEqual(len(lines), 3)
        self.assertTrue(all(s.startswith("::warning::") for s in lines))
        self.assertIn("%250A", self.warnings)


if __name__ == "__main__":
    unittest.main()
