# D-CLOSE-02 · 一级问题清零

2026-12-23（日本时间）登记，2026-12-24 施工｜施工：Claude｜分支 `codex/ui-consolidated-20261020`｜起点 `fe098277b04833dbb3204d8b4bcff9b9c3614c76`

背景：用户告知 D-CLOSE-01（产品 `aa0f65c6`，build `2026.12.23-1221`）已由设计方用全新包复试通过，R068、R069、R070 关闭。本轮不加新功能，目标是一级问题逐项有结论，并交出可供合入 main 的候选。不合入 main。

用户决定（2026-12-23）：玻璃外观已接受，R066、I018 改为 1.0 之后。`categoryFeedbackUsesTheUnengagedSlotInBothRenderingBranches` 的 2–3/255 颜色误差不查、不修、不改测试，汇总列为“已知，用户接受”。

用户的任务原文在“全新包不要启动，”之后中断。该句之后的要求未收到，本轮没有自行补写。

证据根为外盘 `D-Development/AgentTrials/D-REL-01/run-20261224-close02/`，下文路径相对它。

## 1. 一级问题

| 项 | 结论 | 依据 | 边界 |
|---|---|---|---|
| R001 双击具名项目 | 已修，差真人双击 | 见 2.1 | 没有改用户的默认关联，访达双击留给用户，清单见第 6 节 |
| R028 拖放 | 已修 | 见 2.2 | “照片”和 Safari 作为来源未测 |
| R030 压力停止与分层重试 | 已修 | 见 2.3 | 普通 App 实证只有中文 |
| I012 长对话与旁白查找 | 仍开放 | 未执行：要开旁白，等用户同意 | 长对话跳转回归已做，另修一处，见 2.4 |

## 2. 做了什么

### 2.1 R001

- `469c9fdf`：从访达打开项目失败时，原来没有任何提示，现在说明原因。
- `db28c0d9`：打开项目时窗口留在屏幕内。台前调度下，窗口原来会缩到侧边。
- 真实窗口核对：D 已开、在后台、未启动三种情形下打开；有未保存改动时的取消、放弃、保存；窗口可见、最小化、关闭；读不出的项目。
- F3 `testSixEntriesAndFiveReopens` 在 QA 包里通过：六种入口和五次关闭重开（`tests/xc/f3-*.log`）。
- F3 的访达双击用例没有跑：它要求候选包是 `.dproject` 的默认应用，而本轮不改默认关联。

### 2.2 R028

修了三个缺陷：

- `1072d11e`：拖到侧栏上松手时取消这次拖动。
- `8ad24ff5`：从访达拖文件到左右侧栏，有时会落到画布上，多出一个节点。SwiftUI 有时把页面子视图的顺序整个倒过来，画面仍然正确，但系统按子视图顺序找接收方，于是画布排在侧栏前面。每次启动随机出现，修正前的包 3 次启动漏了 2 次。现在按绘制顺序校正。修正后的包重启 5 次，拖入 10 次，全部正确。
- `dcce017f`：从资料库的列表拖出条目后，下一次点击会丢，关闭资料库后在主界面再丢一次。列表一直在等鼠标松开，这个事件却被拖动会话取走了。现在拖动结束时补给列表。修正前每次都能重现，与松手位置和等待时间无关。回归用例去掉修正即失败。

路线矩阵。每条路线后连续点击 10 次，不重试，全部生效；系统日志没有 `NSFilePromiseReceiver` 断言和 `Canceling drag because exception`。

| 路线 | 中文 | 英文 | 在哪测的 |
|---|---|---|---|
| 节点库 → 画布（3 次拖放，30 次点击） | 通过 | 通过 | 最终 QA 包，`tests/xc/q5-program-*` |
| 访达文件 → 画布 | 通过 | 通过 | 最终 QA 包，`q5-canvas-*` |
| 访达文件 → 对话输入框 | 通过 | 通过 | 最终 QA 包，`q5-chat-*` |
| 访达文件 → 快速生成材料 | 通过 | 通过 | 最终 QA 包，`q5-quick-*` |
| 访达文件 → 项目资产库 | 通过，画布不多节点 | 通过，画布不多节点 | 最终 QA 包，`q5-library-*` |
| 访达文件 → 左右侧栏，重启 3 次 | 未单测 | 6 次全对 | 最终 QA 包。上一个包 `cd23fc58` 另有重启 5 次、10 次拖入全对 |
| 资料库条目 → 快速生成材料 | 通过 | 通过 | 最终 QA 包 |
| 应用内 6 条路线（项目资产、模型卡、容器选中项、资料库条目，到画布、对话、快速生成、资料库文件夹） | 通过 | 通过 | Debug，`tests/xc/dr3*` |
| 拖动中途换页，再松手 | 通过 | 通过 | Debug，`tests/xc/cp1*`、`cp2-fix*` |
| 资料库条目 → 资料库分类 | 能放进去，没有连点 10 次 | 未单测 | Debug |
| 多选两张图 → 画布 | 进同一个容器，没有连点 10 次 | 未单测 | Debug |
| “照片”、Safari 的图片 → 快速生成 | 未测 | 未测 | 列入第 6 节 |

J11 与 F3 的运行方法：XCUITest 的 Runner 默认带沙盒，读不到候选包和项目。运行前给本机的 Runner 副本重新签名，去掉沙盒。J11 需要专用容器，计划里写 `dedicatedContainer`（`9cdef795`）。J11 现在还检查“拖放后不该变的东西”（`cd23fc58`）：早先一次资料库路线显示通过，其实文件落到了画布上，那次不算证据。

### 2.3 R030

- `f1add22e`：macOS 不一定把内存压力通知发给 D，临界档因此不会停止。现在每 500 毫秒读一次系统的压力等级。
- `4306da27`：压力停止后误报“尚未保存”，同一句话还显示两遍。内容其实已经保存。

在普通 QA 包里核对（Qwen3.5-9B Q4，预算 7 GiB，中文，用一个占内存的程序制造真实压力）：

- 加载模型时遇到压力：停止，并打开选择面板。选“使用低内存方式运行”后，同一模型写完全文。
- 已有正文时遇到压力：停止，正文和思考分开保留。
- 估算超过预算：先询问。“自动使用低内存方式”默认关闭。
- 没有自动降级，也没有自动换模型。退出重开后对话都在。

截图：`review/r030-*.png`。`4306da27` 有测试覆盖，没有再在包里制造一次压力去看文案。

### 2.4 其他修正

- `141f3ca5`：长对话跳到底部时，可能停在一片空白。修正后连续 8 次通过。
- `4b743cc9`：导出很大的对话时，自动保存还没写完就点“重新载入”，会被误报为冲突。
- `dcc2681f`：R071，图像页种子提示与描述文字重叠。QA 包里实看已分开，`review/r071-seed-notice.png`。

### 2.5 测试尾巴

- `testNamedProjectReopensInWorkbenchWithOriginalAssetsAndDraftsIntact`（`b3a34821`）：项目原来放在 Runner 的容器里，系统不许 D 写入。改放 `/Users/Shared/D-UITests`，通过。
- WP7（`45d5f4d9`）：起点 `ea2f58f9` 实测同样偏左 18 pt，不是后来引入的。运行条的辅助功能框没有随布局更新，修正后中心为 640。其后的 M63 读数已跑完并通过。
- 菜单 4 项：未跑，缺“辅助功能”授权。
- `scripts/test-workbench.sh`（`27263b20`）：能完整跑完并给出汇总，缺环境变量或数据时直接报错，变量写在脚本开头。

## 3. 测试汇总

### 3.1 `scripts/test-workbench.sh`，最终源码 `dcce017f`

退出码 0。共 2,704 项：通过 2,665，失败 0，已知且用户接受 1，跳过 38。日志 `tests/script5.log`。

- 已知，用户接受：`categoryFeedbackUsesTheUnengagedSlotInBothRenderingBranches`。
- 跳过的都是测试自己写明的条件不满足，本轮没有新增跳过：

| 原因 | 数量 | 测试 |
|---|---|---|
| 需要指定真实模型、真实生成结果或历史项目 | 21 | `adoptFullSizeLibraryReadOnly`、`fixedLTX25OriginalResourcesUseProductionPreparation`、`pinnedIncomplete9BFolderAndWrongDigestAreDistinct`、`actualFullWanDirectoryImportsWithoutReadingExtras`、`realPreparedPackPassesApplicationVerifier`、`fixedPitchContentRevisionPassesActualEngineAdmissionAndPinsLease`、`realImagePublishesReopensAndExports`、`approvedInstalledWeightsRemainUnchanged`、`vlmInstalledWeightsUsePinnedContentIdentity`、`verifiedModelAndProductionContextForExistingCLI`、`actualCLIAnswersPersistWithExactSubmittedContext`、`offeredSinglePromptNode`、`frozenQuestionAcrossInstalledModelsAndCustomTemplate`、`recordedActualChannelsSurviveIndependentReopen`、`measureRepeatedReadOnProjectCopy`、`realWASIAnalysisArtifactsAndIndependentRestore`、`realGuestFailuresRetainDiagnosticsWithoutPublishingAndCanRetry`、`realCancellationKeepsDraftThenNextRequestWorks`、`r51CompiledInkAvailabilityAndHistory`、`realSmokeOutputPublishesReopensAndExports`、`b4PrepareNativeProgramProject` |
| 需要联网或本机服务 | 6 | `explicitlyEnabledPublicPageUsesProductionTransport`、`publicRedirectAndFragmentUseProductionTransport`、`realAuthorizedSearchAndWholePage`、`actualPinnedConformanceServerRoundTripAndLocalCancellation`、`actualClientToolsBelongToOriginAndBackupNeverReplays`、`optionalExplicitLoopbackProbe` |
| 需要可见的原生窗口，按开关单独运行 | 5 | `candidateOrdinalsAndSelectionFollowReferenceNotRow`、`nativeCompactOperationTreeIndentsEveryExpandedLevel`、`nativePausedBatchDockButtons`、`nativeSiblingPopupClickReachesCapturedAction`、`nativeCanvasDropReceiverAcceptsProgramAndRegisteredModel` |
| 只在专门的测量或子进程里运行 | 3 | `historyHundredRuns`、`isolatedStoreLifetime`、`start03LiveTailSamples` |
| 需要两个可挂载的测试卷 | 1 | `r51MountedVolumesReuseTheSamePath` |
| 当前没有编入的登记模型 | 2 | `adapterMustValidateTheRegisteredRevision`、`compiledCatalogAndDraftsUseExactWeightsEvenAfterWithdrawal` |

### 3.2 其他

| 测试 | 结果 |
|---|---|
| 根包（DInference、DRuntime），`f1add22e` 之后源码未再改 | 132 项 Swift Testing 和全部 XCTest 通过，`tests/foundation1.log` |
| J11 五条路线 × 两种语言，最终 QA 包 | 10 次通过，失败 0 |
| F3 `testSixEntriesAndFiveReopens`，最终 QA 包，英文界面 | 通过 |
| F3 访达双击用例 | 未跑：要求改默认关联 |
| 应用内拖放、换页拖放、具名项目重开、工作流几何与 M63，Debug | 通过 |
| 菜单 4 项 | 未跑：缺“辅助功能”授权 |
| 界面一致性检查 | 通过，基线没有提高 |

J11 过程中有 12 次运行在准备阶段就中止：左栏标签不对、右栏收着、初始数量填错、残留附件、上一个项目还在等保存询问。都不是产品失败，改好准备步骤后重跑通过，日志保留为 `tests/xc/q4-*`。

## 4. 二级问题

### 4.1 本轮按已有证据关闭

R022、R032、R038、R039、R041、R043、R045、R046、R050、R051、R053–R059，以及三级 R071。R022 由本轮补证：把文字文件拖到图像输入框，中英文提示都写出资产名，`review/r022-named-error-*.png`。R032 的窗口菜单与程序坞由 D-RUN-01 P16 读回。R041、R046 的证据没有穷尽所有控件和文件名，按代表项关闭。

### 4.2 待用户决定

| 项 | 用户会遇到什么 | 现状 | 建议 |
|---|---|---|---|
| I012 长对话开旁白时查找卡死 | 用旁白的人在很长的对话里查找，窗口可能停住 | 已限制旁白对远处消息的检索，未复测 | 1.0 前。同意开旁白后做三次；三次都不重现可降级 |
| R029 侧栏开关偶尔没反应 | 点一下侧栏开关没有动作 | 本轮拖放前后的侧栏点击全部生效，其中一类丢点击已查明并修正（2.2）。没有做三种节奏各 50 次 | 1.0 前由用户日常使用确认，再遇到就重开 |
| R033 切换项目后背景图消失 | 自选背景变回纯色 | 已修，缺六种操作的双语对照图 | 1.0 前补图，不改代码 |
| R047 资源库分区与类型 | 个别资产可能归错类 | 50 个文件分类全对，未发现错误 | 可关闭，发现错例再开 |
| R048 从照片、Safari 拖图 | 拖入没反应或报错被挡 | 已改。访达来源实测正常，“照片”和 Safari 未测 | 1.0 前由用户各拖一次（第 6 节） |
| R010 报错文字改写 | 少数短暂状态的说法不统一 | 核心路径已改 | 其余 1.0 之后 |
| R037、R049 节点卡片与容器外观 | 拖出来的是一条文字；容器看不出内容 | 只在独立分支 `codex/node-card-20261212` | 1.0 之后，接不接纳由用户决定 |
| I020 商店版安装、升级、恢复 | 从商店装的版本可能与开发版表现不同 | 没有商店产物，测不了 | 随发行事项处理，提交商店前必须做 |

### 4.3 本轮新登记（R072–R077）

| 现象 | 说明 |
|---|---|
| 把别的项目的条目拖进资料库分类，没有反应也没有提示 | 本项目的条目正常。规则是只收本项目的条目，缺一句说明 |
| 画布上 ⌘Z 不撤销节点操作（不登记） | 设计如此：⌘Z 留给文字编辑，画布撤销是 ⌥⌘Z（实测拖放后立即有效），也可从“编辑 → 节点编辑”里点。多数人会先按 ⌘Z |
| 浅色外观下，资料库列表选中行是亮蓝底深色字 | 标题下面的小字几乎看不清 |
| 应用内选英文、系统是中文时，菜单栏中英混排 | “文件、编辑、显示”由系统提供，仍是中文 |
| D 拒绝一部分普通 H.264 视频 | 带重排帧的文件会被拒绝 |
| 文件拖到顶部工具条上松手，会在工具条下方加一个节点 | 节点有一部分被挡住 |
| 冷启动重开具名项目后，窗口按钮旁出现一个白色文稿图标 | 只看到一次 |

## 5. 候选包

两包来自同一产品提交 `dcce017fee9d441a7d489449eb49d8445616b5a9`，build 都是 `2026.12.24-0718`，产品输入 SHA-256 都是 `fc038c28d6a36bb7afccc7c128512569987c02045bcf872edd58a76808f749ec`。签名校验通过，带沙盒，没有共享组。

| 包 | Bundle ID | 可执行文件 SHA-256 | 状态 |
|---|---|---|---|
| 全新包 `candidates/clean/dcce017f…/D.app` | `first-test.D.preview.close02v20261224` | `785b4d54e53aca7b8ebd5506723b06eac5f4dbe94d57b8bb3320c757d326a5ed` | 没有启动过，容器不存在 |
| QA 包 `candidates/qa/dcce017f…/D.app` | `first-test.D.preview.close02qa5v20261224` | `e2e8fb506efe987e5bb570eed43e4628249d87627fb91228662fee0b7f5a1476` | 本轮用于验收，已正常退出 |

## 6. 需要用户本人做的

### 6.1 访达双击（R001）

本轮没有改默认关联，所以先指定一次打开方式。请用自己不在意的项目副本做。

1. 在访达里选中一个 `.dproject` 副本，右键 → 打开方式 → 其他，选中全新包 D.app。不要勾“始终以此方式打开”。应看到 D 打开，工作流在 20 秒内出现。
2. D 开着，用同样方法打开另一个副本。应切到第二个项目，窗口大小不变。
3. 在第二个项目里加一个节点，不保存，再打开第一个。应出现询问。
   - 点“取消”：留在第二个项目，新节点还在。
   - 再打开一次，点“保存并关闭”：切过去；回到第二个项目时新节点还在。
   - 再改一处，再打开一次，点“不保存并关闭”：切过去；回到第二个项目时，这次改动不在。
4. 最小化 D 的窗口，再从访达打开。窗口应回到屏幕上。
5. 要测真正的双击：在访达“显示简介 → 打开方式”里，只给这一个副本选全新包，不要点“全部更改”。然后双击重复第 2、3 步。

任何一步没有反应、一直显示“正在读取”，或点击失效，都算没通过，请记下步骤号。

### 6.2 授权

- “辅助功能”：给运行测试的程序，用于菜单 4 项。
- 旁白：同意开启后做 I012 的三次查找。
- 从“照片”和 Safari 各拖一张图到快速生成的图像输入框，再随意点几处。这要动用户的照片图库和浏览器窗口，所以没有代做。

## 7. 与 main 的差异与合入前检查

- `origin/main` 是 `2580d46a289195de5c416f8f0183c1337cd5a8a7`，也是两者的共同祖先，可以快进合入，没有冲突。
- 产品提交 `dcce017f` 领先 212 个提交：290 个文件，新增 33,414 行，删除 2,296 行。108 个新文件，182 个修改，没有删除文件。本记录是其后的纯文档提交。

| 位置 | 文件 | 新增 | 删除 |
|---|---|---|---|
| `Packages/UI/Sources` | 103 | 12,395 | 1,766 |
| `Packages/UI/Tests` | 52 | 10,266 | 162 |
| `docs`（含 31 张图） | 87 | 5,604 | 4 |
| `scripts` | 12 | 2,564 | 121 |
| `Backends` | 15 | 1,125 | 46 |
| `D`、`DTests`、`DUITests` | 12 | 1,273 | 180 |
| `Sources`、`Tests` | 5 | 153 | 16 |
| `ModelNodes`、`D.xcodeproj`、`Vendor` | 4 | 34 | 1 |

- 工程文件只加了 `DUITests` 的授权文件引用。应用自己的授权没有变，新授权只给测试 Runner，范围是 `/Users/Shared/D-UITests/`。
- 没有密钥样式的内容、冲突标记和空白错误。最大的新文件 0.7 MB。
- 新增内容里没有个人主目录路径。旧文档有 3 处，main 上就有。
- 合入前还差：设计方用全新包复试、第 6 节的真人项目、I012 的结论。

## 8. 可清理的旧产物

只列清单，没有删除任何东西。大小为 2026-12-24 用 `du` 测得。各项加起来超过磁盘实际占用，说明有共用的数据块，删除后释放的空间会比表里少。外盘现余约 25 GB，打一个包过程中会临时用掉十几 GB。

路径相对 `D-Development/AgentTrials/`。

| 建议先清 | 大小 | 说明 |
|---|---|---|
| `D-REL-01/run-20261224-close02/candidates/qa/` 下 `f72d5616`、`f1add22e`、`9cdef795`、`cd23fc58` | 23.6 GB | 本轮被取代的 QA 包 |
| 同轮 `candidates/failed-qa-1`、`base-build`、`base-ea2f58f9`、`tmp` | 14 GB | 本轮失败的打包、起点对照和临时文件 |
| `D-REL-01/run-*-nonvisual-r1` 到 `r5` | 232 GB | 依次 8.6、107、22、51、43 GB，先确认证据是否还要 |
| `D-REL-01` 的 r6–r10、r51–r53 | 约 167 GB | 48、30、24、21、12、12、12、8.1 GB |
| `D-REL-01` 的 start01–03、close01、fix06、d1-product、glass04、run01 | 约 110 GB | close01 的全新包已复试通过，21 GB |

| 需要逐个确认 | 大小 |
|---|---|
| `D-UI-CONSOLIDATED-01` | 409 GB |
| `D-PORTABLE-KIT-01` | 395 GB |
| `D-RELEASE-FREEZE-01` | 353 GB |
| `D-KIT-USABILITY-01` | 78 GB |
| `Claude-Trial-20261213-Models`（模型，先核对） | 45 GB |
| `D-UI-HIT-01`、`D-UI-MENU-01`、`D-UI-LOCAL-GLASS-01`、`D-UI-CONSISTENCY-01` | 27、25、14、13 GB |
| `D-NODE-LANGUAGE-01`、`D-VIDEO-MODELS-01`、`D-RENDERING-WORKSPACE-01` | 8、7、6.8 GB |

不要清：`D-UI-GLASS-01`（110 GB，里面的 DerivedData 正在共用）、`D-Development/Models`、`BuildCaches`（D-Workbench 5.8 GB、D-MLX 4.5 GB，删了要重编）。

本轮在别处留下的东西：

- `~/Documents/J11-zh.dproject` 和 `~/Documents/请写一篇三千字的文章，介绍山城的傍晚。.dproject`：施工时误按“新建项目”生成，几乎是空的，可以删。
- `~/Library/Containers/first-test.D.preview.close02qa*`、`first-test.close02x20261224.*`：测试容器。
- `/Users/Shared/D-UITests`：108 MB，测试用的共享目录。
- 共用 DerivedData 里的 `close02-*` 测试配置，以及一份去掉沙盒的测试 Runner。
