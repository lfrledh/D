"""Reference fixture for a genuine two-layer unified text model, without network I/O.
Use modeling_gemma4_unified.py from huggingface/transformers@6368664fd8ed7853c222ca878bb3210842a905a2.
The source is checked before evaluating the selected definitions. No model repo code.
"""
import __future__
import ast
import hashlib
import json
from pathlib import Path
import sys
from types import SimpleNamespace as NS

import torch
from torch import nn


def reference(path):
    raw = Path(path).read_bytes()
    if hashlib.sha256(raw).hexdigest() != "1f52e74891cda1c466cbd6e54fe1758ad96a30597c253d70c4ce7741d6293590":
        raise ValueError("Unexpected reference source")
    names = {
        "Gemma4UnifiedRMSNorm", "Gemma4UnifiedTextRotaryEmbedding", "rotate_half",
        "apply_rotary_pos_emb", "repeat_kv", "eager_attention_forward", "Gemma4UnifiedTextAttention",
        "Gemma4UnifiedTextMLP", "Gemma4UnifiedTextDecoderLayer", "Gemma4UnifiedTextScaledWordEmbedding",
    }
    tree = ast.parse(raw)
    tree.body = [n for n in tree.body if isinstance(n, (ast.ClassDef, ast.FunctionDef)) and n.name in names]
    assert {n.name for n in tree.body} == names
    for n in ast.walk(tree):
        if isinstance(n, ast.FunctionDef):
            n.decorator_list = [d for d in n.decorator_list if isinstance(d, ast.Name) and d.id == "staticmethod"]

    def proportional(c, layer_type):
        p = c.rope_parameters[layer_type]
        d = c.head_dim
        r = int(p["partial_rotary_factor"] * d // 2)
        freq = 1 / (p["rope_theta"] ** (torch.arange(0, 2 * r, 2).float() / d))
        return torch.cat((freq, torch.zeros(d // 2 - r))), 1.0

    env = dict(torch=torch, nn=nn, GradientCheckpointingLayer=nn.Module,
               ACT2FN={"gelu_pytorch_tanh": nn.GELU(approximate="tanh")},
               ALL_ATTENTION_FUNCTIONS=NS(get_interface=lambda name, fn: fn),
               ROPE_INIT_FUNCTIONS={"proportional": proportional})
    exec(compile(tree, str(path), "exec", flags=__future__.annotations.compiler_flag, dont_inherit=True), env)
    local, full = "sliding_attention", "full_attention"
    c = NS(hidden_size=32, intermediate_size=64, num_attention_heads=2,
           head_dim=16, num_key_value_heads=1, rms_norm_eps=1e-6,
           attention_dropout=0., attention_bias=False, attention_k_eq_v=True,
           use_bidirectional_attention=None, use_double_wide_mlp=False,
           hidden_activation="gelu_pytorch_tanh", sliding_window=8,
           kv_sharing_modes=["none", "none"], layer_types=[local, full],
           max_position_embeddings=128, _attn_implementation="eager",
           rope_parameters={
               local: dict(rope_type="default", rope_theta=10000.),
               full: dict(rope_type="proportional", rope_theta=1000000., partial_rotary_factor=.25)})
    c.per_layer_config = {0: c, 1: c, local: c, full: c}
    with torch.random.fork_rng(devices=[]), torch.no_grad(), torch.device("cpu"):
        m = nn.Module()
        m.embed_tokens = env["Gemma4UnifiedTextScaledWordEmbedding"](64, 32, 0, 32 ** .5)
        m.layers = nn.ModuleList(env["Gemma4UnifiedTextDecoderLayer"](c, i) for i in range(2))
        m.norm = env["Gemma4UnifiedRMSNorm"](32, 1e-6)
        rope = env["Gemma4UnifiedTextRotaryEmbedding"](c)
        m.float().eval()
        rng = torch.Generator(device="cpu").manual_seed(42)
        for p in m.parameters():
            if p.ndim >= 2:
                p.normal_(0., .02, generator=rng)
        m.embed_tokens.weight[0].zero_()

        def logits(ids):
            x = m.embed_tokens(torch.tensor([ids], dtype=torch.long))
            pos = torch.arange(len(ids))[None, :]
            distance = pos.T - pos
            for typ, layer in zip(c.layer_types, m.layers):
                blocked = distance < 0
                if typ == local:
                    blocked |= distance >= c.sliding_window
                mask = torch.zeros_like(distance, dtype=torch.float32)
                mask.masked_fill_(blocked, float("-inf"))
                x = layer(x, shared_kv_states={}, position_embeddings=rope(x, pos, typ),
                          attention_mask=mask[None, None], position_ids=pos)
            y = nn.functional.linear(m.norm(x), m.embed_tokens.weight)
            return 30 * torch.tanh(y[0] / 30)

        def tensor(value):
            return {"shape": list(value.shape), "values": value.flatten().tolist()}

        ids = [2, 5, 11, 61, 0, 9]
        # Repeat the whole reference at every step, including the first eviction.
        rows = logits(ids)
        for token in [7, 3, 14, 22]:
            ids.append(token)
            full_rows = logits(ids)
            torch.testing.assert_close(rows, full_rows[:-1], atol=1e-5, rtol=1e-5)
            rows = full_rows
        return {"weights": {"language_model.model." + k: tensor(v) for k, v in m.state_dict().items()},
                "logits": tensor(rows)}


if __name__ == "__main__":
    torch.set_num_threads(1)
    result = reference(sys.argv[1])
    with Path(sys.argv[2]).open("x") as output:
        json.dump(result, output, allow_nan=False)
