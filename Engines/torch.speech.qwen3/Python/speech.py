"""Signed d-engine/1 provider for the pinned CustomVoice recipe."""
import gc
import json
from d_audio_process import local, verify, destination, publish, with_access
from d_audio_contract import float32_wave_payload

REVISION = "85e237c12c027371202489a0ec509ded67b5e4b5"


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


def release():
    # CPU tensors are request-local. Drop reference cycles before the host
    # publishes its terminal packet; never initialize a device for cleanup.
    gc.collect()


@with_access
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
