"""Signed d-engine/1 provider for the pinned CustomVoice recipe."""
import gc
import hashlib
import json
import os
from pathlib import Path
import stat
from d_audio_contract import float32_wave_payload
from urllib.parse import unquote, urlsplit
from uuid import UUID

REVISION = "85e237c12c027371202489a0ec509ded67b5e4b5"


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


def read_text(root):
    # Load only the three verified tokenizer components. Never probe extra files
    # in a user-provided directory or import code from the installation.
    from transformers import AddedToken, Qwen2Tokenizer
    cfg = json.loads((root / "tokenizer_config.json").read_bytes())
    added = {int(k): AddedToken(**v) for k, v in cfg["added_tokens_decoder"].items()}
    return Qwen2Tokenizer(vocab_file=str(root / "vocab.json"), merges_file=str(root / "merges.txt"),
                          added_tokens_decoder=added, additional_special_tokens=cfg["additional_special_tokens"])


def render(root, text, speaker, seed):
    import torch
    from safetensors.torch import load_file
    import speech_core

    config = json.loads((root / "config.json").read_bytes())
    codec = root / "speech_tokenizer"
    config["decoder"] = json.loads((codec / "config.json").read_bytes())["decoder_config"]
    ids = speech_core.tokens(read_text(root), text)
    model = load_file(root / "model.safetensors")
    decoder = {name: tensor for name, tensor in load_file(codec / "model.safetensors").items()
               if name.startswith("decoder.")}
    if not model or not decoder or any(t.dtype != torch.bfloat16 for t in model.values()) or any(
            t.dtype != torch.float32 for t in decoder.values()) or model.keys() & decoder.keys():
        raise ValueError("unexpected speech weights")
    return speech_core.generate(model | decoder, config, ids, speaker, seed)


def wav(audio):
    if audio.ndim != 3 or audio.shape[:2] != (1, 1) or not 0 < audio.numel() <= 8192 * 1920:
        raise ValueError("invalid speech audio")
    pcm = audio.flatten().numpy().astype("<f4", copy=False).tobytes()
    return float32_wave_payload(pcm, 1, 24000)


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
        raise ValueError("Invalid speech destination")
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


def release():
    # CPU tensors are request-local. Drop reference cycles before the host
    # publishes its terminal packet; never initialize a device for cleanup.
    gc.collect()


def run(declaration, payload, emit):
    from d_engine import EngineFault
    call = payload["invocation"]
    model = payload["model"]
    if (not declaration["offered"] or declaration["revision"] != REVISION or
            model["revision"] != REVISION or not model.get("installationID") or
            declaration["id"] != call["modelID"] or call["task"] != "speech.generate" or
            call.get("method") is not None or payload["memoryBudgetBytes"] < sum(declaration["memory"].values())):
        raise EngineFault("inputIntegrityChanged", "Invalid speech binding")
    data, = call["inputs"]["text"]
    text = data["text"]["_0"]
    speaker = call["parameters"]["speaker"]
    seed = call["seed"]
    root = local(model["directory"])
    target = destination(call["outputDirectory"], payload["id"])
    try:
        verify(root, declaration["files"])
    except (OSError, ValueError) as exc:
        raise EngineFault("inputIntegrityChanged", "Speech model content changed") from exc
    raw = wav(render(root, text, speaker, seed))
    path = publish(target, raw)
    return {"artifacts": [{"url": path.as_uri(), "mediaType": "audio/wav"}],
            "metadata": {"modelRevision": REVISION, "seed": str(seed), "speaker": speaker}}
