# D-RC-01 · C4.5 / C8　下载文件与加密调用证据

基线为独立工作树 `codex/rc01-documents-e6142113` 的 `e6142113ec0932c7fcf9c0bfcf7fb96e11956d05`。下文行号只对应此提交。仅查仓库源码、清单及随库历史记录。未读取普通包、归档、外部依赖目录、模型或用户资料，未执行引擎。**源码有调用**指进入所述分支时有调用语句，不能据此声称本轮已执行、命中某个原生实现或建立过 TLS 会话。

- **C4.5 部分有据。** 下载目录里有两个 Wan 权重、一个 ACE 静音张量和一个 MRT2 图。Wan 两项及 ACE 分层加载显式限制反序列化。本次又查到 ACE 常驻也显式限制反序列化，详见文末。MRT2 确实运行导入的计算图。
- **C8 建议继续留空，交用户决定。** 仓库有六套 CPython 静态 OpenSSL 来源和一套 WASI HACL 来源。不能只用「仅系统加密」概括。旧版视频动态库登记与当前实物要分开。是否属于非豁免加密、最终布尔值和申报材料由用户结合归档与适用要求确认。本单不选择法律结论。
- 路径简写为 DW = `Packages/UI/Sources/DWorkbench`，UI = `Packages/UI/Sources/UI`，M = `Backends/MLX/Sources/DMLXBackend`，A = `Backends/Audio`，V = `Backends/Video`。以下路径均相对 Git 根。

## C4.5　从下载清单到读取点

`DW/Models/FrozenModelCatalog.swift:12–18,28–49` 读取 `DW/Models/Resources/release-model-catalog.json` 及同名 `.sha256`，比较摘要和目录身份。仓库 pin 为 `20b64506c9c5ed26a95011a06fd35d477db860f112592db351dcf20f42111103`。下表行号取该 JSON，大小单位为字节。按文件记录计数，`remotePath` 与本地 `path` 指向同一下载项时只计一次。

| 文件、清单行 | 大小 | SHA-256 |
|---|---:|---|
| `models_t5_umt5-xxl-enc-bf16.pth` 1623–1626 | 11361920418 | `7cace0da2b446bbbbc57d031ab6cf163a3d59b366da94e5afe36745b746fd81d` |
| `Wan2.1_VAE.pth` 1635–1638 | 507609880 | `38071ab59bd94681c686fa51d75a1968f64e470262043be31f7a094e442fd981` |
| `checkpoints/acestep-v15-xl-sft/silence_latent.pt` 1842–1848 | 3841215 | `a778e9dd942f5e8b2c09c55370782d318834432b03dabbcdf70e6ed49ad6358b` |
| `models/mrt2_small/mrt2_small.mlxfn` 1701–1704 | 455654550 | `1a70b0de30b3e6ad054fe6a61a7765408f01127628e6362c1abc328809a3c422` |

### Wan 2.1 · 两项同一路径

- `Wan-AI/Wan2.1-T2V-1.3B@37ec512624d61f7aa208f7ea8140a131f93afc9a`。见 `M/WanModelPreparation.swift:115–130,156–158`、`V/Python/d_video_prepare.py:26–31,243–250,272–285`。准备时按固定角色、字节数、SHA-256 和文件身份校验，加载前再核身份。两项都走 `torch.load(path, map_location="cpu", weights_only=True, mmap=True)`。限制反序列化的是 weights_only，另外两项指定 CPU 和内存映射。打包要求 torch 2.7.1（`V/Packaging/prepare_video_engine.py:40`）。
- 同脚本 284–329 要求映射、非空字符串键、浮点张量、转换前后数值有限，逐个写入 safetensors 并回读比对，末尾复核原件身份。第 485 行捕获含 UnpicklingError 的错误，此处未见退回无限制加载。第 19 行 import pickle 不能单独视为使用 pickle.load。检查张量发生在加载之后。上述证据支持固定权重的受限读取，不能保证任意同后缀输入安全。

### ACE · 必须分两条路径

- `ACE-Step/acestep-v15-xl-sft@d06de46b4622f781cf07f4a013a67d591ca52819` 提供张量。引擎代码另固定 `ca1e85fe9430179831e6bc6be790c332190a3866`。见 `A/Packaging/prepare_ace_engine.py:19–38,41–65,68–90,118–134`。torch 要求 2.10.0。两个 loader 补丁设置 local_files_only，未在此补丁中设置 weights_only。
- `A/Python/d_audio_ace_backend.py:178–221,313–323` 先核模型与厂商源码，再建立私有视图、设置策略并调用 initialize_service。对应 `d_audio_ace_contract.py:463–498` 检查文件、大小、SHA-256；`d_ace_offline_runtime.py:21–62,72–107,240–259` 将 .pt 链接到核验过的原件，忽略模型内 .py，按 sourceFiles 从引擎 vendor 复制并校验模型实现，再导入随包 AceStepHandler。另见 `M/ACEModelInventory.swift:38–44,189–194,236–239` 对旧三份 .py 的识别与移除（从文件清单移除）。旧登记或随包源码不计入本次下载。
- **ssdLayered** 经 `d_ace_offline_runtime.py:163–170` 调用 `d_ace_ssd.py:310–339`，第 339 行明确 `torch.load(checkpoint / "silence_latent.pt", weights_only=True)`，随后转置并转 CPU float32。此处没有 Wan 的 map_location 或 mmap 参数。
- **resident** 为上述 Python 请求缺省策略。第 164–165 行转交 `super()._load_main_model_from_checkpoint`。仓库未附该上游实现。请对普通包 `ACEMusicEngine.dengine/vendor/acestep/` 追踪处理器继承链、`silence_latent` 所有读取和失败重试，重点从 `core/generation/handler/init_service_loader.py` 与 `init_service_loader_components.py` 查起。对照 `M/ACEModelInventory.swift:288–310` 和包内 `model-manifests/ace-xl-sft.json` 的补丁及文件摘要。记录实际 torch 版本、调用参数、是否扩展 safe_globals 或另传 pickle_module、环境是否覆写默认行为。若实物只依赖默认值，需沿随包 torch/serialization.py 查清条件，不用 SSD 的显式参数替代常驻证据。

### MRT2 · 图由随包 MLX 运算

- `google/magenta-realtime-2@010aa0dcb0dfd27b24f0ad07b4dad63e8f9521cc`，见 `A/Models/mrt2-small.json:4–16`。`A/Python/d_audio_mrt2_contract.py:57–65,399–411,485–510` 核固定清单、大小、文件身份和 SHA-256。`d_audio_mrt2_backend.py:397–421,437–438,302,618` 在校验后才通过工厂创建 ExportedMRT2，inspect 分支提前返回。
- `A/Python/d_mrt2_export.py:37,112–126,137–170,195–214,385–418` 检查根内普通文件，调用 `mlx.core.import_function` 导入图，另以 `mx.load` 加载 safetensors 的 165 个状态项。预热及生成均调用该图并校验输出。该路径没有把下载文件交给 Python import、exec 或系统动态加载器。准确描述是**由既有 MLX 运行时解析并求值的序列化计算图**，含算子关系，不能说成只存权重或完全不执行计算。
- 仓库 `Vendor/mlx-swift/Source/Cmlx/mlx/mlx/export.cpp:494–502,1034–1110` 可解释该格式的输入、输出、常量和算子表查找，未知算子抛错。这是 Swift 侧随库参考源码。MRT2 实际打包脚本 `A/Packaging/prepare_mrt2_engine.py:15–21,41–51` 要求 Python mlx / mlx_metal 0.31.1，尚未比对 wheel 与这份 C++ 源码。不可直接据此保证所有图安全或替平台作代码分类。

**清单边界。** 文件路径中另见 safetensors、npz、TFLite、ONNX、分词模型、JSON、文本、许可及 9 项 chat_template.jinja（19、143、286、506、688、844、1034、1475、1861 行）。模板可表达格式化逻辑，应与宿主可执行文件区分。SA3 的 `A/Python/d_audio_sa3.py:245,265,293` 显式 allow_pickle=False。未见下载路径为 .py、.wasm、.dylib 或 shell 脚本。清单 1665 行的 .py 是来源说明。搜索全仓还会命中 SingingVendor 的 bigvgan_generator.pt 和 Python 环境的 .pth，此二者均非本下载清单条目。仅凭扩展名或 SHA-256 不能证明下载内容无可执行逻辑，以上不覆盖任意本地导入或文件核验后到按路径重新打开之间的变化。

## C8　D 主程序与系统服务

| 用途 | 调用及提供方 | 证据边界 |
|---|---|---|
| 目录、模型、引擎及项目身份 | Apple CryptoKit。见 `DW/Models/FrozenModelCatalog.swift:28–31`、`DW/Models/ModelLibraryFiles.swift:417–437`、`D/BundledAudioEngine.swift:237–277,466–483`、`M/ModelExecutionSeal.swift:59`。模型文件按声明做 SHA-256 或带 blob 头的 Insecure.SHA1 | Git 对象摘要用于匹配上游身份。项目、备份中也有该算法，见 `DW/Project/ProjectStore.swift:5953`、`ProjectBackup.swift:1027`。摘要无保密功能 |
| 作品、输入输出与工作流 | CryptoKit SHA-256。举例见 `DW/Media/PNGRecipeCodec.swift:145–149`、`DW/Project/ProjectStore.swift:354,599,672`、`DW/Workflow/WorkflowPlanCompiler.swift:23`、`M/ACEProviderValidation.swift:53–54` | 绑定媒体与配方、校验内容、生成工具身份 |
| 模型下载、凭据探测、网页搜索 | Foundation URLSession 的系统 HTTPS。见 `DW/Models/ModelRangeDownload.swift:60–118`、`ModelDownloadCredential.swift:157–206`、`DW/Chat/ChatWebSearch.swift:94–123,248–262` | 下载另有 allowsLocalHTTP 条件分支。配置允许联网不能证明发生请求 |
| 读取网页 | `DW/Chat/ChatWebPage.swift:50,151,196–207,446–471` 默认调用系统 `/usr/bin/curl`，限制 HTTPS、固定已检查的解析地址。132 行以 CryptoKit 计算正文 SHA-256 | 系统可执行文件。未查本机 curl 的 TLS 实现 |
| 用户配置的 MCP 端点 | `DW/Chat/ChatMCPService.swift:148–164,280–287` 注入 URLSession，HTTPS 或指定环回地址 HTTP，`authorizer: nil` | `Vendor/mcp-swift-sdk/Sources/MCP/Base/Authorization/PKCE.swift:4–38` 有随机 verifier 和 CryptoKit SHA-256 质询实现，此连接未配置该授权器 |
| 钥匙串、打赏验证 | Apple Security 的 SecItem API，`DW/Models/ModelDownloadCredential.swift:122–142` 保存下载令牌，`UI/Support/TipStore.swift:695–737` 计算凭据和作用域摘要、持久化凭据。两处设置 AfterFirstUnlockThisDeviceOnly。StoreKit 的 `.verified` 结果见同文件 334–346、457–465 | 系统签名验证与本机存储。此处未见 D 自行实现交易签名算法或加密账本 |
| 界面第三方脚本 | `UI/Resources/Mermaid/mermaid-11.12.1.min.js:2359` 有 Web Crypto getRandomValues / randomUUID 路径 | UUID 随机源。未确认特定图会调用 |
| Swift 依赖锁 | `D.xcworkspace/xcshareddata/swiftpm/Package.resolved:83–89` 固定 apple/swift-crypto 4.2.0，提交 `6f70fa9eab24c1fd982af18c281c4525d05e3095`。历史 `docs/tasks/D-CLOSE-03.md:132` 记有该依赖隐私清单 | 仅凭锁文件和资源不能认定链接或调用了 BoringSSL。应结合实际目标构建条件和最终链接记录查 CryptoKit 转接与其他实现 |

此基线的 `D/Info.plist` 未见 `ITSAppUsesNonExemptEncryption`。仓库源码中未见 D 自写通用加解密或密钥交换服务的直接依据。上表按用途列代表调用点，不推断全部 SDK、静态库或最终归档没有其他实现。

## C8　七套引擎如何进包

`scripts/prepare-development-resources.py:27–129,378–461,758–786` 定义四个必需引擎和三个可选引擎，后者为 ExternalVideo、ACE、ChatPython。脚本按配置加载已准备的目录，核引擎契约、实际文件及声明，复制后再比。`scripts/embed-development-resources.py:121–154,186` 按记录复制到 Resources/Engines 并复核。**允许配置子集，脚本成功不保证正好七套**。`D/BundledAudioEngine.swift:13–18,33–38,63,86,109` 和 `D/WorkbenchBootstrap.swift:250–316` 对应六个原生 Python 引擎及 Wan、ACE 准备入口。ChatPython 走独立 runner。

### 六个原生 Python 引擎的共同来源

1. `A/Packaging/Licenses/python-3.12.14-20260825/SOURCE.json:2–13,58–61,123–135` 登记 Astral python-build-standalone 20260825，CPython 3.12.14 aarch64-apple-darwin pgo+lto，配方 `c0aa3bbdc2fff56a77ad1ecec68b1e47794d8779`。静态输入 OpenSSL **3.5.8**，库名 crypto、ssl，Apache-2.0，源码包 SHA-256 `a8f84a39918ec6415ce765d9b429d313ba97b8143169c172e734b9514464f5b2`。完整与安装归档摘要在 6–7 行。来源记录中的摘要不等同于签后解释器摘要。
2. `A/Packaging/prepare_engine.py:100–160,242–265` 复制标准库时另选 site-packages。无针对 hashlib、ssl 或 hmac 的删减规则。仅在 sysconfig、Makefile、Setup.local 三项指纹匹配时写入 `python/lib/python3.12/_D_runtime_notices/`。未知且无旧声明的构建可返回 False。文件清单标记 Python ABI 3.12，不能仅由 ABI 推出补丁版本。历史 `docs/RELEASE_FREEZE_TRY.zh-CN.md:80,83,85` 记有六套均配过声明及 Audio 解释器的分段核验，原 strip 和重打包未逐字节重现。
3. 下表前六项在相应业务路径直接调用 Python hashlib。**不能由 hashlib.sha256 或 sha1 断定后端**。需从实际解释器构建配置、内建或扩展模块和算法选择确认是 _hashlib / OpenSSL 还是其他实现。静态输入可能不显示为动态依赖。随包有 ssl.py、_ssl 或证书文件也不能证明引擎发起 TLS。所列 D 适配器中未见为推理主动发起 TLS 的直接调用证据，厂商包的导入副作用、可选路径与底层实现未实测。
4. `D/D.entitlements:5–6` 声明沙盒和网络客户端，`scripts/prepare-development-resources.py:611–624,681` 检查辅助程序沙盒与继承。离线变量限制特定库。禁写字节码、禁用户 site 或沙盒继承都无法单独证明无网络能力。

### 七条运行路径

下表名称均加 `.dengine`。每行列出打包、Swift 启动和业务调用。构建时用于比对来源的摘要不计作推理调用。

| 引擎 | 打包及入口配置 | 源码可见的使用 |
|---|---|---|
| AudioEngine · SA3 | `A/Packaging/prepare_engine.py:23–26,168–207,317–336` 选择 MLX、NumPy、SentencePiece 及四个 provider 文件。`M/MLXAudioBackend.swift:122–157` 以 python3 -B 启动 | `A/Python/d_audio_backend.py:222–235,270–275` 调用 `d_audio_contract.py:281–292,471–473,488–491,600` 核权重、条件音频与输出 WAV 的 SHA-256，`d_audio_sa3.py:58,210` 核来源和读入内容 |
| MRT2MusicEngine | `A/Packaging/prepare_mrt2_engine.py:15–21,41–75,94–102` 选择 MLX、NumPy、LiteRT、SentencePiece。`M/MLXMRT2Backend.swift:89–120` | `A/Python/d_audio_mrt2_backend.py:364,410–415,444–449` 及 `d_audio_mrt2_contract.py:489–507,579` 用 SHA-256 核权重、生成条件和 WAV |
| PitchEngine | `A/Packaging/prepare_pitch_engine.py:32–44,188–227,290–292` 选择 swift-f0 0.1.2、ONNX Runtime 1.22.1 等。`M/PitchAnalysisBackend.swift:91–115` | `A/Python/d_pitch_analysis_backend.py:275,282` 分别用 SHA-256 核请求音频和模型字节 |
| VideoEngine · Wan | `V/Packaging/prepare_video_engine.py:33–49,332–351` 选包，准备走 `M/WanModelPreparation.swift:115–130`，生成走 `M/MLXVideoBackend.swift:189–207`，设置 HF_HUB_OFFLINE 和 TRANSFORMERS_OFFLINE | `V/Python/d_video_prepare.py:52,243–250,321,418` 原件与分片 SHA-256，`d_video_model.py:42,74,130–132` 核清单与分片后用 mx.load，`d_video_run.py:114,242–283,342` 核 tokenizer、计算输出摘要、设置离线变量 |
| ExternalVideoEngine · H3、LTX | `V/Packaging/prepare_external_video_engine.py:308–321,335–365,372–397` 可复用历史解释器，复制提供的 site 目录，构建 H3 并处理 LTX。版本及提交见 335–338、389–390。`M/ExternalVideoBackend.swift:233–248`，`V/Adapters/app_video_driver.py:573–576` 要求离线变量 | `app_video_driver.py:147,265–277,448–489,586–601` 用 SHA-256 核请求、清单、输入帧等。`V/Adapters/h3_admission.py:75`、`ltx_admission.py:47,86–92`、`resource_inventory.py:191–198,212–235` 用 SHA-256 和按声明启用的 Git blob SHA-1，实例见 `Resources/ltx25-bf16.json:12,21`。原生 H3 及外部 wheel 内部调用待查 |
| ACEMusicEngine | `A/Packaging/prepare_ace_engine.py:19–38,105–139,155–165` 核指定版本，复制提供的 site 目录。`M/ExternalACEBackend.swift:124–159,178` 传入策略、私有缓存、HF_HUB_OFFLINE、TRANSFORMERS_OFFLINE、HF_DATASETS_OFFLINE，`M/ACEModelPreparation.swift:135–158` 另走准备入口 | `A/Python/d_audio_ace_backend.py:184–195` 调用 `d_audio_ace_contract.py:463–507` 核模型、源码及音频 SHA-256。`d_ace_prepare.py:35` 与 `d_ace_ssd.py:31,104,160,210` 生成或校验准备数据摘要。`d_ace_offline_runtime.py:135–153` 拒绝模型来源回退 |
| ChatPython · WASI | `tools/chat-python/package_runtime.py:30–45,57–79,98–118` 核固定 python.wasm、复制标准库和 libwasmtime.dylib。CPython 3.14.8、Wasmtime 49.0.2、WASI SDK 24.0、pulley64，networkGranted=false | `DW/Chat/ChatPython.swift:154,173–174,321–356` 写入任务脚本并配置 runner。`tools/chat-python/runner.c:273–284,294–308,337–345` 设置运行时和输入目录，运行 python.wasm -S -B /inputs/program.py。runner 与 d_result.py 未见固定调用 HACL 或 OpenSSL，来宾程序具体调用未知 |

额外随机源见 `A/Python/d_audio_contract.py:634–640` 的 secrets.token_hex(8)，只用于生成独占发布的临时文件名。调用入口为同目录 `d_audio_backend.py:272`、`d_audio_mrt2_backend.py:445,475`、`d_audio_ace_backend.py:257,283`。音乐生成的采样 seed 与该随机源用途不同。

### 两项易混的第三方来源

**动态 OpenSSL 登记。** `V/Packaging/Licenses/native/SOURCES.json:3–23` 登记 Homebrew openssl@3/**3.6.3**，源码 SHA-256 `243a86649cf6f23eeb6a2ff2456e09e5d77dd9018a54d3d96b0c6bdd6ba6c7f1`。libssl.3.dylib 与 libcrypto.3.dylib 各自的输入摘要见 10–15 行。此处是原生库候选登记，与 CPython 静态 3.5.8 分列。

- `V/Packaging/prepare_external_video_engine.py:62–110,147–182,384–397` 从 Mach-O 的依赖边选择 /opt/homebrew 下的依赖，复制至 native/libs，改为包内相对引用，核对解析结果，选择对应声明并写 runtime-origin.json。`V/Packaging/native_notice_contract.py:16–19,103–131` 核注册摘要和实际库集合。第 123 行按组件中**任一**库出现选入整条登记，因此见到声明不能证明两个 dylib 均存在。来源摘要也不能直接当作重定位、重签后的文件摘要。
- `scripts/prepare-development-resources.py:460–461,502–518` 仅对 ExternalVideo 走上述原生声明专检。ACE 亦复用 relocate_tools（`A/Packaging/prepare_ace_engine.py:15,138–161`），须独立看其 nativeLibraries 与实物。旧 `docs/RELEASE_FREEZE_TRY.zh-CN.md:68` 的 FFmpeg 配方属于历史包。当前 `V/Packaging/native_notice_contract.py:24–34` 已禁 FFmpeg 家族，故不能据旧记录断言本轮有动态 OpenSSL，也不能由移除 FFmpeg 推出所有其他依赖已移除。
- ExternalVideo、ACE 复制 site 目录，固定版本检查不穷尽整个目录。实际额外依赖、原生扩展中静态编入的实现、可选导入和调用者需逐包核实。

**ChatPython 静态来源。** `tools/chat-python/Licenses/SOURCES.json:3,69–72` 将模块 SHA-256 `864f6f66494b9f40fee54cd366092ae7bfd1da32792b1c783ea2ff4985678bc3` 与 CPython 3.14.8 的 `Modules/_hacl/Hacl_Hash_SHA2.c` 对应。HACL 哈希代码有静态链接输入记录。包构建脚本 71–73 行复制 Lib 且未按名称排除 hashlib、hmac 或 ssl，不能据此认定 WASI 中可导入全部模块、支持 TLS 或必定执行 SHA-2。未见把上述两个 OpenSSL 版本绑定到这个 WASI 模块的清单证据。打包器自身第 23 行的 SHA-256 发生在开发环境。

### 本次七引擎打包输入核对

核对 `run-20261226-rc01/evidence/C8-resources.txt`。六个 CPython 解释器的 Mach-O 文件都有 OpenSSL 3.5.8 版本串，标准库带有 ssl.py 和 hashlib.py，不能从未链接外部 libssl 推断没有静态随包。对原始资源文件单独执行隔离导入未获得标准输出，单例返回 133，不把符号存在当成业务发起 TLS。ChatPython 是独立 WASM 路径。归档还需以载荷清单为准。

* ACE 常驻的随包实现 `vendor/acestep/core/generation/handler/init_service_loader.py:212–215` 对 `silence_latent.pt` 调用 `torch.load(..., weights_only=True)`，脚本 SHA-256 `67b4c8edc88e1ba684921bd77ee731f12f9328ca79a3df711a13e526a856e5bc`。与 SSD 分支一起覆盖两种加载方式。依赖固定来源、全文件摘要、受限反序列化和执行环境四层约束，不为任意输入作安全保证。
* MRT2 随包 `mlx-0.31.1.dist-info`。图由包内算子解释，固定图也能改变计算行为，须作为单独的审核问题说明。没有把关闭模型下载或降低校验作为解决办法。

### 申报建议

暂不填写。按苹果的 [加密键说明](https://developer.apple.com/documentation/bundleresources/information-property-list/itsappusesnonexemptencryption) 和 [出口材料表](https://developer.apple.com/help/app-store-connect/reference/app-information/export-compliance-documentation-for-encryption/)，系统 HTTPS、摘要核对和包内第三方密码库需分别说明。建议先按包含非系统标准算法的情形走问卷，确认需要非豁免申报时填 YES。仅在完成分发地区和实际用途核对、确认全部豁免后填 NO。请用户确认申报及可能的地区材料，不从本机测试推导法律结论。
