"""No MLX, weights or microphones. Production declarations and provider only."""
import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
sys.path[:0] = [str(ROOT / "Backends/Audio/Python"), str(Path(__file__).resolve().parents[1] / "Python")]
import synthesize


class BuiltInVoiceTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.spec = json.loads((ROOT / "Models/zonos3-mini/model.json").read_bytes())
        self.voices = {p["path"].split("/")[1].split("_")[0].lower(): p["path"].split("/")[1]
                       for p in self.spec["files"] if p["path"].startswith("voices/")}
        (self.root / "voices.json").write_text(json.dumps(self.voices))
        (self.root / "tokenizer.json").write_bytes(b"tokenizer")
        self.codec = self.root / "codec/config.json"
        self.codec.parent.mkdir()
        self.codec.write_bytes(b'{"version":1}')
        self.config = self.root / "config.json"
        self.config.write_text(json.dumps({"backbone": {"text_tokenizer_spec": {"path": "tokenizer.json"}}}))
        self.call = dict(inputs={"text": [{"text": {"_0": "Sample"}}]},
                         parameters={"speaker": "jett", "language": "en"}, seed=42)

        (self.root / "voices").mkdir()
        for name in self.voices.values():
            (self.root / "voices" / name).write_bytes(name.encode())
        self.pin_fixture()

    def test_tokenizer_snapshot(self):
        path = self.root / "tokenizer.json"
        before = path.read_bytes()
        frozen = synthesize.settings(self.root, self.spec, self.call)
        path.write_bytes(before[::-1])
        self.assertEqual(frozen[7], before)
        with self.assertRaises(ValueError):
            synthesize.settings(self.root, self.spec, self.call)

    def pin_fixture(self):
        for row in self.spec["files"]:
            file = self.root / row["path"]
            if file.is_file():
                data = file.read_bytes()
                row.update(size=len(data), sha256=hashlib.sha256(data).hexdigest())

    def test_snapshot_does_not_follow_a_replacement(self):
        voice = self.root / "voices" / self.voices["jett"]
        old = voice.read_bytes()
        frozen = synthesize.settings(self.root, self.spec, self.call)
        voice.write_bytes(old[::-1])
        self.assertEqual(frozen[5], old)
        with self.assertRaises(ValueError):
            synthesize.settings(self.root, self.spec, self.call)
        voice.unlink()
        replacement = self.root / "external"
        replacement.write_bytes(old)
        voice.symlink_to(replacement)
        with self.assertRaises((ValueError, OSError)):
            synthesize.settings(self.root, self.spec, self.call)

    def test_changed_voice_map_and_directory_are_rejected(self):
        mapping = self.root / "voices.json"
        original = mapping.read_bytes()
        self.voices["jett"] = self.voices["meilin"]
        mapping.write_text(json.dumps(self.voices))
        with self.assertRaises(ValueError):
            synthesize.settings(self.root, self.spec, self.call)
        mapping.write_bytes(original)
        folder = self.root / "voices"
        moved = self.root / "external"
        folder.rename(moved)
        folder.symlink_to(moved, target_is_directory=True)
        with self.assertRaises((ValueError, OSError)):
            synthesize.settings(self.root, self.spec, self.call)

    def test_codec_snapshot_and_link(self):
        old = self.codec.read_bytes()
        frozen = synthesize.settings(self.root, self.spec, self.call)
        self.codec.write_bytes(b'{"version":2}')
        self.assertEqual(frozen[6], old)
        with self.assertRaises(ValueError):
            synthesize.settings(self.root, self.spec, self.call)
        self.codec.unlink()
        other = self.root / "other"
        other.write_bytes(old)
        self.codec.symlink_to(other)
        with self.assertRaises((ValueError, OSError)):
            synthesize.settings(self.root, self.spec, self.call)

    def test_all_voices(self):
        self.assertEqual(self.spec["revision"], synthesize.REVISION)
        self.assertEqual(len(self.voices), 27)
        self.assertEqual(set(self.spec["tasks"][0]["parameters"][0]["oneOf"]), set(self.voices))
        for voice in self.voices:
            self.call["parameters"]["speaker"] = voice
            self.assertEqual(synthesize.settings(self.root, self.spec, self.call)[1:5], ("Sample", voice, "en", 42))
            self.assertEqual(synthesize.settings(self.root, self.spec, self.call)[5], self.voices[voice].encode())

    def test_no_reference_or_unknown_parameter(self):
        for extra in [dict(ref_audio="ref.wav"), dict(speaker_embedding=["bad"]), dict(language="unknown"),
                      dict(speaker="none"), dict(speaker="../mine")]:
            with self.assertRaises(ValueError):
                synthesize.settings(self.root, self.spec, dict(self.call, parameters=self.call["parameters"] | extra))
        with self.assertRaises(ValueError):
            synthesize.settings(self.root, self.spec, dict(self.call, seed=2**32))

    def test_no_external_path(self):
        self.voices["jett"] = "../unknown.embedding.npz"
        (self.root / "voices.json").write_text(json.dumps(self.voices))
        self.pin_fixture()
        with self.assertRaises(ValueError):
            synthesize.settings(self.root, self.spec, self.call)
        self.config.write_text(json.dumps({"backbone": {"text_tokenizer_spec": {"path": "../tokenizer.json"}}}))
        self.pin_fixture()
        with self.assertRaisesRegex(ValueError, "tokenizer"):
            synthesize.settings(self.root, self.spec, self.call)
