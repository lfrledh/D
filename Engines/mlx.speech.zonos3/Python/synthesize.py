"""d-engine/1. Offline synthesis only, with shipped voices from one pinned revision."""
import gc
import hashlib
import json
import os
import stat
import sys
from pathlib import Path
from d_audio_contract import float32_wave_payload
from d_audio_process import local, verify, destination, publish, with_access

REVISION = "c3b1320037be83fdbe57586bd6678573de1789f4"


def control_file(root, files, name):
    """Read a bounded control file once, pinning every child without links."""
    item = files[name]
    path = Path(name)
    if (path.is_absolute() or ".." in path.parts or not path.parts
            or not 0 < item["size"] <= 1 << 20):
        raise ValueError("Invalid speech component")
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    parent = os.open(root, flags)
    try:
        for part in path.parts[:-1]:
            child = os.open(part, flags, dir_fd=parent)
            os.close(parent)
            parent = child
        fd = os.open(path.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
    finally:
        os.close(parent)
    with os.fdopen(fd, "rb") as source:
        info = os.fstat(source.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_size != item["size"]:
            raise ValueError("Invalid speech component")
        data = source.read(info.st_size + 1)
    if len(data) != info.st_size or hashlib.sha256(data).hexdigest() != item["sha256"]:
        raise ValueError("Speech component changed")
    return data


def settings(root, declaration, call):
    # The caller has already verified the file digests. Never ask the loader
    # to search for optional unlisted files or resolve a caller-supplied path.
    files = {f["path"]: f for f in declaration["files"]}
    if not {"config.json", "model.safetensors", "tokenizer.json", "voices.json",
            "codec/model.safetensors", "codec/config.json", "conversion.json"} <= files.keys():
        raise ValueError("Missing speech components")
    config = json.loads(control_file(root, files, "config.json"))
    if config["backbone"]["text_tokenizer_spec"]["path"] != "tokenizer.json":
        raise ValueError("Unexpected tokenizer")
    voices = json.loads(control_file(root, files, "voices.json"))
    if (len(voices) != 27 or any(not isinstance(v, str) or not v.endswith(".embedding.npz")
            or Path(v).name != v or "voices/" + v not in files for v in voices.values())):
        raise ValueError("Unexpected voice file")
    params = call["parameters"]
    if set(params) != {"speaker", "language"} or set(call["inputs"]) != {"text"}:
        raise ValueError("Unsupported speech input")
    data, = call["inputs"]["text"]
    text = data["text"]["_0"]
    voice, language, seed = params["speaker"], params["language"], call["seed"]
    if (not isinstance(text, str) or not text.strip() or voice not in voices or language not in ("en", "zh", "ja")
            or type(seed) is not int or not 0 <= seed <= 0xFFFFFFFF):
        raise ValueError("Invalid speech parameters")
    codec = control_file(root, files, "codec/config.json")
    return (config, text, voice, language, seed, control_file(root, files, "voices/" + voices[voice]),
            codec, control_file(root, files, "tokenizer.json"))


def render(root, config, text, voice, language, seed, embedding, codec, tokenizer):
    import mlx.core as mx
    import numpy as np
    from zonos import Model, ModelConfig

    recipe = ModelConfig.from_dict(config)
    recipe.model_path = str(root)
    engine = Model(recipe)
    engine.load_weights(str(root / "model.safetensors"), strict=True)
    Model.post_load_hook(engine, tokenizer, voice, embedding, codec)
    sample = next(engine.generate(text, voice=voice, lang_code=language, seed=seed))
    mx.eval(sample.audio)
    pcm = np.asarray(sample.audio, dtype="<f4")
    if (sample.sample_rate != 44100 or pcm.ndim != 1 or not 0 < pcm.size <= 44100 * 150
            or not np.isfinite(pcm).all() or not pcm.any()):
        raise ValueError("Invalid speech signal")
    return float32_wave_payload(pcm.tobytes(), 1, 44100), sample.token_count


def release():
    gc.collect()
    mx = sys.modules.get("mlx.core")
    if mx is not None:
        mx.clear_cache()


@with_access
def run(declaration, payload, emit):
    from d_engine import EngineFault
    call, model = payload["invocation"], payload["model"]
    try:
        if (not declaration["offered"] or declaration["revision"] != REVISION or
                model["revision"] != REVISION or not model.get("installationID") or
                declaration["id"] != call["modelID"] or call["task"] != "speech.generate" or
                call.get("method") is not None or payload["memoryBudgetBytes"] < sum(declaration["memory"].values())):
            raise ValueError("Invalid speech binding")
        root = local(model["directory"])
        target = destination(call["outputDirectory"], payload["id"])
        verify(root, declaration["files"])
        args = settings(root, declaration, call)
    except (OSError, ValueError, KeyError, TypeError) as exc:
        raise EngineFault("inputIntegrityChanged", "Invalid speech installation or request") from exc
    raw, count = render(root, *args)
    path = publish(target, raw)
    return {"artifacts": [{"url": path.as_uri(), "mediaType": "audio/wav"}],
            "metadata": {"modelRevision": REVISION, "seed": str(call["seed"]),
                         "speaker": args[2], "language": args[3], "generatedTokens": str(count)}}
