# 语音合成组件对照

只在仓库外的隔离目录生成小尺寸随机张量。模型停供，不要求也不下载完整权重。引擎不包含第三方实现或参考轮子。

- 使用 [模型声明](../../../Models/qwen3-tts-12hz-0.6b-customvoice/model.json) 固定版本，只取九个非权重文件。两个 safetensors 各取前 262144 字节，拒绝非 206 响应，按原相对路径加 `.head` 后缀。
- 官方对照用 [qwen-tts 0.1.1](https://pypi.org/project/qwen-tts/0.1.1/) 的 wheel，SHA-256 为 `11a290d8dabc7ef91a90c54478c8ab19b3edb1d85c0882313721892bdc4af15d`，许可证 Apache-2.0。先核摘要，再解压到独立目录。oracle.py 再核对四份模块摘要，仅跳过声纹克隆和远程取件导入，捕获预填充时在采样前返回。
- 使用 Python 3.12、Torch 2.10.0、transformers 4.57.6、safetensors 0.7.0，离线 CPU。以下路径分别指向声明的数据目录、解压目录和空夹具目录。

```sh
export HF_HUB_OFFLINE=1
python3.12 -B oracle.py "$DATA" "$REFERENCE" "$FIXTURE"
python3.12 -B compare.py "$DATA" "$FIXTURE"
python3.12 -B header_check.py "$DATA"
```

种子 20261228。FP32 小尺寸绝对容差 1e-4，相对容差 1e-3。离散值和采样掩码必须完全一致。音频自回归，以 Transformers 的重复惩罚、最短长度、抑制、温度与 top-k 检查采样，无扩散时间表。头部检查只核形状和类型。生产目标保持 BF16 主干、F32 解码、24 kHz 单声道。未用真实权重验证。
