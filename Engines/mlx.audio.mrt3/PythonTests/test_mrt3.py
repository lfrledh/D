import tempfile, unittest, os, sys, wave, hashlib
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[3]
sys.path[:0] = [str(ROOT / p) for p in (
    "Engines/mlx.audio.mrt3/Python", "Engines/mlx.audio.mrt2/Python", "Backends/Audio/Python")]
from accompany import input_track
from d_audio_contract import wave_chunks, ContractError
from d_mrt3_export import generate


class AudioBindingTests(unittest.TestCase):
    def test_real_rate_and_integrity(self):
        with tempfile.TemporaryDirectory() as d:
            for channels in (1, 2):
                for rate in (44100, 48000):
                    for nbytes in (2, 3, 4):
                        with self.subTest(rate=rate, nbytes=nbytes, channels=channels):
                            path = (Path(d) / "input.wav").resolve()
                            n = rate // 5 + 9
                            with wave.open(str(path), "wb") as w:
                                w.setparams((channels, nbytes, rate, n, "NONE", ""))
                                w.writeframes(b"".join(((-1)**c * (1 << (8*nbytes-2))).to_bytes(nbytes, "little", signed=True)
                                                       for c in range(channels)) * n)
                            raw = path.read_bytes()
                            # Python's wave writer omits the final RIFF pad byte on odd data.
                            if len(raw) % 2:
                                with self.assertRaises(ContractError):
                                    wave_chunks(raw)
                                raw = raw[:4] + (len(raw) - 7).to_bytes(4, "little") + raw[8:] + b"\0"
                                path.write_bytes(raw)
                            spec = dict(url=path.as_uri(), frameCount=n, sampleRate=rate,
                                        channels=channels, sha256=hashlib.sha256(raw).hexdigest())
                            x = input_track(spec)
                            self.assertEqual(x.shape, ((n*48000+rate-1)//rate, channels))
                            self.assertEqual(x.dtype, np.float32)
                            self.assertTrue(np.allclose(np.median(x,axis=0), [.5, -.5][:channels], atol=1e-5))
                            self.assertEqual(path.read_bytes(), raw)
                            for k, v in [("sha256","f"*64),("frameCount",n-1),("sampleRate",32000)]:
                                with self.assertRaises(ValueError):
                                    input_track({**spec,k:v})
                            alias = path.with_suffix(".lnk")
                            alias.symlink_to(path)
                            with self.assertRaises(ValueError):
                                input_track({**spec,"url":alias.as_uri()})
                            alias.unlink()

    def test_narration_to_accompaniment(self):
        from d_audio_contract import float32_wave_payload
        with tempfile.TemporaryDirectory() as folder:
            path = (Path(folder) / "narration.wav").resolve()
            pcm = np.full(138180, .25, dtype="<f4")
            for invalid in (False, True):
                if invalid:
                    pcm[-1] = np.nan
                raw = float32_wave_payload(pcm.tobytes(), 1, 44100)
                path.write_bytes(raw)
                source = dict(url=path.as_uri(), frameCount=len(pcm), sampleRate=44100,
                              channels=1, sha256=hashlib.sha256(raw).hexdigest())
                if invalid:
                    with self.assertRaises(ValueError):
                        input_track(source)
                else:
                    y = input_track(source)
                    self.assertEqual(y.shape, ((len(pcm) * 48000 + 44099) // 44100, 1))
                    self.assertTrue(np.isfinite(y).all())
                    self.assertAlmostEqual(float(np.median(y)), .25, places=5)
                self.assertEqual(path.read_bytes(), raw)

    def test_no_load_before_check(self):
        for role, seed in (("unknown",42), ("drums",2**32), ("bass",-1)):
            with self.assertRaises(ValueError):
                generate(None, "music", None, 48000, role, seed, lambda: False)
        with self.assertRaises(InterruptedError):
            generate(None, "music", None, 48000, "drums", 42, lambda: True)


if __name__ == "__main__":
    unittest.main()
