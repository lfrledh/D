# D-UI-START-03 · 新手第二条路收口 · 规格

设计方：Claude（Project “D”）｜2026-12-22｜设计方读的源码：`4d16f1b5`（`codex/ui-consolidated-20261020`，产品源码 `c28aeda4`）

## 目标

START-02 设计方复试有条件通过：三个 P0 成立，剩下的问题都不会丢作品，但仍会让新手困惑。本包把它们收掉，然后由设计方做最后一次复试，再回到 1.0 发行准备。

做完以后，新手应当：

- 在任何模式下都看得出自己在哪个项目里；
- 从一张满意的图「在工作流里接着用」时，得到一份能直接改、能直接跑的流程，而不是一个孤零零的素材；
- 看长思考时不用自己追着滚动；
- 不会被别的对话的停止键、误触发的画图提示弄糊涂。

## 0. 范围

来源：

- 设计方验收记录：Project 文档 `design/D-UI-START-02-验收记录.md`（下面「复试」指它）；
- 你方记录：`docs/tasks/D-UI-START-02.md` §8.4、§9；
- 后端：`docs/tasks/D-1.0-nonvisual-r5.3-results.zh-CN.md` §3。

| 节 | 内容 | 级别 |
|---|---|---|
| 1.1 | 项目胶囊在所有模式显示当前项目；⌘S 有反馈 | P0 |
| 1.2 | 「在工作流里接着用」带上生成配方（接 R5.3 B11） | P1 |
| 2.1 | 长思考跟随到底；表格重排后的位置（I012） | P1 |
| 2.2 | 别的对话在生成时（U26） | P1 |
| 2.3 | 画图提示的触发词（U31） | P1 |
| 2.4 | 节点列表组内排序（U29） | P2 |
| 2.5 | 「完整图像流程」的连线全部可见（U30） | P2 |
| 2.6 | 「未下载」（U28） | P2 |
| 2.7 | 看上去的可用状态与辅助功能一致 | P1 |
| 第 3 节 | 细节 5 项 | P2 |
| 7 | 验收与完整的 XCUITest | — |

---

## 1. P0 / P1：项目与工作流

### 1.1 项目胶囊在所有模式显示当前项目

**现象**：

- 打开「读书会海报2」后，在工作流模式下胶囊显示项目名；
- 切到快速生成或对话，胶囊变成「独立工作区」，菜单也像没打开项目；
- 在这里按 ⌘S，什么反应都没有。

你方截图 `run-20261221-start02/review/qa-04-saved.png` 和复试都看到了这一现象。

**原因**（设计方读码）：

- `DualWorkbenchView.displayedTitle` 取 `displayedOwner`；
- 非工作流模式下 `displayedOwner = chatModel`，即 `automaticQuickModel`，所以返回「独立工作区」。

**规则**：

- 胶囊表示“当前项目”，在对话、快速生成、工作流三种模式下一致：
  - 当前项目 = 工作流模式显示的项目 = 「存进项目」和「在工作流里接着用」的默认目标；
  - 先在代码里核对这三者是不是同一个。不是同一个的情况，记进“需要设计方裁定”。
- 胶囊标题：

| 状态 | 胶囊 |
|---|---|
| 临时对话 | 「临时对话」（不变） |
| 已打开项目 | 项目名，三种模式都一样 |
| 没有打开项目 | 「独立工作区」 |

- 胶囊菜单在三种模式下内容相同。
- 在对话和快速生成里，胶囊的悬停提示说明这里的内容不会自动进项目：
  - 「当前项目「{name}」。这里的内容要存进项目后才会保存到项目里。」
  - 工作流模式下，悬停提示不变。
- ⌘S（「文件 › 保存更改」）：
  - **已打开项目**：在三种模式下都可用，动作与工作流模式相同。保存后胶囊短暂显示「已保存」（沿用 `workflow.management.saved` 和现有时长）。没有未保存的改动时，也照样显示「已保存」，让用户知道按键生效了。
  - **没有打开项目**：维持现状，不做新动作。
- 不改胶囊的位置、尺寸、点击区。受 HIT-01 约束。

**判定**：

- 新建项目后切到快速生成，胶囊仍是项目名；
- 在快速生成里按 ⌘S，胶囊闪「已保存」；
- 切到对话、再切回工作流，胶囊始终是项目名；
- 关闭项目后，三种模式都显示「独立工作区」。

### 1.2 「在工作流里接着用」带上生成配方（R5.3 B11）

**现象**：复试里点它，得到一个新工作流，里面只有一个「项目资产」节点。新手不知道下一步做什么。

**后端已就绪**：`WorkflowController.addCollectedQuickWorkflow(for:from:target:isCurrent:)`（见第 5 节）。它新建一张可编辑的图（文字输入 → 原模型 → 结果），名字取资产名，原提示词、模型安装、种子和参数都还原。这是一次可撤销编辑，不会开始推理。

**规则**：

- **入口**：以下三处走同一个函数。
  - 结果工具条的「在工作流里接着用」；
  - ⋯ 菜单里同名的项；
  - 收录对话框里选「在工作流里接着用」的那条路径（`DualWorkbenchView` 里调用 `resultToCanvas(saved, from: destination)` 的两处）。
- **顺序**：
  1. 结果还没收进当前项目时，先走「存进项目」（规则同 START-02 2.5，包括独立工作区下的项目选择）。用户取消就停。
  2. 打开目标项目的工作流，在用户操作的当下取 `canvasInsertionTarget()`，调用 `addCollectedQuickWorkflow`。
  3. **成功**：
     - 切到工作流，选中新图，首显适配；
     - 状态行「已新建工作流「{name}」。可以改提示词或参数后再运行。」
- **还原不了时，退回放素材**（用现有的 `insertQuickResult`）：

| 失败 | 做法 | 状态行 |
|---|---|---|
| `targetChanged`、取消 | 静默停止，不放任何东西 | — |
| `installationChanged` | 放素材 | 「生成时用的模型已更换，没能还原这次的设置。已把结果作为素材放进工作流。」 |
| `notCollected`、`sourceUnavailable`、`incompleteParameters`、`missingInput`、`unsupportedOutput` | 放素材 | 「没能还原这次的生成设置。已把结果作为素材放进工作流。」 |

- **放素材时不留死路**：
  - 状态行末尾加可点的「添加下一步…」；
  - 它打开画布现有的添加节点入口，插入位置在该素材节点右侧。
  - 不新做面板。
- **新图已建、但保存失败时**（文件、权限等错误）：
  - 新图留在编辑器里；
  - 用现有的问题提示，加「重试保存」按钮，调用 `controller.saveExplicitEdits()`；
  - 不再调用 `addCollectedQuickWorkflow`，不会建出第二张图。
- 不填默认值，不自己拼参数，不换成同型号的另一份安装。
- 文字、音乐、视频结果也走同一函数。还原不了就按上表退回。

**判定**：

- 用 Klein 生成一张、存进项目、点「在工作流里接着用」：
  - 得到新图：文字输入 → 图像生成 → 候选转列表 → 预览，共四个节点，名字是提示词的前段；
  - 文字节点里是原提示词，生成节点的模型和种子与原图相同。
- 运行一次，得到与原图同尺寸的结果。这次真实推理是可选的，最多一次。
- 组件测试覆盖：
  - 成功；
  - `installationChanged` 和 `incompleteParameters` 各退回一次；
  - 保存失败后重试，只建出一张图。

---

## 2. P1 / P2：看得懂、不误导

### 2.1 长思考跟随到底；表格重排（I012）

**现象**：

- 复试里 9B 思考 4 分 24 秒。生成过程中，展开的思考越长越高，视图停在原处，要自己往下滚才看得到新内容。
- 完成那一刻是对的（START-02 1.1 已成立）。

**规则**：

- **跟随**：
  - 用户没有往上滚时（`followsBottom` 为真），生成中的内容（展开的实时思考和正文）一增长，最后一条消息的底部就保持可见。
  - 节流到每秒不超过 10 次。不能比现在更卡。
- **停止跟随**：用户主动往上滚，就停止跟随，保留阅读位置。
- **恢复跟随**：点「到底部」，或手动滚回底部（离底 ≤ 1 pt）。
- **表格重排**（你方 §9.2 的诊断，设计方同意）：
  - 完成后、或窗口改变宽度后，内容会重新排版、高度变化。
  - 变化前在跟随底部的会话，重新贴底一次。
  - 变化前用户已上滑的会话，保持原阅读位置：以视口顶部那条消息为锚点。
- 仍受 I012 约束：不换滚动容器，不改 `LazyVStack`。

**判定**：

- CPU 替身引擎，3000 token 思考加正文，每秒采样一次。
  - 不碰滚动时，所有样本离底 ≤ 1 pt；
  - 第 5 秒上滑 200 pt 后，其后的样本偏移不变；
  - 点「到底部」后恢复贴底。
- `streamedMarkdownKeepsTailAfterParsingAndResize` 通过。不放宽断言。

### 2.2 别的对话在生成时（U26）

**现象**（设计方读码）：

- `composerSubmitButton` 只看全局的 `chat.canStopGeneration`。
- 对话 A 在生成时切到对话 B，B 的输入框旁也出现停止键，点它会停掉 A。

**规则**：

- **停止键**：只出现在正在生成（或正在准备发送）的那个对话里，即 `activeSessionID` 或 `preparingSendSessionID` 等于当前对话时。
- **在别的对话里**：
  - 显示发送键，不可用；
  - 悬停提示和辅助功能提示：「另一个对话正在生成。完成或停止后才能发送。」；
  - 输入框可以照常写草稿。草稿为空时，占位文字是「另一个对话正在生成…」。
- **左栏对话列表**：正在生成的那一行，标题右侧显示一个最小号的进行中标记（`ProgressView`，`.mini`），辅助功能名「正在生成」。完成或停止后消失。
- 不改运行归属、草稿保存和一次只跑一个对话的规则。

**判定**：

- A 生成时切到 B：没有停止键，发送键灰，占位和提示是上面的文字，左栏 A 行有标记。
- 切回 A：停止键在，可用。

### 2.3 画图提示的触发词（U31）

**现象**：`ChatImageSuggestion.prompt` 认「画」开头和 draw / paint 前缀，所以「画面比例怎么调」「drawing tips」也会出现画图提示。

**规则**（先去掉首尾空白；英文不分大小写）：

1. **中文「画」**：
   - 去掉可选的前缀「给我」「帮我」「请」「请帮我」后，必须以「画」开头；
   - 并且「画」后面紧跟：「个」「张」「幅」「只」，或「一」「两」「几」再加「个 / 张 / 幅 / 只 / 条 / 位 / 座 / 片 / 组」。
   - 带过去的文字：「画」之后的部分，与现在相同。
2. **中文「生成 / 做 / 来」**：
   - 以「生成」「做」「来」开头，紧接「一张」「两张」「几张」；
   - 并且整句含「图」「画」「照片」「海报」「插画」「壁纸」之一。
   - 「生成图片」「生成图像」开头也算。
   - 带过去的文字：整句。
3. **英文**：
   - 以下面任一开头："draw a "、"draw an "、"draw me "、"paint a "、"paint an "、"paint me "、"generate an image"、"make a picture"、"make an image"、"create an image"；
   - 但 "draw a/an" 后面的词是 conclusion、comparison、distinction、parallel、line 时不触发。
   - 带过去的文字：整句。
4. 其余一律不触发。

| 应触发 | 不应触发 |
|---|---|
| 画一只雪地里的橘猫 | 画面比例怎么调 |
| 帮我画张读书会海报 | 画家梵高的生平 |
| 请画两幅水彩风景 | 画质太差了怎么办 |
| 给我画个小王子 | 画一下这个流程 |
| 生成一张小王子的海报 | 生成一张表格 |
| 做几张夏日壁纸 | 做一张计划表 |
| 生成图片：海边日落 | 怎么画好人像 |
| Draw a cat in the snow | drawing tips for beginners |
| paint me a sunset | draw a conclusion from this data |
| Generate an image of a lighthouse | paint colors for a bedroom |

**判定**：上表 20 条写成组件测试，全部通过。

### 2.4 节点列表组内排序（U29）

**规则**：

- 节点列表「模型」分支（`WorkflowOperationTree` 的 `build`，`prefix == "models"`）里，每组的叶子按选模型窗口的同一档位排序，档位相同再按标题（`localizedStandardCompare`）。档位取 `PickerModelFacts(entry:inventory:).rank`：
  - 0 已装；
  - 1 适合本机；
  - 2 不明；
  - 3 跑不动。
- 「家族」子组按组内最好的档位排，再按名称。
- 顶层模态组仍是 图像 → 文字 → 视频 → 音频。
- 「程序」分支不变。

**判定**：组件测试用 4 个档位各 1 个、同档 2 个的夹具，核对顺序。

### 2.5 「完整图像流程」的连线全部可见（U30）

**现象**：

- 模板两行，各 4 个节点。第一行末尾到第二行开头的折返线是曲线，会向左伸出 x = 0 之外。
- 首显适配只算节点，这段线可能落到左栏下面。

**规则**：

- 首显适配的范围 = 节点与全部连线的外包框，再加现有边距。
- 在 1280 × 800、两侧栏都展开时，8 个节点、7 条连线完整可见，不在侧栏或顶栏下面。
- 只调适配，不改模板坐标。只靠适配做不到时，记进“需要设计方裁定”，附截图。

**判定**：上述窗口的截图，加适配范围的组件测试。

### 2.6 「未下载」（U28）

**规则**：

- 选模型卡片上，只有同时满足以下两条时写「未下载」，其余情况沿用现有文字：
  - 明确没有本地文件；
  - 目录里有下载路线。
- 外接盘断开、需要授权等情况，不写「未下载」。

这是你方 §8.4 的建议，设计方同意。

**判定**：组件测试覆盖“无文件有路线”和“外盘断开”两种。

### 2.7 看上去的可用状态与辅助功能一致

| 项 | 现象（你方记录） | 规则 |
|---|---|---|
| 预览节点「保存」 | 已保存后按钮变灰，但 `AXEnabled=1`（`review/05-saved.ax.txt`） | 真正禁用（`.disabled`），辅助功能名「已保存」 |
| 取消导出后的工具条 | 系统面板取消后，工具条短暂变灰，切模式才恢复 | 面板以任何方式关闭（取消、Esc、失败），工具条立即恢复可用。加组件测试 |
| 侧栏辅助功能宽度 | 首次展开后父级宽 36，实际 288；窄窗三档都报 288（§9.2） | 查首次展开和改宽度后边界没更新的原因，修正。查到原因在系统框架、我方改不了时，写明证据并停手。不放宽 `WorkbenchGlassGeometryTests` 的断言 |

---

## 3. P2：细节（额度不够时最先放弃，按顺序裁）

| # | 内容 | 规则 |
|---|---|---|
| 3.1 | 「已新开一份图像草稿」一直留着 | 这份草稿开始生成，或用户离开图像模式时，状态行收起 |
| 3.2 | 深度思考菜单每项重复前缀 | 胶囊仍显示「深度思考：自动」。菜单项改用新键 `chat.thinking.item.model` / `.on` / `.off`：「自动」「开」「关」，带勾选 |
| 3.3 | 设置 › 模型存储，「内存预算不足时」一行贴着分组标题 | 该行与标题之间用其他分组相同的间距（`LowMemoryDecisionPanel` 所在处） |
| 3.4 | 「添加本地模型」面板在选位置前几乎是空的 | 标题下加一行说明 `modelManagement.local.intro`：「选择电脑上存放模型的文件夹。D 会识别型号，然后你可以直接使用原文件，或复制一份到模型库。」 |
| 3.5 | 正文生成中显示原始 `**` | 可选。流式阶段把已结束的段落（遇到空行）按 Markdown 显示，最后一段保持纯文本。只要影响 I012 或 2.1 的任何测试，就放弃并记录 |

---

## 4. 不在本包

- **跨重开的导出避重名**：R5.3 B12 只在本次打开的项目内记住位置，这是沙盒授权的限制。设计方接受，不加新入口。
- **生成中的实时思考用量**：R5.3 B8 只回答，没有接口。
- **F3、J11 两个 XCUITest**：需要专门的关联或交换目录环境。继续标“跳过（环境）”，不改默认关联。
- **资产默认名**：R5.3 B10 已在后端改为取提示词，前端不用动，验收时看一眼。

---

## 5. 要用到的后端接口（摘自 R5.3 §3）

| 接口 | 用在 | 不能继续时 |
|---|---|---|
| `WorkflowController.addCollectedQuickWorkflow(for:from:target:isCurrent:)` | 1.2。参数依次为：收录回执 `.saved` 的 `destination`、原 Quick 的 `store`、`canvasInsertionTarget()`、每次重读当前选择的闭包。返回新图 UUID | 见 1.2 失败表 |
| `WorkflowController.collectedQuickWorkflow(...)` | 本包不用（只读预览） | — |
| `controller.saveExplicitEdits()` | 1.2 保存失败后的「重试保存」 | 再失败就显示原错误，不重建 |
| `WorkflowController.canvasInsertionTarget()` | 1.2，在用户操作的当下取 | 取不到就按“不可编辑”的现有提示处理 |
| `session.suggestExport` / `noteSuccessfulPanelExport` | R5.3 已在 `QuickGenerationView.export` 接好，前端不动 | — |
| `GeneratedAssetName.stem(_:)` | 已用于导出文件名，不动 | — |

调用都在主线程。目标已变或正在运行时，放弃这次请求。

---

## 6. 文案

| 键 | 中文 | English |
|---|---|---|
| `layout.chip.projectHelp` | 当前项目「{name}」。这里的内容要存进项目后才会保存到项目里。 | Current project: “{name}”. Content here is added to the project when you save it there. |
| `quick.continue.created` | 已新建工作流「{name}」。可以改提示词或参数后再运行。 | Created workflow “{name}”. Edit the prompt or settings, then run it. |
| `quick.continue.fallback` | 没能还原这次的生成设置。已把结果作为素材放进工作流。 | Couldn’t restore the settings used for this result. It was added to the workflow as an asset. |
| `quick.continue.modelChanged` | 生成时用的模型已更换，没能还原这次的设置。已把结果作为素材放进工作流。 | The model used for this result has changed, so its settings couldn’t be restored. It was added to the workflow as an asset. |
| `quick.continue.addNext` | 添加下一步… | Add Next Step… |
| `quick.continue.retrySave` | 重试保存 | Retry Saving |
| `chat.otherRunning.placeholder` | 另一个对话正在生成… | Another conversation is generating… |
| `chat.otherRunning.help` | 另一个对话正在生成。完成或停止后才能发送。 | Another conversation is generating. You can send when it finishes or stops. |
| `chat.list.generating` | 正在生成 | Generating |
| `chat.thinking.item.model` | 自动 | Automatic |
| `chat.thinking.item.on` | 开 | On |
| `chat.thinking.item.off` | 关 | Off |
| `modelManagement.local.intro` | 选择电脑上存放模型的文件夹。D 会识别型号，然后你可以直接使用原文件，或复制一份到模型库。 | Choose a folder on this Mac that contains a model. D will identify it, then you can use the original files or copy them into the model library. |

- 键名可以按现有命名习惯调整，记进记录。
- 文字不能改。需要改的，记进“需要设计方裁定”。

---

## 7. 验收

### 7.1 新手剧本（英文全套截图，中文抽查）

**环境**：全新容器（新的 bundle id、空容器）。用「使用电脑上已有的模型… › 直接使用原文件」加入以下模型，不复制、不移动：

- Qwen2.5 0.5B；
- FLUX.2 Klein 4B Q8。

**步骤**：

1. 胶囊 › 新建项目…，存为「读书会海报」。切到快速生成，胶囊仍是项目名；按 ⌘S，闪「已保存」（1.1）。
2. 图像生成一张 →「存进项目」→ 资产名是提示词的前段（B10）→「在工作流里接着用」→ 四个节点的新图，提示词和种子与原图相同（1.2）。
3. 回快速生成，把同一张图导出两次到同一文件夹：第二次直接预填「(2)」，没有系统替换框（B12，本次打开内）。
4. 对话：A 用 0.5B 发一句长回答，生成中切到 B（2.2）。
5. 对话里输入上表的两条正例、两条反例，看画图提示出不出现（2.3）。
6. 1.1 用替身引擎做跟随的帧采样（2.1）。
7. 工作流 › 模板「完整图像流程」：1280 × 800 首显截图（2.5）。节点列表模型分支截图（2.4）。
8. 设置 › 模型存储；「添加本地模型」面板（3.3、3.4）。

### 7.2 判定

写在各节末尾；没写的，按“截图能看出改了”判定。

### 7.3 回归

- I012 滚动反例，含 `streamedMarkdownKeepsTailAfterParsingAndResize`；
- HIT-01：顶栏每个按钮真实点击一轮，改变窗口尺寸前后各一次；
- `check-ui-consistency.py`；
- Swift 测试全部通过；
- **XCUITest 全套跑一次**（宗卷授权已允许），F3、J11 按第 4 节标跳过。其余每个方法都要有本包源码上的通过样本，失败的写原因。

## 8. 2026-12-22 实施与复验

以施工分支 `4d16f1b532dac619d06885c3c329b3abeaba6e9e` 为起点。首交规格 `8a3be761`，R069 与当前行动 `6a5e393e`。证据根为外盘 `D-Development/AgentTrials/D-REL-01/run-20261222-start03/`，审阅入口 `review/index.html`。下表的日志均在 `tests/`，原始画面、测试项目和本地路径不入 Git。

### 8.1 逐项结果

| 范围 | 文件与提交 | 已核范围、边界 |
|---|---|---|
| 1.1 | DualWorkbenchView、双语包，df181a6c、c86a4f2e | 具名画布项目是标题、收录与接续的目标。临时对话例外。独立内容不会随保存自动收录。英文新建、切 Quick、⌘S 显示 Saved、切对话及工作流，见 qa-01 系列和顶栏实点。 |
| 1.2 | DualWorkbenchView、QuickCanvasRequest、QuickGenerationView、WorkflowCanvasView、WorkbenchSystemCommandTests、双语包，dad4fcc4、58543ffe、8dc29981、ee533039、a937203f | 工具条、更多菜单、收录回执走同一路径。只调用 B11，用原安装和原参数，不自动运行。切会话、模式或项目时取消，聊天收录第一处异步等待前即持有可取消任务。最后一项经独立只读复核，未在真实模型写入中强制打断。组件见 continuation2.log、continuation-final.log。 |
| 2.2 | ChatWorkbenchView、ChatPresentationTests、WorkbenchAppearance、双语包，cc259444、730b6bf4 | 在 A 可停，B 发送不可用、可写草稿，切回 A 再停止并等释放。final-native.log、ax-final-native.txt、review/final-native/owner-*.png 为 CPU 宿主。0.5B 阻塞见下。 |
| 2.3 | ChatImageSuggestion、WorkbenchSystemCommandTests，7ed930f3 | 20 条指定正反例及补例，chat-intent.log。真实英文草稿两正两反、中文一正一反。 |
| 2.1 | ChatWorkbenchView、ChatPresentationTests，a02891c8、9d331b0b、101a8b66 | 内容变化合并跟随，保留原生滚动与按需列表。固定宿主窗口尺寸，末行断言保留。帧读数和未通过项见下。 |
| 2.7 | WorkbenchSidebar、WorkflowAssetContainerView、WorkbenchAppearance、QuickGenerationView、WorkbenchSystemCommandTests，3e77f298、fb8066b5 | 导出面板结束后恢复操作，取消后直接再次导出。panels.log 覆盖返回、取消和错误。侧栏与收录读数见下。 |
| 2.5 | WorkflowCanvasViewportInteraction、WorkflowCanvasViewportTests，53fc976a | 首次适配含曲线路径与线宽，不移模板节点。1280 × 800 双栏展开，8 节点和 7 条线见 qa-07-both.png。 |
| 2.4 | WorkflowOperationTree、DualWorkbenchView、SharedLibraryBrowser、SharedModelLibraryCard、WorkbenchSystemCommandTests，af6ebbd7 | 按选择器四档、家族内最佳档、同档按本地化自然顺序。2.4、2.5 见 model-fit.log。 |
| 2.6 | SharedModelLibraryCard、ModelLibraryPresentationTests、双语包，f3ff35ae | 仅可下载且明确无文件时报未下载，脱盘及失权保留原状态。dyn-sized.log 组件，qa-02-picker.png 实景。 |
| 3.1–3.4 | DualWorkbenchView、QuickGenerationView、ChatWorkbenchView、WorkbenchSettingsView、ModelLocalFilesForm、双语包，236b8e46、e814247e、93f364b3、e7435401 | 图像草稿提示随离开或开始生成收起，思考菜单精简并标当前项，存储间距和本地文件说明见 qa-08、qa-cn。未用 9B 重跑。 |
| 3.5 | 未实施 | 可选。鉴于紧凑窗口末行定位仍不稳定，保留流式纯文本与结束后排版，不额外增加段落切换。 |
| 7.3 | WorkbenchMenuAcceptanceTests、ChatMessageClarityTests，38639ea3、161d180e | 只增加隔离 QA 身份和按起点已有 partial.stopped 中英文更新两条过期断言，保留停止原因与原内容不变的断言。continuation-final.log 修前失败，continue-ui03.log 修后该项通过。 |

### 8.2 普通应用与退回

首次试用是隔离空容器 1835（`101a8b66195ec9860d281e3be26eb6ec87c0f574`），之后增补停用状态的辅助功能读回和聊天收录期间的归属保护。英文剧本和中文抽查按步骤列于 `tests/photos.tsv`。两个本地模型均直接使用原文件。Klein 4B Q8 共两次，第一次生成后存进「读书会海报」，资产名和新图为 Book club poster。第二次在审阅运行计划后手动启动。原文、安装、参数一致，种子 42，4 步，512 × 512。四节点执行成功，两份 PNG 的 SHA-256 均为 `105e14cf7aa2b07c2b74546fbce0d5a611799e74dbe3dce2af5b0865fac2c846`。见 `recipe.json` 和 qa-02 系列。B12 同一次打开第二次预填 Book club poster (2).png，原文件与新文件都可读，见 `export-read.txt`。未扩大为跨重开授权。

| 分支 | 状态行与后续动作 | 证据 |
|---|---|---|
| 目标变化或取消 | 无状态行，不插入 | 组件，未损坏真实项目造错 |
| 安装已换 | quick.continue.modelChanged，放入材料，可点“添加下一步…” | 组件 |
| 缺参数等无法还原 | quick.continue.fallback，同样提供下一步，插入点在原材料右侧 | 组件 |
| 新图已建但保存失败 | 沿用原错误，点“重试保存”只调 saveExplicitEdits，保留同一张图 | 路由与 R5.3 保存重试组件 |

### 8.3 跟随、重排与辅助功能

- 修改前 native-before.log 5 项，修改后 final-native.log 前台 7 项通过。CPU 流按 3,000 个思考片段、300 个正文片段注入，观察间隔 1 秒。修前离底从第 1 秒 287 pt 增至第 10 秒 4877 pt，修后 12 个样本均 0。第 5 秒后原生上滑 200 pt，第 6–8 秒同一行顶均为 −1945 pt，第 8 秒后点到底部，第 9–12 秒均 0。折叠时上方阅读行 y 保持 96。表格流式、解析、缩窄三点分别为修前 0 / 0 / 20.5，修后 0 / 0 / −0.5 pt。见 live-before.log、chat-intent.log、final-native.log。未以此关闭 I012。
- 侧栏原先在两层动画尺寸修饰器外做合成辅助功能分组，父级可能保留第一次报告的 36 或 288。现在在实际玻璃板上从原生 bounds 换算屏幕边界，变化时发尺寸通知，测量层不接收点击。隔离普通应用中 1280、1100、1080 窗宽两栏各 288、256、256，折叠至 36 × 36，展开回 256。宽窄各实点 11 个顶栏入口，见 native.jsonl。这些普通应用读数与 XCUITest 分开。
- 730b6bf4 的中间 QA 编译因独立复核发现收录时序问题，在打包前停止。最终 QA 1913 在原隔离项目冷开，读回同一 4 节点配方和两个各 8 节点模板。再次收录后，预览按钮从前包的 Saved、AXEnabled=1 变为“已保存”、AXEnabled=0，且没有第三件资产。见 qa-02-asset.ax.txt、qa-final-saved.ax.txt。复测三档，1080 × 700 下用两个原生把手各向内拖 200 pt，两栏各 344，中间列 360。对话和工作流 ⌘S 都显示“已保存”。⌘W 关闭项目后重新打开窗口，工作流、图像、对话均为“独立工作区”。见 qa-final-*。QA 已正常退出。

### 8.4 检查与待裁定

- 语言包结构、占位和代码消费检查无新增问题。§6 要求原文与现行术语检查冲突，`check-ui-consistency.py` **失败**（guard-final.log）。建议只将 quick.continue.created 的“提示词”改为“描述”，另外两句的“素材”改为“材料”。本次保留任务包原文和原检查，不提升基线。重试保存复用 `chat.knowledgePanel.retrySavingRawOrderingNoInference` 的中英同文，§2.6 采用 `start.picker.notDownloaded`。
- 0.5B 直接使用原文件成功。ProjectSession 的多轮能力检查要求 supportsOrderedMessages，Qwen2.5 0.5B Instruct 4-bit 不符合。英文与中文分别见 qa-04-incompatible、qa-cn-chat-picker 的 AX 记录。未改后端、未改模型、未用 9B。建议换用获准支持多轮的小模型另做真人切换。规格写左栏，现有对话列表在右栏，本批保留原位置。
- `scripts/test-workbench.sh` 在术语门禁停下。单独运行 50 项目录与注册检查通过。Swift 全量见 final-all.log，240、1537 两套 Swift Testing 汇总通过（含环境跳过），DWorkbench XCTest 44 项通过。UITests XCTest 7 项中 3 失败、1 跳过。ChatDynamicBottomHostingTests 的隐藏工作流、隐藏资料库、紧凑重生成三项底部估值约 20 pt 但末行 frame 未读到。恢复原跟随实现仍失败，启用跟踪曾通过，不能据此判定已修复或全属旧问题。见 dyn-pre-follow.log、dyn-sized.log、host-final.log。保留断言，按 §3 限制停止该宿主反复试验。
- Xcode 使用独立 Debug 身份，`xcodebuild build-for-testing` 后串行 `test-without-building`（`-parallel-testing-enabled NO`）。代码快照 ee533039。逐方法见 xc/methods.tsv、xc/base-full.log。19 个方法中 8 通过。testNativeSidebarAndNavigationGeometry 请求 1280 × 800，实际 1280 × 816，记录失败时 Runner 被可移除宗卷权限挡住，见 xc/geometry-debug.json、xc/runner1.txt。未代点或再触发。其余 7 项受阻未跑，F3 两项及 J11 一项按 §4 跳过。需在授权可用时核对原生调窗端点，保留窗口和侧栏断言后复跑。独立原生读数不替代 XCUITest。

- 补做同条件对照。用 git archive 取起点 4d16f1b5 的 UI 包和根 Swift 包，使用无差异的后端、Vendor 和同一构建缓存，完成对照后切回交付源码重新编译测试。base-hosts.log、final-hosts.log 中同三项在相同 XCTUnwrap 处失败（2153 / 2299 行）。不能用单次读取成功关闭。
- 普通 SwiftPM 的 UI Swift Testing 输出没有最终汇总，改用独立前台宿主串行加载同一 UITests.xctest。marker-ui03.log 显示 867 项，6 跳过，19 个方法共 50 处失败。两项音视频最初缺测试文件，补合成样本后发现 H.264 首帧时间戳不连续，改用无 B 帧的连续 PTS 样本，两版均通过（base-av03.log、final-av03.log）。另 17 个方法在起点和交付版定向重放的失败断言集合相同，各 47 处，涉及侧栏显隐、草稿撤销和保存、画布定位、命中、缩放及检查器等。全跑和定向时有个别失败位置不同。见 compare03.tsv、base-marker03.log、final-marker03.log。不能推断根因都相同。后续应先在可见窗口区分输入与辅助功能挂载，再定位具体产品路径，不更改验收阈值。最终产品定向 26 项通过，见 proof03.log，复得相同流式与表格读数。

### 8.5 复试入口

产品提交 `161d180e2f21a928c5ffcd449d0d72578f122dc3`，普通开发签名 Release `2026.12.22-1913`，资源 `24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564`。同源码双包，应用、归档、两架构 dSYM、签名、沙盒、七引擎、零模型权重、无可见测试残留见 `tests/paired.json` 及各候选目录的 `release-facts.json`。默认关联未变。以下路径相对证据根，同目录有 D.xcarchive。

| 用途 | bundle | 应用 | 主程序 SHA-256 |
|---|---|---|---|
| 已正常退出的 QA | `first-test.D.preview.start03qav20261222` | `candidates/qa/161d180e2f21a928c5ffcd449d0d72578f122dc3/D.app` | `0f865de2feff134e967721372223ed9f31a41a0e2172c9678b245f07602b5a96` |
| 未启动，无容器、偏好或保存状态 | `first-test.D.preview.start03v20261222` | `candidates/clean/161d180e2f21a928c5ffcd449d0d72578f122dc3/D.app` | `d2406151f4b781699a8aff1beea4efb09d64ac22d6b011d60a4d4258b7a3fdb1` |

1. 新建项目后切到快速生成与对话，按 ⌘S 应看到项目名短暂变为“已保存”。
2. 生成一张图并存进项目，点“在工作流里接着用”，应得到保留描述、安装与种子的四节点新图，点击运行前不推理。
3. 同一次打开里取消导出后应能立即再试，第二次导出应预填不冲突的名字。
4. 用支持多轮的模型在 A 生成时切到 B，应能写草稿但不能停止 A，切回 A 才有停止按钮。
5. 观察思考和长表格的跟随，上滑后阅读位置应保持，点到底部后应继续跟随。
6. 在 1280 × 800 两栏展开时新建完整图像流程，应看全 8 个节点与 7 条连线。
