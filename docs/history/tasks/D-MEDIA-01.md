# D-MEDIA-01 · 由苹果框架写出视频

开发分支 `codex/ui-consolidated-20261020`。交接 `af44e74917121e984e0ec218c6828afedd087106`，旧包源码 `dcce017fee9d441a7d489449eb49d8445616b5a9`。下文路径相对开发盘 `D-Development/AgentTrials/D-REL-01/run-20261224-media01/`。旧包、模型、项目及对照工具不改写。D 自身许可未定。

## 1. 实施前复核

Wan 原来在 Swift 里按每像素每帧 4 bit 请求软件 H.264，写 Rec.709。H3 原来用外部工具缩放和编码，音频 AAC 192 kb/s。LTX 原来对首图做一次高损耗 H.264 往返，成片另用 CRF 18。两者由 Python 调用探测和完整解码程序，Swift 再复制成片。独立去重读取 6 个旧生成文件，3 个 Wan 标 709，1 个 H3 和 2 个 LTX 没有色彩标记。见 `evidence/video.jsonl`。这组和设计方原来的 11 个样本分别计数。

## 2. 第一轮

### 2.1 先决验证

|问题|观察和证据|适用边界|
|---|---|---|
|沙盒编码|开发签名小程序沿用 D 沙盒权限。硬件编码 ID 末尾为 ave.avc，启用状态为真。故意指定不存在的编码器返回 -12908，继而选择 Apple 软件 h264 并解码成功。软件路径查询硬件状态返回 -12900，核对的是实际编码器 ID。|独立探针，`preflight/probe.swift` 和 av 系列日志|
|画声合写|256²、24 fps，22 帧搭配 32 kHz 双声道 29,600 样本，端点差 8.333 ms。9 帧配 48 kHz 双声道 18,000 样本，差 0。另有无声样例。曾在视频终点截掉 266 个音频样本，改成两轨分别完结。|沙盒合成数据，原失败见 `preflight/av.log`|
|原始数据|固定 H3 源码的混合、量化、音频交织与旧算法逐字节比，空工具路径下通过。LTX 固定包的两种视频解码出口在禁外部进程下写出相同的 27,648 字节 RGB 和 72,000 字节 PCM，静音无 PCM。|受控张量，`preflight/h3/` 与 `preflight/ltx/run2.log`。从独立开发解释器读取同一份 LTX 模块，不把继承沙盒的包内解释器当普通命令运行|
|最大画面|768×1344×362。按 17 帧和 5 帧交叠处理，RGB 1,120,960,512 字节，PCM 3,859,200 字节。H3 出口进程峰值 RSS 346,013,696 字节。沙盒编码探针解出 362 帧及 482,400 样本，RSS 77,004,800 字节。|两次独立测量，不相加。覆盖媒体出口，不代表 16 GiB 机器已跑完整规格神经网络。见 `preflight/h3/max.log`、`preflight/avMax.log`|

### 2.2–2.5 实现边界

H3 和 LTX 的原始媒体出口留在固定版本补丁中。按原配方取得 RGB24、H3 32 kHz 双声道浮点或 LTX 48 kHz 双声道有符号 16 位音频。控制文件 `d.external-video.app-result.v2` 只描述原始内容、输入来源和摘要。由 D 在原请求所有权内用 Apple 框架编码，解码核实后记录 `inspection.json`。已有项目中的 MP4 和冻结请求不迁移。无声 Wan 和上游无声 LTX 不补音轨，现有带声请求缺音频时明确失败。关键帧间隔上限约两秒，短片不强制增加关键帧，兼顾定位和体积。

打包输入复用旧资源的六套未变引擎。核对原独立解释器与 124 个 LTX 源文件后，在新副本内应用第四个补丁并重定位元数据模块。H3 从固定归档重新编译。打包检查区分媒体库和 Pillow 的 libavif。保留仍使用的第三方材料，包括 H3 的 ccv 说明。只改 `modelNode.owned.c190` 对应的两种语言。归档与缓存维护遵循 [存储规则](../../STORAGE_RULES.zh-CN.md)，本机明细在 `storage/本轮空间与归档.md`。


### 成片与首帧对照

开发机使用独立的基线编码器和 VMAF。每格同一份 RGB 原始输入，24 帧、24 fps。灰阶图案覆盖暗部渐变、快速运动和细线。参照为旧 CRF 18，统一按 4:2:0 比较解码结果。彩色另测下列色块。数据见 `tests/quality/prod.jsonl`，各目录含原始数据、两边 MP4 和逐帧分数。

|尺寸|图案|旧 VMAF|新 VMAF|变化|旧字节|新字节|倍数|
|---|---|---:|---:|---:|---:|---:|---:|
|256×256|暗渐变|94.429|93.871|-0.557|11719|8639|0.737|
|256×256|快运动|99.661|99.763|+0.102|40670|50518|1.242|
|256×256|细线|99.635|99.698|+0.063|100820|35869|0.356|
|704×480|暗渐变|94.882|94.170|-0.712|43225|29331|0.679|
|704×480|快运动|99.684|99.775|+0.092|116729|149303|1.279|
|704×480|细线|99.682|99.704|+0.023|454385|139481|0.307|
|768×1344|暗渐变|95.007|94.197|-0.811|105163|82136|0.781|
|768×1344|快运动|99.707|99.767|+0.060|251654|368830|1.466|
|768×1344|细线|99.669|99.710|+0.041|1508778|460950|0.305|

按片等权平均变化 -0.189 分，最差 -0.811 分，最大 1.466 倍。早期固定码率在运动片放大至 7.147 倍，硬编质量 0.64 的暗渐变最多降 3.879 分。最终硬件质量为 0.80。软件编码器不提供 Quality 属性，使用受限平均码率，同一规则适用于所有引擎。上表仅证明本机硬件路径。八色条实测含边缘的最大通道误差为 1，覆盖 32 kHz、48 kHz 及无声。详见 `evidence/quality-prod.log` 和 `tests/quality/bars/prod-*.json`。

H3 拉伸到 256×256，三张输入的 RGB 平均绝对差分别为 0.131、0.941、0.991。
H3 居中裁切到 256×256，三张输入的 RGB 平均绝对差分别为 0.101、1.080、1.077。

输入分别为 512×352、352×512、353×425。LTX 旧首图压缩与 A 在前两张上的平均绝对差分别为 1.246 对 2.000、7.744 对 10.239（相对各自原图）。A 采用苹果 H.264 单帧往返，直接读解码 BGRA，避免再次套用色彩转换。细纹损伤仍有差异。B 仅作独立对照。原件见 `tests/conditioning/{1,2}/source.png`，取值见 `tests/conditioning/a3.json`。

### 2.6 验收

产品源码 `75796a9022cbdbdaf4879a1e4eadf63eac3be3b4`，包内资源身份 `39a139cfd7e1c010703d436bc260dc1d05d163ba564b5dcca6cb5cae2b783b6d`（按构建工具排序序列化），原始清单文件 SHA-256 `9284971d77f4bf20d8caa095104ffa99fae7d3d62f1636eb60bf9ceb925b7075`。前置提交 `8e2cedbf` 为存储规则，`db201122` 为固定上游补丁、引擎与打包。以下为本机实测，真实模型走固定版本引擎和生产 Swift 媒体代码，未把开发解释器调用写成 App 界面生成。

#### 纯文字的新旧对照

同一模型、种子 42、相同英文红杯提示词，256×256、24 fps、2 步、CFG 1、分层读取。旧版仅在外部测试目录旁录压缩前交给编码器的原始流。新引擎不给外部编码工具路径。对 RGB 与 PCM 分别执行 `cmp`，四组完全相等。对照用于检查是否改变模型结果，画质评估使用 §2.2 的独立样本。

|精确配置|帧数、双声道每声道样本数|端点差与上限|原始 RGB SHA-256|原始 PCM SHA-256|
|---|---|---|---|---|
|H3 FL2VA BF16|22、29,600 @ 32 kHz|8.33 ≤ 105.67 ms|b7fb87969275b3e89d5a8ec6efd2b49cfd5a74a1f7d60c1d799cb51889438757|e03869113d93f43a16d5a1c838c4c8a3236c414fd48a55044748f06cdb0993f8|
|LTX 2.3 Q8 / Gemma 3 Q4|9、15,840 @ 48 kHz|45.00 ≤ 84.33 ms|dbc14263e0f0812afd643215063755804e87a58884bfe40cfc52218f86032b0d|67ffd6a63b78eed83ff5a63eae4df1907e6574b835553eda8a1b81409d62d811|

证据 `evidence/compare-bytes.log`，`tests/real/stage1/h3{legacy,text,pair}/`、`tests/real/stage2/ltx{legacy,text}/` 下的 request、result、proof 及成片。原始流比对与有损压缩后文件摘要分开。两类上游 LTX 解码出口在受控输入下显式关声，各自九帧原始输出经 D 写出、完整解码，仅有一条 H.264 轨。现有 D 的三个 LTX 配方都要求声音，不会把意外缺失 PCM 当作用户选择静音。见 `evidence/ltx-precheck1.log`、`ltx-raw-negative.log`。

#### 项目、故障和回归

- H3 纯文字及首尾帧、LTX 2.3 纯文字、Wan 2.1 1.3B BF16 纯文字出片成功。Wan 320×192、17 帧、16 fps、50 步、种子 42、12 GiB，FP32 VAE，成片 117,179 字节。详见 `tests/wan-r1/`。H3 和 LTX 另纳入各自旧版编码成片。每个文件由 ProjectStore 独立入库、关闭、重开、导出，逐字节复核后由 AVPlayer 静音播放并取得像素帧与终点。详见 `evidence/{h3project,ltx-project,wan-project}.log`，各项目在 `tests/playback/`。另将两份新纯文字结果送入原有发布、重开及带配方导出测试，均通过（`opt-h3text.log`、`opt-ltxtext.log`）。未用用户原项目。播放进度不代替听感验收。
- 写出与完整检查各在第 2 帧让当前任务取消，目标目录无半成品，立即重试成功。受控独立副本在发布前注入 ENOSPC，另以子进程文件大小上限使系统实际中断写入，均无遗留、重试成功。挂载限容磁盘映像被系统拒绝，未实际填满磁盘。日志 `evidence/{cancel1,enospc1,storage-simulation}.log`。注入未进入候选。
- `bash scripts/test-workbench.sh` 完整运行，共 2,704 项，通过 2,665，新增失败 0，已知接受 1，跳过 38。玻璃深色悬停及按下误差依 D-CLOSE-02 保留原失败和阈值。选跑的两份真实视频导出另列，未改首次汇总。见 `evidence/workbench2.log` 和 `tests/workbench/Logs/`。
- 视频 Xcode Swift 测试 36 通过，0 跳过，0 失败，另有 Swift 媒体 71 条断言及引擎装配 11 项。日志 `media01-175115.json`、`compile4.log`、`bundlecheck2.log`。实际分词器目录由测试环境显式提供。打包门禁 31 通过（`gates3.log`）。
- 视频 Python 测试包含上游、封装、部署、权限和库存 144 项，加缺音轨反例 1 项，另有 LTX 分层 7 项和 Wan 112 项。见 `python-suite4.log`、`ltx-raw-negative.log`、`suite-ltx2.log`、`wan-suite3.log` 和 `wan-suite4.log`。Wan 两个 PyTorch 测试模块分别起进程避免线程池被二次初始化。第三次的 85 个成功项沿用，两个模块导入失败补设源码根后跑通 19 项，再跑通 8 个 VAE 对照。失败原始日志保留。

- 生成中取消和恢复通过。第一次只运行外部子进程传输层，因日志缓冲，在已产生原始流后才收到取消，不能证明生成中停止。复验用本版 DMLXBackend 对真实 H3 运行。以引擎进程开启日志为起点，28 秒时取消，末段为 Transformer 权重加载。5.084 秒后返回，确认进程组收尽，没有 RGB、PCM、MP4 或成功结果。调用 release 后，同一后端重新发出新请求，成片 SHA-256 与独立检查报告匹配，原始流已清掉。见 `evidence/{stop-real2,livecheck2}.log` 与 `tests/live-h3-2/`。

#### 首图评审 R078

打开本次本机目录的 **`review/LTX/index.html`**。两组原图均有旧处理、A、B 三份实际输入和成片。旧处理为原上游 CRF 33 解码结果，已对照原 preprocess 逐像素一致。B 使用原图。三者均用同一个新引擎与苹果成片写出器，只比较首图处理。每组提示词固定，LTX 2.3 Q8 / Gemma 3 Q4、种子 42、30 步、CFG 3、STG 0、256×256、9 帧、24 fps。共六次真实生成，通过全片检查、项目收录、重开、导出和播放进度检查。见 `tests/real/pics/`、`evidence/{pics,pics-project}.log`、`review/LTX/evidence.json`、`evidence/review-checked.json`。这组短片只判断首帧处理的差别。设计方选定前使用 A。

#### 普通候选

版本均为 **2026.12.24-1803**。下表路径相对 `/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-REL-01/run-20261224-media01/`。

|用途和标识|相对路径|主程序 SHA-256|
|---|---|---|
|全新 · first-test.D.preview.media01cleanv75796a90|`candidates/clean/75796a9022cbdbdaf4879a1e4eadf63eac3be3b4/D.app`|`96ca5d40d830c8404b66e05c86e9d5b5fcd8f9873d083349c5d264efa7800fe8`|
|QA · first-test.D.preview.media01qav75796a90|`candidates/qa/75796a9022cbdbdaf4879a1e4eadf63eac3be3b4/D.app`|`de468cfa64792be218fde251dde8121a78dee44c550d528693ee25b4d8cd58da`|

- 两份均为 Apple Development 签名、沙盒 Release，独立容器，7 套引擎，零模型权重。构建门禁检查两次，归档与交付副本另查签名、主程序、隐私、来源清单和产品标记。没有 FFmpeg、ffprobe、x264、x265 或对应专用库。合法的 libavif 和 ACE 的 151 字节 distutils-precedence.pth（Python 路径启动脚本，核对原摘要）保留。上游补丁来源有旧路径名，不作为可执行文件。此次没有改 D 的许可。
- 普通文件逻辑字节对比，旧全新 2,681,357,569，新全新 2,642,125,631，减 39,231,938。旧 QA 2,681,357,632，新 QA 2,642,125,528，减 39,232,104。外部视频引擎从 413,070,879 降到 373,703,322。打包前分别约 390.38 和 380.74 GB 可用。每份构建目录内见 build/build-report.json、release-facts.json、prelaunch.json、verify.out。归档通过后比对两份 App 完整文件树，退役归档里的重复包体，保留 ArchiveRecords 元数据与 dSYM，不再是完整可安装归档。见 `storage/media01-own-retirement.jsonl`。
- 全新包未启动，未产生对应容器。只通过系统打开 QA 包，两次打开内含旧版 H3 的隔离 Replay 项目，验窗口和项目名、正常退出，再冷开。见 `evidence/QA.log`、`QA-{open,cold}.ax`、`review/qa-{open,cold}.png`。真实模型出片、逐帧检查、项目重开导出和播放取帧由后端与项目组件独立实测，未在普通窗口重做五种模型生成和每种面板操作。未替代真人画质、听感或发行验收。两款受保护旧版和桌面入口未替换。退役归档重复包体后再次深验签名、主程序摘要及两个架构的 dSYM UUID，见 `evidence/final.log`、各包目录下 app-final.uuid 与 dsym-final.uuid。

## 3. 第二轮核对与建议（未实施）

工作量按单人开发和针对性回归估算。以下路径以类型名或文件名定位。导入、预览和新成片的要求分开处理。

|项|核实与建议|风险、复验和估时|
|---|---|---|
|U1 WAV 写入|Swift 的 AudioMediaInspector、WorkflowAudioPrograms、WorkflowMusicPrograms 写浮点，PitchNotePreview 写 48 kHz 单声道 PCM16。Python 的 d_audio_contract、d_audio_mrt2_contract、d_singing_render 分别处理 44.1 kHz 双声道、48 kHz 双声道和 44.1 kHz 单声道，ACE 复用已有写法。七处手写头成立。上游另有标准库 wave 的用法。|每种语言内保留一个显式传格式和帧数的写入器，检查 RIFF 上限、大小端、奇数对齐、取消临时文件和原始字节。约 1–2 人日。|
|U2 WAV 检查|Swift 有 ACEProviderValidation、AudioProviderProcess、AudioMediaInspector。Python 有 d_audio_contract、d_audio_ace_contract、d_audio_mrt2_contract、d_singing_render。AudioTransport 播放时还会经系统核对。|共用分块读取与长度校验，保留各自格式政策。覆盖扩展 fmt、截断、错位、ACE 幅值、MRT2 的 44 字节头和哈希、歌声静音与系统播放。约 3–5 人日。|
|U3 PNG 编码|ImageArtifactStore、MLXQwenVLMBackend、ImageCodec、WorkbenchLocalBackground 各用 ImageIO。旧 StableDiffusionService 和 Flux2CLI 另有实现，非当前 App 路径。未发现 D 自写的 Python PNG 编码器。|抽取 CGImage 到数据的公共编码步骤，输入端仍分别处理透明通道、色彩与位深。避免让 DInference 或 DRuntime 引入图形依赖。不改 CLI 上游。约 1–2 人日。|
|U4 视频导入 R075|VideoMediaInspector 的 allowsReordering 取自 hasAudio。无声时按压缩样本顺序逐帧验 PTS，DTS 有值时还要求相等。有声时允许展示重排，但校验唯一完整的时间网格和递增解码时间。由此会拒绝普通带 B 帧的无声 H.264。|建议先支持有声和无声两种恒定帧率重排，保留原有无 DTS 但顺序正确的样本。对照重复或缺失 PTS、倒退 DTS、截断、脱同步、过限文件。可变帧率、旋转、偏移起点、44.1 kHz 和单声道另请设计方定范围。维持现有检查预算，约 2–4 人日。|

## 4. 第三轮核对与建议（未实施）

基于旧全新包普通文件逻辑长度，单位为十进制 MB，不等于 APFS 净释放。整个包 2,681,357,569 字节，引擎 2,515,714,609 字节。六套 CPython 3.12.14，另有单独的 ChatPython 64.98 MB，使用 3.14.8 与 Wasmtime 49.0.2。各项候选节省量有交叉，不相加。

|引擎|MB|NumPy|MLX 与 Metal|PyTorch|
|---|---:|---|---|---|
|ACE|738.53|2.3.5|0.30.6|2.10.0|
|Audio|267.04|2.3.5|0.32.2|无|
|MRT2|247.93|2.3.5|0.31.1|无|
|Pitch|213.85|2.4.3|无|无|
|外部视频|413.07|2.4.3|0.32.2|无|
|Wan|570.31|2.4.3|0.31.1|2.7.1|

- **U7，先验裁剪。** 1.0 前可单独试移除 ACE 与外部视频中的 pip 11.31、六套 ensurepip 11.11、三套 Tcl/Tk 动态库 11.68，以及 tkinter 和扩展 2.90，粗估上限 37 MB。先验证无安装路径及原生链接依赖，再验离线导入、首次准备、正式运行、签名和故障。hf_xet 15.69 MB 是 hub 声明依赖，放到 1.0 后做离线测试再决定。未验证可直接删除的数量为零。
- **U8，保留。** ACE 的 d_ace_offline_runtime 经 acestep.handler 和 generation/handler 载入 io_audio.py，引用 soundfile，读取参考或变化音频用 float32。libsndfile_arm64.dylib 约 3.05，含 Python 封装共 3.17。frozendict 约 0.058，沿 vector_quantize_pytorch、einx 的装饰器缓存被引入。autocommand 约 0.096，属于 setuptools 内 jaraco.text 命令依赖。1.0 前不计可省，后续先做替代导入、参考音频和数值复验，不能因 D 自写 WAV 就删除这些库或许可。
- **U5，1.0 后。** 共享解释器核心理论约 149.24，同版本 NumPy 约 77.9，同版本 MLX 与 Metal 约 370.78。同相对路径且哈希相同的量分别约 94.67、47.90、321.07。强行统一所有版本的 NumPy 和 MLX 理论上限约 97.1、686.48。优先试相同 ABI 的解释器配私有依赖，避免跨版本共用 site-packages。逐一复验加载、签名、沙盒、离线、取消、峰值、固定种子与精度。
- **U6，1.0 后。** 旧 349/311 对应 torch 目录分配约 348.41/310.48 MiB，文件长度约 334.95/295.70 MB。计入 functorch、torchgen 和元数据约 337.73/298.59 MB。Wan 的 d_video_prepare.py 走 CPU 的 weights_only、mmap、有限值检查、转换和读回，正常推理不依赖 torch，但首次准备仍需要它。ACE 绑定 torchaudio 2.10 与 torch 2.10.0，Wan 锁定 2.7.1。共享的理论上限约 298.59 MB。须复验 Wan 1,261 个张量的键、精度、摘要、首次准备与取消，并复验 ACE 的 MPS、MLX 和音频数值。


## 5. 交回设计方

1. **R078** 对照首图评审页，选择保留 A 还是 B。A 与旧压缩的损伤程度有差异，尚未由设计方判断优劣。
2. **R075** 选定普通 H.264 导入范围。建议先做有无声音均能按完整恒定帧率时间网格接受 B 帧的路径。第二轮没有改导入代码。
3. U1–U8 的合并及环境裁剪只做了核对与估算。是否另行安排由设计方决定。没有其他新文案或 D 自身许可决定。没有合入 main 或发行操作。
