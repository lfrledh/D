# D-MODELS-01 · 扩展分支实测

## 来源与文件核验

12 月 29 日清单按交换仓 64b4247b 修订。仅选定组件，不执行来源仓脚本。慢盘舟的 D-Model-Storage/D-MODELS-01 下核对了 137 个选定文件 123,383,899,830 字节，另有 10 个 Qwen4 配置文件 24,154,447 字节。合计 114.93 GiB，包含之前已核文件。未下载 Qwen4 权重。另在原盘只读核对 Wan2.2 和共用编码器 12 件。文件到位、引擎接入、数值、三个真实输入和签名应用分别验收。此表只证明文件。

| 仓库 | 修订 | 件数 | 字节 | 文件清单摘要 |
|---|---|---:|---:|---|
| Tongyi-MAI/Z-Image-Turbo | f332072aa78be7aecdf3ee76d5c247082da564a6 | 19 | 32848305533 | 49733a674a41c00b6c183bc7847eaebbc44053c89ba04a1b3a6bd35c632c9d20 |
| mlx-community/ZONOS3-Mini | c3b1320037be83fdbe57586bd6678573de1789f4 | 34 | 1362968030 | 0862e1a80ed3e197aac3e56ba2af2055266aed83b73a071927782175fd8ef5c0 |
| kandinskylab/Kandinsky-ImageSR-2.0-Flash | 18fa6a871d88c80bc02c92cfe36e8d8eaf98bff6 | 5 | 4240607181 | 653a9251d9087ea8ef5f4d979ce3f07e26ec007475935217ca80efff72366d81 |
| baidu/Unlimited-SVG | 63a509cb38ff64917dbc76662bf2fdf4856e47b2 | 8 | 6683919635 | f202ee43a2ec66a636f5e96e47523c5353a33667808f4963e42f97e16019e7c5 |
| google/magenta-realtime-3 | d432ee581d834114ee99e1b11cca1b1d91f5b61b | 11 | 4048778699 | cb866e1d98fd4eddd2fbe90a674a964b4d3557ce431224f9cdd55899c371ada9 |
| mlx-community/gemma-4-12B-it-4bit | 73bcf09092aa277861d5a191b989b666f7f32e8f | 9 | 6773371194 | 01a69e456a8e08441669c5b6455f2e2d9c5e435971832c7ccc19d373c6a76f96 |
| OpenMOSS-Team/MOSS-Image-SFT | f972bd4b4b9e3852133cc5da954d87bc32cd8fb9 | 18 | 27219772520 | 6bfa3d7f0c214f01fd15eaa3e8b49142f759ed0522a6392f96bf004301e901af |
| Qwen/Qwen-Image-2.1-Turbo | fc13ba1986fcb905854dc8de2f52eee395f49b5b | 15 | 32451599267 | d2d5ae6a8e8c9b7916575ecd80dcc702379f37032923117ce54d87c675f1f05b |
| ACE-Music/ACE-Music-V1-Flash | 24af681c6be59f85cca8213a898de2e0b854ea04 | 18 | 7754577771 | 7f44a17ec7bb4ea983133067d0c31c5c596a2c4c8ad5b57207e58ece2cb7b496 |
| mlx-community/Qwen4-35B-A3B-4bit | 8f55c0174eea7d6ee46ccaefdc1b59b219800209 | 10 | 24154447 | 5c8068d9764f6adee881eaf76e8f44d8fa3566f31193a05ce7622f71f851d745 |

证据根 D-REL-01/run-20261229-arch-tail/downloads。download-final.json 摘要 f5352d57a592dc0ff9b74578090d2299b0ed4b191a4b5c57b0760f4151cbd82f。逐文件校验及固定修订见 plan-v2.json、receipts.jsonl、source-manifests，许可原文位置见 source-licenses-v2.json，张量形状、偏移和分片索引见 tensor-final.json，已有视频文件见 wan-local.jsonl。Qwen Image 2.1 使用官方 Turbo 版。没有把其他精度或普通版当作本次输入。

## 扩展线实跑与反例 · 12 月 29 日

- Z-Image-Turbo 在 5f8a2810 用固定夹具核分层选择、数值及坏请求。第一次合成夹具把共享词表写成不共享，按所选分片索引修正输入后通过，参考值与容差未动。日志 z-small1、z-small4。
- 首次真实运行 cd95ddf8，512×512、9 步、seed 42。约 13 分钟时测试子进程 physical footprint 31.5 GiB，峰值 32.6 GiB，普通堆分配 30.7 GiB。只终止该子进程，未获得图片。见 z-run1、z-run1-memory。相同独立任务用 384 MiB 输入核摘要，逐块 FileHandle 峰值 408191744 B，改为循环使用同一缓冲区后 3080672 B，两个 SHA-256 均为 3201548f7070f0ae5adf2c869b15df99b5f85ca51feda443c1597c130976619a。见 digest-probe1。cd500beb 统一文件核验，保留校验中取消、身份和尾段检查。这个微测未证明真实执行峰值已达标。
- 384e9f73 抽取图文快照。增加 Gemma 4 12B 4-bit 独立 MLX 适配器，按原模板、抑制项和三种结束标记解析。常驻执行，未提供分层路径，尚不对用户开放。gm-sm1 报可选字段无默认值，改为声明明示默认，gm-sm3 三组 26、5、3（两条真实任务按条件跳过）。小规模数值、实权重质量和普通 App 另验。
- 先前下载清单外补齐同一 d432ee58 的逐帧编码器与初态，新增 106135848 B。两文件名、SHA-256 在 logs/mrt-steps.log 和 downloads/receipts.jsonl。此前清单的 11 件仍是下载当次快照。未执行仓库附带的脚本。

### Gemma 4 12B 4-bit 独立引擎实测

试验适配器 1b1d8fc8。第一次改写失败后只改测试入口，允许用环境变量明确指定该次测试的输出上限。三条输入均为本轮自有测试，seed 42，12 GiB 预算，原始权重从舟直接读。耗时从 engine.run 到返回，含校验与加载，不等于解码用时。每次起独立进程，峰值只计 MLX，单位为字节。证据在本轮 logs/同名.log、tests/同名/result.json，含输入、终止码、正文和原始输出。

| 测试 | 输出上限 / 已生成 | 秒 | MLX 峰值 | 判定 |
|---|---:|---:|---:|---|
| gm-real1 中文问答 | 512 / 34 | 122.97 | 6870756519 | 106 正常结束，解释了海面月光反射 |
| gm-rewrite 英文改写，开思考 | 512 / 512 | 149.98 | 7088282853 | 失败，额度耗尽，无正文 |
| gm-rewrite2 原题原种子，开思考 | 2048 / 636 | 162.03 | 7088282853 | 106 正常结束，正文为 We’d love for you to join us at the observatory this Saturday evening. |
| gm-look 图文 | 512 / 27 | 129.99 | 7625479809 | 106 正常结束。原图 Vendor/flux2-swift/examples/klein4b_i2i_cat.jpg，核对灰猫、黑墨镜与背景 |

没有调整用户默认值。隔离签名应用全链验证仍缺，保持未供应。

小尺寸文字对照使用 transformers 6368664fd8ed7853c222ca878bb3210842a905a2 的 modeling_gemma4_unified.py。先用 Engines/mlx.vlm.gemma4/Reference/text.py 校验源摘要并生成参考值，再将 D_GEMMA_REFERENCE 指向 tiny.json，执行 GemmaNumericalTests。固定种子 42，两层 FP32、比例旋转频率与掩码由脚本构造。gm-num1 的测试宿主没有加载 Metal 库，复用同引擎已有测试的加载入口后，gm-num2 实测 6 个输入位置及第 7 至 10 个位置的增量 logits 最大绝对差依次为 1.751e−7、2.384e−7、1.118e−7、2.086e−7、2.831e−7，均满足预设绝对和相对容差各 1e−5。包括越过 8 个位置的滑窗。未验证跨层共享、量化误差或视觉算子的一致性。证据 logs/gm-tiny1.log、logs/gm-num2.log、tests/reference-gemma/tiny.json。

### Magenta RealTime 3 · 离线伴奏

- 仅改模型目录、引擎目录、自动生成的双目录索引和注册、双语资源。模型 d432ee581d834114ee99e1b11cca1b1d91f5b61b，实际用 8 件 3,393,967,236 B。固定导出图要求 MLX 与 Metal 0.32.1，复用现有音乐风格编码工具；不能借用 0.31.1 的二进制冒充。逐帧 1920 帧立体声，补末帧、排空一拍编码延迟后截回源采样数。
- 证据位于本轮 tests/magenta/mrt-real1/。每行 N.json 记录风格英文原文、音高、速度、seed 42、量测；N-source.wav 和 N-result.wav 是输入和成品。引擎调用计时，已在调用前核对八件摘要，进程高水位和 MLX 各自计量，均按字节。48 kHz 立体声，三次末尾均多 31 个采样，未吞末段。

| N | 声部 | 输入和输出各采样帧 | 秒 | MLX 峰值 | 进程高水位 |
|---|---|---:|---:|---:|---:|
| 0 | 鼓 | 192031 | 9.273 | 2806457911 | 3126444032 |
| 1 | 贝斯 | 221569 | 6.306 | 2806409492 | 3156836352 |
| 2 | 原声吉他 | 256031 | 7.117 | 2806419293 | 3161276416 |

- m3-host1 用真实引擎源码、隔离解释器和实际 d-engine/1 宿主，测试进程内单独启用声明；鼓声逐字节相同，SHA-256 2b06dcc5fe814e9f05f467247338bb0893e93b1ab4935c8e0c85847bbe4a65ba。固定上游 magenta/magenta-realtime@2adbefaa4d312f8f795deb201d239560e58370eb 的 encode_audio 逐帧对照，三条 101、116、134 步，每步 8 个编码，无差异。已试听缩混预览，可辨三种声部。未执行权重仓脚本。
- m3-decl1、m3-swift1、mrt-unit3。Swift 独立目标编译、两项 Python 组件通过。导出图未能替换成随机小权重，逐帧对照只覆盖编码，尚缺完整生成的独立参考对照、独立运行时配方、扩展签名包内全链与用户试听。保持 developmentOnly 和 offered=false。

### Z-Image-Turbo 单次请求内的固定文字特征

- 初次全尺寸试跑在文件校验阶段终止，保留 `z-run1-memory.log`。改为定量缓冲后先测校验和分层小样。文字预处理的两层不接收扩散时间，现仅在该提示词内计算并物化一次，检查源分片后复用；每次请求单独建立，不重复保留模型。图像及联合注意力仍逐步计算。
- `z-small5/6` 每轮 4 过、真实生成 1 跳过。固定小样九步逐步重算和复用逐元素相同，换提示词结果不同，切回原提示词相同。已经求值的条件不能绕过移除权重分片后的拒绝。外部数值对照 RGB 峰差 1.1921e-6，超差 0。未由此推算真机耗时或图像质量。

### Qwen4-35B-A3B · 仅小尺寸对照

- 使用 `8f55c017` 的配置、索引和模板，没有下载七个权重分片。索引记张量字节 32,154,633,936（29.95 GiB），还需激活、缓存和工作空间，不能据此断言分层运行的下限。当前设备 16 GiB，默认进程预算 12 GiB，未启用或替换任何对话型号。
- `Engines/mlx.text/Comparisons/HyperConnection/` 为独立数值对照，不注册为可执行模型。以 [Transformers 固定源码](https://github.com/huggingface/transformers/blob/6368664fd8ed7853c222ca878bb3210842a905a2/src/transformers/models/qwen4_moe/modeling_qwen4_moe.py#L1511-L1539) 的归一化和四流混合为参照，校验源码、配置与索引摘要，仅读对应两类。运行 `python3.12 compare.py /path/to/modeling_qwen4_moe.py /path/to/config-folder`。固定种子 42，宽度 512、秩 64、四路，输入长度 1/5/17，仿射 4 位组长 64 的两层投影对同一组反量化值，FP32 可选注入。六组最大绝对差 4.17233e-7（atol/rtol 1e-5），原输入残差逐值相同。证据 `q4-fetch.log`、`q4mix1.log`、`q4mix2.log` 两次同值。
- 未验整层和整网。现有索引能对应末端混合的七个键，逐层的注入投影与上游同名权重对不上，还需要核实布局。未把部分对照当成能生成、能签名或已支持。无公共代码改动。

### 子进程共用装配复验

- 伴奏改由 1.0 已有的签名宿主按 `process.json` 登记，保留专属音轨校验和导出图。系统 Python 缺少 NumPy，改用既有独立引擎目录后 `s20-mrt-unit2/3` 合计 3 项通过。复跑 `m3-host2`，相同首段参考 WAV 1,536,292 B、SHA-256 `2b06dcc5fe814e9f05f467247338bb0893e93b1ab4935c8e0c85847bbe4a65ba` 未变，三段编码 101、116、134 行，各 8 通道，无差异。宿主独立试验，不是应用随包验收。
- 创作程序的 9 个既有存储标识存回兼容表。资料库无需运行工作流工厂即可解释旧编码。架构检查 `zonos-g1` 检出 DWorkbench 双向引用 2 → 3，`zonos-g2` 恢复到 2，没调高基线。

### ZONOS3-Mini · 内置音色朗读

- 固定 mlx-community 权重 `c3b1320037be83fdbe57586bd6678573de1789f4`，34 件。MLX 参照实现 `4a21a945a85582642401162ce3109033f62f01dc`，保留 Q4_0 / Q8_0 与混合精度解码。来源和重套说明在引擎的 SOURCE。只允许已核实的 27 个音色。拒绝用户音色文件、链接和替换，加载使用复核过的同一份控制字节。`zonos-toctou1` 两项失败、一项错误，`zonos-toctou2` 五项通过。
- 小张量 `zo-num1` 两层，种子 42–44，各 6 / 1 / 1 / 4 个位置，含缓存续算，最大差 0。独立调用同源上游作对照，不代表另一个框架。仅在隔离测试清单启用，真实宿主 `zo-host-live1` 的三个输出逐字节等于 `zonos-real1`。本地证据 `tests/zonos3/{zonos-real1,zo-host-live1}` 和同名日志。44,100 Hz 单声道，seed 42。

| 语种与内置音色 | 样本数 | 对照秒数 | MLX 峰值 B | 试听发现 |
|---|---:|---:|---:|---|
| 英 jett | 270480 | 8.862 | 1954567044 | 正确读句后又说了多余的词 |
| 中 meilin | 138180 | 0.683 | 1700303885 | 末字听感偏短 |
| 日 seoyeon | 164640 | 0.748 | 1763244553 | 可辨识，用韩国音色读日文 |

- 首条含首次开销，三项的进程常驻高水位属于同一进程，不能逐条相加。多读已经在模型参照产物中出现，非宿主拼接。没有按时间剪掉尾音。待独立试听、扩展签名包内运行和发布范围验收，未列入 1.0。

### 12 月 29 日 · 两个小数值对照

- Wan2.2 TI2V 5B。共用 2.1 的注意力块，对照固定 2.2 参考文件（SHA-256 8b39115298ca7322806c19b3165b3f435a94fe4a58f0624aec24f8e7f4997432）。核首帧回填和时间步、方形和带填充的非方形网格、错误输入。BF16 计算边界和 FP32 残差沿用原容差。无图及有首帧的合成单块最大绝对误差分别 0.000222542 和 0.000238445，时间嵌入两次误差 0。见 `def691ae`、本轮 `logs/wan22-block2.log`。未覆盖实际线性时间映射、整网、2.2 VAE 及视频生成。
- Qwen4 小权重门控残差。将对照端改为 NumPy 按每字 8 个四位码、每组 64 个值独立解包，再由固定参考实现计算。CPU 12 个输出最大绝对误差 2.3841858e−7，见 `logs/q4mix3.log`。打包数据仍由 MLX 产生，未证明真实权重整网能推理。两者都没有因此改供应或写入 1.0。

### 扩展线数值核对续 · 12 月 30 日

以下为局部实算，均未验证完整出图、出声或签名应用可选。原始记录在 run-20261229-arch-tail 的 logs 和 tools。

- `wan22-block3.log` 补测分时六路调制与投影。无图、带首帧误差分别约 1.49e−8、2.98e−8，投影块 6.22e−5、6.58e−5。未将 2.1 解码当成 2.2。
- `b6-valid1.log` 下列五项顺次执行。ACE-Music-V1-Flash 的 `a32-verify` 核实 24 层中段重复一至三次分别经过 24 / 32 / 40 层，正交注入 FP64 对照最大误差 1.12e−16 内。Qwen-Image 2.1 Turbo 的 `q32-clock` 核分片头，检查 8 步 BF16 时间网格、FP32 Euler、参考前缀排除。
- Unlimited-SVG 的 `s32-project` 用真实投影 8 行转 FP64 比 fsum，差 0，拒绝四种反例。MOSS 的 `m32-grid` 检查最近时间步、端点和四步 Euler，1000 个采样有 615 个相异格点，不能假定每次前进一步。Kandinsky ImageSR Flash 的 `k32-input` 用合成矩形三档比较输入卷积投影，最大绝对差 0.000244140625，三种非法输入被拒。未将这些实验登记为已提供模型。
