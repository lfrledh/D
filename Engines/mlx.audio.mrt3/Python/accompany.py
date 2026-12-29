"""Signed local accompaniment provider. Never imports model-directory code."""
import gc
import sys
import hashlib
from d_audio_process import local, verify, destination, publish, with_access
from d_audio_contract import ContractError, float32_wave_payload

REVISION = "d432ee581d834114ee99e1b11cca1b1d91f5b61b"


def input_track(source):
    import numpy as np
    import struct
    from d_audio_contract import read_regular_file, wave_chunks
    path = local(source["url"])
    raw, _ = read_regular_file(path, max_bytes=128 << 20, label="accompaniment source")
    if hashlib.sha256(raw).hexdigest() != source["sha256"]:
        raise ValueError("Audio content changed")
    fmt, data = wave_chunks(raw)
    codec, channels, rate, bps, block, bits = struct.unpack_from("<HHIIHH", fmt)
    if (channels not in (1, 2) or not 8000 <= rate <= 192000 or
            block != channels * (bits // 8) or bps != rate * block or
            (codec, bits) not in ((1, 16), (1, 24), (1, 32), (3, 32)) or
            rate != source["sampleRate"] or channels != source["channels"] or
            not 0 < source["frameCount"] <= rate * 120 or len(data) != source["frameCount"] * block):
        raise ValueError("Invalid source format or duration")
    if codec == 3:
        pcm = np.frombuffer(data, "<f4")
    elif bits == 24:
        tri = np.frombuffer(data, np.uint8).reshape(-1, 3).astype(np.int32)
        integer = tri[:, 0] | tri[:, 1] << 8 | tri[:, 2] << 16
        pcm = ((integer ^ 8388608) - 8388608).astype(np.float32) / np.float32(8388608)
    else:
        pcm = np.frombuffer(data, "<i2" if bits == 16 else "<i4").astype(np.float32) / np.float32(2**(bits - 1))
    if not np.isfinite(pcm).all():
        raise ValueError("Nonfinite samples")
    pcm = pcm.reshape(-1, channels)
    if rate != 48000:
        # Same real FFT padding and ceil length as the reference offline loader.
        # Keep the final partial step for the encoder to flush.
        from scipy.fft import next_fast_len
        from scipy.signal import resample
        n = len(pcm)
        padded = next_fast_len(n, real=True)
        target = (n * 48000 + rate - 1) // rate
        pcm = np.pad(pcm, ((0, padded - n), (0, 0)))
        pcm = resample(pcm, (padded * 48000 + rate - 1) // rate, axis=0)[:target].astype(np.float32)
    return pcm


def release():
    mx = sys.modules.get("mlx.core")
    if mx is not None:
        mx.synchronize()
    gc.collect()
    if mx is not None:
        mx.clear_cache()


@with_access
def run(declaration, payload, emit):
    from d_engine import EngineFault
    from d_mrt3_export import generate
    call, model = payload["invocation"], payload["model"]
    if (not declaration["offered"] or declaration["revision"] != REVISION or
            model["revision"] != REVISION or not model.get("installationID") or
            declaration["id"] != call["modelID"] or call["task"] != "music.generate" or
            call.get("method") is not None or payload["memoryBudgetBytes"] < sum(declaration["memory"].values())):
        raise EngineFault("inputIntegrityChanged", "Invalid accompaniment binding")
    text, = call["inputs"]["prompt"]
    source, = call["inputs"]["sourceAudio"]
    source = source["audioSource"]["_0"]
    role = call["parameters"]["role"]
    seed = call["seed"]
    root = local(model["directory"])
    target = destination(call["outputDirectory"], payload["id"])
    try:
        verify(root, declaration["files"])
        samples = input_track(source)
    except (OSError, ValueError, ContractError) as exc:
        raise EngineFault("inputIntegrityChanged", "Accompaniment input changed") from exc
    # The parent owns cancellation of the entire isolated engine process.
    pcm = generate(root, text["text"]["_0"], samples, 48000, role, seed, lambda: False)
    if len(pcm) != (source["frameCount"] * 48000 + source["sampleRate"] - 1) // source["sampleRate"]:
        raise EngineFault("execution", "Accompaniment length changed")
    raw = float32_wave_payload(pcm.astype("<f4", copy=False).tobytes(), 2, 48000)
    path = publish(target, raw)
    return {"artifacts": [{"url": path.as_uri(), "mediaType": "audio/wav"}],
            "metadata": {"modelRevision": REVISION, "seed": str(seed), "role": role,
                         "inputSHA256": source["sha256"], "frames": str(len(pcm))}}
