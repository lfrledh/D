# D 模型接入说明

## 适用范围

`codex/arch-20261228` 上的接入依据。S0 记录基线与迁移目标，不能把目标当作现在可用的 API。当前迁移进度和旧入口退役范围见[架构记录](tasks/D-ARCH-01.md)。引擎共用层和命令行工具同样属于公共代码。接入有新需求时先提供通用能力，再由声明开启。新增底层计算必须进入引擎目录。

## 一项能力从哪里开始

1. 先判断已有任务、端口、输出和限制是否足够。文字、图像、视频、音乐、语音生成和音高识别分别使用 `text.generate`、`image.generate`、`video.generate`、`music.generate`、`speech.generate`、`audio.pitch`。多轮对话与工具的消息顺序、媒体输入次序属于请求。思考、正文、工具输出始终分开。
2. 每个准确安装规格在 `Models/<id>/model.json` 单独声明。固定来源、修订、文件清单及摘要，区分模型、引擎与安装。说明名称、系列、精度和有证据的参数量与蒸馏信息。为任务列出端口基数、默认值、范围、可见条件和输出契约。明确加载方式、准备版本、供应状态及验证证据。引擎只读自己的 config 和内存系数。许可与来源原文随声明保留。
3. 同一架构优先复用已注册的引擎。需要新计算时只在 `Engines/<id>/` 写实现、数值测试和依赖说明。接口按检查、估算、准备、执行、释放分工。子进程由统一宿主启动，程序路径、版本和实现登记必须来自签名资源。项目不能指定执行代码。所有任务走现有调度、准入、取消和保存。
4. 只承诺实际验证过的入口与精度。新增端口或限制需形成独立通用变更。每次迁移保留原参数数值、种子、端口顺序、内存决策、安装与文件封印、取消等待和保存保护。迁移引擎时在同一次提交删旧执行路径。只在 LegacyMigration 读取列明的历史格式，原件先备份，旧安装不得重新复制或抹掉。
5. 验证时分别列出静态声明、真实入口、受控执行、真实模型数值及旧项目副本。触发真实推理前仍须检查用户的 D 是否正在运行。未试的单元格保留未测。

### 新声明的展示与取得

- 旧的固定清单继续核原摘要。新项在声明里提供 `acquisitionDisclosure`、显示设备的 `display.deviceKey` 和用途 `display.purposeKey`。范围和证据字段填写统一语言包已有的 `modelAcquisition.scope.*` 和 `modelAcquisition.evidence.*` 后缀，来源链接与修订另存。不要把说明句当作键名。
- 中英文同步提供 `modelManagement.catalog.<id>.memory`、用途、来源、设备，以及 `workflow.operation.d.engine.<task>.<id>` 下的标题、详情、端口和表单字段。停供的声明仍核资料和历史草稿，不能用于新下载或运行。
- 一份安装只对应一张模型卡。下载修订保留在来源记录，运行时使用声明指定的执行身份。新任务按操作 ID 取得资料库条件，不改变旧筛选的保存值。

### 编译与装配

每个有 Swift 实现的引擎只放一份 `Sources/<名称>Deployment.swift`，以 `extension 实现类型: EngineFactory` 提供入口。包内建立独立的 `DAdapter<名称>` 目标。引擎通过 `import DMLXBackend` 共享进程许可、输入校验与发布服务。禁止引用另一引擎。模板预览按已通过校验的执行修订登记。开发命令只从显式实现 `EngineCommandProvider` 的引擎取得，不能推导为普通应用的运行授权。

用 `python3 scripts/check-engine-catalog.py --generate` 同步声明和编译索引，再不带参数核验。不要手工改索引或为每个实现向公共源码目录再加链接。检查 SwiftPM 目标、会话装配、随包资源与独立运行，四者分别记录。当前六套进程实现仍含本机适配，纯脚本接入尚在迁移。

### 安装附加文件检查

声明中的按驻留方式准备步骤必须同时匹配引擎、转换器和版本。完整执行包和附加文件分开处理。需要这一能力的引擎在自己的 `Inspection/` 下放一个以 `Inspection.swift` 结尾的入口，同名类型实现 `DCore.AttachmentInspection`。生成清单会产生只读检查器索引。该目录只允许普通文件，不接软链或下级目录。步骤缺实现或版本不合时拒绝，不能退化成直接执行。

执行包在同目录实现 DCore.ExecutionPackInspection。声明清单文件名、同卷暂存前缀（.d- 起始，最多 219 字节）、外部子集限制、可计费分支及叶文件。检查器校验清单与版本、精度、依赖，返回包含清单自身的完整文件列表。模型库在发布前后核对来源及目标身份。未证明归属的暂存文件不抵扣空间。

附加文件检查器提供输出目录、完整叶文件集合、完成标记和配方。估算和核验只能读声明范围内的头部或小文件，提交、撤销、删除和重启恢复始终由模型库处理。对外部模型另存时仍须单独取得复制同意。旧清单的增删和旧同意格式仅由安装迁移代码处理。新增格式应验证转换声明失配、清单额外文件、越界读取、取消及已发布后重开。

### 模型库代码导航

模型库保留一个 actor。ModelLibrary 持有索引、状态和变更通知。ModelRegistration 处理明确登记、授权、租约及注销，ModelInstallation 校验、续装及受控目录，ModelDownloads 调度持久队列，ModelLocalInspection 识别和添加本地文件，ModelPublication 负责提交与冷恢复。附加文件的准备、日志恢复、冲突隔离分别在 ModelAttachmentPreparation、ModelAttachmentRecovery、ModelAttachmentQuarantine。新增转换器应在引擎实现检查器和配方，不在这些文件加型号分支。

LegacyMigration 保存旧索引字段、旧书签的唯一来源、历史下载和中断日志格式。一个路径若能对应多个安装，普通登记必须带明确目录项。不能把父目录发现结果、缺件、其他精度或缺少独立授权的执行包当成单个外部安装。

### 共用层纳入检查（1000fb62）

脚本同时扫描 `Backends/MLX/Sources` 下的命令行和共用实现。迁移过程中只有指向 `Engines/<id>/Sources` 的目录链接由对应引擎负责。其余源码链接拒绝。原三处目录的每文件上限完全不变。主扫描增加 344 行，分隔名和固定身份增加 40 行，交集 9 行，净增加 375 行。下列按职责分组，位置以本次基线文件为准。

- 独立命令用 `d-infer --declaration <签名声明ID> --model <绝对目录> --prompt <输入> --inspect`。音频与视频还要明确修订和本地运行环境。图像参数组由引擎提供。目录仅对这次命令有效，不写成安装。缺少命令提供者、已撤供、任务不匹配或文件不匹配均拒绝。ChatTemplateOverride、AudioExecutionCapabilities 改从引擎取能力。
- ACE*、ExternalACEBackend、ExternalVideo* 及 AudioModelInventory、AudioBackendConfiguration、AudioProviderProcess、MLXAudioBackend 的专用计算和协议归入对应引擎，通用封印检查、进程和提交仍共用。
- 图像数学、视频条件及文件索引中的特定事实由对应引擎或声明提供。歌声合成已通过声明和引擎注册接入独立命令行，普通应用未供应。
- 旧匹配中 `Packages/UI/Sources/DWorkbench/Chat/ChatWebPage.swift` 的 `let blocks: Set<String> = ["p", "div", "section", "article", "main", "br", "li", "h1", "h2", "h3",` 指 HTML 块级标题，与系列重名，现阶段照计，未扩充允许名单。

## S1 构建与请求

- 操作仅在源码树进行。每个引擎放置 [engine.json](../Engines/README.md)，每个安装规格放置 [model.json 及来源文件](../Models/README.md)。运行 `python3 scripts/check-engine-catalog.py --generate` 写入 DWorkbench 资源索引。普通构建只校验，不自动改源码。生产索引随已迁移的声明构建，迁移不更换用户已有的安装身份。
- `EngineCatalog.validate` 同时校验两种语言的键、身份、来源、可调用任务、准备版本、默认值和约束。检查脚本先拒绝重复键和符号链接，使用产品源码编译校验器，反向编码检查未识别字段。命令在 Xcode 工程及工作台测试前置检查中执行。仅运行已有命令行测试不代表签名 App 已加载声明。
- 参数定义必填 id、type、default、helpKey、group；单位按需给出。条件按 when 中所有字段相等触发，require、hide 和 forbid 分开声明。maxProduct 每项给 factors 和 limit。调用 `EngineDeclaration.invocation` 校验有序端口与参数。传给 `InferenceRuntime.submit` 的模型引用仍须有安装身份和准确修订。运行时只在执行副本解析默认预算，获准低内存条件不包括复制授权。引擎从当前授权取得输出位置，每次重新核对。

### 子进程传输

`SubprocessModelEngine` 复用原视频与准备任务使用的受控进程组启动代码 `OwnedEngineProcess`。解释器、宿主、实现和工作目录由装配方从已核验的资源取得。协议 `d-engine/1` 用匿名请求文件作标准输入，含 id、protocol、action、declaration、payload。标准输出逐行 JSON，携带相同协议与 ID、从 0 递增的 sequence，且只有 event、result、error 之一。event 与 Swift InferenceOutput 同形。普通打印单独走诊断流。

Python 实现导出 inspect、estimate、prepare、run（参数依次为声明、数据、事件回调）和无参数 release。每个动作使用独立进程，退出前必经释放，成功终态在释放后发送。取消或超时先向所拥有的进程组发终止信号，必要时强制结束，等待两个管道和进程组完全退出。迟缓消费者会显式中止，不能以缺失事件的流作为成功。

### 工作台端到端探针

工作台从随包的只读索引产生模型库条目和每种任务的操作定义。图像是否按候选逐项取得使用权由输出端口决定。媒体由 ProjectStore 在本次运行目录中按目录描述符读取，并按原规则检查图片、视频、音频或音高结果。实际 WAV 输出沿用浮点 32 位格式，声明给出 sampleRate 和 channels。视频声明 audio，有声时须同时给出 sampleRate。音高请求绑定原声版本及取样范围。文字输入要明确声明 maximumPromptTokens，思考和正文分开保留。符号、参数和端口不赋予文件权限。

全套工作台测试自动执行 `scripts/tests/test-declared-workbench.sh`。手动执行传入同次 SwiftPM 的 debug 产物目录、外盘临时根、含标准 synthetic.mp4 与 synthetic.wav 的夹具目录。脚本创建独立可执行文件与资源副本，随机化六个模型、六个引擎和本地文件，绝不修改 SwiftPM 缓存、产品索引或已有用户资料。第二个进程从盘上读取安装、节点、Quick 结果和聊天，检查没有再次执行。这个测试验证真实控制器、调度和项目写入，计算由测试实现提供，不测正式权重或可见界面。

## S0 静态对照

源固定在 `4f0d429dd98bece9d6e4fe19ca4a70186adec96b`，下表行号均指此提交，区间包含两端。可用 `git show 4f0d429d:<路径>` 对照。外部原扫描在此树为 76 文件 1,348 行。正式扫描把标点分隔的完整 ID、缩写相连的类型、后缀数字及生成的登记表也纳入，共 81 文件 1,461 行。原集合没有漏行，新增覆盖 113 行。DInference 151、DWorkbench 1,121、UI 101、App 88、DRuntime 0。两处三级标题仅与型号同名，保留在扫描结果中。数字代表匹配行数，不等于独立缺陷数。

`python3 scripts/check-model-neutral.py --details` 按当前源码打印逐行匹配。按文件计数，不允许在一个文件删旧分支换取另一个文件新增特例。每次迁移后运行 `--lower-baseline` 并提交调低的数字。静态检查不能判断没有型号字样的特例，仍须复核实际调用者和随机身份的测试引擎。

### 不能只填固定默认值的差别

- **安装与准备**　多个组件可能有不同来源、修订、精度和目录。声明需要文件组与来源到执行身份的映射。准备步骤还需指明触发的加载方式、派生文件和重建来源。检查和估算应给出可复用清单、最终新增量和准备峰值。外部库的只读复用与本地写入权限分离，自动低内存选择不能代替复制授权。
- **输入和限制**　单个参数范围无法表达输入加输出总额、排他下界、源帧时长一致、同音高区间不重叠，或空输入与未提供的区别。简单关系在声明中统一约束，需解析媒体或乐谱的判断归对应引擎检查。文件身份由宿主在实际加载前复核。
- **入口与显示**　任务应标明可用入口及端口子集，避免编辑专用参数出现在普通生成。多轮、工具、视觉、思考、推荐采样组与预算内默认值需分别声明或由估算返回。不得改写已有选择。产物需比对真实帧数、音轨、采样率与冻结请求。
- **独立命令**　结构化输入见 [歌声引擎](../Engines/audio.singing.qixuan/README.md)。模型声明的 commandLine 与普通应用 offered 分离。非供应声明仅在调用者明确指定目录、声明和固定版本后才能用于命令行，不把本次授权写进项目。撤供但须保留的历史安装与真正删除的功能分开处理。语言包键和许可证清单也需按归属复核。

### 固定提交逐处清单

| 源文件、行号 | 行数 | 当前差异 | 迁移去向 |
|---|---:|---|---|
| `Sources/DInference/ACERequest.swift` 4, 19, 35, 39, 56, 74, 79–80, 82, 85, 89–90, 92–94, 97–98, 116, 119, 123–124, 133, 140, 149, 153, 165 | 26 | 生成或重绘、音符、参考与原声、音频采样及各自参数 | music.generate 的 inputs、parameters、output，历史编码仅给 LegacyMigration |
| `Sources/DInference/AudioRequest.swift` 31–32, 53, 57, 60, 68, 70–71, 109, 124, 127, 131–134, 136, 142, 147, 152–153, 157–158, 163–164, 169 | 25 | 生成或重绘、音符、参考与原声、音频采样及各自参数 | music.generate 的 inputs、parameters、output，历史编码仅给 LegacyMigration |
| `Sources/DInference/AudioSynthesisParameters.swift` 66, 93–94, 96, 103, 105–108, 117–120 | 13 | 生成或重绘、音符、参考与原声、音频采样及各自参数 | music.generate 的 inputs、parameters、output，历史编码仅给 LegacyMigration |
| `Sources/DInference/ExternalVideoExecutionProfile.swift` 4–5, 7–8, 10, 23–25, 35, 38, 40, 42–43, 50 | 14 | 时序步距、引导、帧条件、种子、分辨率和解码预算 | video.generate 的 inputs、step、multipleOf、maxProduct、estimate |
| `Sources/DInference/ExternalVideoModelManifest.swift` 26–29, 34–36 | 7 | 固定编码器、分词器、权重及准备路径 | 组件 files、revision、engine.config、inspect/prepare |
| `Sources/DInference/ImageExecutionCapability.swift` 23–24, 31–32, 41–42, 49, 68–70, 88–93, 101–102, 104, 112–113, 116–117, 119–120, 130, 132, 142, 156, 173 | 30 | 参考图、步数、引导值、像素限制、固定默认值 | image.generate 的端口、参数范围、fixed、estimate |
| `Sources/DInference/InferenceExecutionPlan.swift` 37–39, 47–50, 52, 55, 68, 71, 157 | 12 | 按类型改写低内存请求、记录实际方式 | residency、estimate，仅改变驻留 |
| `Sources/DInference/PitchAnalysis.swift` 32 | 1 | 识别音高的固定配置 | audio.pitch 的 id、输出时序及 engine.config |
| `Sources/DInference/TextExecutionCapability.swift` 26–27, 36, 43, 48, 86, 90, 98–99, 104, 107, 109 | 12 | 有序消息、视觉、工具和思考，预算错误 | text.generate 的 inputs、output、limits、estimate，公共错误引用参数 |
| `Sources/DInference/TextVisualReference.swift` 65 | 1 | 有序消息、视觉、工具和思考，预算错误 | text.generate 的 inputs、output、limits、estimate，公共错误引用参数 |
| `Sources/DInference/VideoExecutionCapability.swift` 5–6, 20, 23–24 | 5 | 时序步距、引导、帧条件、种子、分辨率和解码预算 | video.generate 的 inputs、step、multipleOf、maxProduct、estimate |
| `Sources/DInference/VideoRequest.swift` 23–25, 90 | 4 | 时序步距、引导、帧条件、种子、分辨率和解码预算 | video.generate 的 inputs、step、multipleOf、maxProduct、estimate |
| `Sources/DInference/WanTokenizerResource.swift` 3 | 1 | 固定编码器、分词器、权重及准备路径 | 组件 files、revision、engine.config、inspect/prepare |
| `Packages/UI/Sources/DWorkbench/Audio/AudioCreationDraft.swift` 5, 30, 72 | 3 | 旧项目默认值和序列格式 | LegacyMigration，新增请求只读参数默认值 |
| `Packages/UI/Sources/DWorkbench/Audio/AudioTypes.swift` 3, 19, 27 | 3 | 音轨、帧数、时长、采样率和产物校验 | output 与 run 返回值交叉校验，保留保存和重开检查 |
| `Packages/UI/Sources/DWorkbench/Chat/ChatController.swift` 1093 | 1 | 对话资格和回放识别 | tasks 的多轮能力、模型身份与来源快照 |
| `Packages/UI/Sources/DWorkbench/Chat/ChatRequestInspection.swift` 132 | 1 | 对话资格和回放识别 | tasks 的多轮能力、模型身份与来源快照 |
| `Packages/UI/Sources/DWorkbench/Chat/ChatWebPage.swift` 236 | 1 | HTML 三级标题及排版字号，和引擎无关 | 扫描词法重合，保留计数，不增白名单 |
| `Packages/UI/Sources/DWorkbench/Library/SharedLibraryConcept.swift` 58–59, 61–64, 67, 88–92 | 12 | 名称、系列、精度、参数量、蒸馏、用途、搜索与节点分组 | display、tasks、offered、来源及模型自己的语言键 |
| `Packages/UI/Sources/DWorkbench/Models/FixedTextModel.swift` 6 | 1 | 固定型号定义、生成的登记表和标题 | display、engine、inspect，生成索引只保留通用读取入口 |
| `Packages/UI/Sources/DWorkbench/Models/FluxInstallationLayout.swift` 9, 13, 22, 26, 34–35, 41, 43–45, 89, 192, 203, 227, 247 | 15 | 量化、文件和张量形状 | engine.config 与 inspect |
| `Packages/UI/Sources/DWorkbench/Models/ImageGenerationSettings.swift` 24 | 1 | 参考图、步数、引导值、像素限制、固定默认值 | image.generate 的端口、参数范围、fixed、estimate |
| `Packages/UI/Sources/DWorkbench/Models/ModelACEPreparation.swift` 6–8, 10–11, 15–16, 19, 32, 46 | 10 | 转换、分片及组装来源、配方和精度 | files、preparation、inspect 与 prepare |
| `Packages/UI/Sources/DWorkbench/Models/ModelLibrary.swift` 21, 66–68, 85–87, 89, 117–118, 140, 195–196, 201–202, 204, 209, 232 | 18 | 转换器注入、挂起任务及旧索引 | 引擎注册、准备任务及 LegacyMigration |
| `Packages/UI/Sources/DWorkbench/Models/ModelLibrary.swift` 262–263, 266–267, 270, 281, 295–297, 300, 322–324, 367–369, 375, 398, 400–401, 405, 409, 412, 415, 431–432, 446, 468–469, 471–473, 482, 484, 487, 506–507 | 37 | 旧索引、已退役脚本、分词器与来源变更 | LegacyMigration，保留安装身份与原索引备份 |
| `Packages/UI/Sources/DWorkbench/Models/ModelLibrary.swift` 779, 798–801, 934, 958, 961, 984, 1018, 1040, 1050, 1066, 1124, 1133, 1143, 1147, 1150–1151, 1328, 1334–1335, 1342, 1414 | 24 | 恢复检查、默认型号、复制及重新定位 | 显式声明、inspect、文件组、统一恢复 |
| `Packages/UI/Sources/DWorkbench/Models/ModelLibrary.swift` 1452, 1463, 1475, 1501–1505, 1567, 1598–1599, 1698–1700, 1751–1752, 1760, 1762, 1770–1771, 1811, 1813, 1816, 1825, 1829, 1841, 1850, 1866 | 28 | 开始、停止、核验、缺件和补件 | prepare、release、inspect，旧任务经迁移 |
| `Packages/UI/Sources/DWorkbench/Models/ModelLibrary.swift` 2137, 2155, 2258, 2262, 2278–2281, 2286, 2336 | 10 | 任务授权、下载调度和用量预留 | estimate 返回空间，库管理同意和准入 |
| `Packages/UI/Sources/DWorkbench/Models/ModelLibrary.swift` 2368, 2374–2375, 2382–2383, 2387–2388, 2392–2393, 2403, 2405, 2414–2415, 2417 | 14 | 旧配方和任务的版本检查 | LegacyMigration 和准备版本 |
| `Packages/UI/Sources/DWorkbench/Models/ModelLibrary.swift` 2601, 2626–2627, 2667, 2711, 2794, 2821, 2829, 2831, 2838, 2964, 2998, 3073, 3133, 3157, 3169, 3202, 3326, 3413, 3416, 3458, 3585, 3646, 3649 | 24 | 下载、空间和删除恢复的互锁 | 库统一调度及发布，estimate 核峰值 |
| `Packages/UI/Sources/DWorkbench/Models/ModelLibrary.swift` 3838, 3913, 3922, 4023, 4126, 4282, 4321–4322, 4326, 4328, 4331, 4373–4374, 4376, 4453, 4621 | 16 | 跨库复用、独立副本、分目录或成包 | 文件组、来源策略、inspect、prepare |
| `Packages/UI/Sources/DWorkbench/Models/ModelLibrary.swift` 4762–4765, 4777–4778, 4785–4786, 4788–4790, 4792, 4794, 4797–4798, 4800–4802, 4806, 4815, 4817–4818, 4826, 4832, 4838–4839, 4851, 4853, 4860, 4862, 4864, 4866, 4868, 4870, 4872, 4876, 4878, 4883, 4891, 4895, 4897, 4903–4904, 4912–4914, 4923, 4928–4929, 4931, 4934–4935, 4937–4940, 4942–4943, 4947–4948, 4950, 4952–4953, 4959–4960, 4962, 4964–4965, 4967–4968, 4970–4971, 4976–4977, 4980, 4987, 4989–4990, 4992–4995, 4999, 5007, 5009–5011, 5014–5015, 5017, 5020–5022, 5025–5027, 5029–5030, 5032, 5038, 5045, 5067, 5072, 5076, 5087, 5091–5092, 5094, 5099, 5120, 5139, 5149, 5154–5155, 5204–5206, 5212, 5229, 5232, 5244, 5255, 5257–5258, 5261, 5264–5265, 5274, 5277, 5282–5283, 5292–5293, 5298, 5307–5308, 5310, 5313, 5319, 5330, 5383, 5416, 5423–5424, 5429, 5432, 5446, 5455–5456, 5469–5470, 5476, 5495, 5497–5498, 5500, 5504, 5508, 5510, 5514–5516, 5523, 5528–5529, 5532, 5541, 5550–5551, 5557, 5559–5560, 5562–5563, 5565, 5567, 5572, 5613, 5645, 5659–5660, 5665, 5673–5674, 5680–5681, 5683, 5685, 5699, 5721, 5725, 5729–5730, 5733–5735, 5739–5741, 5743–5744, 5746–5747, 5753–5755, 5758, 5761–5762, 5764–5765, 5772–5773, 5775, 5780, 5785–5786, 5788, 5796, 5803, 5807–5809, 5811, 5816, 5819–5820, 5823–5825, 5831, 5833, 5835, 5840, 5843–5844, 5850–5851, 5853, 5856, 5859, 5865, 5874, 5878, 5880, 5882–5885, 5888, 5899–5900, 5903, 5908, 5910, 5916–5917, 5925, 5932, 5938, 5941, 5944, 5946, 5949, 5955–5956, 5959, 5963, 5966, 5969, 5974 | 271 | 事务日志、隔离、回滚与同步 | 库统一按产物清单验证归属并恢复 |
| `Packages/UI/Sources/DWorkbench/Models/ModelLibrary.swift` 5999, 6001, 6008, 6014, 6020–6023, 6030, 6036, 6039, 6041, 6045, 6048, 6055, 6059, 6066, 6075, 6090–6091, 6095–6098, 6102, 6109–6111, 6114, 6118–6119, 6121–6122, 6126, 6128, 6138, 6140, 6143, 6145, 6147, 6152–6153, 6156–6157, 6159–6160, 6162, 6169–6170, 6174–6176, 6180, 6185–6186, 6188–6190, 6196–6197, 6203, 6212, 6223–6224, 6227, 6234–6235, 6237–6238, 6241–6242, 6244–6245, 6249–6250, 6253, 6255–6256, 6258, 6265, 6273–6274, 6277, 6287, 6289–6290, 6295, 6300, 6309, 6311, 6314, 6316, 6320–6321, 6325, 6329, 6335, 6337–6338, 6344, 6362, 6364, 6367–6368, 6371, 6374, 6378, 6387–6388, 6390, 6400, 6403, 6407, 6414–6417 | 117 | 层文件集合、额外发布和断点恢复 | 引擎 inspect/prepare，库负责发布和持久化 |
| `Packages/UI/Sources/DWorkbench/Models/ModelLibrary.swift` 6435–6437, 6440, 6447–6449, 6454, 6457, 6464, 6466–6467, 6469–6470, 6474–6475, 6487, 6504, 6563, 6565, 6571–6572, 6575–6578, 6605, 6630, 6636, 6639–6640, 6645, 6651–6653, 6655, 6692–6693, 6695, 6700, 6711, 6715–6717, 6724, 6735, 6737, 6752, 6759, 6765, 6775, 6777, 6780–6781, 6793, 6796, 6798–6799, 6807, 6815–6816, 6818, 6821–6822, 6826, 6828, 6830–6831, 6838–6839, 6841–6843, 6852, 6855, 6857, 6859, 6861, 6865, 6869–6870, 6873, 6878, 6883–6887, 6893, 6898, 6915–6917, 6920, 6925, 6934–6935, 6943–6944, 6948, 6956, 6958, 6965, 6967, 6971–6972, 6976 | 107 | 按加载方式确认复制、估算及清理 | 估算及可重建依赖，库决定授权与删除 |
| `Packages/UI/Sources/DWorkbench/Models/ModelLibraryFiles.swift` 218, 220, 243, 249–250, 264, 267, 275–277, 543, 548, 551, 553, 556, 559, 568, 571, 575, 579 | 20 | 派生文件身份、暂存及空间和权限核验 | prepare 产物清单，库统一核权限和文件身份 |
| `Packages/UI/Sources/DWorkbench/Models/ModelLibraryTypes.swift` 18, 144, 146, 148, 159, 162–163, 168, 171, 174, 182, 184, 206, 212, 220, 222, 224, 229, 233–234, 236, 345, 373–376, 380, 389, 402, 785, 792 | 31 | 供应状态、操作选择、容量、恢复及执行身份 | tasks、offered、estimate、组件和来源映射 |
| `Packages/UI/Sources/DWorkbench/Models/ModelVideoPreparation.swift` 9–12 | 4 | 转换、分片及组装来源、配方和精度 | files、preparation、inspect 与 prepare |
| `Packages/UI/Sources/DWorkbench/Models/ModelWanPreparation.swift` 7, 10, 13, 37, 44, 55, 59, 63, 65, 75, 77, 88, 99, 103–104, 117 | 16 | 转换、分片及组装来源、配方和精度 | files、preparation、inspect 与 prepare |
| `Packages/UI/Sources/DWorkbench/Models/TextModelProfiles.swift` 94, 108, 110, 123–124, 242 | 6 | 固定型号定义、生成的登记表和标题 | display、engine、inspect，生成索引只保留通用读取入口 |
| `Packages/UI/Sources/DWorkbench/Models/TextNodeIndex.generated.swift` 4–6, 9, 11–14, 17, 19–22, 25, 27–30, 33, 35–38, 40–41, 43–46, 48–49, 51–54, 56–57, 59–62, 64–65, 67, 79–80, 85, 91–92 | 49 | 固定型号定义、生成的登记表和标题 | display、engine、inspect，生成索引只保留通用读取入口 |
| `Packages/UI/Sources/DWorkbench/Nodes/ModelNodeCatalog.swift` 7, 9, 12, 15, 18, 21–22, 24, 27, 36, 95–96, 98, 100, 102, 108, 110, 112, 135, 178, 185, 187, 192, 209, 211, 213, 215, 220, 266–267, 269, 271, 280, 322–324, 329–330, 334, 336, 386, 390–392, 399, 420, 445–446, 450–451, 453, 455, 457, 508 | 54 | 名称、系列、精度、参数量、蒸馏、用途、搜索与节点分组 | display、tasks、offered、来源及模型自己的语言键 |
| `Packages/UI/Sources/DWorkbench/Nodes/ModelNodeExternalVideoCatalog.swift` 7–8, 11, 13, 15, 22 | 6 | 名称、系列、精度、参数量、蒸馏、用途、搜索与节点分组 | display、tasks、offered、来源及模型自己的语言键 |
| `Packages/UI/Sources/DWorkbench/Nodes/ModelParameterScale.swift` 28, 32, 34–40, 46, 48–50, 62–63, 66, 69–85 | 33 | 名称、系列、精度、参数量、蒸馏、用途、搜索与节点分组 | display、tasks、offered、来源及模型自己的语言键 |
| `Packages/UI/Sources/DWorkbench/Nodes/ReleaseModelDescriptors.swift` 11, 28, 31, 33–37, 39 | 9 | 名称、系列、精度、参数量、蒸馏、用途、搜索与节点分组 | display、tasks、offered、来源及模型自己的语言键 |
| `Packages/UI/Sources/DWorkbench/Project/ProjectStore.swift` 910, 912, 1225–1226, 3076, 3098, 3103, 3110, 3225, 3237–3238, 3313, 3940, 3946, 3948, 4484–4485 | 17 | 音轨、帧数、时长、采样率和产物校验 | output 与 run 返回值交叉校验，保留保存和重开检查 |
| `Packages/UI/Sources/DWorkbench/Quick/QuickAudioPresentation.swift` 6, 17, 25, 32, 36, 41, 50 | 7 | 专有表单、可见性、采样组和高级设置 | tasks、参数类型、条件、入口范围及推荐组 |
| `Packages/UI/Sources/DWorkbench/Quick/QuickGeneration.swift` 568, 571, 582 | 3 | 专有表单、可见性、采样组和高级设置 | tasks、参数类型、条件、入口范围及推荐组 |
| `Packages/UI/Sources/DWorkbench/Quick/QuickProjectDraftTransfer.swift` 26 | 1 | 复制时的旧图像配置限制 | tasks、能力及旧项目映射 |
| `Packages/UI/Sources/DWorkbench/State/ProjectSession.swift` 26, 28–29, 260–261, 264, 268, 270–271, 788, 790, 792, 816, 1590, 1608, 1654, 1833, 1855, 2151, 2166, 2482–2483, 2487, 2668, 2672, 2719, 3379, 3707, 3715, 3717, 3759–3761 | 33 | 选择、缺省能力、安装、请求提交和恢复 | 任务和端口匹配、实际安装身份、engine.id、run 及 LegacyMigration |
| `Packages/UI/Sources/DWorkbench/Text/TextGenerationSettings.swift` 13 | 1 | 旧项目默认值和序列格式 | LegacyMigration，新增请求只读参数默认值 |
| `Packages/UI/Sources/DWorkbench/Video/VideoCreationDraft.swift` 36 | 1 | 旧项目默认值和序列格式 | LegacyMigration，新增请求只读参数默认值 |
| `Packages/UI/Sources/DWorkbench/Video/VideoOutputInspectionPolicy.swift` 6–10, 13–15, 22–25, 31–33 | 15 | 音轨、帧数、时长、采样率和产物校验 | output 与 run 返回值交叉校验，保留保存和重开检查 |
| `Packages/UI/Sources/DWorkbench/Workflow/Models/WorkflowModelBinding.swift` 114–116, 129, 132, 134 | 6 | 选择、缺省能力、安装、请求提交和恢复 | 任务和端口匹配、实际安装身份、engine.id、run 及 LegacyMigration |
| `Packages/UI/Sources/DWorkbench/Workflow/Models/WorkflowModelRoutes.swift` 37–40, 48, 112, 115, 137, 151, 162, 193 | 11 | 选择、缺省能力、安装、请求提交和恢复 | 任务和端口匹配、实际安装身份、engine.id、run 及 LegacyMigration |
| `Packages/UI/Sources/DWorkbench/Workflow/Models/WorkflowVideoRecipe.swift` 10–13, 40–41, 43–44 | 8 | 种子、时间、尺寸、首尾帧、编辑区间、示例选择和执行 | 参数、端口、限制、estimate 建议、run |
| `Packages/UI/Sources/DWorkbench/Workflow/Operations/WorkflowACEOperation.swift` 5–7, 31, 39, 42, 44, 50, 52, 54, 56–57, 63, 65, 67, 69, 74 | 17 | 种子、时间、尺寸、首尾帧、编辑区间、示例选择和执行 | 参数、端口、限制、estimate 建议、run |
| `Packages/UI/Sources/DWorkbench/Workflow/Operations/WorkflowExternalVideoOperations.swift` 9, 12, 19–22, 29, 35 | 8 | 种子、时间、尺寸、首尾帧、编辑区间、示例选择和执行 | 参数、端口、限制、estimate 建议、run |
| `Packages/UI/Sources/DWorkbench/Workflow/Operations/WorkflowImageOperations.swift` 5–6 | 2 | 种子、时间、尺寸、首尾帧、编辑区间、示例选择和执行 | 参数、端口、限制、estimate 建议、run |
| `Packages/UI/Sources/DWorkbench/Workflow/Operations/WorkflowLanguageOperations.swift` 44–45, 48, 149, 271 | 5 | 种子、时间、尺寸、首尾帧、编辑区间、示例选择和执行 | 参数、端口、限制、estimate 建议、run |
| `Packages/UI/Sources/DWorkbench/Workflow/Operations/WorkflowMusicOperations.swift` 9, 67, 74, 81, 110, 112, 128 | 7 | 种子、时间、尺寸、首尾帧、编辑区间、示例选择和执行 | 参数、端口、限制、estimate 建议、run |
| `Packages/UI/Sources/DWorkbench/Workflow/Operations/WorkflowQwenSampling.swift` 3, 11–12 | 3 | 专有表单、可见性、采样组和高级设置 | tasks、参数类型、条件、入口范围及推荐组 |
| `Packages/UI/Sources/DWorkbench/Workflow/WorkflowBatchSeeds.swift` 42, 46–47 | 3 | 种子、时间、尺寸、首尾帧、编辑区间、示例选择和执行 | 参数、端口、限制、estimate 建议、run |
| `Packages/UI/Sources/DWorkbench/Workflow/WorkflowBuiltins.swift` 16 | 1 | 选择、缺省能力、安装、请求提交和恢复 | 任务和端口匹配、实际安装身份、engine.id、run 及 LegacyMigration |
| `Packages/UI/Sources/DWorkbench/Workflow/WorkflowController.swift` 940, 946–947, 1423, 1856–1857 | 6 | 种子、时间、尺寸、首尾帧、编辑区间、示例选择和执行 | 参数、端口、限制、estimate 建议、run |
| `Packages/UI/Sources/DWorkbench/Workflow/WorkflowExamples.swift` 7 | 1 | 种子、时间、尺寸、首尾帧、编辑区间、示例选择和执行 | 参数、端口、限制、estimate 建议、run |
| `Packages/UI/Sources/DWorkbench/Workflow/WorkflowLanguageExamples.swift` 320, 450 | 2 | 种子、时间、尺寸、首尾帧、编辑区间、示例选择和执行 | 参数、端口、限制、estimate 建议、run |
| `Packages/UI/Sources/DWorkbench/Workflow/WorkflowOperation.swift` 35, 90 | 2 | 选择、缺省能力、安装、请求提交和恢复 | 任务和端口匹配、实际安装身份、engine.id、run 及 LegacyMigration |
| `Packages/UI/Sources/DWorkbench/Workflow/WorkflowRegistry.swift` 163 | 1 | 选择、缺省能力、安装、请求提交和恢复 | 任务和端口匹配、实际安装身份、engine.id、run 及 LegacyMigration |
| `Packages/UI/Sources/DWorkbench/Workflow/WorkflowServices.swift` 284, 332, 630–631, 633, 636, 643, 661, 679, 904, 950, 1009, 1013, 1016, 1029, 1069, 1247, 1493 | 18 | 选择、缺省能力、安装、请求提交和恢复 | 任务和端口匹配、实际安装身份、engine.id、run 及 LegacyMigration |
| `Packages/UI/Sources/UI/Localization/ModelNodeUILocalization.swift` 12–15 | 4 | 名称、系列、精度、参数量、蒸馏、用途、搜索与节点分组 | display、tasks、offered、来源及模型自己的语言键 |
| `Packages/UI/Sources/UI/State/ModelLibraryModel.swift` 1283, 1305, 1627, 1633, 1635, 1641–1642, 1838 | 8 | 转换与独立副本、空间、准备、缺件或失效恢复 | preparation、inspect、estimate、prepare，复制确认独立保留 |
| `Packages/UI/Sources/UI/Views/Chat/ChatMarkdownView.swift` 74 | 1 | HTML 三级标题及排版字号，和引擎无关 | 扫描词法重合，保留计数，不增白名单 |
| `Packages/UI/Sources/UI/Views/Chat/ChatWorkbenchView.swift` 704, 2821–2822, 2825, 2840, 2842, 2851 | 7 | 专有表单、可见性、采样组和高级设置 | tasks、参数类型、条件、入口范围及推荐组 |
| `Packages/UI/Sources/UI/Views/LowMemoryDecisionPanel.swift` 226 | 1 | 转换与独立副本、空间、准备、缺件或失效恢复 | preparation、inspect、estimate、prepare，复制确认独立保留 |
| `Packages/UI/Sources/UI/Views/ModelAcquisitionView.swift` 187–188, 407 | 3 | 转换与独立副本、空间、准备、缺件或失效恢复 | preparation、inspect、estimate、prepare，复制确认独立保留 |
| `Packages/UI/Sources/UI/Views/ModelLibraryView.swift` 61, 100, 137, 140, 142, 144, 149, 153, 156, 257, 461, 554, 597, 601, 604, 608, 611 | 17 | 转换与独立副本、空间、准备、缺件或失效恢复 | preparation、inspect、estimate、prepare，复制确认独立保留 |
| `Packages/UI/Sources/UI/Views/ModelLocalFilesForm.swift` 262, 301–302 | 3 | 转换与独立副本、空间、准备、缺件或失效恢复 | preparation、inspect、estimate、prepare，复制确认独立保留 |
| `Packages/UI/Sources/UI/Views/Quick/ModelSpecificationSummary.swift` 67 | 1 | 名称、系列、精度、参数量、蒸馏、用途、搜索与节点分组 | display、tasks、offered、来源及模型自己的语言键 |
| `Packages/UI/Sources/UI/Views/Quick/QuickAudioViews.swift` 24, 41, 63, 205, 231, 244 | 6 | 专有表单、可见性、采样组和高级设置 | tasks、参数类型、条件、入口范围及推荐组 |
| `Packages/UI/Sources/UI/Views/Quick/QuickGenerationView.swift` 171, 582, 607, 613, 633–634, 1969, 2083 | 8 | 专有表单、可见性、采样组和高级设置 | tasks、参数类型、条件、入口范围及推荐组 |
| `Packages/UI/Sources/UI/Views/Quick/QwenParameterControls.swift` 43, 57, 62, 81, 90, 101, 160, 166, 171–172, 174, 177, 186, 190, 192, 196–197, 202, 211, 213, 216, 219, 247 | 23 | 专有表单、可见性、采样组和高级设置 | tasks、参数类型、条件、入口范围及推荐组 |
| `Packages/UI/Sources/UI/Views/WorkbenchThirdPartyNotices.swift` 79 | 1 | 引擎许可目录枚举 | 随包签名引擎清单和许可文件 |
| `Packages/UI/Sources/UI/Views/Workflow/SharedModelLibraryCard.swift` 54–55 | 2 | 转换与独立副本、空间、准备、缺件或失效恢复 | preparation、inspect、estimate、prepare，复制确认独立保留 |
| `Packages/UI/Sources/UI/Views/Workflow/WorkflowCanvasView.swift` 2260, 2442, 2699, 2736–2737 | 5 | 专有表单、可见性、采样组和高级设置 | tasks、参数类型、条件、入口范围及推荐组 |
| `Packages/UI/Sources/UI/Views/Workflow/WorkflowLibraries.swift` 50 | 1 | 名称、系列、精度、参数量、蒸馏、用途、搜索与节点分组 | display、tasks、offered、来源及模型自己的语言键 |
| `Packages/UI/Sources/UI/Views/Workflow/WorkflowOperationTree.swift` 63–70, 72 | 9 | 名称、系列、精度、参数量、蒸馏、用途、搜索与节点分组 | display、tasks、offered、来源及模型自己的语言键 |
| `Packages/UI/Sources/UI/Views/Workflow/WorkflowWorkspacePanels.swift` 61 | 1 | 专有表单、可见性、采样组和高级设置 | tasks、参数类型、条件、入口范围及推荐组 |
| `D/AppModelModules.swift` 79, 82, 84, 93, 97, 100, 106–108 | 9 | 逐个绑定实现、验证示例和供应状态 | engine.id、minVersion、offered、tasks，inspect 核验，按注册表装配 |
| `D/AppSessionFactory.swift` 16, 24–26, 31, 33, 35, 45, 47, 70–71, 87, 104, 138, 163, 205, 213 | 17 | 逐个绑定实现、验证示例和供应状态 | engine.id、minVersion、offered、tasks，inspect 核验，按注册表装配 |
| `D/BundledAudioEngine.swift` 9–11, 14–15, 19, 24–25, 29, 34–35, 39, 44–49, 54, 62, 64–66, 69–76, 80, 82–83, 85, 88–90, 115, 150, 161 | 41 | 独立引擎资源、许可、文件核验及转换器选择 | 签名资源清单、preparation、宿主和 inspect/prepare |
| `D/WorkbenchBootstrap.swift` 295–297, 301–302, 311, 313, 315, 317, 321, 324–327, 329, 331, 335, 343, 345, 364, 389 | 21 | 独立引擎资源、许可、文件核验及转换器选择 | 签名资源清单、preparation、宿主和 inspect/prepare |

### 独立复查补录

主检查保留上述逐文件上限。另对分隔符写法、固定修订和摘要分别设第二组逐文件计数，不能用两组间的增减抵消。固定版本 140 行，其中 110 行与前表重合，以下为另 30 行。总计 1,491 个位置。该组也覆盖没有型号名但写死 9B 结构的预算入口；对应的结构和估算方法在 WorkflowLanguageOperations.swift 19–44 行，整段应归估算实现。

| 位置 | 含义及归属 |
|---|---|
| `Sources/DInference/PitchAnalysis.swift` 34 | 固定修订或文件摘要 → revision、files、inspect |
| `Sources/DInference/VideoExecutionCapability.swift` 7 | 固定修订或文件摘要 → revision、files、inspect |
| `Sources/DInference/WanTokenizerResource.swift` 10, 11, 12, 13 | 固定修订或文件摘要 → revision、files、inspect |
| `Packages/UI/Sources/DWorkbench/Models/ModelACEPreparation.swift` 9, 14 | 固定修订或文件摘要 → revision、files、inspect |
| `Packages/UI/Sources/DWorkbench/Models/ModelLibrary.swift` 433, 6633, 6635, 6637 | 固定修订或文件摘要 → revision、files、inspect |
| `Packages/UI/Sources/DWorkbench/Models/ModelLibraryTypes.swift` 189, 207, 217, 230 | 停供摘要、来源与执行校验 → offered、files、inspect 及旧身份迁移 |
| `Packages/UI/Sources/DWorkbench/Models/ModelWanPreparation.swift` 8 | 固定修订或文件摘要 → revision、files、inspect |
| `Packages/UI/Sources/DWorkbench/Models/TextNodeIndex.generated.swift` 81 | 固定修订或文件摘要 → revision、files、inspect |
| `Packages/UI/Sources/DWorkbench/Nodes/ModelNodeCatalog.swift` 101, 186, 272, 456 | 固定修订或文件摘要 → revision、files、inspect |
| `Packages/UI/Sources/DWorkbench/Nodes/ModelParameterScale.swift` 33 | 权重和解码精度 → display |
| `Packages/UI/Sources/DWorkbench/Nodes/ReleaseModelDescriptors.swift` 38 | 固定修订或文件摘要 → revision、files、inspect |
| `Packages/UI/Sources/DWorkbench/Workflow/Operations/WorkflowLanguageOperations.swift` 22 | 固定内存几何与预算默认值 → estimate |
| `Packages/UI/Sources/DWorkbench/Workflow/WorkflowController.swift` 951, 952 | 固定内存几何与预算默认值 → estimate |
| `D/AppSessionFactory.swift` 32 | 固定修订或文件摘要 → revision、files、inspect |
| `D/BundledAudioEngine.swift` 55, 79 | 运行包路径 → 引擎资源清单 |
