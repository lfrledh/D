# D-UI-GLASS-04：所有玻璃用同一组数值，设置里用两个滑条调

规格 r1（2026-12-15）。由产品负责人与设计方提供。入库为 `docs/tasks/D-UI-GLASS-04.md`。

## 背景

设计方 12-15 在候选 2026.12.13-1356 上实拍了玻璃与实色的对比（`img/`）：

- **现在各处玻璃的着色不一样。** 用的是同一个“玻璃通透度” s（默认 0.55），但套了两条公式：
  - 普通表面：`(1 − s) × 0.35`，默认 0.1575。包括消息气泡、节点卡片、输入框、顶部胶囊、弹出菜单等。
  - 展开的左右边栏、子窗口、运行计划、运行条：GLASS-02 / 03 的边栏曲线，默认 0.70。
- 画布用照片时，0.1575 的表面会染上照片的颜色，小字和图标读不清（图 1–3）。0.70 的边栏没有这个问题。
- “自动增强可读性”开到最大，画面几乎不变（图 4）。

**用户裁定（2026-12-15）：**
1. 所有控件看起来要一模一样。取消 GLASS-02 / 03 给边栏、子窗口等单独加的曲线，全部用同一个数值。
2. 浓淡与透明度交给用户：设置里放两个滑条，看不清就调；喜欢更通透也可以调。
3. 默认值要保守，容易看清。

## 规格

### 身份与基线

- task_id：D-UI-GLASS-04；spec_revision：r1。
- source_base：你当前工作线最新的提交（审计修复那一轮之后），写进记录。设计方读的是 `60593021`。文件名、行号以设计方读到的为准；如果已经移动，按功能找。

### 1. 一个数值，一种做法

所有原生玻璃表面用**同一个着色值和同一个透明度值**，不再按表面分类。

- 删掉 `WorkbenchPanelTint` 的分类（或者让所有分类返回同一个值），删掉 `sidebarTintOpacity` 和 `WorkbenchDesign.SidebarTint`。调用处的 `tint:` 参数一并去掉：
  - `WorkbenchSidebar.swift` 第 511 行附近：`expanded ? .expandedSidebar : .standard`；
  - `WorkbenchChildPanel.swift` 第 125 行的默认 `.childPanel`；
  - `WorkflowCanvasView.swift` 的 `.runPlan`（约 760 行）和 `.runDock`（约 1435 行）。
- `nativeTintOpacity(strength:)` 改成直接取设置里的“底色浓度”（见第 2 节），不再经过 `(1 − s) × 0.35`。
- 弹出菜单（`WorkbenchPopup.swift` 的 `NSGlassEffectView`，`nativeTint`）用同一个值。
- 透明度用同一种做法加在每一个表面上，弹出菜单也一样（见第 2 节）。
- **例外，不改**：左栏分类的选中透镜（`WorkbenchSidebar.swift` 约 608 行，`.glassEffect(.regular)`）。它是选中状态的标记，不是表面。在记录里写明。
- **不变**：
  - 实色材质；
  - 系统“减少透明度”“增强对比度”和 D 的轻量模式打开时的现有回退；
  - 没有 `appearance.local` 的旧配置的解析方式（DIAG-02 B 部分）；
  - 形状、尺寸、布局、描边。

### 2. 两个滑条

放在“设置 › 画布与面板”，替换现在的“玻璃通透度”滑条和“恢复默认通透度”按钮。

| 滑条 | 存储 | 作用 | 范围 | 默认 |
|---|---|---|---|---|
| 底色浓度 | `local.tint` | 原生玻璃的着色不透明度：`.regular.tint(palette.canvasColor.opacity(tint))`。越浓，透进来的背景颜色越少 | 0–100%，直接等于着色不透明度 | 70% |
| 透明度 | `local.transparency` | 玻璃下面垫一层面板色，不透明度 = 1 − 透明度。越低，背景的图案越少透进来 | 0–100% | 100%，按第 3 节实测后可以下调 |

**透明度的做法**
- 垫层用实色材质的面板色，所以透明度 0% 时，背景完全透不进来，效果接近实色。
- 首选把垫层放在玻璃**下面**（玻璃取样时取到垫层），这样玻璃的边缘高光还在。
- 如果 SwiftUI 的玻璃取不到垫层，改放在玻璃和内容之间，在记录里写明，并附透明度 0% 时的截图。
- `NSGlassEffectView` 用同样的思路。做不到就写原因。

**存储**
- `WorkbenchLocalAppearance` 新增两个可选字段 `tint`、`transparency`。为空时用默认值；默认值只在 `WorkbenchDesignTokens.swift` 写一处。
- 旧的 `strength` 保留解码，不再参与绘制。
- 读取时不改写存储：用户不动设置，退出后偏好的 JSON 字节不变。
- `isValid` 接受两个新字段，范围 0–1。

**界面**（从上到下）
1. 画布：纯色 / 本地图像，选择背景图片…，恢复纯色（不变）
2. 面板材质：玻璃 / 实色（不变）
3. 底色浓度：滑条，标签带百分比，写法同“效果”里的滑条（`WorkbenchDisplayFormat.labelValue`）
4. 透明度：同上
5. 说明（小字）
6. 恢复默认：两个滑条都回到默认
7. 现有的外观预览

- 两个滑条在面板材质为“实色”，或者原生玻璃没有启用时（系统减少透明度、增强对比度、轻量模式），都不可用。沿用现有 `supportsReadability` 的判断，把名字改成与玻璃有关的。
- 拖动时外观预览和主窗口实时跟着变；松手才写入，与现有滑条一致。

**删除“自动增强可读性”**
- 从设置里删掉“自动增强可读性”开关、它下面的说明、“增强程度”滑条。
- 绘制时按关闭处理。已存的 `readability` 照常解码，不改写。
- 可读性登记表等代码在 1.0 之后清理，本批只保证它不再起作用。

### 3. 默认值：实测后确定

设计方从截图估算：在照片背景上，次要文字色对着色 0.70 的边栏，对比度约 6.9（深色）和 5.0–5.7（浅色）；对 0.1575 的气泡只有约 3.0（深色）。所以底色浓度默认 70%，透明度先定 100%，再按下面的方法实测。

**背景**（在隔离的测试外观配置里设置，结束后恢复）
- B1：默认纯色画布；
- B2：DIAG-01 的条纹测试图（黑白条纹加绿圆）；
- B3：一张颜色丰富的照片，比如 D 自己生成的一张图。

**位置**：在每个位置旁边、同一表面里，取一块没有文字的区域，计算像素颜色与调色板 `secondary` 色的 WCAG 对比度，记最差的 10% 分位。
- 消息气泡里的小字说明（如“思考达到上限…”）；
- 消息下方的操作按钮行；
- 节点卡片的标题区；
- 运行条的“选择运行目标”；
- 左栏底部的说明小字；
- 设置子窗口里的说明小字。

**判定**：深色、浅色 × B1–B3，每个位置都不低于 4.5。
- 不满足时，透明度默认依次降到 90%、80%、70%、60%，取第一档全部满足的。
- 60% 仍不满足：停下，交读数表，等设计方决定。不要自行提高底色浓度的默认值。

### 4. 文字（中英文都进语言包，不写死）

| 位置 | 中文 | English |
|---|---|---|
| 滑条 1 | 底色浓度 | Base Tint |
| 滑条 2 | 透明度 | Transparency |
| 说明 | 所有面板和控件使用同一组数值。看不清文字时，调高底色浓度或调低透明度。 | All panels and controls use the same values. If text is hard to read, raise Base Tint or lower Transparency. |
| 按钮 | 恢复默认 | Restore Defaults |
| 悬停说明·底色浓度 | 调整玻璃里 D 底色的浓度。越浓，背景的颜色越少透进来。 | Sets how strongly D’s base color fills the glass. Higher values let less background color through. |
| 悬停说明·透明度 | 调整玻璃能透出多少背景。越低，背景图案越不容易干扰文字。 | Sets how much of the background shows through the glass. Lower values keep busy backgrounds from interfering with text. |
| 不可用时（两个滑条共用） | 选择“玻璃”材质后可调整。 | Available when the “Glass” material is selected. |

- “透明度”可以沿用 `SETTINGS-TRANSPARENCY` 这个 key，把它的值从“玻璃通透度”改掉；“底色浓度”新增 key。
- 不再引用的 key（`glassTint`、`glassClarityTint`、`resetGlassTint`、`SETTINGS-READABILITY`、`SETTINGS-AMOUNT`、`copy.readabilityHelp` 等）：仓库有未使用 key 检查就删掉，没有就留着，在记录里列出。
- 悬停说明的 `conditions` 字段：用表里“不可用时”那一行，不要写“目标、输入和授权仍有效…”这类套话。

### 允许路径

- `Packages/UI/Sources/UI/Views/Quick/WorkbenchAppearance.swift`、`WorkbenchDesignTokens.swift`、`WorkbenchLocalBackground.swift`（只改 `WorkbenchLocalAppearance`）、`WorkbenchPopup.swift`、`WorkbenchSidebar.swift`；
- `Packages/UI/Sources/UI/Views/WorkbenchChildPanel.swift`、`Views/Workflow/WorkflowCanvasView.swift`（只去掉 `tint:` 参数）；
- `Packages/UI/Sources/UI/Views/Chat/ChatDisplayPreferencesPanel.swift`；
- 两个语言包；
- 对应测试；
- `docs/FAILURE_AND_PERMISSION_AUDIT.zh-CN.md` 里与玻璃着色有关的行；
- 本任务文件。

## 验收

1. **一个来源**：
   - 单元测试：同一组设置下，所有表面和弹出菜单拿到的着色值、垫层不透明度都相同；
   - 两个默认值来自同一处 token；
   - 旧配置冷启动后不改设置直接退出，JSON 字节不变。
2. **看起来一样**：B1 纯色画布、默认值、深浅色。取以下表面内部、远离窗口边缘、没有文字的一点读 RGB，彼此相差不超过 3，列表：左右边栏、消息气泡、节点卡片、输入框、顶部两个胶囊、设置子窗口、运行条、一个弹出菜单（落在窗口中部的部分）。
3. **对比度**：第 3 节的读数表，以及最后定下的默认值。
4. **窗外染色**：用 GLASS-02 的红蓝方法，默认值下量左右边栏和设置子窗口，峰值不超过 8。
5. **滑条**：
   - 拖动时实时预览，松手写入；
   - 恢复默认有效；
   - 实色和系统减少透明度下不可用；
   - 退出重开后保持。
   每条用 XCUITest 或组件测试。
6. **测试**：现有外观测试全部通过。原来测边栏曲线、`0.1575` 的测试，改成测新规则。
7. **回复里直接插图**，供用户目视。每张都在标题里写明外观、背景、数值：
   - B3 照片背景 × 深色、浅色，各三张整窗（对话页）：
     - 默认值；
     - 最通透：底色浓度 0%、透明度 100%；
     - 最实：透明度 0%；
   - 节点工作流 × 深色：默认值一张；
   - B1 纯色 × 深色、浅色：默认值各一张；
   - 默认值下，`img/T9-2` 同一位置的放大图（气泡小字和按钮行），与 `img/T9-2` 左右并排；
   - 设置里两个滑条的截图，中英文各一张。

## 预算

一次交付。截图、红蓝采集和对比度读数需要独占桌面，按现有 GUI 排队规则执行。

## 记录

（基线、做法（垫层放在哪一层）、读数表、默认值、截图、删掉的 key 写在这里。）
