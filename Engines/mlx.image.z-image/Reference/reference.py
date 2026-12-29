"""Offline component oracle, not a weight downloader. Use an isolated fixture root."""
import argparse
import json
from pathlib import Path


def run(root):
    import torch
    from diffusers import AutoencoderKL, FlowMatchEulerDiscreteScheduler, ZImageTransformer2DModel
    from transformers import Qwen3Config, Qwen3Model, AutoTokenizer
    from safetensors.torch import save_file
    import diffusers, transformers

    torch.set_num_threads(2)
    torch.manual_seed(20261228)
    torch.use_deterministic_algorithms(True)
    print(torch.__version__, transformers.__version__, diffusers.__version__)
    tokenizer = AutoTokenizer.from_pretrained(root / "tokenizer", local_files_only=True)
    prompt = "An orange boat on a quiet lake. 远山倒影"
    chat = tokenizer.apply_chat_template([dict(role="user", content=prompt)],
                                        enable_thinking=True, tokenize=False, add_generation_prompt=True)
    batch = tokenizer(chat, padding="max_length", truncation=False, max_length=64, return_tensors="pt")
    cfg = Qwen3Config(vocab_size=151936, hidden_size=32, intermediate_size=64, num_hidden_layers=2,
                      num_attention_heads=4, num_key_value_heads=2, head_dim=8, rope_theta=1e6,
                      max_position_embeddings=4096, use_cache=False, tie_word_embeddings=True)
    text = Qwen3Model(cfg).eval()
    root.joinpath("text_encoder").mkdir()
    text.config.to_json_file(root / "text_encoder/config.json", use_diff=False)
    save_file({"model." + k: v for k, v in text.state_dict().items()}, root / "text_encoder/model.safetensors")
    mask = batch.attention_mask.bool()
    hidden = text(input_ids=batch.input_ids, attention_mask=mask, output_hidden_states=True).hidden_states[-2][0][mask[0]]
    print("text", hidden.shape)
    backbone = ZImageTransformer2DModel(in_channels=16, dim=64, n_heads=4, n_kv_heads=4,
        n_layers=2, n_refiner_layers=1, axes_dims=[4, 6, 6], axes_lens=[256, 32, 32],
        cap_feat_dim=32, all_patch_size=(2,), all_f_patch_size=(1,), norm_eps=1e-5,
        qk_norm=True, rope_theta=256., t_scale=1000.).eval()
    for name, p in backbone.named_parameters():
        if "pad_token" in name:
            p.normal_(0, 0.02)
    save_file(backbone.state_dict(), root / "denoiser.safetensors")
    scheduler = FlowMatchEulerDiscreteScheduler(num_train_timesteps=1000, shift=3., use_dynamic_shifting=False)
    scheduler.sigma_min = 0.
    scheduler.set_timesteps(9)
    scheduler.set_begin_index(0)
    sigmas = scheduler.sigmas
    x = torch.randn(1, 16, 8, 12)
    t = scheduler.timesteps[3]
    scheduler.set_begin_index(3)
    y = backbone([x[0].unsqueeze(1)], (1000 - t.reshape(1)) / 1000, [hidden], return_dict=False)[0][0]
    step = scheduler.step(-y.squeeze(1).unsqueeze(0), t, x, return_dict=False)[0]
    print("backbone", y.shape, sigmas.tolist())
    decoder = AutoencoderKL(latent_channels=16, layers_per_block=1, block_out_channels=(32, 32),
        down_block_types=("DownEncoderBlock2D",) * 2, up_block_types=("UpDecoderBlock2D",) * 2,
        use_post_quant_conv=False, use_quant_conv=False, scaling_factor=.3611, shift_factor=.1159).eval()
    decoder.save_pretrained(root / "vae", safe_serialization=True)
    pixels = decoder.decode(step / .3611 + .1159, return_dict=False)[0]
    print("decoder", pixels.shape)
    data = dict(inputIDs=batch.input_ids.int(), mask=mask.int(), text=hidden, sigma=sigmas, x=x,
                denoised=y.squeeze(1).unsqueeze(0), stepped=step, rgb=pixels)
    save_file({k: v.contiguous() for k, v in data.items()}, root / "reference.safetensors")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("folder", type=Path)
    args = parser.parse_args()
    if not (args.folder / "tokenizer").is_dir() or any(
            p.name != "tokenizer" or p.is_symlink() for p in args.folder.iterdir()):
        parser.error("Use a new directory containing only the pinned tokenizer directory.")
    import torch
    with torch.no_grad():
        run(args.folder)
