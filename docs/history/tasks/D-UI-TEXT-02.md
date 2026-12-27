# D-UI-TEXT-02：报错与状态文字改写（第一批）

规格 r1（2026-12-03）。由产品负责人与设计方提供。稳定规则见[协作规程](../../MULTI_AGENT_WORKFLOW.zh-CN.md)。

## 背景

TEXT-01 阶段 1 做了两件事：
- 全量盘点：`D-UI-TEXT-01-inventory.tsv`，8,196 行；
- 应用了第一批 85 行。

本任务是阶段 2：把用户会看到的报错和状态文字，按 A/B/C 原则改写。

第一批的范围是 r5 末次盘点（`8dfb4aa`）里 `reachable=yes` 的报错和状态，共 322 行：
- 确实需要改的 97 行；
- 另有 4 行需要先查清含义；
- 其余 221 行已经符合原则，不改。

盘点里 `reachable=unproven` 的部分下一批再做。

## 原则（沿用 TEXT-01）

| 类 | 含义 | 写法 |
|---|---|---|
| A | 用户能处理 | 先说发生了什么，再说怎么做 |
| B | 底下的东西变了 | 说什么变了、用户的内容有没有变、怎么做 |
| C | 内部检查没通过 | 说是哪个对象、说“未做任何更改”。不出现内部字段名。技术细节由已有的“原始错误”折叠区显示（key 与参数） |

本批另外统一的写法：
- **“工作流”**：概念名用“工作流”，不用“流程”（07 术语表）。
- **“重试保存”**：“恢复保存”一律改为“重试保存”，与按钮 `common.action.retrySaving` 同名。
- **“停止”**：运行中止统一叫“停止”，不叫“取消”，与停止按钮一致。
- **进行中的状态**：用“正在…”，不用“…中”。“排队中”例外。
- **种子**：中文界面里写“种子”，不写 Seed。
- **单位**：给用户看的大小写 MB，不写 MiB。上限的精确值留在“原始错误”里。
- **占位符**：正文可以不用某个参数，例如从 0 起算的序号、内部位置路径；它仍在“原始错误”里显示。
  - zh 与 en 用到的占位符必须相同。
  - 如果检查脚本要求正文用到全部参数，不要自行加回，回报给设计方。

## 改写表

`docs/tasks/D-UI-TEXT-02-rewrite.tsv`，101 行。

**列**：`key`、`action`、`class`、`zh_now`、`en_now`、`zh_new`、`en_new`、`note`。

**action 的两种值**：
- **改**（97 行）：用 `zh_new`、`en_new` 替换两份语言包里的值。
- **待查**（4 行）：不改文字。按 `note` 回报以下三项，下批再写：
  - 触发条件；
  - 界面位置；
  - 相关概念在界面上的名字。

**格式**：
- 文字里的换行就是真换行，与阶段 1 的 TSV 相同。
- 应用前逐行核对 `zh_now`、`en_now` 与语言包当前值一致：
  - 不一致的行跳过，列进记录；
  - 如果该 key 已被 D-LEGACY-01 删除，记为“随旧工作区删除”。

## 顺序与依赖

- 在 D-FIX-01 和 D-LEGACY-01 完成之后做。
  - D-LEGACY-01 会删掉只属于旧工作区的 key，本表已避开明显属于旧工作区的行（文字文稿、声音创作、资料问答等）。
  - D-FIX-01 自带参考图的新文字，不在本表里。
- 只改语言包的值，不改 key，不改代码。

  例外：`ProjectSession.swift:1867` 的硬编码 `"SwiftF0 0.1.2 · 固定开发资源"` 改走语言包。
  - 新 key：`workflow.model.builtInPitchName`，写法同 `workflow.model.registeredKleinName`；
  - zh：`SwiftF0 0.1.2 · 内置`；
  - en：`SwiftF0 0.1.2 · Built-in`。

  这一项解决 TEXT-01 记录里“固定开发资源”与“资源”禁词的冲突。

## 另外回报（只列，不改）

1. **“流程”**：两份语言包里仍含“流程”（中文）的全部值。列出 key、所在界面、当前文字，下批统一改。
2. **“恢复保存”**：仍含“恢复保存”的全部值，同样只列。

## 验收

1. **应用结果**：
   - 应用的行数、跳过的行数，跳过的列出原因；
   - 4 行“待查”的回报。
2. **检查**：
   - TEXT-01 的盘点脚本复跑，13 项语言检查为零；
   - `scripts/check-ui-consistency.py` 通过。
3. **英文宽度**：改动的状态词在它们出现的位置截图，中英各一：
   - `workflow.jobStatus.*` 六个；
   - `workflow.stepStatus.running`；
   - `workflow.progress.quick.cancelling`。

   这些都在宽度固定的位置。其余改动都是可以换行的提示，不单独截图。窄位置沿用 GLASS-01 `10` 第 4 节的核对清单。
4. **回复里直接插图**，中英各一张：
   - 对话导入：用一份结构损坏的 Open WebUI 文件导入，得到的提示；
   - 节点工作流：一个停止后的节点状态；
   - 工作流运行前“请先结束录音，或重试保存”的提示（能触发的话）；
   - 关闭项目时“还有结果没有保存”的提示（能触发的话）。

## 规格

- task_id：D-UI-TEXT-02；spec_revision：r1。
- 本批 source_base：`8dfb4aa4e947bc3d3b4bba1c943f504096478f46`。文字施工基线另取 D-FIX-01 与 D-LEGACY-01 完成后的同线提交。
- 允许路径：
  - 两份语言包；
  - `ProjectSession.swift`（只限 SwiftF0 那一处）；
  - 本任务文件及 TSV。

## 工作包

| WP | 内容 | 停点 |
|---|---|---|
| WP1 | 核对并应用改写表；SwiftF0 | |
| WP2 | 回报“待查”和两项只列的清单 | |
| WP3 | 验收；回复里插图 | 停点 B |

## 记录

（应用结果、跳过原因、回报与截图写在这里。）


### r6 开工条件核对

FIX-01 仍有开放的一级项；LEGACY-01 在 WP0 核实有真实旧项目只能从原入口查看未发布文稿、摘录和录音备注。按第 6 段的依赖，本期 101 行的改写和 SwiftF0 改动均未开始。当前两份语言包的 r6 改动归 FIX-01 的具体错误提示与操作，不计入本任务。

<a id="text02-designer-20261204"></a>
### 设计方结论 · 2026-12-04（取消开工条件）

上一版要求本任务等 FIX-01 和 LEGACY-01 都做完再开始，这个依赖定得过严。这 97 行只改语言包的值，与参考图的新 key、旧工作区的删除都不冲突。

本批第 2 段就做：
- 设计方已在 `9cc597f` 上复核，97 行“改”的 `zh_now`、`en_now` 与当前语言包逐字一致；
- 之后 LEGACY-01 删掉的 key，如果其中有本表改过的，照删，在记录里列出；
- 截图和中英实图随本批普通 App 验收一起做。


### r7 语言包与实际入口

在 `9cc597f` 的双语资源上核对 97 行旧值，全部匹配并应用。SwiftF0 的内置模型名称接入同一语言包。普通 App 的中英显示与截图另行验收。

| 待查位置 | 生产路径与结果 |
|---|---|
| 快速生成的输入错误 | 拖入类型不符的项目资产时显示资产 UUID 前八位；从访达拖入则显示文件名。见 QuickInputImport、QuickGenerationView。 |
| 人工确认草稿 | WorkflowCanvasView 的待确认文字超过 1 MiB（UTF-8）时，WorkflowController 保留先前草稿，并报告具体原因。 |
| 组合为自定义节点 | WorkflowToolPanel 的“创建并替换所选节点”调用 publishSelection，过期时给出 selectionChanged。旧 extractSelection 的 encapsulationGraphChanged 只找到测试调用。 |
| 内层节点按目标运行 | 条件分支和循环内部提供“返回上一级”。WorkspaceProjection 在预览与提交时都检查最外层，控制器的 outerWorkflowRequired 未证明可由普通界面触发。 |

改写后中文 123 个键含“流程”、6 个含“恢复保存”，两类交集 1 个；英文包均为 0。逐项位置及已有索引的可达性标注见外盘 `D-REL-01/run-20261204-r7/text/remaining-terms.tsv`。这两项只盘点，未实施额外改写。

普通候选 `792f96a3` 中，实际导入一份外层格式可识别、消息字段结构损坏的 Open WebUI 文件。两种语言都显示本批的结构错误摘要，导入按钮禁用。首次测试文件的标题在外层，实际命中另一条“不支持的格式”；验收使用更正后的专属文件。原图与窗口读回位于本轮 `normal/en/import/import-error.png` 和 `normal/zh-Hans/import/import-error.png`。

两种语言的已停止节点均在同一普通候选内打开。使用已保存且状态为取消的工作流和节点，分别核对窗口标签及截图。原图和实际显示读回在本轮 `workers/legacy-review/captures/`。这里只核对已停止状态的呈现；发起、取消一笔新推理和资源释放各有独立验收。

### r7 · 普通节点另一个 SwiftF0 标题入口

同一普通候选的中文工作流里，音高节点副标题实际显示了 `modelNode.owned.c135`。无障碍读回也含该键。图名和合成内容保持原样。此处由 `WorkflowGraphSurface.swift` 的 `WorkflowNodeCard.subtitle` 直接拼入 `modelDescriptor.title`，与本批指定的 `ProjectSession.swift` 显示入口分开。两份语言包已有对应标题。修复需要允许节点卡在展示时解析已有键，并在中英文核对卡片和辅助说明。原图在本轮 `evidence/child/after-792f96a36835b908ad46d7e2e3fea1ea53fa7a29/20261203T194447470239Z/light/prepare/scene-before-input.png`。

英文全新单次生成的任务框实际预填了中文“请写一个简短的创作提案。”，来源是 `WorkflowLanguageOperations.swift` 的 task 默认值。第一次输入验收只核对子串，把英文追加在该句后，已保留这次原始记录。该默认值超出本批 97 行改写范围，归 R010。原始界面读数在 `normal/en/j2-single-function-en/last-ax.txt`。

两次 J5 真实运行中，普通窗口底部清楚显示 “Verifying model integrity” 和“正在校验模型完整性”。同一画面左上方的步骤标签被侧栏遮住；该标签虽能通过辅助功能读取，无法作为文字在画面中可见的证据。任务状态、步骤状态和运行阶段的逐项来源及截图坐标分别见本轮 `workers/text-native/status-source.tsv`、`workers/text-native/j5-live-pixel-review.json`。

内盘录制暂存耗尽时，英文普通窗口实际显示 Quick Generation Has Unsaved Changes、系统错误 28 及 Continue Using D。空间恢复后，在原窗口选择继续使用，再正常退出，配置已归还。这里命中的是 Quick 自动项目退出提示；规格第 4 项要求的具名项目“还有结果没有保存”仍缺对应实图。工作窗口的原图在本轮 `native/support-run-5506c337-8b89-4eaf-9c7b-44bf094280e9/unsaved-after-instruments-enospc.png`。

<a id="text02-designer-20261204b"></a>
### 设计方结论 · 2026-12-04（r7 回执之后）

- **97 行与 SwiftF0 关闭。**
- **4 行待查的去向**：
  - `confirmDraftUnchanged`：在 D-UI-TEXT-03 C 部分写了正文；
  - `quick.input.issue.asset`：由 D-FIX-03 H3.2 改为显示名称；
  - `encapsulationGraphChanged`、`outerWorkflowRequired`：普通界面不可达，不改。
- **只列的两项**：“流程”123 处、“恢复保存”6 处，由 D-UI-TEXT-03 A 部分处理。
- **另外发现的两个问题**：
  - 英文默认任务文字是中文，由 D-FIX-03 H3.1 处理；
  - 音高节点副标题显示内部 key，由 D-FIX-03 H4 处理。
- **验收第 4 条**：具名项目“还有结果没有保存”的实图仍缺，随本批普通 App 验收补上。
