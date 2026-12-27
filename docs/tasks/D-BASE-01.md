# D-BASE-01 · 服务与模块边界

2026-12-28，`codex/arch-20261228` 从 [D-RC-03](D-RC-03.md) 最终交付 `5241d0ddfbedea8f18279c9c5862eae7b6f2af0b` 分出。隔离证据在 `AgentTrials/D-REL-01/run-20261228-base/`。保留原分支、桌面回退包及用户容器。

## B1 · 识别依据与测试去向

`scripts/check-architecture.py` 用公开类型与跨文件夹引用交集计算双向对。服务层 22 对，UI 13 对。产品及对应测试内有 27 个 Swift 文件超过 1,500 行，逐文件比较。另按公开成员名扫描，去掉公开声明后仅出现在测试的有 75 处。同名引用会漏计，不能据此直接删代码。此数字覆盖多个模块，口径与仅查 ProjectSession 的历史估算不同。基线见 `evidence/{details-before,baseline-before.json}`。反例覆盖两层循环、新大文件、已有大文件增长与测试专用成员。

### 独立文稿封套

未找到产品、工作流或项目导入读取独立草稿封套的入口。旧项目实际使用 TextDraftDocument 和项目清单。保留正文、生成设置、修订与 Unicode 持久化，检查有无设置、未知配置往返、显式 null 拒绝、正文长度和错误记录兼容。移除已无消费者的封套与三条专用错误，项目版本校验不变。

- `archiveRejectsUnknownBooleanAndMalformedSchemaVersions` 仅测该独立封套的版本、布尔与无效 JSON。
- `archiveRejectsNonIntegerNumericVersionTokens` 和 `fractionalAndExponentVersionsAreNotIntegerTokens` 仅测该封套的版本数字词法。
- 旧 8 MiB 独立封套大小断言及 schema 2 专用字段约束随格式移除，正文和未知配置测试转到项目实际使用的 Codable 数据。原磁盘往返保留。

`evidence/archive.log` 新树实际编译后 3 组 13 项通过。语言引用与架构检查通过。

### 旧资料问答

旧独立资料页已无产品入口，移除 ProjectTextSourcesController、页面开关和会话装配。保留项目的 notebook、来源、引用、校验、文稿写入及聊天附件。以下为退役的 TextSourcesFlowTests，均依赖旧按钮或旧引擎会话。

| 测试 | 处置 |
|---|---|
| relocatingAnOpenProjectRetainsSourcesAndUsesReplacementRuntime | 旧控制器不再重绑，项目移动后读回落在 TextSourcesStoreTests |
| lateCancellationReturnCannotWaitForNextOperation | 仅旧询问次序，现行任务取消检查不变 |
| fullCompletedRecordSurvivesArchiveOverflowAndCanBeSavedAfterRemovingCurrentSource | 仅旧回答待写队列，保留 Context 与 LeadContract 预算校验 |
| productionImportAskAcceptUndoRejectAndColdReopen | 旧按钮退役，存储测试新增撤销及拒绝记录冷开 |
| inputChangedDuringGenerationKeepsNewQuestionAndMakesOldAnswerStale | 仅旧问题编辑器和询问控制器 |
| cancellationWaitsForOutcomeAndFailedModelCannotPublish | 仅旧控制器内生成及发布 |
| saveFailurePreservesAnswerAndAtomicAcceptFailurePreservesBody | 旧控制器移除，存储测试增加失效替换不得覆盖正文及资料的内存、磁盘断言 |
| targetChangedWhileDecisionIsSavingCannotBeOverwrittenOnReturn | 旧资料页专有决定回调 |
| disabledFeatureLeavesExistingTextHostUntouched | 随旧开关移除 |

使用真实的 NativeTextEditor 与 TextSourcesArchive 校验保留四项输入、标记文本、撤销和切换测试。首次用启动服务提至前台返回 -600，直接从脚本生成的宿主运行，前台自检及 4 项通过。6 组存储与文本 43 项通过。见 `evidence/{composition,sources,sources-i18n}.log`。公开成员指标 75 → 72。

### 旧音视频表单

移除独立表单的登记、编辑、生成、当前候选决定及其专属写队列。保留历史项目音视频草稿和使用它们的模型构造、清单校验、继续到 Quick、工作流预览及资源授权。现行视频继续操作在挂起前后核对当前项目文档内的草稿。编译发现音频播放归属另有文档 ID，已独立保留。音频预览测试把第三个所有者切换到工作流，视频测试用软件编码的 5 帧 MP4，经项目发布、关闭、重开、两次预览、失效回调、关闭检查身份和字节。

| 原测试 | 退役或承接 |
|---|---|
| explicitAudioLoadingChoiceReachesRequestAndSavedProject | 表单封装已删，AudioCreationStoreTests 继续校验自动策略、显式策略与恢复 |
| deployedDurationRejectsBeforeCreatingAJobAndPreservesInput | 原页面提交前的时长检查退役，AudioCapabilityContractTests 仍测运行限制 |
| repeatedFieldCommitDoesNotInvalidateImportRevision | 旧表单提交和导入回调 |
| actualEditsABAAndCanonicalUnicodeStillInvalidateCapturedRevision | 旧表单专有版本令牌，保留存储 Unicode 校验 |
| generatedCandidateNeedsExplicitAdoptionAndDecisionsSurviveReopen | AudioCreationStoreTests 保留非自动采用、拒绝、撤回与重开 |
| cancellationAndBackendErrorKeepAdoptedAudioAndReachReleasedTerminalState | 原宿主退役，增加已采用字节和决定跨取消、失败的存储断言，实际任务排空由 Quick 覆盖 |
| referenceVariationAndInpaintKeepOriginalAndPersistExactFrameInput | 存储测试用同样的 882 帧，分别冻结变奏和第 100 至 400 帧的局部重绘，冷开核对请求及原件 |
| oldDocumentInputCannotOverwriteNewDocumentAndSaveFailurePreservesBothVersions | 旧表单回调退役，旧修订冲突、外部写入由 AudioCreationStoreTests 保留 |
| immutableGenerationSurvivesEditingAndDocumentChange | 旧视频表单退役，VideoProjectStoreTests 保留提交时草稿、异步结果校验，现行预览新增所有权回归 |
| closingWaitsForCancelledPreviewToActuallyDrain | 仅旧预览检查任务，当前工作流按请求身份校验 |
| cancellationWhileAdmissionDrainsPreviewStaysCancelled | 仅旧视频表单等旧预览检查任务 |
| invalidBudgetCancellationAndFailurePreserveDraft | 旧入口移除，保留 VideoCreationDraftTests、VideoProjectStoreTests 和 Quick 失败与取消保护 |
| saveFailureDoesNotSubmitOrReplaceExternallyChangedManifest | 旧表单提交移除，保留 Quick 的准入保存失败和存储冲突测试 |

`evidence/av.log` 和 `av2.log` 记录编译定位到的播放归属和退役断言引用。`av3.log` 7 组 158 项通过，`av-lang.log` 无新增。测试专用成员 72 → 67。

### 文稿

文稿正文、选区快照、改写请求与撤销仍由 ProjectTextController、TextDraftSession 持有。工作流继续用同一份改写及来源记录。删掉 ProjectSession 上旧页面的选择、配置、保存、改写、采用和取消转接，测试直接驱动实际控制器，写冲突同时要求抛错、内存保留输入且原文件字节不变。保留历史模型书签、租约及恢复路径。没有删除文稿用例。

7 组 90 项通过，见 `evidence/text.log`。原生集成测试 M0 的调用处使用当前调试模块与已有 App 测试依赖完成类型检查，未在本步跑真实生成。语言检查通过。测试专用成员 67 → 64。

复核补充：ProjectStore 校验原清单时直接使用音频草稿的字节判等，覆盖手写六字段遗漏的嵌套音符。旧视频字段判等也由存储使用，保留。移除无调用的旧表单时长预检，当前 WorkflowServices 的时长检查不变。4 组 55 项通过，新增外部写入等价 Unicode 音符拒绝覆盖反例后音频存储 10 项通过（`b1-review.log`、`b1-note.log`）。

独立复核后补强两处迁移断言。模式切换直接检查原图文档类型及草稿，改写对照先确认模型登记结果。`b1-subject.log` 两组两项通过，M0 集成调用类型检查通过。

## B2 · 方向与职责

- DCore 是独立底层目标，DIssue 保留原 Codable 字段、身份和原始诊断。具体服务的错误映射留在 DWorkbench，UI 仍负责语言投影。无旧类型别名。
- DDocuments 只依赖基础层与推理契约。保存资产引用、候选、连线、回执、标量、快照指针、音视频及图像元数据、音高状态和生成配方。视频与请求匹配仍由服务层负责。
- DMedia 依赖上两者及推理契约，负责图片识别、缩放、格式、参考图、视频帧、PNG 配方及音高解释与输出。服务层仍负责原件授权、临时文件归属、任务与存储。DWorkbench 公开原有值类型的唯一声明来源，消费者沿用原导入入口。
- 扩展静态检查与保存中断工具的链接范围。双向引用对服务层 22 → 18，UI 13 → 13，逐文件上限无增长。源码、测试和检查器中旧错误类型引用清零。新模块完成实际编译，处理了与系统音频类型同名和测试内部访问的问题。15 组 136 项通过（`evidence/b2m5.log`），8 个检查器测试通过。

### 文件与摘要

DCore 统一 SHA-256 字节值和小写十六进制表示。流式读仍由调用方按原来的身份、块大小、取消和预算校验，Git 文件校验的算法保持不变。D、应用服务、UI 和 MLX 产品 Swift 中传给 Darwin 的描述符写入及原子提交调用由 32 处收拢到 2 处。默认独占发布，仅原本明确核过的状态替换使用覆盖模式。保留各业务的临时文件归属、同步失败后的已发布状态、诊断及恢复。拒绝多段路径、空名及内嵌 NUL。

13 组 177 项通过，含字节校验、分块取消、已有目标拒绝覆盖、非法文件名、备份、图片处理和清单恢复（`evidence/b2io2.log`）。修复模块迁移后一个仍指旧目录的证据链接并更新断言。服务/UI 双向对仍为 18/13。

独立复核提示既有模型库状态发布风险。在 `4009769b` 的隔离夹具中，提交前替换临时名称会覆盖状态，提交后重用名称会丢失另一个文件。两例均失败（`io-negative.log`）。改用与项目发布共用的文件描述符及名称配对检查，核设备、inode、普通文件和单链接。只在未发布且仍能证明归属时清理。修后两例及关联回归 7 组 135 项通过（`io-protected.log`）。测试针对确定的回调时机，未声称消除外部并发写入的一切竞态。

## B3 · 设计模块

DDesign 只依赖 DCore。设计常量、通用控件、菜单、滚动、子面板、外观与语言加载由 DDesign 提供。原语言及着色器路径沿用，SwiftPM 资源归设计模块，产品界面仍从 UI 接入。业务错误由上层投影，画布动作和帮助条件仍由业务页判断。语言检查及归档偏好检查覆盖新位置，旧归档仍按其提交中的目录检查。

单独编译 DDesign、UI 和测试成功。首次前台复验发现子面板直接接到项目保存错误时漏掉编号，另有两例调用时缺少测试媒体。通过 DCore 错误协议保留原编号和参数，按测试入口制备合成媒体。复验原 15 组 277 项全部通过（`design-gui.log`、`design-gui2.log`），未改等待或断言。界面双向引用 13→11，服务仍 18，测试专用公开成员仍 64。最终签名包实图对照另记。

非实施者复核发现两个包外调用点。子面板访问在单独编译旧 DTests 源时确实失败，面板采集工具还引用了已不再私有的观察器。改为直接测试导入 DDesign 并校验参与链接的模块。用当前 SwiftPM 调试模块完成 DTests/TipStoreKitTests.swift 类型检查、截图宿主生成和真实链接（`tests/bridges-before1`、`tests/bridges-case3`）。本项不代表重新跑过 StoreKit。

## B4 · 切换项目时的状态归属

| 状态 | 持有者 | 切换时的行为 |
|---|---|---|
| 最近项目、上次打开结果 | ProjectRecents | 只保留有意跨项目的授权与实例配对。异步匹配后复核当前租约，内部与临时工作区不登记 |
| 文字编辑器、改写记录和写入归属 | ProjectTextBinding 与 ProjectTextController | 先等文稿保存。切换文稿或关闭后令旧回调失效，不能改写新项目 |
| 图像草稿、延迟保存、已受理写入、失败标记 | ProjectImageDraft | 取消延迟，已受理写入仍按序完成。关闭成功后清空，失败时保留 |
| 聊天录音、节点录音、采集句柄及目标 | ProjectRecordings 与 ProjectAudioController | 导航先完成录音保存，不自动转写。只释放所捕获的身份，关闭完成后解除引用 |
| 对话、快速记录、节点运行 | 各自控制器 | ProjectSession 封闭新提交，等待保存或真实取消及释放，失败恢复操作。最后解除控制器和访问租约 |
| 项目加载、媒体预览、安装使用、目标目录、任务与保存协调 | ProjectSession | 各入口协调当前项目与服务，关闭后释放访问、观察者及当前状态。型号解析仍在原位置，等统一声明接入 |

原有图像提示词和种子在关闭成功后仍留在内存，新增隔离反例确实失败（`switch-prior.log`）。修后按图像项目、文字项目、第二个文字项目切换，确认迟到保存失败、新文稿不变、重开原文逐字一致、最近项目三项身份有序。两组进程合计 115 项通过（`session2.log`）。ProjectSession 4,062→3,888 行，服务/UI 双向对 18/11，测试专用 64。

## B5 · 现行入口与归档

归档前共 243 份 Markdown，含原历史目录 7 份及本记录。移入历史目录 211 份 Markdown 和 287 份配套材料，后者与提交前逐字节一致。重算 489 个相对路径，原已退役的分发材料改链到原提交。原始脚本、补丁和证据清单保留原文，复算时按原提交定位。现行 Markdown 共 25 份。

| 位置 | 用途 |
|---|---|
| 根目录 CURRENT_ACTIONS、REPOSITORY_MAP | 当前工作与接手点、代码入口 |
| PRODUCT_PRINCIPLES、PRODUCT_GOALS、EXECUTION_DEVICE_POLICY | 产品决定、目标、设备准入 |
| MULTI_AGENT_WORKFLOW、TASK_SPEC_TEMPLATE、TESTING_POLICY、STORAGE_RULES | 协作、任务、测试、存储与打包规则 |
| FAILURE_AND_PERMISSION_AUDIT、MODEL_SUPPORT_AND_RELEASE、RELEASE_MODEL_MATRIX | 已知风险与权限、支持边界、实测范围 |
| investigations/README | 既有调查的入口 |
| tasks/D-VIDEO-MODELS-01、D-RELEASE-FREEZE-01 | 生产描述符指向的两处原始证据 |
| tasks/D-RC-03、D-BASE-01 | 回退与本轮验收 |
| release/archive、crypto、product-name、sensitive-content、tips | 构建、加密依据、产品名约束、敏感内容、打赏 |
| release/商店文字、支持页面、隐私说明 | 保留的发行草案，未提交商店 |
| images/ | README 实际引用的 18 张图 |

[历史索引](../history/README.md) 默认不读。历史路径变更清单和链接记录在本地 `evidence/moves.json`。

### 复核补验 · 打开期间移动文字测试项目

B4 初版误把旧存储弱引用绑定到了编辑器，项目重新定位后保存失败。独立复核指出风险，在 `d4abd2c5` 用新建隔离项目复现，未存稿不能写入新位置、续编报所属项目已关闭（`switch-relocate-prior.log`）。现在写入前通过尚有效的编辑器取得当前已验证存储，写入后核对绑定与存储身份。原编辑器、未存稿、移动后续编、未重建原路径、重开正确文档与另一个项目的迟到写拒绝均已实测。关联 116 项通过（`session3.log`）。

## B5 后的同线验收

| 扫描项 | 5241d0dd | 4f0d429d |
|---|---:|---:|
| DWorkbench Swift 行 | 69,510 | 65,693 |
| UI Swift 行 | 61,132 | 52,696 |
| DCore / DDocuments / DMedia / DDesign 行 | — | 90 / 440 / 2,441 / 8,751 |
| 服务文件夹 / 双向对 | 13 / 22 | 14 / 18 |
| UI 文件夹 / 双向对 | 8 / 13 | 9 / 11 |
| 长于 1,500 行的 Swift 文件 | 27 | 27 |
| 仅在测试命中公开成员 | 75 | 64 |
| ProjectSession 行 | 4,752 | 3,888 |
| 该文件直接公开成员 / 未匹配其他产品文件 | 260 / 87 | 211 / 46 |
| 现行 Markdown（含本记录，不含历史目录） | 236 | 25 |

按相同脚本重算。文件夹计入根目录的模块导出文件。公开成员按四格缩进的公开函数、变量与常量统计，未命中同名跨文件引用不能证明无调用，口径与早期估算不同。见 `evidence/{sizes.json,session-api.json,pairs-orig,pairs-base}`。底层四目标各自编译，DDesign 只依赖 DCore。服务和视图内部仍有双向引用。Session 仍需协调运行、模型选择和项目状态，保留仍被工作流使用的编辑与分析，未拆全部领域服务。

- 产品 `4f0d429dd98bece9d6e4fe19ca4a70186adec96b`，`scripts/test-workbench.sh` 2,840 项，2,801 通过、0 失败、39 跳过（`evidence/base-full.log`）。跳过清单保留，未运行完整 XCUITest、真实权重、商店分发。
- 隔离签名 Release `2026.12.28-0108`，`first-test.D.preview.baseqav4f0d429d`。相对证据根 `candidates/qa/4f0d429dd98bece9d6e4fe19ca4a70186adec96b/` 下 D.app、D.xcarchive、符号及 prelaunch.json。主程序 `82ed475ebc1d7bb4ce8d5d084d20db67e7f875d4cb5ae57b82093d52e78776a2`，资源 `688b5356f95225ab0e7484e7d1dde16dc0d8d506757c27a676807c13bfcb8060`。深签、沙盒、七套引擎、无随包权重、语言资源一致。仅供验收。
- `evidence/request-comparison.json` 将两组种子、20 种配置的 40 组类型化请求与 RC03 对照。核对路径和媒体内容后消除临时文件名与请求 UUID 差异，40 组一致。36 组到提交边界，另有撤供音频草案和音高夹具。仍需逐引擎核对最终计算输入。
- 用 RC03 QA 与本轮 QA 打开两个不同时期的旧测试项目副本。各做工作流、菜单、⌘,、外观、语言、图像、视频、音频、聊天、模型库、⌘S、⌘Q、冷开。旧作品项目自动恢复，在两包锁定各自对应副本。两个原测试项目 3 + 535 个文件摘要未变。原始图、可访问性树、像素差异和启动记录见 `review/`、`tests/native.jsonl`。
- 11 组 2560×1600 原图中，图像、音频、聊天、模型库、菜单、旧工作流及重开共 7 组逐像素相同。视频 4 像素最大差 1。工作流首拍有悬停帮助状态差异，固定指针复拍仅 11 像素最大差 2。外观等稳定后与语言页一致，仅 1,267 像素差异，通道差大于 8 的 1,116 像素均在新版构建号处（491,161，91×21）。辅助树另有草稿 UUID 和菜单自动生成的源码行号变化。两次对照均正常退出。验收限这些场景，未据此认定所有页面像素完全一致。检查 1,296 个本地文档引用无缺失。
