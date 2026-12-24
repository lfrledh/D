"""CPU raw transport checks. Apple movie verification is exercised in Swift."""
import hashlib
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).parents[1] / 'Adapters'))
import ltx_job as m
import ltx_engine_entry


class LTXMediaTests(unittest.TestCase):
    def test_tempfile_does_not_fall_back_from_explicit_task_directory(self):
        previous=tempfile.tempdir
        try:
            with patch.dict(os.environ,{'TMPDIR':str(self.root)}):
                ltx_engine_entry.fix_temporary_directory()
            with tempfile.NamedTemporaryFile() as f:self.assertEqual(Path(f.name).parent,self.root)
            missing=self.root/'not-created'
            tempfile.tempdir=str(missing)
            with self.assertRaises(FileNotFoundError):tempfile.NamedTemporaryFile()
            with patch.dict(os.environ,{'TMPDIR':str(missing)}):
                with self.assertRaises(FileNotFoundError):ltx_engine_entry.fix_temporary_directory()
        finally:tempfile.tempdir=previous

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir=os.environ['TMPDIR'])
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.request = dict(width=64, height=64, frames=9, fps=24)
        self.video = self.root / 'frames.rgb'
        self.audio = self.root / 'audio.pcm'
        self.video.write_bytes(bytes(64 * 64 * 9 * 3))
        self.audio.write_bytes(bytes(18000 * 4))

    def inspect(self, cancelled=lambda: False):
        return m.raw_outputs(self.root, self.request, h3=False, cancelled=cancelled)

    def test_exact_duration_and_digest(self):
        info = self.inspect()
        self.assertEqual(info['audio_samples'], 18000)
        self.assertEqual(info['audio_sha256'], hashlib.sha256(self.audio.read_bytes()).hexdigest())
        self.assertNotIn('media_verified', info)

    def test_missing_soundtrack_is_not_an_explicit_silent_request(self):
        self.audio.unlink()
        with self.assertRaises(FileNotFoundError):
            self.inspect()

    def test_structural_and_timeline_rejection(self):
        for count in [0, 2, 18000 * 4 - 1, 42000 * 4]:
            self.audio.write_bytes(bytes(count))
            with self.assertRaises(ValueError):
                self.inspect()
        self.audio.write_bytes(bytes(18000 * 4))
        self.video.write_bytes(bytes(64 * 64 * 8 * 3))
        with self.assertRaises(ValueError):
            self.inspect()

    def test_cancellation_during_hash_cannot_publish_success(self):
        with self.assertRaises(InterruptedError):
            self.inspect(cancelled=iter([False, True]).__next__)

    def test_reject_link_or_replacement(self):
        other = self.root / "other"
        os.link(self.audio, other)
        with self.assertRaises(ValueError):
            self.inspect()
        self.audio.unlink()
        self.audio.symlink_to(other)
        with self.assertRaises(ValueError):
            self.inspect()
        self.audio.unlink()
        other.rename(self.audio)
        def replace():
            self.video.rename(other)
            self.video.write_bytes(other.read_bytes())
            return False
        with self.assertRaises(ValueError):
            self.inspect(cancelled=replace)
