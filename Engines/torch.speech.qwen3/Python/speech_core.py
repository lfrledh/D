"""CustomVoice inference equations. Local tensors only, batch one, no voice cloning."""
import math
import torch
from torch.nn import functional as F


def tokens(tokenizer, text):
    if not text.strip() or any(k in text for k in tokenizer.all_special_tokens):
        raise ValueError("invalid speech text")
    return tokenizer("<|im_start|>assistant\n" + text + "<|im_end|>\n<|im_start|>assistant\n",
                     return_tensors="pt").input_ids


def linear(w, name, x):
    return F.linear(x, w[name + ".weight"], w.get(name + ".bias"))


def project(w, ids):
    embedded = F.embedding(ids, w["talker.model.text_embedding.weight"])
    mid = linear(w, "talker.text_projection.linear_fc1", embedded)
    return linear(w, "talker.text_projection.linear_fc2", F.silu(mid))


def transformer(w, base, c, x, cache=None):
    def norm(name, y):
        f = y.float()
        gain = (f.square().mean(-1, keepdim=True) + c["rms_norm_eps"]).rsqrt()
        return (f * gain).to(y.dtype) * w[name + ".weight"]

    size = c["head_dim"]
    start = 0 if not cache else cache[0][0].shape[-2]
    length = x.shape[1]
    position = torch.arange(start, start + length)
    if start + length > c["max_position_embeddings"]:
        raise ValueError("position capacity")
    # All three axes have the same positions for the single unpadded speech request.
    angle = position[:, None] / (c["rope_theta"] ** (torch.arange(0, size, 2).float() / size))
    cos = angle.cos().repeat(1, 2).to(x.dtype)
    sin = angle.sin().repeat(1, 2).to(x.dtype)
    age = position[:, None] - torch.arange(start + length)
    valid = age >= 0
    if c.get("sliding_window"):
        valid &= age < c["sliding_window"]
    for i in range(c["num_hidden_layers"]):
        p = f"{base}.layers.{i}."
        a = p + "self_attn."
        inp = norm(p + "input_layernorm", x)

        def head(key, count):
            h = linear(w, a + key + "_proj", inp).view(1, length, count, size)
            if a + key + "_norm.weight" in w:
                h = norm(a + key + "_norm", h)
            h = h.transpose(1, 2)
            if key == "v":
                return h
            first, second = h.chunk(2, dim=-1)
            return h * cos + torch.cat([-second, first], -1) * sin

        kv = c["num_key_value_heads"]
        query = head("q", c["num_attention_heads"])
        k, v = head("k", kv), head("v", kv)
        if cache is not None:
            if i in cache:
                k = torch.cat([cache[i][0], k], dim=2)
                v = torch.cat([cache[i][1], v], dim=2)
            cache[i] = (k, v)
        copies = c["num_attention_heads"] // kv
        scores = (query @ k.repeat_interleave(copies, dim=1).transpose(-1, -2)) / math.sqrt(size)
        prob = scores.masked_fill(~valid, -torch.inf).softmax(dim=-1, dtype=torch.float32)
        value = prob.to(x.dtype) @ v.repeat_interleave(copies, dim=1)
        attn = linear(w, a + "o_proj", value.transpose(1, 2).reshape(1, length, -1))
        x = x + attn * w.get(p + "self_attn_layer_scale.scale", 1)
        h = norm(p + "post_attention_layernorm", x)
        gate = F.silu(linear(w, p + "mlp.gate_proj", h))
        mlp = linear(w, p + "mlp.down_proj", gate * linear(w, p + "mlp.up_proj", h))
        x = x + mlp * w.get(p + "mlp_layer_scale.scale", 1)
    return norm(base + ".norm", x)


def embedding(w, group, ids):
    name = ("talker.model.codec_embedding" if group == 0 else
            f"talker.code_predictor.model.codec_embedding.{group-1}")
    return F.embedding(ids, w[name + ".weight"])


def residuals(w, c, last, initial, take):
    cache = {}
    units = [embedding(w, 0, initial)]
    x = torch.cat([last, units[0]], 1)
    codes = [initial]
    for i in range(c["num_code_groups"] - 1):
        h = transformer(w, "talker.code_predictor.model", c["code_predictor_config"], x, cache)
        logits = linear(w, f"talker.code_predictor.lm_head.{i}", h[:, -1:])
        code = take(i, logits)
        x = embedding(w, i + 1, code)
        codes.append(code)
        units.append(x)
    return torch.cat(codes, dim=1), torch.cat(units, dim=1).sum(1, keepdim=True)


def decode(w, c, ids):
    def rvq(name, start, end):
        base = "decoder.quantizer.rvq_" + name
        vectors = []
        for i in range(start, end):
            k = f"{base}.vq.layers.{i-start}._codebook."
            table = w[k + "embedding_sum"] / w[k + "cluster_usage"].clamp_min(1e-5)[:, None]
            vectors.append(F.embedding(ids[:, i], table).transpose(1, 2))
        return F.conv1d(sum(vectors), w[base + ".output_proj.weight"])

    def conv(key, x, dilation=1, groups=1, up=0):
        weight, bias = w[key + ".conv.weight"], w[key + ".conv.bias"]
        if up:
            y = F.conv_transpose1d(x, weight, bias, stride=up)
            return y[..., :x.shape[-1] * up]
        padded = F.pad(x, ((weight.shape[-1] - 1) * dilation, 0))
        return F.conv1d(padded, weight, bias, dilation=dilation, groups=groups)

    def snake(key, x):
        alpha, beta = [w[key + "." + name].exp().view(1, -1, 1) for name in ("alpha", "beta")]
        return x + torch.sin(alpha * x).square() / (beta + 1e-9)

    split = c["num_semantic_quantizers"]
    z = rvq("first", 0, split) + rvq("rest", split, c["num_quantizers"])
    z = conv("decoder.pre_conv", z).transpose(1, 2)
    pre = "decoder.pre_transformer"
    z = transformer(w, pre, c, linear(w, pre + ".input_proj", z))
    z = linear(w, pre + ".output_proj", z).transpose(1, 2)
    for index, up in enumerate(c["upsampling_ratios"]):
        p = f"decoder.upsample.{index}."
        z = conv(p + "0", z, up=up)
        p += "1."
        h = conv(p + "dwconv", z, groups=z.shape[1]).transpose(1, 2)
        h = F.layer_norm(h, [h.shape[-1]], w[p + "norm.weight"], w[p + "norm.bias"], 1e-6)
        h = linear(w, p + "pwconv2", F.gelu(linear(w, p + "pwconv1", h)))
        z = z + (h * w[p + "gamma"]).transpose(1, 2)
    z = conv("decoder.decoder.0", z)
    for i, up in enumerate(c["upsample_rates"], 1):
        p = f"decoder.decoder.{i}.block."
        z = conv(p + "1", snake(p + "0", z), up=up)
        for n, dilation in enumerate((1, 3, 9), 2):
            b = p + str(n) + "."
            h = conv(b + "conv1", snake(b + "act1", z), dilation=dilation)
            z = z + conv(b + "conv2", snake(b + "act2", h))
    index = len(c["upsample_rates"]) + 1
    z = snake(f"decoder.decoder.{index}", z)
    return conv(f"decoder.decoder.{index+1}", z).clamp(-1, 1)


def sample_logits(original, history=(), stop=None):
    # Pinned generation recipe. Apply the repetition penalty once per distinct id.
    logits = original.float().clone()
    if history:
        seen = sorted(set(history))
        used = logits[..., seen]
        logits[..., seen] = torch.where(used < 0, used * 1.05, used / 1.05)
    if stop is not None:
        eos = logits[..., stop].clone()
        logits[..., -1024:] = -torch.inf
        if len(history) >= 2:
            logits[..., stop] = eos
    logits /= 0.9
    threshold = logits.topk(50, dim=-1).values[..., -1:]
    return logits.masked_fill(logits < threshold, -torch.inf)


def prompt(w, c, ids, speaker):
    t = c["talker_config"]
    prefix = [t["codec_nothink_id"], t["codec_think_bos_id"], t["codec_think_eos_id"]]
    dialect = t["spk_is_dialect"][speaker]
    if dialect:
        prefix = [t["codec_think_id"], t["codec_think_bos_id"],
                  t["codec_language_id"][dialect], t["codec_think_eos_id"]]
    prefix.extend([t["spk_id"][speaker], t["codec_pad_id"]])
    bos, eos, pad = project(w, torch.tensor([[c["tts_bos_token_id"], c["tts_eos_token_id"],
                                             c["tts_pad_token_id"]]])).chunk(3, 1)
    head = torch.cat([pad.expand(-1, len(prefix)-1, -1), bos], dim=1)
    head = head + embedding(w, 0, torch.tensor([prefix]))
    text = torch.cat([project(w, ids[:, 3:-5]), eos], dim=1)
    text = text + embedding(w, 0, torch.tensor([[t["codec_pad_id"]]]))
    first = pad + embedding(w, 0, torch.tensor([[t["codec_bos_id"]]]))
    return torch.cat([project(w, ids[:, :3]), head, text, first], dim=1), pad


@torch.inference_mode()
def generate(w, config, ids, speaker, seed):
    t = config["talker_config"]
    if ids.shape[1] > 1024:
        raise ValueError("speech input too long")
    x, pad = prompt(w, config, ids, speaker)
    rng = torch.Generator().manual_seed(seed)
    history, frames, cache = [], [], {}
    eos = t["codec_eos_token_id"]

    def choose(logits):
        return torch.multinomial(logits.flatten().softmax(dim=0), 1, generator=rng).reshape(1, 1)

    for _ in range(8192):
        last = transformer(w, "talker.model", t, x, cache)[:, -1:]
        logits = linear(w, "talker.codec_head", last)
        first = choose(sample_logits(logits, history, eos))
        if first.item() == eos:
            break
        history.append(first.item())
        frame, feature = residuals(w, t, last, first, lambda _, z: choose(sample_logits(z)))
        x = pad + feature
        frames.append(frame)
    else:
        raise ValueError("speech did not reach EOS")
    codes = torch.stack(frames, dim=2)
    portions = []
    for start in range(0, len(frames), 300):
        # Retain the same left context as the 12 Hz speech tokenizer.
        offset = min(25, start)
        wave = decode(w, config["decoder"], codes[..., start-offset:start+300])
        portions.append(wave[..., offset * 1920:])
    audio = torch.cat(portions, dim=-1)
    if audio.shape != (1, 1, 1920 * len(frames)) or not torch.isfinite(audio).all():
        raise ValueError("invalid decoder result")
    return audio
