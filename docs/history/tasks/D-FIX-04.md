# D-FIX-04：思考型模型的首次对话、模型名称与切换项目时的未保存确认

规格 r1（2026-12-05）。由产品负责人与设计方提供。稳定规则见[协作规程](../../MULTI_AGENT_WORKFLOW.zh-CN.md)。

## 背景

| 项 | 问题总表 | 级别 | 内容 |
|---|---|---|---|
| K1 | R021 | 一级 | 最终普通包 `609857ad`：空库首条消息，中英文都把 4,096 token 用在思考上，正文为空 |
| K2 | R010 | 二级 | 选了 Qwen3.5-9B 后，对话标题下的副标题显示 `text:` 加修订号 |
| K3 | R001 | 一级 | 有未保存改动时打开另一个项目，没有取得保存确认（组件层核对） |

D-FIX-03 H1 已经替换掉 256 的旧默认值，H1.4 的提示也已上线。K1 是它的后续。

### 设计方的判断

D 现在给 Qwen3.5-9B 用的是通用采样值：温度 0.7、Top P 0.95，没有开 Top K，存在惩罚为 0。

Qwen3.5 模型说明给出的推荐值如下：

| 情况 | 温度 | Top P | Top K | Min P | 存在惩罚 | 重复惩罚 |
|---|---:|---:|---:|---:|---:|---:|
| 思考开启（一般任务） | 1.0 | 0.95 | 20 | 0 | 1.5 | 1.0 |
| 思考关闭（一般任务） | 0.7 | 0.8 | 20 | 0 | 1.5 | 1.0 |

社区对这一点的说法一致：存在惩罚 1.5 是用来防止思考打转的。

另外，模型说明建议大多数问题的输出长度用 32,768 token。在 16 GiB 的 Mac 上这不现实，所以需要“思考上限”：思考快用完额度时，让模型收尾、开始回答。

### 用户的决定（2026-12-05）

- 采纳上面两项：推荐采样值和思考上限。
- **这些机制都要在界面上看得见、调得了。**
- 模型没有写出正文时，要显示思考过程，并明确告诉用户没有生成正文。
- 要不要加大推理额度，由用户按自己的机器配置决定。D 不自动加大。

## K1 · 推荐采样值、思考上限、没有正文时的呈现

### K1.1 · 推荐采样值

**适用范围**：`d.model.qwen35-9b` 和 `d.model.qwen38-27b` 两个操作。`d.model.language`（Qwen2.5）不变。

**新的默认值**：新建的节点、新对话里选模型时生成的设置、新的快速生成草稿，按“思考开启”的推荐值填入：
- 温度 1.0；
- Top P 0.95；
- Top K 20；
- Min P 0；
- 存在惩罚 1.5；
- 重复惩罚 1.0。

**Qwen3.8-27B**：读它在固定修订号下的模型说明（模型目录里的 README，或 Hugging Face 同一修订号的页面）。
- 有推荐值，就用它的，并把原文出处写进记录；
- 没有推荐值，就保持现在的默认值，并且在这个模型上不显示 K1.1 的按钮，记录里写明。

**已保存的值不变**（同 FIX-03 H1.2）：已有的节点、对话设置、预设里存着的值照旧，不迁移，“按原设置重新生成”也照旧。

**“使用推荐采样值”按钮**：
- 按当前“思考”设置的实际效果，填入上表的一行。“按模型默认”按模型的实际默认来判断，Qwen3.5 默认开启思考。
- 一次改六个字段，计为一次可撤销的修改。
- 不会在用户改“思考”时自动改采样值。

**状态文字**：按钮旁边一行，按当前六个值显示其一：
- 当前：思考时的推荐值
- 当前：不思考时的推荐值
- 当前：自定义

**核对采样器**：用单元测试证明这三个参数真的生效，不要只是被接收：
- 存在惩罚 1.5 时，已出现过的 token 的 logit 恰好减 1.5；
- Top K 20 时只在前 20 个里采样；
- Min P 0 时不做过滤。

常驻和分层两种加载方式都要覆盖。

### K1.2 · 思考上限

**新字段** `thinkingBudgetTokens`，整数，只加在两个 Qwen3.5/3.8 操作上。

- 默认 0，表示“自动”：输出 token 上限的四分之三，向下取整。
- 有效范围是 0 到输出 token 上限。超出范围时报错，key 为 `workflow.issue.thinkingBudgetRange`。
- 等于输出 token 上限，表示不提前结束思考。

**机制**：生成时数模型在思考段里产出的 token。到了有效上限，模型还没自己写出 `</think>`，就：
1. 停止采样；
2. 在已生成的内容后面接上一段固定的收尾文字和模板的结束标记：
   `\n\nConsidering the limited time by the user, I have to give the solution based on the thinking directly now.\n</think>\n\n`
   这是 Qwen3 技术报告里控制思考长度的做法。结束标记以模型聊天模板为准。
3. 接着采样正文，直到模型结束或用完输出上限。

收尾文字占用输出上限。它要满足：
- 不出现在界面的“思考过程”里；
- 保留在原始模型文字和技术信息里。

**实现要求**：
- 在后端生成层实现，常驻和分层两条路径都要覆盖。
- 可以结束当前迭代器，再用同一个 KV 缓存接着生成。不能重算或重新采样已生成的 token。
- 存在惩罚的上下文包含已生成的 token。
- 思考关闭，或模型没有思考段时，这个字段不起作用。

**每次回答都要记下**以下三项，并冻结进这次回答：
- 有效思考上限；
- 思考用了多少 token；
- 思考怎么结束的：`model`（模型自己结束）、`budget`（达到上限，由 D 结束）、`notEnded`（用完了输出上限）。

旧回答没有这些字段，按“未记录”显示。

### K1.3 · 界面

**对话 › 高级模型设置。** 上半部分（`parameterFields(advanced: false)`）按这个顺序显示：
1. 思考（原来在下半部分，挪上来）
2. 输出 token 上限
3. 思考 token 上限
   - 字段下方一行说明，用 `fieldHelp` 机制；
   - 再下一行是实时算出的分配（见下面的表）。
4. 温度
5. Top P
6. “使用推荐采样值”按钮和状态文字，下面一行灰字说明。

下半部分其余字段保持现在的顺序：Top K、Min P、存在惩罚、重复惩罚等仍在下半部分。

**实时分配文字**，三种情况取其一：

| 情况 | key |
|---|---|
| 正常 | `chat.thinkingBudget.summary` |
| 思考上限等于输出上限 | `chat.thinkingBudget.unlimited` |
| 思考已关闭 | `chat.thinkingBudget.thinkingOff` |

**快速生成和画布节点检查器**：凡是出现“思考 token 上限”字段的地方，都同样显示说明和实时分配。字段组件共用，不另写一份。按钮和状态文字在三处都显示。

**这次回答的详情**：在“结束原因”下面加两行：
- 思考用量：{count} token；
- 思考结束方式。

**回答气泡：达到思考上限，且有正文。**
- 正文照常显示；
- 思考过程照常折叠；
- 提示区多一行次要文字 `chat.notice.thinkingBudgetReached`。

**回答气泡：没有正文。** 只要正文为空，不论原因：

1. 气泡第一行是醒目的提示：带警示图标，主色文字。内容为 `chat.notice.noAnswer` 后接一个原因句：

   | 原因 | 原因句的 key |
   |---|---|
   | 思考没结束就用完了输出上限 | `chat.notice.outputLimitDuringThinking`（改写） |
   | D 结束了思考，但模型没写出回答 | `chat.notice.noAnswerAfterBudget` |
   | 模型自己正常结束，却没有正文 | `chat.notice.noAnswerAfterStop` |
   | 用户停止或中断 | 沿用 `partial.stoppedReasoning`、`partial.interruptedReasoning`，不加 `noAnswer` 前句 |

2. 提示行里有一个“调整上限…”按钮，只在对话里出现。点了以后：
   - 打开当前对话的设置栏；
   - 展开“高级模型设置”；
   - 焦点放在“输出 token 上限”。
3. 下面是展开的思考过程：
   - 标题为 `partial.reasoning`；
   - 补上“复制思考内容”按钮（现在只在有正文时才有）。
4. 同一个气泡里的摘要行不再重复“没有正文”“达到上限”这类意思。

快速生成和画布的结果视图通过 `PartialOutputPresentation` 用同样的句子，不带按钮。

### K1.4 · 文字

先实装 TEXT-04，再加下面这些。key 都是新的，标“改写”的除外。

| key | zh | en |
|---|---|---|
| `workflow.operation.d.model.qwen35-9b.field.thinkingBudgetTokens` | 思考 token 上限 | Maximum reasoning tokens |
| `workflow.operation.d.model.qwen35-9b.field.thinkingBudgetTokens.help` | 0 为自动：输出 token 上限的四分之三。思考用到这个数时，D 会让模型停止思考、开始回答。设为与输出 token 上限相同，就不会提前结束思考。 | 0 means automatic: three quarters of the maximum output tokens. When reasoning reaches this limit, D asks the model to stop reasoning and start answering. Set it equal to the maximum output tokens to never end reasoning early. |
| `workflow.operation.d.model.qwen38-27b.field.thinkingBudgetTokens`、`.help` | 同上 | 同上 |
| `workflow.issue.thinkingBudgetRange` | 思考 token 上限须在 0 到输出 token 上限之间。 | Maximum reasoning tokens must be between 0 and the maximum output tokens. |
| `chat.thinkingBudget.summary` | 本次最多思考 {reasoning} token，至少留 {answer} token 给回答。 | Up to {reasoning} tokens for reasoning, at least {answer} for the answer. |
| `chat.thinkingBudget.unlimited` | 思考可以用满输出上限；D 不会提前结束思考，回答可能为空。 | Reasoning can use the whole output limit. D won’t end it early, so the answer may be empty. |
| `chat.thinkingBudget.thinkingOff` | 思考已关闭，此项不起作用。 | Reasoning is off, so this has no effect. |
| `chat.sampling.useRecommended` | 使用推荐采样值 | Use Recommended Sampling |
| `chat.sampling.recommendedHelp` | 推荐值来自模型说明。思考开启和关闭时推荐值不同，按当前的“思考”设置填入温度、Top P、Top K、Min P、存在惩罚和重复惩罚。 | Recommended values come from the model card and differ with reasoning on or off. D fills in Temperature, Top P, Top K, Min P, Presence penalty and Repetition penalty for the current Reasoning setting. |
| `chat.sampling.state.thinking` | 当前：思考时的推荐值 | Current: recommended for reasoning |
| `chat.sampling.state.nonThinking` | 当前：不思考时的推荐值 | Current: recommended without reasoning |
| `chat.sampling.state.custom` | 当前：自定义 | Current: custom |
| `chat.notice.noAnswer` | 模型没有生成正文。 | The model didn’t write an answer. |
| `chat.notice.outputLimitDuringThinking`（改写） | 思考用完了输出上限（{limit} token），还没开始回答。可以调高输出 token 上限，或调低思考 token 上限，再重新生成。 | Reasoning used the whole output limit ({limit} tokens) before an answer started. Raise Maximum output tokens or lower Maximum reasoning tokens, then regenerate. |
| `partial.lengthReasoning`（改写） | 思考用完了输出上限，还没开始回答。可以调高输出 token 上限，或调低思考 token 上限，再重新生成。 | Reasoning used the whole output limit before an answer started. Raise Maximum output tokens or lower Maximum reasoning tokens, then regenerate. |
| `chat.notice.noAnswerAfterBudget` | 思考达到上限（{limit} token）后，模型没有写出回答。可以调高输出 token 上限后重新生成。 | After reasoning reached its limit ({limit} tokens), the model didn’t write an answer. Raise Maximum output tokens and regenerate. |
| `chat.notice.noAnswerAfterStop` | 模型结束了这次回答，但没有写出正文。可以重新生成。 | The model finished without writing an answer. You can regenerate. |
| `chat.notice.thinkingBudgetReached` | 思考达到上限（{limit} token），D 已让模型停止思考并作答。调高思考 token 上限，回答可能更完整。 | Reasoning reached its limit ({limit} tokens), so D asked the model to stop and answer. A higher reasoning limit may give a more complete answer. |
| `chat.notice.adjustLimits` | 调整上限… | Adjust Limits… |
| `chat.clarity.emptyBody`（改写） | 没有正文 | No answer |
| `chat.clarity.reasoningTokens` | 思考用量 | Reasoning tokens |
| `chat.clarity.reasoningTokenCount` | {count} token | {count} tokens |
| `chat.clarity.reasoningEnd` | 思考结束方式 | How reasoning ended |
| `chat.clarity.reasoningEnd.model` | 模型自行结束 | Ended by the model |
| `chat.clarity.reasoningEnd.budget` | 达到思考上限，由 D 结束 | Reached the reasoning limit; ended by D |
| `chat.clarity.reasoningEnd.notEnded` | 未结束：用完了输出上限 | Not ended: output limit used up |

### 验收

**1. 单元测试**
- K1.1 三个参数生效。常驻、分层两种加载方式各一组。
- 默认值：新节点用推荐值；已保存的 0.7、0.95、0、0 读回不变。
- 按钮按“思考”的实际效果填值，并且只记一次撤销。
- 思考上限：
  - 自动值的计算，包括输出 4,096、64、1 三种；
  - 范围校验；
  - 到点时接上收尾文字。用一个假模型，在第 N 个思考 token 时检查；
  - 模型自己先结束时不介入；
  - 思考关闭时不介入；
  - 三种结束方式的记录。

**2. 普通 App：空库首条消息（R021 的主验收）**

- 隔离空库，原位添加 Qwen3.5-9B Q4，新对话，全部用默认值。
- 中英文各问 3 个问题，每次都必须有非空正文：
  - zh：你好，介绍一下你自己。／帮我给一只橘猫起三个名字。／用三句话解释什么是光合作用。
  - en：Hi, tell me about yourself.／Suggest three names for an orange cat.／Explain photosynthesis in three sentences.
- 每次记录：
  - 思考用量；
  - 结束方式；
  - 正文字数；
  - 总用时；
  - 是否用了分层运行。
- 截图：中英各一张达到思考上限后的回答气泡。

**3. 普通 App：没有正文时的呈现**
- 输出上限 512，思考上限也设为 512，问一个需要推理的问题，重现“没有正文”。
- 核对以下几点：
  - 气泡第一行是 `noAnswer` 和原因句；
  - 思考过程展开，可以复制；
  - “调整上限…”打开设置栏，焦点在“输出 token 上限”；
  - 摘要行不重复。
- 截图：中英各一张。

**4. 普通 App：设置区**
- 截图：中英各一张高级模型设置上半部分。
- 把温度改成 0.3：状态变为“自定义”。
- 点“使用推荐采样值”：六个值恢复。
- 把“思考”改为“关闭”，再点一次：填入不思考时的推荐值。
- 撤销一次：回到上一组值。

**5. 普通 App：旧对话**

用 r8 留下的、存着 0.7 的旧对话：
- 设置里仍显示 0.7；
- 状态为“自定义”；
- 详情里思考用量显示“未记录”。

**6. 快速生成·文字（Qwen3.5-9B）和画布节点**

各取一张截图，核对字段、说明和实时分配都在。

## K2 · 对话副标题显示内部编号（R010）

### 现状

`ChatWorkbenchView` 标题区：
- `explicitModelChoices` 里找不到所选模型时，副标题直接显示 `modelID`；
- Qwen3.5-9B 的 `modelID` 形如 `text:<修订号>`。

### 规则

- 名称按“这次回答的详情”里已在用的方法解析：`WorkflowModelRoutes.draftChoice` → `SharedLibraryProjection.descriptor` → `ModelNodeUILocalization.title`。
- 都解析不出来时，显示已有的“未识别的模型”类文字。没有合适的 key，就新增 `chat.model.unrecognized`：zh“未识别的模型”，en“Unrecognized Model”。
- 普通界面任何地方都不显示 `text:`、修订号或其他模型编号。它们只留在技术信息里。
- 用 `?? id`、`?? modelID` 之类的写法把编号当名称兜底的地方，在 UI 目录下检索一遍，同样处理。逐处列进记录。

### 验收

1. 单元测试覆盖三种情况：Qwen3.5-9B、Qwen2.5、无法解析。
2. 普通 App 中英各一张截图：选中 Qwen3.5-9B 时的对话标题区。

## K3 · 有未保存改动时打开另一个项目（R001 的一部分）

### 说明

用户会在之后亲手做一次访达双击，确认原窗口有没有切过去。本批**不再做访达原生双击的取证**。

K3 只在组件层核对一件事：当前项目有未保存的改动时，经由 App 接收“打开文件”的同一入口打开另一个项目，用户会不会先看到保存确认。这关系到数据安全。

### 规则

保存确认出现之前，不得释放 A 的项目锁，也不得替换窗口内容。三个选项：

| 选择 | 结果 |
|---|---|
| 保存 | 保存 A 成功后，再打开 B。保存失败则停在 A，显示保存失败 |
| 不保存 | 放弃 A 的改动，打开 B |
| 取消 | 留在 A，改动保留，B 不打开 |

代码已经这样做的，补测试即可；没有做到的，修好。

另外在 Debug 构建里加上时间日志，供用户手动验证时对照：
- 收到打开请求；
- 取得目标锁；
- 文档读完；
- 画布首帧。

### 验收

1. 组件测试覆盖：三个选项、保存失败、A 没有改动时直接打开。
2. 记录里写明：现在的代码原本有没有做到，改了哪里。

## 规格

- task_id：D-FIX-04；spec_revision：r1；source_base：合入 main 后的 SHA（应为 `78246706`）。
- 允许路径：
  - K1：`Backends/MLX/Sources/DMLXBackend/**`、`Sources/DInference/**`；`DWorkbench` 的 Chat、Workflow/Operations、Nodes；`UI` 的 Chat、Quick、Workflow 视图；两份语言包；对应测试。
  - K2：UI 视图与测试。
  - K3：项目打开入口、`ProjectSession` 及其测试。
- 每项单独提交。语言包排在 TEXT-04 之后。

## 工作包

| WP | 内容 | 停点 |
|---|---|---|
| WP1 | K1.1 采样默认值、按钮、采样器测试 | |
| WP2 | K1.2 思考上限（后端与记录） | |
| WP3 | K1.3、K1.4 界面与文字 | |
| WP4 | K2 | |
| WP5 | K3 | |
| WP6 | 普通 App 验收 | 停点 B |

## 记录

K1 的推荐值仅用于新建 Qwen3.5/3.8 设置或用户点击推荐按钮。Qwen3.8 的思考行使用存在惩罚 0，关闭思考时用 1.5，依据固定模型说明第 251–253、500–503 行。[固定修订模型说明](https://huggingface.co/Qwen/Qwen3.8-27B/blob/1d4bf0f2ff6012fd82039f2fa52739d0dd7c60c0/README.md)

证据根为 `D-Development/AgentTrials/D-REL-01/run-20261205-r9`。已在真实采样器的常驻与分层两种参数下核对 logits、Top K 和 Min P。通过同一 KV 状态注入收尾的测试在 CPU 上执行，覆盖模型自行结束、关闭思考、额度耗尽、合成文本仅入原始记录等路径。证据为 `tests/sampling-r9.xcresult`、`tests/budget-recheck.xcresult`。

K2 将聊天标题接到已有的型号名称解析器。有库记录时匹配准确型号，只有目录型号时沿冻结操作与模型组合查名称，未知编号使用本地化的“未识别的模型”。检查了 Quick 标题、模型卡、回答比较、历史详情和节点属性。Quick 已有名称解析；模型卡详情的技术信息保留原编号。自定义工具的端口名称匹配使用端口键，与模型名称无关。

### r9 项目切换与设置兼容

旧版切换项目时会先写入草稿，用户没有保存选择。现在通过同一打开入口切换时，A 保留项目锁和窗口内容，等用户选择保存、放弃或取消。保存失败留在 A。确认期间暂停草稿自动保存，取消或保存失败后恢复；已生成待保存的成果仍走原保存路径。Debug 构建分别记录收到请求、取得锁、读完文档和画布首次绘制。

组件用两个独立具名项目覆盖保存、放弃、取消、保存失败及 A 无改动五个分支。测试在确认框打开时检查锁和磁盘内容，在取消或保存失败后等到 A 的草稿自行写回，再结束用例。五个分支均通过，见本批 `tests/k3-capture-drain-final.log`。访达真正双击切换原窗口仍由用户确认。

新建的聊天、Quick 文字草稿和画布节点均有六个采样字段。旧 Quick 草稿若缺少其中一项，仍可读取原值，推荐按钮在该草稿上暂不可用。现有逐字段写入接口不能在撤销时还原历史字段的缺省状态。可审差异在 `evidence/workers/uik1/quick-legacy-addendum.patch`；接入需要把 Quick 草稿所属的业务文件加入 K1 范围。

### r9 · 同一普通 Release 的首次对话

在 `8bac2bef`，英文、中文分别从隔离的空模型库用普通界面原位添加 Qwen3.5-9B Q4（`8b2b98c00a6b4d291155e4890773ca8f769aee53`）。每题新建独立对话，采用默认 4,096 输出、自动 3,072 思考上限和推荐采样。六次都在分层路线生成非空正文，均正常结束。两个语言各有一题实际触及思考上限，继续写出正文。两组均正常退出、冷开，核对了原回答、思考记录和所选模型。结果保存在隔离配置的自动工作区。

| 语言及题目 | 思考 token | 思考结束 | 正文字符 | 生成秒数 |
|---|---:|---|---:|---:|
| 中文 · 自我介绍 | 1,027 | 模型自行结束 | 532 | 618.26 |
| 中文 · 橘猫名字 | 3,072 | 达到上限 | 472 | 1,563.80 |
| 中文 · 光合作用 | 1,963 | 模型自行结束 | 104 | 928.83 |
| 英文 · 自我介绍 | 1,284 | 模型自行结束 | 2,207 | 814.45 |
| 英文 · 橘猫名字 | 3,072 | 达到上限 | 340 | 1,448.28 |
| 英文 · 光合作用 | 687 | 模型自行结束 | 357 | 344.02 |

证据为本批 `evidence/ordinary-qwen-requests.tsv` 与两种语言 `normal/` 下的具名 first 场次。原始回答、双语标题、达到思考上限后仍有正文的窗口图和原配置恢复都按场次保留。

等额的 512 输出／512 思考上限在两种语言都取得 512 个思考 token、0 正文、原始终止原因 length。英文耗时 239.01 秒，中文耗时 240.60 秒。两边都从真正的回答核到提示与原因只出现一次，思考已展开；通过按钮实际复制的文本与保存思考逐字相同，剪贴板随后还原。“调整上限…”打开设置并把焦点放入输出上限。英文首个检查把高层状态 incomplete 当作终止原因，遗漏已成立的额度耗尽；另从同一已保存回答补验界面，未发起第二次英文推理。原图在 `normal/en/R9 observe-limits en 14dcd798/` 和 `normal/zh-Hans/R9 limits zh-Hans 6747f0f7/`。

高级设置鼠标实测发现，`8bac2bef` 的数值输入框会截获 ⌘Z。点击推荐按钮已写入六个值，但一次撤销只把温度 0.7 改回 1.0，Top P 仍为 0.8。`74ff901d` 将该动作绑定到按钮所在的窗口：同一组活动数值输入先结束编辑再登记整组修改，保留其他窗口的撤销记录和未确认的输入法组字。画布仍用图自身的一次修改。原生组件在两扇窗口中实测标准撤销、重做、六个值、其他窗口及组字。修前鼠标证据为 `normal/en/R9 settings en de3b5375/receipt.json`。

在 `74ff901d` 普通窗口，第二次点击后可整组撤销，真实首击仍未达标。真实控件对照读到首击已将六项写入；退出编辑的旧绑定又写回 0.3。只拦截旧绑定后，还会由新绑定将程序格式化显示的“1.0”记作手工输入，从而破坏撤销所需的原始文本快照。`90acd5b1` 在明确替换采样设置后使旧数值回调失效，并仅在该组数值框未编辑、原始文本为空时忽略等于当时显示值的回声。随后真实输入 0.47 和只改格式的 0.470 都可保留。修前普通场在 `normal/en/R9 settings-physical en 719c5e29/`；同构正反对照在 `evidence/workers/k3andtest/sampling-first-click/` 与 `sampling-guard/`。

在真实聊天设置的窗口组件测试中，输入 0.3 后一次按下推荐按钮即写入六项，通过系统撤销操作还原六个原值及原输入。独立的另窗与输入法对照也通过。实测输入属于测试项目，未改历史会话。

### r9 · 推荐按钮在普通候选上的复验

普通 Release `f257490f` 已在中英文设置窗口验证。英文温度框输入 0.3 后，鼠标只点一次，0.109 秒后读回 1.0。关闭思考再点推荐，将六项设为 0.7、0.8、20、0、1.5、1；按一次 ⌘Z 还原 1、0.95、20、0、1.5、1。两种语言都已保存原图与读数，分别在 `normal/en/R9 settings-physical en 4d2fa9f0/` 和 `normal/zh-Hans/R9 settings zh-Hans c578207d/`。

从同一份 r8 历史对话冷开，两种语言都保留温度 0.7，六项显示自定义；该回答的思考用量和结束方式显示未记录。普通 Quick 与画布均实测同样的输入和分配：输出 4,096，自动思考 3,072、留给回答 1,024。对应两组历史回执后缀为 `b4a00258`、`5fd4f176`，两组 Quick/画布回执后缀为 `7346e5ff`、`cefe4706`。

另将两种语言的实际画布属性滚到思考上限，`canvas-thinking-fields-scrolled.png` 可直接看到帮助与 3,072／1,024 分配；该新节点的具体模型文件尚未选择。这两场的 `chat-sampling-group-scrolled.png` 展示六个数值、推荐按钮和状态，目录为 `normal/en/R9 surfaces en 78de4706/`、`normal/zh-Hans/R9 surfaces zh-Hans fe67539e/`。

在同一候选的英语和中文各跑一条 512/512，均保存了 512 个思考 token、零正文和 length。查看窗口原图时发现顶部的具体原因与页脚的通用“已达到输出上限”仍有语义重复。旧截图检查只核了首行的准确文字出现次数。普通失败样本在 `normal/en/R9 limits en cf194ca5/` 和 `normal/zh-Hans/R9 limits zh-Hans 85790c1a/`。修补 `e29cb662` 只对当前原回答气泡已解释的同一终止原因省略其通用页脚；原始原因仍可查，另有诊断、保存失败、有正文和已编辑版本沿用原显示。

### 最终试用版本 · `67ebe7a9`

同一普通候选的中英设置都通过了首击、六项写入和一次撤销，r8 旧对话仍显示 0.7／自定义／未记录。Quick 和未绑定模型文件的画布节点都实际显示自动分配 3,072／1,024。对应设置、旧记录、可见字段的两语目录后缀分别为 `eb476c35/9e11dcee`、`4d9f5c56/9411d2d5`、`065fb2dd/b2a27d51`。独立冷开前版真实 512 回答，普通窗口顶部可见具体原因、调整上限及展开的思考；底部仍可查看详情，旧的重复红字已消失。中英文分别见 `normal/en/R9 observe-limits en 3a0b93d1/` 与 `normal/zh-Hans/R9 observe-limits zh-Hans a4f781d2/`。英文辅助功能动作返回 -25200，操作后从窗口实际读到焦点已在原回答的输出上限；原始错误和后置读回均保留。

同一普通候选分别从中英文空库，通过界面原位添加准确的 Qwen3.5-9B Q4。默认输出上限 4,096，思考设为自动，每题另开对话。六题均由真实模型生成正文并以 stop 结束。两个独立项目都在正常退出与冷开后核对了三条消息的身份和正文摘要。

| 语言与题目 | 思考 token | 思考结束 | 正文字符 | 用时（秒） | 实际路线 |
|---|---:|---|---:|---:|---|
| 中文 · 自我介绍 | 646 | 模型自行结束 | 626 | 480.72 | 分层 |
| 中文 · 橘猫名字 | 3,072 | 达到思考上限 | 300 | 1,565.55 | 分层 |
| 中文 · 光合作用 | 1,969 | 模型自行结束 | 129 | 954.67 | 分层 |
| 英文 · 自我介绍 | 411 | 模型自行结束 | 1,285 | 341.86 | 分层 |
| 英文 · 橘猫名字 | 3,057 | 模型自行结束 | 344 | 1,464.12 | 分层 |
| 英文 · 光合作用 | 3,072 | 达到思考上限 | 375 | 1,482.03 | 分层 |

逐题原始请求、窗口图与冷开读回见 `evidence/workers/uik1/first-en-67ebe7a9-cross-index.json` 和同目录的 `first-zh-Hans-67ebe7a9-cross-index.json`。六条都采用用户确认的本次分层运行；没有另复制 Qwen 权重。

同一候选另发两条输出与思考上限均为 512 的真实请求。英文 246.48 秒、中文 245.99 秒；均保存 512 个思考 token、零正文，停止原因是额度耗尽，思考结束标为 notEnded。气泡顶部只有一份原因，思考展开并可复制；底部保留详情且没有第二份额度提示。两边都实际打开“调整上限…”、读到输出上限获得焦点，正常退出后冷开核回原消息。英文目录 `normal/en/R9 limits en 748712a4/`，中文目录 `normal/zh-Hans/R9 limits zh-Hans 11ac335e/`。K1 全部请求、截图和操作的汇总为 `evidence/workers/uik1/final-k1-67ebe7a9.json`。K2 的两个对话标题均在同一正常包中读到 Qwen3.5-9B · 4-bit 和本语言的就绪状态，未显示内部型号编号。

### 设计方结论 · 2026-12-06（r9 回执之后）

| 项 | 结论 |
|---|---|
| K1 | 通过，R021 关闭。两份普通包、12 个空库新对话都有正文；设置首击、整组撤销、旧对话"自定义 / 未记录"都已验证。另外发现所有首次对话都走了分层运行，每题 6–26 分钟，转 [D-FIX-05](D-FIX-05.md) L4 |
| K2 | 通过 |
| K3 | 通过。修掉了"切换项目时在用户选择之前先写入草稿"，这是数据安全修复 |
| 快速生成旧草稿 | 接纳 `quick-legacy-addendum.patch` 的方向，转 D-FIX-05 L7 |
| R022 | 并入 D-FIX-05 L1：用真实拖动补截图 |
