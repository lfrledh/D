# D-UI-CHILD-01：子面板统一外观来源；准备按钮形状来源；停掉无用的背景模糊

规格 r1（2026-12-03）。由产品负责人与设计方提供。稳定规则见[协作规程](../MULTI_AGENT_WORKFLOW.zh-CN.md)。

## 背景

玻璃清理审计（固定于 `b994d56`，补查到 `e498fa5` 结论不变）把清理工作分成两类：
- **发布前做**：有正确性收益、成本小的；
- **1.0 之后做**：只删死代码、不改变当前行为的。

用户已确认按这个分法排期。本任务只做发布前的三项：
1. **C1**：子面板有两套外观来源（正确性问题）。
2. 节点“准备”按钮的胶囊形状有两个来源。这是 HIT-01 R2 的遗留，当时该文件不在允许路径内。
3. 原生玻璃模式下，仍在准备一张没有任何消费者的背景模糊图（无用功和内存）。

**不做**（1.0 之后）：
- 删除 `WorkbenchContinuousGlass` 和 CG 折射；
- 撤除 `WorkbenchCategoryRefraction`；
- 拆分 `BackgroundNSView`；
- 把增强可读性从旧玻璃宿主里剥离；
- 删除旧 Chat 菜单 coordinator。

## 1 · C1：一个子面板，一个外观来源

### 现状（`8dfb4aa`）

**声明式入口**：设置、资源库等用 `.workbenchSheet` 打开，入口在 `DualWorkbenchView`。
- 这个 modifier 加在主画布的 preferences 和配色之外，所以它所在位置的环境里不一定有正确的外观状态。
- marker 找到真实窗口画布后，只回填 `workbenchBackground`（`WorkbenchChildPanel.swift:636–642`），没有回填外观状态和 preferences。
- 外壳 `WorkbenchChildSurface` 的材质、配色、强度读的是环境里的 preferences（`WorkbenchAppearance.swift:335–338`）。
- 子面板的着色却另走一条路：经 `background?.presentationState` 读真实窗口的状态（`WorkbenchAppearance.swift:389`）。
- 结果：外壳可能用默认的玻璃和默认配色，着色却按用户真实设置算。

**命令式入口**：`Handle`（`WorkbenchChildPanel.swift:398–406`）用完整的 `WorkbenchVisualContext`（state、language、background）包住外壳，是对的。

### 规则

**R1.1 · 一个构造。**
- 声明式 marker 和命令式 Handle 用同一个函数构造视觉上下文：外观状态、preferences、配色方案、语言、背景 owner。
- 这些值都从面板实际所属的窗口取，不从 modifier 所在位置的环境取，也不从 key window 取。
- 上下文包住整个外壳和内容。

**R1.2 · 去掉补丁分支。** 统一以后，`WorkbenchAppearance.swift:389` 的“只有子面板着色再去查一次 owner”的分支删除。着色与外壳读同一个来源。

**R1.3 · 着色数值不变。** 本任务只统一来源，不改 GLASS-02 和 GLASS-03 的着色曲线与角色。用户已在 r5 验收时决定保留 GLASS-03 的着色。

**R1.4 · 跟随与隔离。**
- **跟随**：面板开着时修改外观，外壳、正文、弹出菜单一起更新。编辑器对象、输入组合状态、撤销栈、滚动位置都保持不变。
- **隔离**：两个窗口用不同外观时，各自的子面板只跟各自的窗口。关闭或切换一个窗口，不会把 owner、缓存或主题带进另一个窗口。

**R1.5 · 不改别的。** 以下都不改：
- `WorkbenchChildOverlay`、宿主、关闭闸门、焦点处理；
- 面板尺寸、标题栏、动作区布局。

### 验收

这几条照搬审计第十节，用真实入口测，不在测试宿主里手工补全环境。

1. **反例**：在 `DualWorkbenchView` 的真实入口打开以下面板：
   - 外层：设置、资源库；
   - 内层：使用帮助；
   - 命令式 viewer；
   - 节点里嵌套的子面板。

   外观选非默认的“实色”，加一套明显的自定义配色。断言每个面板外壳最终的材质、底色、着色都与窗口设置一致。改前应能看到至少一个失败。
2. **跟随**：面板开着时切换“实色 ↔ 玻璃”和配色，外壳、正文、弹出菜单一起变化。编辑器的对象身份、撤销栈、滚动位置不变。
3. **隔离**：两个窗口分别用实色和玻璃，各开一个设置面板，互不影响。关掉其中一个窗口，另一个不变。
4. **回复里直接插图**：上面第 1 条的五个面板，实色加自定义配色下，改前、改后对照（中文浅色一组、深色一组）。

## 2 · 节点“准备”按钮：形状只有一个来源

### 现状

`UI/State/WorkflowModelPreparationState.swift:206–207` 分两处各自写了形状：
- `.background(…, in: Capsule())`；
- `.buttonStyle(WorkbenchChromeButtonStyle())`，它的高亮和点击区域另取形状。

两个形状目前碰巧相同，但不满足 HIT-01 R2 第 4 条“只有一个来源”。

### 规则

按 HIT-01 R2 的做法，把画底板的那个形状值传给按钮样式。同一个值用来画底板、画高亮、设 `contentShape`。形状仍是胶囊，尺寸不变。

### 验收

- 形状单元测试：底板、高亮、`contentShape` 来自同一个值。
- 把这个按钮补进 HIT-01 的像素核对：静止、悬停、按下三帧，高亮边界与底板边界一致（±1 pt）。

## 3 · 停掉无用的背景模糊

### 现状

调用链如下：
1. `WorkbenchCanvasModifier.preparesBlur`（`WorkbenchLocalBackground.swift:674–676`）；
2. `owner.load(…, blur: preparesBlur)`（700）；
3. 解码；
4. `WorkbenchLocalRenderer.blur`（139–150）：创建软件 Core Image 上下文，做半径 0.65 的高斯模糊；
5. 结果存进 owner 和共享缓存（385–388）。

`preparesBlur` 的条件，与 `WorkbenchAppearance.swift:146` 的 `nativeGlass` 完全相同。也就是说，只在原生玻璃开启时才准备模糊图。但原生玻璃路径不读这张图：
- 画布读原图；
- 原生可读性层提前返回；
- 实色层不启用 `drawsGlass`。

这是首次载图、换图和模式切换时的冗余工作。一张 2048×2048 的图片约多占 16 MiB。它不是每帧都做，所以本项不承诺提高帧率。

### 规则

**R3.1 · 不再准备模糊图。**
- `load` 不再产生 `blurred`。
- 加载与缓存的键里去掉 blur 模式。这样同一张图片在实色与玻璃之间切换时，不会只因为这个模式而重新解码。

**R3.2 · 先证明没有读者。**
- 改之前，在当前 HEAD 上重新检索 `blurred`、`glassImage(canvas:)`、`opaqueGlass` 的全部读取处。
- 列出每一处在三种模式下是否会执行：原生玻璃、实色、减少透明度。
- 如果发现有活的读者，停下来写进记录，本项不做。

**R3.3 · 只停生成，不删旧引擎。**
- `glassImage(canvas:)` 等旧光学代码留到 1.0 之后统一删。
- 本项不删任何类型。允许保留一个永远为空的属性。

### 验收

- 原生玻璃加自定义背景：
  - `blurred` 为空；
  - `glassPreparationCount` 为 0；
  - `retainedBytes` 比改前少一张模糊图的大小（记录改前、改后的数值）。
- 实色 ↔ 玻璃切换 3 次：载图次数不增加。
- 视觉不变：以下三种模式下，画布与三个面板（边栏、子面板、弹出菜单）的截图，改前改后逐像素差为 0：
  - 原生玻璃加自定义背景；
  - 实色加自定义背景；
  - 减少透明度。

  若有差异，列出位置和原因。

## 规格

- task_id：D-UI-CHILD-01；spec_revision：r1。
- source_base：`8dfb4aa4e947bc3d3b4bba1c943f504096478f46`。
- 允许路径：
  - `Packages/UI/Sources/UI/Views/WorkbenchChildPanel.swift`
  - `UI/Views/Quick/WorkbenchAppearance.swift`
  - `UI/Views/Quick/WorkbenchLocalBackground.swift`
  - `UI/State/WorkflowModelPreparationState.swift`
  - `UI/Views/Quick/DualWorkbenchView.swift`（仅限入口接线）
  - 对应测试
  - 本任务文件
- **不改**：
  - 任何尺寸、圆角、颜色 token；
  - GLASS-02 和 GLASS-03 的着色数值；
  - 原生玻璃的使用方式。

## 工作包

| WP | 内容 | 停点 |
|---|---|---|
| WP0 | 写出 C1 反例测试，确认改前失败；按 R3.2 列出读者 | |
| WP1 | C1 | |
| WP2 | 准备按钮形状 | |
| WP3 | 停掉模糊 | |
| WP4 | 验收；回复里插图 | 停点 B |

## 记录

### WP0–WP2 · 窗口归属与按钮形状

修前组件反例在外层声明式面板读到错误的首次外观，也没有跟随所属窗口切换材质。声明式与命令式入口现共用所属窗口画布的视觉上下文；准备按钮的底板与按钮样式共用一个胶囊形状。外观桥的七项组件测试通过，包括双窗隔离、编辑器与组字状态。该轮其他组件的失败单独归入 D-FIX-01。

证据根为 `D-Development/AgentTrials/D-REL-01/run-20261203-r6`。修前断言见 `tests/child-red.log`，修后见 `tests/fixes-second.log` 的 WorkbenchVisualBridgeTests。三种模式的全部模糊图读取路径见 `child-audit/wp0-findings.md`；生产路径只显示原图、实色或系统玻璃。普通 App 实图、按钮边缘以及载图前后内存另验。

### 本轮实现与实测

C1 与 C2 的生产提交为 `0393e8b48f7f48bae20c4d2e8c39f4d1c402f304`。声明式面板与命令式查看器均从实际父窗口画布取得视觉上下文；准备按钮将底板、命中与按下反馈用到的形状交给同一处构造。修前真实视图入口有两条失败断言。修后首次呈现、两窗口归属及编辑器保留等七项组件检查通过。普通窗口五种面板的双语或深浅截图、按钮三帧与真实操作另行取证。

C3 开工前的读者盘点在本轮外盘 `child-audit/wp0-findings.md`。真实画布取原壁纸，原生面板与菜单由系统材质渲染，合成光学夹具单列。生产载图只保留原图，切换材质继续复用同一文件的解码结果，光学渲染函数仍供既有专用测试使用。

| 同一张 257 × 193 壁纸 | 修前 | 修后 |
|---|---:|---:|
| 原图位图 | 198,404 B | 198,404 B |
| 首次玻璃载入后的模糊位图 | 209,984 B | 0 B |
| 该组件首次保留的位图 | 408,388 B | 198,404 B |
| 初次载入、再切三次材质的累计解码次数 | 1、2、3、4 | 1、1、1、1 |

修前数据通过固定旧码的解码器、缓存和实际持有者实测，修后通过原生视图宿主组件实测。这组数字度量该壁纸的位图字节。系统整体内存与真实窗口的像素对照仍需独立测量。修前后数据、旧码摘要和测试结果在 `AgentTrials/D-REL-01/run-20261203-r6/child-audit/paired-component-readback.json`。首次普通 App 取图在双路输入门禁停止，未打开测试项目，已核对外观偏好恢复。

最终源码 `7935265ffaf21fca0b9cfe6596fabac8083c829c` 包含上述三项修补。四种 Quick 页面另在真实视图组件上读回，音视频用专属样本，详见 `tests/c3-real-quick-media.log`。普通窗口的五面板改前改后实图、准备按钮三帧、实色／玻璃／减少透明度下的整窗对照均待取得。真实按键再次带有左 ⌘，逐项结果归 R002、R003、R017 和发行走查表。后续按同一专属项目、深浅自定义配色和同一视口复验。
