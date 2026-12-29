"""Four residual streams in the Qwen4 text core. Isolated numerical check only."""

import mlx.core as mx


def gated_residual(x, norm, down, up, *, streams, eps, quantization, inject=None):
    if streams <= 0 or x.ndim < 2 or x.shape[-1] % streams or norm.shape != (x.shape[-1],):
        raise ValueError("Invalid residual shape")
    if quantization != {"mode": "affine", "group_size": 64, "bits": 4}:
        raise ValueError("Unexpected precision")

    def project(a, weights):
        return mx.quantized_matmul(a, *weights, transpose=True, **quantization)

    shape = (*x.shape[:-1], streams, x.shape[-1] // streams)
    r = x.astype(mx.float32).reshape(shape)
    n = r * mx.rsqrt(mx.mean(r * r, axis=-1, keepdims=True) + eps)
    n = (n.reshape(x.shape) * (1 + norm.astype(mx.float32))).astype(x.dtype)
    reduced = project(n, down) / streams
    gates = mx.sigmoid(project(reduced * mx.sigmoid(reduced), up))
    mixed = mx.mean((gates * n).reshape(shape), axis=-2)
    if inject is None:
        return mixed
    # The checkpoint may pack projections differently. This is the unfused
    # reference interface only, not a claim about mapping the full checkpoint.
    return mixed, x, 2 * mx.sigmoid((n @ inject.T) / streams)
