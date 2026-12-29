"""Signed local accompaniment provider. Never imports model-directory code."""
import gc
import sys
import hashlib
import os
from pathlib import Path
import stat
from d_audio_contract import ContractError, float32_wave_payload
from urllib.parse import unquote, urlsplit
from uuid import UUID

REVISION = "d432ee581d834114ee99e1b11cca1b1d91f5b61b"


def local(value):
    uri = urlsplit(value)
    if uri.scheme != "file" or uri.netloc or uri.query or uri.fragment:
        raise ValueError("invalid location")
    path = Path(unquote(uri.path))
    if not path.is_absolute() or path.resolve(strict=True) != path:
        raise ValueError("non-canonical location")
    return path


def verify(root, items):
    for item in items:
        path = root / item["path"]
        if not path.is_relative_to(root) or path.resolve(strict=True) != path:
            raise ValueError("invalid model path")
        with open(path, "rb", opener=lambda name, flags: os.open(
                name, flags | os.O_NONBLOCK | os.O_NOFOLLOW)) as source:
            record = os.fstat(source.fileno())
            if not stat.S_ISREG(record.st_mode) or record.st_size != item["size"]:
                raise ValueError("invalid model file")
            if item.get("digestAlgorithm") == "gitBlobSHA1":
                digest = hashlib.sha1(f"blob {record.st_size}\0".encode())
            else:
                digest = hashlib.sha256()
            remaining = record.st_size
            while remaining:
                block = source.read(min(remaining, 1 << 20))
                if not block:
                    raise ValueError("incomplete model")
                digest.update(block)
                remaining -= len(block)
            if source.read(1) or digest.hexdigest() != item["sha256"]:
                raise ValueError("model hash mismatch")


def destination(url, job):
    name = str(UUID(job)).lower()
    output = urlsplit(url)
    here = Path.cwd()
    target = Path(unquote(output.path))
    if target == here:
        target = target / (name + "-" + str(UUID(bytes=os.urandom(16))))
    if (output.scheme != "file" or output.netloc or output.query or output.fragment or target.name != target.name.lower() or
            target.parent != here or
            target.name[:37] != name + "-" or len(target.name) != 73):
        raise ValueError("Invalid audio destination")
    UUID(target.name[37:])
    return target


def publish(target, raw):
    # Reject even an empty directory belonging to an earlier request.
    task = target.name
    os.mkdir(task, mode=0o700)
    parent = os.open(task, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.mkdir("job", mode=0o700, dir_fd=parent)
        folder = os.open("job", os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
        try:
            with open("output.wav", "xb", opener=lambda name, flags: os.open(
                    name, flags | os.O_NOFOLLOW, 0o600, dir_fd=folder)) as handle:
                handle.write(raw)
                handle.flush()
                os.fsync(handle.fileno())
        finally:
            os.close(folder)
    finally:
        os.close(parent)
    return target / "job/output.wav"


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
