"""Offline comparison with a pinned official Wan2.2 model.py, on CPU."""
import hashlib
import os
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[4] / "Backends/Video/Tests"))
import test_wan_numerics as n
from ti2v import condition

torch, mx, v = n.torch, n.mx, n.vendor
p = Path(os.environ["D_WAN22_MODEL"])
if hashlib.sha256(p.read_bytes()).hexdigest() != (
    "8b39115298ca7322806c19b3165b3f435a94fe4a58f0624aec24f8e7f4997432"
):
    raise ValueError("Unexpected reference")
ref = n._selected_namespace(
    p,
    functions=("sinusoidal_embedding_1d", "rope_params", "rope_apply"),
    classes=("WanRMSNorm", "WanLayerNorm", "WanSelfAttention",
             "WanCrossAttention", "WanAttentionBlock"),
    injected=dict(torch=torch, nn=torch.nn, flash_attention=n.official_attention.attention))


class DiT(unittest.TestCase):
    def setUp(self):
        mx.set_default_device(mx.cpu)

    def test_padded_landscape_preserves_update_after_first(self):
        x = mx.arange(48 * 3 * 4 * 6, dtype=mx.float32).reshape(48, 3, 4, 6)
        first = -mx.ones_like(x[:, :1])
        y, steps = condition(x, first, 70., 20)
        self.assertEqual(steps.tolist(), [[0.] * 6 + [70.] * 14])
        self.assertTrue(mx.array_equal(y[:, :1], first).item())
        self.assertTrue(mx.array_equal(y[:, 1:], x[:, 1:]).item())

    def test_reject_grid(self):
        x = mx.zeros((48, 2, 4, 4))
        for a, b, count in ((x, x, 8), (x, None, 7), (x[:, :, :, 1:], None, 8),
                            (x, x[:, :1].astype(mx.bfloat16), 8), (x[:16], None, 8)):
            with self.assertRaises(ValueError):
                condition(a, b, 700., count)

    @torch.no_grad()
    def test_mixed(self):
        kw = dict(dim=24, ffn_dim=48, num_heads=2, window_size=(-1, -1),
                  qk_norm=True, cross_attn_norm=True, eps=1e-6)
        a = ref.WanAttentionBlock(**kw).float().eval()
        n._fill_parameters(a, 42, scale=0.04)
        n._install_bfloat16_autocast_boundaries(a)
        b = v.transformer.WanAttentionBlock(**kw)
        n._copy_wan_block(a, b)
        r = torch.Generator().manual_seed(42)

        def sample(k):
            return (torch.randn(1, k, 24, generator=r) * 0.08).bfloat16()

        first, noise, ctx = sample(4), sample(8), sample(5)
        ft = torch.cat([ref.rope_params(16, 4)] * 3, dim=1)
        fm = mx.concatenate([v.rope.rope_params(16, 4)] * 3, axis=1)
        grid = [(2, 2, 2)]
        for still in (False, True):
            x = torch.cat([first, noise[:, 4:]], 1) if still else noise
            t = torch.full((8,), 700.)
            latents = mx.arange(48 * 2 * 4 * 4, dtype=mx.float32).reshape(48, 2, 4, 4)
            frame = -mx.ones_like(latents[:, :1]) if still else None
            native, ts = condition(latents, frame, 700., 8)
            if still:
                t[:4] = 0.
                self.assertTrue(mx.array_equal(native[:, :1], frame).item())
                self.assertTrue(mx.array_equal(native[:, 1:], latents[:, 1:]).item())
                restored, _ = condition(native + 1., frame, 0., 8)
                self.assertTrue(mx.array_equal(restored[:, :1], frame).item())
            else:
                self.assertTrue(mx.array_equal(native, latents).item())
            self.assertEqual(ts[0].tolist(), t.tolist())
            e = ref.sinusoidal_embedding_1d(24, t).float()
            f = v.model.sinusoidal_embedding_1d(24, ts[0])
            n._assert_close(self, f, e, "time")
            e = e.reshape(1, 8, 1, 24).expand(1, 8, 6, 24)
            f = mx.broadcast_to(f.reshape(1, 8, 1, 24), (1, 8, 6, 24))
            out = a(x, e, torch.tensor([8]), torch.tensor(grid), ft, ctx, None)

            def run(m):
                return b(n._to_mx(x), m, [8], grid, fm, n._to_mx(ctx))

            y = run(f)
            self.assertEqual(y.dtype, mx.float32)
            n._assert_close(self, y, out, f"first={still}", atol=n.BF16_ATOL, rtol=n.BF16_RTOL)
            if still:
                self.assertGreater(mx.max(mx.abs(y - run(f[:, -1:]))).item(), 0.02)

            # The preceding probe broadcasts a single modulation vector.
            # Check the distinct shift/scale/gate rows used by the actual block.
            cfg = n._tiny_model_config()
            cfg.freq_dim = 24
            m = v.model.WanModel(cfg)
            nn = torch.nn
            net = nn.Sequential(nn.Linear(24, 24), nn.SiLU(), nn.Linear(24, 24),
                                nn.SiLU(), nn.Linear(24, 144)).float().eval()
            n._fill_parameters(net, 641, scale=0.14)
            n._copy_linear(net[0], m.time_embedding_0)
            n._copy_linear(net[2], m.time_embedding_1)
            n._copy_linear(net[4], m.time_projection)
            z = v.model.sinusoidal_embedding_1d(24, ts)
            h = m.time_embedding_1(m.time_embedding_act(m.time_embedding_0(z)))
            mod = m.time_projection(m.time_projection_act(h)).reshape(1, 8, 6, 24)
            gold = net(ref.sinusoidal_embedding_1d(24, t).float()).reshape(1, 8, 6, 24)
            self.assertEqual(mod.dtype, mx.float32)
            self.assertEqual(len({tuple(row) for row in mod[0, 0].tolist()}), 6)
            if still:
                self.assertFalse(mx.array_equal(mod[:, 0], mod[:, 4]).item())
            n._assert_close(self, mod, gold, f"six-way first={still}")
            expected = a(x, gold, torch.tensor([8]), torch.tensor(grid), ft, ctx, None)
            n._assert_close(self, run(mod), expected, f"projected block first={still}",
                            atol=n.BF16_ATOL, rtol=n.BF16_RTOL)


if __name__ == "__main__":
    unittest.main()
