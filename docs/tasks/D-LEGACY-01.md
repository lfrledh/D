# D-LEGACY-01：退役旧工作区“创作与资料”

规格 r1（2026-12-03）。由产品负责人与设计方提供。稳定规则见[协作规程](../MULTI_AGENT_WORKFLOW.zh-CN.md)。

## 背景

“创作与资料”是早期的作品工作区。它从菜单栏“窗口”打开，里面有：
- 图像候选收藏与对比、导出原始 PNG；
- 原声导入与录制、音高识别、由原声生成 AI 候选；
- 选段改写、资料问答、任务记录。

用户决定 1.0 不保留它。用户最担心的是：删掉以后，别处还在引用的东西会坏掉。所以本任务的重点是**安全地删**：
- 先断开入口；
- 用编译器和引用分析找出变得不可达的部分；
- 共用的部件先挪走；
- 只删确实只为旧工作区服务的代码。

每一步都要能单独构建、单独回退。

本任务只删旧工作区，不做其他历史代码清理。玻璃清理审计（`b994d56`）里的其余项留到 1.0 之后。

## 已知的入口与引用（`8dfb4aa`，须重新核对）

**入口**
- `DualWorkbenchView.swift:484`：菜单命令 `documents`，即“窗口 › 创作与资料”。
- `DualWorkbenchView.swift:852`：`.workbenchSheet(isPresented: $projectDocumentsVisible …) { ProjectDocumentsView … }`。
- `DualWorkbenchView.swift:946–950`：资源库详情里，`sm-music`、`sm-sfx`、`medium` 三个模型不可用时，显示一个“创作与资料”按钮。

**只被旧工作区使用的视图**
- 只被 `ProjectDocumentsView` 用到：
  - `TextWorkbenchView`、`AudioWorkbenchView`、`AudioCreationView`、`PitchAnalysisView`；
  - `ProjectVideoCandidatesView`、`ProjectImageCandidateDetails`；
  - `ArtworkComparison`、`WorkbenchTasks`。
- `TextSelectionEditor` 只被 `TextWorkbenchView` 用到。
- `MusicConditionEditor` 只被 `AudioCreationView` 用到。
- `TextSourcesView` 只被 `ProjectDocumentsView` 和 `TextSourcesQuestionEditor.swift` 用到。
- 已经没有任何引用：`ImageReferenceSection`、`ArtworkPreview`。

**与别处共用、必须保留的**

| 部件 | 还在用它的地方 | 处理 |
|---|---|---|
| `TextSourcesQuestionEditor`（NSViewRepresentable 文字编辑器） | 对话、快速生成、工作流的多个文件 | 搬到中性位置，改一个不带“TextSources”的名字 |
| `VideoPreview` | `WorkflowViewer`、`WorkflowHostView` | 搬到中性位置 |
| `RecipeHandoffView` | `DWorkbench/Workflow/WorkflowTypes.swift` | 先查清楚是类型名重合还是真依赖，再决定 |
| 音高分析的类型 | `WorkflowMediaFormat`、`PitchNotePreview` | 保留，只删旧界面 |
| 项目文档模型（`ProjectDocumentKind`、`ProjectDocument`、草稿） | 快速生成（`ProjectSession.swift:1038` 起） | 保留数据模型，只删旧界面和只服务旧界面的状态 |

### 只能在旧工作区使用的模型：1.0 暂不提供（用户已决定）

Stable Audio 3 的三个模型目前**只能**在旧工作区里使用：
- Small Music（`sm-music`）；
- Small SFX（`sm-sfx`）；
- Medium（`medium`）。

依据：
- 它们在 `SharedLibraryProjection.swift:95–100` 被列为 `separate-entry`，标为“不可用”，没有节点路径；
- 快速生成的音频类别只列有节点定义的操作；
- 当前行动里“Stable Audio Small Music”的验收也是在旧的“音频创建页”做的。

用户决定：1.0 不提供这几个模型，1.0 之后再考虑接进节点和快速生成。

WP0 盘点时，若发现别的模型也只能从旧工作区使用（例如 `audio.singing.qixuan`），按同样方式处理，列进记录。具体做法见 R7。

## 规则

**R1 · 用户数据一条都不能丢。**
- 不删除、不改写项目里的任何文件和清单字段。
- 旧项目仍能打开、保存，再用旧版 D 打开也不报错。
- 删除视图时，不得顺手删掉清单里的字段或枚举值。解码要继续接受旧值。

**R2 · 用户看得到的内容不能凭空消失。**
- 对每类只能在旧工作区看到的用户内容，在 WP0 里查清两件事：
  - 1.0 的其他界面（资源库、快速生成、节点工作流、对话）里能不能看到；
  - 能不能导出。
- 看不到的，按 R6 停下。

**R3 · 共用部件先搬，再删。**
- 搬迁单独提交。这个提交只改位置和名字，不改行为。
- 搬完后构建、全部测试通过，再开始删。

**R4 · 删除按依赖从外到内。** 顺序是：入口 → 只被旧入口引用的视图 → 只被这些视图引用的状态与动作 → 只被它们引用的业务代码。
- 每一层单独提交。
- 每一层都要构建通过、全部测试通过，并跑核心冒烟（见验收第 3 条）。

**R5 · 连带清理。** 以下各项同步处理：
- **菜单**：
  - 删掉“窗口 › 创作与资料”；
  - 更新 `docs/design/D-UI-MENU-01/02-菜单栏.md` 三处，写明 1.0 已移除：开头改动摘要里“从文件菜单移到窗口菜单”那一条、§2 的“移出：创作与资料”、§7 表第 5 行；
  - 同步改 `DUITests/WorkbenchMenuAcceptanceTests.swift:52` 的预期列表。
- **资源库详情**：去掉 946–950 的按钮。三个 Stable Audio 模型按 R7 处理。
- **语言包**：只被删除代码使用的 key 从两份语言包里删除；仍被引用的保留。列出删除的 key 清单。
- **使用帮助**（`WorkbenchFeatureHelp.json` 与帮助入口）：删除或改写指向旧工作区的条目。
- **设计与说明文档**：
  - 更新 `docs/design/D-UI-GLASS-01/08-功能对照表.md` 第 33、157、159 行一带；
  - 更新 `docs/M0_TRY.zh-CN.md` 里“创作与资料保留”的说法；
  - 历史文档（`docs/history/**`）不改。
- **测试**：
  - 只测旧界面的测试随代码删除；
  - 测共用业务行为的测试保留，改为从现有入口驱动；
  - 列出删除与改写的测试清单。

**R6 · 停点条件。** 在 WP0 结束时检查。任何一条不满足，就停下把 WP0 的结果交回，等设计方决定；本包其他任务照常继续。全部满足，直接往下做。
1. 没有 R2 所说“看不到”的用户内容，或者这类内容在样例项目里数量为 0。
2. 搬迁清单里每个部件都有明确去处，没有“不确定是否共用”的。
3. 只能从旧工作区使用的模型，都能按 R7 处理（断开入口后其余部分仍能构建）。

功能去向表只作记录，不作为停点：用户已决定不保留旧工作区，旧工作区里没有替代的功能随之移除，这是已接受的结果。

**R7 · 暂不提供的模型。** 对 Stable Audio 三个模型，以及 WP0 找到的其他只能从旧工作区使用的模型：
- **不再出现在**：
  - 模型库的下载与添加列表；
  - 资源库的模型列表（`SharedLibraryProjection` 里的 `separate-entry` 投影）；
  - 快速生成和节点的模型选择。
- **已下载的保留**：
  - 模型库里照常列出已下载的，文件和记录都不删；
  - 标为不可用，原因用 `model.availability.notInThisVersion`；
  - 用户可以用现有的“删除模型文件…”自行删除。
- **代码**：模型目录里的条目、适配器与验证代码保留。只断开入口，便于 1.0 之后接回。WP0 的引用图里把它们标为“保留（暂不提供）”。

新增文字：

| key | 类 | zh | en |
|---|---|---|---|
| `model.availability.notInThisVersion`（新） | A | 此版本暂不能使用这个模型。已下载的文件仍保留，可以在这里删除。 | This model can't be used in this version. Downloaded files are kept, and you can delete them here. |

## 工作包

| WP | 内容 | 停点 |
|---|---|---|
| WP0 | 盘点（见下） | 停点 A（有条件，见 R6） |
| WP1 | 搬迁共用部件（R3） | |
| WP2 | 断开入口；菜单、资源库详情、帮助（R5） | |
| WP3 | 按层删除视图、状态、业务代码（R4） | |
| WP4 | 语言包、文档、测试清理（R5） | |
| WP5 | 验收 | 停点 B |

**WP0 盘点交付物**（写进本文件“记录”）：

1. **引用图**：以 `ProjectDocumentsView` 为根，列出每个类型和函数：
   - 被谁引用；
   - 断开入口后还会不会被引用；
   - 结论：删除 / 搬迁 / 保留。

   方法：先在临时分支上断开入口，用编译器的未使用警告，加上全文引用检索。两种结果互相核对。
2. **功能去向表**：旧工作区里每项功能一行（至少包括背景里列的 8 项，另加三个 Stable Audio 模型和 `audio.singing.qixuan`）。列为：
   - 功能；
   - 1.0 里的替代入口（快速生成 / 节点工作流 / 资源库 / 对话 / 无）；
   - 已有数据在哪里还能看到。
3. **数据表**：用至少两个真实的旧项目，其中一个要用过旧工作区的文字、音频、图像候选。列出：
   - 每种文档和资产的数量；
   - 删除后在哪里还能看到。

   特别核对：未发布到流程的文字文稿；原声录音；收藏的候选。
4. **删除规模预估**：按文件列行数。

## 验收

1. **构建与测试**：Debug、Release 都能构建；全部单元测试和 UI 测试通过。删除和改写的测试列在记录里。
2. **旧项目**：用 WP0 的样例项目，在新版里：
   - 打开、保存、关闭、再打开；
   - 清单字节只在正常保存时变化；
   - 资产文件和摘要全部不变。

   再用删除前的版本打开同一项目，不报错。
3. **核心冒烟**：每层删除后都跑一遍。
   - 快速生成：文字、图像（带参考图）、视频、音频各一次；
   - 节点工作流：打开、运行一条文字 → 图像流程、导出；
   - 对话：一轮；
   - 资源库：导入、筛选；
   - 模型库：打开。
4. **菜单**：“窗口”菜单中英文的项目与更新后的 02 §7 一致。XCUITest 读回。
5. **残留检查**：以下各处都没有匹配（`docs/history/**` 和本任务文件除外）：
   - 全仓检索 `ProjectDocumentsView`、`workbench.creation`、`projectDocumentsVisible`、“创作与资料”、“Creations and References”；
   - 语言包里没有无人引用的 key（用 TEXT-01 盘点脚本复跑）。
6. **规模**：报告删除的行数（产品代码、测试分开），以及搬迁的文件。
7. **暂不提供的模型**：
   - 在下载列表、资源库、模型选择里都找不到这几个模型；
   - 一台已下载 Small Music 的机器上，模型库照常列出它，标为不可用，可以删除文件；
   - 删除前后，其他模型不受影响。
8. **回复里直接插图**：
   - 改后的“窗口”菜单，中英各一张；
   - 资源库详情里原来带按钮的那个位置，改后的样子；
   - 模型库里一个“暂不能使用”的模型。

## 规格

- task_id：D-LEGACY-01；spec_revision：r1。
- source_base：`8dfb4aa4e947bc3d3b4bba1c943f504096478f46`。
- 允许路径：
  - `Packages/UI/Sources/UI/**`
  - `Packages/UI/Sources/DWorkbench/**`（仅限删除只被旧工作区使用的代码，以及 R3 的搬迁）
  - `DUITests/**`、对应单元测试
  - 两份语言包与 `WorkbenchFeatureHelp.json`
  - R5 列出的文档
  - 本任务文件
- **不改**：
  - 项目文件格式；
  - 清单的编码与解码；
  - `Sources/**` 推理层；
  - 模型库磁盘格式。
- 与 D-FIX-01 的关系：
  - 旧的单图参考路径（`ProjectStore.importImageReference` 等）只服务旧工作区，本任务按 R4 判断去留；
  - 共用解码器 `ImageReferencePixels` 由 D-FIX-01 修改，本任务不动它。
  - 两边都要改 `ProjectStore.swift`，先做完 D-FIX-01 的 F1，再动这个文件。

## 记录

（盘点、去向表、数据表、实测与截图写在这里。）


### WP0 · 旧数据可见性与退役停点（2026-12-03）

在 source_base 核对 4 个专属历史 QA 项目、53 份资产及其当前清单。一个完成过普通 App 保存、冷开的混合项目保有 39 字未发布文稿、一段摘录、一个已填问题、两个音频片段及 45 字备注。当前文档是音频，项目资产只有两张图和一份录音，当前工作流无图、无资产、无运行。资料库能打开完整原声；关闭旧入口后，另一个未发布文稿、摘录及片段备注失去查看或导出入口。缺少的是可达入口，清单字节完整。

| 停点 | 核到的事实 | 处置 |
|---|---|---|
| R6.1 旧内容可查看 | 上述数据非空，只有旧入口能找回 | 保留入口。请设计方指定这些内容的查看或导出路径。 |
| R6.2 共用代码去向 | 现行工作流查看器依赖 ArtworkZoom、PixelCanvas 及底层两个画布类，另有具名项目选择器和原生文字编辑器共用 | 共用视图保留。启动降级入口和主菜单在 D/DApp.swift，后续变更该处须纳入允许路径。 |
| R6.3 型号 | 定位到三款旧 Stable Audio 的取得、投影与选择入口。Qixuan 有独立运行工具，未发现普通 App 的旧页生成入口 | 仍未执行断开后的编译与三类冒烟。已有模型文件、记录和入口保全。 |

证据在 `D-Development/AgentTrials/D-REL-01/run-20261203-r6/legacy-audit/`。其中 `wp0-findings.md` 列出逐项查看/导出和功能去向，`selected-projects.json` 保存脱敏清单与前后摘要，`type-references.json` 和 `view-function-index.json` 定位真实调用。待设计方决定后先验证原项目可查看、导出和往返保存，再执行 WP1。

<a id="legacy01-designer-20261204"></a>
### 设计方结论 · 2026-12-04（停点 A 的处置）

**R6.1 旧内容**：用户确认这些都是测试留下的痕迹，**不需要保留，也不需要查看或导出的入口**。包括未发布的文稿、摘录、填过的问题、音频片段与备注。
- 不做迁移，不补查看界面。
- R1 仍然有效：
  - 不删除、不改写项目文件里的这些数据；
  - 解码继续接受旧值，旧项目照常打开、保存。

**R6.2 共用代码**：以下保留，按 R3 先搬到中性位置，再删旧视图：
- `ArtworkZoom`、`PixelCanvas` 及其下的两个画布类；
- 具名项目选择器；
- 原生文字编辑器。

`D/DApp.swift`（启动降级入口与主菜单）加入允许路径，只限删除指向旧工作区的入口和菜单项。

**R6.3 模型**：按 R7 执行。

**补充**：`ExecutionRecommendations`（`DWorkbench/Models/ExecutionRecommendations.swift`）只被旧文字页使用（`ProjectDocumentsView.swift:411`）。WP3 确认没有其他引用后，连同 `WorkbenchModel.executionRecommendations` 一起删除。问题总表 R018 随之关闭。

**之后的停点**：
- R6 不再作为停点。
- WP1–WP3 里如果又遇到“不确定是否共用”的代码：
  - 保留它，不删；
  - 在记录里列出；
  - 继续往下做。
- 本批做完 WP1–WP5。

### r7 · WP1 与删层前检查

共享组件已在 `5d9ca1cd` 迁出旧外壳，调用接回；独立复核对照了搬迁内容。带测试的构建与普通 Release 均通过。用户已决定旧测试内容无需迁移，项目原件保留。WP2–WP5 仍受 R3 的全量测试要求约束。

生产版本 `792f96a3` 补齐测试背景、音视频、分词器与跨卷条件后，全量复跑结果如下。

| 套件 | 结果 |
|---|---|
| UI | 831 项，69 个断言问题 |
| 模型库 | 186 项通过 |
| DWorkbench | 1,309 项，6 个断言问题 |
| 基础层 | 120 项通过 |

本轮文字变更影响的双语断言已修复并通过。另有 E03 示例卡片实际重叠、聊天引用文件失联缺错误编号。画线参考仍按 2.5 pt 断言，产品使用 2 pt；两张历史 PNG 有错误 CRC；视频迁移测试期待清单版本 19，产品为 20。这些代码和本批起点一致。证据见本轮 `tests/final-suite/workbench.log` 与 `workers/test-gate-review/`。

下一步是分别修复布局与错误分流，纠正测试夹具及已过期的断言，复跑全量测试后继续删层。旧菜单和推荐额度的旧调用在当前候选仍存在。
