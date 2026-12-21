# D-UI-START-02 · 新手第二条路 · 规格

设计方：Claude（Project “D”）｜2026-12-21｜设计方读的源码：`6fae5a11`（`codex/ui-consolidated-20261020`，产品源码 `b17ec968`）

## 目标

一个新手用 D 做完一件真实作品：对话想方案 → 带到图像生成 → 存进项目 → 在工作流里做变体 → 导出 → 退出后接着做。整个过程中**不会以为作品丢了，不用猜下一步在哪，不怕覆盖**。

依据：

- 12-20 设计方在 1451 上的试用（报告在设计方案文档「12-20 1451 体验审计」页，截图在 `img/`）；
- 12-18 的 START-02 草案里还没做的部分；
- 后端 R5.2 已交付的接口（`docs/tasks/D-1.0-nonvisual-r5.2-results.zh-CN.md` 第 3 节，摘要见本文第 5 节）。

编号说明：

- `F..` 是 12-20 审计的前端编号；
- `B..` 是同一次审计交给后端的编号，R5.2 已处理；
- `U..` 是 12-18 试用的编号。

---

## 0. 范围

**做**：第 1–3 节。按优先级排：

- P0（第 1 节）是 1.0 前必须修的“以为作品丢了”；
- P1（第 2 节）是高频的找不到、看不懂；
- P2（第 3 节）是低频或细节，额度不够时最先放弃。

**不做**（见第 4 节）：

- 资产默认命名；
- 实时思考计数；
- 顶栏整体重排（LAYOUT-01）；
- R4/R5 留存的视觉项；
- 改任何后端行为。

**后端边界**：

- `Packages/UI/Sources/DWorkbench/**`、`D/WorkbenchBootstrap.swift` 不改。
- 只调用第 5 节列出的接口。
- 发现非改后端不可的，记进“需要设计方裁定”，跳过该小项。

---

## 1. P0：不让人以为作品丢了

### 1.1 回答完成的那一刻不空白（F01）

**现象**（截图 A01、A02）：

- 9B 开着深度思考，回答约 4.5 分钟后完成。完成那一刻，对话区整片空白，只剩滚动条和「到底部」。
- 点「到底部」、上下滚动都不出来；切到别的对话再切回来才显示。
- 后端 R5.2 用替身采样，会话、消息、回答尝试和正文都是连续的（`r52CompletionKeepsVisibleAttemptAndAnswer`）。

**设计方读码后的推断**（请先查实再改）：

- 生成中，思考用 `LiveChatThought` 展开显示，里面的 `ChatSelectableText(growing: true)` 会长到几千 token 那么高。
- 完成后 `thoughtPreview` 变成 nil，改用 `recordedReasoning` 的 `DisclosureGroup`，而 `reasoningExpanded` 默认是收起的。
- 这一条消息的高度一下子缩掉很多，滚动位置却还停在原来的深处，于是落到内容外面。
- `LazyVStack` 在这种剧烈变化后，高度估算也可能出错。`scrollToLastMessage` 只在 `followsBottom` 时生效，可以顺带核对「到底部」为什么没把位置拉回来。

**改成**：

- 完成时思考收起，这是对的，保持。回答才是重点。
- 完成之后的第一次布局里，做一次滚动修正：
  - 用户本来就在跟随底部：把**回答正文的开头**放到视口上方约三分之一处。不要滚到整条消息的底部，用户要从回答第一句读起。
  - 用户没有跟随底部（正在上面读别的）：保持他正在读的那条消息不动。
- 任何时候，滚动位置都不能超出内容范围。超出时夹回最近的有效位置。
- 「到底部」任何时候点都要生效。

**约束**：

- 这块代码受 I012 约束（滚动容器、锚定、焦点、高度计算）。
- 只加“完成时的一次修正”和“越界夹回”，不换滚动容器。
- 改前改后各跑一次 I012 的反例回归。

**判定**：

- 用 CPU 替身引擎产生约 6000 字的思考加一段回答。
- 在完成前一帧、完成后第 1 帧、完成后 500 ms 各截一次。
- 三次都能看到内容；完成后回答第一行在视口内；不需要切换对话。
- 再做一次“上滑到更早的消息时完成”，完成后视口不跳。

### 1.2 带到图像：一次带过去，只带要的那部分（F02，后端 B1 已修）

**现象**（截图 A03、A04）：

- 图像还没选模型时，选完模型报「设置目标已改变」，文字没带过去。这一点 R5.2 已修。
- 第二次带过去成功了，但整段回答原样进了提示框：开场白「这里为您提供三个…」、`**方案一（经典绘本风）：**` 的星号，三个方案全都在。新手要自己删到只剩一个方案。

**改成**：确认框改为一个小面板（替换现在 `DualWorkbenchView` 里 `.workbenchConfirmation(chat.transfer.imageTitle)` 的提示框）。

- 标题：「带到图像生成」。
- 一个可编辑的多行文本框，预填清理后的回答。清理规则：
  - 去掉 Markdown 标记：`**` 和 `__` 粗体、`#` 标题前缀、行首的 `- ` `* ` `> ` 和 `1. `；
  - 保留换行；
  - 代码块原样保留；
  - 不改任何文字本身，不猜哪句是开场白。
- 文本框下面一行：「可以先删到只剩想要的画面。」
- 再下面一行沿用现有的 `chat.transfer.draft` 或 `chat.transfer.persist`（临时对话时）。
- 按钮：「取消」「带过去」。文本为空时「带过去」不可用。
- 「带过去」后，`pendingPicture` 用文本框里的内容，再走现有的 `beginPictureTransfer`。
- 面板高度随内容，最多约 12 行，再多就在框内滚动；宽度与现有弹窗一致。

**必须遵守**（后端 R5.2 的约定）：

- 来源核对仍在 `showPicturePrompt` 里，用**原文**比对（`ChatMessageContent.answerText` 逐字相等）。清理和编辑只发生在核对之后。
- 选模、校验和提交都走现有入口：`verifiedPictureInstallations`、`prepareImageTransfer` / `transferImagePrompt`。不另起提交，不拼思考内容。
- **选择器关闭后，不要再次触发自动选模或创建。**用户取消选择器，就什么都不写。
- 成功后读 `QuickGenerationController.lastImageTransfer`：
  - `created == true`：状态行写「已新开一份图像草稿」；
  - `created == false`：状态行写「已放进图像草稿」；
  - `savePending`：不提示成功，等保存完成。
- 失败按第 5 节的失效处理。

**菜单名**：回答 ⋯ 里的「把这段文字带到图像生成?」改为「带到图像生成…」（MENU-01：动作用动词短语，要再确认的带省略号）。

**判定**：

- 新容器，图像没有模型，只有 Klein Q8 一份。完成一次回答 → 「带到图像生成…」→ 面板里没有星号 → 删到只剩方案一 → 带过去。
- 图像提示框里正好是删剩的文字，草稿数 +1，不出现选择器。
- 再测有两份图像模型（出现选择器）以及取消选择器（什么都不写）。

### 1.3 当前项目看得见，重开回到项目（F03，后端 B2 已修）

**现象**（截图 A05）：

- 窗口里任何地方都看不到项目名。
- 1451 重开后落到另一个独立工作区。R5.2 已改为自动恢复上次项目，但恢复失败时是静默回到独立工作区。

**改成**：顶栏左区，红绿灯右边，放一个“项目胶囊”。这是 LAYOUT-01“顶栏左区 = 你在哪”的第一步，本包只做这一枚，别的顶栏元素不动。

- 显示当前项目名；没有项目时显示「独立工作区」。
- 样式：
  - 次要文字色，13 pt；
  - 左边一个 `folder` 图标；
  - 最宽 220 pt，过长从中间省略，悬停显示全名和路径；
  - 胶囊形，悬停有高亮。
- 点它弹出菜单，内容都是现有动作，不新增：
  - 新建项目…；
  - 打开项目…；
  - 最近项目 ›；
  - 分隔线；
  - 在访达中显示（独立工作区时不显示）。
- 必须符合 HIT-01：整块可点，从胶囊里按下不会拖动窗口。
- 必须和导航胶囊保持最小间距 12 pt。窄窗口时胶囊先缩到只剩图标，导航胶囊永远不动。

**自动恢复失败的提示**：

- 读 `ProjectSession.lastProject`（`.name` 可空，`.state`）。
- 启动后 `state` 是以下几种时，在项目胶囊下方弹出一次轻提示（不是模态框，10 秒后或点别处消失）：
  - 第一句：「没能打开上次的项目「{name}」」，后面接原因；
  - 原因后面跟一个按钮；
  - 原因和按钮见下表。

| state | 原因 | 按钮 → 动作 |
|---|---|---|
| `offline` | 所在的磁盘没有连接。 | 重试 → `openRecentProject(id: entry.effectiveInstanceID)` |
| `needsAuthorization` | D 需要重新获得访问权限。 | 重新选择… → 现有“打开项目…” |
| `inUse` | 它正在被另一个 D 窗口或程序使用。 | 重试 → 同 offline |
| `replaced` | 原位置的项目已被替换。 | 打开项目… |
| `unreadable` | 读不到这个项目。 | 打开项目… |

- `none`、`unchecked`、`restoring`、`available` 不提示。
- `openRecentProject` 返回 false 时，提示留着，原因更新，不清最近记录。

**判定**：

- 新建项目 → ⌘Q → 重开：胶囊显示项目名，工作流就是原来的。
- 让另一个进程持有该项目的锁后重开：出现「正在被另一个 D 窗口或程序使用」和「重试」；释放锁后点「重试」能打开。
- 中英各截一张。

---

## 2. P1：找得到、看得懂

### 2.1 同名导出说清楚（F04，后端 B3 已修）

- R5.2 已用 `suggestExport` 预填不冲突的名字（快速生成导出），默认不会再弹系统替换框。
- 用户**自己改回**已存在的名字时，系统仍会问“要替换吗”。用户点了替换，D 拒绝覆盖并重新打开面板。现在这时的说明是「目标已存在，未覆盖原文件。请选择其他名称。」，没说名字。
- 改为：「「{name}」已经存在。D 不会覆盖原有文件，已改用「{next}」。」，同时面板里的名字已经是 `{next}`。
- 默认文件名（`QuickStartPresentation.filename`）：
  - 现在取提示词前 24 个字；
  - 改为：提示词在 24 字内有第一个句读（，。,.；;）时，截到它之前；
  - 否则仍取 24 字。
- 「导出所选资产…」（`ProjectFilesView`）等其他导出入口，如果用的是同一个已记住的项目目录，也调用 `suggestExport` 预填。用的不是同一个目录时，保持现状并在记录里写明。

**判定**：同一目录先导出「小王子海报」，再导出同一张，默认名是「小王子海报 (2)」。手改回原名并点系统的替换，D 的面板说明里带上两个名字。

### 2.2 深度思考开关放到输入框旁（F05）

**现象**（截图 A08）：开关只在「高级模型设置 › 思考」，旁边是三个 token 数字。

**改成**：

- 对话输入框底部、麦克风左边，加一枚小胶囊「深度思考 ⌄」。
- 只在当前模型的参数里有 `thinking` 字段时显示。
- 菜单三项，对应 `thinking` 的三个值：
  - 「自动」→ `model`；
  - 「开」→ `on`；
  - 「关」→ `off`。
- 胶囊文字随值变化：「深度思考：自动」「深度思考：开」「深度思考：关」。如果能从模型能力读到“自动”时实际是开还是关，写成「自动（开）」；读不到就只写「自动」，不猜。
- 改的是同一个参数，与左栏「高级模型设置 › 思考」同步，用现有的 `changeParameter("thinking", …)`。
- 悬停说明：「让模型先思考再回答。会更慢。」

**脚注改成人话**（`chat.notice.thinkingBudgetReached`）：

- 「思考用完了上限（{limit} token），已开始作答。想让它多想一会儿，可以在「高级模型设置」里调高思考上限。」
- 终态有真实计数时（`TextResponse.reasoningTokenCount`、`effectiveThinkingBudgetTokens`），用真实值，不估算。

### 2.3 思考区与状态行（F06、U27）

- **思考里的 Markdown**：
  - 生成中（`LiveChatThought`）：只去掉 `**`、`__` 和行首 `#`。不做完整渲染，避免流式时反复解析。
  - 完成后（`recordedReasoning`）：用回答同一个 Markdown 渲染器（`ChatMarkdownView`，非流式）。
  - 「复制思考内容」仍复制原文。
- **重复状态（U27）**：气泡里已经有「正在思考 · 1:05」这类计时时，气泡下方脚注里的阶段词和「输出预览」不再显示（`ChatMessageTools` 拼 `summary` 处）。没有计时时照旧。
- **跟随**：生成中用户停在底部时，新内容自动跟到底；用户上滑过，就不跟，并显示「有新内容 · 到底部」（现有）。这条按现有 `followsBottom` 逻辑核对；做不到的记下原因，不改滚动容器。

### 2.4 主动停止不像出错（F07）

**现象**（截图 A09）：

- 气泡里是警告三角 +「已停止生成，尚未生成正文。已生成的思考内容保留。」+「调整上限…」按钮；
- 气泡下面又是一行红字「已停止生成，已生成的内容保留。」。

**改成**：用户主动停止（取消）时：

- 气泡里一句中性色文字，不带三角：
  - 没有正文时：「已停止。保留了已经生成的思考。」
  - 有部分正文时：「已停止。保留了已经生成的内容。」
- 不显示「调整上限…」。它只在因思考上限或输出上限截断时出现。
- 气泡下方不再重复。红色只留给真正的错误（保存失败、执行失败）。

### 2.5 结果工具条：存进项目、在工作流里接着用（F08、草案 §2.6、后端 B6）

**现象**（截图 A10）：图下四个都是无字图标（生成详情 / 导出 / 带结果到工作流 / 更多），悬停没有提示。存进项目只在 ⋯ 里，叫「完整收录到项目资产库」。

**改成**：

- 工具条右侧加两个带字按钮，放在图标按钮前面：
  - 「存进项目」；
  - 「在工作流里接着用」。
- 现有的图标按钮都加 `.help()`，文字与无障碍标签相同。「带结果到工作流」图标去掉，它的功能就是新的带字按钮。
- **「存进项目」**：
  - 有打开的项目：直接收录到它，走现有的 `collectResult`，不弹目标选择。成功后状态行「已存进「{project}」· 查看」（现有），按钮变成「已在项目里」，点它打开资产。
  - 没有打开的项目：弹出现有的目标选择。
  - 已经收录过（`CollectionReceipt.saved` 的 `reused`，或 `isCollected`）：直接显示「已在项目里」。
  - 失败按第 5 节 B5 行处理（`.failed` 时显示原因和「重试」，用 `retryRetainedCollection`）。
- **「在工作流里接着用」**：动作与原「带结果到工作流」相同，只改入口和文字。
- **⋯ 里的「按原设置重新生成」**：
  - 读 `quick.retryUnavailableReason(run)`；
  - `completed` 时**不显示**这一项（完成的结果不需要重跑，想再来一张就点「生成」）；
  - 其他原因时置灰，悬停显示原因（文案见第 6 节）；
  - `nil` 时可用。

### 2.6 折叠行整行可点（F09）

**现象**（截图 A11）：

- 图像左栏「高级设置」、运行计划「步骤与模型详情」，点文字不展开，只有点左边的小三角才行。
- 代码里有 117 处 `DisclosureGroup`，只有聊天设置用了自定义的 `ChatSettingsDisclosureStyle`（整行可点）。

**改成**：

- 把 `ChatSettingsDisclosureStyle` 提成通用的 `WorkbenchDisclosureStyle`：整行一个按钮，形状和点击区域按 HIT-01 R2 处理（列表行用连续曲率圆角矩形），保留展开状态的无障碍值。
- 在窗口根部用环境统一设置，个别需要不同样式的地方显式覆盖。
- 嵌套的折叠也要整行可点。
- 不改折叠里面的内容和间距。

**判定**：列出全部 `DisclosureGroup` 位置，每处点标题文字中部能展开。真实点击抽查 10 处。

### 2.7 模型存储与已有模型（F10，后端 B4、B7）

**现象**（截图 A12、A13）：

- 设置写「尚未选择模型库位置」，可四个外部模型都能用；
- 「选择文件夹…」说会「建立自己的模型库」；
- 下载确认页写「存到：D 的模型文件夹（剩余 42.58 GB）」；
- 选模型面板里没有“用我已有的模型”，入口只在「窗口 › 模型库 › 添加本地模型…」。

**设置 › 模型存储与下载**：读 `ModelLibraryModel.storageStatus`，进入页面时 `await refreshStorageStatus()`。拆成两块：

1. **下载位置**
   - `connected`：「{文件夹名} · {卷名}，剩余 {空间}」，按钮「更改…」（`chooseRoot`）。
   - `unconfigured`：「还没选。第一次下载时会先请你确认，默认放在「D 的模型文件夹」（{卷名}，剩余 {空间}）。」，按钮「选择…」。
   - `disconnected`：「找不到下载位置「{文件夹名}」。」，按钮「重新选择…」（`needsReselection` 时 `chooseRoot`）。**不回落到内置磁盘**。
   - 空间用 `availableBytes`。`spaceIssue` 不为空时写「剩余空间未知」。
2. **电脑上已有的模型**
   - 「{count} 个，直接使用原文件」（`external.count`）；
   - 有 `foreign`（旧库引用）时另起一行「{count} 个来自旧模型库」；
   - 按钮「添加已有模型…」，打开现有的“添加本地模型”表单；
   - 引用数不等于可运行数，不写“可用”。

「选择文件夹…」面板的说明改为：「选择 D 存放下载模型的文件夹。已有的模型请用「添加已有模型…」。」

**下载确认页**：「存到：」后面带上卷名，例如「D 的模型文件夹 · Macintosh HD（剩余 42.28 GB）」。

**选模型面板**（左栏模型卡 › 更换模型…，以及图像的选择器）：

- 列表最下面固定一行「使用电脑上已有的模型…」，打开同一个“添加本地模型”表单。添加成功后回到选择器并选中新加的。
- 已安装但当前用途不支持的模型，灰着列在最后，写原因。原因读 `session.quickUnavailableReason(operationID:identity:category:conversation:)`，文案见第 6 节。例如 Qwen2.5 0.5B 在对话里写「不支持多轮对话」。
- 根层的「‹ 返回」不显示，它的作用就是关闭，已经有 ×。
- 当前模型不显示「使用此模型」，只显示「当前」。

### 2.8 收录对话框按结果类型写（F11）

**现象**（截图 A14）：给图片收录时说「…原始响应（可能含思考内容）。如只需回答正文，请使用导出。」；按钮写「快速生成 · 快速生成」。

**改成**：

- 图像、视频、音频结果：「会把这个结果和它的生成设置复制到「{project}」。」
- 文字结果：保持现有的 `quick.collect.scope`。
- 目标按钮的“类型 · 名称”两段相同时只写一段。

### 2.9 资产预览真正适合窗口（F12 的一部分）

**现象**（截图 A15）：「适合窗口」选中，图却只有缩略图大小，贴在底部，上方大片空白；玻璃层透出背后的大图。

**改成**：

- 「适合窗口」按可用区域等比放大或缩小，居中；
- 预览层背景用不透明的面板材质（或调高到看不出背后内容）；
- 标题和资产名相同时只写一次。

### 2.10 节点工作流画布（F13）

**现象**（截图 A16、A17）：

- 打开模板后最右的节点被右栏挡住；
- 节点上有「文件已校验并添加；执行适配另行检查」「下次运行目标」「本次处理用时 0.0 s」；
- 运行计划写「运行到此节点」，看不出是哪个节点；
- 预览节点保存后的横幅把图挤下去，「保存所选到项目资产库」还能再点。

**改成**：

- **自动适配**：从模板新建、打开项目首次显示时，按**画布可见区域**（扣掉左右栏和底部运行条占的部分）适配全部节点，留 24 pt 边距。
- **卡片上的工程信息收起**：
  - 「文件已校验并添加；执行适配另行检查」（`workflow.preparation.registered`）不在卡片上显示，放进属性的详情；
  - 「下次运行目标」的旗标保留，文字只在悬停时显示；
  - 预览和收集节点不显示「本次处理用时」（后端说明：预览、收集和短于采样间隔的调用不能代表推理耗时）。
- **运行计划标题**：「运行到此节点」改为「运行到「{节点名}」」。
- **预览节点**：
  - 「已保存到项目资产库 · 在项目资产库中显示」改成节点底部的一行，不推挤图片；
  - 保存后「保存所选到项目资产库」变灰，直到选择变化；
  - 「项目资产」节点（内容本来就在库里）不显示这个按钮和勾选框。

### 2.11 资源库标题与筛选（F14）

**现象**（截图 A18）：

- 标题写「节点库 · 读书会海报 · 独立工作区」；
- 筛选条「全部资产」出现两次，一个胶囊加一个可删标签；
- 底部「7/60 结果位置」看不懂。

**改成**：

- 副标题：有项目时写项目名，没有时写「独立工作区」，不同时写两个。
- 当前分类只出现一次（胶囊或标签二选一，保留可删除的那个）。
- 「{a}/{b} 结果位置」：先查清它的含义，再改成用户能懂的说法（例如「共 {n} 项」）。查不清就删掉，并记入裁定。

---

## 3. P2：细节（额度不够时最先放弃，按顺序裁）

| # | 项 | 改法 |
|---|---|---|
| 3.1 | 新建项目（F15） | 存储面板默认名「未命名」，不露 `.dproject`（`isExtensionHidden`、`allowedContentTypes`）。画布上的 `workflow.canvas.dropHint` 只在拖动经过画布或画布为空时显示，不常驻 |
| 3.2 | ⌘S 没有反馈（F16） | 保存成功时，项目胶囊里的文字临时换成「已保存」2 秒；独立工作区里「保存更改」置灰 |
| 3.3 | 回答操作胶囊（F17） | 回答下方的操作胶囊（复制 / 重新生成 / 朗读 / ⋯）在 ⋯ 前加一个图标按钮「带到图像生成…」（`photo`），只在回答可带出时出现（与菜单项条件相同） |
| 3.4 | 英文截断（F18） | 对话左栏标签页英文时变成「Settings + 两个纯图标」，改为三个都用文字或都用图标，与中文一致；「No format pre…」「Model Storage and Downloads」两行，按英文长度调宽或改短 |
| 3.5 | 旁白名（F19） | 生成数量的 −/+ 读作「减少一张」「增加一张」，不是「移除」「添加」 |
| 3.6 | 首击无效、空帧（F20） | 从节点工作流切回快速生成后，第一次点「文字」没反应，查是否被导航意图吞掉；右栏展开时有一帧空玻璃，改为内容先布局再淡入 |
| 3.7 | 草案遗留 | U26（生成中切到别的对话时的占位）、U28（未下载写「未下载」）、U29（节点列表组内排序）、U30（完整图像流程第二行错位）、U31（画图提示的触发词收窄）。**先在 6fae5a11 上核对**，已符合的跳过并记录；不符合的按 START-02 草案 §3 做 |

---

## 4. 不在本包

| 项 | 原因 / 去向 |
|---|---|
| 资产默认名（「图像生成」「生成图像」分不清） | 名字在收录时由后端定，前端不再改名。挂给下一轮后端 |
| 生成中实时显示思考用量 | 后端只有终态计数，实时事件是 R5.2 的拟议接口，当前不可调用 |
| 运行时资产库短暂多一行（B5） | 后端说明是索引投影，统一只读行是拟议接口；本包不处理 |
| 顶栏整体重排（LAYOUT-01） | 本包只加项目胶囊 |
| 节点类型改名（候选转列表、预览容器） | 涉及 MENU-01 术语表，另议 |
| R4/R5 留存的视觉项（1057×520 末条边框、深色 2× 轨道等） | 下一轮按原清单复核 |

---

## 5. 要用到的后端接口（摘自 R5.2 结果第 3 节）

只读投影在状态变化后重取。动作由现有主线程所有者发起，不解析提示文字，不另起一次提交。

| 用于 | 接口 | 不能继续时 |
|---|---|---|
| 1.2 | `verifiedPictureInstallations(prompt:isCurrent:)`：`nil` 已过期；唯一解且无需显式返回才自动用；多解或无解走原选择器。`prepareImageTransfer(...)` 返回一次性 `() -> Bool`；已有目标用 `transferImagePrompt(_:to:installation:)`。成功读 `lastImageTransfer`（`draftID/modelID/installationID/created/savePending`） | `false` 不再提交。`refinement.shell.targetChanged`、`modelManagement.targetChanged` 丢弃旧提交，重核来源、目标、安装。`savePending` 等 `flush()`；有 `saveIssue` 只 `await quick.retrySave()`。取消即止；面板刚关时不抢绑 |
| 1.3 | `ProjectSession.lastProject.name/.state`；`await session.openRecentProject(id: entry.effectiveInstanceID) -> Bool` | 见 1.3 的表。失败保留最近记录 |
| 2.1 | `await session.suggestExport(filename:from:)`；`.status == .available` 时用 `directory/filename` | `stale` 丢弃；其他状态不推断空闲，走原面板。`project.failure.alreadyExists` 重新选名，不重跑 |
| 2.5 | `quick.retryUnavailableReason(run)`；`collectResult(...)`、`CollectionReceipt.saved(reused)`、`isCollected(_:)`、`retryRetainedCollection(...)` | `.cancelled` 停止；`.failed` 看 `WorkflowIssue` 和 `copyRetained` |
| 2.7 | `ModelLibraryModel.storageStatus`、`refreshStorageStatus()`、`chooseRoot()`、`configureRoot(at:requestedCatalogIDs:defaultProposal:)`；`session.quickUnavailableReason(...)` | 刷新返回 `nil` 表示过期；`needsReselection` 时 `chooseRoot`，不回落内盘；`configureRoot` 为 `false` 先刷新 |
| 2.2 | 终态 `TextResponse.reasoningTokenCount/effectiveThinkingBudgetTokens/reasoningEnd` | 缺值写「未知」，不估算 |

---

## 6. 文案

规则：

- 新字符串全部进语言包，中英同批；
- `scripts/check-ui-consistency.py` 的基线只能减少；
- 动作名按 MENU-01 `07` 术语表；
- 英文按 MENU-01 的英文规则（句子大小写、弯引号）。

| 位置 | 中文 | English |
|---|---|---|
| 1.2 面板标题 / 菜单项 | 带到图像生成 / 带到图像生成… | Bring to Image Generation / Bring to Image Generation… |
| 1.2 提示 | 可以先删到只剩想要的画面。 | Trim it down to the scene you want first. |
| 1.2 状态 | 已新开一份图像草稿 / 已放进图像草稿 | Started a new image draft / Added to the image draft |
| 1.3 胶囊 | （项目名）/ 独立工作区 | (project name) / Independent Workspace |
| 1.3 提示首句 | 没能打开上次的项目「{name}」 | Couldn’t reopen “{name}” |
| 1.3 offline | 所在的磁盘没有连接。 | Its disk isn’t connected. |
| 1.3 needsAuthorization | D 需要重新获得访问权限。 | D needs permission to open it again. |
| 1.3 inUse | 它正在被另一个 D 窗口或程序使用。 | It’s in use by another D window or app. |
| 1.3 replaced | 原位置的项目已被替换。 | The project at that location was replaced. |
| 1.3 unreadable | 读不到这个项目。 | D can’t read this project. |
| 1.3 按钮 | 重试 / 重新选择… / 打开项目… | Try Again / Choose… / Open Project… |
| 2.1 | 「{name}」已经存在。D 不会覆盖原有文件，已改用「{next}」。 | “{name}” already exists. D won’t replace it, so it’s using “{next}” instead. |
| 2.2 胶囊 | 深度思考：自动 / 开 / 关 | Deep Thinking: Automatic / On / Off |
| 2.2 说明 | 让模型先思考再回答。会更慢。 | Lets the model think before answering. Takes longer. |
| 2.2 脚注 | 思考用完了上限（{limit} token），已开始作答。想让它多想一会儿，可以在「高级模型设置」里调高思考上限。 | Thinking reached its limit ({limit} tokens), so the model started answering. To let it think longer, raise the thinking limit in Advanced Model Settings. |
| 2.4 | 已停止。保留了已经生成的思考。 / 已停止。保留了已经生成的内容。 | Stopped. The thinking so far is kept. / Stopped. What was generated so far is kept. |
| 2.5 | 存进项目 / 在工作流里接着用 / 已在项目里 | Save to Project / Continue in Workflow / In Project |
| 2.5 重试不可用 | running：正在生成 · pendingSave：正在保存 · saveIssue：保存失败，请先重试保存 · workspaceUnavailable：工作区还没准备好 · invalidDraft：参数无效 | Generating · Saving · Couldn’t save. Retry saving first. · The workspace isn’t ready · Invalid settings |
| 2.7 下载位置 | 下载位置 / 更改… / 选择… / 重新选择… | Download Location / Change… / Choose… / Choose Again… |
| 2.7 未设 | 还没选。第一次下载时会先请你确认，默认放在「D 的模型文件夹」（{volume}，剩余 {space}）。 | Not chosen yet. D will ask before the first download. By default, models go in D’s Models folder ({volume}, {space} free). |
| 2.7 失联 | 找不到下载位置「{folder}」。 | Can’t find the download location “{folder}”. |
| 2.7 空间未知 | 剩余空间未知 | Free space unknown |
| 2.7 已有模型 | 电脑上已有的模型 / {count} 个，直接使用原文件 / {count} 个来自旧模型库 / 添加已有模型… | Models Already on This Mac / {count}, used in place / {count} from an older model library / Add Existing Model… |
| 2.7 选择面板说明 | 选择 D 存放下载模型的文件夹。已有的模型请用「添加已有模型…」。 | Choose where D keeps the models it downloads. For models you already have, use Add Existing Model…. |
| 2.7 选模型 | 使用电脑上已有的模型… / 当前 | Use a Model Already on This Mac… / Current |
| 2.7 不可用原因 | orderedMessagesUnavailable：不支持多轮对话 · notOffered：这里不提供 · incompatibleOperation：不适合这项任务 · unsupportedInputs：不支持这里的输入 | Doesn’t support conversations · Not offered here · Not suited to this task · Doesn’t support these inputs |
| 2.8 | 会把这个结果和它的生成设置复制到「{project}」。 | This copies the result and its generation settings to “{project}”. |
| 2.10 | 运行到「{node}」 | Run Through “{node}” |
| 3.1 | 未命名 | Untitled |
| 3.2 | 已保存 | Saved |
| 3.5 | 减少一张 / 增加一张 | One Fewer / One More |

---

## 7. 验收

### 7.1 新手剧本（英文全套截图，中文抽查）

在**全新容器**里做（新的 bundle id、空容器、没有旧对话）。模型用「使用电脑上已有的模型…」加入，选「直接使用原文件」，不复制、不移动：

- Qwen3.5-9B 4-bit；
- FLUX.2 Klein 4B Q8；
- Qwen2.5 0.5B（用来看 2.7 的不可用原因）。

1. 打开 D：顶栏左区是「独立工作区」。点它 › 新建项目…，默认名「未命名」，存为「读书会海报」，胶囊变成项目名。
2. 快速生成 › 文字：「深度思考：开」。发一句要三个海报方案的请求。等回答完成，完成前后各截一张（1.1）。
3. 回答 ⋯（或 3.3 的图标）›「带到图像生成…」：面板里没有星号，删到只剩方案一，带过去（1.2）。
4. 图像生成一张 → 点「存进项目」→ 状态行和按钮变化（2.5）。
5. 「在工作流里接着用」→ 画布自动适配、没被右栏挡住（2.10）。改文字、跑一次，预览节点保存一张。
6. 导出两次同名：第二次默认名带 (2)（2.1）。
7. 主动停止一次（2.4）。
8. ⌘S → 胶囊显示「已保存」（3.2）→ ⌘Q → 重开：直接回到读书会海报（1.3）。
9. 设置 › 模型存储与下载：两块都对（2.7）。
10. 资源库：标题与筛选（2.11）。资产预览「适合窗口」（2.9）。

9B 慢：思考这一步最多跑一次真实模型。1.1 的帧对比用 CPU 替身引擎做，不必靠真模型复现。

### 7.2 每项的判定

写在各节末尾；没写的按“截图能看出改了”判定。

### 7.3 回归

- I012 滚动反例（1.1）；
- HIT-01 顶栏点击（1.3）：每个顶栏按钮真实点击 50 次，改变窗口尺寸前后各一轮；
- `check-ui-consistency.py`；
- 现有 Swift 与 XCUITest 全部通过。

## 8. 2026-12-21 · 实施与验收

### 8.1 版本与复核入口

从开发线 `6fae5a11fe16eb1ad263ef25cb8ddc82cbfaf3b3` 继续。规格和 18 张 1451 试用底图见 `0ebd18f8`，R068 见 `c095b0fd`。产品源码 `d5e0a9f0534120a3f2281e778d4159d970fefbe5`。未修改 DWorkbench、WorkbenchBootstrap、麦克风、存储格式及模型执行。只交付开发线，不改默认打开方式。

本机证据根目录 `D-Development/AgentTrials/D-REL-01/run-20261221-start02`。打开 `review/index.html` 查看完成前后、英文十步及中文抽查，点图放大。试用图、原始测试输出和作品只留在本机。运行与保存证据见 `tests/native.jsonl`。下表中的源码在 `Packages/UI/Sources/UI`，相关中英文变动见 `Resources/Localization/{zh-Hans,en}.json`，组件用例在 `Packages/UI/Tests/UITests`。

| 项 | 主要文件（省略 .swift） | 提交 | 改动与验收范围 |
|---|---|---|---|
| 1.1 | ChatWorkbenchView、ChatPresentationTests | cdabe66b、4132295e | 折叠长思考时一次定位，保护上翻与保存阶段。组件和一次 9B 实跑见下文，原整屏空白未精确复现。 |
| 1.2 | DualWorkbenchView、ChatWorkbenchView、QuickGenerationView、ChatPresentationTests | febf167c、d5e0a9f0 | 核对来源后编辑正式回答，保留代码和标识符。单一适配安装实跑，双安装选择、取消和保存重试由组件覆盖。 |
| 1.3 | WorkbenchModel、DualWorkbenchView | d7936942、ab925168 | 项目胶囊、恢复失败及重试。具名项目退出重开、外进程持锁后解锁重试均实跑。失联、换件、授权过期和损坏未造故障。 |
| 2.1 | QuickGenerationView、WorkbenchSystemCommandTests | 4a8c313a | 从句读取默认名，冲突面板显示原名和下一名称。重名保护及目录授权差异见下文。ProjectFilesView 的系统导出选址不沿用 Quick 的项目目录。 |
| 2.2 | ChatWorkbenchView、WorkflowLanguageResultView | e03c54c4 | 输入区与高级设置共用 thinking，终态提示按真实额度。9B 开启思考实跑，未改默认值。 |
| 2.3 | ChatMessageTools、ChatMessageView | 7ee78c0e | 生成中简化标记、完成后复用正文渲染，去重复状态。普通包记录生成中和完成后，未逐种核对复制。 |
| 2.4 | ChatMessageTools、ChatMessageView | 5c9f3f51、2d49e777 | 中性停止提示，单列限额与保存失败。普通包实停图像，未在第二次 9B 请求上验证聊天中断。 |
| 2.5 | QuickGenerationView、QuickResultToolbar | a9cc8131、acf45510 | 有字的项目收录、工作流入口及真实回执。图像存入项目、工作流带入实跑。未制造重试保存故障。 |
| 2.6 | WorkbenchDesignTokens、WorkbenchChildPanel、RetainedContentHost、ChatMessageChrome、ChatWorkbenchView、DualWorkbenchView | 2aeb39e7、155c82ff | 主窗、子面板和独立宿主整行折叠。全部 115 处源码位置见 `tests/disclosure-final.txt`，抽查 10 处标题中部实点并读回展开值，见 `tests/native.jsonl` 的 title 记录。 |
| 2.7 | ModelAcquisitionView、ModelLibraryView、DualWorkbenchView、SharedLibraryBrowser、SharedModelLibraryCard | 116e2dae、c73813c7、57ad9c68 | 下载位置、原位引用及用途说明分开。实加三份，0.5B 在多轮对话中灰显原因。未实际下载、断盘或迁移旧库。 |
| 2.8 | QuickGenerationView | 5f84106b | 按媒体种类说明收录范围。普通包抽查图像。切换语言后保留原记录名，跨语言同义名称仍可能同时出现。 |
| 2.9 | WorkflowViewer | 8d6b3deb | 独立预览按可用区适配图片，实点适合窗口。 |
| 2.10 | WorkflowCanvasView、WorkflowCanvasViewportInteraction、WorkflowGraphSurface、WorkflowModelPreparationState、WorkflowWorkspaceRunPlan、WorkflowNodeActivityView、WorkflowAssetContainerView、WorkflowCanvasViewportTests | 0d4ca606、69369c6b | 首显适配、运行目标和属性归位、预览收录。非对称布局组件通过，普通包单资产和四节点模板实跑，保存按钮启用读数见下文。 |
| 2.11 | DualWorkbenchView、SharedLibraryBrowser、SharedLibraryPropertyControls | 246c6952、a9e08807 | 归属、分类和筛选计数。项目结果与完整资源库对照见第 10 步。 |
| 3.1 | WorkbenchModel、WorkflowGraphSurface | 9ea2721e | 默认名与放置提示已改。系统开启显示全部扩展名时仍可见 .dproject，未改系统偏好。 |
| 3.2 | DualWorkbenchView | a67fc496、d94e55a7 | 按项目归属与保存结果短暂显示成功，待重试不得显示成功。普通包 ⌘S 有反馈。 |
| 3.3 | ChatMessageTools | 8f0e1ee4 | 回答操作栏 photo 与菜单共用命令。第 3 步实点。 |
| 3.4 | WorkbenchSidebar | 64dc8b58 | 文字栏标签统一退让，缩短英文。中英文窗口抽查。 |
| 3.5 | QuickGenerationView | b91cc755 | 增减数量按钮读回 One Fewer / One More，未用真人旁白验收。 |
| 3.6 | WorkbenchSidebar | 69798939 | 展开先布局再淡入。从节点返回后首次点文字有效，未确认旧版吞点击的根因，未逐帧证明所有空帧消失。 |
| 3.7 | 对照 6fae5a11，只核查 | 未改产品 | 见 8.4。 |

### 8.2 完成时的视口与新手剧本

- 修前跟随底部时，长思考收起让内容高度骤减。仍贴着末尾时，长回答的开头会留在视口外。修后对仍在跟随且没有主动阅读或搜索跳转的情况，在完成切换时撤销过期的贴底动作，围绕当前回答定位一次。短回答能继续跟随，越界时用原生可滚动范围夹回。不替换列表、焦点或阅读恢复。
- CPU 替身、原生窗口，约 6,000 字思考和 40 行回答。视口顶 y=88、高 452。修前首个完成采样和约 500 ms 后，回答行顶部都为 −450，即比顶边高 538 pt。修后均为 247.67，即在视口内约 160 pt。阅读上文的对照组三次行顶均为 96。见 `tests/{captureBefore,checkFinal}.log` 和 `review/{captureBefore,checkFinal}/thought-*.png`。完成事件后首次取样无法证明每个显示刷新帧。1451 的整屏空白未完整复现，不能从首行修复推断 I012 已关闭。
- 独立 QA 首次启动后创建「读书会海报」。通过已有文件入口原位使用 Qwen3.5-9B 4-bit、Qwen2.5 0.5B 4-bit、FLUX.2 Klein 4B Q8。9B 只运行一次，深度思考开，得到三个海报方案，约 251 秒为窗口采样耗时。只带出第一方案 216 个字符，新图像草稿没有自动发起请求。Klein 512 × 512、4 步另行生成，存入具名项目。
- 先测 Quick 导出再进画布。直接继续得到一个项目资产节点。另选文字生成图像模板，首次适配约 77%，修改提示后跑通四节点，预览收录，在库核实。另起图像任务主动停止，前一张仍在。保存、退出、普通重开及锁冲突重试后的工作流摘要 `31ddb2d13b3fc6890647a5b826c9364fd684f52125703cd15277796fddc82462`。
- 同名导出拒绝覆盖并建议新名。小王子海报两份 PNG 各 375,625 字节，SHA-256 均为 `9cba415697b8ec25f7fde6230b73d19dffeba567ced5907a41b1ee96e65a6c23`，原件修改时间不变。单靠系统记住上次目录无法预检。明确记住本项目导出目录后，重复导出同一图片预填 `Concept 1 The Horizon Li (2).png`。手输「小王子海报」不会改写提示词产生的默认名。对照见 `review/06-{default2,collision,suggestion,remember,granted2}.png`。

### 8.3 检查与限制

- HIT-01 使用 QA 普通包。两个工作台切换、四个类型、项目菜单、三个全局入口、文字和工作流菜单、三个工作区各左右两个显隐按钮，共 18 个控件。在 1280 × 820 与 1150 × 730 两种尺寸各按 50 次，共 1,800 次。每次核对前台和点击归属、目标状态、窗口原点和尺寸。见 `tests/hit-{1280,1150}.log`。文字菜单初次用源码行识别未确认，现场能读到三条菜单，改用菜单面板标识重新跑满。额外测图像页 1080、1150、1280 宽（原图见 `review/hit-*.png`），项目右缘至导航左缘分别为 66、101、166 pt。窗口红黄绿和会连续创建对话的操作不在此计数。没有据此推断所有拖动手势或无障碍通过。
- 语言检查 `tests/guard.log` 六项为零。全量 `scripts/test-workbench.sh` 见 `tests/all.log`，未全绿。补齐准确的 tokenizer 路径和影音测试临时目录后，Wan 20 项和影音检验套件通过，见 `tests/checkFinal.log`、`tests/av.log`。Swift Testing UI 全量输出在 activeStage 用例处没有最终汇总，该用例单测通过，不外推整套。转图选择与保存重试见 `tests/picker.log`。全量中 testCompletedShortStreamCanJumpPastAdoptedListAndEmptyCancellation 未取得活动主窗口，按用例规则跳过指针验证。
- 改前 `tests/i012-before.log`、`tests/captureBefore.log`，改后 `tests/checkFinal.log`、`tests/native-focus.log`。焦点集 40 项中 39 通过。60 行 Markdown 表格解析后从 1080 缩至 900，`streamedMarkdownKeepsTailAfterParsingAndResize` 末行离底超过 24 pt。修前组合也曾失败，修前单跑有通过记录。这个无思考用例不进入新增长思考分支，不能证明偶发失败完全无关。本包只许可完成时修正与越界夹回，未改持续尺寸跟随。未完成 I012 原具名 Find 卡死组合及旁白回归，保持开放。
- 后端 `WorkflowLifecycleTests.swift:4059` 的 `quickImageBatchResetsEachInputSaveAndRejectsPreviousCallbacks` 及定向复跑失败。该用例在服务创建时读取 `current.state.runs.last`，而 `QuickGeneration.swift` 先建服务后追加运行。本批未改这条后端路径或测试。需要后端复核建服务与取得运行身份的时点，保留旧回调拒绝断言。

### 8.4 需要设计方裁定

按开工说明 §2，3.7 本次只做核对。检查点均为 6fae5a11。未找到可用于确认具体规则的 12-18 草案正文。

| 项 | 现状 | 建议 |
|---|---|---|
| U26 | ChatWorkbenchView:2612、2783 分别控制草稿和提交，未见专门的跨会话占位。 | 确认切到非运行对话时的提示，保留现有草稿和运行归属。 |
| U28 | SharedModelLibraryCard:160 的需要准备状态包含多种来源。 | 仅在明确缺少本地文件且有下载路线时使用未下载，避免误报外盘断开。 |
| U29 | WorkflowOperationTree:81 有模态和分组顺序；选择器的排序不等于节点组内的业务顺序。 | 请提供组内目标顺序。 |
| U30 | WorkflowExamples:72 两行使用同组横坐标 0、280、560、840，纵坐标 0、400。 | 未见静态错位证据。完整模板的实际渲染仍需与具体反例核对。 |
| U31 | ChatImageSuggestion:13–22 接受「画」、draw、paint 等前缀，可能误中「画面比例」或 drawing tips。 | 确定中英文意图正反例后收窄。 |
| 导出和新建 | 未明确授权目录时只能碰撞后防覆盖。全局显示扩展名时系统面板仍显示 .dproject。 | 保留系统决定和权限边界。如希望延用手输名，需定义跨次记忆范围。 |
| 结果与画布 | 继续使用带入项目资产。重做可编辑配方需要另选模板。预览保存后显示已保存，按钮变灰，但当时 AXEnabled=1，见 `review/05-saved.ax.txt`。一次取消导出后工具条短暂灰显，切换模式恢复，未稳定复现。 | 单独确认是否需要带完整可编辑配方。后续分开复核无障碍激活和取消面板后的可用状态。 |
| 测试 | XCUITest 第二个场景遇到系统要求测试运行器访问可移除宗卷。 | 仅在设计方准备复验且本人愿意授予该访问时补跑。未点选系统授权。 |

### 8.5 双包与原生测试

两份 1.0 开发签名 Release 的 build 均为 `2026.12.21-0122`。相对于上述证据根，主程序在 `candidates/<用途>/d5e0a9f0534120a3f2281e778d4159d970fefbe5/D.app/Contents/MacOS/D`，同级候选目录有 D.xcarchive、匹配 dSYM、build/build-report.json、release-facts.json 及 prelaunch.json。

| 用途 | Bundle | 主程序 SHA-256 | 状态 |
|---|---|---|---|
| clean | first-test.D.preview.start02v20261221 | c6b9eb880a60abdc169ac3d3e2feb647bfbc0fac4d2ad9a0300d25a8af00c9a5 | 首次交付时未启动，复查没有容器、偏好、应用数据或保存的应用状态。后续检查见 §9。 |
| qa | first-test.D.preview.start02qav20261221 | bc702e793ceb3a88c53ae598a4ab693c7a402eb48928fedb2819f6ea7eab7b17 | 首次运行前无容器，本批真实操作仅用该包，正常退出。 |

- `tests/paired.json` 验证相同产品输入 `a1a5572cba838bfcc7f0cec7880a6e60b6592151ae8a81abd41555c55d2b6455`、引擎资源清单 `24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564`。两个包和归档均验签，沙盒开启，无共享组、测试残留和随包模型权重，七引擎齐全。两份默认关联读数一致。未把 QA 的使用状态带入全新包。
- Xcode 独立 Debug `first-test.start02x20261221.D` 与两个 Release 隔离。串行执行 `xcodebuild build-for-testing` 与 `xcodebuild test-without-building -xctestrun <隔离配置> -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO -only-testing:DUITests`。配置副本仅对齐实际签名的两个宿主 ID。构建成功。19 场中首场关闭欢迎窗后重开模型管理通过，第二场添加模型选择器取消未完成，余 17 场未执行。第二场等待空列表文字未命中，取界面快照时受系统询问阻塞，不能把未命中直接归因于权限。中止本轮 xcodebuild，不重复请求，测试进程已退出。见 `tests/xc-{build,run}.log`、`tests/xc-blocked.txt`。本轮交试用与独立审计，未通过全部回归，不作发布结论。

## 9. 自动化续验

2026-12-21，用户已允许 DUITests-Runner 访问可移除宗卷。续接 §8 的 2a86db51，沿用 d5e0a9f0 / 0122，仅修改测试与记录。证据以下均相对于 `D-Development/AgentTrials/D-REL-01/run-20261221-start02/tests/continuation/`。隐私项目、测试数据、日志与屏幕记录留本机。

### 9.1 复跑和修正

沿用 §8.5 串行命令，按类或方法限定 `-only-testing`，隔离 Debug、指定已运行的 qa Release 分开。首次续跑剩余 18 项为 5 通过、4 失败、9 跳过，见 `resume.log`。修正与准备专属场景后，19 个不同方法中 15 个有通过样本、1 失败、3 跳过。按方法汇总见 `outcomes.json`，保留各次结果。定向重跑不等于全套一次通过。

| 检查 | 结果及证据 |
|---|---|
| 启动、项目、模型管理 7 项 | 7a436e6f 修正无模型与搜索无匹配两个空态、系统面板取消、许可展开和具体下载资料的断言。修复前场中断后残留的测试进程干扰下一场。独立 Debug 连续 7/7，包括两次打开具名项目并核对原资产及草稿。未注册或下载。见 `final7.log`。 |
| 侧栏与导航 3 项 | 英文紧凑页签及中英 Quick 开合通过。原生几何失败，见下。 |
| 普通 QA 图像和工作流各 1 项 | f55d4db7 修正图像工具条仍按旧三组量间距的问题。核四组和两个项目按钮，保留父级原始读数。图像、收左栏、收双栏见 `image6.log`、`left6.log`、`both6.log`。工作流首次失败，切换外观后的样本通过，见 `idle.log`、`idleLight5.log`。 |
| 普通 QA 菜单和键盘 4 项 | 517971ee 核在运行的指定候选和菜单所有者。中文具名工作流与独立图像两种空闲菜单通过，未外推聊天。相同对象的更多与右键、Esc 恢复搜索焦点及选区、缩放键盘 100→83→100 通过。见 `namedMenu5.log`、`quickMenu5.log`、`tests/{context5,escape5,zoom1}.log`。缩放 XCTest 通过，外部旧脚本按 5 次点击汇总仍报失败。按实际 3 个点击点逐个核对独立命中、进程、源及唯一事件，3/3 匹配，保留 `tests/zoom1.json` 原判。 |
| 打开 2 项与拖动 1 项 | 跳过。F3 需要指定 Finder 关联和通过面板打开项目，本包限制用 open，未变更默认关联。J11 在自动和具名项目均持锁时要求已隔离交换目录的 both-swapped 回执，本轮独立包没有该回执。未交换目录或绕过持锁检查。须用允许 F3 方式的独立环境和具有真实交换记录的 J11 夹具另验。 |

定向 Swift Testing 56/57。UI 39/40，工作流、对话完成与音视频文件检查 17/17，见 `finalfocus.log`。59cad96d 修正 Quick 图像批次夹具。冻结安装时第一次创建服务尚无本次运行记录，旧测试提前读取上一条记录。现在检查首轮无活动运行、三次请求分别保存、首轮失败后两轮完成，以及旧回调与停止保护。未改变推理、保存或调度。无新增真实模型请求。

### 9.2 未通过与保护

- 侧栏几何。原生拖动目标 1280 × 800，实际高度曾为 804、801、803。对隔离 Debug 单独校正到 800 后仍卡在右栏展开宽度断言，未走完后续拖宽步骤。保留精确断言，撤去拖动试验。见 `geometry{,-stages}.log`、`geometry-fail/`。独立 QA 工作流也出现可见展开但辅助功能父级宽 36 而非 288，切浅色再恢复跟随系统后读到 288。图像项目胶囊父级宽 225，按实际子按钮加左右各 4 与 2× 画面核对约 239.5，右侧间距 8。两项父级偏差仍需追踪首次展开后的边界更新。见 `toolbar.png`、`../../review/qa-resume-{idle,wp7light,wp7system}.png`。
- 辅助核验。普通 QA 实际调宽至 1280、1100、1080，按两侧拖动把手位置与栏内模型块宽度核算，两栏各为 288、256、256，中间列 672、556、536，输入宽 648、532、512。两栏父级辅助功能宽度在这三档仍都报 288，窄窗读数不一致。见 `readings5.json`、`../../review/qa-resume-readings5-*.png`。这些读数不覆盖原生测试剩余步骤。
- I012。60 行表格在 1080 × 612 流式和解析后均贴底，缩至 900 × 612 出现横向滚动条，消息高从 3679 增至 3696，底部操作区超出可视区 17 pt，正文保留。见 `measure.log`、`measure-frames/table-{rendered,resized}.png`。临时读数代码已撤，原断言仍失败。这里是完成后重新排版，滚动位置合法，不满足 §1.1 只改完成时一次修正或越界夹回的条件。需单独验证表格重排时仅对原先跟随底部的会话重新对齐，同时保护用户已上滑的阅读位置。
- QA 恢复原草稿、77% 画布、1280 × 820 窗口和跟随系统，已正常退出。默认打开关联前后一致。续验没有启动或改动 Claude 包。开始前已存在其同名容器，未读取内容或清空。主程序摘要和容器目录元数据前后一致，不能据此判断容器仍为空。
