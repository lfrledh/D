"""CPU FP32 comparison using a fixed, weights-only Wan 2.2 TI2V reference.

Set D_WAN22_REFERENCE to the verified offline harness directory and pass the
original Wan2.2_VAE.pth as the only argument. Run in isolated Python (-IB).
Reference provenance and pinned weights are recorded in docs/tasks/D-MODELS-01.md.
"""
from pathlib import Path
import hashlib
import os
import sys
import numpy as np
import torch
import mlx.core as mx

if not __debug__ or not sys.flags.isolated:
    raise RuntimeError("comparison requires isolated Python with assertions")
here = Path(__file__).resolve().parent
engine = here.parents[1]
refdir = Path(os.environ["D_WAN22_REFERENCE"]).resolve(strict=True)
pins = {
    "cpu_vae.py": "e7ea4596580ac4f5bc2479bd468671644bfdc519f31d9b301ca400bfa5aede97",
    "wan22/__init__.py": "af7e579ff187bb787125e451ca058f3384b653867c4f5ecca3fc48d57d2ccc2c",
    "wan22/vae2_2.py": "8a178017550310c638a010b57dd3a9c271f7945d55012dd80f22ce7fb291b3d1",
}
for name, expected in pins.items():
    assert hashlib.sha256((refdir / name).read_bytes()).hexdigest() == expected, name

sys.path[:0] = list(map(str, (here, engine / "Python", engine / "Vendor", refdir)))
import d_video_prepare
import wan21.vae
import cpu_vae
assert Path(d_video_prepare.__file__).resolve() == engine / "Python/d_video_prepare.py"
assert Path(wan21.vae.__file__).resolve() == engine / "Vendor/wan21/vae.py"
assert Path(cpu_vae.__file__).resolve() == refdir / "cpu_vae.py"
from cpu_vae import CPUImageVAE
from wan21.vae import CausalConv3d
mx.set_default_device(mx.cpu)
torch.set_num_threads(2)
def mapped(layer,shape):
    w,b=layer.weight.detach(),layer.bias.detach()
    if tuple(w.shape)!=shape or w.dtype!=torch.float32 or b.dtype!=torch.float32: raise ValueError('weights')
    o,i,k,_,_=shape
    m=CausalConv3d(i,o,k,padding=k//2)
    m.weight=mx.array(w.numpy().transpose(0,2,3,4,1).copy())
    m.bias=mx.array(b.numpy()); mx.eval(m.weight,m.bias)
    return m
ref=CPUImageVAE(Path(sys.argv[1]))
try:
    core=ref._model
    p=mapped(core.conv2,(48,48,1,1,1))
    q=mapped(core.decoder.conv1,(1024,48,3,3,3))
    z=np.random.default_rng(42).normal(size=(1,48,5,2,4)).astype('float32')
    mu,inv=[v.view(1,48,1,1,1) for v in ref._scale]
    with torch.inference_mode():
        x=core.conv2(torch.from_numpy(z)/inv+mu)
        target=core.decoder.conv1(x).numpy()
    a=p(mx.array(z)/mx.array(inv.numpy())+mx.array(mu.numpy()))
    def check(x,y):
        actual=np.asarray(x)
        assert actual.shape==y.shape and y.dtype==actual.dtype==np.float32 and np.isfinite(actual).all() and np.isfinite(y).all()
        np.testing.assert_allclose(actual,y,atol=3e-4,rtol=3e-4)
        print(actual.shape,np.abs(actual-y).max())
    check(a,x.numpy()); check(q(a),target)
    for i in range(5):
        cache=a[:,:,max(0,i-2):i] if i else None
        check(q(a[:,:,i:i+1],cache),target[:,:,i:i+1])
    from vae22 import Decoder22, unpack
    from wan21.vae import _CACHE_REPEATED
    dec = Decoder22.from_reference(core.decoder.state_dict())
    print("decoder keys",len(core.decoder.state_dict()))
    with torch.inference_mode():
        gold = core.decode(torch.from_numpy(z), ref._scale).numpy()
        core.clear_cache()
        cache = [None] * dec.cache_slot_count()
        seq = []
        for bad in (a[:,:,:1,:1,:], a[:,:,:1] * float("nan")):
            try: dec(bad,cache,[0])
            except ValueError: pass
            else: raise AssertionError("invalid grid or latent accepted")
        class Cancel(Exception): pass
        def interrupted():
            global calls
            calls+=1
            if calls==stop: raise Cancel()
        for i in range(5):
            idx, tx = [0], [0]
            if i==1:
                for j,bad in [(0,cache[0].astype(mx.float16)), (29,cache[29][:,:,:,:,:-1]),
                              (22,cache[22]*float("nan")), (3,_CACHE_REPEATED)]:
                    invalid=cache.copy()
                    invalid[j]=bad
                    prior=invalid.copy()
                    try: dec(a[:,:,i:i+1],invalid,idx)
                    except ValueError: pass
                    else: raise AssertionError("bad cache accepted")
                    assert idx==[0] and all(c is p for c,p in zip(invalid,prior,strict=True))
            if i==2:
                short = cache.copy()
                short[1] = short[1][:,:,:1]
                prior = short.copy()
                try: dec(a[:,:,i:i+1],short,idx)
                except ValueError as issue:
                    assert str(issue) == "incompatible temporal state"
                else: raise AssertionError("single truncated slot accepted")
                assert idx == [0] and all(x is y for x,y in zip(short,prior,strict=True))
                bad = cache.copy()
                bad[11] = bad[18] = _CACHE_REPEATED
                prior = bad.copy()
                try: dec(a[:,:,i:i+1],bad,idx)
                except ValueError: pass
                else: raise AssertionError("repeated sentinel accepted")
                assert idx==[0] and all(x is y for x,y in zip(bad,prior,strict=True))
            for stop in ((6,9) if i in (0,1) else ()):
                calls=0
                prior=cache.copy()
                try: dec(a[:,:,i:i+1],cache,idx,check_cancel=interrupted)
                except Cancel: pass
                else: raise AssertionError("cancellation not reached")
                assert idx==[0] and all(c is p for c,p in zip(cache,prior,strict=True))
            y = dec(a[:,:,i:i+1], cache, idx)
            o = core.decoder(x[:,:,i:i+1], core._feat_map, tx, i==0)
            print("chunk",i,"pointers",idx,tx,y.shape,o.shape)
            assert idx == tx == [32] and y.shape[2] == (1 if not i else 4)
            assert all(v is None for v in core._feat_map[32:])
            check(y,o.numpy())
            for j, c in enumerate(cache):
                r = core._feat_map[j]
                if not i and j in (11,18):
                    assert c is _CACHE_REPEATED and r == 'Rep'
                else:
                    assert c.shape == tuple(r.shape) and c.shape[2] <= 2,(i,j,c.shape,r.shape)
                    print("cache",i,j,end=" ")
                    check(c,r.numpy())
            seq.append(y)
        rgb = unpack(mx.concatenate(seq,axis=2))
        assert rgb.shape == (1,3,17,32,64)
        check(rgb,gold)
        check(unpack(dec(a[:,:,:1],[None]*32,[0])),gold[:,:,:1])
        print("MLX-peak",mx.get_peak_memory())
finally:
    ref.close()
