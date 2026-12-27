# D-UI-GLASS-01：按设计稿实装玻璃界面（阶段 3）

规格草案 r1.9（2026-12-01，阶段 3 版式与视觉；r1.1 为开工确认后的修订，修订处标注“r1.1”）。由产品负责人与设计方提供；Lead 冻结前可修订，冻结后变更由 Lead 明确修订。稳定规则见[协作规程](../../MULTI_AGENT_WORKFLOW.zh-CN.md)，产品原则见[产品原则](../../PRODUCT_PRINCIPLES.zh-CN.md)。

**设计稿**：`docs/design/D-UI-GLASS-01/`（规格文字 01–10、参考图 `reference/`、设计变量 `tokens/`）。本任务的验收标准是“与设计稿一致”，不是“看起来差不多”：做法见下文“验收”。

## 规格

### 身份与基线

- task_id：D-UI-GLASS-01；spec_revision：r1.9。
- 编写依据：`main` `5303749`（D-UI-I18N-PRINCIPLES-01 阶段 1 验收之后）。设计稿中提到的文件、类型、方法、语言包 key、`accessibilityIdentifier` 都以这个版本为准。
- source_base：**开工时的最新 `main`**（交付本任务包时其他修补仍在进行，实际基线会比 `5303749` 新）。开工前先做下面的“基线核对”。
- 依赖：阶段 1 的语言包机制与 `scripts/check-ui-consistency.py` 护栏。

### 基线核对（开工前，只读）

设计稿里的代码位置只用来导航；**设计以功能为准，不以文件名为准**。开工前用 `git diff 5303749..HEAD --stat -- Packages/UI` 看界面代码在此期间的变化，然后逐项核对：

1. 下列文件与符号是否仍存在、职责是否不变：`DualWorkbenchView.swift`（顶部导航、`modeSwitcher`）、`WorkbenchCategoryPicker.swift`（含拖放切换）、`WorkbenchWindowTitlebar.swift`、`WorkbenchSidebar.swift`（`WorkbenchSidebar` / `WorkbenchSidebarMaterial` / `WorkbenchSidebarPlate` / `WorkbenchSidebarLayout`）、`WorkbenchFloatingLayout.swift`（`WorkbenchShellLayout`、`canvasTools`、`runPanelHeight`）、`WorkbenchAppearance.swift`（`workbenchPanel`、`WorkbenchSurfaceMetrics`、`WorkbenchPalette`）、`WorkbenchLocalBackground.swift`（`WorkbenchCanvasModifier`）、`WorkbenchMenu.swift` / `WorkbenchPopup.swift`、`QuickGenerationView.swift`（`parameterPanel`、生成栏）、`QuickAudioViews.swift`（`QuickAudioPlayer`）、`ChatWorkbenchView.swift`（`attachmentButtons`、左栏与右栏各页）、`ChatMessageTools.swift`（`primaryIDs`）、`WorkflowCanvasView.swift`（`toolbar(width:)`、`preparationActions`、`resourceActions`、`captureControls`）、`WorkflowGraphSurface.swift`、`WorkflowAssetContainerView.swift`。
2. `08-功能对照表.md` 的功能是否有新增、删除或改名（此期间修补可能加了按钮、菜单项或状态）。
3. `10-文案.md` 第 2 节列出的语言包 key、`09-测量表.md` 提到的现有 `accessibilityIdentifier` 是否仍存在。
4. `CURRENT_ACTIONS.zh-CN.md` 中 I012 的最新状态。

核对结果写进本文件末尾的记录：逐项写“不变 / 已移动到… / 已改名为… / 已删除 / 新增功能…”。处理规则：

- 只是移动或改名：按新位置实现，设计不变，无需等待。
- 功能有新增：新功能也必须在界面上有位置——按设计稿同类控件的规则给出建议位置，**报告用户确认后**再做；不确认前不阻塞其他工作包。
- 功能被删除或行为改变，导致设计稿某处失去对应：报告，等确认。

### 目标（用户可观察）

1. 所有界面元素浮在用户设定的画布背景上：窗口条上的三组元素（红绿灯、工作台导航胶囊、全局胶囊）、左右栏、作品工具条、输入框、运行条、画布工具都是独立的玻璃。
2. 红绿灯不再压在左栏上；侧栏收起后缩成栏角上的一滴 36 的玻璃，点开时这滴玻璃弹性地长成整片侧栏，收起时原路收回。
3. 工作台导航是一枚胶囊：前面两个图标切换快速生成 / 节点工作流；后面一段在快速生成时是四种类型，在节点工作流时是当前工作流（含保存状态）。
4. 形状统一：连续曲率圆角、长条控件用胶囊、嵌套圆角同心；小按钮是图标 + 悬停说明。
5. 功能与界面一一对应：代码里用户能用到的每个功能在界面上都有位置（`08-功能对照表.md`），界面上的每个控件都对应现有代码。

### 非目标

- **不新增、不删除任何功能**，不改后端、模型、节点、operationID、保存格式、状态结构。设计稿里任何代码没有的东西（例如音频波形）不做，按规格写明的替代方案实现。
- 不改文案（阶段 2）：沿用现有语言包文字；只新增 `10-文案.md` 第 3 节列出的 8 个 key。
- 不改节点卡片宽度、端口顺序、画布交互；不改对话区滚动、焦点、高度计算机制（I012 相关）。
- 不重做“创作与资料”等弹窗的内部布局，只换外框与部件样式。
- 不自绘系统已有的东西：悬停提示用 `.help()`，红绿灯用系统按钮，开关 / 滑块 / 颜色井用系统控件，系统警告框不改。

### 用户确认的设计要求

- 左 = 接下来要用的（设置、材料、节点库）；右 = 已经有的（结果、历史、对话、资产）；中 = 作品。两套工作台都保留这个布局。
- 每个功能都是一块浮在背景上的玻璃；层级清楚，干净但功能完整。
- 用户必须能一步确定所用模型的用途、参数量、精度、是否蒸馏（功能与模型块 + 详细信息）。
- 英文随 1.0 发布；所有界面文字走语言包。

## 工作包划分与顺序

| WP | 内容 | 规格 | 主要文件 |
|---|---|---|---|
| WP0 | 基线截图：现状 1280 × 800，中英 × 深浅，四种快速生成 + 节点工作流 + 设置 | — | — |
| WP1 | 设计变量与公共部件：间距 / 圆角 / 高度 / 叠加层常量；图标按钮 28/24/32、胶囊组、标签页轨道、内容块与行、数值框、步进器、弹出按钮、分段、菜单样式 | 01、02 §5、07 §1 | `WorkbenchAppearance.swift`、`WorkbenchMenu.swift`、`WorkbenchPopup.swift`、新建 tokens 文件 |
| WP2 | 窗口条：红绿灯位置、导航胶囊（含工作流位全部状态）、全局胶囊、检查中转圈；去掉旧的模式切换、类型选择、画布顶部工具条 | 02 §1–2、06 §1、§6 | `DualWorkbenchView.swift`、`WorkbenchWindowTitlebar.swift`、`WorkbenchCategoryPicker.swift`、`WorkflowCanvasView.swift` |
| WP3 | 左右栏与侧栏一滴：尺寸、标题行、开关、两段错开的变形、适配规则 | 02 §3–4 | `WorkbenchSidebar.swift`、`WorkbenchFloatingLayout.swift` |
| **停点 A** | **交用户确认**：WP2–WP3 完成后，提交截图（中英、深浅、展开 / 收起）与一段侧栏开合录屏，用户确认后再继续 | | |
| WP4 | 快速生成 · 图像与视频 | 03 | `QuickGenerationView.swift`、`QuickMediaViewport.swift`、`QuickInputImport.swift`、`WorkbenchModelCard.swift` |
| WP5 | 快速生成 · 音频 | 04 | `QuickAudioViews.swift`、`QuickGenerationView.swift` |
| WP6 | 快速生成 · 文字（对话与单次生成） | 05 | `Views/Chat/*` |
| **停点 B** | 快速生成图像、视频、音频、对话与单次生成，中英 × 深浅并排实图、C/D/E 期望和实测、输入框长高与材料拖动排序录像；通过后继续 WP7–WP9 | 03–05、09 | `review.html` |
| WP7 | 节点工作流 | 06 | `Views/Workflow/*`、`WorkbenchFloatingLayout.swift` |
| WP8 | 菜单、弹窗、设置 | 07 | `WorkbenchSettingsView.swift`、`ModelLibraryView.swift`、`SharedLibraryBrowser.swift`、`ProjectDocumentsView.swift` 等弹窗 |
| WP9 | 验收：测量测试、截图矩阵、一对一清单、护栏 | 09、08、10 | `DUITests/`、`docs/` |

共享文件（`DualWorkbenchView.swift`、`WorkbenchAppearance.swift`、`WorkbenchFloatingLayout.swift`、语言包）同一时间只由一个 Worker 修改；建议 WP1–WP3 串行，WP4–WP8 在 WP1 合入后可按文件并行。

### 允许路径

- `Packages/UI/Sources/UI/**`（视图与 UI 内部状态）、`Packages/UI/Sources/UI/Resources/Localization/{zh-Hans,en}.json`（只新增 10 §3 的 key）、`DUITests/**`、`Tests` 下的 UI 测试、`docs/tasks/D-UI-GLASS-01.md`、`docs/CURRENT_ACTIONS.zh-CN.md`。
- r1.7 单独批准的 Vendor 源码路径位于 `Vendor/SwiftStreamingMarkdown/Sources/MarkdownText/`：`Models/CodeBlockConfig.swift`、`Models/MarkdownRenderConfig.swift`、`UI/CodeBlockView.swift`、`UI/TableView.swift`。外观接线限于现有 `ChatMarkdownView`；来源与重放方法随 Vendor 原登记更新。
- 禁区：`Packages/UI/Sources/DWorkbench/**` 的业务逻辑（只读；如必须加只读属性供界面读取，先报告 Lead）、推理 / 模型 / 后端包、保存格式、`docs/design/D-UI-GLASS-01/**`（设计稿由 Lead 从交接包原样放入仓库，之后只读；发现问题记录到本文件，不改设计稿）。
- 参考图（`reference/`，约 13 MB）：按仓库对二进制文件的规程决定是否提交；不宜提交时放在本地被忽略的同名目录，保证文档里的相对路径在本机可读。

## 阅读

- 必读：`docs/design/D-UI-GLASS-01/README.md` 及其列出的 01–10；`PRODUCT_PRINCIPLES.zh-CN.md`；`CURRENT_ACTIONS.zh-CN.md` 中 I012 一节。
- 实现前读现有实现：`WorkbenchAppearance.swift`（`workbenchPanel`、`WorkbenchSurfaceMetrics`、按钮样式）、`WorkbenchSidebar.swift`、`WorkbenchFloatingLayout.swift`、`DualWorkbenchView.swift` 顶部导航部分。
- 需要 Lead 消歧的决定：规格与代码冲突（例如某菜单项代码里没有）、规格要求必须改动禁区或 I012 相关机制、测量值在系统限制下无法达到（例如系统控件最小尺寸）。这些情况 **停下报告**，不要自行取舍。
- 局部实现自由：视图拆分方式、常量命名、用 `GlassEffectContainer` 还是现有分组机制、动画的具体写法——只要可观察结果符合规格。

## 验收

1. **测量**：`09-测量表.md` 的 A–G 全部项在容差内（建议写成 XCUITest，随 `scripts/test-workbench.sh` 的 GUI 层运行）；H 项附录屏或截图证据。逐项列出实测值。
2. **截图矩阵**（普通 App，Release，1280 × 800）：{中文, 英文} × {深色, 浅色} × {图像, 视频, 音频, 对话, 单次生成, 节点工作流, 节点工作流-容器内, 设置 › 外观}；另加：两侧收起、只收左栏、窗口 1100 × 700、用户本地背景图、“实色”面板、降低透明度。每张与 `reference/` 中对应参考图并排存放。
3. **侧栏开合录屏**（60fps）：展开与收起各一次；逐帧确认开关图标中心不移动、两段错开时序符合 02 §4.2。
4. **一对一清单**：`08-功能对照表.md` 每一行在新界面上找到并实际点过一次（或说明为何无法在本机触发），逐行打勾；列出与规格不一致之处。
5. **护栏**：`python3 scripts/check-ui-consistency.py` 通过，计数不升；语言包结构测试通过（中英 key 集合一致）；现有 UI 测试与 `scripts/test-workbench.sh` 全部通过。
6. **回归**：已保存项目与流程冷开后内容不变；快速生成四种各真实生成一次；节点工作流真实运行一次样例；对话发送一次。I012 相关的对话长会话滚动按 `CURRENT_ACTIONS` 中现有复现步骤检查一次，结果与基线对比记录（不要求修复，要求不恶化）。
7. 未亲测的路径分开写，不称“全部亲测”。非实现者审阅一遍截图矩阵与测量记录。

## 预算

- 初交 + 最多 2 轮修复；停点 A 之后若用户提出视觉修改，记为规格修订 r2，不计入修复轮次。
- GUI 资源：截图、录屏与 XCUITest 需要独占桌面会话，按现有 GUI 排队规则执行。


---

## 开工基线核对与待确认计划（2026-12-01，尚未开始 WP0）

本节是导入之后追加的开工记录，不修订上方原任务正文或设计稿。用户要求先交本记录确认，再实施；本次只导入、只读核对与编写本节。没有修改产品源码、语言包、现有任务/当前行动、App、偏好或桌面入口，没有构建、GPU、GUI操作，也没有提交或推进分支。下列方案尚未获本次确认，不能作为已验结果。

### 实际对象与导入

- 源：`/Volumes/CodexProjects/Codex/D-Worktrees/D-UI-CONSOLIDATED-20261020`，分支 `codex/ui-consolidated-20261020`。
- HEAD、main、远端同名两分支均为 `babf027c8d21e63148c51be2b30815300c530721`；设计锚点 `5303749e126e51a788562976ed3ea011d6eb3664` 是其祖先，直系11提交。`Packages/UI`差分30文件（包含业务及测试，不全是版式），2827增/182删；没有擅自接纳其他分支。
- 进入时本施工树索引/已跟踪文件干净。默认旧根 `/Volumes/CodexProjects/Codex/D` 为旧施工线，不用它实现；其个人scheme未暂存内容保护，SHA256仍为 `ca3635d88aa5a15397b90e528667c66c0e6db7e596176e885c79d194b544206c`。
- 普通候选与桌面别名实际解析目标：`/Volumes/CodexProjects/Codex/D-Development/CurrentD/Dec1-Final-66301163/D.app`；包内生产源码 `66301163da6d2995f6c9ed6a70d21591d4aeef3f`，资源 `24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564`，Release/local-preview。签名深检通过；未启动App，未发现准确D可执行进程。回退仍为 `CurrentD/Nov30-I18n-c07d00a7/D.app`。
- 外盘实际挂载；本次读数约414 GiB可用，内盘约5 GiB。后续构建和60fps录制前重新预检，沿用外盘缓存和证据位置；当前读数不是未来容量保证。
- 交接包仅导入docs/下35文件，共13,185,177字节。导入前逐项检查目标不存在；导入后35项逐字节摘要相符。顶层给用户的两份说明未导入。本节追加前任务文件原始SHA256为 `1c67d7a23bcc671163a2df1ddc337cd1e827db519b9a63d95780121ccd8d38a4`；设计目录保持原字节只读。
- 参考PNG/HTML/assets合计13,016,848字节；9张PNG尺寸有效，HTML本地引用没有缺件。按现有规程，大运行日志/样本留外盘，必要设计资料可以入库；已有docs/images普通PNG入库惯例，未发现禁止此规模设计输入的规则。计划把完整必要参考资料与设计文档一并提交，不另复制大型证据入Git。
- 有界原始记录：`/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-GLASS-01/run-20261201-baseline/`，含 `import.json`、`baseline-facts.json`、`consistency-report.txt`、三个只读复核报告。以下是Lead核实后的汇总；源文件行号均对应babf。

### 文件、符号与标识符逐项状态

下面源码位置除注明外以 `Packages/UI/Sources/UI/` 为根。“不变”指530→babf，不把未来设计迁移误记成已经移动。

| 设计定位 | 当前准确位置/符号 | 基线状态 |
|---|---|---|
| DualWorkbenchView / modeSwitcher | Views/Quick/DualWorkbenchView.swift:503；顶部叠层611–635 | 不变 |
| CategoryPicker / 拖动 | Views/Quick/WorkbenchCategoryPicker.swift:6；WorkbenchCategoryDragReceiver.swift:35 | 不变；拖动选段，不是文件拖入，见Q3 |
| WindowTitlebar / 系统按钮 | Views/Quick/WorkbenchWindowTitlebar.swift:15、236、271 | 不变 |
| Sidebar / Material / Plate / Layout | Views/Quick/WorkbenchSidebar.swift:148、266、286、22 | 不变；visible存在但无生产调用，见Q4 |
| ShellLayout / canvasTools / runPanelHeight | Views/Quick/WorkbenchFloatingLayout.swift:3、40、39 | 不变 |
| workbenchPanel / SurfaceMetrics / Palette | Views/Quick/WorkbenchAppearance.swift:385、141、5 | 不变 |
| WorkbenchCanvasModifier | Views/Quick/WorkbenchLocalBackground.swift:662 | 不变 |
| WorkbenchMenu / WorkbenchPopup | Views/Quick/WorkbenchMenu.swift；WorkbenchPopup.swift | 不变；原生菜单层也须接样式 |
| Quick parameterPanel / 生成栏 | Views/Quick/QuickGenerationView.swift:304、423 | 不变 |
| QuickAudioPlayer | Views/Quick/QuickAudioViews.swift:135 | 不变 |
| Chat attachmentButtons / 左右页 | Views/Chat/ChatWorkbenchView.swift:2431、932、1658 | 不变；素材动作已经是菜单，不是三个旧按钮 |
| ChatMessageTools.primaryIDs | Views/Chat/ChatMessageTools.swift:80，实际类型ChatMessageMenuOrganization.primaryIDs | 不变；设计使用文件简称，不是本轮改名 |
| Canvas toolbar / preparationActions / resourceActions / captureControls | Views/Workflow/WorkflowCanvasView.swift:997、711、727、576 | 不变 |
| WorkflowGraphSurface | Views/Workflow/WorkflowGraphSurface.swift | 不变；仅错误arguments传递修补，无功能增删 |
| WorkflowAssetContainerView | Views/Workflow/WorkflowAssetContainerView.swift | 不变；仅错误arguments传递修补，无功能增删 |
| Settings / 通用子面板 | Views/Quick/WorkbenchSettingsView.swift；Views/WorkbenchChildPanel.swift | 不变；设计省略子目录，不是移动 |
| 节点库/资料库的实际消费者 | DualWorkbenchView.libraryBrowser:936→Workflow/SharedLibraryBrowser.swift；WorkflowLibraries为fallback | 不变；必须覆盖正常注入路径，不能只改fallback |
| 模型相关表单 | Views/ModelLocalFilesForm.swift、ModelAcquisitionView.swift、ModelLibraryView.swift、LowMemoryDecisionPanel.swift | 新增/扩展状态见N1–N6；文件未移动/改名 |

没有发现设计所列文件或符号在这11提交中被删除、改名、移动。原文中简称/目录省略与真实新增分开记录。

- 10§2的44个现有key逐项核对，中英全部存在，未删除/改名。完整键值表在 `consumers-review.md`；类型选择器实际消费 `quick.category.*`（设计明确允许以消费者为准），不能改用别的概念。
- 附录550条文字，261条有匹配key，共510次引用，全部存在且中文逐字吻合；其余289条按示例/非新增说明规则处理，不能硬编码。
- 10§3八个建议key均尚不存在。其中四个侧栏提示复用 `systemMenu.hideLeft/showLeft/hideRight/showRight`；保留其现有中文“隐藏/显示左/右边栏”与相应英文。只新增 `shell.global.libraryHelp`、`shell.global.modelsHelp`、`shell.global.settingsHelp`、`quick.input.openLibrary`，正文严格照10§3。
- 09现有四个 `quick-category-text/image/video/audio` 存在；其他章节提及 `workbench-entry`、`quick-category`、`quick-generate`、`quick-audio-play`、`workflow-management-menu`、`workflow-save-status` 及六组侧栏toggle/host都保留。09列的新导航/全局8个ID目前不存在；B–G未给全套ID，拟名见WP计划。
- 护栏当前六项语言指标全0；数字圆角112、plain按钮38、具体节点/模型分支13，均等于现有基线。实现后不得增加任何计数，不调高基线。
- I012仍开放：保留4898合格Find失败反例；最新Dec1没有取得即时可靠Find输入，因此没有提交不合格查询。历史clip循环创建者未定位；本次没有重做实验，不将正常布局日志当修复证据。

### 08功能逐行核对

81行均找到当前消费者，没有530之后的删除、移动或改名；模型行有新增子功能。状态仅为源码核对，未执行点击验收。消费者缩写解释与精确路径在 `features-review.md`。DA=D/DApp，DU=DualWorkbenchView，Q=QuickGenerationView，QA=QuickAudioViews，QM=QuickMediaViewport，CH=ChatWorkbenchView，MT=ChatMessageTools，WC=WorkflowCanvasView，WG=WorkflowGraphSurface，AC=WorkflowAssetContainerView，ML=ModelLibraryView，MC=WorkbenchModelCard，MR=WorkflowModelPreparationState，SL=SharedLibraryBrowser，WL=WorkflowLibraries，ST=WorkbenchSettingsView，AP=ChatDisplayPreferencesPanel，LF=ModelLocalFilesForm，MA=ModelAcquisitionView，MM=ModelLibraryModel，WN=WindowTitlebar，SB=Sidebar，CP=CategoryPicker，QD=CategoryDragReceiver。

| 08原行 | 功能 | 530→babf状态 | 当前消费者 |
|---|---|---|---|
| 25 | 红绿灯（关闭、最小化、全屏） | 不变 | WN:124 系统按钮几何 |
| 26 | 显示或隐藏左栏、右栏 | 不变 | SB；DA:226 sidebar commands |
| 27 | 快速生成 / 节点工作流 | 不变 | DU:503 modeSwitcher |
| 28 | 文字 / 图像 / 视频 / 音频 | 不变；设计既有误述 | DU:615；CP；QD |
| 29 | 切换工作流（名称、保存状态、重试保存、本次运行的流程（锁）、编辑副本、切换、新建、模板、输入与输出、导出文件夹、保存）；容器内的“返回上一级”和所在位置 | 不变 | WC:997 toolbar；WC:1057 runHelpReason |
| 30 | 资料库 | 不变 | DU:526 onOpenLibrary；WC:727 resourceActions |
| 31 | 模型库与下载 | 不变；新增子功能 | DA:269；ML:118 |
| 32 | 设置 | 不变；既有假定冲突 | DA:174；DU:236；ST:178 |
| 33 | 新建、打开、最近项目；保存；项目文件；快速生成去向；导入；导出；创作与资料；关闭窗口 | 不变 | DA:178–217 |
| 34 | 节点编辑（撤销、重做、全选等） | 不变 | DA:219；WC的canvasCommands |
| 35 | 生成 ⌘↩、运行设置、暂停、继续、停止、重试保存、工作流子菜单、管理自定义节点 | 不变 | DA:238–267；WC:1241 dockMainAction |
| 36 | 使用帮助、第三方声明、端口说明、支持 D 的开发 | 不变 | DA:276 |
| 44 | 当前功能与模型（名称、参数量、精度、状态） | 不变 | Q:277；MC:6 |
| 45 | 更换模型、详细信息、带设置到工作流 | 不变 | MC:66；Q:300 |
| 46 | 恢复缺失的模型 | 不变 | Q:283；MR:141 |
| 47 | 生成数量（1–8）及说明 | 不变 | Q:402 |
| 48 | 高级设置（宽度、高度、步数、引导、种子、加载方式、内存上限等，随模型变化） | 不变 | Q:386 parameterPanel |
| 49 | 描述 | 不变 | Q的中间输入区；Q:749 QuickParameterField |
| 50 | 有序参考图：导入、粘贴、拖入文件、拖入项目素材、上移、下移、移除 | 不变；既有表格遗漏 | Q:310–380；Q:657 importInput/pasteInput |
| 51 | 导入资产、展开资产库 | 不变 | Q:176；DU:526；DA:208 |
| 52 | 生成、停止、重试保存、运行状态、保存提示 | 不变；既有冲突 | Q:423 generationBar |
| 53 | 上一项、下一项 | 不变 | Q:462 stepCandidate；Q:467 mediaStage |
| 54 | 缩小、放大、适合窗口 | 不变 | QM:65–69 |
| 55 | 结果详情、导出、带结果到工作流 | 不变 | Q:114；Q:480–482；Q:581–586 |
| 56 | 按本次输入重新生成 | 不变 | Q:609 retryAttempt |
| 57 | 结果与候选 | 不变 | Q的rightTab/results；Q:542 currentRuns |
| 58 | 历史（时间、状态、详情） | 不变 | Q:546 pastRuns；Q:557 runCard |
| 68 | 功能与模型、更换模型、详细信息 | 不变 | Q:277；MC:6 |
| 69 | 在节点工作流中继续、以前的创作 | 不变 | Q:287–299 |
| 70 | 生成时长（秒）、人声（纯音乐 / 含歌词）、生成数量、高级设置 | 不变；既有顺序差异 | QA:8 QuickAudioSettings |
| 71 | 描述、歌词、歌词语言 | 不变；既有遗漏 | QA:54 QuickAudioInput |
| 72 | “设置较复杂，请在节点工作流中继续”的提示 | 不变 | QA:61 |
| 73 | 播放、暂停、进度、音量 | 不变 | QA:140 QuickAudioPlayer |
| 74 | 详情、上一项、下一项 | 不变 | Q:495 audioStage |
| 75 | 导出、带结果到工作流、按本次输入重新生成 | 不变 | Q:581–612 runCard |
| 76 | 结果与候选（时长、独立尝试 n）、历史 | 不变 | QA:111 QuickAudioCandidate；Q:542–557 |
| 88 | 模型、更换模型、详细信息 | 不变 | CH:944 configurationContent；MC:6 |
| 89 | 聊天预设、管理聊天预设 | 不变 | CH:960–972 |
| 90 | 本对话回答规则、清空、新对话默认规则设置 | 不变 | CH:2118 settings |
| 91 | 回答格式 | 不变 | CH:2139 ChatOutputFormatPanel |
| 92 | 上下文与记忆（下次将发送的内容、摘要、记忆） | 不变 | CH:2142–2148；CH:1696 |
| 93 | 对话整理（标题、标签、摘要、追问、记忆） | 不变 | CH:2149 ChatAssistancePanel |
| 94 | 高级模型设置（参数、模型输入模板、自定义工具声明） | 不变 | CH:2154–2161；CH:2172 |
| 95 | 待发送附件、OCR 导入、资料搜索（添加资料、选择文件夹、个人资料库、搜索、用模型排序、添加为参考） | 不变 | CH:978 materialsContent；CH:2480 attachmentRow |
| 96 | 工具（联网搜索、计算器、单位换算、时区换算、CSV 统计、Python、外部工具 MCP、工具记录） | 不变 | CH:1008 ChatToolsPanel |
| 97 | 添加材料（选择文件、本项目成果与素材、粘贴附件、扫描 PDF 用本地 OCR） | 不变；既有来源描述过时 | CH:2431 attachmentButtons |
| 98 | 语音输入与朗读 | 不变 | CH的ChatVoicePanel消费者 |
| 99 | 发送、停止 | 不变；既有恢复状态遗漏 | CH:2399 composerSubmitButton |
| 105 | 对话标题、模型状态、临时会话提示 | 不变 | CH:1132 conversation header |
| 106 | 对话分支、新对话 | 不变 | CH:1132 conversation header |
| 107 | 新建或结束临时对话、切换为单次生成、切回对话 | 不变 | DU:346 textWorkspaceMenu；DU:1600 quickTextWorkspaceRows |
| 108 | 打开对话列表（时钟按钮） | 不变 | CH:1132 conversation header；CH:1019 sidebar |
| 109 | 你发的消息：复制、编辑消息 | 不变 | MT:80 primaryIDs；CH:1841 messageMenuItems |
| 110 | 助手回答：复制、重新生成、朗读、候选 ‹ n / m › | 不变 | MT:80/155；CH:1841 |
| 111 | 收藏、引用、从这里新建对话、供模型参考、生成与版本、保存为资产、用于工作流、创建可编辑资产、保存结构化字段、朗读控制、查看来源、原始输出、消息详情 | 不变；既有菜单枚举不全 | CH:1841–1990；MT:60 organize |
| 112 | 对话列表：搜索、只看收藏、按标签筛选、显示已归档和已删除、导入对话 | 不变 | CH:1031 sidebarContent |
| 113 | 每个对话的操作（新建、重命名、置顶、标签、会话整理、复制当前分支、导出、备份、归档、移到已删除） | 不变 | CH:1796 sessionMenuItems |
| 114 | 回答成果、新建可编辑成果 | 不变 | CH:1664 artifactsContent |
| 115 | 这条回答的来源 | 不变 | CH:1613 sourcesContent |
| 125 | 节点库：模型、程序（含管理自定义节点、展开节点库、按标签筛选） | 不变 | WC:675–725；WL；SL |
| 126 | 属性：所选节点或连线的设置、端口、运行与结果、名称与说明；多选时组合为自定义节点；未选时流程概况与设置输入输出 | 不变 | WC:616–647；WC:1630及后续inspector |
| 127 | 工作流名称、已保存状态、切换、新建、模板、输入与输出、导出文件夹、保存 | 不变 | WC:997 toolbar |
| 128 | 节点卡片：端口、内容、下载模型 | 不变；状态补充 | WG:1143–1238 |
| 129 | 节点操作：运行到此节点、只重跑此节点、创建节点副本、删除、查看计划并运行、从这里重新运行、从其输出继续、在快速生成中使用设置 | 不变；既有菜单遗漏 | WG:1297 nodeActions；WC:1840–1915 |
| 130 | 人工筛选：候选网格、已选数量、使用已选并继续 | 不变；既有状态遗漏 | AC:272–346 |
| 131 | 人工筛选：全选、清空选择、保存到资产库 | 不变；既有菜单遗漏 | AC:316–334；AC:187 menuActions |
| 132 | 人工筛选：每份输入重复次数、每次尝试的种子、运行次数算式 | 不变 | AC:319–332 |
| 133 | 运行条：运行目标、运行…、运行设置（目标、范围、批量、种子、查看计划）、暂停、停止、重试保存、处理待确认、记录 | 不变 | WC:1225 runDock；WC:1241–1325 |
| 134 | 记录面板：运行列表、定位结果、批次、恢复；节点结果、运行总览 | 不变 | WC:779–946；WC:1404 recoveryActions |
| 135 | 手形工具、缩放与显示全部节点 | 不变 | WC:1383 cornerTools |
| 136 | 资产库：全部 / 图像 / 视频 / 文字 / 音频 / 其他、导入资产、展开资产库、按位置筛选 | 不变 | WC:727–738；SL |
| 137 | 录音 | 不变 | WC:153/259/576 captureControls |
| 145 | 设置：外观、语言、操作与辅助、聊天、声音、文件与路径、模型库、网络、关于 | 不变；既有假定冲突 | ST:8/58；DU:236 |
| 146 | 外观：跟随系统 / 浅色 / 深色 | 不变 | ST:66；AP:304及后续body |
| 147 | 画布背景（纯色 / 本地图像、选择背景图片、恢复纯色）、面板材质（玻璃 / 实色）、玻璃通透度、画布底色占比 | 不变 | AP:237 canvasSettings；AP:312–326 |
| 148 | 工作台配色（画布、面板、主要文字、次要文字、强调色与链接）、重置配色 | 不变 | AP:30 PaletteField；AP的palette section |
| 149 | 文字大小、记录宽度、发送快捷键、代码自动换行、轻量外观、界面动画、提示音 | 不变 | AP的文字/输入section；ST:112 voice |
| 150 | 资料库（所有项目的素材与结果、标签、筛选、预览、导出、在访达中显示、用于对话或工作流） | 不变 | SL；DU:526 openLibrary |
| 151 | 模型库与下载（下载、导入、校验、删除、存储位置） | 不变；新增子功能 | ML；LF；MA；MM |
| 152 | 选择模型（按功能列出各模型和精度） | 不变 | DU:917及model picker分支；SL模型投影 |
| 153 | 项目、项目文件、创作与资料、使用帮助、第三方声明 | 不变 | DA:203/213/276；DU的相应sheet |


### 基线新增功能与建议承载位置（待用户确认）

原文件/副本二选一本身在530已存在；以下确认只决定新增状态在设计中的位置，不重新讨论已批准的文件规则。

| 项 | 新增或变化 | 按现有设计规则建议的位置 |
|---|---|---|
| N1 | 运行时需要持久权重副本时的独立二选一确认；普通低内存许可不等于复制许可 | 保留 LowMemoryDecisionPanel.swift:138 的独立文件确认sheet，按07§6换外框；取消/复制/原件禁用原因保留，不合并成一次低内存同意 |
| N2 | 本地添加、已有资源复制、准备恢复共用表单与原生二选一 | 仍在现有ModelLocalFilesForm中，只套弹窗/部件样式，不改为无确认复制 |
| N3 | 目标位置、完成后保留量、预计新增、处理所需空闲、卷可用空间与不足/未知状态 | 留在本地添加、运行时确认、下载确认的当前空间区，口径不合并、不隐藏 |
| N4 | 清理可重建ACE低内存文件（与移出列表/删除副本不同） | 保留ModelLibrary资源详情“更多”里的独立操作及系统确认；不移成全库清理 |
| N5 | 已同意下载后的准备、结果复用、后续失败、取消和只重试失败步骤 | 留在下载队列/任务详情和节点已有准备提示；不添加顶栏后台任务 |
| N6 | 文件用途按origin/role判定；用途、位置与删除权限分开；成功提示随当前语言显示 | 留资源详情原字段与通知位置，只换样式 |
| N7（已有修补） | 错误参数/cause/系统码完整传递 | 保留现有错误位置和恢复入口；没有新增操作，不需另设计按钮 |

530时已有但08简表未完全枚举的功能也不能丢：节点的属性/结果/添加预览/设运行目标/加入移出选择；人工筛选的反选/收集全部/收集规则/库中显示/来源定位/拒绝全部/恢复；聊天到底部、保存重试、归档/删除恢复、部分结果采用；模型队列暂停/继续/重试/取消/部分文件清理/凭据。按07§1“菜单内容以代码为准”，建议原条件和分组完整保留，节点/筛选额外项进入相应“更多”，原卡片展开/大小调整与聊天恢复控件保留。非文字单项、无效输入清空、参考文字按03已有条款补验；音频歌词冲突的“切至含歌词”纠正按钮保留在冲突提示旁。需用户确认这些遗漏项的承载位置，不能把设计简表当删除白名单。

### 需要消歧的规格与实现边界（均未擅自取舍）

| 编号 | 事实 | 可选做法与建议 | 影响 |
|---|---|---|---|
| Q1 | 01§5菜单hover=0.10；07§1及tokens菜单专用=0.12 | 建议菜单0.12、其他行0.10；或用户统一指定0.10 | WP1/8 |
| Q2 | 05/09要求气泡72%/80%、操作槽30、输入最多10行；ChatBubbleLayout:34/40为75%/85%，76/86/93槽28且footer位置硬编码；composer:2238–2244按可用高度限制52..180 | 方案A：明确允许仅调整这些展示常量/外部上限，算法、Lazy、marker、identity、焦点/选择/原生编辑器归属不动，按I012原反例回归；方案B：维持现有计算，相关测量列为未实现。不能只换外框冒称30高通过 | WP6；A需要用户明确放行禁区边界 |
| Q3 | 02§2.2把CategoryDragReceiver描述为文件/素材拖到类型上切换；实际只有拖动选中胶囊、释放切换（530也如此） | 建议保留现有拖动选段，并纠正任务解释；若确要文件拖入切换则是新增功能，须另定，不默认实施 | WP2 |
| Q4 | 02§3.1说保留自动收栏，但visible helper没有生产调用；现在显式显隐+宽度上限，最小窗口1080 | 建议保持现有显隐行为，仅落实默认288/窄窗256与360中心预算；或明确授权接入自动收栏并确定恢复规则 | WP3 |
| Q5 | 02§2.5要求设置重开回上次分区；现presentSettings默认appearance，设置内部选择没有回传（530即如此） | 建议本批保持默认外观；或明确增加仅UI分区记忆，并说明仅窗口生命周期还是重开App也记忆 | WP2/8 |
| Q6 | 03§5.3保存失败要求重试旁保留生成；08行52与现generationBar为重试替代生成 | 建议按03显示两者，但生成继续受现canStart门禁禁用；或保持现互斥布局。绝不启用尚不能安全发起的新请求 | WP4 |
| Q7 | 04/08说音频字段顺序不变，同时04列时长→人声→数量；实际为时长→数量→人声 | 建议保持当前顺序；或用户确认按列出的新顺序重排 | WP5 |
| Q8 | 停点A要求09 B全部实测，M18–20的真实模型块/参数行/数值框原在WP4–6才接线 | 建议将最小公共消费者接线前置WP1/3（WorkbenchModelCard及Quick真实参数控件），不做WP4其余结构重排，保持完整B门槛；另一选择是用户明确调整停点A范围。不能用夹具外框代替实际消费者 | WP1–3排期 |
| Q9（实现风险，非已证不可行） | 02要求中心宽度同步动画；Chat中心frame位于animation=nil事务，Sidebar内容在动画材质之外 | 先尝试只在外层占位/材质处理，保持内容身份和现I012机制；若实际达标必须逐帧重排Chat或改高度/焦点，停该项报告。可预先选择聊天内容端点更新例外，但当前未获批准 | WP3 |
| Q10（系统尺寸待实测） | 04规定Slider轨道4/滑块14和12；任务/07又要求系统Slider不自绘 | WP5先测现系统控件各适用尺寸；若系统不能达到再提交实测值与“保留系统几何/允许局部定制”的选择，不预先声称做不到，不自绘 | WP5 |

任务目标概述称红绿灯也是玻璃，但02明确系统红绿灯不放玻璃，按已经给定的规格优先级计划执行02；不新增假系统按钮。09 A/B的静态坐标与01/02/tokens算术一致，这不是普通App实测通过。01行高倍数不能直接把tokens里的lineSpacing当实际行高，必须测真实字体。

### 实施分工、文件与标识符计划（确认后才开始）

共享Appearance、Dual、FloatingLayout、Sidebar、WorkbenchModelCard、QuickGenerationView、SharedLibraryBrowser及两语言包由Lead协调单一写入；WP1–3串行。停点A确认后，独立文件可分派隔离写Worker，读写/索引范围与工作树按协作规程核验；构建、GPU、GUI与同一QA始终串行。没有复制权重或大型环境的计划。

以下路径以UI/Sources/UI为根；原有ID全部保留。新ID以真实可见元素为测量目标，不用合并AX子树掩盖控件；保留宿主/读写身份。

| WP | 拟修改文件与范围 | 新ID/复用与测量 |
|---|---|---|
| WP0 | 不改产品；同一663普通包建立24格基线（中英×深浅×四Quick/节点/设置），记录实际窗口/文字/材质与独立QA；必要补单次与容器基线 | 不新增ID；保存原生图及对应参考图路径，原件不覆盖 |
| WP1 | Views/Quick/WorkbenchAppearance.swift、WorkbenchMenu.swift、WorkbenchPopup.swift，新UI WorkbenchDesignTokens.swift；两语言包只新增前述4键。若Q8确认，前置WorkbenchModelCard与QuickGenerationView的共享模型块/行/数值/步进器样式接线 | `<scope>-model-block`、`<scope>-row-<fieldID>`、`<scope>-field-<fieldID>`、`<scope>-stepper-<fieldID>`；M18–21/M70；scope区分Quick/Chat/节点，不能重复ID |
| WP2 | DualWorkbenchView、WindowTitlebar、CategoryPicker、CategoryDragReceiver/分段几何、WorkflowCanvasView工具条拆分；现业务动作通过UI投影/闭包迁移，先保留全部状态 | 新workbench-nav、workbench-nav-context、workbench-entry-quick/workflow、workbench-global及-library/-models/-settings；新workflow-save-retry；保留workbench-entry、quick-category及四子项、workflow-management-menu/save-status；M01–08，附M60/61状态 |
| WP3 | Sidebar、FloatingLayout、WorkflowPanelResizeHandle及Quick/Chat/Workflow三处外壳调用；双轴时序、开关、标题、默认宽度，内容留在材质之外 | `<现toggleID>-plate`、`-icon`、各pane的first-content/tab-track/tab-<rawValue>；六组既有toggle/host不改。M10–21及M80–85；Q8同意后B全测 |
| 停点A | 只做到WP0–3；交用户确认，未确认不做下列WP | 中英×深浅×两栏展开/只收左栏/两侧收起12组合，Quick图像与节点分别覆盖；60fps开合；A/B逐项expected/observed/delta；原图与参考并排 |
| WP4 | QuickGenerationView、QuickMediaViewport、QuickInputImport、WorkbenchModelCard/ModelSpecificationSummary；材料入口/工具条/结果栏，保留原导入ticket和媒体身份 | quick-composer/material-strip/material-item-<id>/add-material、quick-artwork-navigation/zoom/actions；复用quick-generate/media-viewport/media-fit；M30–35 |
| WP5 | QuickAudioViews、QuickGenerationView音频分支；复用现播放器/transport，不造波形、不动AudioPresentation业务 | quick-audio-player/position/volume/language；复用quick-audio-play及输入ID；M50–52、歌词冲突/转流程状态 |
| WP6 | ChatWorkbenchView、ChatMessageTools、ChatBubbleLayout、ChatMessageView、ChatMarkdownView及Dual文字菜单；单次仍在QuickGenerationView；Q2先确认 | chat-title-capsule/composer-capsule/message-bubble-<id>/message-actions-<id>/history-filter；复用send/stop/history-search/附件/语音与旧动态ID；M40–44，I012机制相关另行界定 |
| WP7 | WorkflowCanvasView、WorkflowGraphSurface、WorkflowAssetContainerView、SharedLibraryBrowser、WorkflowLibraries和FloatingLayout；同一UI筛选态移位，业务包只读，不改节点宽/端口序/operationID | workflow-node-actions-<id>/plate-<id>/port-<id>、workflow-zoom-capsule/body-location；复用run-dock/canvas-hand/node-<id>及保存ID；M60–66，缩放0.5/1/2下对齐/避让 |
| WP8 | WorkbenchSettingsView、ChatDisplayPreferencesPanel、WorkbenchChildPanel、ModelLibraryView/LocalFilesForm/AcquisitionView/LowMemoryDecisionPanel、SharedLibraryBrowser、ProjectDocumentsView及公共菜单 | workbench-menu-surface/row-<id>、settings-shell/navigation/navigation-row-<section>；原model-file-use-original/copy等ID保留；M70–71及N1–N7；只换07允许外框/部件 |
| WP9 | DUITests/WorkbenchGlassGeometryTests.swift及现有Packages/UI/Tests/UITests受影响断言；只更新现有任务/当前行动证据索引 | 完成A–G数值、H原生录屏/图片、全部08行与补充动作、32格基本矩阵+附加场景；截图和fixture测量分级 |

### 测量与验证怎么做

1. 纯几何反例复用现有WorkbenchAppearanceTests、WorkbenchChildPanelTests、WorkbenchLocalGlassTests、ChatPresentationTests及相关Canvas测试，核端点、clamp、窄窗、保存状态宽度；组件数值不代替App画面。
2. 新DUITests以window.frame.origin为原点读真实唯一元素frame，先确认1280×800全尺寸内容区，逐项落expected/observed/delta，位置尺寸±1pt、圆心±0.5pt、红绿灯按M08±2。不用contentLayoutRect偷换原点，Retina像素换pt。圆角、实际玻璃、颜色角色、Slider轨道/滑块不能仅靠AX frame证明，结合正常包截图/实现核对。
3. 现scripts/test-workbench.sh只有语言护栏与swift test，没有任务描述的GUI层；计划保持该脚本不变，完整运行现入口，DUITests通过既有Xcode测试目标另行串行运行并留回执。若要把GUI接入该脚本，需要明确扩入scripts允许路径；目前不擅改。
4. 原生截图必须同一正常Release，测试签名/诊断包单列。最终32格为中英×深浅×图像/视频/音频/对话/单次/节点/容器内/外观设置；附两栏收起、只收左、1100×700、本地背景、实色、降低透明度、增强对比度。与对应参考并排保存，不改写截图文字；对无专门视频/单次参考的场景记录所用同构参考与规格章节。
5. 60fps采集先核实际帧时间戳/丢帧与目标窗口。逐帧观察两轴启动、开关中心和淡入；开宽延迟0.08、收高延迟0.12，单轴0.55，整段含延迟分别约0.63/0.67秒。报告采样分辨率与量化区间，不自行增加动画验收容差，也不称录制帧率为App FPS。
6. 所有图标help/AX标签、现有ID、键鼠/菜单/拖动释放、语言/长名称/窄栏、取消和保存门禁按实际改动检查；音频系统控件、I012原失败动作不得拿短聊天或AX存在替代。已保存项目冷开、四Quick真实生成、工作流样例、一次对话按任务七条验收执行，沿用未变后端证据但本任务要求的原生代表操作仍须亲测。
7. 功能逐行点击或说明本机无法触发的准确条件；新增N项、原先未枚举菜单/恢复动作也列检查。非实施者复核固定源码、截图矩阵和测量。未验/受阻与通过分开；用户接纳、I012/I017修复及正式发行均不由本轮外观验收推导。

**当前停点**：已完成导入与开工核对；等待用户确认上述计划、N项承载及Q项取舍后才开始WP0–3。没有修改设计原件，没有启动玻璃UI实施；此停点来自本次用户明确要求，不是重新索要已批准普通工程权限。

## r1.1 开工确认与 08 增补行

2026-12-01，用户确认开工基线和实施计划。本次授权至 WP3 与停点 A。01–05、10 和任务首段采用原 r1.1 补丁。Q1–Q8 依用户本次决议，Q6 为保存失败原位替换，Q10 使用系统 small Slider。聊天中心宽度遇到内部事务时获准在端点更新，侧栏玻璃仍变形；聊天气泡、操作槽与输入上限属于停点 A 后 WP6。WP1–3 前移 M17–21 的最小真实接线。以下行与 08 原表一起列入 WP9 逐行操作验收。

| 增补行 | 保留的用户操作与位置 | WP9 实测 |
|---|---|---|
| 补01 | 运行时文件复制单独弹窗，提供取消和明确复制 | 待验 |
| 补02 | 添加、复制、下载确认区的原件/副本、禁用原因及目标卷空间明细 | 待验 |
| 补03 | 模型详情“更多”清理可重建低内存文件，沿用系统确认 | 待验 |
| 补04 | 下载队列、任务详情及节点准备提示呈现准备、失败及重试 | 待验 |
| 补05 | 模型文件用途、位置、删除权限分别展示 | 待验 |
| 补06 | 节点更多中的属性、结果、添加预览、设运行目标、加入/移出选择 | 待验 |
| 补07 | 人工筛选更多中的反选、收集全部、规则、库定位、来源、拒绝、恢复，沿用原操作条件 | 待验 |
| 补08 | 聊天滚动到底部、保存重试、部分采用、归档/删除恢复，额外菜单操作进入对应更多 | 待验 |
| 补09 | 模型队列暂停、继续、取消、重试、部分文件清理及凭据，保留原入口及条件 | 待验 |
| 补10 | 图像、视频、音频工具条共用结果菜单；单次生成与结果详情逐项复用项目资产收藏 | B 已实际收藏图像。WP9 逐项实际收藏视频、音频、单次文字结果，并在该项目的资产库逐项读回。 |
| 补11 | 同一具名项目切换深浅外观时，右侧结果栏随主题更新 | r1.7 普通 Release 双向切换与各自冷开读数一致，见[实测记录](#glass-wp7-r17-native)。 |

窄窗已于 r1.2 裁定。1080 pt 窗口、两侧默认各 256 pt 时，中间列 536 pt（1080 − 2×256 − 4×8）；r1.1 所记 464 为计算错误。

### WP0 普通 App 实拍与尺寸核对

设计、参考图、r1.1 和增补行提交于 `9d805650c4f209eb6d713f835ab89ef9096a2d80`。WP0 使用生产 `66301163da6d2995f6c9ed6a70d21591d4aeef3f` 的普通 Release，资源 `24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564`。本次操作使用外盘专属 QA 项目副本。窗口 1280 × 800 pt，字号 13。先保留左开右收的开场状态，再采两侧展开的正式基线。两组分别含中英 × 深浅 × 图像、视频、音频、对话、节点、外观设置 24 张。图像、视频处于预览空态。设置浮窗的背景随打开它的页面变化。

外盘证据根为 `D-Development/AgentTrials/D-UI-GLASS-01/run-20261201-r1.1-stop-a`。以 `wp0-receipt.json` 为入口，`baseline-expanded/captures.jsonl` 记录各窗口与 PNG 的 SHA-256；同名 AX 文件记录控件。总览在 `baseline-expanded-overview.png`，与设计并排图在 `baseline-expanded-pairs/`。视频采用同构图像参考；原截图单独保存。开场状态见 `baseline/`。已读回简中、深色、14 pt 并恢复快速音频，两个本轮测试实例均正常退出。

以下是**修改前**简中深色图像页、两栏展开的普通 App 控件边框。单位 pt，原点已减去窗口左上角。旧版工作方式与类型是两枚独立控件。

| 实际控件 | x | y | 宽 | 高 |
|---|---:|---:|---:|---:|
| 旧工作方式组 | 16 | 48 | 216 | 40 |
| 旧类型组 | 508 | 48 | 264 | 40 |
| 图像类型按钮 | 574 | 52 | 66 | 32 |
| 左开关 | 24 | 108 | 40 | 40 |
| 右开关 | 1216 | 108 | 40 | 40 |

`python3 scripts/check-ui-consistency.py` 退出 0，计数维持当前基线。此处暂按用户“出现新规格冲突先报告”停在窄窗尺寸裁定。窄窗已有两种明确口径：保留两栏各 256 和四段 8，1080 的中心即为 536；若中心必须为 464，需指定另外 72 的归属（保持边距、间距与左右等宽时，每栏 292）。1100 时按前一口径中心 556，符合 M83。以上是规格算术。WP1–3 尚未集成，09 A/B 新候选实测、60fps 动效、Xcode GUI 命令结果和聊天中心宽度动画选择均留在正式施工与停点 A。

### r1.2 开工裁定

用户裁定小于 1180 pt 的默认两栏各宽 256 pt。WP3 验收包含 1080 时默认中心 536、1100 时默认中心 556（M83），以及 1080 时双栏均拖到上限 344 后中心 360。拖宽上限为（窗口宽 − 392）/ 2。沿用 WP0 原图与已批准的停点 A。

### WP3 节点工作流英文标签的尺寸冲突

r1.2 规格提交 `0d73689e4ef20d87d716a0c1885f9317924b1304`。施工树保留 WP1–3 的在制改动。Quick、聊天、节点共用窄窗宽度计算；聊天中心选用已批准的端点更新。未改变聊天气泡高度、滚动、阅读和焦点算法。

- 组件：在外盘运行 `scripts/test-workbench.sh --no-parallel --filter 'responsiveDefaultsAndDragLimit|quickSidebarsStayOpenAcrossCategories|floatingChromeClearance|requestedWidthsSurvive|sidebarRebound|sidebarPlateHasOne'`，6 项通过。1080 默认双栏各 256，中心 536；1100 为 556；模拟请求超过上限，1080 双栏各夹至 344，中心 360。真实宿主日志另读到 Quick 与聊天在 1080 的中心 536。真实鼠标双侧拖宽尚待 Xcode GUI 与普通包验收。
- 规格冲突：WP0 英文普通包的 `baseline-expanded/en-dark-workflow.ax.txt` 读到 “Model nodes / Program nodes / Properties”。按 10 §1 保持这些标签，按 02 §3.2 移除对侧空位、项内边距各 8、字降至 12，以 SwiftUI 的 `NSHostingView.fittingSize` 测三种选中状态，全需 278 pt。256 pt 栏的标题行上限 = 256 − 4×2 − 28 − 8 = 212 pt；288 pt 栏上限 244 pt。余量分别为 −66、−34 pt。设计裁定前保留三页的现有可达入口。
- 备选：空间不足时保留选中页完整名称、另两项使用当前符号，三项均保留原全称帮助与辅助功能名称。13 pt 组件依次测得 169、185、154 pt。另一方案为保留当前页全称，用菜单切换三页。均待裁定。单纯缩短成 “Models / Programs / Properties” 在 12 pt 下仍需 213–215 pt。
- 全量预检 `scripts/test-workbench.sh` 有失败。单独复跑原聊天重生成宿主测试仍到达底部（距离 0），但最终消息 frame 未读到；保留待查。尚未用同版本的完整普通包验证，也未证明由本轮改动引起。没有将此次测量计为 I012 修复。
- 证据沿 WP0 同一外盘根，`measurements/narrow-workflow-tabs.swift` 和同名 `.txt`、`wp3-targeted.log`、`wp123-suite.log`、`wp3-existing-chat-replay-isolated.log`。本次只推送规格及记录。停点 A 的普通包、两页各 12 格图、60 fps 录屏、完整 A/B 和 GUI 测试回执仍待交付。桌面入口沿用原普通包。

### r1.3 标题行裁定

采用 02 §3.2 的通用紧凑标签页与图标。停点 A 加验英文节点工作流左栏的 256 和 288 pt，预检失败与 WP0 同条件对照。

### r1.3 普通包窄栏复核（停点 A 前）

设计修订 `9000cb047cea0dc5dc2ade307b46823edb9354c7`。本次 WP1–3 实现和测量目标固定于 `192616c83218813cdfc47f349b2826f2aaf9f16a`。普通 Release、Archive 和符号位于 WP0 证据根的 `stop-a/192616c83218813cdfc47f349b2826f2aaf9f16a/`，随包引擎清单 SHA-256 为 `24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564`。这次独立构建未推进桌面入口。普通包打开专属 Visual Studio 项目副本，采集 Quick 图像与节点工作流各 12 个组合以及窄窗、参数页；`captures/` 保留整窗 PNG 和对应 AX，`pairs/` 包含逐张参考图。机器读回简中、深色、14 pt，恢复到 Quick 音频并正常退出 QA。

- 在 1280 × 800、简中深色、13 pt 下，`measurements.tsv` 的 A/B 共有 99 个坐标或尺寸分量落在容差内，含图像模型块 272 × 52、真实参数行 40、数值框 64 × 28、标签轨道与项 28 / 24。M16 此处测的是实际开关的中心。动效原件 `captures/sidebar-open-close.mp4` 只录该窗口，ScreenCaptureKit 请求 60 Hz；`sidebar-open-close-samples.csv` 共 530 个完整回调，首末相隔 9.179 s，中位间隔 17.135 ms。该录制未作为图标逐帧位置或稳定 60 次呈现每秒的通过依据。
- 普通包真实拖动：1080 pt 默认两栏各 256、中心 536，双栏拖到上限后各 344、中心 360；1100 pt 默认中心 556。见 `compact.log` 和 `captures/en-dark-1080-*.json`。两档英文宽度都读到三项完整名称和悬停说明；三枚原生符号均正常显示。
- 规格待裁定：256 pt 栏从 4 pt 起始内边距、28 pt 开关、8 pt 间隔与 4 pt 末端内边距算出轨道可用 212 pt。分别选中 Model nodes、Program nodes 和 Properties 时真实轨道宽 205、220.5、190 pt。中项被选中时开关至轨道仅 4 pt，轨道右端越出玻璃边缘 0.5 pt。288 pt 栏的可用宽为 244 pt。证据是 `actual-compact-program.log`、`compact-sizes-native.png` 及其两张整窗原图。上一次组件提案没有给选中项加图标；r1.3 要求选中项同时保留图标与全称。
- 核查了 AppKit 的原生 15 pt 字号，自然布局宽为 cube 19、function 24、slider.horizontal.3 19 pt。组件对照中，保留 8 pt 内边距、按 15 × 15 方框等比显示符号时最宽项为 204 pt；保留原字号、仅把内边距退至 6.5 pt 时为 212 pt。详见 `sf-metrics.log`、`fit-component.log`。两项为供裁定的对照，普通包保留 r1.3。
- 预检对照：同一完整高度重生成方法在 WP0 `2d80d532` 单跑与全量均失败。滚动距离读为 0，末条底边仍落在视口底边下方 515.96 pt；WP0 的紧凑宿主也有未上报末条边框的情况。当前完整高度宿主在同一方法更早读不到该 UUID 的几何回调。两版失败表现的差异仍待隔离；未改聊天气泡、操作行、输入上限及内部滚动、高度或焦点机制。聊天中心使用授权的端点宽度。证据根的 `r13-wp0-default-suite.log`、`r13-wp0-isolated-replay.log` 与 `r13-192616c8-default-suite.log` 记录了两版。
- 顶部拖动宿主复跑记录为 `r13-192616c8-toprow.log`：Swift Testing 报告用例开始，进程退出码为 0，但未输出用例完成记录。本项未计通过。普通包直接切页的成功已单独记录。真实目标 `DUITests/WorkbenchGlassGeometryTests/testNativeSidebarAndNavigationGeometry` 尚待 Xcode 串行执行。
- 停点 A 仍开放。固定差分复核还指出类型选中动画、模式切换时导航后段淡入淡出、收栏内容淡出、工作流浮层随栏宽运动和音频栏标题的状态接线需收口；紧凑标签的切换动效和图标全程位置需由画面核验。需完成宿主回归和现有 Xcode GUI 目标的串行复验，再以同一最终普通候选重新核对受影响的图和测量。

<a id="glass-stop-a-r14"></a>
### 2026-12-02 · r1.4 停点 A 核验与英文动效反例

普通 Release 源码 `cdc10b173d4ae5806f17d8c9df674a30ca5b4b85`，规格修订 `15e123e5`。下文 E 为外盘 `D-Development/AgentTrials/D-UI-GLASS-01/run-20261201-r1.1-stop-a`，C 为 `E/r14/cdc10b173d4ae5806f17d8c9df674a30ca5b4b85`。普通包与归档分别在 `C/D.app`、`C/D.xcarchive`。资源 `24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564`。证据入口为 `C/review.html`。

- **普通窗口测量。** 同一普通包、1280 × 800、简体中文、深色、字号 13。09 表 A/B 共 99 个尺寸或位置读数均在容差内。98 个与规格值相同，关闭按钮左缘为 19（目标 20±2）；三个系统按钮的纵向中心都是 26。图像模型块为 272 × 52，宽、高、步数三条参数行各高 40，数值框各 64 × 28，步进器高 28，结果/历史的轨道和按钮高 28 / 24。全部期望值、实测值及偏差见 `C/measurements.tsv`；额外的窄窗和命名菜单检查见 `C/geometry-readback.json`。
- **两侧展开的窄窗。** 1100 pt 时两栏各 256、中心 556。1080 pt 时两栏各 256、中心 536；在同一 1080 pt 窗口把两个开关分别拖到上限后，两栏各 344、中心 360。Xcode GUI 与普通包均做了真实拖动。
- **英文紧凑页签。** 下表每格为轨道宽 / 开关至轨道净距，单位 pt。三项均高 24，未选中按钮宽 31，保留完整的英文 AX 名称和悬停说明。端点测量保留原始 AX 读回，并将窗口放宽 1 pt 再还原以刷新动画后的 AX 坐标；图标使用规格指定的 SF Symbols。原图及端点见 `C/english-tabs.tsv` 和 `C/captures/en-dark-workflow-{256,288}-*.png`。

| 栏宽 | Model nodes | Program nodes | Properties |
|---|---:|---:|---:|
| 256 | 188 / 20 | 203.5 / 12.5 | 173 / 27.5 |
| 288 | 188 / 36 | 203.5 / 28.5 | 173 / 43.5 |

- **画面和动效。** 快速生成 · 图像与节点工作流各 12 张原图（两种语言、两种外观、双侧展开/只收左栏/双侧收起）。`C/pairs` 供与原稿并排阅读。QA 项目画布为空，图像记录的是选择工作流的真实状态。音频左栏标题为“设置”。`C/captures/sidebar-open-close.mp4` 为 ScreenCaptureKit 原始 2× 窗口采集，542 帧；同内容的 `sidebar-open-close-60fps.mp4` 按固定 60 帧/秒播放，9.4 秒。原始画面两侧开关中心最大可测位移均为 0 pt。玻璃展开时高度先变，宽度稍后；收起顺序相反。内容收起时淡出，展开就位后淡入。`motion-summary.json` 与 `motion-tracks.tsv` 留在同一 captures 目录。另见 `navigation-and-workflow.mp4`：类型选中块及工作方式选中块经过中间位置，导航后段淡入淡出，右下画布工具随右栏移动。
- **菜单与宿主。** 修复画布换窗口后未向同一窗口的导航发布命令的问题；旧视图只能撤销自己发布的命令。普通包直接冷开命名 QA 后，实际点开中英工作流菜单，读出了可操作项与保存状态；用项目文件锁核对所属进程。`C/owner-cold.log`、`C/english-menu.log`。此前中间包 `f5a097ae` 的静态占位和失败画面保留作反例。
- **聊天隔离对照。** 同一测试 `ChatDynamicBottomHostingTests.testReplayedSiblingFollowsCompletedStreamWithoutChangingHistory` 在中心宽度端点更新开启和临时关闭时，均在读取末条消息边框的同一断言失败。WP0 在同一方法取得边框后因位置不符失败。按用户裁定，保留聊天中心直接更新到目标宽度、侧栏玻璃正常变形。两次原始结果为 `E/r14/endpoint-{on,off}.log`，对照差分为 `E/r14/endpoint-off.diff`。此项与 I012 一同保持开放。

- **具名项目的另一条既有反例。** 在 WP0 普通包 `66301163` 和本次普通包，直接用 ⌘O 打开同一专属项目，均能进入画布并取得工作流菜单。若先发送 Finder 打开文件事件、重开窗口，确认此时仅持有快速生成项目锁，再从 ⌘O 打开同一命名项目，两个版本均出现画布持续显示“正在读取项目工作流…”。WP0 在设置打开前便已显示等待；本版关闭设置后仍然等待。两版均核实进程持有正确命名项目锁。这里连画布控制器都还没有公开，区别于已修的“画布可操作但顶栏无菜单”。`C/standard-cdc/`、`C/baseline-cmd-o-settled.txt`、`C/transfer-cdc-ready.log`、`C/transfer-wp0-explicit-workflow-settled.txt` 可对照。最小定位点为 `WorkflowHostView.swift` 的按项目实例打开任务和 `ProjectSession.openWorkflow()` 的首次进入条件；直接从 Finder 冷开该 QA 已取得完整测量。此反例保留。
- **Xcode GUI。** 用户完成系统认证后，`DUITests.WorkbenchGlassGeometryTests.testNativeSidebarAndNavigationGeometry` 在生产源码相同的 Debug 测试宿主上通过，1 项、0 失败、34.982 秒。命令如下，E 同上，P 为既有 12 月 1 日模型文件收口证据根，SP 为既有 `run-20261020-01` 依赖缓存根。结果为 `E/r14/gui/check6.xcresult`。另用普通 Release 作上述真实菜单、拖动与截图验收。原生宿主定向回归（含八种画布恢复组合、原生拖动和收栏期间的输入/焦点保护）为 `E/r14/host-4.log`，4 项全数完成。

```sh
xcodebuild -workspace D.xcworkspace -scheme D -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$E/r14/gui/DerivedData" \
  -clonedSourcePackagesDirPath "$SP/packages" -packageCachePath "$SP/package-cache" \
  -onlyUsePackageVersionsFromResolvedFile -disableAutomaticPackageResolution -skipPackageUpdates \
  -parallel-testing-enabled NO -only-testing:DUITests/WorkbenchGlassGeometryTests \
  -xcconfig /Volumes/CodexProjects/Codex/D-Development/Configuration/DevelopmentSigning.xcconfig \
  "D_DEVELOPMENT_RESOURCES=$P/resources-final" -resultBundlePath "$E/r14/gui/check6.xcresult" test
```

英文紧凑栏的专门录屏 `C/captures/english-compact-tabs.mp4` 捕获到 288 pt 三种选中态之间过渡时两份全称短暂叠印。六个端点尺寸准确。本候选作为动态反例；最终交审取后续同版复验。

<a id="glass-stop-a-final"></a>
### 2026-12-02 · r1.4 停点 A 交付

审阅包生产源码 `19cb9425271335380c1d73a411f1708b71f8513c`。以下 C 为 `E/r14/19cb9425271335380c1d73a411f1708b71f8513c`，E 为本任务的 `AgentTrials/D-UI-GLASS-01/run-20261201-r1.1-stop-a`。普通开发签名 Release 位于 `C/D.app`，对应 `C/D.xcarchive` 和包内 dSYM。实际引擎清单 SHA-256 为 `24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564`。构建扫描 54,500 个文件并通过零模型权重门禁，归档后的普通包通过深度签名验证。桌面入口仍供日用；审阅入口为 `C/review.html`。

**英文紧凑标签。** 规格所列 11 个 SF Symbols 在本机均可取得。静态测量单位为 pt，每格依次为轨道宽、开关至轨道的净距。六张实图及各标签的完整辅助功能名称和悬停文字留在 `C/captures`。

| 栏宽 | Model nodes | Program nodes | Properties |
|---:|---:|---:|---:|
| 256 | 188 / 20 | 204 / 12 | 173 / 28 |
| 288 | 188 / 36 | 204 / 28 | 173 / 44 |

**隔离对照。** 聊天中心宽度端点开、关在同一条重生成宿主断言得到相同的末条边框缺失。按裁定保留聊天端点更新，与 I012 并列留存。直接点击、顶部拖窗、1080 双侧拖宽和工作流菜单在现有 Xcode 目标串行通过，2 个用例、0 失败、62.539 秒，其中英文冷开后三个标签逐一点击，耗时 25.076 秒。执行命令同上段，将输出替换为 `E/r14/gui/check13.xcresult`。旧宿主用例已按实际栏宽、150 ms 淡出和新的模式入口更新；保持同一编辑器、输入法与 Undo/Redo 归属的定向断言见 `E/r14/updated-hosts-1.log` 和 `updated-undo-3.log`。实际按钮命中另由上述 Xcode 目标与普通包操作验证。

**英文切页的逐帧复核。** 同版普通包中从中文切到英文，在 288 pt 节点栏连续切换三次。独立复核覆盖原片 642 帧。三个全称随选中底移动，未见新旧文字叠印。Program nodes 切到 Properties 时，左端 cube 的笔画保持 12–13 px，前一版一度只剩 8 px。返回 Model nodes 时，3.918333 秒的末字在 x245，选中底右缘在 x254，轨道右缘在 x256。按住、松开时，选中底依次为 118、114、118 pt。实际按钮负责点击、键盘、旁白与系统悬停说明。轨道内图文共用单帧坐标，图标在动画中也保留外侧内边距。原片及对照见 `C/captures/english-compact-tabs.mp4` 与 `C/compact-transition-controls.json`。

**窄窗空画布的既有缺陷。** 在 1100 × 700 的英文窗口，空画布提示受左栏遮挡。在普通基线 `66301163` 和本候选分别打开同一个专属项目，标题与说明的窗口坐标相同；1280 × 800 下可读。基线原图与元素边框见 `C/wp0-empty-comparison/captures/wp0-empty-1100.{png,json}`，本候选见 `C/captures/en-dark-workflow-256-models.{png,json}`。后续检查 `WorkflowGraphSurface.swift` 中画布空状态相对于可见操作区的定位。此次停点保留该证据。

**A/B 数值与实图。** 在 1280 × 800、1× 显示、简中深色、13 pt 的普通窗口读得 99 项几何数值，86 项无偏差，10 项相差 0.5 pt、3 项相差 1 pt，均在对应容差内。三个系统按钮的纵向中心均为 26 pt，关闭按钮左缘为 19 pt。左右栏在 1100 pt 窗口各宽 256、中心 556；1080 pt 窗口实测 256 / 536 / 256，两侧各自拖到上限后为 344 / 360 / 344。模型块 272 × 52、参数行 40、数值框 64 × 28、步进器高 28、轨道与页项高 28 / 24。逐个元素的期望值、实测值、差值见 `C/measurements.tsv`，`C/geometry-readback.json` 记录屏幕读回与截图摘要。中英 × 深浅 × 三种侧栏状态在快速生成图像与节点工作流分别实拍，共 24 张；每张均有并排参考图。固定候选的菜单、音频页标题，以及额外的已命名英文模板画布见同一审阅页。

**动效。** 开合原片以 60 Hz 请求采集，系统实际交付 547 帧及原时间戳；固定 60 fps 审阅版为 570 帧、9.50 秒。两侧开关图标中心的最大可测位移皆为 0 pt。收栏时“图像生成”笔画对比度从 198.6 经 122.6 降至 0；展开时 2.935 秒的玻璃已就位，文字对比度仍为 0，到 3.125 秒恢复至 197.4（灰度范围 0–255）。原片可区分展开时先变高度、收起时先变宽度；`C/captures/motion-summary.json` 记录了逐段识别范围和未能可靠识别边缘的帧。另段原片中，图像切到视频时选中块左缘经过 x621、638、660、679；导航后段在工作方式切换时两组字形亮度反向变化。右栏运动中，右下手形图标左缘与玻璃左缘的间距保持在 85–86 pt，运行条约移动一半距离。见 `C/navigation-frame-review.json`。两段录屏分别用于核查设计动效，应用呈现性能仍归 I017。

**与 WP0 的预检差异。** 全量运行取 `c51d5d00`，随后只改英文紧凑轨道装饰和对应 GUI 测试。全量模型库 168 项通过；UI 的 Swift Testing 部分 803 项、48 条断言问题。38 条直接匹配旧全量；另五个方法在相同夹具下分别用 WP0 和最终源码重跑，10 条失败逐条相同。额外的跨模式编辑器 Undo 宿主在最终版通过。UI XCTest 的一个聊天边框失败见隔离对照，另一个需要键窗口的测试跳过。旧菜单组件单跑在基线与此轮都只有开始记录，未取得终态；普通 App 中英菜单另有直接操作证据。业务 1,285 项中五条断言涉及原请求 seed、失联知识文件、非整数音频采样率和旧迁移测试。五条均有 WP0 同断言记录；迁移测试补齐夹具目录后在 WP0 实跑到第 345 行，同样期待旧值 19，而已有格式版本为 20。详见 `C/preflight-comparison.json`、`C/schema-wp0.log` 和关联日志。六项本地化静态计数均为零。完整历史预检仍有上述失败。审阅入口为 `C/review.html`，可携带包为 `C/D-Glass-Stop-A-r1.4.zip`。

<a id="glass-stop-b"></a>
### 2026-12-02 · 停点 A 通过，WP4–WP6 与停点 B

用户接纳停点 A。停点 B 沿用 A 的本地审阅页格式，五种界面每种四个语言／外观组合，逐张附对应参考；C、D、E 表逐项列期望、实测与偏差，另附输入框向上长高与材料条真实拖动重排的录像。WP7 增加 1100 × 700 英文空画布截图，提示按中间可见操作区居中。WP8 菜单调整限样式与定位，菜单项、顺序、分组和层级沿用届时代码，层级调整另行立项。具名项目打开后画布持续读取已单独登记到 CURRENT_ACTIONS；聊天重生成宿主断言与 I012 并列，均不阻塞停点 B。

**开工规格核对，待设计裁定。** 对象为停点 A 的同线交付 `af41841a`。以下为落点与尺寸对照，不计入停点 B 普通 App 验收。

| 范围 | 规格与实际条件 | 建议及替代 |
|---|---|---|
| WP4 图像作品工具条，03 §4、02 §3.1、10 §4 | 停点 A 已验证两栏拖宽后中心可为 360 pt。用规格的九枚 28 pt 按钮、13/12 pt 系统等宽数字、原内边距和间距搭建独立 SwiftUI 布局。在 13 pt 字号、“1 / 1”时，100% 为 382 × 36，1200% 为 390 × 36，分别超出 22、30 pt。10 §4 要求不换行。1280 默认布局中的 C 表数值可满足。 | 建议按实际宽度判断，仅放不下时按整组排成两行，上行结果切换和缩放、下行结果操作，每行居中、行间 8 pt，最低一行底距输入框仍为 12 pt；保留 28 pt 按钮。备选为窄时仅工具条横向滚动，维持一行。 |
| WP5 音频结果菜单，04 §3、07 §1、08 音频 | 当前 `QuickGenerationView.audioStage` 的“更多”依次为保存到项目资产库、导出、带到工作流。`saveAudio` 将所选资产设为当前项目已收藏，是独立操作。04 指定工具条直接导出、带到工作流，更多展示重新生成；照该清单替换会丢失前者。 | 建议保留现有菜单三项和次序，在末尾按原条件追加重新生成；同时保留 04 指定的直接按钮。备选为保留原菜单不动，把重新生成留在现有结果详情。 |
| WP6 单次生成标题，05 §2.1、07 §1 | 当前 `DualWorkbenchView.singleTextActions` 有独立的新对话按钮；它在当前归属下创建对话并切回。现有文字工作区菜单只切回已有对话。05 要求单次生成标题仅保留更多。 | 建议标题只留更多，在现有“切回对话”之后追加“新对话”，沿用会话、临时工作区、保存状态和项目切换检查。备选为保留原有独立新对话按钮。 |
| WP6 聊天输入区图标，01 §7 与 05 §2.4 | 通用规格给 32 pt 按钮内的图标 15 pt；聊天输入区单独标了麦克风 16 pt、发送 15 pt、停止 13 pt，按钮本身都是 32 pt。 | 建议以各页明确标注的图标尺寸为准，未单列时采用通用规格；备选为这三枚统一 15 pt。 |

原始测量在外盘 `D-Development/AgentTrials/D-UI-GLASS-01/run-20261202-stop-b/preflight/toolbar-fit.{swift,txt}`；`toolbar-minimum.{swift,txt}` 保留系统字体字宽与算式。材料条的必填空位按 03 §5.4 计入一行，可选空材料不占位；原有只重试保存、按请求重试、准备与校验条件沿用各自消费者。规则编辑器没有专用占位正文，按 10 的既有文案约束保留现状。停点 A 产品与桌面入口保持可用。

### 停点 B 采用规格 r1.5

用户已裁定四项开工问题。图像工具条按中间列减 24 pt 的实际可用宽度换整组，固定百分比和计数占宽。音频更多保留原三项，在分隔线后追加既有重试。单次生成保留标题上的新对话按钮。聊天输入区的图标按页面标注。停点 B 的审阅页增加 360 pt 中间列的实图及同宽 100% / 1200% 对照。菜单层级整体调整另行立项。

**WP6 富文本规格与写入范围核对。** 05 §2.2 指定代码块与表格圆角均为 10 pt、底色 F.block。原渲染器在 CodeBlockView、TableView 中分别固定 20、12 pt；现有公共配置没有逐块圆角或表格整体底色。试装提交 `e1a30f0d` 在固定 Markdown 渲染器的两个配置文件和两个视图中加入外观参数（+10/−6），保留原默认值，D 的界面消费者传入设计值。这四个 Vendor 路径未列入任务单允许路径，试装尚未推送或接纳为候选。交用户裁定扩四个文件，或按原范围保留这两处原样式。现有渲染器、聊天选择、焦点与滚动机制沿用。普通过程包 `eff28acc` 已为 360 pt 两行及同宽两档缩放取得实测；材料排序首次拖动后两项顺序没有改变，修后须用普通包重新核对。停点 B 仍待同版验收。

### 停点 B 采用规格 r1.6

12 月 2 日补丁原样应用到六份设计文件。03 §4.2 取代 r1.5 的音频菜单约定。结果菜单、单次生成和结果详情复用同一项目收藏操作；工具条尺寸沿用 M36。停点 B 增加三张实际菜单、一张单次生成按钮行及图像收藏后在资料库定位的录像。


<a id="glass-stop-b-r16"></a>
### 停点 B · r1.6 普通候选与实测

生产提交 `b3512b76dfe5845cc07ee03c22bb319a13a58793`。下文 E 指外盘 `D-Development/AgentTrials/D-UI-GLASS-01/run-20261202-stop-b`，C 指 E 下以完整生产提交命名的目录。普通候选为 `C/D.app`，完整归档为 `C/D.xcarchive`。Release、开发签名、沙盒、七个随包引擎与零第三方权重由 `C/build/build-report.json` 记录，资源摘要为 `24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564`。停点 A 候选和 12 月 1 日日用入口分别保留。

- **审阅入口**为 `C/stop-b-review/review.html`。可携带包为 `C/D-Glass-Stop-B-r1.6.zip`。20 张主图覆盖快速生成图像、视频、音频、对话与单次生成，每页各用中英文深浅四张原图与参考图并排。另有 3 张窄窗工具条、3 张结果菜单和 1 张单次生成操作行。截取窗口的 PID、可执行文件与每张图片摘要见 `C/stop-b-review-receipt.json`。演示沿用专属项目的已有真实结果与会话，历史标题、输入与作品按保存内容显示。
- **结果操作**。三种媒体的“更多”都实测到五项和两条分隔线，顺序与 03 §4.2 相符。重新生成沿用原条件，三份已成功的结果上均置灰；导出显示 ⇧⌘E。单次结果四个按钮从左到右为查看、保存到项目资产库、带结果到工作流、导出。工具条、单次卡片与详情每项都传入被点击的结果引用；异步完成时再核项目与当前显示位置。实际通过菜单保存之前未收藏的图像，在资料库看到同名结果并读回同一资产 ID。见 `E/captures/saved-image-membership.json` 和 `saved-image-library-row.json`。组件另验重复收藏、组织保存重试与冷开。视频、音频与单次结果未分别再做一次收藏写入。
- **测量与动效**。九个普通窗口状态读取辅助功能 frame，减去窗口原点。C/D/E 共 78 个读数，77 个差值为 0，聊天标题中线为 640.25 pt，较标注右移 0.25 pt（容差 ±0.5）。414 pt 中间列一行实宽 390；360 pt 中间列分两行，宽 256／126、行距 8、距输入框 12。100% 与 1200% 的总宽差为 0。详见 `C/stop-b-review/measurements.tsv` 和 `E/gui/native-*.json`。输入框由 118 增到 213 pt 并保持底边，材料拖动松开前后两项 ID 次序对调。长高、排序、收藏入库录像保留原帧时戳，60 Hz 采集请求分别取得 785、893、1090 帧。三段位于审阅页“操作录像”。
- **验证层级**。最终产品的七项定向组件测试通过，见 `C/component.log`；本地化六项计数为零，正式资源与停点 A 一致。Xcode 现有目标的 `build-for-testing` 通过。实跑使用 `xcodebuild test-without-building -xctestrun <stop-b-material.xctestrun> -destination 'platform=macOS,arch=arm64' -only-testing:DUITests/WorkbenchGlassStopBTests/testOrdinaryCandidateScene -parallel-testing-enabled NO -resultBundlePath <E/gui/material.xcresult>`。12:41 本机再次出现 Enable UI Automation 系统认证，runner 初始化超时，执行 0 项。命令及完整错误见 `E/gui/material.log`。下次在有效认证窗口完成系统确认后，同一候选可串行重跑九个场景。上述普通窗口实测与 XCTest 分别登记。
- **富文本保留差异**。代码块与表格仍沿用固定渲染器的 20／12 pt 圆角和原底色，05 §2.2 要求的 10 pt／F.block 尚未交付。四文件试装在 `69fc44bc` 撤净，最终 Vendor 树与停点 A 相同。确需改动的外观配置与试装差分保存在 `E/preflight/wp6-renderer-scope.patch`，由用户决定扩入四文件或保留现状。
- **深浅切换对照**。同一具名图像项目先以深色打开，再切换浅色。停点 A 与 B 的结果栏空白处在同一窗口坐标 (1100,550) 均为 RGB (106,108,104)，深色字较难辨认。以浅色冷开 B 得到 (243,246,240)，标签可读。独立对照也观察到反向切换时右栏偏浅。两版原图在审阅页末尾并排，现场与冷开各自留存于 `E/preflight/panel-appearance`、`live-change` 与 `cold-light`。五类主图已由非实施者逐图审阅。此既有外观切换问题仍开放，后续可在同一具名项目中分别核右侧玻璃与保留内容的外观更新。
- **I012 回归**。停点 A 与 B 使用同一七条消息的合成项目、英文 1280 × 800、旁白关闭、左栏开右栏收、消息历史滚动条在 1。A 的 Scroll Up 超时，正常退出失败；在 B 的同一辅助功能滚动区执行同一动作，读回 0.0808569454，用时 1.292 秒，键盘焦点保留且正常退出。前后 `quick-chat.json` SHA256 均为 `44ba915b6f5c24be6eb3c0073fdabc18504f8edc80f814f11bdf5197175d8eab`。一次对照未复现卡死，不足以关闭 I012；旁白查找未取得合格查找记录。原始结果在 `E/preflight/i012-before-result.json`、`i012-cua-result.json`。最后一个演示窗口恢复简中、深色、14 pt，正常退出。
- **交付核对**。普通包和 Archive 的包内源码一致。审阅页 111 个本地链接、27 张精选图的摘要及三段视频已核，实际渲染见 `E/preflight/review-render.png`。ZIP 完整性通过，SHA256 为 `5ccd0915d6529aa4af047ceb700202fab56426674cf24266a399f2f00ab68251`。WP7–WP9 留在停点 B 确认之后。


### r1.7 · 停点 B 分步确认与 WP7

设计方已核停点 B 的实现及 C/D/E 78 项读数；用户回到 Mac 后补看 r1.6 封存的原图，视觉接纳单列。现获准执行节点工作流 WP7、补11及 05 §2.2 的四文件外观增补。九个停点 B GUI 场景与 WP7 场景待用户在场时串行执行。WP9 补三种结果的入库实写。I012 保持开放。停点 B 归档与审阅包沿用历史路径。


<a id="glass-wp7-r17-native"></a>
### r1.7 · WP7 普通候选与规格待定项

生产源码 `4b230964e8e7bf5e1355189e078f7016e146f1d8`。本节 R 为 `D-Development/AgentTrials/D-UI-GLASS-01/run-20261202-r17-wp7`，H 为该生产 SHA。普通 Release 和带双架构符号的 Archive 在 `R/H/D.app`、`R/H/D.xcarchive`。两处包内源码相同，引擎清单为 `24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564`。深度签名已核，打包门禁扫描 54,500 个文件。桌面入口保留日用版本。本轮操作独立命名项目，未发起模型生成。

- **富文本。** 四个获准的渲染器路径、原默认值和升级重放方法见 [Vendor 登记](../../../Vendor/README.md)。D 为代码块和整张表格传入 10 pt、F.block。用同一普通包冷开专属 Rich Text 项目，分别显示中英样例消息，深浅各拍一张。实图及 05 §2.2 参考见 `R/offline-review-H/review.html` 的“代码与表格”。
- **补11。** 原因在 D 自有侧栏材质宿主对外观变化的更新。现在仅以生效外观更新玻璃底板，内容宿主保持原身份。Visual Studio 同一窗口坐标 (1100,550) 的 RGB：深切浅与浅色冷开均为 (242,247,240)，浅切深与深色冷开均为 (21,29,27)。两组独立截图和窗口/屏幕读数在 `R/panels/H`。
- **节点工作流。** 工作流名称、保存状态与重试在顶栏，选中节点显示操作胶囊；人工筛选的编辑与操作分别进入属性和更多菜单。运行条、手形与缩放、容器路径和节点准备沿用原命令。普通界面进入具名容器，在专属项目实际制造写入失败后，恢复写权限并从原位重试，关闭、冷开确认重试已消失。源代码核对 08 的 13 组节点操作；逐动作完整验收仍属 WP9。
- **F 表。** 单位 pt。M60 导航后段 (559,12,232,28)，横向差 +0.5。M61 重试 28×28，间距 2，总宽 232。M62 运行条高 44、底 784、中线 640。M63 手形 36×36、缩放高 36、间距 8、右 968、底 780。M64 操作栏高 36，在 50%、100%、200% 缩放时距卡片均为 8，左缘差分别为 −0.5、0、0；靠近下边界时实际翻到上方，间距 8。M65 容器路径 (312,60)，高 36。M66 四个端口实画直径 10、圆心对卡边偏差 0；像素轮廓与源码 18 pt 连续圆角一致，单张 1 倍截图不能唯一反推出半径。见 `R/measurements/dglass-r17-offline-4b230964.md` 和 `R/preflight/workflow-zoom-readback.json`。
- **1100 × 700 英文空画布。** 两侧各 256，可见中栏宽 556。图标、标题、说明在图上的联合中心为 (550,372)，左右各留 126，上下各留 256。改变抗锯齿阈值后中心差不超过 0.5 pt。系统辅助功能整组带不可见内边距，中心纵向 +6.5 pt，整组仍在操作区内。图见 `R/native-H/en-dark-empty.png`，原始截线、阈值和外框在 `R/measurements`。
- **右栏三项待裁定（06 §8）。** ① 图像、视频当前可用 S/M/L 选择缩略图大小，与固定两列冲突。建议栏内两列，展开后保留三档。② 256/288 pt 栏若六项等宽、左右内距 8，英文每项文字可用宽仅约 23.3/28.7；“Images”实宽约 43.7。建议窄栏选中项显示全称和图标，其余显示图标；确认后一起落实该排的 28/24 pt 轨道和页项，现行排法仍为 36/34。③ 现行第二排是项目名称与筛选整理菜单；规格写作位置选择器。建议保留现有两项及清除定位的能力。在用户裁定前保留这三处现行入口。
- **验证分层。** 组件筛选为 `WorkbenchChildPanelTests|WorkflowApprovedLayoutTests|WorkflowCanvasViewportHostingTests`。27 项中的 3 个测试报 7 条断言，已在 WP0 查到对应失败：两条既有文案各两种语言、两次滚轮事件所属窗口、一项宿主无法成为 key window。逐条对照在 `R/preflight/components-wp0-comparison.json`。六项语言护栏均为零。普通 Release 实拍、组件与 XCUITest 分开登记。现有 Xcode 目标已按 `R/native/wp7-build-gui.py H` 内的命令串行 `build-for-testing`，结果为 TEST BUILD SUCCEEDED（完整命令见 `R/preflight/gui-build-for-testing.log` 首行）。用户在 Mac 后串行运行停点 B 九场及 WP7 的 idle/selected/inside-container/save-failed/empty-en；本轮未触发系统认证。I012 继续开放。WP9 尚需视频、音频、单次生成的真实收藏写入并在项目资产库读回。
- **审阅入口。** `R/offline-review-H/review.html` 与 `review.zip` 含同版实图、设计参考、F 表和注明来源的历史 C/D/E 表。停点 B r1.6 原 ZIP 再次核得 `5ccd0915d6529aa4af047ceb700202fab56426674cf24266a399f2f00ab68251`。用户视觉接纳另外登记。


### r1.8 · WP7 右栏裁定与 WP8、WP9

已应用设计方对 06 §8 的修订。栏内固定两列，完整资产视图保留三档；六类使用等分全称或紧凑标签；项目名、当前定位、清除与筛选整理保留原命令。WP8 按 07 调整外观和定位，菜单内容、顺序和分组沿用现行代码。停点 B 与 WP7 实图待用户补看；需认证的九场及五场待用户在场时串行运行。

<a id="glass-r18-wp89"></a>
### r1.8 · 普通候选与 WP8／WP9 读回（2026-12-02）

从施工线 `73510e28648fc03b0f7cc8c2539b82ead5690e29` 接续。设计修订提交为 `9b0e8f8c24fa3f7b2dedf2fe7474e7789522506f`。以下 R 为 `D-Development/AgentTrials/D-UI-GLASS-01/run-20261202-r18-wp89`，P 为生产提交 `36f470a17498e11e97ddff7a44b8ab892ab5a40a`。普通包在 `R/P/D.app`，同目录保留完整 `D.xcarchive`。两者包内身份一致，引擎资源为 `24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564`。已核 deep/strict 签名、沙盒、双架构、dSYM UUID，并检查包内没有第三方模型权重、测试注入或诊断残留。`R/preflight/final-package.json` 保存原始结果。
- **WP7 右栏。** 栏内两列，完整视图保留三档。第二行沿用项目名／定位、清除和筛选整理。按两种语言、两种宽度、六个选中项实际切换 24 次。288 pt 栏可用 272 pt，中文等分全称，英文紧凑显示。256 pt 栏可用 240 pt，简中六种及英文 All、Text 实读 28/24 pt；英文 Images、Video、Audio、Other 回退既有 36/34 pt 标签。Images 按规格需约 251.8 pt，待裁定收窄未选中项的内边距或借用栏内两侧留白。坐标见 `R/measurements/resource-tabs.json`。
- **WP8。** 菜单沿用原命令、顺序和分组，调整外框、行距、勾选、高亮及位置翻转。三个媒体结果菜单在各自独立窗口中均可用一次 Esc 关闭，详情可进入和退出。设置实读 920 × 660 pt，导航 196 pt、行高 32 pt。过程包 `5831de1f` 从语言切回外观后打不开主题菜单；P 同一步骤首次按下即读到三项并可选择。启动恢复入口共用设置尺寸和关闭门禁，此异常入口仅核源码。菜单、模型与资料弹窗、设置的中英深浅图和 07 读数同在 `R/review-P/review.html`。
- **两处菜单边界。** 先按方向键高亮第二行，再用辅助功能按第一行时，子菜单内容正确，父行高亮仍留在第二行；纯方向键操作另留四张对照图。原激活逻辑在本轮起点已存在。八处 `workbenchPopover` 为居中 560 × 520 pt 弹窗，原调用没有锚点。待确认保留 §6 或逐处指定 §5 的触发锚点，位置见 `R/preflight/independent-source-review.md`。
- **运行与收藏。** 四种快速生成各成功一次，另完成一次聊天和四节点模板的文字确认。Klein Q8 初次使用 QA 的两张 JPEG 得到参考 PNG 错误，原文件和冻结请求均保留；同型号、相同尺寸与步数以无参考图的新请求完成。视频用 Wan 2.1，音频用 Magenta Realtime 2，单次与聊天用 Qwen3.5-9B。按引用核对了输出文件摘要。另用历史结果实测收藏，视频、音频、文字的项目成员数分别为 0→1、8→9、7→8；均换进程冷开，读到同一项资产。详见 `R/preflight/wp9-summary.json` 及 `R/writes/`。
- **I012 与认证。** 同一七消息历史的摘要保持一致，旁白关闭。滚动条由 1 读至 0，滚动调用同时返回 AX 错误 −25204，具名普通实例正常退出。本次未取得合格的旁白 Find。I012 继续开放。按用户决定，本轮未触发 Xcode UI Automation 系统认证。停点 B 九场和 WP7 五场待用户在场后串行运行。Finder 再用 ⌘O 与聊天重生成宿主继续分别登记。
- **实图和几何。** 同一普通包的 8 个主界面 × 中英 × 深浅共 32 格逐图复核。窗口 1100 × 700、收栏、本地背景、实色面板另有原图，系统实际开启降低透明度、增强对比度后分别取图并恢复。独立审图还观察到英文工作流左侧分类 Video 在初始位置只露出一部分。A–G 在不同场景取得 617 笔容差内读数，另 8 笔记录轮廓观察。07 的 56 笔中，50 笔在容差内，6 笔菜单圆角仅能给出图像范围。逐笔值与容差见 `R/measurements/A-G.tsv` 和 `G-07.tsv`。
- **动作录像。** 同版 1280 × 800 原始采集 490 帧，首末时间戳相距 10.506667 秒；在能识别图标的帧中，两侧开关中心最大位移均为 0 pt。宽、高首个变化的源帧时间区间、不能可靠划定轮廓的帧数与 60 fps 播放版见 `R/motion-final/` 及审阅页。实际帧时间与播放时间轴分别保留。
- **全量测试。** 六项语言护栏均为零。最终组件日志明确报告 10 条失败断言，均查到相同 WP0 对照；另一个 `contextMenuRoutesControlClickAndPreservesOrdinaryClick` 只留下开始记录。全量脚本未通过，不能由普通包的菜单实操推定该测试已结束。按目标列出的通过、失败、跳过及对应日志行号见 `R/preflight/final-suite-review.md`。
- **08 逐行结果。** 原表 85 行加 11 行增补，共 96 行。17 行的细项均有直接操作证据，51 行有部分动作得到直接验证，28 行仍缺同一入口的直接证据。细分 410 个操作，有 143 个直接验证、52 个仅看到界面、22 个仅核源码、41 个依赖专属条件、152 个未验。表内逐项标出候选版本；停点 A／B／WP7 沿用记录与 P 的实测分别登记。原生窗口这次实际关闭，系统“创作”菜单进入运行设置，单次生成标题新建对话后恢复原选择，聊天预设和回答规则菜单均从可见左栏进入。回答格式展开和最小化往返未取得完整读回。各行见 `R/coverage/08-rows.md`、`08-actions.tsv`；28 行的触发条件、已查证据和缺口见 `R/preflight/08-row-gaps.md`。
- **审阅包。** `R/review-P/review.html` 可打开实图和对应设计图、07 逐笔读数、开合原片及逐帧时序。离线包位于 `R/review-P.zip`，SHA-256 `25b64f3c59ac1a52b5b41a9cbc941a41ff28e0bf2489712c3a7daacff1371828`。已验证 124 张原图、516 个本地引用、ZIP 完整性，并在浏览器实际渲染。原停点 B 和 WP7 审阅包原样保留。本轮专属测试实例已正常退出，桌面日用入口仍指向 `CurrentD/Dec1-Final-66301163/D.app`。

<a id="glass-r19-start"></a>
### 下一批第 0 段 · 原生权限预检（2026-12-02）

下表证据均在 `D-Development/AgentTrials/D-UI-GLASS-01/run-20261202-r19-closeout`（R19）。macOS 26.6.2（25G83），Apple Silicon，Xcode 27.2（27B52）。施工线 `850189ea`，普通候选生产 `36f470a17498e11e97ddff7a44b8ab892ab5a40a`，专属项目均为新副本。

| 能力 | 进程与验证动作 | 本版结果／证据 |
|---|---|---|
| XCUITest | 用户在本机选择 A；读取 automationmodetool 的策略，再由 xcodebuild 和 DUITests-Runner 对普通 D 执行停点 B 的 material 场景 | 系统读回启用自动化无须本人认证；用例运行 8.192 秒，1 项、0 失败。测试候选正常退出。见 `preflight/automation-mode-after-A.txt`、`tests/permission-material.{json,log,xcresult}` |
| 截屏与录屏 | screencapture 仅截目标窗口；用现有 record-r13 通过 ScreenCaptureKit 对同一窗口录两秒 | PNG、MP4 和逐帧时间戳齐全；本次未见 −3811。见 `preflight/window-check.json`、`permission-window.csv` |
| 辅助功能 | AX 读取具名窗口的 workbench-entry-quick；向经前台进程、窗口身份核对的窗口发 Esc | 已读到控件，按键成功发出；未涉及用户窗口。见同一 window-check 回执 |
| 系统外观 | osascript 使用 System Events 切换外观并读回 | 深→浅→深，自动切换设置前后均为 1。见 `preflight/system-events.json` |
| 签名与钥匙串 | codesign 用现有 Apple Development 密钥签本轮小型独立 App 并严格复验 | 本次成功；最终产品 Archive 的门禁另验。见 `preflight/keychain.log` |
| 外接盘 | Python 在本轮目录新建、fsync、同卷改名、读回匹配，再移除临时文件 | 成功，见 `preflight/volume.json`。开工可用外盘 331 GiB、内盘 22 GiB |

旧事件区分：12 月 2 日停点 A、B 曾遇 Enable UI Automation，停点 B 原 material 日志为启用超时、执行 0 项。历史 AX 的 −25211 与截屏流 −3811 属于不同链；窗口已关闭时的 −3811 也不等于拒绝录屏。本次只使用正常测试所需的权限，沿用语音、麦克风及发行账号的原边界。用户本人已设定 A；如需恢复逐次认证，可本人执行 `sudo automationmodetool disable-automationmode-without-authentication`。

### r1.9 设计方裁定

02 §3.2 与 06 §8 在紧凑布局之后增加窄栏形态，未选中按钮为 24 × 24 pt；八个无既有锚点的 workbenchPopover 按 07 §6 居中。左侧模型模态筛选是独立的横向按钮行，实际入口为 SharedLibraryBrowser.modelGroups；用户指定本次仅登记，保留至下一批裁定。

<a id="glass-r19-native"></a>
### 普通候选远程看图 · r1.9

同一普通候选与 Archive 的源码为 `e31b16a257259abc63bdf5860b33d33fcd4ccfd5`。资源清单 SHA-256 为 `24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564`。封装检查核实七个引擎、开发签名、沙盒、归档符号 UUID、零随包第三方模型权重及无 XCTest 宿主残留。本轮读数与未验项分列如下。

| 对象 | 实际动作与结果 | 证据（相对本轮证据目录） |
|---|---|---|
| 停点 B、WP7 与窄栏 | 17 场在同一普通 App 上串行执行，每场均读回 XCTest 方法结果。最后单独复核了聊天场景的现行消息和缩放弹窗静态文字的 AXValue。 | `preflight/xc-summary.json`、`tests/verified-chat.json`、`tests/verified-centered-zoom.json` |
| 资源类型标签页 | 窄栏和常规宽度下选择六种类型，中英合计 24 组。英文 256 pt 栏选 Images 时选中项为 83 × 24 pt，其余五项均为 24 × 24 pt。 | `measurements/resource-tabs.json` |
| 规格数值与菜单 | 设置导航宽 196 pt、模型库关闭按钮 28 × 28 pt，与 r1.8 同窗读数一致。设置主题选择器高 28 pt；其可变宽度本次为 641 pt，上轮为 658 pt，两次宽度相差 17 pt。五项位置算法测试有通过记录。普通 App 中展开菜单与子菜单，读到分组、行名、可用性并按下具名行。真人旁白听读另验。 | `measurements/geometry-vs-r18.json`、`tests/menu-final.log`、`tests/ordinary-menu-ax.log` |
| 旧右键测试 | 在 `36f470a`、`73510e2`、WP0 `66301163` 分别独立运行。三次都进入方法，进程在约 4.2–4.7 秒内退出 0，均未发出方法完成记录。三次均早于 45 秒超时边界，同一现象早于 WP8。 | `preflight/contexts-summary.json` |
| 候选 | 外盘本轮目录下的 `e31b16a257259abc63bdf5860b33d33fcd4ccfd5/D.app` 及同目录 `D.xcarchive`。验收仅使用专属项目。 | `preflight/final-package.json` |

本轮目录为 `D-Development/AgentTrials/D-UI-GLASS-01/run-20261202-r19-closeout`。完整 PNG 包 `stage1-remote-review.zip` 的 SHA-256 为 `22a2a42d72df9147bb5f6a52a38fffc0af7b77b735c6c4e2e1d861ca26fc0b6c`。下列图片均取自该候选。

同一开发签名 Release `e31b16a257259abc63bdf5860b33d33fcd4ccfd5`，引擎资源 `24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564`。下列图来自独立 QA 项目，宽高使用 pt。仓库中为方便远程查看的 JPEG；外盘 R19 的 `stage1-remote-review.zip` 保留原尺寸 PNG，摘要见同目录 manifest。

**01　快速生成 · 图像，简体中文、浅色，1280 × 800 pt**

![快速生成 · 图像，简体中文、浅色，1280 × 800 pt](../images/glass-r19/01.jpg)

**02　快速生成 · 音频，英文、深色，1280 × 800 pt**

![快速生成 · 音频，英文、深色，1280 × 800 pt](../images/glass-r19/02.jpg)

**03　快速生成 · 单次生成，简体中文、深色，1280 × 800 pt**

![快速生成 · 单次生成，简体中文、深色，1280 × 800 pt](../images/glass-r19/03.jpg)

**04　对话 · 代码块与表格，简体中文、浅色，1280 × 800 pt**

![对话 · 代码块与表格，简体中文、浅色，1280 × 800 pt](../images/glass-r19/04.jpg)

**05　对话，英文、深色，1280 × 800 pt**

![对话，英文、深色，1280 × 800 pt](../images/glass-r19/05.jpg)

**06　节点工作流 · 节点操作胶囊，简体中文、深色，1280 × 800 pt**

![节点工作流 · 节点操作胶囊，简体中文、深色，1280 × 800 pt](../images/glass-r19/06.jpg)

**07　节点工作流 · 256 pt 右栏选中 Images，英文、浅色，1100 × 700 pt**

![节点工作流 · 256 pt 右栏选中 Images，英文、浅色，1100 × 700 pt](../images/glass-r19/07.jpg)

**08　节点工作流 · 容器内的位置胶囊，简体中文、深色，1280 × 800 pt**

![节点工作流 · 容器内的位置胶囊，简体中文、深色，1280 × 800 pt](../images/glass-r19/08.jpg)

**09　设置弹窗，简体中文、浅色，1280 × 800 pt**

![设置弹窗，简体中文、浅色，1280 × 800 pt](../images/glass-r19/09.jpg)

**10　模型库，英文、深色，1280 × 800 pt**

![模型库，英文、深色，1280 × 800 pt](../images/glass-r19/10.jpg)

**11a　菜单 · 作品工具条的更多操作，简体中文、浅色，1280 × 800 pt**

![菜单 · 作品工具条的更多操作，简体中文、浅色，1280 × 800 pt](../images/glass-r19/11a.jpg)

**11b　菜单 · 功能与模型块，简体中文、浅色，1280 × 800 pt**

![菜单 · 功能与模型块，简体中文、浅色，1280 × 800 pt](../images/glass-r19/11b.jpg)

**12　节点工作流 · 空画布，英文、深色，1100 × 700 pt**

![节点工作流 · 空画布，英文、深色，1100 × 700 pt](../images/glass-r19/12.jpg)

**13　两侧栏收起的输入框，简体中文、浅色，1280 × 800 pt**

![两侧栏收起的输入框，简体中文、浅色，1280 × 800 pt](../images/glass-r19/13.jpg)

#### 08 的 28 项入口复核（R19）

普通候选 `e31b16a257259abc63bdf5860b33d33fcd4ccfd5`。按 R19 已归档的回执，28 行中 5 行取得直接操作证据，共 7 个子项。下表将本次动作、仅见入口和仍需具备的条件分别记录。角色匹配或项目归属检查中止的动作保留为未验。

|行|本候选实做或证据边界|
|---|---|
|V03 恢复缺失模型|需使专属绑定的测试副本失联，再通过界面重新定位并使用同一准确模型。既有可用绑定不会出现此入口。|
|V10 前后结果|历史可见按钮；现有图像/视频草稿各组缺两份可切换的同组候选，尚无不同结果 ID 切换再返回的读回。|
|V13 按本次输入重新生成|本版实图能看见结果菜单“按本次输入重新生成”。该菜单派发、原输入与新 run 的关联未验。|
|A02 音频模型块操作|菜单可见。“以前的创作”实际操作未能回读已选的历史草稿，两份准确草稿之间的往返留待逐菜单验证。|
|A05 复杂音频设置|需要一份普通 Quick 无法完整表达、节点可接收的准确设置；现有常规音频草稿没有这条提示。|
|A08 音频直接工具条|**实做**。从工具条将当前音频带到同一具名项目的工作流；目标图新增节点 `D6F34DC3…`，音频文件摘要与原件一致，未产生新运行。导出与重新生成仍分开验。|
|A09 音频结果更多|**实做**。从当前音频的“更多”进入工作流，落盘读回目标节点 `54A36DC6…`，同一音频摘要 `7e85dbff…`。本动作与使用直接工具条分别取证；历史收藏从详情页完成。|
|T04 回答格式|实际点击了格式值按钮；先未读到选择器，改读进程附属窗口后仍未发现放弃/应用两个草稿按钮，未据此认定格式已修改。|
|T06 对话整理|首先点会话菜单中的整理后未读到草稿动作；复核时未取得右栏“对话”标签，自动标题、标签等的修改未验。|
|T11 语音输入与朗读|历史可见语音与朗读入口。尚缺对应回答的朗读状态或已授权测试输入产生的语音结果。|
|T20 助手候选|**实做**。Music Studio 的同一会话有 4 个回答版本，从 1 切至 2 后返回 1。落盘 UUID 依次为 `1018A5E5… → 75C1866F… → 1018A5E5…`。复制、朗读和重新生成不在该动作内。|
|T23 逐会话菜单|已定位相应会话行并尝试整理；第一次未读到草稿，第二次在右栏标签定位停止。未据此认定重命名、归档或导出完成。|
|W04 节点端口|**实做**。点击已保存节点 `B5DEA80F…` 的 `output`，界面提示选择目标输入；取消后复核已保存节点和边未改变。未派发模型下载。|
|W05 节点操作|在独立项目核对节点及自动工作区后，点击目标节点的位置，但未取得该 UUID 对应的选中操作胶囊，故未发出复制命令。需在可定位该节点的已保存视图，从实际操作条复制并核写入。|
|W06 筛选与继续|本轮九个 QA 项目均无筛选节点；已有 Filter Archive 两个筛选调用均已决定。需要新调用等待人工决定，才能采用并继续。|
|W07 筛选全选/清空/保存|需要同一可编辑筛选候选集。已有完成决定保持原样，尚无这三个操作的前后读回。|
|W08 筛选重复次数和种子|需要带候选重复设置的筛选节点，显示并核对实际次数与种子。普通文字确认无法搭此场景。|
|W13 画布录音|需要可接收录音的输入节点、已授权麦克风与实际采样。本版未取得新录音。|
|S04 配色|已有色板、设置画面及系统主题切换证据。需在独立偏好内修改同一颜色并读回、恢复；重置另验。|
|S07 模型库与下载|本版实选 SwiftF0 已有副本，见 X05。重新校验、完成添加/下载、删除及存储位置迁移均需各自的专属对象与动作。|
|X01 单独复制确认|需要原位绑定且本次运行需生成持久派生权重的专属原件；缺实际取消/明确复制的回执。|
|X02 添加/复制/下载明细|已存副本不经过此表单。需要选到准确 QA 原件、读取禁用原因、目标卷及预估新增/峰值，分别核实际路径。|
|X03 清理可重建低内存文件|需要有可读重建源、无其他使用者的 QA 派生文件，从该模型的“更多”打开系统确认；未清理用户安装。|
|X04 下载后准备及失败重试|需要真实 QA 队列中的准备和可重试失败；现有完整安装不会产生此状态。|
|X05 模型文件用途/位置/删除权限|**实做**。首次因 8 个控件共享 model-manager ID 停止，按角色选中 SwiftF0 0.1.2 CPU Copy 6 后，在同一详情读得用途 Model copy、存在的受管目录及 Exact copy managed by D，未修改模型。|
|X07 人工筛选更多|需要真实可操作的筛选调用或可定位的该节点历史素材。反选、收集、规则、拒绝/恢复等按各自条件保留。|
|X08 聊天恢复|候选版本切换未覆盖滚到底部、保存重试、部分采用、归档/已删恢复；各需对应会话状态和操作后的 UUID/内容。|
|X09 模型队列控制|没有专属在途/中断任务、可清理残片或待更新凭据的上下文，尚无暂停、继续、重试、取消或清理的本版动作回执。|

详细来源为 R19 的 `acceptance/08-residuals-final-e31.json`、`acceptance/*.log` 和 `coverage-actions/`；r18 的 106 个细分动作及原层级见原 `coverage/08-actions.tsv`。

<a id="glass-r19-acceptance"></a>
### r1.9 验收结论 · 2026-12-02 · 设计方，经用户确认

**GLASS-01 以普通候选 `e31b16a257259abc63bdf5860b33d33fcd4ccfd5` 验收通过。** Lead 按协作规程把这个固定 SHA 合入集成树，合入后的 SHA 写在 MENU-01 记录里，作为 MENU-01 WP1 的 source_base。

- **视觉**：用户已看过本轮 13 张实图（`docs/images/glass-r19/01–13.jpg`），确认正常。
- **测试**：停点 B、WP7 与窄栏共 17 场，在同一普通 App 上串行全部通过。
- **旧右键测试**（`contextMenuRoutesControlClickAndPreservesOrdinaryClick`）：在 `36f470a`、`73510e2`、WP0 `66301163` 三处表现相同，早于 WP8，不算本任务的回退。MENU-01 `09` §3 要新写“⋯ 与右键一致”的测试，届时一并修好或替换这一条，结果写进 MENU-01 记录。
- **08 表剩下的 28 行**：本任务不再追。登记为测试欠账，处理方式：
  - 菜单动作相关的行（V13、A02、T06、T11、T20、T23、W05、W07、X07、X08、X09 等）由 MENU-01 WP9 的 `09` §1 一对一清单覆盖：新位置逐项实际点一次，点不到的写明原因；
  - 需要专属条件的行（W06、W08、W13、X01–X04、S04、S07 等）留在这张表里，在 1.0 发行前的整体验收里按条件补做。
- **转到 MENU-01 的两项**（见 MENU-01“已知问题”）：
  - 模型类型筛选行（`SharedLibraryBrowser.modelGroups`）改用标签页组件和 `02` §3.2 规则；
  - 设置主题选择器宽度 658 → 641 pt 的原因。
