"""Small FP32 components only. Supply the pinned, unpacked official wheel and tokenizer locally."""
import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import sys
import types
import torch
from transformers import Qwen2Tokenizer
from safetensors.torch import save_file

def official(root):
    # Only load the two modeling units and their config dependencies. Neither voice
    # cloning nor arbitrary pretrained/hub loading participates in the fixture.
    package = "qwen_tts.core"
    root = root / "qwen_tts/core"
    for name, path in [("qwen_tts",root.parent), (package,root),
                       (package+".models",root/"models"), (package+".tokenizer_12hz",root/"tokenizer_12hz")]:
        mod = types.ModuleType(name)
        mod.__path__ = [str(path)]
        sys.modules[name] = mod
    def load(name):
        file = root.joinpath(*name.split(".")).with_suffix(".py")
        spec = importlib.util.spec_from_file_location(package+"."+name,file)
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        body = file.read_bytes()
        assert hashlib.sha256(body).hexdigest() == DIGESTS[name]
        # Omit only eager imports for reference-voice extraction and the hub wrapper.
        # The forward paths below must work without either optional side dependency.
        for line in (b"from librosa.filters import mel as librosa_mel_fn",
                     b"from ...inference.qwen3_tts_tokenizer import Qwen3TTSTokenizer"):
            body = body.replace(line+b"\n", b"\n")
        exec(compile(body, str(file), "exec"), module.__dict__)
        return module
    load("models.configuration_qwen3_tts")
    load("tokenizer_12hz.configuration_qwen3_tts_tokenizer_v2")
    return load("models.modeling_qwen3_tts"), load("tokenizer_12hz.modeling_qwen3_tts_tokenizer_v2")

@torch.no_grad()
def main(root, wheel, dest):
    torch.manual_seed(20261228)
    torch.set_num_threads(2)
    torch.use_deterministic_algorithms(True)
    m,d=official(wheel)
    config=json.loads((root/"config.json").read_bytes())
    t=config["talker_config"]
    for c in [t,t["code_predictor_config"]]:
        c.update(num_attention_heads=4,num_key_value_heads=2,head_dim=8,num_hidden_layers=2,
                 hidden_size=32,intermediate_size=64,attn_implementation="eager",layer_types=None)
    t.update(text_hidden_size=16,rope_scaling={"rope_type":"default","mrope_section":[2,1,1],"interleaved":True})
    talker=m.Qwen3TTSTalkerForConditionalGeneration(m.Qwen3TTSTalkerConfig(**t)).eval()
    c=json.loads((root/"speech_tokenizer/config.json").read_bytes())["decoder_config"]
    c.update(num_attention_heads=4,num_key_value_heads=4,head_dim=8,num_hidden_layers=2,latent_dim=32,
             codebook_dim=16,decoder_dim=32,hidden_size=32,intermediate_size=64,
             attn_implementation="eager",sliding_window=4)
    decoder=d.Qwen3TTSTokenizerV2Decoder(d.Qwen3TTSTokenizerV2DecoderConfig(**c)).eval()
    # The official fixture initializes every codebook to zero. Make decoding nontrivial.
    for name, param in decoder.named_parameters():
        if name.endswith("embedding_sum"): param.normal_(std=0.1)
        if name.endswith("cluster_usage"): param.uniform_(0.3,1.3)
        if name.endswith("layer_scale.scale"): param.uniform_(0.1,0.4)
        if name.endswith(".bias"): param.uniform_(-0.04,0.04)
    tokens=Qwen2Tokenizer.from_pretrained(root,local_files_only=True)
    prompt="Hello, 小船。"
    ids=tokens("<|im_start|>assistant\n"+prompt+"<|im_end|>\n<|im_start|>assistant\n",return_tensors="pt").input_ids
    text=talker.text_projection(talker.get_text_embeddings()(ids))
    h=talker.model(inputs_embeds=text,use_cache=False).last_hidden_state
    primary=talker.codec_head(h)
    groups=torch.randint(0,2048,(1,16,8))
    extra,_=talker.forward_sub_talker_finetune(groups[:,:,0],h[:,-1])
    wave=decoder(groups)
    import transformers
    # Capture the official model input before sampling, for auto and dialect voices.
    prompts = {}
    class Collected(Exception):
        pass
    wrapper = types.SimpleNamespace(talker=talker, config=m.Qwen3TTSConfig(**config))
    def capture(**kwargs):
        prompts[speaker] = kwargs["inputs_embeds"].contiguous()
        raise Collected()
    talker.generate = capture
    for speaker in ("vivian", "eric"):
        try:
            m.Qwen3TTSForConditionalGeneration.generate(
                wrapper, input_ids=[ids], speakers=[speaker], languages=["auto"], non_streaming_mode=True)
        except Collected:
            pass
    print("FP32 oracle",torch.__version__,transformers.__version__, "seed",torch.initial_seed())
    print("frames",groups.shape,"wave",wave.shape, "range",wave.amin().item(),wave.amax().item())
    dest.mkdir(exist_ok=True)
    config["decoder"]=c
    (dest/"small.json").write_text(json.dumps(config))
    weights={"talker."+k:v.contiguous() for k,v in talker.state_dict().items()}
    weights.update({"decoder."+k:v.contiguous() for k,v in decoder.state_dict().items()})
    save_file(weights,str(dest/"small.safetensors"))
    save_file(dict(ids=ids,text=text,hidden=h,primary=primary,groups=groups,extra=extra,
                   waveform=wave.contiguous(), **prompts),str(dest/"expect.safetensors"))

DIGESTS = {
    "models.configuration_qwen3_tts": "f52867f14fde06a416dd14864d503ce6d13d0a08d5f5da30191e1c80c13f5d18",
    "tokenizer_12hz.configuration_qwen3_tts_tokenizer_v2": "9e30c24394b00cb0366d7da3482b7436468acc1cd3da1a6fe614a1d34653a5e3",
    "models.modeling_qwen3_tts": "25c42656bcf810f06ef6bc1839bd7083f3c8cfedac3a147c4060b4262b1c96a0",
    "tokenizer_12hz.modeling_qwen3_tts_tokenizer_v2": "844e8dd8c0182ef9c6463c874631c22ef3c5a4fd1899dd657016164cc5379628"
}

if __name__ == "__main__":
    parser=argparse.ArgumentParser()
    for name in ["source","extracted_wheel","output"]:
        parser.add_argument(name,type=Path)
    a=parser.parse_args()
    main(a.source,a.extracted_wheel,a.output)
