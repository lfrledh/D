"""Wan 2.2 TI2V latent constraints. No checkpoint or inference at import."""
import math
import mlx.core as mx


def condition(x, first, t, length):
    """Restore fixed first frame and assemble the per-patch timestep input."""
    if x.ndim != 4 or x.dtype != mx.float32:
        raise ValueError("Expected a single FP32 latent")
    c, frames, h, w = x.shape
    per_frame = h * w // 4
    if (c != 48 or min(frames, h, w) < 1 or h % 2 or w % 2
            or length < frames * per_frame or not math.isfinite(t)):
        raise ValueError("Invalid latent grid or timestep")
    if first is not None:
        if first.shape != (c, 1, h, w) or first.dtype != mx.float32:
            raise ValueError("Invalid first latent")
        x = mx.concatenate([first, x[:, 1:]], axis=1)
    ts = mx.full((1, length), t, dtype=mx.float32)
    if first is not None:
        ts = mx.where(mx.arange(length)[None, :] < per_frame, 0., ts)
    return x, ts


def predict(model, latent, first, timestep, length, context):
    """A single denoising call with embedded text and an optional encoded frame."""
    if (model.config.in_dim != 48 or model.out_dim != 48 or
            tuple(model.patch_size) != (1, 2, 2) or type(length) is not int or
            context.shape != (1, model.text_len, model.dim)):
        raise ValueError("Wrong TI2V backbone or embedded context")
    x, clock = condition(latent, first, timestep, length)
    velocity, = model([x], clock, context, length)
    if velocity.shape != latent.shape or velocity.dtype != mx.float32:
        raise ValueError("Unexpected denoiser output")
    return velocity
