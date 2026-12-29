# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Licensed under Apache-2.0; local adaptation for bounded, offline accompaniment.
# magenta/magenta-realtime 2adbefaa4d312f8f795deb201d239560e58370eb
"""One step per 40 ms. Caller verifies model identity before using the graphs."""
import gc
from pathlib import Path
from importlib.metadata import version
from d_mrt2_export import ExportedMRT2, RESOURCE_RELATIVE_PATHS, _make_interpreter

ROLES = ("bass", "drums", "other", "bass+drums", "bass+other",
         "drums+other", "bass+drums+other")
HOP = 1920


def _require(ok, what):
    if not ok:
        raise ValueError(what)


class _Style:
    def tokens(self, root, text, check):
        import numpy as np
        import sentencepiece as sp
        from ai_edge_litert.interpreter import Interpreter
        self._np = np
        self._paths = {k: root / v for k, v in RESOURCE_RELATIVE_PATHS.items()}
        vocab = sp.SentencePieceProcessor()
        _require(vocab.Load(str(self._paths["sentencepiece"])), "Vocabulary")
        ids = vocab.EncodeAsIds(text.lower())
        _require(0 < len(ids) <= 127, "Style length")
        del vocab
        check()
        try:
            self._text_encoder = _make_interpreter(Interpreter, self._paths["text_encoder"])
            result = ExportedMRT2._encode_style(self, ids, Interpreter)
            check()
            return result[:6].tolist() + [-1] * 6
        finally:
            self._text_encoder = self._mapper = self._quantizer = None


def _load(mx, prefix, count, check):
    check()
    leaves = mx.load(str(prefix) + "_state.safetensors")
    _require(set(leaves) == {f"state_{i}" for i in range(count)}, "Export state")
    initial = [leaves[f"state_{i}"] for i in range(count)]
    mx.eval(initial)
    check()
    fn = mx.import_function(str(prefix) + ".mlxfn")
    check()
    return fn, initial


def _encode(mx, np, root, pcm, check):
    path = root / "resources/spectrostream/spectrostream_encoder_step"
    fn, state = _load(mx, path, 40, check)
    count = (len(pcm) + HOP - 1) // HOP
    encoded = np.empty((count, 8), np.int32)
    # The step encoder emits frame n at n+1. Flush the final frame explicitly.
    for i in range(count + 1):
        check()
        chunk = pcm[i*HOP:(i+1)*HOP]
        block = np.zeros((1, HOP, 2), np.float32)
        block[0, :len(chunk)] = chunk
        out = fn([mx.array(block)] + state)
        mx.eval(out)
        check()
        _require(len(out) == 41, "Encoder outputs")
        state = list(out[1:])
        if not i:
            continue
        codes = np.asarray(out[0])
        _require(codes.ndim == 3 and codes.shape[:2] == (1, 1) and
                 codes.shape[2] >= 8 and codes.dtype.kind in "iu", "Encoder layout")
        tokens = codes[0, 0, :8]
        _require(((0 <= tokens) & (tokens < 1024)).all(), "Encoder codes")
        encoded[i-1] = tokens
    return encoded


def _synth(mx, np, root, style, codes, role, seed, n, check, progress):
    fn, initial = _load(mx, root / "models/mrt3_base/mrt3_base", 216, check)

    def key(state):
        k = np.asarray(state[62])
        _require(k.shape == (1, 2) and k.dtype == np.uint32, "PRNG state")
        return tuple(map(int, k[0]))

    _require(key(initial) == (0, 42), "Initial PRNG")
    constants = [mx.array([1.0]), mx.array([30], dtype=mx.int32),
                 mx.array([0.9]), mx.array([1.4]), mx.array([0.6]), mx.array([3.6]),
                 mx.full((1, 12), -1, dtype=mx.int32)]

    def step(row, state):
        check()
        x = np.asarray(row, dtype=np.int32).reshape(1, 1, 21) + 7
        out = fn([mx.array(x)] + constants + state)
        mx.eval(out)
        check()
        _require(len(out) == 218, "A2A output count")
        audio, tokens = np.asarray(out[0]), np.asarray(out[1])
        _require(audio.shape == (1, 2, HOP) and audio.dtype == np.int16, f"Output PCM {audio.shape}, {audio.dtype}")
        _require(tokens.shape == (12,) and tokens.dtype.kind in "iu" and
                 ((0 <= tokens) & (tokens < 1024)).all(), f"Output tokens {tokens.shape}, {tokens.dtype}")
        updated = list(out[2:])
        _require(key(updated) != key(state), "PRNG did not advance")
        return audio[0].T.astype(np.float32) / np.float32(32768), updated

    warm = list(initial)
    for _ in range(5):
        _, warm = step([-1] * 21, warm)
    del warm
    state = list(initial)
    del initial
    state[62] = mx.array(np.array([[0, seed]], dtype=np.uint32))
    _require(key(state) == (0, seed), "Requested PRNG")
    out = np.empty((n, 2), np.float32)
    role_id = -1 if role is None else ROLES.index(role)
    for i, row in enumerate(codes):
        frame, state = step(style + row.tolist() + [role_id], state)
        base = i * HOP
        out[base:base+HOP] = frame[:min(HOP, n-base)]
        if progress is not None:
            progress(i + 1, len(codes))
    return out


def generate(root, prompt, pcm, sample_rate, role, seed, cancelled, progress=None):
    def check():
        if cancelled():
            raise InterruptedError("Cancelled")
    check()
    _require(type(seed) is int and 0 <= seed < 2**32, "UInt32 seed")
    _require(role is None or role in ROLES, "Role")
    _require(isinstance(prompt, str) and prompt.strip() and "\0" not in prompt
             and len(prompt.encode("utf-8")) <= 4096, "Style prompt")
    _require(version("mlx") == version("mlx-metal") == "0.32.1", "MLX runtime")
    import numpy as np
    import mlx.core as mx
    root = Path(root)
    pcm = np.asarray(pcm)
    _require(sample_rate == 48000 and pcm.ndim == 2 and pcm.shape[1] in (1, 2)
             and pcm.dtype == np.float32 and len(pcm) and np.isfinite(pcm).all(), "Input PCM")
    if pcm.shape[1] == 1:
        pcm = np.repeat(pcm, 2, axis=1)
    try:
        style = _Style().tokens(root, prompt, check)
        codes = _encode(mx, np, root, pcm, check)
        mx.synchronize()
        gc.collect()
        mx.clear_cache()
        result = _synth(mx, np, root, style, codes, role, seed, len(pcm), check, progress)
        check()
        return result
    finally:
        mx.synchronize()
        gc.collect()
        mx.clear_cache()
