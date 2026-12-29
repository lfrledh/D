"""Compare independent CPU equations against the frozen reference fixture."""
import json
from pathlib import Path
import sys

import torch
from safetensors.torch import load_file

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Python"))
sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "Backends/Audio/Python"))
import speech_core as speech
import speech as provider

def check(label, got, ref):
    print(label, tuple(got.shape), "max_abs", float((got - ref).abs().max()))
    if not got.is_floating_point():
        assert torch.equal(got, ref)
    else:
        torch.testing.assert_close(got, ref, atol=1e-4, rtol=1e-3)

@torch.no_grad()
def run(root, dest):
    root = root.resolve(strict=True)
    torch.set_num_threads(2)
    torch.use_deterministic_algorithms(True)
    c = json.loads((dest / "small.json").read_bytes())
    t = c["talker_config"]
    w = load_file(dest / "small.safetensors")
    r = load_file(dest / "expect.safetensors")
    tok = provider.read_text(root)
    manifest = Path(__file__).resolve().parents[3] / "Models/qwen3-tts-12hz-0.6b-customvoice/model.json"
    declared = json.loads(manifest.read_bytes())
    assert declared["revision"] == provider.REVISION and not declared["offered"]
    metadata = [row for row in declared["files"] if not row["path"].endswith(".safetensors")]
    provider.verify(root, metadata)
    try:
        provider.verify(root, [dict(metadata[0], sha256="0"*40)])
    except ValueError:
        pass
    else:
        raise AssertionError("modified tokenizer package accepted")
    ids = speech.tokens(tok, "Hello, 小船。")
    check("tokens", ids, r["ids"])
    x = speech.project(w, ids)
    check("text", x, r["text"])
    cache = {}
    pre = speech.transformer(w, "talker.model", t, x[:, :-1], cache)
    step = speech.transformer(w, "talker.model", t, x[:, -1:], cache)
    h = torch.cat([pre, step], 1)
    check("prefill+step", h, r["hidden"])
    logits = speech.linear(w, "talker.codec_head", h)
    check("logits", logits, r["primary"])
    check("greedy", logits.argmax(-1), r["primary"].argmax(-1))
    observed = []
    groups = r["groups"]
    def take(i, scores):
        observed.append(scores)
        return groups[:, i+1:i+2, 0]
    speech.residuals(w, t, step, groups[:, :1, 0], take)
    check("residuals", torch.cat(observed, 1), r["extra"])
    check("wave", speech.decode(w, c["decoder"], groups), r["waveform"])

    from transformers.generation.logits_process import (
        RepetitionPenaltyLogitsProcessor, TemperatureLogitsWarper, TopKLogitsWarper,
        SuppressTokensLogitsProcessor, MinNewTokensLengthLogitsProcessor)
    end = t["codec_eos_token_id"]
    for history in [[], [199], [199, 13, 199]]:
        current = torch.tensor([history], dtype=torch.long)
        z = r["primary"][:, -1].clone()
        z[0, 199], z[0, end], z[0, -1] = 3, 4, 6
        expected = z.clone()
        for op in [RepetitionPenaltyLogitsProcessor(1.05),
                   SuppressTokensLogitsProcessor([i for i in range(2048,3072) if i != end]),
                   MinNewTokensLengthLogitsProcessor(0, 2, end),
                   TemperatureLogitsWarper(0.9), TopKLogitsWarper(50)]:
            expected = op(current, expected)
        actual = speech.sample_logits(z, history, end)
        assert torch.equal(actual.isfinite(), expected.isfinite())
        check("sampler", actual.softmax(-1), expected.softmax(-1))
        def pick(values):
            return torch.multinomial(values.softmax(-1), 1,
                                     generator=torch.Generator().manual_seed(20261228))
        check("selected", pick(actual), pick(expected))
    import struct
    blob = provider.wav(speech.decode(w, c["decoder"], groups))
    assert struct.unpack_from("<HHIIHH", blob, 20) == (3, 1, 24000, 96000, 4, 32)
    check("wav", torch.frombuffer(bytearray(blob[44:]), dtype=torch.float32), r["waveform"].flatten())
    import os
    import tempfile
    from uuid import uuid4
    previous = Path.cwd()
    with tempfile.TemporaryDirectory(dir=dest.resolve()) as temp:
        try:
            os.chdir(temp)
            owner = uuid4()
            folder = provider.destination(Path.cwd().as_uri(), str(owner).upper())
            assert folder.name == folder.name.lower() and folder.name.startswith(str(owner) + "-")
            assert provider.destination(folder.as_uri(), str(owner)) == folder
            try:
                provider.destination(folder.as_uri(), str(uuid4()))
            except ValueError:
                pass
            else:
                raise AssertionError("incorrect owner accepted")
            path = provider.publish(folder, blob)
            assert path == folder / "job/output.wav" and path.read_bytes() == blob
            try:
                provider.publish(folder, b"wrong")
            except FileExistsError:
                pass
            else:
                raise AssertionError("existing audio overwritten")
            assert path.read_bytes() == blob
            print("publication: owner, format, reserved path, exclusive create OK")
        finally:
            os.chdir(previous)
    for key in ("vivian", "eric"):
        start, _ = speech.prompt(w, c, ids, key)
        check("prefix-" + key, start, r[key])
    for bad in (" ", "<|im_end|>"):
        try:
            speech.tokens(tok, bad)
        except ValueError:
            continue
        raise AssertionError("invalid speech input accepted")

if __name__ == "__main__":
    run(*map(Path, sys.argv[1:]))
