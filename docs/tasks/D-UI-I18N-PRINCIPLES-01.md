# D-UI-I18N-PRINCIPLES-01：所有界面文字走统一语言包（阶段 1）

规格草案 r3（2026-11-30，阶段 1；B7 用词已定）。Lead 冻结前可修订；冻结后变更由 Lead 明确修订。稳定规则见[协作规程](../MULTI_AGENT_WORKFLOW.zh-CN.md)，产品原则见[产品原则](../PRODUCT_PRINCIPLES.zh-CN.md)。

## 规格

### 身份与基线

- task_id：D-UI-I18N-PRINCIPLES-01；spec_revision：r3。
- source_base：`main` `69156f7`（D-UI-CONSOLIDATED-01 文本 1–20 记录之后）。开工前核对实际 HEAD，若 main 已前进，先重跑 `scripts/check-ui-consistency.py --report` 并报告新基线，再开工。
- 不要使用 `codex/inference-foundation` 等旧分支作为基线。

### 目标（用户可观察）

1. 英文界面里不再出现中文：报错、状态、模型说明、按钮都来自语言包；以后加日语只需新增语言包文件，不改代码。
2. 同一个操作在四种快速生成里用同一句文字，同一概念只有一个叫法。

### 非目标

- 不合并节点。不同模型、不同精度、不同功能保持为不同节点（用户确认的设计要求），节点 operationID 不变，已保存流程无需迁移。
- 不改布局和视觉，不做文案风格改写（阶段 2、3）；本批只在迁移需要时调整措辞。
- 不处理节点语义和模型信息结构化（原 B1–B6：节点功能标题、蒸馏/精度字段、预设与能力区块数据化、设备显示），留到阶段 4。
- 不新增 GPU 实现，不改模型版本、文件清单、完整性校验和 Wan 转换流程（这些按模型写死是有意的）。
- 不为没有实测或来源的模型编造预设、蒸馏方式或设备信息；未知写“未记录”。

### 用户确认的设计要求

- 节点 = 某个模型（含精度）的某项功能；不同模型、精度、功能是不同节点（阶段 4 再重新划分，本批不动）。
- 模型技术细节可以不在最上层，但用户必须一步就能确定：用途、参数量、精度、是否蒸馏、执行设备。
- 英文随 1.0 发布，之后加日语。用户输入的文字、用户自定义的节点和流程名称不翻译。

## A. 翻译机制

现状：服务层直接产生中文句子（`WorkflowIssue("…")`），界面再用整句中文到对照表里反查 key；找不到就显示中文原句。

| 项 | 内容 | 位置 | 完成标准 |
|---|---|---|---|
| A1 | 服务层用户可见的错误和状态改为“稳定 code + 参数”，界面按 code 查语言包，用 `{name}` 占位符填参数 | `DWorkbench` 全部、`UI` 中构造 `WorkflowIssue` 处；可按区域（Chat、Workflow、Models、Audio、Video…）分多个 PR | `issues_without_code` 归零；只用于日志、用户看不到的文字须带标注并从统计中排除 |
| A2 | 删除整句反查表：`WorkbenchOwnedIssue.keys`、`ChatErrorText`（含其写死在 Swift 里的英文）、`ModelNodeOwnedCopy`、`ModelNodeUILocalization.precisionKeys`。模型说明改为在模型数据里存 key | 同左 | `reverse_lookup_entries` 归零，文件删除或只剩按 code 查找 |
| A3 | 197 个由中文 SHA-256 前 12 位生成的 key 改为有含义的 key（如 `quick.action.generate`） | `zh-Hans.json`、`en.json`、调用处 | `hashed_keys` 归零 |
| A4 | “原始诊断”折叠项改为显示 code 和参数，不再显示中文原句 | `WorkbenchIssueText` 及 55 处调用 | 英文界面错误详情无中文 |
| A5 | 证明“加语言只加文件”：测试用 `ja` 夹具包（不随 App 发布）覆盖全部 key，App 在该语言下启动无缺键 | 测试 | 新增测试通过；不需改业务代码 |
| A6 | 拆开一句里同时写中英文的字符串（如 `"Output budgets must be positive integers / 输出预算须为正整数。"`），各语言只显示自己的一句 | 源码与语言包共 62 处 | `bilingual_strings` 归零 |
| A7 | 视图和状态里没走语言包的中文字面量移入语言包 | `UI/Views`、`UI/State`、`UI/Support` | `raw_ui_chinese` 归零 |
| A8 | 应用自己生成的默认名字走语言包：结果/作品的默认标题（README 截图里中文界面的图像结果叫“Generate Images”）、自带示例流程和示例节点名。先查清这些名字哪些是应用生成的、哪些是用户输入的，只处理前者；用户改过的名字不动 | 默认命名处、`WorkflowLanguageExamples` 等示例来源 | 中文界面新建项目和示例里没有英文默认名，英文界面里没有中文默认名 |

迁移期间可以暂留反查表作过渡，但不得新增条目；每迁完一类就删除一类。

## B7. 同一操作用同一句文字

声音的快速生成另有一套文字：生成音频、停止生成、选择音频生成模型、生成设置、音频资产、生成记录，同一个按钮有两个 key；结果卡和结果详情对声音单独隐藏（`QuickGenerationView.swift` 里约 20 处 `category == .audio` 分支，`audioText(...)`）。

要求：同一概念共用一个 key，声音只在确有差别时追加说明；隐藏结果卡/详情的分支逐一说明理由，没有理由的去掉。只统一文字和 key，不改布局。

同一概念的不同叫法按下表统一，并据此新建 `docs/UI_GLOSSARY.zh-CN.md`（阶段 2 会在此基础上扩充和润色措辞；本批只求“一个概念一个 key、一个叫法”）：

| 概念 | 中文 | English | 取代 |
|---|---|---|---|
| 主操作按钮 | 生成 | Generate | 生成音频 / Generate audio |
| 停止生成 | 停止 | Stop | 停止生成 |
| 选择模型 | 选择模型… | Choose Model… | 选择音频生成模型 |
| 左栏 | 设置 | Settings | 生成设置 / Generation settings |
| 右栏：本次产出 | 结果 | Results | 音频资产 / Audio assets |
| 右栏：过去的产出 | 历史 | History | 生成记录 / Generation history |
| 一次生成几个 | 生成数量 | Number of results | 独立尝试 / Independent attempts |
| 快速生成里的主文字框 | 描述 | Prompt | 后备提示 / Fallback Prompt、提示、音乐描述 |
| 节点里“提示端口未连接时使用的文字” | 备用描述 | Fallback prompt | 后备提示（只在节点画布里用，快速生成不得借用此标签） |

快速生成目前直接借用节点字段的标签（因此出现“后备提示”）。改为快速生成使用自己的 key，节点字段保留节点语境下的标签。

## 护栏（本批一并交付）

- `scripts/check-ui-consistency.py` 与 `scripts/ui-consistency-baseline.json`：在 `test-workbench.sh` 开头运行；任何计数超过基线即失败。每个 PR 结束时运行 `--lower-baseline` 调低基线并提交。
- `AGENTS.md` 增加规则：修一个问题前，先列出同类的全部成员（全部模型、全部模态、全部节点、全部语言），在 PR 描述里逐一打勾；新增模型或节点时，按同一清单补齐功能标题、模型 · 精度、参数量、蒸馏、设备、能力与边界。
- 新增文字一律先进语言包再引用；禁止新增按原句反查的对照表、哈希 key、一句双语字符串。

## 阅读

- 必读：`PRODUCT_PRINCIPLES.zh-CN.md`、`Localization/UILanguageStore.swift`、`Localization/WorkbenchOwnedIssue.swift`、`Views/Chat/ChatErrorText.swift`、`Localization/ModelNodeOwnedCopy.swift`。
- 本批不涉及节点划分；发现“通用规则只落实在个例上”的地方只记录，留给阶段 4。

## 验收

1. `python3 scripts/check-ui-consistency.py` 通过，且基线为：`raw_ui_chinese`、`issues_without_code`、`reverse_lookup_entries`、`hashed_keys`、`bilingual_strings`、`pack_problems` 均为 0；`specialized_branches` 不增加。
2. 语言包结构测试：所有语言包 key 集合相同、占位符一致、非中文包不含中文；`ja` 夹具测试通过。
3. 普通 App（Release）英文界面截图：项目入口、四种快速生成、对话、样例画布、功能库、模型库、设置、至少 5 种真实触发的错误提示。截图中除用户输入外无中文。中文界面同组截图对照。
4. 已保存项目和流程冷开后内容不变；operationID 不变。
5. 未亲测的错误路径按组件测试核对，记录中分开写，不称“全部亲测”。

## 2026-11-30 串行迁移进度（未完成验收）

- 已迁 Chat、Workflow、Models 的稳定错误身份及参数；本批补 Project/State/Quick，保留原始记录、类型分流、项目与请求归属。
- 模型复核补齐命令入口、嵌套原因及主失败/保存失败分别呈现；Quick 不再按错误文字相等选择显示来源。运行/保存/中断记录新增可选展示字段，旧记录缺字段仍可读。
- 本批组件：Quick 38 项、模型/导入 UI 40 项、项目状态/就绪/Quick 79 项、语言 20 项通过。普通 App、双语截图及 ja 启动仍待最终候选；未重跑模型。
- 现行计数：raw UI 304、无 code 中文 issue 46、反查 225、哈希 key 0、双语句 60、语言包问题 0；专用分支 13 未增加。剩余 Audio/Video/Text、UI 消费和默认命名继续。
- 原始检查：`D-Development/AgentTrials/D-UI-CONSOLIDATED-01/run-20261130-ui-i18n-principles/{quick-model-followup-tests,project-state-tests}.log`。这是增量组件证据，不是阶段完成或用户接纳。

### Audio / Video / Text 增量

- 原有媒体与文稿错误保留类型及原始诊断，新增稳定 code/参数；录音停止、CAF 关闭与同步的多个原因按原顺序保留，先完成清理再回调的边界不变。Quick 候选逐项显示其具体失败，不以计数摘要遮住原因；项目命名、音高选择和音频播放消费者补齐参数。
- 组件：首轮 10 项 UI 导入、64 项录音/项目音频/视频/归档通过；补充语言 21 项、文稿/资料/录音 65 项中的 64 项通过，1 项旧错误等值断言更新为新元数据后定向复验通过。最后语言 21 项、项目音频/媒体 29 项通过。新增检查包括旧 InferenceFailure JSON 冷读、多原因双语呈现、麦克风拒绝零录音文件、同步成功不误报。两次错误测试预期及修正保存在日志，未改生产保护来迁就测试。
- 证据：本轮目录 `media-tests.log`、`media-metadata-tests-fixed.log`、`text-draft-metadata-recheck.log`、`media-final-check.log`。普通 App 尚未验；当前 raw UI 298，其余待迁移项继续，不称阶段完成。

### Project 文件错误增量

- 项目打开、保存、导入/导出和文件位置的自有错误新增稳定原因及参数；原始错误类型、文件事务、发布后保留结果和备份分支不变。文件详情显示原因与参数，不反查原句。
- 同批修复复核指出的文稿流异常元数据漏传，以及视频/文字文件 errno 漏传；新增真实缺失小文件、流异常与终态一致性、双语项目/备份错误反例。
- `project-error-tests.log`：语言及文件呈现 UI 定向测试、102 项项目/文稿/视频/位置测试通过。尚未完成整批普通 App 验收；剩余资料库及其他错误继续迁移。

### Library / Quick 复核增量

- 资料整理、旧标签与模型标签错误按类型投影 code/参数；启动读取错误及标签编辑消费者保留嵌套原因。原始文件、容量和未知字段保护不变。音乐时长/音符时刻是软件显示名称，改用明确字段原因；JSON 字段身份不翻译。
- Quick 历史详情恢复优先呈现冻结的低内存未执行事实，同时保留各候选的具体错误。
- `library-tests-fixed.log`：语言/资料库 UI 及 38 项资料库、音乐和低内存记录组件通过；前一次编译发现可选参数未解包，局部修正后通过。普通 App 尚未验。

### UI 消费与错误详情增量（尚未普通 App 验收）

- 删除剩余整句反查，UI 按稳定原因与参数显示；文件错误包装保留发布/同步阶段及底层原因，资料库和恢复项目入口不再缓存翻译后的错误。历史原始记录保留；没有稳定原因的旧错误只给通用摘要，不按中文原句猜分类。
- 视图/状态的剩余直写文字与双语串接回正式资源。实际模型卡测试按目录 key 的显示投影核对；共用加载方式字段按真实共用 key 核对，没有添加重复字段。
- `ui-errors-tests.log` 初次宽筛选暴露缺前台/媒体夹具的原生宿主检查及过时断言；它们不算通过。修正本批调用签名和有效断言后，`ui-display-tests-recheck.log` 的 59 项/8 组定向组件通过；未重跑无关 GPU。
- 静态六项文字计数均为 0，专用分支仍 13；这只代表当前护栏覆盖。继续检查类型错误、App 装配层、系统默认名称及示例，最终普通 App 双语/ja 文件发现仍未验。

### 图像与配方类型错误补齐

- 参考 PNG、图像编解码/参数及 PNG 配方保留原错误类型，补显式原因与参数。配方面板状态在呈现时取语言包；计算失败与后续保存失败分别保留，不以保存错误覆盖输入身份/清理失败。
- `image-error-tests.log`：23 项语言/类型显示与 67 项图像、PNG、配方和保存相关组件通过。静态六项仍零；不代表普通 App 全错误亲测。

### 默认名称与示例增量

- 新建项目文稿、生成/恢复候选、保留临时回答、粘贴附件、引用和内置示例由创建时语言提供名称；ProjectStore 在冷开恢复前取得名称，保存重试保留首次名称。旧记录、用户改名和存储路径不做迁移；示例端口、数据字段、operationID 保持。
- `creation-name-tests-fixed.log`：26 项 UI/语言、2 项模型组件通过；115 项工作台相关测试中 114 项通过，1 项音视频夹具因缺 `D_TEST_WORKBENCH_ROOT` 未执行，另行补正确夹具条件。新增双语创建、用户名称恰等于旧默认名、跨语言冷开和恢复仅一次检查通过。首次编译中的同名局部变量冲突已修正；不把编译失败删出证据。
- 六项语言检查仍为零；普通 App 与 ja 启动等待最终候选。
