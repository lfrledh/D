"""Point PYTHONPATH at the fixed mlx-audio revision in SOURCE and its dependencies."""
import sys
from pathlib import Path
import numpy as np
import mlx.core as mx

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Python"))
from mlx_audio.tts.models.zonos3 import backbone as reference
from zonos import backbone as candidate
from mlx_audio.tts.models.zonos3.weights import encode_name


def compare(seed):
    rng = np.random.default_rng(seed)
    config = dict(n_layers=2, max_seqlen=128, dim=64, head_dim=32, n_heads=2, n_kv_heads=1,
                  ffn_hidden=96, n_experts=4, moe_topk=2, n_codebooks=3, codebook_size=30, audio_vocab=32,
                  eoa_id=30, audio_pad_id=31, span_end_id=None, text_vocab=64, text_extra_tokens=0,
                  gdn_heads=2, gdn_head_dim=32, gdn_kernel=4, speaker_embedding_dim=16,
                  condition_count=1, condition_bucket_counts=(3,), condition_names=("test",),
                  condition_units={}, condition_edges={}, rope_theta=10000., norm_eps=1e-5,
                  qk_eps=1e-5, loss_softcap=15., gdn_period=2, silence_frame=(1, 2, 3), text_tokenizer_spec={})
    specs = {}
    def tensor(name, *shape, matrix=False, bits=None):
        specs[name] = dict(shape=shape, matrix=matrix, bits=bits, dtype="float32")
    for i in range(3):
        tensor(f"audio_embd.{i}.weight", 32, 64)
    tensor("text_embd.weight", 65, 64)
    tensor("attnres_q.weight", 5, 64)
    tensor("output_norm.weight", 64)
    tensor("output.weight", 96, 64, matrix=True)
    tensor("speaker_proj.weight", 64, 16, matrix=True)
    tensor("speaker_proj.bias", 64)
    tensor("cond_embd.0.weight", 4, 64)
    for i in range(2):
        tensor(f"blk.{i}.attn_norm.weight", 64)
        tensor(f"blk.{i}.ffn_norm.weight", 64)
        tensor(f"blk.{i}.attn_output.weight", 64, 64, matrix=True)
    tensor("blk.0.gdn_in.weight", 260, 64, matrix=True)
    tensor("blk.0.gdn_conv.weight", 192, 4)
    tensor("blk.0.gdn_A_log", 2)
    tensor("blk.0.gdn_dt_bias", 2)
    tensor("blk.0.gdn_norm.weight", 32)
    for key in ("ffn_gate", "ffn_up", "ffn_down"):
        shape = (64, 96) if key == "ffn_down" else (96, 64)
        tensor("blk.0." + key + ".weight", *shape, matrix=True)
        tensor("blk.1." + key + "_exps.weight", 4, *shape, matrix=True, bits=8 if key == "ffn_down" else 4)
    for part, rows in [("gate", 2), ("q", 64), ("k", 32), ("v", 32)]:
        tensor(f"blk.1.attn_{part}.weight", rows, 64, matrix=True)
    tensor("blk.1.attn_temp", 2)
    tensor("blk.1.router_norm.weight", 64)
    tensor("blk.1.router.weight", 4, 64, matrix=True)
    tensor("blk.1.router_bias", 4)
    for side in ("down", "up"):
        tensor(f"blk.1.ffn_latent_{side}.weight", 64, 64, matrix=True)

    models = [m.Backbone(m.LMConfig(**config), specs) for m in (reference, candidate)]
    for key, spec in specs.items():
        x = mx.array(rng.normal(0, .15, spec["shape"]).astype("float32"))
        if spec["bits"]:
            values = mx.quantize(x, group_size=32, bits=spec["bits"])
        for model in models:
            if not spec["matrix"]:
                model.params.tables[encode_name(key)] = x
            elif spec["bits"]:
                layer = model.w[key]
                layer.weight, layer.scales, layer.biases = values
            else:
                model.w[key].weight = x
    states = [m.LMState() for m in (reference, candidate)]
    speaker = rng.normal(size=16).astype("float32")
    for steps in [6, 1, 1, 4]:
        ids = rng.integers(0, 29, (steps, 4), dtype=np.int32)
        outputs = [model(ids, state, speaker_rows={0: speaker}, condition_rows={1: 1})
                   for model, state in zip(models, states)]
        a, b = map(np.asarray, outputs)
        assert np.isfinite(a).all() and np.any(a)
        np.testing.assert_allclose(a, b, rtol=1e-5, atol=1e-6)
        for name in ("kv", "conv_state", "gdn_state"):
            a_cache, b_cache = [getattr(s, name) for s in states]
            assert a_cache.keys() == b_cache.keys() and a_cache
            for k, old in a_cache.items():
                for u, v in zip(old, b_cache[k]) if name == "kv" else [(old, b_cache[k])]:
                    np.testing.assert_allclose(np.asarray(u), np.asarray(v), rtol=1e-5, atol=1e-6)
        print(seed, steps, float(np.max(np.abs(a-b))), flush=True)


if __name__ == "__main__":
    for seed in (42, 43, 44):
        compare(seed)
