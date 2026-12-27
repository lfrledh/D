# D-UI-HIT-01：顶栏控件整块可用；高亮、按下与点击区域和看到的形状一致

规格 r1（2026-12-03）。由产品负责人与设计方提供。稳定规则见[协作规程](../../MULTI_AGENT_WORKFLOW.zh-CN.md)。

## 背景

用户试用 MENU-01 WP9 / GLASS-02 候选（`3ec0e75`）时发现两类问题：

1. **顶栏控件只有下半截能用。** 快速生成的类型切换（文字 / 图像 / 视频 / 音频，`DualWorkbenchView` 里导航胶囊中的 `WorkbenchCategoryPicker`）位于窗口最顶端。在它的上半部分点击或拖动滑块，窗口被拖走，切换不生效；只有下半部分能用。

   窗口拖动现在由 `WorkbenchWindowTitlebar.drag(with:)` 和 `WorkbenchWindowDragRegion` 负责，类型切换的拖动由 `WorkbenchCategoryDragView`（`mouseDownCanMoveWindow == false`）接收。上半部分仍被系统标题栏一带接走，可能的原因是：
   - 透明标题栏的系统视图在内容之上，先收到事件；
   - 或者，宿主视图在这一带报告可以移动窗口。

   请先查实再改。
2. **高亮形状与控件形状不一致。** 快速生成左边栏的“选择模型”块是连续曲率圆角矩形（`WorkbenchModelBlockLabel`，`Radius.block`），悬停高亮却是胶囊。原因是 `WorkbenchChromeButtonStyle` 把高亮和点击区域都固定成 `Capsule()`，没有用控件自己的形状。这个样式有 40 处调用。代码里另有：
   - 12 处 `WorkbenchButtonFeedback`；
   - 59 处 `contentShape`，其中 36 处是 `Rectangle()`；
   - 若干没有写 `.continuous` 的 `RoundedRectangle`。

   同类问题可能不止这一处。

另外，WP9 记录了一项：在缩放菜单里用 Escape 关闭后，焦点没有回到打开菜单前的搜索框。一并处理。

## 规则

### R1 · 顶栏

- **控件整块可用。** 顶栏里每个控件看得到的轮廓之内，任何一点都由控件响应：单击、按住拖动（类型切换的滑块）、右键（有菜单的）。从控件轮廓内按下，不会开始拖动窗口。顶栏控件包括：
  - 系统红绿灯；
  - 导航胶囊：模式分段，以及快速生成的类型切换、对话标题胶囊、工作流名称；
  - 全局胶囊；
  - 两侧边栏开关；
  - 运行中出现在顶栏的其他控件。
- **空白处可拖动窗口。** 顶栏这一带里控件以外的空白处都可以拖动窗口。双击空白处按系统设置执行（缩放或最小化），与现有 `WorkbenchWindowTitlebar.drag(with:)` 相同。
- 全屏时没有窗口拖动，其他不变。
- 继续遵守 `WorkbenchWindowTitlebar` 现有的约束：用系统真实的红绿灯，不画假按钮，不替换窗口或代理。
- 用**一个机制**解决所有顶栏控件，不逐个控件打补丁。

### R2 · 形状一致

对每个可交互的元素：

1. **悬停高亮、按下高亮、键盘焦点环、点击区域，都用同一个形状、同一个矩形**：就是元素静止时看得到的底板或轮廓，圆角半径相同，圆角都是连续曲率（`.continuous`）。
2. 静止时没有底板的元素（只有图标或文字），按 GLASS-01 的形状分类给它一个形状，高亮就显示这个形状，点击区域与它相同：
   - 单个图标按钮：圆；
   - 横向细长的按钮：胶囊；
   - 列表行、卡片、块：连续曲率圆角矩形，半径取所在层级的 token。
3. **点击区域不小于、也不大于看到的轮廓。** 圆角矩形四角切掉的部分不响应。
4. **只有一个来源。** 样式接收画底板用的那个形状，用它同时画底板、画高亮、设 `contentShape`。去掉 `WorkbenchChromeButtonStyle` 默认的 `Capsule()` 这类可能与底板不一致的默认值。建议用一个形状枚举（圆 / 胶囊 / 圆角矩形加半径 token），由它产出这三样。
5. **悬停一定看得见。** 玻璃与实色材质、深色与浅色下，每个可交互元素悬停时都有可见变化。GLASS-02 记录里，分类标签在原生玻璃下的悬停墨色读到 0 个像素变化，请核实并修正。

### R3 · 菜单关闭后的焦点

用 Escape 或点选关闭 D 的弹出菜单后，键盘焦点回到打开菜单前的位置；打开菜单前没有焦点的，不新造焦点。

## 规格

- task_id：D-UI-HIT-01；spec_revision：r1。
- source_base：本批第 1 段合入 main 之后的 SHA。
- **不改**任何尺寸、圆角 token、颜色和布局。只改：
  - 高亮、点击区域与它们的来源；
  - 顶栏事件的归属；
  - 菜单关闭后的焦点。
- 允许路径：
  - `Packages/UI/Sources/UI/Views/**` 中样式、按钮、顶栏与菜单相关的文件，及对应测试；
  - `DUITests/`；
  - 本任务文件。

  `DWorkbench/**` 不动。

## 工作包

| WP | 内容 | 停点 |
|---|---|---|
| WP0 | 查清顶栏的原因：在顶栏每个控件上取网格点（每个控件至少 5 行 × 5 列，离轮廓 1 pt 以内），记录每一点由哪个视图收到 mouseDown、是否开始窗口拖动。写出原因和打算用的那一个机制。另外列出 R2 的普查表（见下） | 先把原因、方案和普查表写进记录，再动手。方案若要动 `WorkbenchWindowTitlebar` 现有约束之外的东西，停下来提出 |
| WP1 | 顶栏按 R1 修正 | |
| WP2 | 形状按 R2 修正，按普查表逐项处理 | |
| WP3 | 菜单焦点按 R3 修正 | |
| WP4 | 验收 | 停点 B |

**R2 普查表**：每一类可交互元素占一行。列为：

- 位置（文件:行）、元素；
- 看到的形状（矩形尺寸、圆角半径、是否连续曲率）；
- 现在的高亮形状、现在的点击区域；
- 改后的三者。

至少覆盖：
- `WorkbenchChromeButtonStyle`、`WorkbenchButtonFeedback`、`WorkbenchIconButtonStyle`、`WorkbenchRowButtonStyle`、`WorkbenchItemFeedback` 的全部调用；
- 全部 `contentShape`、`onHover`；
- 分段控件与标签页、菜单行、资源库与模型库的列表行、对话消息下的动作按钮、节点卡片与端口、侧栏开关、作品工具条。

## 验收

1. **顶栏网格测试**（XCUITest 或系统事件，中英文、宽窗口与窄窗口（≤ 1180 pt）、快速生成 / 对话 / 节点工作流）：
   - 每个顶栏控件轮廓内的网格点单击都生效，窗口位置不变；
   - 类型切换的滑块从上、中、下三行各按住横拖 40 pt，类型随之改变，窗口不动；
   - 顶栏空白处至少 6 个点按住拖动 40 pt，窗口移动 40 pt；双击空白处按系统设置执行，读回后恢复。
2. **形状单元测试**：每个样式的底板形状、高亮形状、`contentShape` 来自同一个值（类型与半径都相等）。
3. **像素核对**：每种样式至少一个实例，另加“选择模型”块、四个顶栏控件、一个菜单行、一个边栏标签、一个列表行、一个节点。各取静止、悬停、按下三帧，算出高亮变化区域的边界。它与底板边界的偏差不超过 1 pt；圆角处取样，形状一致。
4. **点击区域**：在上述实例上，轮廓内贴近四角的点有效，圆角切掉的外侧点无效。
5. **焦点**：缩放菜单从搜索框打开，Escape 关闭后焦点回到搜索框（XCUITest，补齐 WP9 失败的那条断言）。
6. **回复里直接插图**：
   - “选择模型”块改前与改后的悬停对照；
   - 另选 6 个改动最明显的元素做同样的对照；
   - 顶栏网格的命中图（绿点有效、红点无效，叠在截图上）。

   中文浅色、深色各一组。

## 记录

（原因、普查表、实测与截图写在这里。）

本批接纳前轮交付后，main 读回为 `3ec0e75c76019f5c0e24b59efb54c6f4ceb527cd`。该提交为本任务 source_base。

### WP0 · 顶栏事件与形状普查（2026-12-03）

普通 `cddaaf77` 的专属窗口在顶栏空处向左拖 40 pt 后精确移动 40 pt，再拖回原位。系统设置“窗口标题栏连按操作”实读“缩放”。双击时系统原生标题栏重新把同一事件交给 D 的拖动区域，再次进入 `drag(with:)`，一直到栈溢出。正常候选的崩溃回执与随后独立通过的 XCUITest 分开保存。

同源诊断 `7970dbe6`，中英、1280/1100 pt、快速生成/对话/节点共 12 个场景。对 184 个控件实例做了 4600 次窗口/内容根视图命中查询，保留每个坐标与视图链。这是几何命中，实际鼠标另测。选中图像的滑块分别从本窗高度 13.68 / 26 / 38.32 pt 处横拖 40 pt，三个按下位置的两级命中均为 `WorkbenchCategoryDragView`。前两次窗口横移 40 pt、类别仍为图像；第三次窗口不动并切至另一个模型类别。上半截控件有内容命中，系统的标题栏拖动决策优先于控件拖动。只改滑块内部命中形状不足以纠正此例。

修补位置为已有窗口外观所有者：在当前工作台窗口将系统隐式移动和 D 显式空白拖动区分开，展开/全屏/弹层和真实红绿灯继续由原所有者处理。连按空白使用系统已配置的动作，避免重发同一事件。宿主、代理和布局都由现有工程保留。

原始可复核位置为本机 `D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5` 下的 `preflight/titlebar-crash.json`、`wp0-grid/window-hit-routes.tsv`、`wp0-grid/before/`、`review/drag-before.json`、`wp0-grid/shape-source-census.md`。

#### R2 控件普查

##### Geometry and rendering contracts

| Source | Current dimensions and ownership | Proposal for R2 |
|---|---|---|
| `Quick/WorkbenchDesignTokens.swift:14,26,42,61,91,128,144,189,203,224,234,249,262,273,298,317`; `Quick/WorkbenchAppearance.swift:152,433` | Radius sheet/window 26, panel 18, block 10, composer 24, sheet block 14, sheet row 8, media 12, player 26, generic action 8. Bar 36, control 28, tab 24, composer action 32, chat tools 30 / leaves 24, row minimum 40, sheet row 44, menu row minimum 30, model block 52, workflow dock 44 / actions 32. Sidebar nominal 288 or 256 at <1180, toggle 28 expanded / 36 collapsed. | Share a shape value and its fitted bounds at each action. Preserve every current dimension, radius token, padding and existing color value. Add an explicit continuous style where appropriate. |
| `Quick/WorkbenchAppearance.swift:409–422,738–749`; `Quick/WorkbenchDesignTokens.swift:317–320,356–363` | Theme disables system focus effects. Chrome always sends Capsule to feedback. `shapeIsCircle` only picks .16 vs .10 hover ink. Feedback fills the shape for press (.22), hover or focus and supplies only `.interaction`. Motion may shrink the visual stack to .96 while pressed. | Give style the label's actual geometry, forbid implicit Capsule fallback, and derive the resting plate, full-size hover/pressed fill and focus outline, pointer inclusion and press/release from it. Keep any layout-safe press animation on the glyph/content inside the plate so plate and hit extents stay fixed. Test real hover at points cut off by rounded corners. |
| `Quick/WorkbenchAppearance.swift:300–367`; `Quick/WorkbenchContinuousGlass.swift:10,243–264`; `Quick/WorkbenchLocalBackground.swift:108,223,425,475,596,624` | `WorkbenchPanelModifier` uses shape for native `glassEffect` or fallback contour, clip, fill and stroke. `WorkbenchGlassField`, `WorkbenchGlassDrawing`, `WorkbenchLocalRenderer` and `WorkbenchBackgroundNSView` draw material. Glass/background hosts return nil from hit tests or have hit testing disabled. | Keep decorative material outside event ownership. Place bounded feedback on visible foreground above the material in both rendering branches. System shadows and optical spill are outside the plate. |
| `Quick/WorkbenchAppearance.swift:440–468,649–659,757–774` | Shared Glass/Primary button body already uses one continuous action/sheet shape and passes it to feedback. Width is label width plus 12 each side (zero for compact outside sheets), height at least 32 by default or action-height env override, 28 for compact/sheets. SwiftUI `WorkbenchGlassMenuStyle` draws implicit RR8 around borderless menu, H≥32, horizontal inset 12. An input surface is implicit RR8 and keeps the real text field. | Ordinary styled buttons keep RR8 / sheet RR14 at the actual padded body rect, including container-applied defaults. SwiftUI menu trigger use its RR8 and native accessibility. Leave the native text editor's own cursor, text-selection, scrolling and editing rectangles intact. |
| `Quick/WorkbenchSettingsView.swift:154–178,228–237` | Settings navigation and Done style fills continuous RR(`Radius.sheetRow` = 8) and supplies that shape to feedback. H≥32, W from rail width 196 less two 6-point rail insets, horizontal label padding 10. | RR8 for both at that exact label rect. Make focus outline use the same contour. |
| `Chat/ChatMarkdownView.swift:6,36–70,128–195`; `Chat/ChatMessageView.swift:175`; `Chat/ChatBubbleLayout.swift:70`; `Chat/ChatQuoteSelectionView.swift:118` | MarkdownKit renderable document and cache, fallback native text view, quote selection and message layout are separate from message actions. Chat config supplies block/table radius 10 in current source. Selection, links, text cursor and layout spans have their own geometry. | Keep text renderer and native selection ownership. Apply control shapes at actual copy, context, menu, playback and reply action bounds. |
| `Workflow/WorkflowGraphSurface.swift:990–1105,1177,1480–1528,2150–2153`; `Workflow/WorkflowConnectionDrawing.swift:7,27–31,103–119`; `Workflow/WorkflowCanvasViewportInteraction.swift:263,362,411,581` | SwiftUI node plates and canvas grid, native drawing views for wires (hit-test nil), a separate wire receiver, and a non-hit AppKit probe with a local event monitor. Node cards have an 11s transparent horizontal margin for their ports. | Check geometry at the layer that owns the event. Apply node shape to plate bounds only. Keep grid, wire rendering and window/pass-through views separate from action hit testing. |

##### Chrome and per-surface button families

In the Chrome rows below, current hover, press and interaction are Capsule through `Quick/WorkbenchDesignTokens.swift:356–363`, unless a separate edge or label region is noted. The proposal column gives resting (or intended feedback silhouette for a flat label), hover, press, focus and click geometry at the existing control bounds.

| Element and source calls | Resting shape and size | Current feedback / hit details | Proposed shared shape |
|---|---|---|---|
| Quick choose model `Quick/QuickGenerationView.swift:202–205`, Chat choose model `Chat/ChatWorkbenchView.swift:962–964`, current model menu `Quick/WorkbenchModelCard.swift:47–61,148–165` | Panel-width label × 52, implicit RR10; circle 32 is a leading decoration. Shared model card is also used by Workflow inspector and run plan. | Capsule replaces outer model block's corners for feedback and hit. | RR10, same full label rect in Quick, Chat, Workflow. |
| Top mode Quick/Workflow `Quick/DualWorkbenchView.swift:523–535` | Two 28×28 leaves with selected Circle on Capsule 309×36 parent (`Quick/WorkbenchDesignTokens.swift:342–351`). | Capsule has the same outline in a square, but is a different value from rest Circle. | Circle 28 per leaf, enclosing Capsule only for container paint. |
| Inline sidebar text/icon tabs `Quick/WorkbenchSidebar.swift:148–171` | W×≥34 label, 36-high group, 2-high selected underline, optional shared plate. | Inner Capsule, no per-item resting fill. | Capsule for wide slots, Circle if a slot is square and icon-only. Keep underline as a selection indicator independent of the control plate. |
| Regular/compact sidebar tabs `Quick/WorkbenchSidebar.swift:184–238,246–294` | Track H28; leaves H24, width by label plus insets/equal allocation or 24 for compactNarrow inactive icon. Regular selection Capsule. Compact Canvas draws Capsule badge using a separately calculated `badge` rect, while buttons report anchors. | Capsule and duplicate hit declaration at :205. Compact selected art can drift from actual anchored slot because width and X are separately calculated. | Capsule for elongated slots and Circle for 24×24 icon slot, using the existing button rect as common bounds. Use the settled corresponding slot for compact badge feedback and include intermediate animation frames in the source-to-native check. |
| Quick result history, Run / Stop / Retry `Quick/QuickGenerationView.swift:279–282,434–445` | Text+icon capsules H32. Run also declares an inner Capsule hit. | Same outline duplicated; common feedback can scale on press. | Capsule H32 on each label, one declaration. |
| Quick result tile and candidate buttons `Quick/QuickGenerationView.swift:467–488,884–898`; `Quick/QuickResultThumbnail.swift:7`; `Quick/QuickAudioViews.swift:395–427` | Image/video result tiles use RR10, 2-column width; candidate audio is row-width RR10 with dynamic H; fallback asset name is one line, no plate. | Capsule over tiles/candidates, plus local RR10 on audio row. Check exact extents where selectionRing or thumbnail clip is inside label. | RR10 for tile and audio row, Capsule for name-only single-line fallback in its own label bounds. |
| Quick count minus/plus `Quick/QuickGenerationView.swift:1109–1114`; material add/remove `Quick/QuickMaterialComposer.swift:152–157,467–471`; audio play/pause `Quick/QuickAudioViews.swift:481–486` | Count: 28×28 flat. Material add: Circle 32; remove: 24×24 flat. Audio play: Circle 44. | Capsule on square; matched silhouette but duplicated shape choice. | Circle at 28 / 32 / 24 / 44 respectively. |
| Quick material empty add/drop and item preview `Quick/QuickMaterialComposer.swift:224–237,526–553` | Empty add has dashed Capsule H32; preview sub-button contains a 24×24 circle thumbnail plus label, alongside separate remove action, no plate drawn by sub-button. | Capsule on both. Whole composer and outer item use separate drop/drag geometry. | Capsule H32 for empty add; Capsule around existing preview button H≥24; retain separate drag and remove targets. |
| Quick audio style/lyrics selector rows and disclosure `Quick/QuickAudioViews.swift:41–61,111–129,158–176,244–252,318–327` | Style-tag label row W×≥40, no row plate; vocal tabs use existing selected Capsule; variation/options menu trigger H28 flat; apply-lyrics H32 and language/action H28 use Capsule plates. | All Capsule across heterogeneous labels. | RR10 on the full style-tag row; Capsule using current leaf rect for vocal options, H28 variation menu, H32 apply lyrics and H28 language/action. |
| Chat format and preset trigger `Chat/ChatMessageChrome.swift:89–123`, `Chat/ChatWorkbenchView.swift:2290–2301` | `ChatSettingsMenuLabel` is text+chevrons H28, no visible fill. | Capsule declared on label as well as style. | Capsule, one outline for whole trigger. |
| Workflow record finish, node preparation, container continue `Workflow/WorkflowHostView.swift:103–108`, `UI/State/WorkflowModelPreparationState.swift:202–207`, `Workflow/WorkflowAssetContainerView.swift:389–395` | Finish H28 text; preparation H28s with capsule; continue H28s accent capsule. | Capsule already matches real and intended surfaces. | Capsule using each existing rect. |
| Workflow library header actions and inspector ellipsis `Workflow/SharedLibraryBrowser.swift:658,1218–1241`, `Workflow/WorkflowCanvasView.swift:930–962,979–984,2074–2076` | Header-only library ellipsis 28×28. Node/program management, expand, import and resource expand actions 28×28. Clear location 24×24. Inspector ellipsis 28×28. All icon-only. | Capsule; mixed container application at :949/:962. Search More outside header-only branch follows its ambient style. | Circle 28/24 for these square icon-only branches. Resolve default rest shape separately for the non-header menu. |
| Workflow back / records / split run group `Workflow/WorkflowCanvasView.swift:726–733,1426–1429,1460–1476` | Back Capsule H28, Records text H32, run main and a fixed 30×32 chevron inside split dock. Chevron divider is decoration. | Capsule shared by run and its differently shaped disclosure action. | Capsule for Back, Records and long run leaf. Circle inscribed in existing 30×32 chevron label (diameter 30) with hit and focus on that circle, keeping its layout rect and divider. |
| Workflow hand / zoom / title and save retry `Workflow/WorkflowCanvasView.swift:1584–1591,3668–3727`; `Workflow/WorkflowDockPresentation.swift:95–105` | Hand Circle 36; zoom Capsule H36 with 14 horizontal inset; workflow title Capsule H28 adapted to 232-wide nav context; save retry Circle 28. Zoom has a native context-anchor overlay. | Capsule on all, including circle plates. Zoom also has rectangular context bounds. | Circle 36 / Capsule H36 / Capsule H28 / Circle 28, respectively. Zoom context menu should use same capsule for right/control-click. |
| Selected-node toolbar `Workflow/WorkflowGraphSurface.swift:1556–1563,1572–1579` | 28×28 icon leaves (through, only, copy, delete, more) on shared Capsule. | Capsule per square. | Circle 28 per leaf, shared Capsule stays decorative. |
| Workbench icon style `Quick/WorkbenchAppearance.swift:680–695` | Circle on optional panel branch; default icon-only 28 square, compact 24 or caller diameter. Extended sidebar toggles themselves draw Circle. | Circle interaction and overlay; shared focus/press scaling behavior above. | Circle and same diameter, one value for optional panel, feedback, focus and hit. |
| All icon-style sites `Quick/DualWorkbenchView.swift:377–378,402,547`; `Quick/WorkbenchSidebar.swift:405–459`; `WorkbenchChildPanel.swift:455–458`; `Chat/ChatWorkbenchView.swift:2631–2638`; `Workflow/SharedLibraryBrowser.swift:897–910,1063,1066`; `Workflow/SharedModelLibraryCard.swift:88,139,163` | Top text ellipsis/new-chat and three global buttons: 28. Sidebars: action 28, toggles 28/36; child close and chat add materials: 28. Library grid More 24 and favorite 28, node select/details 24; model details/insert 28. | Child close carries extra rectangular label hit at :456; top ellipsis carries duplicate Circle. Collapsed toggle fills 36; expanded 28 is wrapped in 36-point alignment frame. | Circle using each existing diameter. The 36-point wrapper does not expand the 28-point button hit when open. |
| Workbench row style `Quick/WorkbenchAppearance.swift:715–724`; Quick history `Quick/QuickGenerationView.swift:544–560`; product tip `TipPanel.swift:31–39`; Workflow technical-information toggle `Workflow/WorkflowCanvasView.swift:2169–2176` | Implicit RR with faint plate; history row W×(content + 16), Tip row W×(content + 20), inspector row at existing label. Radii 10/10/8. | Common feedback uses duplicate RR. History and Tip contain rectangular inner declarations. | RR10 / RR10 / RR8 for full styled row. |
| Workbench item feedback, all five calls `ModelLibraryView.swift:236–241`; `Workflow/SharedLibraryBrowser.swift:967–972,1099–1104,1458–1463`; `Workflow/SharedModelLibraryCard.swift:103–106` | Download row (RR10 padded 12), saved variant card (RR12 padded 8), operation branch (RR10 padded 10), list result row (RR10 padded 6), model variant card (RR12 padded 12). Fill appears on hover or selection; focus is a separate 3×20 mark. | Rounded hit on download, saved variant and model variant; rect on operation branch and result row. Selected fill masks additional hover; no authored press shape. | RR10 / RR12 / RR10 / RR10 / RR12, each at full existing row/card box. Provide visible hover on selected and unselected states, preserve focus marker as supplemental, use same outer contour for focus and press. |
| Workflow library row feedback and sub-button styles `Workflow/SharedLibraryBrowser.swift:430–455,917–920,1054–1069`; `Workflow/SharedModelLibraryCard.swift:121–142` | Full item/row hover and selection RR10, 3×20 focus mark; inner label RR10 press. Grid tile’s media subframe is independently clipped. | Asset tile whole-gesture hit rect, sub-button labels rect in source, parent hover vs child press on different rects in operation rows. Some styled leaves set hover opacity to zero and rely on parent. | RR10 on full card/row action using its actual selection/action target. Nested info/select/menu buttons use their own circle. Keep a structural row distinct where multiple sibling actions own only their label region. |
| Chat disclosure, history search and history row `Chat/ChatMessageChrome.swift:62–77,127–135`; `Chat/ChatWorkbenchView.swift:1087–1099,1129–1147` | Disclosure W×≥40; history two padded full-width labels. No separate resting fill on disclosure, selection decorations on history. | Inner Rectangle and outer continuous RR10 through style. | RR10 at the full styled row, retain search/selected metadata and decorations. |
| Chat chrome icons `Chat/ChatMessageChrome.swift:33–47`; `Chat/ChatWorkbenchView.swift:1063,1154,1206,1213,2269,2565,2594,2605`; `Quick/QuickGenerationView.swift:698` | Chat search/edit and composer icons use Circle 32 where stated; row actions Circle 24; title-capsule icons Circle 28; Quick auxiliary action 24. Fill present where style argument says so. | Existing Circle overlay and interaction; focus/press geometry as shared feedback. | Circle 24/28/32 as called. |
| Chat message actions and composer send `Chat/ChatMessageTools.swift:157–194,214–225`; `Chat/ChatMessageView.swift:109–118`; `Chat/ChatMessageChrome.swift:147–161`; `Quick/WorkbenchAppearance.swift:663–675` | Message actions/More/candidate arrows H24 square inside Capsule H30. Copy-reasoning also uses a 24×24 label. Send/Stop Circle 32. | Hover and pressed fill Circle, separate Circle input declaration. Message style reacts to focus, no authored outline; composer duplicates Circle declaration. | Circle at each existing icon box, same geometry for keyboard focus and hit. Keep toolbar wrapper decorative and preserve the selected message/variant focus owner. |
| Quick works toolbar `Quick/QuickResultToolbar.swift:91–96,125–141,153–161`; `Quick/QuickGenerationView.swift:299` | Previous/next, zoom −/+/fit, Details, Export, Continue in Workflow and More are 28×28 leaves according to availability. Counter and percentage labels are non-clickable. Toolbar pill is a 36-high group plate. | Circle from wrapper/label and shared feedback. | Circle 28 for each applicable leaf, one value. |
| Workflow dock controls `Workflow/WorkflowDockPresentation.swift:46–81`; `Workflow/WorkflowCanvasView.swift:1446,1449,1459` | Capsule H32, variable text width + 24; multiple pause/resume/save controls share this style. | Same shape family issued twice; shared focus/press issue. | Capsule at exact styled label bounds. |
| Unused workflow inspector style `Workflow/WorkflowGraphSurface.swift:1109–1123` | Private inspector style would use 22s×22s RR5s plate. | Press/inspecting RR5s, no authored hover/focus. No style construction found in the inspected source. | Record as zero live sites. RR5s if reused, with hover, focus and hit sourced together. |
| Bootstrap retry `D/DApp.swift:83` | Native SwiftUI `.glassProminent`, intrinsic platform plate at startup. | Platform style. | Keep platform geometry unless scope explicitly includes bootstrap; native test separately if included. |

##### Native menus, segmented controls and workflow interaction exceptions

| Element and source | Resting and current highlight | Current event region | Proposed geometry / open point |
|---|---|---|---|
| Menu triggers and choice controls `Quick/WorkbenchMenu.swift:88–138,225–235,239–267`; `Quick/WorkbenchAppearance.swift:649–654` | `WorkbenchMenu` is a SwiftUI Button with caller/ambient style. `WorkbenchSelectionMenu` and `WorkbenchPicker` build labels into it. SwiftUI Menu and AppKit row rendering are distinct. | Normal anchor is hit-transparent; context anchor accepts right/control mouse inside rectangular `bounds` only. | Pass the trigger or card’s shape to any matching context anchor. A plain workspace/context region can keep rectangular geometry. Do not globally round the anchor for every caller. |
| AppKit popup rows `Quick/WorkbenchPopup.swift:67–99,119–158,175–218,233–258,386–407` | Row width from pane (200–320 nominal pane sizing through Menu tokens, 8pt insets); H=max(30, measured title H+8); checked or highlighted row filled with ordinary AppKit rounded path r10. Checked fill has priority over highlighted fill; `isHighlighted` is not consulted by custom drawing. Focus is managed in the pane with no native focus ring on row. Pane itself has RR18 continuous, drawn using native glass or fallback. | Borderless NSButton bounds and rectangular tracking area; row index navigation independent of hover. On entry no corner/path guard in row. | Translate one continuous RR10 path at exact row bounds into AppKit, and use it for drawing, tracking membership, hit routing, release and visible keyboard-focus/pressed geometry. Maintain eligible-row checks, submenu index and focus behavior. Keep separators and pane padding inert. |
| Window lights and blank drag `Quick/WorkbenchWindowTitlebar.swift:15–40,205–244,271–301`; `Quick/DualWorkbenchView.swift:658–702` | Native red/yellow/green; reported bounds supplied by AppKit. Global group 96×36 nominal, nav 309×36, children independently styled. | AppKit lights and drag hosts/probe have distinct ownership. Native z-order and routing remain unmeasured. | Native light hit remains platform-owned. Blank titlebar drag remains a region rather than an action plate. R1 grid/ownership investigation is a separate WP0 result. |
| Quick categories text/image/video/audio `Quick/WorkbenchCategoryPicker.swift:13–18`; `Quick/WorkbenchAppearance.swift:499–558,700–710`; `Quick/WorkbenchSidebar.swift:545–629` | Compact four 56.5×28 Capsule slots, three 2-point gaps, 232 total. Renderer paints hover capsule only for nonselected category. Selected capsule stays constant on hover, and compact branch does not explicitly paint pressed ink. | SwiftUI button Capsule; `.onHover` on outer framed button; AppKit receiver overlays the moving selected lens only. `WorkbenchCategoryDragReceiver.swift:104–108,144–163` uses capsule shape for press start and track outset by 12 for accepted drag release. | One slot capsule/rect in SwiftUI and a matching selected-lens path for drag acquisition. Show explicit hover/press/focus on selected and unselected buttons, independent of native-glass sampling. Preserve already-started drag release corridor, selected lens interpolation and preview/cancel behavior. |
| Other segments `Quick/WorkbenchAppearance.swift:499–574`; `Quick/WorkbenchSidebar.swift:598–629,650–662`; `Quick/WorkbenchCategoryDragReceiver.swift:5–34` | Standard thickness 44, ordinary 32 unless caller supplies a height; sheet 24 with 2-point gaps. Noncompact slots move along horizontal or vertical axis with 4-point cross inset; lens grows up to 4 in cross dimension on engagement. Current hover/press changes label color/opacity; native selection paints a clipped glass layer. | Fixed button Capsule and independent moving lens path. Focus is assigned but ring disabled; neither path assures a distinct full hover shape. | Fixed Capsule at each existing unengaged slot for click/hover/press/focus. Keep separate moving lens for selection and active drag. Paint explicit feedback above the native/fallback layers. Existing GLASS-02 note reports offscreen noncompact selected label 397/361 changed pixels in solid dark/light and 0/0 in native-glass; ordinary compact host hover was unverified, per `docs/tasks/D-UI-GLASS-02.md:112`. |
| Chat prompt focus proxy and scroll/message grouping `Chat/ChatWorkbenchView.swift:58,2395,2496–2500`; `Chat/ChatMessageChrome.swift:165–179` | Composer uses Capsule when single-line, continuous RR24 for multiline. Transparent proxy focuses editor. Whole message wrapper is a layout/selection group. | Focus proxy already uses the composer shape; message wrapper declares rectangle with no whole-message activation at that site. | Keep composer geometry and native editing rect. Keep structural rectangle from becoming a clickable or hovering message plate. |
| Workflow node card (models, operations, container, collapsed/expanded) `Workflow/WorkflowGraphSurface.swift:1324–1329,1480–1528,2150–2153`; `Workflow/WorkflowPortDragReceiver.swift:112–128` | Plate RR18s at cardWidth×current laid-out height. Standard nodes W=240s, container W=clamp(saved width or 360, 300, 1200)×s; stored container content H=clamp(saved height or 360, 280, 1000)×s before surrounding layout (`Workflow/WorkflowCanvasView.swift:3447–3454`). Selection halo RR21s with 5s external outset, press/hover at full plate not authored; card body has 11s side margins so ports can straddle plate. | Native plate path continuous RR18s, SwiftUI `.contentShape` is attached after padding and spans a wider view. In graph-space viewport hit, path uses RR18 before zoom. Context menu anchor has its own bounds test. | One RR18s on actual card frame for paint, hover, press, focus, primary/context hit. Reuse graph-space RR18 with the correct transform. Keep selection halo as independent persistent selection and keep margins available to port children only. |
| Workflow ports `Workflow/WorkflowGraphSurface.swift:1126–1135,1643–1680`; `Workflow/WorkflowPortDragReceiver.swift:32–95` | Visible typed port Circle 10s, optional ring/halo. SwiftUI hit and native acquisition are 22s×22s expanded, 22s×16s collapsed ellipses. Native `mouseUp` click currently checks rectangular bounds; drag completion uses target hitTest plus scope and identity. | Port ellipse is an intentional larger pointer and wiring target than dot. Viewport also tests port ownership. | Request Lead record explicit R2 exception. Keep existing practical ellipse, show the same ellipse for hover/press/focus around the 10s dot, reuse ellipse for direct-click release and destination ownership with existing occlusion checks. Keep two-point drag threshold. If literal dot-only input is required, that would be an explicit interaction change. |
| Workflow wires and scissors `Workflow/WorkflowConnectionReceiver.swift:73–127,130–153`; `Workflow/WorkflowGraphSurface.swift:627–640,1081–1105`; `Workflow/WorkflowConnectionDrawing.swift:27–31,103–119` | Thin rendered Bézier connection; native uses a 12-point rounded stroked hit path (`Workflow/WorkflowGraphSurface.swift:2189–2192,2378`) and hover-revealed 22×22 Circle tool with 5-point idle center dot. | Rectangular native tracking is a broad subscription; actual hover and click use wire path and distance ≤11 for circle. Native draw and hit share the circle center but paths are computed separately. | Circle 22 when visible, reuse contour for cut drawing/hit/press. Keep stroked wire region as explicit line-acquisition exception and preserve selection, cancellation and menu behavior. |
| Workflow canvas / resize / active drop zones `Workflow/WorkflowGraphSurface.swift:125–135,275–281,1510–1523`; `Workflow/WorkflowPanelResizeHandle.swift:12–19`; `Workflow/WorkflowCanvasView.swift:416–421`; `Quick/QuickMediaViewport.swift:93–98`; `AudioWorkbenchView.swift:763–765` | Canvas field, 20s square resize affordance, 3×38 visual resize handle within 10×available-H edge strip, canvas focus-only rectangle, media panning region, waveform seek strip. | Explicit Rectangle over each functional region. | Preserve rectangular canvas, viewport, focus boundary, pointer/drag resize and waveform mapping. Do not convert active strips to decorative glyph bounds. |
| Asset container picks and row controls `Workflow/WorkflowAssetContainerView.swift:417–419,485–506,534–538,580–601` | Embedded control wall W×max(190,H)s. Thumbnail RR10s, selection stroke; checkbox and full-open/play icons 28s. Item list has implicit RR6s selected fill, 4s row padding, and 28s grab handle. | Explicit Rectangle on wall, checkbox, drag handle and result row. Thumbnail uses its existing shared shape. | Keep broad rectangular wall and drag-only handle. RR10s thumbnail, RR6s row, Circle 28s for abstract icon-only actions, focus/hover/press boxed at same bounds. If checkbox is required to convey its existing square affordance, share square contour for it as a separate case. |
| Quick/drop and drag-only wrappers `Quick/QuickMaterialComposer.swift:113–118`; `Workflow/SharedModelLibraryCard.swift:165–166`; `WorkbenchChildPanel.swift:447,481–485` | Composer drop zone covers rectangular layout; library model card has structural group or draggable row with nested buttons; unsaved child panel has modal scrim drawn with RR26. | Composer and drag wrapper Rectangle, scrim hit uses the same RR26. | Keep drop and structural rectangles scoped to their event kinds. Preserve exact RR26 for tap-to-dismiss/keep-editing scrim, with real dialog buttons owning independent shapes. |

##### All explicit hit/hover sites by behavior

Rows cross-reference the shape and bounds above. This table includes non-action label/group uses so a bulk rectangle-to-capsule replacement cannot take ownership from drag, text selection or system controls.

| Owner and every explicit hit reference | Existing use | R2 disposition |
|---|---|---|
| `ModelNodeViews.swift:346`; `ModelLibraryView.swift:164,239` | Model picker row and download filter/download row have implicit RR10 selected/hover surfaces and explicit rounded hit. Filter and model row lack authored hover. | Continuous RR10 at each padded full row, using one shape per row for feedback and hit. |
| `ModelLibraryView.swift:232,261` | 28-square info and refresh icon label hit Rectangle. Info is plain; refresh can inherit a styled plate. | Info Circle 28. Refresh should explicitly choose a Circle 28 as a flat icon action only if there is no drawn outer plate on that branch. If the inherited action plate is displayed, share its full padded RR8 / RR14 instead. |
| `ModelLibraryView.swift:312` | Native list resource row with vertically padded content and a rectangular supplementary tap. W and selection geometry are List-owned. | Preserve native row ownership. Shape any D-authored card feedback with RR10 when the complete row is D-owned. |
| `TipPanel.swift:38`; `Quick/QuickGenerationView.swift:559`; `Chat/ChatMessageChrome.swift:76`; `Chat/ChatWorkbenchView.swift:1097,1146` | Five rectangular labels inside rounded outer row styles. | RR10 at full styled row. Eliminate duplicate label-level rectangular region. |
| `WorkbenchNavigationViews.swift:107,241,261`; `ProjectDocumentsView.swift:612`; `Workflow/WorkflowOperationTree.swift:18` | Project cards, navigation/history rows, compact items, comparison and operation disclosure. Recent card W×(label H+24), implicit RR12 at :110. Selected document row W×(label H+18), implicit RR8 at :246. Third nav uses compact Glass. Artwork group W240 has implicit RR7 outer selected plate (:590,:629–631), 8 padding and two inner actions. Operation disclosure body is a rectangular leaf label. | Recent card RR12, document row RR8, Create RR8/RR14 per renderer. Preserve artwork group’s RR7 where it already paints; buttons inside use their actual plate rather than assuming the entire group activates. RR10 for plate-free operation disclosure at its own full-width label. |
| `Quick/WorkbenchAppearance.swift:672,709,747`; `Chat/ChatMessageChrome.swift:123,157`; `Quick/DualWorkbenchView.swift:377`; `Quick/QuickGenerationView.swift:444`; `Quick/QuickResultToolbar.swift:141`; `Quick/WorkbenchSidebar.swift:205`; `WorkbenchChildPanel.swift:456` | Explicit label/feedback geometry on composer send, segment, generic feedback, setting trigger, message action, text ellipsis, run, toolbar, tab and Close. Several duplicate outer feedback. Child close label is the rectangular outlier. | Composer/message/ellipsis/toolbar/close Circle; segment, setting trigger and run Capsule; tab adaptive per table; shared feedback uses supplied shape. Each relationship shares label-local fitted bounds. |
| `Chat/ChatMessageChrome.swift:179`; `Chat/ChatWorkbenchView.swift:2498`; `WorkbenchChildPanel.swift:484` | Full message structure Rectangle, composer focus proxy custom shape, child glass scrim shared RR26. | Keep existing ownership. The message rectangle is not itself an action. Composer and scrim continue to hit their visible parent shape. |
| `Quick/QuickAudioViews.swift:427` | Audio candidate RR10 continuous. | Share with outer button feedback at same bounds. |
| `Quick/QuickMaterialComposer.swift:116`; `Quick/QuickMediaViewport.swift:96`; `AudioWorkbenchView.swift:763`; `Workflow/WorkflowGraphSurface.swift:131,278,1513`; `Workflow/WorkflowPanelResizeHandle.swift:15`; `Workflow/WorkflowCanvasView.swift:419` | Drag/drop, pan, seek, interactive area, resize or focus boundary. | Keep structural and interaction-specific rectangles, including focus-only canvas. |
| `Workflow/SharedLibraryBrowser.swift:918,970,1003,1057,1102,1250,1318,1461` | Grid full tile split from media clip, saved variant RR12, model family click, compact sidebar operation leaf, branch, search glyph, tag glyph/text, result row. | Grid/operation/branch/result RR10; saved variant RR12; model family shape follows actual Glass plate RR8/RR14; search Circle at existing icon center; tag Circle for icon-only or Capsule when text+chevrons shown. |
| `Workflow/SharedModelLibraryCard.swift:105,124,136,165` | Saved variant RR12; leaf labels are rectangular; whole row grouping and optional drag. | Continuous RR12 for variant and RR10 on activated row or label according to owner. Keep drag-only wrapper rectangular. |
| `Workflow/WorkflowAssetContainerView.swift:419,504,537,583,588` | Control wall, thumbnail RR10s, checkbox, separate drag handle, selected list row. | Keep wall/drag region; one RR10s thumbnail, RR6s list row, existing 28s action label with outlined control feedback. |
| `Workflow/WorkflowGraphSurface.swift:1122,1525,1653`; `Workflow/WorkflowCanvasView.swift:3095` | Unused inspector style RR5s, outer node RR18s, elliptical port, inspector choice card RR8. | Keep RR5s if reused, RR18s at actual drawn node plate, keep port exception, use RR8 at actual inspector selection owner. |
| `Quick/WorkbenchAppearance.swift:545,748,806`; `Chat/ChatMessageChrome.swift:160`; `Workflow/SharedLibraryBrowser.swift:454` | The five explicit hover modifiers: category state, common button, item, chat icon, workflow row. Existing tracking geometry is not proved by these expressions. | Use the same path and rect for pointer membership and feedback. Confirm selected items still change visually. Native hover subscriptions and motion detectors are covered separately above. |

##### Plain button calls, supplemental to the style families

The plain style delegates platform behavior and supplies no project-authored shape. Rows give the intended shape for its owner where explicit. All 33 sites are attributed below.

| Source calls | Role and proposed rest/feedback/hit |
|---|---|
| `WorkbenchNavigationViews.swift:109,243`; `ModelNodeViews.swift:41` | Recent project cards RR12, document rows RR8, model picker row RR10. Preserve padding and existing selection plate, independently from menu-only child actions. |
| `ModelLibraryView.swift:166,233,629` | Download sidebar filter continuous RR10; 28-point info Circle; download actions menu uses its localized text+ellipsis label Capsule at intrinsic bounds. |
| `Workflow/SharedLibraryBrowser.swift:959,1093,1104,1157,1251,1319` | Circle 28 for saved variant check, Capsule for horizontal breadcrumbs, RR10 for operation branch, continuous existing RR6 on scope option, Circle for padded Search and Circle/Capsule for tag label depending on displayed variant. |
| `Workflow/WorkflowCanvasView.swift:1185,1560,3009,3087` | Run/records rows RR10 at current action extent, image viewer button uses actual rendered rectangular media surface, candidate choice uses an RR8 feedback/hit contour at its own current label rect. The outer RR8 at :3093–3095 is the candidate display/selection surface and does not expand the nested Choose button hit. |
| `Workflow/WorkflowGraphSurface.swift:1420,1655`; `Workflow/WorkflowOperationTree.swift:20` | Collapse Circle 28s, port ellipse exception, disclosure RR10 at its full label. |
| `Workflow/WorkflowAssetContainerView.swift:206,314,340,348,403,538,562,586,601` | Enlarge and More Circle 28s/28 respectively; scope and navigate text Capsule; Select All/Clear text Capsules, the adjacent “selected count” drag remains rectangular; checkbox 28s with independent label/selection, play text Capsule, full-view and play/pause icons Circle 28s. Group :403 also affects descendants, so check actual per-leaf style precedence. |
| `Workflow/WorkflowDataForms.swift:613`; `Workflow/WorkflowHumanTaskForm.swift:336`; `Quick/WorkbenchFeatureHelp.swift:127` | Choice, human task form, and help-list entries belong to existing row bounds. Use existing authored row silhouettes when present and RR10 for plate-free D-owned rows, with native field regions kept independent. |
| `Chat/ChatMessageTools.swift:307`; `Workflow/WorkflowLanguageResultView.swift:46` | Chat detail text uses its current intrinsic label in a Capsule. Workflow result copy has a 28-square Circle. |

##### Additional native hosts and dimensions

| Surface and source | Design / event ownership | R2 treatment |
|---|---|---|
| `RetainedContentHost.swift:54–92,92–143`; `WorkbenchChildPanel.swift:238,292–300,329–373,438–447,713–716` | Retained geometry and native hosting views gate hit testing on visibility/input. Child panel overlay handles modal event routing outside its content. File-drop anchor and presentation marker are pass-through. Native/SwiftUI child content owns separate action rects within RR26 surface. | Keep visibility, passthrough, file-drop and modal routing. Apply R2 shape to each child action or existing RR26 scrim rather than the whole overlay bounds. |
| `Quick/WorkbenchValueSlider.swift:6–22,24–51`; `Chat/ChatDisplayPreferencesPanel.swift:298,312,351,364` | Native `NSSlider` renders track/thumb and owns mouseDown tracking, Escape cancellation and commit. Width assigned by panel, no D-authored independent hover plate. | Retain the platform slider's drag and keyboard geometry. The parent appearance panel does not define the thumb hit. |
| `Quick/WorkbenchAppearance.swift:433–467`; `Workflow/WorkflowWorkspaceRunPlan.swift:88`; `Workflow/SharedLibraryQueryEditor.swift:70`; `WorkbenchChildPanel.swift:495,532,682`; `ModelAcquisitionView.swift:121` | Explicit generic action-height overrides 36 and 28, sheet/compact branch resolves height to at least 28 in the button body even with an outer wrapper/override. | Use the shape and actual button-body rect after its padding/min-height; preserve outer alignment and footer frames. |
| `Quick/QuickGenerationView.swift:115,131`; `Chat/ChatWorkbenchView.swift:726,734`; `Workflow/WorkflowCanvasView.swift:648,658` | Both sidebar toggles in all three modes reuse `WorkbenchSidebar` (28 expanded / 36 closed), with their own body pass-through and decorative morph. | Test all six mode/side combinations and both expanded/collapsed states using the same circular geometry contract. |


### r5 普通候选的输入与形状

第一版测量的候选生产源码为 `d192d4b8787b1be3e759a124245692076e47c1f0`。本节的相对证据路径以外盘 `D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/` 为根。

- 顶栏统一由内容控件接收输入。系统红绿灯继续使用原生按钮；空白拖区显式处理拖窗和系统已选的双击操作。修后同位置的上、中、下三次横拖均切换类型，窗口位置保持；空白横拖 40 pt 得到 40 pt 位移。双击执行缩放，再次操作恢复原窗口。原始对照见 `review/drag-after-70c8e48b.json`、`review/titlebar-70c8e48b.json`。最终候选独立见证含设置按钮实际派发、设置面板出现与关闭，以及系统双击的原窗、缩放窗和还原窗读数，保存在 `wp4-grid/runs/`。WP0 的 4,600 次视图查询单列。
- 15 个按钮样式和 1 个菜单样式逐个核对。共用反馈接收底板的形状，节点原生接收器使用当前缩放下的连续曲率圆角；端口投放另有自己的可用范围。72 项源码检查及 3 个故意错配的反例在 `review/shape-source-contract/`。仍有一处旧节点准备按钮（`UI/State/WorkflowModelPreparationState.swift:206–207`）从两处独立创建胶囊。现时形状相同，日后不能保证同步。该调用位于本任务允许修改的 Views 目录之外。
- 分类滑块的悬停现在落在实际选项内。相同状态重复拍摄得到 0–1 个 8 位亮度级的波动，以此区分真实反馈与合成噪声。浅/深、实色/玻璃、两种布局及选中项的悬停、按下、焦点组合的 1 pt 边界反例已通过，见 `review/category-calibrated-8bit.log`。普通 App 的实际三帧、四角点击与单元测试分别留有原件。
- 菜单记录打开前窗口内的编辑器、光标及选择范围，关闭时在原窗口恢复；此前没有编辑焦点时保持原状态。独立键盘用例先确认实际搜索框获得焦点并有非空选区，菜单打开后按 End、Escape，再键入一个字符检验原选区是否被替换。建立选区之前就失败的记录只计为准备失败。

#### 快速点击和拖动的分流

当分类选中块正在滑向下一项时，它可能盖住旁边按钮的可点边缘。13d49e35 的中文 1100 pt 深色普通窗口中，275 个真实网格点击有 7 个未选中目标。等选中块静止后，另取的三个原失败点均能选中。生产提交 `9aafa0698444a91107377b2f0dcb144581cecfe5` 将原地按下并松开的动作交给同一可用分段；两格之间的空隙不切换。实际横拖仍从用户抓住的选中块位置算起，保留取消及失焦保护。

同一签名候选重新点击 7 个原失败点，均读到目标分类，窗口未移位。这组的事件时间上界未全部取得，另测快速连续点击。搜索框非空选区经过缩放菜单、Escape 和键入替换的 XCUITest 与普通 App 见证均通过。相关证据为 `wp4-grid/runs/9aafa069/`、`tests/r5-release-9aafa069.json`、`review/product-final-unit.log` 和 `review/shape-source-contract/9aafa069.json`。


生成详情菜单行的原生辅助功能框为 186 × 32 pt，实际绘制范围为 184 × 30 pt。中心鼠标点击和辅助功能操作都打开了详情。初测误按辅助功能框计算的四个“内角”实际落在底板外，旧点按原样保留。在实际绘制轮廓内外约 0.91 pt 处分别按四角，四个内点均打开详情、四个外点均未打开。实色与原生玻璃的两组 AppKit 回归均从完整弹层检查中心与四角路由。普通包和组件的证据分别见 `wp4-grid/runs/9aafa069/menu-native-row-rim-eight-v2.jsonl`、`review/appkit-menu-real-geometry.log`。

三个分类快速连点有 89.8–107.3 ms 的真实事件间隔和目标切换读回；另外四点的首次切换或目标框读回超过限定间隔，未派发第二次。七个点在相同候选的普通单击均通过。空白拖窗的五个补点都读到正反各 40 pt；深色首点的 WindowServer 已回原位，首次 AX 读回落后，该原窗口正常退出后无法补齐其最终 AX 读数。

### 普通窗口最后一组实点

交付候选的 104 场记录中，84 场为普通按钮网格。实际点击成功 1,993 次，去除同一格在校准和正式场景中的重复，计 1,992 格。83 个英文结果／历史标签点因选中前后的实际边框与参考图不一致而未派发。其余场次分别记录空白拖动、双击、类型拖动和系统窗口按钮。只在前置模式、窗口身份、控件位置及原截图相符时上图，1,646 次满足此条件。两个语言、两个窗口宽度下，聊天、工作流和原生窗口按钮仍有组合待测。节点外角须在可以区分标题折叠与节点选中的独立项目测量，右栏标签另需可用目标。当前已保存的两个空场景均报告目标禁用。分类、历史行与工作流名称在 1× 图的原 2 级差阈值出现 1.414 pt 边界，仍超出 1 pt 的要求。

台前调度开启时，黄色按钮的物理中心和辅助功能操作都使各自原窗口从 (90,130,1100,800) 移到右侧 (1788,585,117,126)，焦点移出，系统最小化标记仍为 false。早先的两次边缘点击缺少原窗移动轨迹，无法据此判成成功或漏点。绿色按钮中心已使原窗实际进入 1920 × 1080 全屏，之后已读回非全屏；回到原尺寸与原焦点的联合读数缺失。红色按钮的物理中心仍缺合格读回。

两次独立 QA 在原生绿色按钮系统菜单存在时未完成普通退出。前台窗口已逐一正常关闭，确认两次各自没有可见或辅助功能窗口、具名项目锁均已释放后，仅终止该次测试实例。调用栈、动作与输入状态见 [系统按钮实测及停点](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/review/system-window-limit.json)。系统 HID 与会话均读到左 ⌘ 按下，3 个 HID 设备都未提供可独立读取的左 ⌘ 按键元素。此次保留输入状态。待正常松键且两路读回均恢复后，工程可从未派发点续验。已恢复并读回语言、外观、画布、最近项目、项目书签及系统存储面板的上次目录。

[按场景核对点数](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/review/delivery/physical-grid/scenes.tsv) · [照片和对应实点](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/review/delivery/physical-grid/index.html) · [完整审阅页](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/review/delivery/review.html)

<a id="hit01-acceptance"></a>
### 验收结论 · 2026-12-03 · 设计方，经用户确认

**HIT-01 以普通候选 `9aafa06` 验收通过**，随本批合入 main。证据提交为 `8dfb4aa`。

- **R1 顶栏**：
  - 类型切换的上、中、下三行横拖都切换类型，窗口不动；
  - 空白处拖动 40 pt，窗口移动 40 pt；
  - 双击按系统设置执行。

  类型滑块移动中的快速单击，原来有 7 个点落空，修后同样的 7 个点都选中目标。
- **R2 形状**：15 个按钮样式和 1 个菜单样式，底板、高亮、点击区域取自同一个形状；72 项源码检查和 3 个反例通过。生成详情菜单行的四角，内侧四点有效、外侧四点无效。
- **R3 焦点**：Escape 关闭菜单后回到原搜索框和原选区，键入一个字符替换原选区；原来没有焦点时不新造焦点。
- **转入后续任务**：
  - 节点“准备”按钮的胶囊形状仍有两个来源：D-UI-CHILD-01 处理。
  - 下面这些转入 D-REL-01 的问题总表与 §5：
    - 分类、历史行、工作流名称在 1× 图上读到 1.414 pt 的边界（R014）；
    - 未测完的组合与点位（R013）；
    - 原生绿色按钮系统菜单显示时两次普通退出未完成（R012）。
