# D-UI-GLASS-03：子窗口、弹出层和其他大块玻璃也压住窗外颜色

规格 r1（2026-12-03）。由产品负责人与设计方提供。稳定规则见[协作规程](../../MULTI_AGENT_WORKFLOW.zh-CN.md)。

## 背景

GLASS-02 只加重了左右两个边栏的着色。用户试用时看到，从菜单打开的子窗口（如资源库、设置）仍然透出窗口后面的桌面颜色。

这些子窗口都不是独立窗口，而是 `WorkbenchChildPanel` 盖在主窗口内容上的层，用 `.workbenchPanel(in:)` 画原生玻璃。它们的着色仍是原公式：默认通透度下只有 0.1575。DIAG-02 已证实，原生玻璃会带进窗外颜色，与位置、大小没有简单关系。所以凡是大块玻璃都会有这个问题。

设计原则是：每一个界面都是不透明画布上漂浮的玻璃组件，玻璃里只看得到 D 自己的内容。这条原则要落实到每一个子窗口、弹出层和面板。

## 规格

- task_id：D-UI-GLASS-03；spec_revision：r1。
- source_base：本批 D-UI-HIT-01 完成后的同线提交。
- 做法沿用用户在 GLASS-02 裁定的 M1：仍用原生玻璃，只加重着色。不改形状、尺寸、布局。

### 1. 普查

列出主窗口里所有玻璃表面，一类占一行。包括：
- 全部 49 处 `.workbenchPanel(` 调用；
- `WorkbenchPopup` 的弹出菜单（独立窗口里的 `NSGlassEffectView`）；
- `ChatMessageChrome` 里唯一的系统 `.popover`；
- `WorkbenchChildPanels.present` 改画的提示框。

每行写：位置、表面名称、典型尺寸、现在用哪条着色公式。

### 2. 实测与分级

采集沿用 DIAG-02 / GLASS-02 的红蓝方法：纯色画布，1280 × 800 pt，通透度取 0.55 与 1，深色与浅色。

每一类表面先量现状的峰值，再分级：
- **峰值不超过 8**：不动。
- **超过 8**：改用 GLASS-02 的边栏公式（通透度 0 → 0.85，0.55 → 0.70，0.55 以上保持 0.70），再量一次。
- **用边栏公式仍超过 8**：在 0.75、0.80、0.85 里取能做到不超过 8 的最低一档，作为这一类的下限，并相应抬高曲线的 0.55 点。每多一类，就在 `WorkbenchDesignTokens.swift` 加一组命名的三点 token。

至少要实测这些表面：
- 子窗口：设置、资源库、模型库、下载、功能指南、元数据面板、管理对话预设、一个未保存提示、一个改画的提示框；
- 对话消息块；
- 工作流节点卡片；
- 工作流底部运行条与检查面板；
- 输入框；
- 作品工具条；
- 弹出菜单：完全落在主窗口内的那一部分。

### 3. 弹出菜单与系统弹出层

- D 的弹出菜单是独立的透明窗口。它落在主窗口里的部分，背后就是主窗口，按上面的标准量；伸出主窗口的部分会显示桌面，与系统菜单相同，只记录，不要求。
- `ChatMessageChrome` 的系统 `.popover` 若与 D 的视觉不一致，改用 D 现有的弹出层呈现同样的内容。只改呈现方式，不改内容和行为。若改不了，写明原因。
- 系统的打开 / 存储面板等不在本任务范围。

### 4. 不变的部分

- 系统“减少透明度”“增强对比度”打开时的现有回退不变（各截一张，与改前逐像素对照）。
- 实色材质不变。
- 顶部胶囊、侧栏开关等实测不超过 8 的小元素不变。

### 允许路径

- `Packages/UI/Sources/UI/Views/Quick/WorkbenchAppearance.swift`、`WorkbenchDesignTokens.swift`；
- `Packages/UI/Sources/UI/Views/WorkbenchChildPanel.swift`、`Quick/WorkbenchPopup.swift`；
- `Chat/ChatMessageChrome.swift`，以及各调用处为了传入表面类别所做的最小改动；
- 对应测试，本任务文件。

## 验收

1. **普查与读数表**：每类表面的改前、改后峰值与外带均值，以及用的公式或下限；表里所有改后峰值都不超过 8。
2. **其他元素不变**：未改的元素固定点 RGB 与改前相差不超过 1。
3. **单元测试**：每组 token 的三个点和中间值。
4. **回复里直接插图**：
   - 设置、资源库、模型库、功能指南、一个提示框、一个弹出菜单、一条对话消息、一个节点，各一张改前改后并排；
   - 纯色画布上的红蓝差异图一张；
   - 中文的深色、浅色各一组。

## 记录

（普查表、读数与截图写在这里。）

本批接纳前轮交付后，main 读回为 `3ec0e75c76019f5c0e24b59efb54c6f4ceb527cd`。GLASS-03 的改前普通候选以 HIT-01 同线交付为准。

### 改前玻璃表面普查

基线候选为普通 Release `2daccf7daeddd72587d63e8683dce057afcfd9ee`。以下位置按该提交计行。G 表示原生玻璃着色量 `0.35 × (1 − 通透度)`，S 表示已有边栏曲线，通透度 0 / 0.55 / 1 的着色量分别为 0.85 / 0.70 / 0.70。纯色材质和系统辅助显示设置另测。

| 表面及典型尺寸（pt） | 源文件与原调用行 | 改前着色 |
|---|---|---|
| 左右栏、收栏玻璃与标签轨道；展开默认 256 或 288、收起 36，轨道高 28 | WorkbenchSidebar 510、696 | 展开 S，收起及一般轨道 G |
| 导航分段、顶部胶囊、侧栏开关、作品工具条；图标常用 28、控件以本身轮廓计算 | DualWorkbenchView 693，WorkbenchDesignTokens 351，WorkbenchAppearance 532、694，ChatMessageChrome 24，QuickResultToolbar 108 | G |
| 聊天输入框、标题、工具/操作胶囊；气泡和编辑器依内容高度 | ChatWorkbenchView 2105、2383、2428、2500，ChatMessageTools 193 | G |
| Quick 输入、材料、参数与音频卡片；按中间列与内容排版 | QuickMaterialComposer 107，QuickGenerationView 692、781，QuickAudioViews 333、515 | G |
| 同窗子面板与提示框；设置及预设 920×660，典型资源/模型/下载/元数据 840×560，应用提示 560×300，未保存内层宽 520 | WorkbenchChildPanel 479、496 | 主框 G，内层 G |
| 节点卡片、属性输入、画布浮层、运行条与预览；节点随画布缩放，运行条高 44，1280×800 预览 440×420 | WorkflowCanvasView 739、751、758、760、1433、1593、2800，WorkflowDockPresentation 101，WorkflowGraphSurface 492、498、1123、1497、1575，WorkflowHostView 110、259 | G |
| 聊天外观与记忆设置、模型/资源库、工作流资源选择与拖放；尺寸随父组件 | ChatDisplayPreferencesPanel 163、167、170、183，ChatMemoryPanel 79、117，ChatSettingsPanels 39，ModelNodeViews 369，SharedLibraryBrowser 2229，WorkflowLibraries 109、258，WorkflowLibrarySurfaceDrop 181、228，WorkbenchAppearance 237（转发） | G |
| D 菜单；行随实际文本，面板宽 200–320 | WorkbenchPopup 的 NSGlassEffectView 附于打开它的 App 窗口 | G |
| 系统回答格式弹层；内容 300×360 | ChatMessageChrome 的系统 popover；ChatWorkbenchView 的“回答格式”按钮 | 系统材质 |

完整的可定位行号保存在本机本批证据目录 `glass/surface-source.tsv`。上述尺寸用于识别表面，逐色采样以每次测得的原生窗口和控件边界为准。

### 第一版普通候选的测量（2026-12-03）

改前普通 Release 为 `2daccf7daeddd72587d63e8683dce057afcfd9ee`，本次测量的普通 Release 为 `d192d4b8787b1be3e759a124245692076e47c1f0`，引擎资源为 `24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564`。同窗子面板在所属窗口实际选择原生玻璃时采用边栏曲线；工作流的运行检查面板也采用这条曲线。普通运行条、应用自绘警告、内层未保存提示及 D 菜单保留原公式。D 的菜单附着于主窗口，独立的系统“回答格式”弹层另行判断。

本机证据目录 `E=/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5`。原始普通 App 图按改前、改后分存于 `E/glass/before`、`E/glass/final-d192d4b8`，材质回退另有中性背景对照 `E/glass/before-neutral/fallback`。按每张图的包内源码、语言和原生窗口边界核对。[普通候选审阅页](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/review/delivery/glass/review.html)

1. **普查与读数。** 1280 × 800 pt 普通窗口、1× 采样，21 个表面或控件位置 × 4 组。每组在同一候选交换窗外红、蓝背景，计算测区内 RGB 单通道绝对差的最大值、以及外侧采样带内 `|ΔR－ΔB|/2` 的平均值。这组固定测区的 84 个改后峰值均 ≤7。随后在节点与运行条重叠处测到超限，见下文。子面板与运行检查曲线在通透度 0、0.55、1 的着色量为 0.85、0.70、0.70，无需再提高下限。其余表面及材质条件的公式、改前后峰值、外带均值和掩区资格均逐行保留。79 行前后语言与测区均一致；四行具名节点发生位置移动；浅色 0.55 的运行检查改前为英文、改后为中文。后两种情况下，各版本内部的红蓝峰值可单独使用，跨版本精确同点只取另有资格的数据。[逐表面读数](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/review/delivery/glass/surface-readings.tsv)
2. **未改元素与回退。** 导航、全局、消息及两处输入框、运行条、结果工具条三段、D 菜单的可比固定点 RGB 差均为 0，自绘警告为 0–1。选中节点 `Select Images` 的原采样点从 (694,336) 移至 (694,552)，未用于同坐标比较；同一批原始窗口图内另一个具名节点 `Resize` 一直可见，其上沿内 (920,230) 在中文深浅、两种通透度、两种背景方向共 8 对的差均为 0。未保存提示的内层仍用原配方，背后的主面板已着色，合成后的固定点差为 2–7，红蓝峰值为 0–1。另以同一选项、同一停放位置验证辅助设置：实色及增强对比度的整窗 1,024,000 像素逐个相同。减少透明度的设置面板 607,200 像素逐个相同；整窗有 608 像素不同，均在背景 Quick 提示文字，595 个差 1、13 个差 2，不能声称该整窗逐像素相同。[固定点](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/review/delivery/glass/fixed-points.tsv) · [回退逐像素对照](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/review/delivery/glass/fallback.tsv)
3. **着色量测试。** 普通候选对应的 `expandedSidebarTintInterpolatesBetweenMeasuredStops`、`childTintRequiresGlassInItsPresentingWindow` 均通过。三组命名 token 覆盖 0、0.55、1，插值点 0.275、0.775 和输入越界时的夹取；窗口的实色、系统回退及自绘警告的角色另有断言。同次组合运行另有一个 HIT 分类反馈测试失败，按 HIT 单独登记。[固定版本测试输出](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/review/material-contract-d192d4b8.log)
4. **普通 App 实图。** 设置、资源库、模型库、功能指南、自绘警告、D 菜单、对话消息、工作流节点，中文浅、深各 8 张改前改后并排图。审阅页另有纯色画布的红蓝差异图；作品及节点标题沿用 QA 项目原文。用户视觉接纳仍待审阅。[中文浅色八组](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/review/delivery/glass/images/glass-zh-light-eight.png) · [中文深色八组](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/review/delivery/glass/images/glass-zh-dark-eight.png) · [红蓝差异图](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/review/delivery/glass/images/heat-light-0.55-after-d192d4b8.png)

| 外观 / 通透度 | 全部测区最大峰值，改前 → 改后 | 改后最大的外带均值 | 改后原图示例 |
|---|---:|---:|---|
| 浅色 / 0.55 | 17 → 7 | 2.190 | [设置](</Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/glass/final-d192d4b8/light-0.55/Visual Studio/settings/D-red-left.png>) |
| 浅色 / 1 | 17 → 7 | 2.198 | [设置](</Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/glass/final-d192d4b8/light-1/Visual Studio/settings/D-red-left.png>) |
| 深色 / 0.55 | 11 → 4 | 1.418 | [设置](</Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/glass/final-d192d4b8/dark-0.55/Visual Studio/settings/D-red-left.png>) |
| 深色 / 1 | 11 → 4 | 1.638 | [设置](</Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/glass/final-d192d4b8/dark-1/Visual Studio/settings/D-red-left.png>) |

**回答格式。** 在 `d192d4b8` 普通 App 的系统弹层里，读回了弹层本身，缺少格式选择器和“应用”按钮。另从实际屏幕截取该进程的弹层内部，画面仅有玻璃背景。生产提交 `13d49e357c6af09dd4f36e0334f4ddf43879f2e0` 将同一编辑器接入工作台现有弹层。英文浅色、中文浅色及中文深色均有完整编辑器实图，三次打开都读回了可操作的格式选择器与尚未启用的“应用”。英文浅色和中文深色分别核对了丢弃草稿、关闭弹层后保存内容未变。另在专属英文项目实际保存 Markdown，再恢复原来的自动格式。其他会话与已存正文的摘要均一致；此次恢复在 QA 文件中写下了明确的 automatic 值，原先是缺省字段。以上皆为普通开发签名包内操作。

[系统弹层实图](</Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/text-evidence/native-appendix/d192d4b8/en-light/Rich Text/system-response-composited.png>) · [修后中文深色实图](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/review/format-13d49e35-zh-dark/format-editor.png) · [保存与草稿证据](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/text-evidence/native-appendix/13d49e35/en-light/format-check1/receipt.json)

### 运行条与节点重叠的复测

最终普通候选为 `9aafa0698444a91107377b2f0dcb144581cecfe5`。在 Workflow Studio 恢复具名八节点、画布缩放、选中节点和滚动位置后，核对节点边界、图内容与 1280 × 800 的窗口。重叠处复现了初版固定测区以外的染色；运行条现在使用按通透度计算的边栏着色曲线。普通包深色通透度 1 下的峰值从 12 降为 4，深色 0.55 从 9 降为 4，浅色 0.55 从 5 降为 2，浅色 1 从 7 降为 2。八个场景各自与历史摆位对齐，重复采样没有同色差异。常规 21 个测区、4 种环境的 84 个最终值均符合峰值上限 8，浅色最高 7、深色最高 4。系统回答格式编辑器的旧弹层空白与新工作台弹层另有单独实图、选择器和草稿读回。

[相同摆位的八场记录](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/glass/aligned-9aafa069/index.json) · [最终逐表面测量和原图](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/review/delivery/glass/review.html)


同一画布的 Resize 节点在深浅、两种通透度及两种背景位置下共八次原点 RGB 差为 0。浅色 0.55 的导航原始差值 39 落在键盘焦点细线，初次采集的焦点分别位于图像和视频。同在图像获得焦点时，原点 (640,12) 在两种背景下均为 [162,173,168]，差 0，测试点以外的 11,099 个导航像素差均 ≤1。未保存提示自身配方维持原值，其下的主面板着色已变化，两层叠加后的固定点最大差 7，超出“不变元素差 ≤1”的读数要求。最终普通包的实色、减少透明度、增强对比度已分别与改前整窗逐像素比对，差均为 0。

[导航两次读数及原图](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/glass/navigation-focus-9aafa069/light-0.55/navigation-focus.json) · [其余元素固定点](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/review/delivery/glass/unchanged-fixed.tsv)

<a id="glass03-acceptance"></a>
### 验收结论 · 2026-12-03 · 设计方，经用户确认

**GLASS-03 以普通候选 `9aafa06` 验收通过**，随本批合入 main。用户决定**保留**子面板与运行检查面板的加重着色。

- **峰值**：常规 21 个测区 × 4 种环境，共 84 个值，都不超过上限 8；浅色最高 7，深色最高 4。
- **运行条与节点重叠处**：改用边栏曲线后，峰值降到 2–4。
- **实色、减少透明度、增强对比度**：最终普通包与改前整窗逐像素相同。
- **未保存提示叠加处的固定点差为 2–7，超过“不变元素 ≤1”的读数要求。设计方接受这项偏差**：
  - 提示自身的配方没有变；
  - 差值来自其下的主面板按本任务着色，是预期结果。
- **回答格式编辑器**：改用工作台弹层，中英、深浅色实图与草稿读回都已取得。
- **玻璃的其余工作**（透出窗外颜色的根本解决、旧光学代码清理）按用户决定放到 1.0 之后。发布前只做 D-UI-CHILD-01 里有正确性收益的两项。
