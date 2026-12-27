# D-TEST-01：让全量测试通过

规格 r1（2026-12-04）。由产品负责人与设计方提供。稳定规则见[协作规程](../../MULTI_AGENT_WORKFLOW.zh-CN.md)。

## 背景

r7 全量复跑（生产版本 `792f96a3`）的结果：
- 75 次失败，来自 31 个测试函数、35 个断言位置。
  - UI：831 项里有 69 个；
  - DWorkbench：1,309 项里有 6 个。
- 24 处在 r7 之前就已失败，有同签名的历史日志为证。其余 11 处已核源码，没有找到同签名的历史运行。
- 失败与 r7 的搬迁无关。

D-LEGACY-01 要求每删一层后全量测试都要通过，所以删除旧工作区卡在这里。

r7 的归因（`workers/legacy-review/legacy-failure-matrix.tsv`）分三类：

| 类 | 例子 |
|---|---|
| 产品的问题 | E03 示例卡片重叠；对话外部资料失联后丢了原因编号。由 D-FIX-03 H6、H7 修 |
| 测试过时 | 画线参考断言 2.5 pt，产品是 2 pt；视频迁移测试期待清单版本 19，产品是 20；两张历史 PNG 的 CRC 错误 |
| 前提没建立 | 窗口与滚轮测试缺少前提，共 12 次 |

本任务的目标：**全量测试零失败**，并且每一处改动都有理由。

## 规则

**T1 · 逐处判定。** 对 35 个断言位置，各判一类：产品错 / 测试过时 / 前提没建立 / 测试本身有缺陷。判定依据写进记录，引用规格、设计 token 或提交。

**T2 · 产品错的，修产品。**
- 已列入 D-FIX-03 的，由那边修。
- 新发现的：改动只在一个函数之内的，在本任务里修，登记进问题总表；更大的，登记进问题总表，测试标为“已知问题”（见 T5），不改产品。

**T3 · 测试过时的，改测试。**
- 期待值改成产品当前的正确值，并在测试旁注明依据。例如：“画线宽 2 pt，见设计 token X”；“清单版本 20，见提交 Y”。
- 不允许为了通过而放宽容差。

**T4 · 夹具。**
- 两张 CRC 错误的 PNG：如果测试本意就是“坏文件要被拒绝”，期待值改为拒绝；否则重新生成正确的 PNG。
- 夹具的变化写进记录：文件名、旧摘要、新摘要。

**T5 · 不能删测试，也不能悄悄跳过。**
- 产品问题本批修不了的，用测试框架的“已知问题”标记包住，例如 `withKnownIssue` 或 `XCTExpectFailure`，并写明问题总表编号。
- 问题修好后标记必须拿掉；标记处于严格模式，届时不拿掉会报错。
- 需要显示器、外接盘等环境的测试，在测试里自己建立前提。确实无法建立的，沿用现有“需显式启用”的机制，并写明需要什么。

**T6 · 前提。** 窗口与滚轮测试自己建立窗口、尺寸和滚动位置，不依赖上一个测试留下的状态。

## 验收

1. UI、模型库、DWorkbench、基础层、DTests 全量复跑：零失败。
2. 跳过的测试清单与 r7 相比，只能减少。新增的跳过逐项说明理由。
3. **记录里的表**：35 个位置各一行，写明判定、改动和依据。
4. 已知问题标记的清单：每项都有问题总表编号。

## 规格

- task_id：D-TEST-01；spec_revision：r1。
- source_base：本批第 1 段把 r6 与 r7 合入 main 之后的 SHA。
- 允许路径：
  - `Packages/UI/Tests/**`、`Packages/*/Tests/**`、`DTests/**`
  - 测试夹具
  - T2 所说的一个函数之内的产品修正
  - 本任务文件、问题总表
- 与 D-FIX-03 的关系：H6、H7 修好后，对应的测试必须不带“已知问题”标记就能通过。

## 工作包

| WP | 内容 | 停点 |
|---|---|---|
| WP1 | 逐处判定（T1） | |
| WP2 | 改测试与夹具（T3–T6） | |
| WP3 | 全量复跑；记录 | 停点 B |

## 记录

| 原断言（8b0afce） | 判定 | 修改与依据 |
|---|---|---|
| WorkflowMediaPresetTests.swift:143 | 前提没建立 | SwiftPM 宿主自行激活并派送 AppKit 的激活事件；保留可见、真实 key window 及实际控件所有权检查。 |
| WorkflowCanvasHostingTests.swift:517 | 前提没建立 | SwiftPM 宿主自行激活并派送 AppKit 的激活事件；保留可见、真实 key window 及实际控件所有权检查。 |
| WorkbenchLocalGlassTests.swift:365 | 测试过时 | HIT-01 将整段顶栏设为可拖动基底。高度是顶边距 8 加胶囊 36；校验完整窗口宽度。 |
| WorkbenchLocalGlassTests.swift:375 | 测试过时 | HIT-01 的导航胶囊占据中点。改测系统窗控和导航之间的三个确定空白坐标，保留真实 hitTest、路由和 drag 计数。 |
| CopyBatch01Tests.swift:57 | 测试过时 | 批准的 container.library.collected 明确项目资产库，校验完整中文。 |
| CopyBatch01Tests.swift:58 | 测试过时 | 已批准的收集规则菜单对应 container.collectionSettings，保留动作和范围。 |
| CopyBatch01Tests.swift:64 | 测试过时 | container.runCount 双语值沿用当前批准表，精确核三个数量和对应阶段。 |
| ChatPresentationTests.swift:1168 | 测试本身有缺陷 | 正向附件夹具 IDAT CRC 错误；重建 1×1 RGBA PNG，保留实际校验和发布。 |
| WorkbenchAppearanceTests.swift:615 | 前提没建立 | SwiftPM 宿主自行激活并派送 AppKit 的激活事件；保留可见、真实 key window 及实际控件所有权检查。 |
| WorkbenchAppearanceTests.swift:145 | 前提没建立 | SwiftPM 宿主自行激活并派送 AppKit 的激活事件；保留可见、真实 key window 及实际控件所有权检查。 |
| ChatConfigurationPanelsTests.swift:53 | 测试过时 | 已批准 TEXT-01 4c5c8cd1 将同类概念改为对话预设；每个真实错误仍校验独立原因及双语。 |
| WorkbenchConsistencyTests.swift:990 | 测试过时 | SharedLibraryPropertyControls 走 metadata.panel.invalidRange，断言完整范围及筛选未应用。 |
| WorkflowWorkspacePresentationTests.swift:1425 | 测试过时 | 收藏重试仍比较完整主错误、稳定原因 workflow.stepStatus.failed 和原分类失败记录，技术类型名不作显示码。 |
| QuickInputImportTests.swift:44 | 测试过时 | QuickInputImport.Result.message 是默认语言公开摘要，含原文件名。与 Failure.raw 的原始诊断分开断言。 |
| WorkflowWorkspacePresentationTests.swift:605 | 测试过时 | metadata 的范围标题采用英文标题大小写，保留当前/项目/实例/来源范围独立断言。 |
| WorkflowAudioProgramsTests.swift:178 | 测试过时 | F32 CAF 采样率无法无损写入 WAV 整数字段时，校验原原因、稳定码及 sampleRate 参数。 |
| WorkflowLocalizationTests.swift:310 | 前提没建立 | SwiftPM 宿主自行激活并派送 AppKit 的激活事件；保留可见、真实 key window 及实际控件所有权检查。 |
| ChatConfigurationPanelsTests.swift:70 | 测试过时 | TEXT-01 4c5c8cd1。继续区分 JSON 解析、版本、未知字段、空白和原始诊断。 |
| WorkbenchSystemCommandTests.swift:134 | 测试过时 | DApp 命令使用 CommonText.zoomInCanvas/zoomOutCanvas/workflow。仍检查同一组三个命令和其余每项中英文正文。 |
| WorkflowClosurePresentationTests.swift:146 | 测试过时 | WorkflowIssue 的未编号错误公开显示 Failed。主动核查原始 UTF-8 字串仍在原因中。 |
| WorkflowClosurePresentationTests.swift:147 | 测试过时 | corruptedMetadata 的公共摘要与保留的原错误分开断言；用户给出的名字仍按原字节保留。 |
| ChatTests.swift:1258 | 产品错 | H7/R026 由 D-FIX-03 修产品；保留失联来源、无缓存命中、原数据无破坏、编号存在断言。 |
| WorkflowMediaPresetTests.swift:34 | 测试过时 | workflow.musicCapabilities.optionalNotes 采用已批准中文中的 OFF 两侧空格。继续核缺省与显式关闭各音高。 |
| CopyBatch01Tests.swift:83 | 测试过时 | ProjectFilesView 使用 files.import.title 的复数 Import Assets；保留文件选择提示与双语同步检查。 |
| WorkflowCanvasViewportHostingTests.swift:140 | 前提没建立 | 直接生成的 Quartz 滚轮没有可靠 NSWindow 关联。使用仓库既有 FixtureWheel 绑定所属窗口和位置，保留真 NSScrollView/事件方向与滚动结果。 |
| WorkflowPortDragTests.swift:62 | 前提没建立 | SwiftPM 宿主自行激活并派送 AppKit 的激活事件；保留可见、真实 key window 及实际控件所有权检查。 |
| WorkflowCanvasViewportHostingTests.swift:243 | 前提没建立 | SwiftPM 宿主自行激活并派送 AppKit 的激活事件；保留可见、真实 key window 及实际控件所有权检查。 |
| WorkflowCanvasHostingTests.swift:79 | 产品错 | H6/R025 由 D-FIX-03 修产品示例/几何。保留中英文所有官方示例与工具副本的逐对不相交检查。 |
| ChatTests.swift:799 | 测试本身有缺陷 | 真实储存正向 PNG 的历史 CRC 无效；替换 1×1 灰度带 alpha 的合法夹具。保留原拒绝损坏数据分支。 |
| WorkflowWorkspacePresentationTests.swift:408 | 前提没建立 | SwiftPM 宿主自行激活并派送 AppKit 的激活事件；保留可见、真实 key window 及实际控件所有权检查。 |
| ChatTests.swift:126 | 测试过时 | 验证 D-Workbench 现行稳定错误 workflow.issue.seedUInt64Required 及原诊断。错误种子、原记录与执行次数仍分别检查。 |
| ChatPresentationTests.swift:201 | 前提没建立 | SwiftPM 宿主自行激活并派送 AppKit 的激活事件；保留可见、真实 key window 及实际控件所有权检查。 |
| WorkflowDatumSnapshotHostingTests.swift:160 | 测试过时 | 快照将匿名原始错误映射成公开 Failed；仍核原始结果对象保留诊断全文以及缺值的状态和类型。 |
| VideoAVMediaInspectorTests.swift:345 | 测试过时 | 540c51ff 引入 schema 20；ProjectStore 总是迁移至 ProjectManifest.currentSchemaVersion，另核 v18 原清单备份与媒体字节。 |
| WorkflowCanvasDragTests.swift:68 | 测试过时 | WorkbenchDesign.Stroke.selection 定义 2pt，WorkflowConnectionDrawing 使用 round cap。独立参考图仍逐字节精确比较。 |

### r8 全量读回与删层基线

普通 CLI 曾在取得原生窗口或手形按钮前提前退出，进程退出码为 0，却缺少用例结束记录。保留这些失败日志。固定 `4bd1879459755cc65e8ac98e9d26531271bac878` 后，以同一份编译出的测试包做以下核对。

| 测试部分 | 实际结果 |
|---|---|
| UI、模型库、DWorkbench | 合计 2,386 个方法各计一次。UI 为 837 个 Swift Testing 和 7 个 XCTest，模型库 187 个，DWorkbench 为 1,311 个 Swift Testing 和 44 个 XCTest。273 个带参数的方法共 925 组实参，r7 的 918 组均有对应，没有新增跳过。 |
| 原生窗口 | 九个方法按原失败顺序在同一个原生主循环中完成。修正了测试自己创建的附属窗口过早关闭的问题。冷开画布另在原生主循环完成全部八种组合，检查了真实拖动、可达终点、布局稳定后的中心和设置重读。 |
| 其余工作台用例 | 原普通宿主提前退出时保留其已完成的方法。准确计算差集后，剩余 229 个方法均通过。方法身份、参数与结束事件用独立读数交叉核对。 |
| 基础层与 DTests | 在 `0e0e1649` 实跑基础层 135 项。签名 DTests 的 58 项中 24 项通过，34 项维持 r7 原有的显式启用条件。与删层基线之间只更改 UI 测试中一个局部变量名及文档；源码差异已核。 |

逐项记录在本轮证据目录的 `tests/4bd18794-partitioned/complete-test-identity/result.json`、`tests/4bd18794-partitioned/separate-cold/`、`tests/4bd18794-partitioned/remaining-ordinary/`、`tests/0e0e1649-foundation/` 及 `tests/0e0e1649-dtests/ids.json`。复跑命令见 `workers/test8/native-test-recipe.md`。本表固定删除旧工作区前的基线，各删除层单独记录。

WP2 普通候选对应源码 `40913986c3c75ba67ce12cfd7e108de1c741bc11` 已重新运行工作台、基础层与签名 DTests。2,387 个工作台方法均有完成记录，273 个参数化方法共 925 组实参。基础层 135 项通过。DTests 24 项通过，34 项保留原启用条件，逐项与 r7 比较没有新增跳过。详见本轮 `tests/40913986-five-layer-result.json` 与 `tests/40913986-partitioned/complete-test-identity/`。普通界面走查按 D-LEGACY-01 另记。

最终普通包的源码 `609857ad` 对应 2,323 个工作台测试方法、135 个基础层用例及 58 个签名测试宿主用例。工作台方法逐项读到完成事件；58 个宿主用例中 24 个通过，34 个保留既有启用条件，逐项与 r7 相符。一次增量构建留下了旧测试插件内两份语言资源的签名，严格核签在执行测试前拦下该包。按原配置全新生成这一份 Debug 宿主后，嵌套签名、测试执行和用例身份均通过。首次失败及复验分别见本轮 `tests/609857ad-dtests-initial-seal/verification.txt`、`tests/609857ad-dtests-seal-recheck.json` 与 `tests/609857ad-five-layer-result.json`。

最终候选的具名项目重开另有一项签名界面测试。首次通过打开面板输入测试夹具的完整路径，135 个字符有 102 个到达系统输入框，停在 UUID 中途，未打开目标。`4267fdb0` 将该测试改为在真实面板内依次选择临时目录、唯一的夹具目录与项目文件，保留两次启动、两份草稿和原资产的原有断言。该提交只修改测试。原生测试记录见本轮 `workers/preflight8/h2-xctest/legacy-reopen-609857ad-1796384914279795000/`。

### r8 · 附加的签名界面测试

测试提交 `4267fdb0` 的具名项目夹具已完整输入父目录，在系统面板也读到对应的唯一路径建议。按 Return 后“前往文件夹”面板仍在；未进入两次打开及资产核对。未观察到可归因的系统权限决定。签名测试的八个独立入口另跑一次：两项玻璃几何测试通过，六项在寻找欢迎页控件时失败。现行健康的自动工作区直接显示工作台，只有自动工作区不可用且没有具名项目时才显示旧测试要求的恢复入口。测试需建立这个前提，并按现行模型管理操作核对原行为。保留完整失败和每个方法的结果。证据在 `workers/preflight8/h2-xctest/legacy-reopen-4267fdb0-1796389418798079000/` 和 `isolated-ui-4267fdb0-1796389480475666000/`。

在 `688798e4` 的签名测试中，用独占锁建立自动工作区不可用的前提，已验恢复入口、原生新建与打开面板可取消，以及窗口几何。随后 `887f2e41` 已在关闭恢复窗口后重新打开模型管理，也从真正的系统文件夹选择器取消并读回空模型库。具名项目重开单测仍停在系统“前往文件夹”，已读回目标目录全文及唯一建议；以目标字段确认后面板仍在。两次启动间保存资产的普通 App 结果见 [旧项目往返](D-LEGACY-01.md#r8--旧项目往返与历史模型文件)。测试宿主的失败仍保留在 `workers/preflight8/h2-xctest/legacy-reopen-887f2e41-1796394670356898000/`。

下载目录的签名界面测试在 `cad51ccb` 已读到准确的 Klein Q8 标题，仍因寻找标题左边的复选框而失败。该场录屏显示开关在右侧，拼音输入源仍显示候选词。测试提交 `6ee35544` 先确认搜索词，再匹配同一行可点击的开关。一次实跑从空模型库进入目录、审核准确型号及目标、返回、取消并重新打开模型管理，1 项通过，0 跳过；没有派发下载。原断言中的型号、精度及窗口模态检查均保留。回执为 `workers/preflight8/h2-xctest/manager-ui-6ee35544-1796396469821778000/result.json`。

### 设计方结论 · 2026-12-05（r8 回执之后）

**以下读回全部接受：**
- 删层前的基线；
- WP2；
- 最终源码 `609857ad`。

工作台、基础层、签名 DTests 都没有新增失败。

**具名项目重开的签名界面测试**

这个测试要验证的是两次启动之间草稿和资产不变，不是打开面板本身。打开面板的取消已有其他测试覆盖。

- 改为用文档 URL 冷启动 D 打开夹具，走 D 未运行时从访达打开的同一个入口；
- 两次启动、两份草稿和原资产的断言一个都不改。

**本批结束时**，以下各项都要有逐项结束记录，并且没有新增失败：
- 工作台；
- 基础层；
- 签名 DTests：24 通过，34 维持启用条件；
- 签名界面测试：8 个入口加重开。

达到后 R027 关闭。

### r9 · 具名项目的两次冷开

在与普通候选同源码的独立签名测试宿主（`8bac2bef`）上，八个界面入口逐项通过。另一个具名项目测试直接用文档 URL 冷开夹具，两次启动分别取得同一 QA 项目的锁，两次都从实际界面读到 Warm 和 Cool，再正常退出。原有两份草稿的字段、选定资产和媒体字节都保留。该项只验证测试宿主；R001 的 Finder 双击仍留给用户亲自试用。

逐方法的完成记录、附件和具名草稿读回在本批 `evidence/workers/k3andtest/signed/isolated-ui-8bac2bef-1796448318570537000/`、`legacy-reopen-8bac2bef-1796448626070421000/`。

签名 DTests 共 58 个方法，24 个通过，34 个保持 r8 的启用条件；29 组参数均有逐次结束记录。逐项比对在本批 `tests/8bac2bef-dtests/ids.json`，结果包在同目录。

与 r8 逐项对照，本批 2,329 个工作台方法（原 2,323 个）和 913 组参数（原 908 组）全部取得结束记录。普通、原生主循环及冷开画布三个宿主没有重计或新增跳过。首次完整运行有一个旧断言失败：Qwen 的中文说明使用 TEXT-04 已定稿的正文，测试仍期望内部旧描述。测试提交 `60b1aa04d917e76d586a7e886eb4a546f6f672a7` 仅改这一处中文预期，英文和模型身份断言保留；同一方法重新编译后通过。普通包、Archive 仍对应 `8bac2bef`。

基础层 135 个方法、24 组参数与上批一致；另测真实采样器及思考上限、流停止的 16 个后端方法，通过。全工作台命令的首步语言检查依然返回 1，三项定稿与通用文字规则冲突详见 [TEXT-04](D-UI-TEXT-04.md#记录)。工作台方法的独立实跑、首次失败和修后重跑均单独保留；没有修改入口或放宽检查。

设置撤销修补后，在 `74ff901d` 三个宿主重新跑完整工作台。2,330 个方法均有唯一结束记录，2,301 通过、29 个沿用原启用条件；913 组实参逐一对应。新增窗口回归覆盖一次撤销与重做恢复六个值、另一窗口历史和未确认组字。原有过时断言已在本次全量直接通过。方法及参数对照见 `tests/74ff901d-partitioned/complete-test-identity/final-comparison.json`；未变层的输入与实际运行版本见 `tests/74ff901d-carried-layers.json`。

最终设置修补使用真实聊天窗口复验。测试最初在共享宿主尚未显示“高级模型设置”时去找数值框，现按原生展开控件的实际角色等待就绪。首击、六项写入和系统撤销断言全部保留。最后提交 `f257490fd32e4c233158d04b5c408524f4020937` 按原顺序实跑 9 个套件里的 11 个窗口方法并通过。合并同产品、同测试方法的既有结束记录后，2,331 个工作台方法都有且只有一条结果，其中 2,302 个通过、29 个沿用既有跳过条件；913 组参数均能逐项对应。方法级对照为本批 `tests/f257490f-partitioned/complete-test-identity/final-comparison.json`。独立的文字检查保留原失败。

同一源码的独立签名宿主逐项通过八个界面入口。具名项目用文档 URL 冷开两次，两个实际进程先后打开同一项目；两份草稿和资产都保留。两场都已退出。见 `evidence/workers/k3andtest/signed/isolated-ui-f257490f-1796458877023333000/` 和 `legacy-reopen-f257490f-1796459150136904000/`。R027 要求的测试方法均有结果，普通 Finder 原窗口交接仍列 R001。

空正文重复提示修补后，`67ebe7a9` 实跑 22 个受影响的测试方法，全部通过。其中包括已有并扩充的空回答方法、终止/诊断和保存错误独立性、两个真实窗口的设置与撤销。22 个方法均能与上版逐项对应；其余 2,280 个通过与 29 个既有跳过按未改部分沿用，合计 2,331 个方法、913 组实参。初版夹具错误地修改冻结的节点；第二版夹具设置原始错误时清除了编号。已分别按产品的冻结请求构造和实际写入顺序修正夹具。证据为 `tests/67ebe7a9-bubble-1796462233017091000/coverage.json` 及其中引用的宿主原始事件。八个签名入口与项目双冷开的实际版本仍是 `f257490f`。
