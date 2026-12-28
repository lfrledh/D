"""Check full shapes on meta tensors from header ranges. No full model files required."""
import json
from pathlib import Path
import sys

import torch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Python"))
import speech_core as speech

root = Path(sys.argv[1])
c = json.loads((root / "config.json").read_bytes())
t = c["talker_config"]
d = json.loads((root / "speech_tokenizer/config.json").read_bytes())["decoder_config"]
with torch.device("meta"):
    w = {}
    for folder, kind, dtype in [(root, "BF16", torch.bfloat16), (root / "speech_tokenizer", "F32", torch.float32)]:
        with (folder / "model.safetensors.head").open("rb") as handle:
            length = int.from_bytes(handle.read(8), "little")
            assert 0 < length <= 262144 - 8
            header = json.loads(handle.read(length))
        for name, item in header.items():
            if name.startswith(("talker.", "decoder.")):
                assert item["dtype"] == kind
                w[name] = torch.empty(item["shape"], dtype=dtype)
    x, pad = speech.prompt(w, c, torch.empty((1, 14), dtype=torch.long), "vivian")
    cache = {}
    hidden = speech.transformer(w, "talker.model", t, x, cache)
    assert speech.linear(w, "talker.codec_head", hidden).shape == (1, 16, 3072)
    dummy = torch.zeros((1, 1), dtype=torch.long)
    codes, next_input = speech.residuals(w, t, hidden[:, -1:], dummy, lambda _, scores: scores.argmax(-1))
    step = speech.transformer(w, "talker.model", t, next_input + pad, cache)
    audio = speech.decode(w, d, codes.unsqueeze(-1))
    assert step.shape == (1, 1, 1024) and step.dtype == torch.bfloat16
    assert audio.shape == (1, 1, 1920) and audio.dtype == torch.float32
    print("meta only", len(w), hidden.shape, step.shape, codes.shape, audio.shape)
