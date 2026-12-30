# D-RC-05 · 1.0 修补与架构合流

2026-12-29。按交换仓当前指令逐项接收试用反馈，逐项回读分支。证据根为 D-REL-01/run-20261229-arch-tail/logs。下列受控检查均不代替普通应用试用。

## S46 · 2026.12.30-0935 桌面双包

1.0 构建源码 `eecd4a40a4746210850f2303643892e1516d37d9`，最后一笔产品逻辑 `55921699850acc5f8bdb6782757b8f189e1dc11b`。两包资源 `e760c4f2d21c4fe49f22d47430a0148480d171980bf4bfedd7784bf2beec32c2`，证据相对 D-REL-01/run-20261229-arch-tail。

| 包 | 标识 | 主程序 SHA-256 |
|---|---|---|
| candidates/clean/eecd4a40a4746210850f2303643892e1516d37d9/D.app | first-test.D.preview.rc01cleanvd23dd72b | f4f7582e53364a4cc4213a9cc940d673676035d5b3919e2d03b3e143e43e230a |
| candidates/qa/eecd4a40a4746210850f2303643892e1516d37d9/D.app | first-test.D.preview.archqaveecd4a40 | c920855955a420138029579d033f94d5da420e7d8970123e10ecc866459813c7 |

- 发现补充节点卡能读到名字，却把声明中有的精度和参数量显示成“未记录”。现在按节点、来源和修订取详细规格，没有详细规格时才使用声明明确提供的精度和精确计数。未公布的量仍显示未知。同源不同规格不能互借。a45-focus 中 22 + 8 项通过，含双语和异源反例。
- s45-whole 先出现 1 次凭据冷开锁冲突。旧对象置空与文件锁释放有时间差。测试迁入模型库测试目标，复用不重写索引的两秒锁释放检查，原断言和故障点保留。a46-credentials 首次因临时路径经过 /var 链接被拒，改用与打开库相同的规范路径。a46-credentials2 25 项通过。logs/s46-whole.log 共 2,925 项，2,882 通过、0 失败、43 跳过。涉及真实资源、挂载、原生交互等跳过项仍未计入通过。
- 旧测试项目 v19 的受控副本，正常开启、退出、重开，原清单另存且另 18 项未变，重开新清单一致。见 logs/s46-old.log、tests/s46-old-read.json。未在 0935 逐个重跑 24 种配置。两包的 23 份在供声明与 0545 的模型身份、引擎和请求结构一致，使用方式和路由按 S40 的分项证据继承。见 tests/model-matrix-eecd4a40.json、两包同目录 modules.json、prelaunch.json、D.xcarchive 及符号。403 行支持检查通过。
- 快盘两次打包前分别 60.71、62.69 GB。只退役独占、已结束且可重建的 DerivedData，逐次检查缓存归属、后继、打开文件、锁和两盘容量。见 logs/s45-*-exec.log、s46-storeend-exec.log、s46-finalcache-exec.log。旧商店演练归档没有开发提交字段，按二进制摘要、导出单、构建回执、标识和符号交叉复核。模型、应用和归档留在原处。tests/desktop-eecd4a40.json 记录桌面切换，0545 可回退。固定标识包未启动。

### T03 · 停止后首次点击

同一签名 QA，1280 × 820，简体中文，Qwen3.5-9B 4-bit 原位添加。三次新对话分别打开深度思考，问“用三句话给我讲一个关于灯塔的小故事”。停止后单击深度思考、选关、单击重新生成。每次只有两个回答版本。

| 停止方式 | 可见 / 保存思考字符数 | 停止调用至点菜单 | 点菜单至读到关 | 点重新生成至读到运行 | 新正文字符数 |
|---|---:|---:|---:|---:|---:|
| 鼠标 | 723 / 796 | 5.78 s | 0.42 s | 0.46 s | 113 |
| 辅助功能 | 721 / 759 | 5.39 s | 0.41 s | 0.47 s | 107 |
| 同一窗口连续鼠标操作 | 738 / 815 | 3.18 s | 0.55 s | 0.46 s | 101 |

前两次受输入空闲保护影响。第三次计时覆盖同一专属实例、窗口和中间无其他输入的连续操作，菜单调用本身含 0.44 秒检查和点击。采用单调时钟到首次读到状态，含自动化开销。停止后底部有说明和直接回答入口。三次均没有出现需要再点一次的现象，未测其他长度和系统负载，不据此关闭长历史查找问题。

按同一用户消息、不同尝试和不同回答身份重核。初版核对脚本误设两个回答标识相等，纠正后比对三个问题各两份历史页，停止时正文均为空，第二版都以 stop 结束。正常退出和重开后六份摘要一致，当前显示 2 / 2，模型仍已添加。证据见 review/1.0-0935.html、tests/s46-photos.json、tests/native-rc05.jsonl、tests/s46-live.json 和 s46-reopen.json。专属实例已退出。

## S40 · 2026.12.30-0545 桌面双包

1.0 产品源码 `b3218bb0f9791803fd0d5783775dc3cc790e53c8`，随包资源 `e760c4f2d21c4fe49f22d47430a0148480d171980bf4bfedd7784bf2beec32c2`。见[架构修补](D-ARCH-01.md#s40--10-接口与请求核对)。以下文件相对 D-REL-01/run-20261229-arch-tail。

| 包 | 隔离标识或沿用标识 | 主程序 SHA-256 |
|---|---|---|
| candidates/clean/b3218bb0f9791803fd0d5783775dc3cc790e53c8/D.app | first-test.D.preview.rc01cleanvd23dd72b | ae0d49608fd2962d5067aafbc9febce85266f0881f49dd3de19362d281f57db1 |
| candidates/qa/b3218bb0f9791803fd0d5783775dc3cc790e53c8/D.app | first-test.D.preview.archqavb3218bb0 | 0302e24e22e160d205407be02f3e10fce8d4333c2f6d3f2d8e6fdaeb84a6417f |

- 先在 b3218bb0 串行全测，logs/whole16.log 共 2,924 项，2,881 通过、0 失败、43 跳过，未把需前台或真实资源的跳过计成通过。两次打包前实测快盘分别为 60.13、61.25 GB。logs/s39-extcache-*、s39-rc1-*、s40-rc1-*、s40-finalcache-* 只退役已完成且无占用的专属编译缓存。store 旧归档不带开发身份，按构建与导出回执、包身份和程序摘要核对。
- logs/s40-qa.log、s40-clean.log、tests/desktop-b3218bb0.json 记录 Release、签名、沙盒、单一 arm64 和同版 Archive/dSYM。桌面「D 最新版」沿用固定标识，未启动；0328 双包保留。tests/model-matrix-b3218bb0.json 复核两个包内同一索引，25 个声明，23 个提供，逐项核任务、修订及参数与 0328 相同。支持检查 403 行，未撤供。历史表含交叉用途，不能计成 24 个不同安装全部同包实跑。
- 独立 QA 用受控旧项目的 19 个原始文件重建 v19 副本，验证实际打开路径，升级、正常退出、冷开，原项目清单备份逐字节相同，18 个其他文件不变。logs/s40-old.log、tests/s40-old-read.json、review/rc05-b3218bb0-older-*.png。未在该副本重跑推理。
- 旧版音频实机证据按 S29、S33 保留；Small SFX 仍缺相同权重。当前包未穷举模型、设备和播放组合。没有改 main。

### A12 · Qwen2.5 0.5B 4-bit 普通包

新 QA 通过文件面板直接使用原文件。模型 a5339a4131f135d0fdc6a5c8b5bbed2753bbe0f3，同一安装，常驻运行。review/1.0-0545.html 收录 11 张实图。tests/q05-40-first.json、q05-40-reopen.json、tests/native-rc05.jsonl 和 review/rc05-b3218bb0-q05-* 可重查。

| 操作 | 实际输入与结果 |
|---|---|
| 单次 | 12+13，温度 0.7、上限 4096，模型返回 5（1 token），正常结束、算错。自动化未聚焦直接写数值框曾显示 0 与 32，实际草稿没有提交这两个值。按请求记录为准，未认定普通键入也会失败。 |
| 键盘输入并确认 | 同题，温度 0、上限 32，落盘复核后请求，返回 12+13=25（8 token）。 |
| 带设置到工作流 | 第二次改问 12+14，两个节点分别在 (400, 100) 与 (400, 496)，运行第二个节点，保留 0/32，结果 12+14 = 26（9 token）。 |
| 停止和重开 | 停止长输出，保留 1441 个字符，未冒充完整答案；正常 ⌘Q 冷开核对四个文件摘要、模型安装、运行编号和坐标，模型就绪。退出专属实例。 |

## S37 · 2026.12.30-0328 回退包

产品源码 `c1697bb43eb9593cfee70f194722b8ee7986be69`，资源 `e760c4f2d21c4fe49f22d47430a0148480d171980bf4bfedd7784bf2beec32c2`。桌面「D 最新版」只切换链接，保留 0145 回退。以下路径相对 D-REL-01/run-20261229-arch-tail，每份同目录另有 D.xcarchive 和符号。

| 路径 | 标识 | 主程序 SHA-256 |
|---|---|---|
| candidates/clean/c1697bb43eb9593cfee70f194722b8ee7986be69/D.app | first-test.D.preview.rc01cleanvd23dd72b | 35a228b159bff649c9f9ac3e88124db29b1dfc5c7ba66d9a2bbe83006e7e00c9 |
| candidates/qa/c1697bb43eb9593cfee70f194722b8ee7986be69/D.app | first-test.D.preview.archqavc1697bb4 | 73ec13cc9a1fcc2516361b0fbc5e0490bc18befc463571bc414887af9aa13860 |

- 两次 Release 打包串行独占，包和归档均核签名、arm64、源、资源及 dSYM UUID。tests/desktop-c1697bb4.json、logs/s37-qa.log、s37-clean.log。固定标识包未启动。独立 QA 先冷开，再用还原至原始摘要的专用 v19 副本升级、正常退出、重开，v21 清单稳定，原清单完整备份，另 18 个原文件未变。见 logs/s37-old.log、tests/s37-old-read.json、review/rc05-c1697bb4-*.png。这项未重跑旧项目的推理。
- logs/whole15.log 全套 2,919 项，2,876 通过，0 失败，43 跳过。tests/model-matrix-c1697bb4.json 按两包内声明摘要核对，实际供应 23 条，任务、修订、参数与 0145 一致。矩阵按历史配置和新增用途分别列项，声明检查不算全部实机。Stable Audio 与歌声实操沿用下文 S33 等具名版本，仍缺 Small SFX 准确源。
- 退役本轮已替代的 c3c28b15、faf89e4c 隔离 QA 包和归档，符号、验收证据保留，实际可用 53.542 → 59.296 GB。另退役已完成的专用编译缓存，重复 CPU 夹具逐件校验归档，保留现用构建环境、模型与用户资料。两次打包前分别有 61.114 和 60.488 GB。详见 logs/s37-*retired*、tests/s37-fixture-history* 和 s38-fixture-history*。各次读数含同时发生的卷变化。

## S32 桌面双包 · 2026.12.29-2352

- 生产提交 `586807a7108baf4879dd7553b870fe77c6b12eb3`。引擎资源清单 `e760c4f2d21c4fe49f22d47430a0148480d171980bf4bfedd7784bf2beec32c2`。普通包与归档均为 Release，核签名、沙盒、符号、8 套引擎资源、支持清单和试验隔离。见 logs/s32-qa、s32-clean、publish32 和 tests/desktop-586807a7.json。本次两次打包串行独占。
- 桌面「D 最新版」指向 `candidates/clean/586807a7108baf4879dd7553b870fe77c6b12eb3/D.app`，沿用 `first-test.D.preview.rc01cleanvd23dd72b`，未替用户启动。另有 `candidates/qa/586807a7108baf4879dd7553b870fe77c6b12eb3/D.app`，标识 `first-test.D.preview.archqav586807a7`，全新容器独立冷开和正常退出。保留原桌面 faf89e4c。两份包和归档与证据均在 D-REL-01/run-20261229-arch-tail 下。
- logs/whole13.log 同一提交的全量入口 2,915 项，2,872 通过，失败 0，跳过 43，含需原生宿主和真实资源的项目。未把旧模型证据记作本包实测。

## S28 桌面双包 · 2026.12.29-2222

- 生产提交 `faf89e4cd7f4937484e4b2ec3c791f1823778301`。资源清单 `e760c4f2d21c4fe49f22d47430a0148480d171980bf4bfedd7784bf2beec32c2`。两包 Release，验证签名、沙盒、宿主、引擎、清单及试验隔离。13 个引擎、25 份声明、23 份提供，历史 20 项中已含 Small Music。
- 以 D-REL-01/run-20261229-arch-tail 为根。桌面「D 最新版」从 c3c28b15 原子切换到 `candidates/clean/faf89e4cd7f4937484e4b2ec3c791f1823778301/D.app`，标识 `first-test.D.preview.rc01cleanvd23dd72b`，未启动。旧包保留。主程序 SHA-256 `578984c5d58e730e9717b9016e84e8ae4d44648520f9f6efba5d1e90d4f1169f`。
- 隔离 `candidates/qa/faf89e4cd7f4937484e4b2ec3c791f1823778301/D.app`，标识 `first-test.D.preview.archqavfaf89e4c`。主程序 SHA-256 `e1d09872e3e8edc1b56dda4f201ace88f52fe4e944fd9d7ad34cfdfadfb1b8bf`。冷开生成独立工作区，1280 × 820，正常退出。两份 Archive 在各自同级。证据 logs/s28-qa1.log、logs/s28-clean1.log、tests/desktop-faf89e4c.json、review/rc05-faf89e4c-cold.png。
- 前一组双包 c3c28b15、1401。b63ae9e3 的 1944 单独测过音频变体、重绘、播放和导出，后续保存修补不在当时的包中。当前产品尚需核实音频输出接入容器后的实播、保存重开及长任务，其余见下表。

| 项 | 代码与证据 | 未验 |
|---|---|---|
| T08、T01、T02 | 17068957、0a2ecfd0。t08-before.log 留存 768 和思考设置反例，rc-first2.log 27 项通过 | 原生模板与模型 |
| T09 | b288df28。tool-model2.log 33 项通过。同一工具两次调用独立修改，保存重开核编译结果 | 实机 |
| 架构合流 | 按 2b9118e4 以 00ad6a56 保留两线历史。重算从严基线，保留 WorkflowPlanBinding 的调用地址和错误编号。merged-language.log | 合流后全量 |
| 能力倒查 | 2580d46a、5241d0dd 和当前。正式目录 20 项仍在。歌声两配方退出编译、Stable Audio 三规格的命令行受阻。曾有目录外文字常驻试验，现指令要求明确声明与目录，不能放过身份验证。 | 恢复及反例 |

## T19 · 歌声合成

迁移前登记。原目录 Engines/_host/Archive/Singing 下的旋律、中文歌词、显式读音、元音锚、CPU 与 MPS 两条配方、严格 JSON 和来源校验移至 Engines/audio.singing.qixuan/Sources，原 38 项测试移至 ComponentTests，另加旧请求双目录反例。模型声明在 Models/qixuan-2.7.0-bigvgan，两套根共 34 个文件。旧命令参数验证器仅作 9fee58c8 对照，双语材料保存在模型目录内。新入口 d-infer --request-file，旧记录的整条请求可用 --legacy-request。公共层按已编译声明和明确给出的根授权，不接受项目自产的授权。普通应用从未提供此操作，维持不供应。

- score-b1.log 留存 Swift 匹配语法错误，score-cpu1.log 暴露参数个数判断错误，改用精确键集合。score-b4.log 编译成功。score-test1.log 暴露临时根未指定，改用本次显式根，score-test2.log 中歌声 XCTest 11、Swift Testing 28 项通过，含取消排空、释放、旧记录还原和换根拒绝。
- 原始 6 秒乐句 SHA-256 为 a446b36f38e946f021b09bd72d428f52a25aa94f8735081489e5833760cf5aab。MPS 只改 profileID，同一旋律和发音。两次均为 8192 MiB 预算、真实声源与声码器、7/7 阶段、单声道 44.1 kHz、264600 帧、0 饱和样本。CPU 路线 38.591 秒，MPS 路线 28.083 秒，声学网络均为 ONNX CPU。原件前后摘要和文件身份不变。未试听。
- 对照 9fee58c8 保留的同乐句历史路径证据 D-SINGING-BACKEND-01/run-20260915T163855Z-render/lead/backend-real-baseline 与 D-SINGING-DEVICE-01/run-20260916T143605Z/lead/source-real。投影相对残差 CPU 0.034391→0.031585，MPS 0.037770→0.036056。历史实现不支持固定种子，不按音频字节相同判定。复用原检查器，仅证据写入根改为本轮；首次 CPU 指标报告因旧根保护拒写，复用同一输出复验。证据在本轮 tests/singing/{cpu/probe2,mps/probe1}/{process,metrics}.json，含原输入、进程状态与数值结果。历史二进制未重新执行。

### Stable Audio 3 开发入口

Small Music、Small SFX、Medium 均保留生成、变体和重绘。命令按声明及显式目录创建单次权限，普通应用仍不供应。仅 Small Music 有已实现的分层路线。增加声明与实际清单逐文件核对，三个规格沿用同仓同修订，不能用错清单。profiles-g1.log 校验 13 个引擎、25 个声明。profiles-t1.log 的 commandProfiles 两个参数各覆盖三种操作、错误清单拒绝、常驻估算、受控子进程与释放；未运行真实音频权重，独立参数导出探针按原环境条件跳过。

### T19 复核

独立复核发现输入根与失败报告交叠、旧命令预检与超时、旧 JSON 数字和未知字段、回执中无关默认参数等缺口。已改为有界无链接读取和目录句柄独占写，身份变化则拒写。旧记录复用乐句的严格解码。score-test3.log 39 项歌声与 6 项注册测试通过。doccheck1.log 用旧版真实请求和当前乐句各预检一次，均只有报告、没有推理；重叠、链接、超时为零、未知字段均拒绝且空目录无写入。真实生成在该收紧前验证，收紧后未重复合成。

### 支持清单

三个快照的历史目录并集 20 项，另加两个独立音频规格、歌声和两个未供应试验声明，合计 25 项。docs/model-support.tsv 的 382 行包含输入、参数、模式、配方和驻留方式。检查已接入 Xcode 构建前与工作台测试。support-negative.log 在临时副本实际删声明和删清单行均检出，工程语法通过。support-scores.log 复验声源、音频和注册。此检查不证明普通包的界面隔离或 20 项实机通过。

## 试用补充与模型来源

- 5901a569（T08、T10）在切换模型后保留旧设置，冲突时显式关闭思考。工作流数据、字段、人工输入、复核、工具、链接设置、资产说明等多行入口改用原生宿主。t10-compile.log 35 项通过，尚缺普通包各位置截图与六图运行。
- T18 在添加、下载、详情、关于各处提供同一责任说明。现行来源只列名称、原文与出处，下载令牌、网站准入、原文件检查独立保留。设置的随包第三方声明不动。两份商店文稿来自交换仓 2b9118e4。旧索引按原形读写 v1，当前收据用 v2。清单去除许可说明后逐字段与上一版核对，20 项档案的来源、安装、精度和文件身份不变。ltxsources.log 两份原文均为 21,399 字节，SHA-256 与随声明保存的原文一致。
- t18unit2.log 暴露新加入的同版本不同规格在反查时取了首条。现用声明自身编号区分工作流身份，执行与下载仍取真实版本。t18unit3.log 显示旧测试也拿第一项作为预期，改为检查每个同版本规格的编号、操作与唯一身份。t18unit4.log 40 项通过，含旧索引开关、旧收据和下载队列无联网恢复。g18py3.log 54 项、newdecl18.log 7 项及 song18py.log 16 项通过，套件有重叠。旧歌声请求保留历史字段，新请求只需声库和声码器材料身份，不由 D 判断用途。新旧声明测试不代表普通包验收。
- t18mlx.log 后端合同复验通过，XCTest 11 项，Swift Testing 分别 35 和 28 项。

### T13 直引号

t18unit3.log 的未围栏 JSON 在增量与最终解析时都发生了自动标点替换。渲染器改用原有解析选项关闭智能标点，保留原有弯引号，不改消息原文。punct.log 6 项通过，包括直引号、两个或三个连字符、连续点和原有弯引号逐字节对照。Vendor 来源摘要、补丁和升级步骤已同步。

## 侧栏、聊天和工作流试用反馈

| 项 | 处理与反例 | 证据边界 |
|---|---|---|
| T04–07、T15–T18 | d910ea60、ee974356。型号和精度取同一声明，旧分组位置迁移。侧栏不再依赖有无准备按钮才显示状态。可用性仍由实际安装复核。重新打开模型库不带回旧成功通知，许可原文包括模型依赖。 | cards2.log 发现 64 位摘要的离线命令包落入下载目录，改用声明区分。cards4.log、cards5.log 同时跑主线程界面测试时四组布局等候超时，cards6.log 单测 0.485 秒。cards7.log 依原前台套件串行 108+2+30 通过，scope4.log 93 项通过。 |
| T10 | a67db519。节点切换重建字段持有者，普通输入框显示空提示，不引入文件拖放。 | 需普通包逐处截图 |
| T11、T12、T14 | 7c1314ba、d9448835。底部按当前画布查找最近运行，工具标签在计算摘要前写入。检查器用工具定义还原端口显示名。结果节点一项铺满宽度，多项排网格，选择框只读辅助功能名。 | dock2.log 工作流与展示 20+34 通过，含同名画布和嵌套工具编译。实图待核 |
| T03 | de10d3bd。停止且尚未生成正文时，以一个可选择文本框显示完整原始思考，不再把未完成的内容按段落建富文本控件。已完成的回答和复制来源未调整。 | stop-probe1/2.log。合成 122,398 字节，单段主线程采样最大间隔 0.553 秒，1,800 段 2.059 秒，改成同一文本框 0.531 秒，换回多段 2.203 秒。此为宿主对照，未证明实际八秒延迟已消除。scope4.log 含 440 段逐字检查及真实流式宿主取消排空，推理为替身。 |

## 支持清单与开发入口

- 42ff104b 将支持检查从 382 行细化至 400 行，含准备步骤、版本、单一规格、装配方式。开发命令的参考图与采样参数按实际可用范围标记。support-v2.log 包括删行、删声明、改准备路径或规格、丢失产品依赖的反例。历史 5241d0dd 至本轮的 20 项固定安装、文件与工作流身份未变。更早 2580d46a 到该版有 D-DATA-01 获准去掉的三个 ACE Python 文件。
- 3bbf2f0a 在注册前排除仅供开发的引擎和模型，保留全量签名声明作审计。两个试验引擎的实现和注册仅在 Debug 可编译。八个开发用创作操作继续只在调试构建中注册。scope3.log 仅使用有完成标记的模型库与工作台测试，未把截尾的界面日志算整套成功，界面定向结果以 scope4.log 为准。

### 12 月 29 日 · 复核与并发回放

- `25bf08ca` 补 T03 保存中和部分结果两态的单一可选择原文控件，T12 单图不再限制为方框，T14 补输入和检查器名称。目录反例明确区分离线配方和可下载资源。第一次宿主从外层查不到原生文本标识，两态均失败。改为直接标识并核对实际 NSTextView 的全文、可选择性和唯一性。见 `logs/scope5.log`、`scope6.log`，修后 113 + 1 + 61 通过。普通窗口待核。
- 旧并发失败落在视频替身进度的 5 秒等待，以及 0° PDF 的 Vision 识别错误。对相同输入（SHA-256 `66ed8281e304c6bf53da5223febfae8e44e4c58c742304a7c1c57ed0737ef631`）记录实际 perform。三请求独立并发 0.124–0.170 秒，顺序 0.030–0.089 秒。混合大批运行时，同期识别 9.378–12.504 秒，备份取消及软件编码分别在 9.54、10.63 秒报错。进度等待最大调度间隙约 313 ms。本轮未再次触发历史识别错误，能证明并行负载显著干扰等待，不能认定所有失败同因。临时探针已撤。见 `logs/parallel1.log` 至 `parallel3.log`。
- 按占用资源分组，备份、同步识别及共用编码器的 9 个套件不再与其他套件争用线程。保留并发进度用例、套件内部并发、原有截止时间和断言，校验分组不漏关键用例。首次无参运行并发部分 264 + 1,532、独立部分 77 通过。随后探针发现缓存中运行时对象旧于契约，阻止链接。现在遇到同类增量构建时只在临时目录从源码生成匹配的运行时对象和模块，仍校验链接输入。六类随机声明、重开和坏索引均通过。见 `logs/whole1.log`、`random1.log`。前台套件分开记。

### 前台核对与首轮打包

工作台分段回放 `logs/whole1-ui.log` 汇总 2,889 项中 2,844 通过、3 失败、42 跳过。T11 修改后，新增节点不再改变未运行状态，旧测试不足以产生两种宽度。测试现在先运行真实的纯输入节点，再进未运行画布，保留增长、居中及记录按钮边距断言。另两项查出离线音频规格漏了操作显示文字，每语种补齐 32 项。独立窗口用例通过，两个本地化检查通过，见 `scope10.log`、`scope11.log`、`loc2.log`。较早 `scope8/9` 的宿主未输出完整统计，不计作整批通过。修复 `cacbbe1e`。

首次 QA 制作停在预制资源检查，原音频脚本不含本轮规格和文件身份核验。另查出发行构建会强求仅调试的进程引擎。正式资源要求继续对每个启用引擎完整核对来源和唯一归属，排除调试专属文件并拒绝夹带。见 `candidates/qa/cacbbe1e*/build-invoke.log` 和 `logs/pack-guard2.log`（48 项通过）。两套音频配置的源文件与引擎仍保留。

音频资源复核仅有执行脚本和对应清单两处变化。脚本新增规格校验和授权文件逐项比对，导入集合相同，236 个原测试文件的内容及清单一致。检查原资源身份及两边的全量目录摘要后，按新摘要固定发行裁剪。见 `tests/prepared-05/delta.json`、`sa3.diff`。

### 首次双包与普通应用实跑

产品 `c3c28b156b879067ff89c4cd422843f2713ecab2`，资源 `f6d5c011db76771594dd4c0d81e687e1389577d25ce6d5215316f4f8fdc4e326`。上一次 QA 归档在 Xcode 脚本读不到 CommandInvocation.swift 时失败，此版补齐沙盒输入。证据根下 candidates/{qa,clean}/产品完整提交/D.app。QA 2026.12.29-1401 为专属试用身份。证据在各自 prelaunch.json、release-facts.json、modules.json 和 verify.out。

| 项 | 这次实际操作和结果 | 证据（相对证据根） |
|---|---|---|
| T08 | 从空 QA 库分别直接使用 Qwen3.5 9B 4bit、FLUX.2 Klein 4B Q8 原文件。中英模板分别真实执行。规划未思考，上限 2048，输出 160、150 token，均到 248046。每次两条提示各三张 512²、4 步、种子 42–44。各 6 个不同原图及对应 6 个缩放转换结果。正常退出后再开，两个运行快照、来源关系及原件摘要均复核 | tests/t08-c3c28b15-{zh,en}.json、review/rc05-c3c28b15-t08-* |
| T01 | 首次新对话关思考。三句灯塔故事显示正文约 10.302 秒，93 字，58 token，解码 16.956 token/s。显式打开思考后再新建仍为开 | tests/t01-t02-c3c28b15.json、review/rc05-c3c28b15-t01-* |
| T02 | 停在思考 791 字、无正文。点直接回答后同一提问多一次关思考的尝试，正文 133 字，前次内容保留，会话设置仍开。退出重开后记录一致 | review/rc05-c3c28b15-t02-*、tests/native-rc05.jsonl |
| T03、T11 | T03 只确认迟点可开，原探针等独立按钮标识超时，父视图的标识覆盖了该值，不能算达成首次点按的时限。T11 切至新图后显示 Not run yet | review/rc05-c3c28b15-t03-first-late、t11-{pre,post}-switch |

### 旧工作区操作清单

按 40913986 的父提交 `62798f3b56aced950871c1dad1d6f44568eeb63f` 对照 c3c28b15。下表记源码入口，缺口需设计方确定位置。未删旧项目数据，未把恢复 CLI 当作恢复界面。模型参数和引擎另见 [支持清单](../model-support.tsv)。

| 旧页操作 | 现行位置 | 缺口或边界 |
|---|---|---|
| 项目新建、打开、最近、模型管理与选用 | ProjectChooserView、ModelLibraryView、WorkbenchModelCard、WorkflowModelRoutes | 入口在 |
| 各类独立文档的新建、选择、改名、保存与离开保护 | DualWorkbenchView、Quick、聊天与画布各自保存 | 无 ModalityDocumentList 等价跨类型入口 |
| 任务进度、取消、定位、找回遗留成果 | Quick 历史、画布 activity、WorkflowRunRecoveryButton | recoverArtifacts 无旧 WorkbenchTasks 调用 |
| 录音授权、开始、结束、取消和失败恢复，导入声音 | WorkbenchAssetImportCommand、WorkflowHostView.onRecord、WorkflowCaptureRecoveryView | 未找到单独重载原声 |
| 格式、波形、播放暂停跳转、帧选区 | QuickAudioPlayer、WorkflowViewerContent、WorkflowAssetContainerView、d.audio.trim | 缺波形拖选、原位选区试听 |
| 保存或放弃片段、备注、导出原声、片段与当前范围 | WorkbenchAssetExportCommand、截取后 d.value.export | 缺多片段、备注、选区直接导出和放弃 |
| Stable Audio 选安装、看能力、从原声或候选起草 | DiffusionAudioBinding、DiffusionAudioEngineDeployment.command | 三种规格缺普通应用入口 |
| 生成、变体、区间重绘，时长、种子、步数、引导、强度、加载、取消 | 同上，三种规格各三种功能 | CLI 可达，待接节点 |
| MRT2 文字、种子、时长、音符条件 | QuickAudioSettings、d.music.generate 的 notes、chords | 条件需走工作流 |
| 音名或 MIDI、时长、起点、增删、示例、条件文件导入导出 | d.value.input、音高输出、JSON/MIDI 导出 | 缺 MusicConditionEditor 和专用格式入口 |
| 声音切换、播放、导出、采用、拒绝、恢复、再创作 | QuickAudioCandidate、QuickAudioPlayer、QuickGenerationView、d.asset.choose | 缺独立文档的原声恢复、采用和拒绝往返及变体重绘 |
| 音高分析整段或片段，选模型、开始、停止 | d.audio.trim、d.music.pitch、analyzePitch | 无具名片段直选 |
| 音高连续帧、音符与置信度、边界和人声提示 | pitchOutputs、WorkflowDatumSnapshotView、d.music.render | 无旧并列摘要和边界提示 |
| 确认、放弃或导出原始分析 | d.value.export 用 auto 可得 pitch.json | 无发布前确认或放弃。强选 json 导出引用 |
| 视频带入、调参、运行 | Quick 视频和 WorkflowVideoRecipe | 缺旧 continueDocumentInQuick 调用 |
| 视频预览、停止、导出、采用、拒绝、恢复 | VideoPreview、QuickGenerationView、WorkflowViewerContent、d.asset.choose | 文档采用、拒绝、恢复标记缺，离开停止未测 |
| 图像缩略图、收藏、采用、缩放、平移 | QuickMediaViewport、QuickResultToolbar、PixelCanvas、SharedAssetMetadataPanel | 文档采用标记缺 |
| 并排联动、复位、对照种子、尺寸、步数及提示 | d.asset.choose、运行详情 | 无双画布同步和参数差异对照 |
| 图像名称、备注、收藏、采用或撤销、导出、再创作 | SharedAssetMetadataPanel、WorkflowViewerSession.saveMetadata、WorkbenchAssetExportCommand、QuickGenerationView | 缺旧文档采用与直接带入 |
| 外部 PNG 配方读入、核对、分享/私有写出、重建 | 仅有运行复用和资产导出 | 未见 RecipeHandoffView 等价入口 |
| 手写保存文稿、改写选区、调额度、短文设置、开始取消 | d.text.input、d.text.rewrite、Quick 文字与聊天设置 | 无原位选区改写及短文预设 |
| 原文对照、保留部分、采用拒绝、撤销替换保存 | d.text.confirm、WorkflowReviewForm、ChatMessageTools | 缺同一选区比较替换撤销 |
| 资料导入切换移除，选段、问题、提问取消 | ChatProjectAttachmentSheet、ChatWorkbenchView、ChatController | 无持久摘录及资料问答笔记 |
| 部分、失败和未存回答，历史和引文，采用拒绝、撤销保存 | ChatMessageTools、来源和发送内容、回答版本 | 缺引文逐条对应、写回文稿、撤销采用 |

旧分支备份在舟卷 D-Archive/D-local-heads-20261229-c3c28b15.bundle，SHA-256 211be5510d016ab46ba996ff45aa379856930320e747adfa284af885de9962fd。bundle verify 和 415 个分支的名称与提交比对通过。logs/bundle-all-local.log 尾部按分支头查 54721d91 没有命中，另核它是 codex/d-audio-project-01 分支 e5d24f4e 的祖先。未删除或推送旧分支。

两包均为 2026.12.29-1401。签名核验后桌面入口指向固定试用标识，未启动此包。旧入口、双方摘要与回退位置见 tests/desktop-c3c28b15.json。

### A9 · Stable Audio 3 接到节点（2026-12-29）

Small Music、Small SFX、Medium 的生成、变体、重绘都由各自声明提供，保留历史安装配方，不从仓库版本猜选规格。原有命令行保留。条件字段、接入声音检查、秒与采样帧换算和省内存选择走公共表单。修前失败 a9ui1（同仓库同 revision 的未限定身份错误落到 Small Music、卡片用途缺失），a9ui3（未限定身份仍显示为可选）。三种规格一律按声明区分，查不到明确所有者的旧身份不得代用。a9ui4 三组共 41 项、a9mlx1 后端 37 项、a9py 155+8、decl-a9 与 a9guard4 为组件及结构证据，支持表 400 行。Small Music、Medium 等普通包三模式出声与冷开，Small SFX 缺权重。上述不算真人听感验收。

### A10–11 · 声库与运行准备

- 歌词表与发音 5cd5ab19。mel01 反例在停顿写音高会失败，改为独立拒绝断言；mel02、mel03 对原样例和八字换词核过 601 个读音、连音、锚点、改音和错误输入。尚未在界面编辑。
- 仅回用未推送 54721d91 的 Slaney/NNLS、许可、训练导入移除和授权外壳，保留现行 CPU/MPS 及 weights_only。melnum2-old/new 同输入 1、8、37 帧逐字节一致，残差 0.137420728 的输入两边都拒绝。realProjection1/realProjectionOld 在真实声学输出 128×533 上的最大差 0，残差 0.03131372214。singPy1 32 项，song-bridge 13+28 项。命令行按原有路径导出，受控 App 入口限定任务目录并在子进程结束后收回授权。
- tests/singing/{cpu,mps}/swapped1：原请求、未换权重，CPU 30.398 秒、MPS 20.412 秒，两个 44.1 kHz WAV 均为 264600 帧，独立指标通过。配方无种子控制，旧新独立生成最大样本差 0.3644、0.4558，不据此作性能或听感结论。上述为命令行及组件证据，签名包授权与节点回读单独验。

### 12 月 29 日 · A10/A11 歌声节点与签名子进程

- 从声明初始旋律建立可编辑列表，歌词与音符随节点冻结，安装为同一已核实根下的 bank 和 vocoder。安装和执行均核对两组内容，准入摘要包括路径、设备、文件实体和变更身份。先排空执行再释放。完整包可选用，分散来源及普通窗口另验。
- 组合解释器复用已核 ACE、Pitch 和指定 SciPy 输入，运行库输入 6,541 件、576,980,532 B。使用独立封装以隔离原有引擎的权限、搜索路径、依赖和封印。系统未允许普通 XCTest 直接作为继承沙盒的父进程（sing-host1）。隔离签名宿主首次发现缺 torchgen（scorecpu1），补齐后使用 installer6。不降低沙盒、零权重或签名要求。
- ps2cpu、scorefull2 及 tests/singing/measurements2.json 为隔离签名组件。真声库与声码器组合副本 34 件。默认示例 CPU 29.058 秒、MPS 25.589 秒，换八字词及两个音高 CPU 34.622 秒、MPS 27.147 秒。时间含验签相关文件核验与收尾。声学 ONNX 均 CPU，BigVGAN 均 FP32。44.1 kHz 单声道浮点 WAV 分别 264600、352800 帧，全数值有限，峰值 0.236–0.260。组件未证明普通窗口和听感。scoreui2 42 项通过，ps2cpu 另含 13 项 XCTest 通过、1 项需隔离宿主跳过、29 项 Swift Testing 通过。

- 独立复核命中 ecbb723a 的实际装配缺口。entries-song-pre 的 signedIndexHasOneImplementationPerEntry 抛出 unknownBackend(audio.singing.qixuan)，该次制包在资源阶段终止，未交付。声明、宿主、命令行均改为子进程模式，入口移至引擎目录，按原始字节与签名副本比对。entries-song-post 六项装配、29 项歌声及旋律测试通过。scoreprobe3 在修后的隔离沙盒宿主用 MPS 真实输出通过（23.458 秒）。普通 App 仍需独立走查。

## 12 月 29 日 · 1.0 音频入口与隔离包

- 交接以 D-exchange 5a3a7f0c 为准。AgentTrials/D-REL-01/run-20261229-arch-tail 下文简称本轮。首次启动本轮 candidates/qa/4711c2dfe39f1ff6c9c99baef86637e9ab8653be/D.app，Release 2026.12.29-1545，first-test.D.preview.archqav4711c2df。源码同目录 SHA。资源 9b426a3e9afdab0e9f7ade0d11486134e9e05a80b08605a00edf08a78b4b0510，详情见同目录 prelaunch.json、release-facts.json、verify.out。此包是验收包，未替换桌面。
- 普通界面分别选完整声库、Small Music、Medium 的原目录，等校验完成。三者分别显示 1.03、1.92、6.88 GB 和“已校验完整 · 已添加”。提前关面板仍能继续校验，未将“未准备”当成功。证据 review/rc05-4711c2df-{original-score,original-smusic,original-smedium,allthree}。
- 空白工作流通过音频筛选添加歌声节点。原示例 CPU 成功，运行详情打开播放预览，进度 75344 → 106390。通过正常键盘输入“春风吹过山间小路”，自动读音，前两个音改为 F4、G4。CPU、MPS 分别完成，核对保存的冻结请求。三次应用事件流秒数依次为 28.185、33.530、28.531，非纯推理时长。音频原件、摘要与结果记录在 tests/native-rc05-4711c2df，界面见 review/rc05-4711c2df-{cpu-done,play-default-cpu,tuned-eight,cpu8-done,mps-8-done,post-score-8}。不据此判断听感。单用辅助功能设值只改变原生输入框，未当作编辑成功。退出前标题显示未保存，已正常退出，另核对重开。
- 历史试验分支只做离线保护。舟/D-Archive/D-local-heads-20261229-c3c28b15.bundle，SHA-256 211be5510d016ab46ba996ff45aa379856930320e747adfa284af885de9962fd，415 个本地分支，核分支列表及 bundle verify。历史 54721d91 是 d-audio-project-01 的祖先，直接查分支尖端未命中，另用祖先检查确认。未推旧分支，未删工作树。

### 双目录安装与旧记录

- 声库和声码器来自两个目录时，通过声明指定主件和配件目录。分别取只读授权，恢复后核目录身份、文件树和摘要，明确复制后同批发布。两端拒绝私有存储区，提交前复查发布身份。端到端组件测试只移动自建样本，断源重开全量复核。原位完整包不创建权重副本。选择单独 .pt 及仅下载配件尚未覆盖。
- parts-test1 首次对照失败。原核对假定下载条目永远没有可执行路由。保留完整获取合同对照，仅原无执行路由且有完全匹配声明者，要求两个新增字段精确匹配。parts-test2 三组列出 50 / 32 / 312，5 跳过，0 失败。收紧配套目录后 parts-test3 列出 48 / 32 / 3，跳过固定外部资源 LTX 2.5，0 失败。以上为组件，双目录入口尚待新包。

### 同一 4711c2df QA 的重开及 Stable Audio

- 正常退出、冷开后歌声前三条运行与三个文件摘要相符，重新显示已保存。第四次原示例 22.689 秒。曾在运行成功后仍看到未保存标识，未观测到文件或记录丢失。
- 原位加入 Small Music 和 Medium。空白工作流分别选节点，6 秒输入正常完成，运行事件用时 21.170 和 108.183 秒，各 2,116,844 字节。Medium 预览播放位置从 85613 变为 115248。证据在本轮 review/rc05-4711c2df-{music-small-done,sa-medium-done,sa-medium} 及 tests/native-rc05-4711c2df 的 WAV 和摘要。这两次生成不代替变体、局部重绘、导出、停止、冷开和听感验收。
- Small Music 不接声音改为变体，旧预览允许提交，运行才拒绝。见同目录 sa-variation-{no-input,preflight,block}。组件修前 s5-pre1 在三个声明两种模式下共 12 个断言失败。现复用执行时的输入规则检查选定计划，保留端口、错误与所属节点，纯生成误接也在运行前拦下，不阻止编辑。修后 s5-post1 和整理后的 s5-post2 仅为组件复验，待新版普通包操作。

### S19 同一签名 QA · 2026-12-29

- 产品 `b63ae9e36d61340cd2a10cd933183fd01fb7c108`，build `2026.12.29-1944`，`first-test.D.preview.archqavb63ae9e3`。本轮证据根下 `candidates/qa/b63ae9e36d61340cd2a10cd933183fd01fb7c108/` 有普通 Release、Archive、dSYM、签名、资源逐件核对及首次启动前记录。资源 `e760c4f2d21c4fe49f22d47430a0148480d171980bf4bfedd7784bf2beec32c2`。空容器正常启动，模型为空，中文，在独立工作区测试。
- `logs/whole5.log` 全套 2,909 项中 2,866 通过、0 失败、43 跳过。保留 whole4 两条旧失败，修复见架构 S13。应用签名、沙盒、八个引擎目录、实验类型排除及双索引核验见 `logs/s19-qa1.log`。不代表真实跑完所有配置。
- 系统选择器直接使用慢盘的 Small Music 和 Medium。导入前一份 QA 保存的六秒、44.1 kHz、立体声 Float32 作品（7816442cac52…）至项目资产库，从资产节点连至原始音频。变体未接声音时出现“先接一段声音”，点提交仍停留在预检，无运行。AX 提交按钮却报可用，留作状态差异。证据 `review/rc05-b63ae9e3-{sa-noref-preflight,sa-noref-dispatch,sa-ref-attached}`。
- Small Music 同提示、种子 42、8 步。强度 1 与生成输出完全相同，符合原声系数为零的计算，不能证明使用了输入。0.65 的变体三段都与原声不同。重绘第 2 到第 4 秒保存为帧 [88200,176400)，前后两个区间逐字节保留，中间改变。首个变体和重绘的预览游标分别 78087→109133、88436→120893。保存记录的运行秒数依次为 4.599、2.646、2.730，不当作点按到播放的总时间。
- Medium 同一输入，0.65、8 步、42。变体记录 90.379 秒（975d75be15bec677…），重绘 78.900 秒（d17661cf1aec103e…），重绘仍只改中间两秒，播放游标分别 88436→119482、88436→120893。再次提交同参数未多出文件。改强度为 0.6 后执行中按停止，界面先后显示正在停止和已停止，子进程已退出，未把轮询间隔当作停止耗时。
- 正常退出再启动，2 张图、7 次运行（6 完成、1 取消）、6 个资产均保留。逐个对照运行图和音频摘要，重开播放 76676→106311。系统保存面板导出 2,116,844 字节的 WAV，SHA-256 为 d17661cf1aec103ef92a29b1903f3b6fd560fd00dfa4469abbf4f157980a809b，与重绘文件相同。专属 QA 已退出。原始记录见 `tests/native-rc05-b63ae9e3/{comparisons,before-quit}.json`、`tests/native-rc05.jsonl`、`review/rc05-b63ae9e3-{med-stopped,cold-workflow,cold-med-play}`。未据此判定听感、SFX 或全部容器写入。
- 保存状态反例见同组 med-save、cancel-pressed、med-stopped。停止和恢复后磁盘记录与内存相同，仍误报未保存，自动工作区画布的手动保存也禁用。修前 `logs/s19b-before.log` 两个断言均失败。控制器仅在检查点投影确有变化时更新运行，避免重复标脏。画布保存命令绑定当前画布所有者并复核切换意图、当前库和控制器。修后 `logs/s19b-after1.log` 停止、恢复、保存中编辑与失败重试两例通过，按钮及切换后的实际行为留待新包复验。

### 前台回归 · 撤销分组

- `whole7` 在 2c6a85b0 的 `completeComposerGrowsFromShortDraftWithoutReplacingInput` 内，AppKit 从插入文本到 `NSUndoManager._prepareEventGrouping` 抛内部异常，测试主线程随后空等。核对路径、父进程和仍未结束的同项后结束专属测试宿主（143）。证据 `tests/whole7-logs/workbench-ui-tests.log`、`tests/whole7-host8772.exception` 和同名采样。先前 whole5 同例通过，此次无法算通过。
- 测试不再手动结束系统分组，仅对专属模拟输入关闭自动分组并逐次配对，结束后恢复。两档宽度的编辑器、长短稿、撤销和重做断言全部保留。`s20-undo-host1` 同前置场景与本例通过，未动普通输入法、编辑器或 I012。

- 98215d16 全套复验 `logs/whole8.log` 2,909 项，2,866 通过，0 失败，43 跳过。包括原撤销分组用例。跳过的可见宿主和设备用例不算普通包实测。

### S21 安装后媒体投影

- 原来从投影自己的字段重新构造声明做比较，适配器改种子、换提示或丢掉首帧时，两份都错但相等。四个外部视频配置分别注入三类错误，`logs/s21-before.log` 一项测试出现 12 个预期失败。
- 在分配任务输出前对照原请求，检查音视频种子、提示词 UTF-8、视频首尾帧和音频源。保留已准备副本与来源的不同安装身份。`s21-after1` 29 个组件用例通过，`s21-after2` 补验证保留首帧、漏传音源的正反例，两项通过。未把夹具计作模型生成。

### A12 · 两个 Qwen2.5 的普通包复验

签名 QA 2026.12.29-2107，a12164e715ddc415196784b30c6b278f08612b46，隔离标识 first-test.D.preview.archqava12164e7。旧表以 RC04 为准，新增读数如下。

| 配置 | 直接使用原文件 | 单次生成 | 工作流 | 停止 | 保存重开 | 常驻以外 |
|---|---|---|---|---|---|---|
| 1.5B 4-bit | 通过 | 灯塔 15 token | 大海 13 token | 停止并保留 739 字 | 通过 | 未测 |
| 7B 4-bit | 通过 | 山村 17 token | 山村 15 token | 停止并保留 186 字 | 通过 | 未测 |

两次从模型目录选择并添加，均显示完整，单次生成后用“带设置到工作流”进画布。四次完成均记录 resident 和 stop，另两次停止的 rawText 与正常正文分开。第一次退出再开核对两条运行编号，第二次冷开对比整份工作流快照相等，磁盘六份响应逐一核摘要和安装 ID，已正常退出专属实例。没有把改写、连续聊天或保存中故障算进去。证据 tests/q25-cold-a12164e7.json、tests/native-rc05.jsonl、review/rc05-a12164e7-q*。

同包连续带入两次后，两个语言节点都在 (400,100)，画布只见后一个。修前 review/rc05-a12164e7-q15-carry.png、logs/s22-before1.log。修补只对自动放置计算新位置，读取资产后再取当前图，保留用户的拖放坐标。第一版相关用例 242 通过。复核后补上可调宽容器、无坐标旧节点、读文件时可改动布局的情况。

### 自动测试环境

a12164e7 全套 whole9 中 2,864 通过、43 跳过、2 失败。WorkbenchAppearanceTests 两项在等焦点窗口或编辑器时失败，还没有发送 Tab。原样独占前台复跑 s21-focus1 共 38 通过。没有充分证据判定谁取走了焦点，全套失败保留。

S22 第二版 logs/s22-after2.log 两个转入用例通过，保留旧目标失效和拖放给定位置的断言，叠放的实机修后待复测。读取期间拖动未做实机计时干预。

本轮构建缓存只退役 0e40442b、4711c2df、b63ae9e3 三个隔离标识对应的 DerivedData。逐份核验归属、锁、路径与打开文件，保留包、归档、符号、日志。logs/archcache-final.log 记录快盘卷可用 72,183,930,880 → 78,296,039,424 字节，期间净增 6,112,108,544 字节。

### S28 · 全套复验和保留

- 在 c98b204e 确认和 faf89e4c 仅文档有差异。独占运行 `scripts/test-workbench.sh`，logs/whole11.log、tests/whole11-logs，2,911 项中通过 2,868，失败 0，跳过 43。随机 6 种任务均能选择、运行和重开，已撤引擎的历史仍能读。此前 whole9 的两个前台等待失败、whole10 的声明音高参数失败原样保留。
- s28-clean1 打包后段与扩展线的 b2-ui3 定向编译重叠，未遵守打包独占。两者结束后单独复验已生成的两个包及两份归档（logs/s28-exclusive.log），核对签名、沙盒、版本、主程序摘要、二进制与调试符号 UUID、8 份运行资源、发布范围与 403 行支持清单。未把独占复核记为重新打包，不用当时时长作性能依据。
- 快盘仅退役 c3c28b15 和 a12164e7 两个独立 QA 标识的旧 DerivedData。核验挂载、版本、回退、引用、打开文件、锁与前后目录身份，保留 App、归档、符号、测试资料及全部模型。logs/s28-caches-review.log、s28-caches-final.log。卷与容器可用字节 60,637,753,344 → 62,592,155,648 → 64,582,676,480，净增 3,944,923,136。

### S29 · Small Music 在预览容器实跑

- 沿用 S28 的 2026.12.29-2222 普通 QA，产品 `faf89e4cd7f4937484e4b2ec3c791f1823778301`。独立工作区经文件选择器直接使用 Small Music、Medium 和绮萱，未操作桌面包。原图在本轮 `review/rc05-faf89e4c-` 前缀下，安装见 `original-{small,medium,voice}` 和 `three-installed`，连线见 `mwire2`。6 秒、8 步、种子 42，运行到音频预览容器。44.1 kHz 双声道 Float32 WAV 各 2,116,844 字节，生成后播放并收录，见 `small-container-play`、`small-library`。
- 在下一次运行中以收录件为原声。强度 1 的变体与生成字节相同，不能用来证明输入有效。改为 0.65 后三个 2 秒区间均变化。对原声重绘第 2 到第 4 秒，帧 [88200,176400) 变化，区间外逐字节相同。四次应用事件流依次 21.359、3.311、2.985、3.187 秒。见 `sm-var065-out`、`range24`、`sm-inpaint-out`、`tests/native-rc05.jsonl` 的 cmp-sm。正常退出、重开后图和运行保留，四份音频标识和摘要一一相同，重开播放游标 62093 → 129831。见 `restart-sm`、`rsp0`、`rsp1` 和 `tests/native-rc05-faf89e4c/rc05-s29-sm{,-cold}.json`。已正常退出。未据此判断听感或其他规格。
- 变体未接原声时仍显示“先接一段声音”，点击提交前后运行数均为 1，但 AXEnabled 仍报 1。见 `var-missing`、`var-try-missing`。此处需要校正辅助功能的禁用状态。

### S30–32 · 声库、预览和冲突时序

- e6aa4810 的受控 WAV 经工作流、容器、播放读取、导出和保存重开。s29-preview1、s29-ax1 分开运行。c6a3d66e 修正无原声时辅助功能仍显示可运行的反例，独立前台 4 项通过。
- 7421334e。使用真实词典、隔离签名组件和无效读音 zzzz，原先无可定位原因，修后返回 melody.reading 和行号、未产生无效输出，随后 CPU 正常样例出声。见 s29-voice-before 和 s29-voice-after。c5b14047 两个组件源入口可达，双组件拷贝、断源及重开见 s31ui1。未把组件实验算成界面验证，也没有把分别给出两处来源记成已自动下载解压。
- whole12 在 e8b11442 有 1 项失败。r51PendingAnswerRecovery 的 selectB 预期 A 的冲突先于 B 的 350 毫秒定时保存，实际选择也会触发保存。586807a7 只改测试。未存 B 的两例在选择或编辑后暂停定时器，终态强制写和冲突仍执行。新增正对照等真实定时保存先完成，要求只有选中项、B 草稿与修订号变化。两种顺序都核原字节、独立备份、外部清单和重开。s32-recovery 五个场景及项目正常退出通过。
- 按归属复核 4711c2df、b63ae9e3、a12164e7 三个本轮中间 QA，逐一核对双份二进制、签名、桌面入口、使用状态、锁和文件身份，退出后退役 App 与归档，单留 retained-symbols、结果、截图和日志。s32-oldcheck、s32-retired。快盘 62,886,256,640 → 72,270,282,752 B，净增 9,384,026,112 B。保留 faf89e4c 和回退双包、模型及所有用户资料。

### A12 · 24 行复核索引

表内的 R、C、A 分别指 D-RC-04、D-RC-05、D-ARCH-01 的历史证据。检查目录、生成参数或单条成功不等于同一包全流程实跑。Small Music 的 #20 是旧入口，#21 是其新节点，不能把它们相加作为独立模型数。声明数含未对外提供项。

|序|对象|沿用范围或差距|
|--|--|--|
|1|FLUX.2 Dev BF16|A 256² 分层引擎，节点及快速生成仍缺|
|2|Wan2.1|A 引擎 64×48，欠两入口|
|3|LTX2.5|A 参数，欠最小请求|
|4|H3|A 参数，欠最小请求|
|5|Klein Q8|A 快速生成停止重开，C 模板|
|6|Qwen2.5 1.5B Q4|C 单次、节点、取消、重开|
|7|Qwen2.5 7B Q4|同上|
|8|Klein BF16|S33 旧副本实际运行到节点并冷开，未证明重新计算|
|9|LTX2.3 Q8 配 Q4|R 快速生成分层播放|
|10|LTX2.3 BF16|A 参数，未在本包重跑|
|11|ACE XL F32|R 快速生成分层|
|12|MRT2 export|A 快速生成停止、冷开|
|13|SwiftF0|A 哼唱识别，CPU 节点|
|14|Qwen3.5 9B Q4|C 对话、取消、模板、重开|
|15|Qwen2.5 0.5B|A 既有回答不正确。另见本文开头 S40，0545 单次、工作流、停止、退出与冷开。默认采样仍有错答，不能算质量通过|
|16|Qwen2.5 32B|A 参数|
|17|Qwen3.5 9B BF16|A 声明投影|
|18|Qwen3.8 27B BF16|A 声明投影|
|19|Qwen3.8 27B Q4|A 声明投影|
|20|Small Music 既有路径|A 兼容引擎|
|21|Small Music 节点|C S29，生成、变体和局部重绘，容器实播|
|22|Medium 节点|S33 的 2352 QA 验三功能、播放、取消、重开，0545 仅核声明|
|23|Small SFX 节点|C A9，准确来源需访问授权，未实跑|
|24|歌声节点|S33 的 2352 QA 验改词改音，CPU、MPS、导出和重开，0545 仅核声明|

### S32 · 复查与空间

`logs/s32-serial.log` 逐包对照产物与归档，arm64 主程序、dSYM 一致。`logs/s32-matrix.log`、`tests/model-matrix-586807a7.json` 核签名包内索引及每个在供配置的引擎编号、版本和任务声明，相对 faf89e4c 的 23 项无差异。`review/rc05-586807a7-first.png` 是新 QA 冷开实图。更新入口后，仅退役 faf89e4c 的旧隔离编译缓存，未删回退包、符号、归档和用户资料。`logs/s32-caches-review.log`、`logs/s32-caches-done.log`，快盘可用量 59,970,158,592 → 61,952,512,000 B。

### S33 · 最终普通 QA 的 Medium 容器

- 2026.12.29-2352，生产 586807a7108baf4879dd7553b870fe77c6b12eb3。实际操作仅使用独立 archqav586807a7。没装时运行被阻止，按直接使用原文件从舟选择 6.88 GB 完整包。变体未接声音时提示“先接一段声音”、开始按钮不可用。实图和 AX 在 run-20261229-arch-tail/review，前缀 rc05-586807a7-，后接 medium-plan-missing、medium-verified32、no-sound。
- 生成 6 秒、8 步、种子 42 的钢琴与弦乐，通过容器保存到项目资产库，重新从资产库加到画布，接入原始音频做强度 0.65 的变体和 2–4 秒重绘。三次运行均已完成、已保存，按播放键读到位置 87024 / 79498 / 81379。事件流 113.854 / 108.359 / 83.038 秒，含读取等成本。实图 med-{gen,var,rep}-{ready,run,after,out} 和 medium-saved-library。
- tests/native-rc05-586807a7/comparison.json 与按摘要命名的真实结果。项目存档 SHA-256 和每个音频核对通过，三份 WAV 各 2,116,844 字节、44.1 kHz 双声道 Float32，无非有限数。重绘分三个两秒区间与源比较，改变字节数 0、635813、0。未替用户判断听感。

### S33 · 歌声、停止、失败和冷开

- 同一 2352 普通 QA 从本机分别选声库和声码器，直接使用不可选，明确确认复制到独立测试库。新建歌声示例 CPU 6 秒，换成“春风吹过山间小路”并改音高后分别用 CPU 和 MPS 声码器各生成 8 秒。三条事件时间 29.863 / 35.514 / 31.693 秒。声码器之外不推断设备。44.1 kHz、单声道 Float32。将第二行读音改为 zzzz，提示缺读音，失败记录保留，修正后可运行。
- 容器播放，存入项目资产库，从展开视图的歌声详情导出至独立空目录。歌声合成.wav 1,411,244 B，SHA-256 9072d2be7e400e248512e4fb729a01be799bb6aca68fedbddfd6269dfadba2a1 与 MPS 产物相同。实图 voice-{bank,both,target,library,example-out,error-record,tuned,tuned-cpu-out,mps-out,preview,inlibrary,exp5,exported}。
- Medium 变体运行中点停止，显示正在停止，子进程结束后已停止、已保存，未增加未完成 WAV。另用独立 120 秒配置，需求 14,941,407,396 B 超过 12,884,901,888 B 预算，实际拒绝。证据 med-{stop-running,stopping,stop-result,budget-final}。
- 正常退出后从同一路径冷开，原六份音频、各自参数、失败与取消记录仍在。歌声与停止前的 Medium 结果均重播，读到位置 53156、42807。图 cold-33、voicereopen、stopcold、stopreplay。tests/native-rc05-586807a7/{voice-final,beforecold,afterreopen}.json 及所列摘要 WAV，后两份逐字节相等。正常退出 QA，未启动桌面包。

### S33 · 旧测试项目

- tests/s33-check-qa19.json 固定 v19 原件 19 份摘要。仅打开 run-20261229-arch-tail/qa/arch586807a7-qa19.dproject 独立副本，2352 实际升 v21。原路径逐文件复核不变。
- 切换 E04 工作流，直接使用原文件添加 Klein BF16。执行“运行到此节点”，512 × 512，4 步，42，ssdLayered，读到已完成与已保存。正常退出，重新指定同一副本冷开，核存档及 PNG。两条记录各有独立步骤 ID，新记录有新的安装凭据，原参数及输出逐项相同。PNG 摘要 6b2d7216cd828ad951b79a229a68fb2fb643df9274833eb0cf9b3316fd34c9c8。两条都引用同一件作品，允许复用，缺新的执行记录，不据此宣称重新推理。
- tests/s33-qa19-comparison.json，review/rc05-586807a7-{s33-old,oldchart,original-qa19klein,qa19-added,old-plan,qa19image-run,qa19image-after,qa19-cold}。仅操作测试进程，最后正常退出。

## 12 月 30 日 · S35 双包及原样重跑

开发分支 codex/arch-20261228，产品源码 503876c519235571cf5dd6b09c05aab551697f26。两包均为 arm64 Release，开发签名、沙盒、归档、UUID 与符号核验通过。资源 e760c4f2d21c4fe49f22d47430a0148480d171980bf4bfedd7784bf2beec32c2。以下相对路径接 D-Development/AgentTrials/D-REL-01/run-20261229-arch-tail。

| 包 | 构建 | 标识 | 主程序 SHA-256 |
|---|---|---|---|
| clean | 2026.12.30-0145 | first-test.D.preview.rc01cleanvd23dd72b | 4b5c7fb736b25a6e2a4af05f2d10116954e144f1d864e2f2cb88942e9fba4cfb |
| qa | 2026.12.30-0145 | first-test.D.preview.archqav503876c5 | 314757f1ee741e28282e08293d340c8bdd3d16c1166899465dc6e21ef16490b3 |

- candidates/包/503876c519235571cf5dd6b09c05aab551697f26/D.app，旁边 D.xcarchive。桌面「D 最新版」指向 clean，未启动。回退 586807a7 两包保留。tests/desktop-503876c5.json 和 logs/s35-{qa,clean,desktop}.log 记录身份与入口。
- logs/whole14.log 全套 2,916 项，2,873 通过、0 失败、43 跳过。支持表 403 行和 25 份声明。tests/model-matrix-503876c5.json 复核 23 份在供声明（含四个新音频节点）及任务、参数和版本。24 行的历史实跑范围仍见上表。普通 QA 冷开未选模，正常退出。review/rc05-503876c5-first.png，logs/s35-qa-launch.log。
- 再用 tests/s33-check-qa19.json 的 19 件原摘要及旧清单备份构造独立 v19 副本，核升级、退出、重开、源文件未变。tests/s35-old-read.json、logs/s35-old.log（采集脚本变量重名，首开成功后未能自动退出）、s35-old-b.log（继续同一 QA 实例退出并复验）。未用该次打开推定重新推理。音频实跑沿用 2352、2222 所列结果及缺口。
- 本轮退役仅针对已替代的资源中间目录、旧 QA 编译缓存和可重复生成的 CPU 临时数据。按同容器实测，旧 prepared-score 的 Engines 58.643 → 58.679 GB，381 秒静音 22 组 58.665 → 65.102 GB，586807a7 的 QA DerivedData 54.36 → 56.34 GB，200 秒静音 23 组 56.34 → 59.88 GB，32 MiB 边界 12 组 59.87 → 60.68 GB，每类样本保留最新两组。详见 logs/s33-retire-*、s34-tmp-*、s35-caches-*、s35-ace-*、s35-capacity-*。未动模型或用户项目。

## 12 月 31 日 · 0935 试用问题复验

交接仓 `c2d2a889`，1.0 起点 `01bf011e`。以下相对路径位于外盘 AgentTrials/D-REL-01/run-20261231-rc06。自动化结果与签名包实操分开记录。

- N01 · 修前 `logs/n01-before.log` 两个容器默认文字均失败。新节点按图推断，手选类型与原有保存值保留。补查反向接线、旧文字配方的多类输出和右键加预览。初次配方回归三条旧断言失败，改查自动设置及实际输出后发现旧文字模式需收窄，修复后 `logs/n01-typed.log` 2 项界面逻辑和 14 项工作台测试通过。八种端口覆盖连线、断线、原值和下游拒绝，尚非八次真实拖动。
- N02 · 从 1.1 引入精确选项查找，补齐两种语言的选择项。另补改音乐、对齐、语种、循环播放、设备和声部名。记录比较只处理已声明枚举，模板文字不翻译。`logs/n02-confirm.log` 两语言直接读包及聊天和音频 19 项通过。`logs/n02-guard.log` 无未定位键。
- N03 · 空白不报错，编辑清空后给普通提示，文字、图像、视频和音乐沿用字段与连线。纯伴奏需描述，有歌词保留，音乐字节边界仍校验。含下一项修正的 `logs/n348-recheck.log` 中 Quick、音频、视频服务 108 项通过。实际焦点和颜色待验。
- N04 · 新视频任务留空，原稿不改。首次回归 `logs/n348-quick.log` 共 12 处依赖原英文示例，首尾帧与重开测试现在显式给出原输入，另断言新建为空。`logs/n348-recheck.log` 原测试通过。
- N08 · 按本次输入开始时的谱重排，清除多余尾停，保留内部停顿与已有音高时长，插入按钮整项换行。第一次选择根包未匹配，改跑引擎实际目标 `logs/n08-engine.log` 两项通过。
- N05 · 紧凑与展开视图共用分组条件，按模态后的列表计数，保留资产页原有筛选恢复。`logs/n5-11-recheck.log` 的 SharedLibraryBrowserTests 通过。
- N06 · 节点、栏和属性中的同名信息去重，补短精度，模型允许两行。Magenta RealTime 2 及绮萱按语言显示。`variantNamesKeepDistinctSuffixes` 通过。动态分组键改用插值，`logs/ns2-gates.log` 未定位键为零。
- N07 · 配套文件入口折叠置底，结果行上下各 10。区分选择目录与主动更改复制选项、添加配套文件，保留在途操作保护。普通包关闭行为待验。
- N11 · 容器有无快照都按实际收到数选英文单复数，1.1 在同线合入后再核。语言与引用检查见 `logs/ns2-gates.log`。
- N09 · 排队只显示等待，按真正获准时间分段，排除同一请求重试等候与未取得执行权的尝试。波形用主题色，画布音频 44 pt，单条默认高度收紧，未动用户指定高度。无内存说明不显示占位行。新建定时音乐默认 250 帧，原记录保留。引擎目录及两份索引同检。
- N10 · 按试用表同步中英文。视频负向提示纵排，帧数在编辑中保留原输入，按声明步长写入请求，结束编辑显示取整结果。变体与重绘按原声显示时长说明。`frameEditsUseTheDeclaredStepAndBounds` 含 5 个视频配置、边界、非法输入，未改旧文稿。
