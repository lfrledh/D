"""Run on small deterministic weights. No package installation or downloads."""

import ast
import hashlib
import json
from pathlib import Path
import sys
from types import SimpleNamespace

import mlx.core as mx
import numpy as np
import torch
from torch import nn
from torch.nn import functional as F

from qwen4_hc import gated_residual

# huggingface/transformers@6368664fd8ed7853c222ca878bb3210842a905a2
REFERENCE = "9ff17dd92320b081b148e2352faa71d75ced1ae7f091bd5929bbba84869bc947"


def reference(source):
    code = source.read_bytes()
    if hashlib.sha256(code).hexdigest() != REFERENCE:
        raise ValueError("Wrong reference source")
    namespace = dict(nn=nn, torch=torch, F=F, Qwen4MoeTextConfig=SimpleNamespace)
    targets = {"Qwen4MoeTextRMSNorm", "Qwen4MoeTextGatedResidual"}
    for node in ast.parse(code).body:
        if isinstance(node, ast.ClassDef) and node.name in targets:
            exec(compile(ast.Module(body=[node], type_ignores=[]), str(source), "exec"), namespace)
    return namespace["Qwen4MoeTextGatedResidual"]


def compare(source, root):
    mx.set_default_device(mx.cpu)
    expected_hashes = {
        "config.json": "437067504388d4462cf21df0ca2f9efea7109512146956791e0e3feeab4f50db",
        "model.safetensors.index.json": "4bad7e8963ea62c61c6ac3d0d09c8368fbdb61a73e12d995fb76a29ae6b5712d",
    }
    files = {name: (root / name).read_bytes() for name in expected_hashes}
    if any(hashlib.sha256(value).hexdigest() != expected_hashes[name] for name, value in files.items()):
        raise ValueError("Expected Qwen4 configuration and index at 8f55c017")
    settings = json.loads(files["config.json"])
    cfg, q = settings["text_config"], settings["quantization"]
    index = json.loads(files["model.safetensors.index.json"])
    if (cfg["model_type"], cfg["hc_count"], cfg["hc_lowrank"], cfg["hidden_size"]) != ("qwen4_moe_text", 4, 256, 2048):
        raise ValueError("Not the verified architecture")
    prefix = "model.hyper_connection_mixer."
    keys = ["hc_norm.weight"] + [f"input_mix_weight_{side}.{part}" for side in ("down", "up")
                                for part in ("weight", "scales", "biases")]
    if not all(prefix + k in index["weight_map"] for k in keys):
        raise ValueError("Missing mixer tensors")
    print("index bytes", index["metadata"]["total_size"])
    streams = cfg["hc_count"]
    width = cfg["hidden_size"] // 4
    shape = SimpleNamespace(hc_count=streams, hidden_size=width,
                            hc_lowrank=cfg["hc_lowrank"] // 4, rms_norm_eps=cfg["rms_norm_eps"])
    residual = reference(source)
    rng = np.random.default_rng(42)
    torch.set_num_threads(1)

    def sample(*sizes):
        return rng.standard_normal(sizes, dtype=np.float32)

    def packed(layer):
        out_features, in_features = layer.weight.shape
        a = sample(out_features, in_features) / np.float32(in_features ** 0.5)
        weights = mx.quantize(mx.array(a), **q)
        # Do not feed the implementation's own dequantized result to the reference.
        words, scales, offsets = map(np.array, weights)
        if (words.dtype != np.uint32 or words.shape != (out_features, in_features // 8)
                or scales.shape != offsets.shape or scales.shape != (out_features, in_features // 64)):
            raise ValueError("Unexpected 4-bit group layout")
        shifts = 4 * np.arange(8, dtype=np.uint32)
        codes = ((words[..., None] >> shifts) & 15).astype(np.float32)
        codes = codes.reshape(out_features, -1, 64)
        reference_w = (codes * scales[..., None] + offsets[..., None]).reshape(out_features, in_features)
        np.testing.assert_allclose(np.array(mx.dequantize(*weights, **q)), reference_w,
                                   atol=1e-5, rtol=1e-5, equal_nan=False)
        layer.weight.copy_(torch.from_numpy(reference_w))
        return weights

    for combine in (False, True):
        with torch.no_grad():
            module = residual(shape, use_combine=combine).eval()
            down, up = packed(module.input_mix_weight_down), packed(module.input_mix_weight_up)
            weight = sample(streams * width) * np.float32(0.1)
            module.hc_norm.weight.copy_(torch.from_numpy(weight))
            inject = None
            if combine:
                inject = sample(streams, streams * width) / np.float32((streams * width) ** 0.5)
                module.block_inject_weight.weight.copy_(torch.from_numpy(inject))
                inject = mx.array(inject)
            for size in (1, 5, 17):
                values = sample(2, size, streams, width) * np.array([0.01, 0.2, 1, 4], dtype=np.float32)[:, None]
                values = values.reshape(2, size, -1)
                expected = module(torch.from_numpy(values))
                got = gated_residual(mx.array(values), mx.array(weight), down, up, streams=streams,
                                     eps=shape.rms_norm_eps, quantization=q, inject=inject)
                for a, b in zip(got if combine else [got], expected if combine else [expected], strict=True):
                    actual, target = np.array(a), b.numpy()
                    if actual.shape != target.shape or not np.isfinite(actual).all() or not np.isfinite(target).all():
                        raise ValueError("Invalid tensor")
                    print("combine", combine, "shape", target.shape, "maximum", np.abs(actual - target).max())
                    np.testing.assert_allclose(actual, target, atol=1e-5, rtol=1e-5, equal_nan=False)


if __name__ == "__main__":
    compare(Path(sys.argv[1]), Path(sys.argv[2]))
