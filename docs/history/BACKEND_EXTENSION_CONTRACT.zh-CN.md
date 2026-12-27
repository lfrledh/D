# 后端扩展约束与新UI服务接线

## D 1.0 R2 · 已适配文字模型的独立接入

1. 在隔离分支选择已支持的推理契约。Qwen2 单次提示和改写使用原 4 位分组 64，不能接多轮。Qwen VLM 只接受已适配的结构和对应精度。算法、端口或设备执行方式发生变化时先补适配器及其数值对照。
2. 在 `ModelNodes/Text/<新 ID>/node.json` 声明仓库配套清单、唯一排序、供应状态和能力。清单在 `Packages/UI/Sources/DWorkbench/Models/Resources`，固定提交、完整文件顺序、大小、摘要算法及摘要。旧 ID、工作流引用与安装实例分别保留。同仓不同修订用新 ID。临时撤供只设 `offered=false`，不删历史解析。旧身份对照取自 725fcff7，不能用新输出重签兼容表。
3. 新配置在节点目录附固定的 `config.json`、权重索引及发布者声明原文（README.md 或 LICENSE）。如引用另一发布者的上游证据，卡片的 base_model 须对应，附 `upstream-<引用原文 SHA256>`。补实际双语资源、独立状态说明和核对日期。历史实测标签不能继承。模型文件留在工作树外。
4. 运行 `python3 -B scripts/generate-text-nodes.py --write`，审阅目录和两个索引的差分、重算目录摘要并人工核对后才更新相邻 sha256 文件。再次无参数运行确认可重建，跑 `python3 -B -m unittest scripts.tests.test_text_nodes` 和 `ReleaseModelContractTests`。独立 QA 以 `D_NODE_TEST_CATALOG_ID` 和 `D_TEST_TEXT_MODEL` 指定单次提示节点及其本地目录，运行 `NodeIntegrationTests`。真实模型、普通包和冷开分别验收。撤供后复查模板、新建、旧成果和显式重定位。

### 同契约 Klein 4B BF16 新修订（R3）

1. 仅在隔离演练线追加已核的官方修订。后端 Resources 新建 `flux2-<标识>-model.json`，按原文件排列写完整 18 项、算法、字节数和摘要。用该修订 README 核对 4B Transformer，记录 `scaleCheckedAt`。同字节修订仍须由用户明确选择。
2. 在目录追加独立 ID 和准确 revision，`workflowIdentity` 为 `image:<revision>`，沿用 `d.image.generate`。把 provenance 指向新清单，补齐准入与来源字段、两种语言的授权摘要、`modelManagement.catalog.<id>.memory` 和 `.spec`。不得继承不同修订的实测状态。
3. 同上重新生成，核对新增的 UI 注册项、后端资源名和清单摘要、旧项未变及目录 sha256。先拒收错清单、错语言和不兼容文件，再用准确权重核对安装、按修订选择、取消释放、生成、保存恢复。验证撤供及已有结果访问。演练线不得合入首发目录。

## 节点边界整理增量（D-NODE-BOUNDARY-01，已本地集成）

以下是已本地集成M0与节点边界的实现范围，不将未整合AP1/CORE/I2V升级为已实现。当前版本、测试、接纳及同步状态只见[当前行动](../CURRENT_ACTIONS.zh-CN.md)。本节替代下文在2026-09-24所作的“尚无节点执行”时态；其未覆盖模态/发行责任继续有效。

- `Workflow/Operations`：文字、图像、资产三个具体操作模块，`WorkflowBuiltins`仅静态装配。共用`WorkflowOperationSupport`校验；`WorkflowRegistry`拥有类型/端口/版本/连接校验。新增同类操作需实现并登记，不修改调度器。操作ID、定义版本、节点实例UUID、模型内容身份、安装ID继续分开。
- `Workflow/Models`：`WorkflowModelBinding`每运行节点独立绑定identity/reference/backendID/图像recipe及release；`WorkflowModelBookmarks`仅私有授权偏好，不是第二模型安装器。`WorkflowServices`按nodeUUID保存绑定；指定身份缺失时拒绝，不使用当前页面模型。空ID首次明确运行冻结默认，运行中不重读默认。
- `ProjectSession.openWorkflow/registerWorkflowModel`仍是应用装配与授权协调点：图片复用ModelLibrary安装使用权，文字和旧图片通过LocationAccess独立运行租约。选择回调捕获controller/graph/node及旧绑定，取消/换项目/删节点/更改绑定不误写。相同revision重定位是显式操作；私有书签不进流程与媒体。
- `WorkflowImageRecipe`将当前Klein请求/参考profile选择移出通用执行服务；增加另一实现仍需真实适配、App注册、能力校验和数值/资源测试。现有WorkbenchSession的音视频入口并未统一为任意模型平台，DInference图像能力仍为已支持Klein家族。
- `Media/ImageCodec`与`ImageCodecRegistry`独立登记格式签名、UTI、编码/透明度规则；`WorkflowImageProcessor`共用几何、输入预算和编码后回读。默认PNG/JPEG，resize默认PNG属于该操作合同。静态模块化不承诺动态二进制插件/随意安装第三方代码，也不证明RAW已支持。
- 定义中的`modelKind`/`interaction`供真实调用者选择模型入口、资产输入或人工决定，不根据操作ID前缀或自然语言文案猜执行。值型字段和执行ID不是翻译键。文件重分组不改变已存图、参数、端口和资产身份。

### 显示语言边界

`UI/Localization`负责语言包校验、回退、选择与显示投影；`UI/Resources/Localization/{en,zh-Hans}.json`是内置词表，`LanguageSettingsView`负责显式导入。App的WorkbenchBootstrap注入生产容器或独立测试suite/目录；纯组件默认不写真实偏好。默认跟随系统，也可选择语言；选择改变显示，不设置视图`.id(language)`、不重建工作流、不改变数字参数的输入Locale。

包是UTF-8 JSON：`schemaVersion`整数1、`locale`语言标识、`displayName`名称、`strings`命名键到文字的字典。512KiB/2000项/单值4096字符/键160 ASCII字符；版本、类型、占位、大小不符时拒绝。`system`为保留选择值；内置包和已导入同locale不自动覆盖。缺键依次回退同语言内置、英文、调用方fallback；未知规范键保留并报告但不执行。命名占位如`{count}`只替换一遍，不能传入代码/printf/HTML，不访问包中URI。

译者从内置英文文件复制键与占位到新的locale，修改displayName及显示文字；不要翻译模型/操作ID、参数枚举原值、用户图名/节点名/正文、路径、hash、来源记录。通过“显示语言”显式导入并选择；失败不会覆盖已有包。已保存的显式语言失效时只在内存回退跟随系统，保留原偏好与坏文件；显式选择必须精确匹配已安装标识，不悄悄换同语系的另一地区包。只有跟随系统使用语言族回退。正式应用不将授权书签、设备身份或密钥混入语言文件。

本批覆盖画布通用控件、节点定义的显示投影及语言入口。旧模态页、模型说明页、大部分服务String错误和执行计划仍可显示中文，是已列出的逐步迁移责任；不能按中文自然语言反解析错误/计划来假装已全部国际化。新增UI文本应使用稳定命名键并同时补中英词条/占位检查；新增结构化错误可逐项投影，不能把历史错误整套改写成执行协议。RTL、全部语言排版、专业翻译及所有旧页国际化未验收。

### 保留的扩展成本

同类节点增加模块与登记已可局部实现；新模型家族/新控制条件/新媒体类型仍需要窄契约、适配、存储/预览和真实验证。当前流程值类型限于文字/图片/候选集合/回执，不能宣称音视频已能任意连线。普通程序无需伪装模型。模型准备、数值、取消、人工等待、资产发布和失败保存仍复用单一运行时/存储所有者。窗口布局和模块拆分都不能替代这些验证。

---


状态：现行工程约束＋源码导航；不是已经实现的统一服务或节点协议。2026-09-24核对源`165c54471c4380eb5482312d6c2c70ab97db48a9`及D-UI-READINESS-01有限增量。当前任务/版本/证据/停点只看[CURRENT_ACTIONS](../CURRENT_ACTIONS.zh-CN.md)与[任务记录](tasks/D-UI-READINESS-01.md)。不解析说明字符串执行，不授权正式节点、插件、候选接纳或发布。

## 2026-09-24源基线说明（历史核查）

以下“本轮/当前/尚未”均指UI-READINESS当时的源能力。M0及本批候选的节点实例、执行和模型绑定以上方增量为准；接纳状态只查CURRENT_ACTIONS。未覆盖的音视频应用接线和发行责任仍有效，不因本次整理取消。

### 身份与事实来源

| 概念 | 当前例子/来源 | 不能混同 |
| --- | --- | --- |
| 说明卡片ID/标签键 | `ModelNodeDescriptor.id`；原有`D.ModelNodeTags.v1.`＋原ID | 它是现行偏好稳定键，不是未来图中节点实例。`medium`等旧值不升级为全局公共ID；若未来改卡片ID，保留独立旧键或显式兼容映射及迁移测试 |
| 模型身份/权重版本 | TextModelProfiles、ModelCatalog；Audio/Video Models固定JSON中的repository、revision、文件摘要 | 同名模型不等于相同权重/架构/许可证，catalog标题不是身份 |
| 操作 | 文字生成、图像生成/参考图、音频生成/变体/重绘等请求语义；部分已有ExecutionContractDescription | 一个模型可提供多个操作；普通转换/用户选择不必伪装AI模型 |
| 后端实现 | InferenceBackend.descriptor.id/version；AppSessionFactory/CLI显式装配 | 同一操作可以有多个实现；不能按Input类型忽略backendID或静默fallback |
| 执行配方 | ExecutionProfileReference及各模态typed capability；含精度/设备/算法/合法联合条件 | 配方不等于模型，也不等于卡片。例如SA3变体、Wan配方、歌声CPU/MPS路径分别核实 |
| 未来节点实例 | 用户方案尚未决定，尚无持久类型 | 同一模型可出现多实例，复合节点可协调多个实现；不把卡片ID直接当实例ID，不预定最终粒度/图schema |

`ModelNodeCatalog`是人工展示投影。`defaultValue/acceptedValues/detail/dataType`是文案，不能转成执行schema。执行必须用DInference请求验证、实际capability、固定资源与适配器校验。安装完成、软件已有实现、特定环境实测、进入某App、此刻可执行是不同维度；现有`availability`只说明范围。

代表交叉检查：`Packages/UI/Tests/DWorkbenchTests/ModelNodeCatalogCrossContractTests.swift`核对文字登记/typed默认、FLUX固定清单与三图像配方、SA3/Wan固定模型JSON及请求形状；受控篡改目录副本的revision/必填属性/步数被同一比较器拒绝。`scripts/test-workbench.sh`还核对图像安装/后端两份清单字节一致。字符串比较只是防展示漂移，不参与执行。音频专属限制、设备/精度文案、MRT2/SwiftF0/歌声完整目录尚未统一自动投影；不要把代表检查写成全部说明自动同步。

### 目标边界与实际差距

目标依赖：未来节点UI/现有UI/CLI/助手 → **明确输入的应用操作** → DWorkbench输入绑定/项目资产/人工决定/保存来源 → 已装配实现及就绪校验 → **同一个DRuntime资源所有者** → 具体后端加载/条件处理/计算/产物/释放。

当前已经有值型请求、直接后端和运行时；应用入口多仍读取当前页面状态。`WorkbenchSession`是依赖装配容器，不是任意操作注册器；`WorkbenchModel.generateCaptured`的导航保护有价值，但不是页面无关API。本轮`ModelNodePresentation`只管理说明页、旧回调和菜单门禁，不包装成新执行服务。普通程序操作可复用资产/应用语义，不申请不存在的模型租约；不另造调度器。

| 必须保持 | 后续实现的可检验条件 |
| --- | --- |
| 展示不控制计算 | 切页/筛选/折叠不改执行参数、不加载权重；注册不等于安装/加载，无模型也能浏览 |
| 输入显式且保护不丢 | 应用命令接收project/document/asset身份与版本、参数、实现；仍验证授权/租约/过期/原件/保存，不用当前选中页补缺参 |
| 同类实现可扩展 | 同操作同形状新后端通常新增适配/装配/资源/测试，不向ProjectSession追加用途分支或WorkbenchSession逐模型字段；当前部分工厂仍需修改，不假称已实现通用注册 |
| 差异局部、有类型交换 | 架构映射/精度/专属条件/合法组合/资源估计/生命周期归适配；不降成万能提示词或参数袋。latent/embedding需家族、格式、版本兼容，不仅名字/shape相同 |
| 单一重资源所有权 | 排队、取消传播、drain/release沿用运行时；不一节点一常驻模型/进程；人工等待不占重资源。已发布产物不得被release删除 |
| 真相和副作用明确 | 真实执行值用于来源；失败、未完成产物、保存重试有所有者；就绪失败可解释；不自动执行下载来的代码 |
| 新语义可合理扩展 | 新条件/结果/流式/远程可增加窄类型/协议/预览/持久化规则，不承诺任意未来模型只改配置 |

同家族新权重仍需固定资源登记与验证，不自动兼容checkpoint。同操作新架构需要独立适配、运行环境、装配和真实数值/资源/取消验收。新条件需要准确类型/数量/联合验证；新产物允许格式/预览/交换的必要改动。已有操作的新组合原则上修改实例/模板与参数，不新增“某用途后端”。静态编译装配可先行，不承诺热加载、任意第三方脚本、任意ComfyUI或跨设备分布式执行；不因解耦就每模型拆包或微服务。

### 当时源服务接线清单

下表文件均仓库相对路径；PS=`Packages/UI/Sources/DWorkbench/State/ProjectSession.swift`，Store=`Packages/UI/Sources/DWorkbench/Project/ProjectStore.swift`，Backend=`Backends/MLX/Sources/DMLXBackend/`。App统一装配`D/AppSessionFactory.swift::makeSession`；CLI装配`Backends/MLX/Sources/DInferenceCLI/DInferenceCLI.swift`。精确入口以符号定位，行号会变化。

| 能力/请求→输出 | 后端/CLI无UI调用 | 当前应用入口与隐式输入 | 所有权及新UI接线结论 |
| --- | --- | --- | --- |
| 文字TextRequest→textDelta、终态/统计 | `MLXTextBackend.execute`；qwen2-text/1、四档TextModelProfiles；可直接调用 | PS.`rewriteText`/`askTextSources`读取当前text/reference；`loadActiveDocument`建立控制器与保存闭包 | `ProjectTextController`/`ProjectTextSourcesController`候选/过期/撤销/保存可复用；session级textModelLease；TextDraftSession与控制器管取消。应用提交需提取显式文档/版本/选区/模型快照，不能把当前页代理直接接成任意节点 |
| 图像ImageRequest→PNG引用 | `MLXImageBackend.execute`；verified512/scalable/reference Klein配方 | PS.`generate`读取当前doc/prompt/seed/settings/reference/selectedModel，首个await前冻结 | ModelLibrary.acquire的每run ModelUsageLease（受管理模型）或legacy LocationAccess租约；PS.`admit`/`finish`/`removeActive`与Store负责队列记录/保存重试/产物。`adoptAsset`按asset所属job/document执行可直接复用；生成需显式输入边界 |
| 声音AudioRequest→44.1kHz双声道F32 WAV | `MLXAudioBackend.execute`，SA3 sm-music/medium/sm-sfx固定配置，generate/variation/inpaint | PS.`generateAudioCreation(contextID:documentID:)`仍核对当前context/doc并读当前draft/source/model/backend；普通App sm-music | `AudioCreationDraft.makeRequest`与类型/采样帧范围校验可复用；audioModelLease为session访问租约，PS/Store共同持久化；候选编辑/提交需显式草稿快照，不能暗换profile |
| 器乐AudioRequest＋noteSequence→48kHz双声道WAV | `MLXMRT2Backend.execute`；mrt2-small-export-v1 | 同PS音频入口，`AudioCreationDraft.makeRequest`按当前profile选conditionedMusic；仅generate | musicModelLease/统一runtime/PS/Store复用；音符精确数据与近似音响不同。MRT2不支持变体/重绘，不因共用AudioRequest就借SA3回退 |
| 音高PitchAnalysisRequest→pitch JSON | `PitchAnalysisBackend.execute`；SwiftF0 CPU ONNX；原声身份/区间/revision/hash固定 | PS.`analyzePitch`/`cancelPitchAnalysis`/`decidePitchAnalysis`读取当前原声及结果 | Store.`preparePitchInput(documentID:runID:)`、`decidePitchAnalysis(assetID:documentID:accept:)`显式方法可复用；原声→16kHz派生由Store负责；App包内模型。PS动作需显式源/result身份；源已有音符服务不等于AP1纠错UI已接纳 |
| 歌声SingingRequest→44.1kHz单声道WAV | `SingingBackend.execute`及CLI singing；Qixuan CPU＋BigVGAN CPU/MPS明确profile、歌词音素/元音锚/资格确认 | **源App没有歌声装配**：WorkbenchSession/AppSessionFactory无对应入口；Store.enqueue/complete明确拒绝singing | ExecutionControl/SignalMonitor＋Runtime负责取消释放、任务目录/报告。无源App安装租约/候选采用闭环；未来需有限App/数据接线与候选审阅，不能假装已有音频表单即可接 |
| 视频VideoRequest→无声MP4 | `MLXVideoBackend.execute`；Wan2.1 T2V，typed VideoExecutionCapability | PS.`generateVideoCreation(contextID:documentID:)`和候选修改仍依赖当前context/draft/reference/backend | videoModelLease/统一runtime/PS/Store；`VideoCreationDraft.makeRequest`可复用。生成/候选需显式文档/版本；Wan2.2 I2V不在当前源App，R9部件/外盘latent不等于完整生成 |

直接可复用的是**各自现有契约范围**：DInference请求/能力、DRuntime提交/句柄/取消/终态、ModelLibrary有限安装与使用租约、上述Store显式存储方法、文字控制器、音视频草稿校验、媒体预览及配方值类型。新UI须沿相同保护接入，不能跳过应用资产保存层把后端文件当已保存作品。说明目录及其参数字符串只供展示。

### 随UI实施必须提取的最小边界和反例

| 当前入口/缺口 | 最小后续修改，不在本轮实现 | 必须失败或保持的反例 |
| --- | --- | --- |
| PS.generate / WorkbenchModel.generateCaptured读取当前图像页 | 接收显式项目/doc版本、model选择、ImageRequest/引用快照；共用原admit/finish/保存重试 | A排队后切B或A改版：不得把A结果写B；不能在新页面读新参数代替已提交值 |
| PS.rewriteText/askTextSources及loadActiveDocument保存闭包 | 将显式文稿版本/选区/资料/控制器绑定传入应用操作，保留过期/接受/撤销与Store校验 | 组合字符选区正确；原文修改、换项目、迟到候选不能覆盖；保存失败不丢已存在作品 |
| PS.generateAudioCreation与updateAudioCreationDraft | 明确profile、source身份/摘要/帧区间、doc版本；保留两类后端选择及租约 | MRT2变体拒绝；SA3重绘无source/区间拒绝；旧profile回调不抢新模型或改新文档 |
| PS.analyzePitch/decidePitchAnalysis | 显式原声版本/区间/result关联，复用Store派生与采用 | 原声已变/候选来自另一录音拒绝；识别失败仍保全原声 |
| PS.generateVideoCreation/候选修改 | 显式VideoRequest/doc版本/模型与产物提交；继续复用现有生命周期 | 过期context拒绝；不支持I2V不能降为T2V提示；取消后release完成再排队 |
| 歌声CLI→App缺口 | 用户UI方案与首发范围下审阅AP1/CORE历史，补真实装配、schema兼容、资格/来源及保存 | 不能用singing伪装普通audio绕过Store拒绝；不能静默GPU失败转CPU，不能仅CLI通过就启用App |
| 模型准备分散 | 在真实新增支持时统一窄的实现选择/就绪/租约输入，不新造空平台 | 没安装可浏览；卸载不能破坏已租用任务；取消/项目关闭先drain后释放访问；用户原件不覆盖 |

候选采用是人工决定，不能由生成完成自动替代。保存失败时计算结束不等于作品保存，文件归属和重试仍按现有应用服务处理。新UI应显示队列/执行/正在取消/释放/终态与保存失败的区别。未统一的应用API限制工程接线，不阻碍用户设计交互，也不允许承诺“换界面即可发布”。

### 当时结构演练与证据边界

`Tests/DRuntimeTests/BackendExtensionTests.swift`复用一个真实InferenceRuntime及ControlledBackend，明确两个实现ID；测试选择、不支持/不存在/非法/实现专属限制拒绝、排队取消、drain/release和普通失败不fallback。这是已有TextRequest形状的**CPU结构扩展验证**，不是新模型兼容、真实GPU数值、任意图组合或完整应用解耦。执行版本/结果及门闩时限审阅见当前任务；不新建运行时或生产注册平台。

`ModelNodeWiringTests`复用实际WorkbenchView使用的ModelNodePresentation、ProjectSession、fake engine、隔离UserDefaults和真实标签编辑方法，检查说明页不提交、离开恢复、ABA/导航旧回调拒绝、项目不变与损坏保护。原生hosting与真实GUI分别记证据；不能用fake engine结论冒充真实模型。

### 当时UI方案与持续发行责任

待用户决定：节点粒度/操作分组、连接手势与数据查看、暴露哪些内部步骤、候选/批次/快捷键、图保存版本体验及首发节点范围。当前说明页继续只读能力盘点，用户标签例外可编辑；本轮不决定上述体验。

先用户UI方案→必要显式应用接线/节点数据执行→同一整合包真实组合与编辑恢复→模型自助准备/无权重部署/干净Mac首次使用/升级恢复/渠道验收→用户明确发布授权。AP1/CORE/I2V缺口、SwiftF0包内权重及许可unknown、歌声/HUM责任、最终包安全/硬件/外部用户验收见[发布支持表](../MODEL_SUPPORT_AND_RELEASE.zh-CN.md)。没有批量重写后端，没有新增节点执行器，也没有取消首发责任。

## R5.1 登记和执行约束

- `scripts/generate-text-nodes.py` 中的 `RESERVED_BACKEND_IDS` 覆盖可装配的固定引擎和外部视频配置。新增实现先核对它与工厂名，兼容型号复用同一声明。更新 App 的可装配引擎时同步保留集，`test_registered_backends` 用实际描述符和目录核对。测试在 `scripts/test-workbench.sh` 进入 Swift 构建前运行。
- 图像扩展的 `offered` 只能放在对应 `module.json`。停供仍保留历史配置。现有系列保持原有声明位置。`acquisitionDisclosure.access` 使用现有四种枚举，摘要、双语说明和型号精度与各组件的来源分别核对。Dev 系列条款不能代替准确副本的核实。
- 通过安装选择执行时保留 `ModelReference.installationID`，适配器只验证精确目录和修订。任务捕获选中的安装，执行文件可以是其已验证的派生包。旧记录缺身份时，同路径有多条记录须重选，拒绝按顺序猜测。

## R4 从注册到执行

- 文字走 ModelNodes/Text/<id>/node.json、清单及证据、双语资源。生成的 TextModelProfiles 经 WorkflowModelRoutes 选到原操作。ProjectSession 取得租约，WorkflowServices 构造请求，Qwen2 复用主文字后端，有序消息走 AppModelModules 中的适配器。两者均进入 InferenceRuntime。
- 图像走目录 image:revision、ReleaseModelDescriptors、d.image.generate、安装租约、WorkflowImageRecipe 和同一个运行时。Klein 两种精度按索引取各自清单。原主图像兼容旧书签。Dev、音视频和音高保留专用路径。
- 其他图像技术使用现成端口时，在 D 下增加随应用签名的 SignedImageModule 实现，在 AppModelModules.factories 登记类型。accepts 明确核对操作、配方、设备和精度，install 只组装，返回 ModuleInstallation，包含 InferenceBackend、逐修订 WorkflowModelAdapter 和只清未发布产物的 cleanup。先核实际配方。preflight 与 request 共用检查，拒绝不支持的参数、引用或加载方式。执行响应取消，release 归还资源。版本、设备或配方不匹配、重复注册、缺实现时按后端隔离，保留旧记录。不把验证结果指向租约外的另一目录。不得按模型文件中的字符串动态装载代码。
- Dev 基础条款和副本未核实说明沿用既有双语正文。改动两项正文时须复核整句含义及引用范围，再同步生成器 DEV_CLAIM_DIGESTS 中英文与简体中文正文的 UTF-8 SHA-256。
- 编写 ModelNodes/Image/<id>/module.json，字段见 scripts/generate-text-nodes.py 的 image_modules 和 test_compiled_image_module_is_local_separate_and_pinned。操作 d.image.generate 版本 1，filesSHA256 是 files 数组按 json.dumps(sort_keys=True, separators=(',', ':')) 编码的 SHA-256。目录 provenance 指向该声明，不设 Klein 的 imageProfile。补全来源、设备、双语说明和真实文件。此接口只接受本地文件。
- python3 scripts/generate-text-nodes.py --write 后审核差异。向 ModelNodes/Text/published-recipes.json 追加 release，登记 source、catalogSHA256 和 added。文字使用 registration_digest(entry,按声明 id 索引的字典)，独立模块还按 check_publications 固定不可变配方。不改写历史行。复跑不带 --write 的检查并在独立包实测，演练配置不得并入产品。撤供只改 offered。

### R4 回退需保留已发布定义

已有安装的兼容回退必须保留原目录 ID、修订、配方、操作与历史解码材料。把需下线的节点声明中 `offered` 置为 false，重建索引；不得把新定义从目录连根删除。用同标识隔离容器核对旧项目、原图、导出、下载、模板、选模及重开。允许再次提供时要恢复同一身份；换权重另增 ID。

老二进制没有未来声明。在 [R4 冷开对照](investigations/D-1.0-NONVISUAL-R4/README.md#同标识逐版升级撤供及回退) 中旧版校验拒绝新记录。保留未知输入，禁止删索引或改写书签。回到旧二进制只能在匹配的升级前隔离副本上做，不能覆盖升级后的数据。若另做跨版本只读救援，必须让未知记录完全不能提交、修改或删除，且不影响恢复原版本。

## R5 编译式文字模块 v1

应用目标与 SwiftPM 目标的默认隔离可能不同。在 D 目标声明 `InferenceBackend.execute` 及测试转发器时显式使用 `emit: @escaping @concurrent @Sendable (InferenceOutput) async throws -> Void`。应实编应用目标，避免只在 SwiftPM 替身宿主里验证遵循性。

开发者负责新实现和证据。只有签名包内显式登记的实现可以执行。模型目录、项目和下载资料不得携带可执行扩展。产品目录与隔离演练目录分开。

| 家族 | 谁解释输入和能力 | 接入边界 |
|---|---|---|
| 旧 Qwen2.5 | TextModelProfiles、原文字后端 | 单问和文稿改写，原有冻结参数 |
| Qwen3.5、3.8 | 声明指定的 VLM 适配、模板及响应解析器 | 多轮、视觉、工具及思考限声明和真实能力。历史模板不迁移 |
| 已签名图像适配 | SignedImageModule 和 WorkflowImageRecipe | 同一生成操作仍须分别拒绝不支持的参考图、设备和加载方式 |
| 独立文字 v1 | CompiledTextRegistration、SignedTextModule 和自己的 InferenceBackend | 单次文字、工作流结构化解析。可单独声明纯文字多轮、改写、分层。没有自定义模板、种子、媒体、工具或思考通道 |
| 其他已有音视频和分析 | 既有专用端口、配方和引擎 | 新端口类型、新产物或新资源语义仍需扩展公共契约 |

### 从空白到可运行

1. 先固定上游、实现版本、设备、精度、测试输入、权重文件长度及 SHA-256。放入 `ModelNodes/TextModules/<id>/module.json`，将一条记录追加到 `Packages/UI/Sources/DWorkbench/Models/Resources/release-model-catalog.json`，按 [完整最小样例](../../scripts/tests/test_registered_text.py) 的 `add_text_module` 提供取得说明和双语键。填入该模型的真实依据。仅本地取得的来源用 `local-only/`，不得提供虚构的下载。示意声明如下，两个占位值必须由实物替换。

```json
{
  "contractVersion": 1, "identity": "text:<revision>", "filesSHA256": "<digest>",
  "backendID": "org.example.story", "version": "1.0", "operation": "d.model.story",
  "device": "CPU", "precision": "F32", "offered": true,
  "maximumPromptTokens": 96, "maximumOutputTokens": 32, "contextTokens": 128,
  "defaultInput": 64, "defaultOutput": 16, "temperature": 0.5, "topP": 1.0,
  "orderedMessages": false, "rewrite": false, "layered": false
}
```

2. 同一操作的字段、默认值、范围和能力必须一致。同一引擎只允许一个实现版本。不同权重分别绑定实际修订。先运行 `python3.12 -B scripts/generate-text-nodes.py --write`。新增目录时，生成后摘要未批准的非零退出是预期停点。人工逐项核查差异、来源、文件和说明。按 `test_real_cli_review_and_pins` 把本次 `module_registration_digest(entry, spec)` 及目录摘要追加到 `ModelNodes/Text/published-recipes.json` 的 releases，更新同名目录的 .sha256，再运行 `--review`。不得修改旧登记。生成物应只增加自己的资料，不能进入 Qwen 工厂表。
3. 在 D 目标的专属 Swift 文件中实现 [SignedTextModule](../../D/AppModelModules.swift)。在 `AppModelModules.textFactories` 追加该类型的 `.self`。实现 `accepts` 逐一核对设备、版本、精度及能力。`install` 返回一个空闲的 ModuleInstallation。其后端 descriptor 使用声明的 id、version 和唯一能力 `.textGeneration`。对收到的每项 spec 提供一个适配器，返回准确授权目录，并对包结构、修订和所需文件做独立校验。

```swift
WorkflowModelAdapter(kind: .text, modelRevision: spec.revision,
    operationID: spec.operation, title: spec.title, backendID: spec.backendID,
    textCapability: spec.capability, validateModel: { url in
        try await MyModel.verify(url, spec: spec)
    })
```

4. 实现 [InferenceBackend](../../Sources/DInference/InferenceBackend.swift)。`estimate` 不加载权重，依据修订、`spec.capability.validate`、上下文与真实工作区给出峰值。实际分词后再次验证长度，不截断。温度 0 时贪心，非零时实现真实采样与 topP，拒绝非法值。声明分层还须实现 InferenceExecutionPlanning 的同精度方案。不得在适配器里另起调度器或自行导出。按真实次序 await emit，保留已生成部分并准确区分结束、长度、取消和失败。错误经现有 InferenceFailure 报出。逐段检查取消，退出前等待实际计算停止，`release` 幂等释放，包括加载中断情形。运行服务按租约、工作流快照和项目目标统一保存。
5. 正反两路测试包括真实分词、准确推理、上下界、错型号、坏文件、错误设备或能力、缺工厂、取消与重提、保存重开与导出。先做 Python 登记与 Swift 组件，再做普通签名隔离包。不得在 Quick、Chat、ProjectSession、工作流和 UI 追加按新型号分支。新操作超出现有 v1 能力时先改契约再独立接入。撤供保留旧定义和材料，仅设 `offered=false`、重新生成并复核。取出旧作在受保护副本上验证。

#### 接入时核对工作流显示和兼容性

- 模块操作与现有操作不得重名，包括非模型节点。新操作的标题、详情、8 个参数、2 个输入、2 个输出需在两份正式语言包补齐 `workflow.operation.<operation>.*`，沿用 WorkflowLocalizationTests 的动态清单。如须提供适合该模型的任务示例，为创建时本地化的字段提供 `workflow.operation.<operation>.default.task`。另核对资料声明的内存、取得说明等键，不改旧语种原值。
- 结构化输出沿用 `WorkflowModelRoutes.isLanguage`。用 `WorkflowDataFormsTests` 检查已连接字段，`ReleaseModelContractTests` 按真实声明格式核对获取文件与目录。新模块提供真实的停止、释放、后继执行对照，另测撤供后跳过工厂和保留历史。
- 新建改写节点首次指定模块时采用该模块的合法默认参数。已有草稿、导入和重放保留记录值，超界要拒绝。只支持单轮的模块不得进入多轮，支持有序文字消息的模块只传选定的回答。v1 不声明指定种子，重新生成不可注入未声明参数。
