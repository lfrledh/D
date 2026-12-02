# D-UI-MENU-01：菜单层级与界面文案统一（阶段 2a + 2b）

规格 r2（2026-12-02，停点 A 之后；r1 同日初稿）。由产品负责人与设计方提供；Lead 冻结前可修订，冻结后的变更由 Lead 明确修订。稳定规则见[协作规程](../MULTI_AGENT_WORKFLOW.zh-CN.md)，产品原则见[产品原则](../PRODUCT_PRINCIPLES.zh-CN.md)。

**设计稿**：`docs/design/D-UI-MENU-01/`（01–09 与附录）。本任务的验收标准是“与设计稿一致”：每个菜单的项目、顺序、分隔线、名字、快捷键都按设计稿实现。

## 规格

### 身份与基线

- task_id：D-UI-MENU-01；spec_revision：r2。r2 的变更见文末“停点 A 裁定”与设计稿 README 的修订记录。
- 编写依据：施工分支 `codex/ui-consolidated-20261020` 的 `50be672`，并对照 `36f470a`（GLASS-01 WP8 / WP9）复核过菜单内容未变。设计稿中提到的菜单项、key、文件以这两个版本为准。
- source_base：
  - WP0（只读核对与改动清单）可以在 GLASS-01 收尾完成、等待用户视觉确认期间开始；
  - WP1 及以后，要等 **GLASS-01 全部验收并合入**、停点 A 确认之后。
  - **2026-12-02 更新**：GLASS-01 以候选 `e31b16a` 验收通过（见 GLASS-01 记录“r1.9 验收结论”）；停点 A 已裁定（文末）。Lead 按协作规程把 GLASS-01 的固定 SHA 合入集成树后，以合入后的 SHA 作为 WP1 的 source_base，写进记录。
- 依赖：GLASS-01 的菜单样式（`WorkbenchMenu`）、作品工具条“更多”菜单（GLASS-01 r1.6 `03` §4.2）、节点操作胶囊（GLASS-01 `06` §3.4）。

### 基线核对（WP0，开工前，只读）

设计稿里的代码位置只用于导航；**设计以功能为准，不以文件名为准**。用 `git diff 50be672..HEAD --stat -- Packages/UI D` 看此期间的变化，然后逐项核对：

1. `附录-现状菜单清单.md` 的每一项是否仍在、行为是否不变（GLASS-01 期间可能移动或改名）。
2. `02`–`06` 里每个“动作现有”的项，在代码里找到对应的动作与 key。
3. `07` 的动作名对照里标“请核实”的一项：两个“重新生成” key（`chat.regenerate` 与 `chat.newCandidate`）是否同一动作。另两项（音频“在节点工作流中继续”、“管理自定义节点…”的可用条件）设计方已在 `50be672` 核实，见 `03` §3 与 `02` §6；若此后代码有变化，按变化处理。

核对结果写进本文件末尾的记录。处理规则沿用 GLASS-01：只是移动或改名，按新位置实现；功能新增或删除导致设计稿某处失去对应，报告并等确认。

### 目标（用户可观察）

1. 每个对象只有一个菜单：⋯ 与右键内容完全相同，列出这个对象的全部操作，按“查看 / 生成与运行 / 编辑与整理 / 复制与移交 / 移除”五组排列。
2. 菜单栏是全部命令的总目录：新增顶级“工作流”菜单，“创作”只留生成与运行控制；凡有快捷键的命令都能在菜单栏里看到。
3. 一个动作一个名字：同一动作在工具条、⋯、右键、菜单栏里名字相同、用同一个 key；同一个概念只用一个名字（`07` 术语表）。
4. 写法统一：省略号、中英文之间的空格、标点、英文大小写符合 `01` 第 2 节。
5. 共用的词集中到按含义命名的 key（`common.term.*` / `common.action.*`）；检查脚本防止以后再分叉。

### 非目标

- **不新增、不删除任何功能**，不改后端、模型、节点、operationID、保存格式、状态结构。新增的只是现有动作的新入口（右键、菜单栏项），设计稿逐项标明。
- 不改快捷键（只随命令移动位置）。
- 不改撤销机制：1.0 保留“编辑 › 节点编辑 ›”与资源库自己的撤销（⌘Z 按焦点撤销列为 1.0 之后的候选）。
- 不改玻璃样式、尺寸、布局（GLASS-01 已定）；不改“创作与资料”的内部菜单。
- 不批量重命名 key：只有 `08` 列出的共用词改用 `common.*` key，其余 key 只改文字。

### 用户确认的设计要求

- 功能按四层放置：外面（常驻按钮）、⋯（这个对象的全部操作）、子菜单（同一动作的几种做法，只有一层，不足 3 项展开）、菜单栏（全部命令的总目录）。
- ⋯ 是“全部操作”，外面已有的也列在里面（用户裁定）。
- 不可用时置灰并写原因，不隐藏；只有对这个对象根本不适用时才不出现。
- 移除类永远在最后一组，红色；会再确认的以“…”结尾。

## 工作包划分与顺序

| WP | 内容 | 规格 | 主要文件 |
|---|---|---|---|
| WP0 | 基线核对 + **文案改动清单**：用脚本列出每条受影响的 key、现在的中英文、改后的中英文、用在哪里 | 07、08 §4 | 只读；清单写到 `docs/tasks/D-UI-MENU-01-copy-changes.tsv` |
| **停点 A** | **交用户与设计方核对改动清单**，确认后再改语言包 | | |
| WP1 | 共用 key 与查找方式：建立 `common.term.*` / `common.action.*`，迁移共用调用点，删除重复 key | 08 §1–3 | 语言包、新建共用文字类型、各调用点 |
| WP2 | 菜单栏 | 02 | `D/DApp.swift` 及命令路由 |
| WP3 | 快速生成的菜单 | 03 | `Views/Quick/*` |
| WP4 | 对话的菜单 | 04 | `Views/Chat/*`、`Views/Quick/DualWorkbenchView.swift`（标题胶囊） |
| WP5 | 节点工作流的菜单 | 05 | `Views/Workflow/*` |
| WP6 | 资源库与模型库的菜单 | 06 | `SharedLibraryBrowser.swift`、`ModelLibraryView.swift` 等 |
| WP7 | 全量文案替换（按停点 A 确认的清单）、写法修正 | 01 §2、07 | 语言包 |
| WP8 | 检查脚本与术语文档 | 08 §5 | `scripts/check-ui-consistency.py`、`docs/UI_GLOSSARY.zh-CN.md` |
| **停点 B** | **交用户确认**：所有菜单的中英截图（展开状态） | 09 §2 | |
| WP9 | 验收：一对一清单、测试、截图矩阵 | 09 | `DUITests/`、`docs/` |

WP2–WP6 依赖 WP1 的共用 key；建议 WP1 先合入，WP2–WP6 按文件并行；WP7 在 WP2–WP6 之后，避免同一条文字被改两次。共享文件（语言包、`DualWorkbenchView.swift`）同一时间只由一个 Worker 修改。

### 允许路径

- `Packages/UI/Sources/UI/**`、`D/DApp.swift` 及菜单命令相关的 `D/**` 视图代码、语言包 `{zh-Hans,en}.json`（按停点 A 确认的清单增、删、改）、`WorkbenchFeatureHelp.json` 中受术语表影响的文字、`DUITests/**`、`scripts/check-ui-consistency.py`、`docs/UI_GLOSSARY.zh-CN.md`、`docs/tasks/D-UI-MENU-01*.md|tsv`、`docs/CURRENT_ACTIONS.zh-CN.md`。
- 禁区：`Packages/UI/Sources/DWorkbench/**` 的业务逻辑（只读）、推理 / 模型 / 后端包、保存格式、`docs/design/D-UI-MENU-01/**`（设计稿只读；发现问题记录到本文件）、`docs/design/D-UI-GLASS-01/**`。
- `accessibilityIdentifier` 不改；菜单项换位置时带着原标识走。新入口（右键等）按现有命名方式新增标识。

## 阅读

- 必读：`docs/design/D-UI-MENU-01/README.md` 及 01–09；`PRODUCT_PRINCIPLES.zh-CN.md`；`docs/UI_GLOSSARY.zh-CN.md`（将被替换）。
- 实现前读现有实现：`D/DApp.swift`（菜单栏）、`WorkbenchMenu.swift`、`WorkflowGraphSurface.swift`（`nodeActions`）、`WorkflowCanvasView.swift`（属性页菜单、画布命令）、`WorkflowAssetContainerView.swift`（`menuActions`）、`SharedLibraryBrowser.swift`（顶部 ⋯、`resourceActions`）、`ModelLibraryView.swift`、`ChatWorkbenchView.swift` 与 `ChatMessageTools.swift`、`QuickGenerationView.swift`。
- 需要 Lead 消歧的决定：设计稿里的某个动作在代码里不存在或行为不同；同名动作实际不是同一个动作；改名会让英文在窄位置放不下（按 GLASS-01 `10` §4 的位置核对）。这些情况 **停下报告**，不要自行取舍。
- 局部实现自由：共用文字类型的具体写法、菜单数据结构的拆分方式——只要可观察结果符合规格、检查脚本能覆盖。

## 验收

1. **一对一清单**：`09` §1 的对照表逐行打勾：现有每个菜单项在新位置找到并实际点过一次（或说明为何无法在本机触发）。不得有现有动作在新界面里找不到。
2. **菜单截图**（普通 App，Release）：`09` §2 列出的每个菜单，中英各一张展开截图，与设计稿逐项对照，不一致处列出。
3. **文案**：停点 A 确认的改动清单全部落实；术语表“不再用”列的词在用户可见文字里不再出现（例外名单除外）；`...`、中英缺空格、命令类英文非标题式大写为 0。
4. **护栏**：`python3 scripts/check-ui-consistency.py` 通过（含 `08` §5 新增的检查），计数不升；语言包结构测试通过（中英 key 集合一致）；没有被代码引用的 key 为 0（例外名单除外）。现有 UI 测试与 `scripts/test-workbench.sh` 全部通过。
5. **回归**：菜单栏每个快捷键仍触发原动作；快速生成四种、对话、节点工作流各走一遍菜单里的主要动作；已保存项目冷开后内容不变。
6. 未亲测的路径分开写，不称“全部亲测”。非实现者审阅一遍截图与改动清单。

## 预算

- 初交 + 最多 2 轮修复；停点 A、停点 B 之后用户提出的文字或位置修改，记为规格修订 r2，不计入修复轮次。
- GUI 资源：截图与 XCUITest 需要独占桌面会话，按现有 GUI 排队规则执行。

## 已知问题（并入本任务处理）

- **菜单高亮不同步**（GLASS-01 WP8 发现，起点前已存在）：先用方向键高亮第二行，再用辅助功能按第一行时，子菜单内容正确，父行高亮却留在第二行。本任务改菜单时一并修正：任何方式激活一行，高亮都移到这一行。
- **标签页排法**：沿用 GLASS-01 r1.9 的 `02` §3.2（含紧凑窄形态）。本任务改名后，英文窄位置要按这条规则重新核对。
- **模型类型筛选行**（GLASS-01 r1.9 登记，停点 A 裁定，放在 WP6）：`SharedLibraryBrowser.modelGroups` 顶部那排“全部 / 文字 / 图像 / 视频 / 音频”现在是横向滚动的按钮行，窄栏里最后一项只露出一半。改为与边栏标签页相同的组件和 `02` §3.2 规则：
  - 顺序与窗口条类型分段一致：全部 · 文字 · 图像 · 视频 · 音频（不改 `CreatorMode` 的定义顺序，只在视图里按这个顺序排）；
  - 图标：全部用 `square.grid.2x2`，其余用 `CreatorMode.symbol`；
  - 放得下全称就用全称；放不下时选中项为图标加全称、其余只有图标；再放不下时未选中项为 24 × 24 pt 方块；
  - 不滚动、不截断。中英文、256 pt 与 288 pt 栏宽各截一张，选中“全部”和“音频”各一次，写进记录。
  - 这是本任务“非目标：不改布局”的唯一例外。
- **设置主题选择器宽度**（GLASS-01 r1.9 登记，放在 WP9 一并交代）：r1.8 读数 658 pt，r1.9 读数 641 pt，相差 17 pt。r1.9 把写死的数值收进 token，规则是“只换写法，数值不变”。请找出差异的原因：
  - 若是某个 token 的值与原数值不同，改回原数值，并写明是哪一个；
  - 若是选择器随容器伸缩、两次取图的窗口或内容宽度不同，在同一窗口尺寸下分别量 r1.8 与当前候选，给出两个读数。

## 记录

（基线核对结果、停点 A / B 的确认、修订与偏差写在这里。）

<a id="menu-wp0-stop-a"></a>
### WP0 停点 A · 2026-12-02 · 待设计与用户确认

[下载双语改动清单（TSV）](D-UI-MENU-01-copy-changes.tsv)。固定代码读点为 `ca2cd6eaf5ea4a6def4a5e877b8b5366091d3f32`，普通候选的生产源码为 `e31b16a257259abc63bdf5860b33d33fcd4ccfd5`。对照设计依据 `50be672846a6ada9773537f47c53a81f1a1d07c9` 和 WP8/9 的 `36f470a17498e11e97ddff7a44b8ab892ab5a40a`，前后 UI 与 App 装配有 51 个文件变化，新增 5,112 行、删除 1,609 行。菜单分组、状态、对象归属与命令调用均按固定读点复核。语言包、菜单、保存和删除行为在 WP0 期间均保持现行版本。

#### 停点清单的读法

中英各 8,084 个原有条目。本表 1702 行，涉及 1632 个已有键。多用途键以实际入口分行。查“〔待核〕”可找到 245 行需命名决定、作用域确认或消费者核实的记录，包括 160 行只定位到语言包、仍缺生产消费者证据的实例。确认后，只有已完成所有调用点迁移的旧键才可删除。可按 `new_key` 筛选将来同义合并的目标词；新键行给出完整候选中英文。

|表中分类|行数|解释|
|---|---:|---|
|改文字|601|保留原键，含跨界面术语统一|
|写法修正|558|仅调整空格、范围标点或按使用位置调整英文大小写|
|迁移并删除旧键|119|同一批迁移与旧键退役合计一次；目标正文见新键行|
|待裁定或核实迁移 / 场景待核|70 / 29|保留当前文字和行为，备注给出差异或候选|
|新增共用键 / 尚无独立消费者的规范词|56 / 2|后者为单数 Conversation 和检索资料 References，先确定消费者|
|补上已调用的缺键 / 分离到悬停说明|1 / 2|高级条件缺双语条目；两个节点运行范围的说明分别保留|
|语义例外、沿用或只核入口|264|含没有改字的正例、只变入口的动作与保留的旧名|

格式扫描实际找到 151 个中文键含相邻的中英文或数字；14 个中文、13 个英文值含三个连续句点（两种语言共涉及 15 个键），都是数值闭区间。建议用“至”或范围号保留两个端点。按同一中文、英文仅大小写不同分组，固定包有 62 组、177 个键；包含菜单命令、字段、默认名称后缀和句中片段。全包另有 455 组双语完全同文，共 1,471 键。定向核对的 29 个跨入口实例中，15 个有六类共用动作，另 14 个按作用对象和后果区分。文本相同本身不足以合并两个按钮的动作。TSV 按标准制表符分隔，字段中的原始换行、制表符与反斜杠用转义保存。SHA-256 `0ff67f2171bb4f9fca335455a784cc86c9d6b27df5bb2c883b37c74ea7dee265`。

#### 影响用户操作、请在 WP1 前裁定的差异

|对象|固定候选中的实际行为|待决定范围|
|---|---|---|
|跨项目库及对话栏|跨项目库包含模型、组件、程序、工具和资产。对话左“素材”同时放附件与检索文档；右栏“结果”含已保存回答与独立可编辑成果，“来源”专列出处。|跨项目窗口选“资源库”或“资产库”。项目内收藏继续称“项目资产库”。左侧复合页建议“附件与资料”，右侧保留“结果 / 来源”。|
|Quick 输入、结果和菜单栏导出|“打开资料库…”只打开浏览器，未携带目标端口。结果/历史的原设置重试只接受失败、取消、中断、部分完成。菜单栏导出使用焦点选中项；右键操作需要捕获被点的结果和目标项目。|建议保留准入范围、明确输入动作是打开库后再选择使用。若要即选即回填或成功任务也能再运行，需要单独确定行为。结果自己的“结果详情 / 详情”在 03 与 07 有两种写法。|
|对话重生成与菜单项目|箭头和菜单使用同一个 new-candidate 动作，读取当前设置，生成新种子；按原设置重生读取原尝试和原种子。两个旧键在语言包里，活跃动作使用第三个键。|保留两个真正不同的动作。给现有“采用部分回答”、保存结构化字段、朗读暂停/继续/停止、预设复制/删除保留入口。部分子菜单实际只有一、两项，请确定逐页例外。|
|对话恢复、导入与工作流移交|归档、已删除两个状态可同时存在，恢复各改一个状态。临时或自动工作区原来有归属检查。消息动作先保存回答后送出；独立可编辑结果直接移交既有输出。|保留两种恢复；明确标题胶囊与菜单栏导入在自动/临时/单次生成的条件。分别使用“带回答到工作流”和“带结果到工作流”。|
|节点与画布|展开固定自定义节点、控制节点内部分支、人工筛选候选详情是不同操作。缩放菜单还有“精细缩放…”，工作流名称菜单会在保存失败时提供重试。|请指定“查看内部”的适用节点与遗漏动作的去向；保留真实运行、保存及复选条件。|
|库的筛选与资产操作|保存搜索和保存筛选目前复用同一查询动作。只看到“创作与资料”的真实窗口；未证从此菜单打开旧创作工具、以被点资产创建对话的独立回调。“添加到画布”已可达。高级条件有 Swift 调用，中英都缺对应条目。|保留“添加到画布”；确定上述设计入口是否沿用真实动作。高级条件已有行为，拟补双语键。|
|模型移除与下载|模型详情的两条真实路径分别是撤可选性、删除 D 所有的安装文件。帮助别称不能证明还有两种删除后果。另一个通用移除接口对受管文件会删字节。下载任务删除对话框可勾选一起清残片。|请明确稿中四个移除项对应的对象和后果。建议保留真实的停止、移队、看错误、重新下载、定位模型、删除任务和重试添加，不将“清理部分文件”变成未经授权的删除。|

音频模型块、结果详情、旧音频视图三处确实移交设置草稿；结果工具条移交的是确切媒体引用。“管理自定义节点…”依赖已激活的画布命令，快速生成中原本不可用。菜单高亮的定向反例另列在下方逐项记录。以上为固定源码核对；菜单实施、窄栏英文实图和新路线的普通 App 测试属于后续工作。

<details>
<summary>展开固定快照的逐项入口、可用条件和源码行号</summary>

DApp 指 D/DApp.swift。Dual、Quick 分别为 Views/Quick 下的 DualWorkbenchView、QuickGenerationView。Canvas、Graph、Container、Dock、Browser、Libraries 为 Views/Workflow 下的 WorkflowCanvasView、WorkflowGraphSurface、WorkflowAssetContainerView、WorkflowDockPresentation、SharedLibraryBrowser、WorkflowLibraries。Model 指 Views/ModelLibraryView。上述 Views 均相对 Packages/UI/Sources/UI/，行号对应 `ca2cd6eaf5ea4a6def4a5e877b8b5366091d3f32`。

|规格/附录位置|实际已有的动作、触发条件及证据|WP0 结论|
|---|---|---|
|02 §1 D|系统关于及设置；DApp:174–176 设置 ⌘, 经子窗导航、停用条件 navigationBlocked。|保留。|
|02 §2 文件，新建/打开/最近|DApp:178–198，⌘N / ⌘O 在所属工作台使用带归属的命令；允许没有 keyWindow 时新开。最近含禁用空项。Dual:471–475。|菜单与子项均有，不据 layoutInteraction.recent 的省略号再建动作。|
|02 §2 文件，保存、备份、快速生成目的地|DApp:200–206，⌘S 基于可见 owner。Dual:450–478 提供具名项目名、独立工作区和有条件启用 Quick；备份标题随当前 owner 在工作区文件/项目文件之间切换。|保留两种标题及当前目的地选中状态。|
|02 §2 文件，导入/导出及对话导入|DApp:208–217 只有导入资产、导出所选、创作与资料、⌘W。ChatWorkbenchView:1061–1064、2911–2930 已有文件选择、所有者匹配、预览；只要当前 chat 已加载、没有待处理保存错误、没有占用文件选择器即可，在文件菜单还没有入口。|为新菜单入口复用同一导入动作。设计另要求有打开项目，应明确自动工作区/临时对话对这个新入口是否算项目。|
|02 §2 导出命令复核|DApp:210 读取 workbenchAssetExport，QuickGenerationView:150、800–826 仅可见页、同一已选结果，经 Quick export；Browser:630–642、727、Dual:1360–1383 仅唯一已选已登记项目媒体、非 runtimeValue、可读格式、回调存在，经 exportReadOnlyCopy。独立外部打开副本走 Dual:1385，另打开外部应用。|同一个焦点路由、两个所有者实现。库新入口必须捕获菜单对象，不能直接导出之前的 selection，也不应从 Assets 复数推导多选行为。command.asset.export 三版均无静态 Swift 消费，生产实际标题是 systemMenu.export。|
|02 §3 编辑|DApp:219–225、Canvas:1220–1241，撤销/重做/全选/清选/组合。文本视图 firstResponder 时当前模板禁用画布编辑。组合承认有选择的可编辑画布（含单一节点），显式捕获提取选择。|4 项保留原子菜单，组合迁顶层后保持编辑/文本焦点保护。系统 Undo 等保持原位。|
|02 §4 显示|DApp:226–236、Dual:471–484、Canvas:1242–1251，模式选择、左右栏、放大/缩小/实际大小/适配全部；无画布显示置灰的缩放菜单。类型图例 DApp:283 目前仅可用画布时出现。|图例移动后 Quick 按设计灰显。顶部菜单没有新增模式/缩放快捷键的依据。|
|02 §5 创作|DApp:238–251、Canvas:1252–1273；聊天发送快捷键归原生输入框；非聊天由 ⌘↩，文本焦点另守卫。实际暂停/继续/停止含批次队列、暂停请求、剩余目标等条件标题；仅待保存时提供重试。|保留真实路由/状态；静态“暂停/继续/停止”不能覆盖批次/取消中事实。|
|02 §6 工作流|DApp:253–267；Canvas:1274–1293，按实际 controller 的图清单切换、新建、两套模板、可编辑图输入输出、可写导出目录、可发布当前文稿、保存；管理自定义节点经 canvas?.manageNodes。|菜单升顶层、保留整个 Quick 禁用和失焦守卫；组合见 §3；只从该系统子菜单移除重复保存。05 §3 才是导航菜单（02 文中误指 §5）。|
|02 §7 窗口|DApp:269–274 显示工作台、下载、模型管理（⇧⌘M），有服务及导航状态守卫。Dual:689–693 为全局 books.vertical / cube 的真入口；创作与资料 Dual:179–181、480、854–863 校验项目实例。|新增库命令可复用 openLibrary(nil, forCanvas: entry == .workflow)，移入创作与资料，保留原条件。|
|02 §8 帮助|DApp:276–284、Dual:484–486；打赏、指南、第三方声明、画布类型图例。|前三项按稿重排，图例移显示。|
|05 §1 节点卡、⋯、右键|50be 的 Graph.nodeActions 到 36f 已变为单选悬浮操作条；Graph:1417–1489 的 ⋯ 和右键共用 additionalActions。四个常驻动作通过 node.through/only/copy/delete 分别查找原命令并保留 scope。附加菜单目前将 node.through 投影为 node.plan，并平铺 node.from/after，没有完整运行四项子菜单、复制和删除。|共用更多/右键的基础已经具备；新清单、属性页复用仍需实现。通过/仅运行/从此/从后分别 Guard Graph:1527–1532，后两项不能在嵌套 body 运行。|
|05 §1 节点菜单其他项|Graph:1499–1545 显示属性、看结果、添加预览容器（每端口查输出种类；receipt 或非单一类型会禁）、设终点、加入/移出当前选择、用设置进入 Quick（有 onQuickUse 且为模型）、复制、删除。删除走 captured target。|新布局保留每一项的能力和适用条件；创建副本不复制文件或运行。|
|05 §1 查看内部|Canvas:2115–2121、固定版本原点 2415，仅 .invoke 的自定义节点打开固定只读版本。WorkflowControlForms:522–553、603 分别有 then/otherwise、map、loop、tool 分支。人工筛选/预览展开是 Container:201–207 的候选详情窗口。|“仅容器与自定义节点”的“容器”需定义。控制节点的分支选择及只读版本查看/候选展开是不同动作，不能用一个固定工具查看操作替代。|
|05 §1 属性面板|Canvas:2099–2147 查看计划菜单含四种范围；Quick 转移、固定版本内部、技术信息展开、复制、删除都可追。|技术信息保留；统一菜单前保留 bodyPath/只读/可编辑能力。|
|05 §1.3 人工筛选与预览|Container:209–235、337–387；反选、保存全部、设置规则、库内显示、具来源定位、仅 review 可拒绝全部。精简卡的全选/清空/保存所选已在 cardMenuActions（仅 review）；展开态仍有按钮。继续、重试收集、重复数和 seed 独立（318–326、414–427）。|r1.8 等阶段已改变入口归属；新 Candidates 菜单保留 review/mutable/数据存在/导航归属门禁，未决筛选/会话外的预览不能被强行“拒绝”。|
|05 §2 多选/空白处右键|Graph:1430 的右键属于具体节点；Canvas:1229–1241 已有选择全部、清空、组合，1242–1251 已有图例和缩放。|两处新上下文入口均可复用原动作；不改选择/持久化。|
|05 §2 缩放胶囊|Dock:94–119 的右下百分比左击和右击都打开同一动作表，含放大、缩小、重置、显示全部，以及 **精细缩放…** 打开系统 Slider；50be 时也有 fineZoom。|05 表仅 4 项，第五项须指明去处，不能静默删除精细缩放。|
|05 §2 程序页/标签|Canvas:885–888 管理自定义节点；Libraries:117–135 标签筛选及清空已存在；SharedLibraryBrowser:1290、1804–1811 的标签查询/整理删除字典标签不同于 SharedLibraryTagEditor:93–96 对资产加/去标签。|附录“从筛选移除删除标签”与按钮实际位置有偏差。迁移须分清删除共享标签和解除所选条目标签归属。|
|05 §2 运行条与表单|Canvas:1397–1424、1551–1576 显示上下文有效的运行、待决调用和记录；WorkflowControlForms:522–603、WorkflowDataForms、WorkflowToolPanel 按当前端口/类型/版本显示选择。|保留现成动作、进行中的任务/守卫，选择器不参与对象菜单重组。|
|05 §3 导航工作流|Canvas:3633–3658 与 02 §6 共用 commands，切图、新建/模板、保存、接口、目标文件夹、文稿已有；另有状态与 commands.retrySave 匹配的重试保存，生成于 Canvas:1267–1273。|名称与排序可统一。稿子未列条件式重试；不能只因“创作”也有而删了原位恢复机会。|
|06 §1 跨项目/本项目范围|Dual:1014–1035，Browser:608–629、1244–1258，完整资源库可看模型/组件/程序/工具/资产；项目资产侧栏的 collectedOnly 与所有资产走 onCollect、查询上下文和真实 scope。|书籍按钮打开无 canvasMode 的跨项目浏览器；其 allowsImport 只在有具体资源种类时开启。不可无条件给全部根打开资产写入。|
|06 §1 搜索/排序与标签|Browser:1193–1228、1244–1292、1609–1616、1890–1898，顶部只有一次 openSaveQuery；整理面板也根据同一查询/项目上下文调用 createSavedQuery。高级条件调用 word("advancedConditions")，包内 **baseline02.library.advancedConditions 中英均缺**。|设计并列“保存筛选条件…”“保存搜索…”；WorkbenchFeatureHelp.json:356 的 QUERY-SAVE 同时把“保存搜索…”和“保存当前筛选…”列为 aliases，不能当第二种用户行为。需确认一次同动作或给出真实不同意图。真实漏 key 登记为待新增。|
|06 §1 整理/撤销|Browser:1195–1210。库撤/重做是 SharedLibraryStore；项目收藏撤/重做还有 onCollect、insertionController 和 assetLibraryOwner，独立 Undo 历史。Dual:854–863 已移交真编辑能力到具名“创作与资料”。|三版未发现书籍库旧生成工具菜单。若“旧版创作工具…”要指现“创作与资料”，需确认；不复活已退役旧 UI。|
|06 §2 每项菜单|Browser:1437–1477。已可只读预览、详情、需外部复制时独立副本、按实际种类定位、可收藏资产时加入/移出、可添加时加画布。地点直达已在条目菜单；单项“更多 › 地点”仅在详情 1526–1529。编辑标签的批量入口和每标签加/去另在 1346–1361。|保留既有添加画布、批量标签和分类操作。按设计把编辑标签加入每一资产；标签查询不是修改。|
|06 §2 导出及“开始新对话”|Browser:630–642、727 供系统“导出所选”的具体动作；Dual:1360 导出、1385 外部应用打开副本。Dual.useLibraryEntry:1251 只对 .operation 的模型采取行为，其余显示详情；ChatWorkbenchView:2858 为拖入资产到指定现有会话；ChatMessageView:52 的 chat.empty 是空历史标题。|库对象“导出…”可从同一 service 传菜单目标。三版均未找到“以此资产开始新会话”的现有动作；不能把拖进现有会话或创建空白会话当作已具备。|
|06 §3.1 模型详情真实菜单|Model:432–446，定位（目录可用）、unregister（已登记且无租约）、清理可重建文件（受管 ACE 配方且无使用/活动）、deleteResource（受管文件未删除且可删除）。Model:692–710、ModelLibraryModel:1044–1054 将 unregister、deleteOwnedCopy 分开。|三版仅两个移除动作。unregister 保留记录并撤销自动加入；deleteOwnedCopy 删除被管理的准确安装文件并维护记录。WorkbenchFeatureHelp.json:820、846 的 aliases 列出“从模型库移除，保留文件”“删除此副本…”；其正式名称分别是现有 unregister 和 delete，两别称并不代表另两个动作。|
|06 §3.1 记录、文件及后果|DWorkbench/Models/ModelLibrary:1151–1173 的另一 remove(id) 对外部源删除记录同时移除关联下载，对受管源进入 performRemoval 删除文件；1946–1963 的 unregister 只撤可选性；2471 起 deleteOwnedCopy 有归属/租约/子依赖/删除意图保护。|不能把 remove(id) 无条件用于“移除记录保留文件”，亦不能把同一删除操作包装成两种不同破坏后果。四行需裁定真实适用范围。|
|06 §3.2 下载|Model:573–617 非恒定“暂停/继续 · 取消”：准备可取消，下载/校验/保存可暂停，失败/暂停/取消时视队列与重试时间可继续，完成可看文件。⋯ 有终止任务保留暂存、未试排队的上/下移、查看错误、重新下载、看对应资源、删除任务/记录。|设计 06 未列这些动作；保留每项、实际顺序/位置待确认。重新下载与继续/重试的后果不同。|
|06 §3.2 凭据及清理|Model:502–521、527–535 的失败/将重试任务在详情提供凭据、请求/检查访问和下载后只重试添加；621–642 中清理部分文件是删除这条任务时可勾选的附加后果；清理/丢弃枚举存在并不证明另有独立按钮。|稿称直接“清理部分文件…”容易被读为保留下载记录；现有 deleteTask 会删除记录。需要确定是否继续打开现有确认与动作，不能新造未授权行为。|
|06 §4 设置、创作与资料|WorkbenchSettingsView 当前选择器保持；Dual:854–863 跟随项目/所有者打开 ProjectDocumentsView。|该面板内部按本任务非目标保留。|

##### 快速生成、单次逐项

| 位置 | 实际动作、条件及依据 |
|---|---|
| 图像、视频、音频的作品 | Quick/QuickGenerationView.swift:294–310 给 QuickResultToolbar.swift:80–110 注入 detailRun=run、export(reference)、onResultToCanvas(reference)、saveResult(reference,from:.toolbar)、quick.retryAttempt(run.id)。五项已按详情｜重新生成｜收藏、工作流、导出共用。这已替代旧附录中音频三项。图像才有缩放；同一 run 的详情可能含多个候选，勿称重跑单个输出文件。Quick:800–825 取当前媒体且无详情窗口时提供菜单栏导出；DApp.swift:210 的 ⇧⌘E 保留。 |
| 右栏各结果 | Quick:462–490，图、视频用网格，音频用列表，点击仅设 selectedResults；缺对象右键。对非选中缩略图不能套 .toolbar 的保存闭包，Quick:547–579 要求 selectedMedia==reference；新入口须捕获点击的 reference、run 和所属项目，将确认仍有效的对象交同一保存方法。对未选结果导出也不可改用菜单栏的“当前选中结果”。 |
| 历史行 | Quick:499–513 仅设置 detailRun，无右键。DWorkbench/Quick/QuickGeneration.swift:311、525–530：可重跑限 failed/cancelled/interrupted/partial、允许提交/已加载/空闲、无待保存/保存失败，冻结草稿仍合法；提交 previous.draft，attempts=1，reuse 原参数/种子，新 run 标记 retryOf。原状态及结果保留。正常已成功的 run、停止后的保存重试不归该动作。 |
| 模型块、音频恢复 | WorkbenchModelCard.swift:45–52 更换→详情→extraRows；Quick:191–226 需要有定义，否则按钮直接选择型号。“以前的创作”只在有其他音频草稿时显示，选择后 resumeAudioDraft。Quick:214（音频模型块）、716（旧复杂结果详情）、QuickAudioViews:312–320（恢复）均传 draft 给 onSettingsToCanvas；作品工具条另传 result reference。DWorkbench/Quick/QuickAudioPresentation.swift:11–17：音频无简化表单、已有显式 inputs/dataConfiguration 或 ACE 非 generate 时需工作流。特殊恢复不更改精度/清空输入，不能改成带结果。 |
| ＋与材料右键 | QuickMaterialComposer:131–175、438 起。单输入平铺，多输入以 portTitle 分子菜单。导入/粘贴传指定 port、draft；openLibrary() 无参，DualWorkbenchView:1186 打开通用资产库，useLibraryEntry:1251 只接确切型号 operation，非模型转详情。材料上移/下移、移除与清空沿已有保序、可编辑和目标身份条件。refinement.quick.openLibrary 未找到当前 Quick Swift 消费。 |
| 单次文字 | Quick:271–285 的标题和 runCard；DualWorkbenchView:384–411 的外部新对话捕真实临时或项目 owner，要求目标已加载且无保存、关闭、切换问题，成功即回 chat。Dual:1663–73 单次⋯仅“切回对话”；聊天⋯才有开/结束临时。不要将媒体作品工具条强加给单次。 |

##### 对话逐项

| 位置 | 实际动作、路由与保护 |
|---|---|
| 外部、⋯、消息右键 | ChatWorkbenchView:1906–2054 建 captured target 和命令；ChatMessageTools:58–89（organize／primaryIDs）；ChatWorkbenchView:2108 的右键与 ChatMessageTools:190 的⋯共用 organized 菜单；右键在 native selection 后面，保留系统文本选区优先。外部用户 copy/edit，助手 copy/new-candidate/speak，compact 只有 copy。当前 organized 菜单不列 copy，04 要补。 |
| 两个“重新生成”资源键 | chat.regenerate 和 chat.newCandidate 两个精确键库存中分别为“重新生成 / Regenerate”与“重新生成 / Generate another answer”，生产 Swift 没有找到消费这两个键的 label/newLabel/直接引用。真正外部箭头/菜单/右键都取 chat.clarity.regenerate，指向同一个 new-candidate 闭包。用户消息“生成回复”复用 ChatController.regenerate(userID,sessionID:)，中文应按对象分别保留。ChatController:1501–1521 以当前配置/系统规则、原用户消息/附件/片段和父级路径重新构造并换未用种子，不清草稿。 |
| 按原设置再生成 | chat.clarity.reproduce（ChatWorkbenchView:1965）、chat.config.reproduce（ChatConfigurationPanels:362）调用 ChatController.reproduce:1560–1582；从 attempt 读取原 node/seed、messagesJSON、inputs、memoryUses、systemPrompt、outputFormat，创建有 replayedAttemptID 的新记录。检查归档、删除、并发/保存、原 user 及可解析的 seed。与当前配置重新生成严格不同；Quick 的原设置再生共用标签，独立门禁保持。 |
| 助手/用户具体动作 | ChatWorkbenchView:1928–2052：sources 开来源；details 只读；raw→查看/复制需 attempt；compare 需 attempt；候选 siblings>1、修订存在才列文本版本；编辑/采用受 canAdopt；收藏按消息ID；fork 从指定 leaf 新建；quote 仅非运行/保存；context 仅 canExclude；朗读需空闲；artifact/save/workflow 需 selectedAnswer，分别开可编辑成果、保存资产、保存后带回答；用户 edit 区分忙、删除、保存。五个漏行实际都被 ChatMessageTools:67–74 纳入菜单。inspect 在消息生成器 :1963 构建却没被 organize 投入菜单；真正已可达在来源页 :1681，别写成菜单上被删。 |
| 对话行 | ChatWorkbenchView:1861–1904。rename、pin/unpin、tags、organization；有 selectedLeafID 才有 copyPath、Markdown/plain/HTML；非临时且非 busy 才可备份；归档与删除相互独立，各自翻转一个事实 (ChatController:916–928)。每行现有⋯，无行右键，移交时使用被点会话。 |
| 筛选／导入 | ChatWorkbenchView:1047–1065 的 favoritesOnly、动态标签、showArchived/showDeleted、导入；ChatContextSessionList.visible:129–137 独立等值过滤。点导入需 !filePanelBusy/已加载/无保存失败，并核对原 owner。ChatWorkbenchView:2911 打开系统面板、单文件限字节读取、进入预览再确认导入；不能为标题和文件菜单另写一个绕开预览的路由。 |
| 预设／回答规则 | ChatWorkbenchView:2257–2297 清空及默认规则、按原 UUID 应用预设（未归档/删除、无保存失败）、管理入口 openSettings("defaults")。ChatConfigurationPanels:175–210 含编辑、复制、删除与整组导入导出，新建在管理面板；保留部分保存/关闭保护和自定义名称。 |
| 检索资料及输入附件 | ChatKnowledgePanel:58–69：quoteSource(.document)、preview(reference)，非个人且非临时才能复制到个人，移除动作按 owner 只显示其一。个人资料复制到普通项目另有入口。ChatWorkbenchView:2606–2623 选择文件、项目资产选择、粘贴附件、OCR 勾选，按 owner、filePanelBusy、归档/删除校验。不要把从检索列表移除改成删原件。 |
| 左右六个标签 | ChatWorkbenchView:921–936、978–1006 左“设置 / Settings”“素材 / Assets”“工具 / Tools”；素材先放资产导入、全部库、当前附件/OCR，再接 ChatKnowledgePanel 的个人/项目知识资料、检索和引用。右 :1696–1755“对话 / Chats”“结果 / Results”“来源 / Sources”。结果含手动创建/编辑的成果与已有回答输出，来源含回答出处与请求检查。ID 虽有 TAB-CHAT-LEFT-CHATS，对话列表在右，无需改标识或搬页。详见上方裁定。 |

菜单高亮的定向对照位于 WorkbenchPopup.swift。AX 激活父行进入 activate（约第 378 行），同一文件的 hover 路径（约第 367 行）先更新 focus。后续用方向键移到父第二行，再以 AX 按父第一行，分别验两行高亮、实际子菜单和返回父层后的键盘操作。现有测试宿主未得到方法级结论的记录仍按 GLASS r1.9 保留。

</details>

复核脚本、源引用索引和校验结果在 D-Development/AgentTrials/D-UI-MENU-01/run-20261202-wp0/。GLASS 视觉确认并合入、此清单与上述取舍获确认后，再开始 WP1。

<a id="menu-stop-a-rulings"></a>
### 停点 A 裁定 · 2026-12-02 · 设计方，两项经用户确认

WP0 的核对与改动清单已收到并逐项审阅，可以按下面的裁定进入 WP1。设计稿已按这些裁定改为 r2（`docs/design/D-UI-MENU-01/`，修订记录见 README）。下表中“设计稿”一列指 r2 的位置。

**用户确认的两项**

1. 跨项目库窗口定名为“**资源库 / Library**”（`common.term.library`）。项目内收藏仍叫“项目资产库”。
2. 面板材质的默认值统一为玻璃。这一项不在本任务做，见 `D-UI-GLASS-DIAG-02`。

**影响用户操作的差异（清单上半部“请在 WP1 前裁定”）**

| 对象 | 裁定 | 设计稿 |
|---|---|---|
| 跨项目库与对话栏 | 窗口叫“资源库”。对话左边栏“素材”改名“附件与资料 / Attachments and References”，右边栏“结果”与“来源”不变；不拆页，不新增标签。检索文档那一段的小标题用“资料 / References” | `04` §6、`07` §3 |
| 快速生成输入 ＋ | 现有动作只打开资源库窗口，名字按实际写“打开资源库 / Open Library”（`common.action.openLibrary`），不加省略号；多输入时放在各输入子菜单之外，单独一组。“从资源库选择…”作废，那个新增共用键不建 | `03` §5、`07` §2 |
| 快速生成结果与历史 | 结果 ⋯ 与工具条的“结果详情”改为“生成详情 / Generation Details”（`common.action.generationDetails`）；历史行写“详情”。“按原设置重新生成”的准入范围沿用现有代码，不满足时置灰并写原因（`03` §1 给出文字）。缩略图和历史行的右键先选中再弹菜单，复用工具条的方法，不另写目标捕获 | `01` §1.2、`03` §1–2 |
| 对话两种重新生成 | 保留两个动作：“重新生成”（当前设置、新种子，外面 / ⋯ / 右键同一个）与“按原设置重新生成”（原尝试、原种子）。活跃 key `chat.clarity.regenerate` 迁到 `common.action.regenerate`；`chat.regenerate`、`chat.newCandidate` 按 `08` §5 的无调用规则处理 | `04` §1、`07` §2 |
| 对话漏列的动作 | 全部补上，位置见 `04` §1：采用部分回答、保存结构化字段…、朗读中的暂停 / 继续 / 停止（去掉“当前”）、预设的复制与删除（留在管理弹窗） | `04` §1、§5 |
| 对话恢复、导入、移交 | 两种恢复都保留，“从归档恢复 / 从已删除恢复”，放在不红的“恢复”组。导入用现有动作和守卫；单次生成模式下不出现（与现状同），菜单栏在非对话界面置灰并写原因。`chat.useWorkflow` 拆成两个 key：消息菜单“带回答到工作流”，可编辑结果“带结果到工作流” | `04` §3–4、§7，`02` §2 |
| 节点与画布 | “查看内部”只给自定义节点。候选详情窗口进“候选 ›”第一组，叫“候选详情”。缩放胶囊加“精细缩放…”。导航胶囊工作流菜单保留条件式“重试保存” | `05` §1–3 |
| 资源库筛选与资产 | “保存筛选条件…”“保存搜索…”合为一项“保存筛选条件…”。新增 `library.filter.advancedConditions`（“高级条件… / Advanced Conditions…”）并改调用处。资产 ⋯ 删去“开始新对话”，补上“添加到画布”；顶部 ⋯ 删去“旧版创作工具…”。“导入资产…”沿用现有条件，“全部”视图里不出现 | `06` §1–2 |
| 模型移除与下载 | 模型只有两个移除动作，平铺：“从可选列表移除”（`unregister`）和“删除模型文件…”（`deleteOwnedCopy`），都红色；不用通用 `remove(id)`。功能指南里的两个别名指向这两项。下载任务保留全部现有动作，按五组排序，名字沿用现有文字；“清理部分文件”仍是删除确认里的勾选项 | `06` §3 |
| 菜单栏“创作” | 暂停 / 继续 / 停止的标题和条件沿用现有代码，不改成固定文字 | `02` §5 |

**清单中 245 行“〔待核〕”的处理规则**

| 情况 | 行数（约） | 裁定 |
|---|---:|---|
| 只因库名待定 | 23 | 按候选文字落实（“资源库”）。快速生成导入的几条场景提示，候选里的“原目标项目”改为“原项目”，例如“输入已改变；导入的资产已保留在原项目中，当前草稿未覆盖。”英文用 original project |
| 只定位到语言包、消费者未证 | 160 | 文字按清单改（万一有动态调用，显示也是对的）。删除只按 `08` §5 新增的“无调用 key 的删除”规则：脚本认得全部取字方式后仍报告没有引用的才删；其余列入例外名单，原因写“消费者未证”。删除与保留的条数写进验收记录 |
| 业务层也持有的旧 key | 约 30 | 按 `08` §1 新增的“业务层也读的 key”规则：只作显示的，改文字、不改名；保存、比较或拼接的，保持原样并列入例外。WP1 开工前逐个核，结果写进 `note` |
| 例外或保留 | 53 | 同意清单里的理由，全部进例外名单（如“来源 / Source”、“资源”指系统资源、模型节点的“输出”）。下面单列的几条除外 |
| 写法修正、同文大小写组 | 约 90 | 同意清单的判定：命令用标题式大写，字段和说明用句子式 |
| 规范预留词 | 2 | “资料 / References”用于对话左边栏检索文档的小标题；单数“对话 / Conversation”只在确有消费者时引入，列表标签仍用复数 Conversations |

**单列的几条**

| key | 裁定 |
|---|---|
| `project.failure.temporarySessionBackupRequiresExplicitSave`、`project.failure.temporarySessionExcludedFromBackup`、`state.failure.temporarySessionSwitching`、`project.failure.sessionPackageStorageBudgetExceeded` | 用户看得到的文字按术语表改：“临时会话”→“临时对话”，“会话包”→“对话数据”，“成果”→“结果”，英文 session → conversation。例：“临时对话不进入常规备份；请另行保存需要的结果。”“对话数据超出现有存储上限；原对话未改变。”key 不改名；若业务层比较这些文字，保持原样并列入例外 |
| `workflow.example.textPromptInput` | 内置示例节点名改为“文字描述输入 / Text Prompt Input”，只影响新插入的示例；用户已有的节点标题不动 |
| `workflow.dock.run` | 节点工作流里的按钮仍写“运行…”（打开计划，`01` §2.2：工作流用“运行”），动态取标题的方式不变，不改成“开始生成” |
| `workflow.dock.fineZoom` | 菜单项写“精细缩放… / Fine Zoom…” |
| `chat.exportMarkdown` | 只在“导出为 ›”子菜单里显示“Markdown…”，为它新增 `chat.export.markdown`；纯文本、HTML 同理。原 key 在其他表单里保持“导出 Markdown…” |
| `baseline02.ui.label.importAction` | 只有快速生成输入 ＋ 用“导入文件…”，为它新增 `quick.input.importFiles`；共用 key 仍是“导入…” |
| `quick.textWorkspace.newConversation` | 命令改用 `common.action.newConversation`；新对话的默认标题仍用原 key，两者文字相同但不合并 |
| `chat.empty` | 空对话页的标题，与资产菜单无关，保持“开始新对话 / Start a Conversation” |
| `chat.clarity.technical`、`chat.assistancePanel.technicalDetails`、`chat.conversationImportSheet.details` | 都改为“技术信息 / Technical Information”（术语表不再用“技术详情”） |
| `command.asset.export`、`layoutInteraction.legacy` | 无调用，按 `08` §5 处理 |
| `consistency.MODELS-DELETE`、`consistency.MODELS-UNREGISTER`、`modelManagement.cleanupPartial` | 见上表“模型移除与下载” |

**数值范围**：14 个中文、13 个英文的“...”都是闭区间，按 `01` §2.5 新增规则改为“–”；任一端为负数时用“至 / to”。

**记入 1.0 之后的候选**（不在本任务做）：从资源库选择后直接填进输入；已成功的生成也能按原设置重新生成。

**菜单高亮不同步**：WP0 的定向对照已定位到 `WorkbenchPopup.swift` 的 activate 与 hover 两条路径，按“已知问题”在本任务修正。

### r2 施工基线

用户已接纳 GLASS-01。远端 main 由 `babf027c8d21e63148c51be2b30815300c530721` 快进至 `e31b16a257259abc63bdf5860b33d33fcd4ccfd5`，已读回。此提交为 WP1 的 source_base。施工从同线后继 `3a76d6af7cffe825806a879bb82f06ecbd851666` 接续。
