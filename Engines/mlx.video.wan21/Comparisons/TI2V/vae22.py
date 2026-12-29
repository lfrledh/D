"""Wan 2.2 TI2V temporal decoder comparison. No changes to the 2.1 deployment."""
import math
import mlx.core as mx
import mlx.nn as nn
from mlx.utils import tree_flatten
from wan21.vae import (Decoder3d, ResidualBlock, AttentionBlock, CausalConv3d,
                       RMS_norm, Resample, _CACHE_REPEATED)


def unpack(y):
    """Unpack (channel row-offset column-offset) in the reference pixel order."""
    b, c, t, h, w = y.shape
    if c != 12:
        raise ValueError("expected 12 pixel channels")
    return y.reshape(b, 3, 2, 2, t, h, w).transpose(0, 1, 4, 5, 3, 6, 2).reshape(
        b, 3, t, h * 2, w * 2)


class Stage(nn.Module):
    def __init__(self, incoming, outgoing, temporal):
        super().__init__()
        self.temporal, self.outgoing = temporal, outgoing
        layers = [ResidualBlock(incoming, outgoing), ResidualBlock(outgoing, outgoing),
                  ResidualBlock(outgoing, outgoing)]
        if temporal:
            up = Resample(outgoing, "upsample3d" if temporal == 2 else "upsample2d")
            # Unlike 2.1, every spatial upsampler preserves its channel width.
            up.resample = [None, nn.Conv2d(outgoing, outgoing, 3, padding=1)]
            layers.append(up)
        self.upsamples = layers

    def __call__(self, x, feat_cache, feat_idx):
        initial = feat_cache[feat_idx[0]] is None
        y = x
        for layer in self.upsamples:
            y = layer(y, feat_cache=feat_cache, feat_idx=feat_idx)
            y = Decoder3d._materialize_decode_state(y, feat_cache)
        factor, d = self.temporal, self.outgoing
        if not factor:
            return y
        b, c, t, h, w = x.shape
        u = mx.repeat(x, d * factor * 4 // c, axis=1).reshape(b, d, factor, 2, 2, t, h, w)
        u = u.transpose(0, 1, 5, 2, 6, 3, 7, 4).reshape(b, d, t * factor, h * 2, w * 2)
        if initial:
            u = u[:, :, factor - 1:]
        if u.shape != y.shape:
            raise ValueError("residual upsample geometry")
        return y + u


class Decoder22(Decoder3d):
    def __init__(self):
        nn.Module.__init__(self)
        self.conv1 = CausalConv3d(48, 1024, 3, padding=1)
        self.middle = [ResidualBlock(1024, 1024), AttentionBlock(1024),
                       ResidualBlock(1024, 1024)]
        self.upsamples = [Stage(1024, 1024, 2), Stage(1024, 1024, 2),
                          Stage(1024, 512, 1), Stage(512, 256, 0)]
        self.head = [RMS_norm(256, images=False), None, CausalConv3d(256, 12, 3, padding=1)]

    def cache_slot_count(self):
        # input, middle, stage residuals, temporal resamplers, output
        return 1 + 4 + 4 * 3 * 2 + 2 + 1

    def __call__(self, x, feat_cache, feat_idx, check_cancel=None):
        if (x.ndim != 5 or x.shape[:3] != (1, 48, 1) or min(x.shape[3:]) < 1
                or x.dtype != mx.float32 or feat_idx != [0]
                or len(feat_cache) != self.cache_slot_count()
                or sum(v is None for v in feat_cache) not in (0, len(feat_cache))):
            raise ValueError("expected one FP32 slice and an intact cache")
        if (any(d % 2 != 0 for d in x.shape[3:]) or
                {i for i, v in enumerate(feat_cache) if v is _CACHE_REPEATED} not in (set(), {11, 18}) or
                not mx.all(mx.isfinite(x)).item()):
            raise ValueError("invalid grid, temporal sentinel or latent value")
        if feat_cache[0] is not None:
            first = feat_cache[11] is _CACHE_REPEATED
            if isinstance(feat_cache[0], mx.array) and feat_cache[0].ndim == 5:
                if first != (feat_cache[0].shape[2] == 1):
                    raise ValueError("temporal phase mismatch")
            channels = [48] + [1024] * 19 + [512] * 6 + [256] * 6
            scales = [1] * 12 + [2] * 7 + [4] * 6 + [8] * 7
            finite = []
            for c, ch, scale in zip(feat_cache, channels, scales, strict=True):
                if c is _CACHE_REPEATED:
                    continue
                if (not isinstance(c, mx.array) or c.dtype != mx.float32 or c.ndim != 5
                        or c.shape != (1, ch, 1 if first else 2, x.shape[3] * scale, x.shape[4] * scale)):
                    raise ValueError("incompatible temporal state")
                finite.append(mx.all(mx.isfinite(c)))
            if not mx.all(mx.stack(finite)).item():
                raise ValueError("nonfinite temporal state")
        # Publish only complete state. A cancelled slice can be retried from the same input.
        next_cache = feat_cache.copy()
        idx = [0]
        y = super().__call__(x, next_cache, idx, check_cancel=check_cancel)
        if idx[0] != len(next_cache) or any(v is None for v in next_cache):
            raise ValueError("incomplete temporal state")
        if check_cancel is not None:
            check_cancel()
        feat_cache[:] = next_cache
        feat_idx[:] = idx
        return y

    @classmethod
    def from_reference(cls, state):
        """Load one reference tensor at a time. Only the input axis of convolutions moves."""
        import numpy as np
        decoder = cls()
        shapes = {k: v.shape for k, v in tree_flatten(decoder.parameters())}
        if shapes.keys() != state.keys():
            raise ValueError(("decoder tensor set", shapes.keys() ^ state.keys()))
        for key, value in state.items():
            array = value.detach().numpy()
            if array.dtype != np.float32:
                raise ValueError(("weight precision", key))
            if key.endswith(".weight") and array.ndim in (4, 5):
                array = np.moveaxis(array, 1, -1)
            if array.shape != shapes[key] or not math.prod(array.shape):
                raise ValueError((key, array.shape, shapes[key]))
            tensor = mx.array(np.ascontiguousarray(array))
            mx.eval(tensor)
            decoder.load_weights([(key, tensor)], strict=False)
        return decoder
