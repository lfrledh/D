# 当前行动与接手点

## 12 月 31 日 · D-RC-06

1.0 沿用 `codex/arch-20261228`。桌面「D 最新版」先到 0040，再到 0149（`84476bb1`），用户包未启动。0149 隔离 QA 实跑三种 Stable Audio 的生成、变体、重绘及绮萱演唱，Small SFX 已取得。全套 2,893 通过、43 跳过、0 失败。新签名双包 0624（`c0966243`）另有模型准备提示及加载策略修补，商店演练 1–5、7 通过。未在新包上重走普通操作，不替换桌面。

[实测与缺项](tasks/D-RC-06.md) 包含逐项修改、签名、模型、试用材料及架构余项。1.1 独立 0518 试验包在 Wan 准备时等待系统可移除卷授权。先检查在途任务，不操作用户包或重复触发。只从 1.0 向 `codex/ext-20261228` 正向合流，不进 main。

[1.1 扩展线](tasks/D-1.1.md) 的桌面入口为 0518（`473d8756`），独立 0719 签名包（`065ef489`）增加矢量资产与乐句吸附修补，尚未实机操作。卡片和试听对照汇总在 `D-Development/AgentTrials/D-REL-01/run-20261231-rc06/review/index.html`。[模型实验](tasks/D-MODELS-01.md) 区分真实引擎测量、裁片与完整应用。

## 此前交付 · 12 月 30 日

1.0 在 `codex/arch-20261228`。[桌面双包](tasks/D-RC-05.md) 2026.12.30-0935，构建源码 eecd4a40。固定标识包未启动，0545 可回退。全套通过 2,882、失败 0、跳过 43。QA 重开 v19 副本，三次灯塔故事停止后均首次点击响应，重开保留六次回答记录。音频沿用分包证据，Small SFX 尚缺权重。[架构复核](tasks/D-ARCH-01.md) 保留旧入口、兼容迁移等剩余。扩展分支 `codex/ext-20261228` 只单向接纳 1.0 成果，不进 main。

扩展线「D 新模型试验」已更新为 [1138](tasks/D-1.1.md)，源码 8cd69579。Z-Image 和 Magenta 在扩展线正常提供，Gemma 4 与 ZONOS3 仍限试验。Magenta 三声部见 [1110 记录](tasks/D-MODELS-01.md)，1138 复验中英文、贝斯生成、工作流及冷开。冷开后辅助功能读树仍缺播放器。试用图和音频见 D-REL-01/run-20261229-arch-tail/review/D-0935-1138-mobile.html。

## 此前交付 · D-EXT-01

[验收记录](tasks/D-EXT-01.md) · `codex/ext-20261228` 从 RC04 交付 `6e19d694` 分出。第四、五步在该分支完成本轮开发及复验，不进入 1.0 试用包。最后产品改动 `5b2baafc`，测试 `c546d79a`，分批合计 2,838 通过、0 失败、38 跳过。八项创作操作已在调试后端验证。语音模型只做了数值对照和停供登记，图像模型配置受限，均未用真实权重验证。公共引用仍有 592 行。桌面仍指向 RC04，未更新 main。

## D-RC-04 · 试用候选已冻结

2026-12-28 · [候选验收](tasks/D-RC-04.md) · [架构进度](tasks/D-ARCH-01.md) · [模型接入](MODEL_INTEGRATION.zh-CN.md)。分支 `codex/arch-20261228`。产品 `aa44749b39c7097f58ad3a3aa496602e8eb00562`，桌面「D 最新版」为 `2026.12.28-1716`，QA 另包 1716。回退 RC03 产品 `408f1564` 仍在，老版本仅开原格式备份副本。27 份副本成功打开并退出，25 份旧清单备份一致，另验一次 BF16 历史图像重跑。

两主题六图仍失败。默认并发回归两项偶发失败，串行复验通过，39 项跳过。公共引用 1,789 → 592，仍有旧请求投影、专用装配和多运行库。继续开发使用独立分支 `codex/ext-20261228`，不改此候选，不合入 main。

## D-BASE-01 · 整理基线

2026-12-28 · [模块整理](tasks/D-BASE-01.md) 已在独立分支 `codex/arch-20261228` 完成同线对照，产品 `4f0d429d`，隔离 QA `2026.12.28-0108`，全套工作台 2801 通过、0 失败、39 跳过。[D-RC-03 回退点](tasks/D-RC-03.md) 为 `5241d0dd`，产品 `408f1564`，桌面保留 `2026.12.27-2336`。整理包只用独立标识和项目副本，不改桌面、不合入 main。未跑的真实模型验证集中到 D-RC-04。

## 历史 · D-RC-01

2026-12-26 · [手机摘要、进度及验收证据](history/tasks/D-RC-01.md) · [问题表](history/tasks/D-REL-01-issues.tsv) · [发行入口](release/archive.md)。开发分支 `codex/ui-consolidated-20261020`，产品源码 `d23dd72b854ba416bdf85880ad8cbc56e3ddcf47`。仅推开发分支，未合入 main。

D 1.0 试用版 `2026.12.26-0635`。证据根 `D-Development/AgentTrials/D-REL-01/run-20261226-rc01` 下打开 `review.html`。全新包在 `candidates/clean/<产品源码>/D.app`，未启动。已退出的独立 QA 在 `candidates/qa/<产品源码>/D.app`。归档与检查在 `candidates/store/<产品源码>/`，仅开发签名。现有桌面「D 最新版」仍指向旧包，勿据此判断本轮版本。

损坏旧对话保留原件重开、网页拖放遮挡在 0635 复验。真实模型、首用及双语图来自 0350。工作台 2808 通过、39 跳过、0 失败。商店预检 4/10。未解决的首答空白、停止后继续、首次 LTX 选择、ACE 副本、I012、打赏更新和系统权限分别见记录。下一步为用户和设计方独立验收，正式身份、隐私依据、引擎测试依赖、图标和分发凭据未就绪。未授权正式发行。

## 历史交付 · D-CLOSE-04

2026-12-25 · [界面精修、证据与待验](history/tasks/D-CLOSE-04.md) · 从 D-DATA-01 的 `790cfbf3` 继续，产品 `08309400bc4e02c7343f0b63d7aa8aedbd5864fb`，分支 `codex/ui-consolidated-20261020`。试用包与审阅页见记录。工作台 2,753 通过、39 跳过、0 失败。本地打赏家长拒绝后历史回读多一条记录，单独保持失败。只交开发分支。

## 历史交付 · D-CLOSE-03

2026-12-25 · [结果、实测和商店只读预检](history/tasks/D-CLOSE-03.md) · `codex/ui-consolidated-20261020`，从 `bc01412b` 继续，普通 Release `2026.12.25-0639`，产品 `07990939eeb97483f799142e8f6a7df3636b68f7`。证据根目录 `/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-REL-01/run-20261225-close03`，两包在 `candidates/{clean,qa}/<产品提交>/D.app`。全新包未启动，QA 已保存退出。只交开发分支。

R078 按实测采用 B。H3 与 LTX 新建默认分别 56、49 帧，普通包各完成中止、再生成、入项目、重开和导出。R075 常帧率 H.264 有声/无声、含/不含 B 帧均实测。回归 2,730 项中通过 2,691，已知接受 1，跳过 38。见 [问题表](history/tasks/D-REL-01-issues.tsv)、本地 `review/index.html` 与 `review/LTX/index.html`。深色部分说明低于 4.5，保持原设计待裁定。旁白、全部询问、完全离线首开与正式审核未覆盖。

按[存储规则](STORAGE_RULES.zh-CN.md)核验 569 处归档链接。收尾快盘可用 429.53 GB、舟 1,811.01 GB。依赖归档内容须挂载舟。保留 `75796a90` 与 `dcce017f` 双包和桌面旧入口，未调整默认关联。

## 历史交付 · D-MEDIA-01

2026-12-24 · [媒体第一轮及实测](history/tasks/D-MEDIA-01.md) · `codex/ui-consolidated-20261020`，产品 `75796a9022cbdbdaf4879a1e4eadf63eac3be3b4`。全新包未启动，QA 已退出，build `2026.12.24-1803`。见外盘 `D-Development/AgentTrials/D-REL-01/run-20261224-media01/candidates/{clean,qa}/<产品提交>/D.app`。未合入 main。

Wan、H3、LTX 共用苹果视频写出与检查，随包已去掉 FFmpeg。工作台 2,704 项中通过 2,665，已知接受 1，跳过 38。R078 等设计方对照 `review/LTX/index.html` 选首图处理，暂用 A。R075 仍开放，后两轮只核对。按[存储规则](STORAGE_RULES.zh-CN.md)保留两盘明细与原址链接，打包前快盘至少余 60 GB。

## 历史交付 · D-CLOSE-02

2026-12-24 · [一级问题清零](history/tasks/D-CLOSE-02.md) · 候选已交付，待设计方复试。施工方 Claude，产品 `dcce017f`，分支 `codex/ui-consolidated-20261020`，起点 `fe098277`。未合入 main，可以快进合入。

R028、R030 已修，R001 已修但差真人在访达双击。I012 仍开放：要开旁白，等用户同意。菜单 4 项缺“辅助功能”授权未跑。`scripts/test-workbench.sh` 2,704 项，失败 0。二级问题待用户决定，见[记录 §4.2](history/tasks/D-CLOSE-02.md)，真人项目见 §6。全新包 `first-test.D.preview.close02v20261224`，build `2026.12.24-0718`，未启动，位于 `D-Development/AgentTrials/D-REL-01/run-20261224-close02/candidates/clean/dcce017fee9d441a7d489449eb49d8445616b5a9/D.app`。

## 上一任务 · D-CLOSE-01

用户 2026-12-23 告知：设计方已用全新包复试通过。以下为交付时的原记录。

2026-12-23 · [复试后收口](history/tasks/D-CLOSE-01.md) · 施工完成待复试，施工方 Claude，产品 `aa0f65c6`，分支 `codex/ui-consolidated-20261020`，起点 `ea2f58f9`。只做五项界面小修、失败测试定性、XCUITest 全套重跑。不改后端、滚动容器、默认关联或 main。

五项小修和失败测试定性已完成。XCUITest 全套 17 项中 10 项通过，1 项受运行环境限制失败，6 项缺预置场景跳过。QA 包实点已完成，图像输入框通过。跳过项补跑两项：图像几何通过，工作流几何有 1 处辅助功能读数不符；菜单 4 项缺授权未跑，见[记录 §6.4](history/tasks/D-CLOSE-01.md)。待设计方复试全新包。全新包 `first-test.D.preview.close01v20261223`，build `2026.12.23-1221`，未启动，位于 `D-Development/AgentTrials/D-REL-01/run-20261223-close01/candidates/clean/aa0f65c66349490755f0429b217ca02d1e5cf3fd/D.app`。

## 历史交付 · D-UI-START-03

用户 2026-12-23 告知：设计方已用全新包复试通过。以下为交付时的原记录。

2026-12-22 · [新手第二条路收口与复试清单](history/tasks/D-UI-START-03.md#8-2026-12-22-实施与复验) · R069 部分通过，待独立复试。开发分支 `codex/ui-consolidated-20261020`，产品 `161d180e2f21a928c5ffcd449d0d72578f122dc3`，普通 Release `2026.12.22-1913`。全新包 `first-test.D.preview.start03v20261222` 未启动，位于 `D-Development/AgentTrials/D-REL-01/run-20261222-start03/candidates/clean/161d180e2f21a928c5ffcd449d0d72578f122dc3/D.app`。同源码 QA 正常退出。

隔离项目已验 Klein 生成、收录、建图、手动重跑和同次导出避重。见同轮 `review/index.html`。0.5B 不能验证多轮对话。任务包原文有三处术语冲突，紧凑聊天宿主及 Runner 宗卷访问仍影响完整回归。未关闭 I012，不改后端、默认关联、旧试用包或 main。

## 历史交付 · D-1.0-NONVISUAL-R5.3

2026-12-22 · **等待独立后端验收**。仅施工分支 `codex/ui-consolidated-20261020`，产品 `c28aeda4ac04513b71274c8e5571cc0d3b989a73`。普通开发签名 Release `2026.12.21-2341`。全新试用包 `first-test.D.preview.nonvisualr53v20261221` 未启动，位于 `D-Development/AgentTrials/D-REL-01/run-20261221-nonvisual-r53/candidates/clean/c28aeda4ac04513b71274c8e5571cc0d3b989a73/D.app`。同源码的独立 `qa` 已正常退出。

[逐项结果、调用位置与失效条件](history/tasks/D-1.0-nonvisual-r5.3-results.zh-CN.md)。B9 复验通过，B10 新资产按原请求命名。B11 已提供收录结果还原工作流接口，现有按钮保留，待 START-03 接线。B12 同一项目连续导出已避开上次文件，跨重启检查重名须明确授权目录。思考用量仅有终态数据。未启动前端任务或操作旧包。

## 历史交付 · D-UI-START-02

2026-12-21 · **交独立试用，回归有余项**。仅施工分支 `codex/ui-consolidated-20261020`。产品 `d5e0a9f0534120a3f2281e778d4159d970fefbe5`，普通签名 Release `2026.12.21-0122`。保留交给 Claude 的 `first-test.D.preview.start02v20261221`，路径 `D-Development/AgentTrials/D-REL-01/run-20261221-start02/candidates/clean/d5e0a9f0534120a3f2281e778d4159d970fefbe5/D.app`。同级 qa 已正常退出，不作为新手起点。审阅页为本轮目录下的 `review/index.html`。

[任务记录与复试边界](history/tasks/D-UI-START-02.md#8-2026-12-21--实施与验收) · [R068](history/tasks/D-REL-01-issues.tsv)。重点复核长思考完成、转图、项目恢复及导出目录授权。[授权后续验](history/tasks/D-UI-START-02.md#9-自动化续验)修正了 Quick 图像批次夹具和界面测试。19 个 XCUITest 方法有 15 个通过样本、1 失败、3 跳过，定向组件 56/57。长表格缩窗贴底和侧栏辅助功能边界仍未解决。续验未启动 Claude 包，开始前已存在同名容器。I012 仍开放，保留原有各轮未验范围。

## 历史交付 · D-1.0-NONVISUAL-R5.2

2026-12-20 · **R5.2 等待独立后端验收。** 仅 `codex/ui-consolidated-20261020`。交接 `76252de2304b420e1f3f07c185c1a397ca5fb907`，产品 `b17ec968a0799a69451c19e7937b19bc345d751f`。两份开发签名 Release 同号 `2026.12.20-2018`，请按标识区分。留作复核后转交的全新包 `first-test.D.preview.nonvisualr52v20261220` 在 `D-Development/AgentTrials/D-REL-01/run-20261220-nonvisual-r52/candidates/clean/b17ec968a0799a69451c19e7937b19bc345d751f/D.app`，未启动。实际验收使用同级 `qa` 下的独立包，已退出。1451 等旧版本保留。

[任务](history/tasks/D-1.0-nonvisual-r5.2.zh-CN.md) · [逐项验收、接口及证据](history/tasks/D-1.0-nonvisual-r5.2-results.zh-CN.md)。已修回答转图、启动恢复、导出重名预检、存储状态，补重试和模式原因。原生检查覆盖取消转图、临时对话、项目重开与持锁回退、同名导出、库位置。唯一与多安装使用隔离夹具，无真实模型推理。完成瞬间空白未见后端断档，界面待复核。未启动前端、未合入 main。

## 历史交付 · D-1.0-NONVISUAL-R5.1

2026-12-20 · **等待独立后端验收。** 仅 `codex/ui-consolidated-20261020`。从 `8ef25f54828f2847a9dfc30494928bd99fb79127` 接续，产品 `461e0a8781b4a1db88ebcb2fa63a2757268a3e90`。普通开发签名包 `2026.12.20-1451` 在 `D-Development/AgentTrials/D-REL-01/run-20261220-nonvisual-r51/candidates/461e0a8781b4a1db88ebcb2fa63a2757268a3e90/D.app`，同目录有 Archive。独立沙盒，保留原关联和下方 R5 普通包 F。

[计划](history/tasks/D-1.0-nonvisual-r5.1.zh-CN.md) · [24 项结果、复核方法和实测边界](history/tasks/D-1.0-nonvisual-r5.1-results.zh-CN.md) · [审计实验](history/investigations/D-1.0-NONVISUAL-R5.1/README.md)。冲突时分别备份改动的对话，全部核验后才允许重新载入。模型执行及重试核对安装身份。修前 current 九处差异已消除，20–23 项目录分别验证，正式仍为 20 项。精确双会话冲突用组件，真实换卷用两个专属 APFS 映像和计数引擎。普通包另验冲突恢复、实模运行、旧库只读重选及转图保留原稿。

不改变思考默认、个人设置、main 或发布状态。R5 的启动性能、语言宿主、断网、干净机器及原标识升级缺口见下。前端仍由用户在独立验收后决定移交。

## 历史交付 · D-1.0-NONVISUAL-R5

2026-12-20 · **等待独立后端验收。** 仅开发线 `codex/ui-consolidated-20261020`，交接 `3d203ebcf3c18d4357604159af5b2c717bf5a63e`。按[五阶段计划](history/tasks/D-1.0-nonvisual-r5.zh-CN.md)实施。产品冻结后只补测试、复建工具与验收资料。保留 R4 的 1608、旧工作区和模型库，未清盘、未推 main、未发布。前端观察只记入[结果表 §7](history/tasks/D-1.0-nonvisual-r5-results.zh-CN.md)，不启动 Claude 试用。

**普通包 F** 为 `2026.12.20-0353`，产品源码 `6f897ce9b1a39726eb12a83835cdf0c76b74e955`，标识 `first-test.D.preview.nonvisualr520261220`。从外盘 `D-Development/AgentTrials/D-REL-01/run-20261219-nonvisual-r5/candidates/6f897ce9b1a39726eb12a83835cdf0c76b74e955/D.app` 打开。相邻有 Archive。独立验收容器已做过测试。不要按时间选择同分钟的 F+B 演练包，也不要用旧版直接打开新安装索引。

**复核重点**　[结果表](history/tasks/D-1.0-nonvisual-r5-results.zh-CN.md) §1–3 记录发布冲突取回、草稿、临时内容、旧库和 20/21/22 项回归。[接入说明](history/BACKEND_EXTENSION_CONTRACT.zh-CN.md)与[演练增量](history/investigations/D-1.0-NONVISUAL-R5/README.md)可独立复建。§4–6 列出实机性能、七项接口、四条路线及原 36 项。五安装首字两组 P95 仍超过 3 秒，语言切换宿主正对照失败。隔离新容器和旧项目副本已跑，干净机器、真实断网及原标识升级条件仍缺。由独立验收方评估后端，用户决定何时交前端。

## 历史交付 · D-1.0-NONVISUAL-R4 v2

2026-12-19 · 开发线 `codex/ui-consolidated-20261020`，从 R3 交付 `59b6fbcc` 快进至交接 `3d643cbf`，转图菜单修正后产品源码 `8647622ac201fccdcb460e547d9217df3b03edeb`。仅开发线交付。保护 0313、0207、Claude 试用资料和既有项目。清理沿用原任务 200.955 GB 收尾读数，本轮未重新清理。

**普通开发候选 2026.12.19-1608**　外盘 `D-Development/AgentTrials/D-REL-01/run-20261219-nonvisual-r4/candidates/8647622ac201fccdcb460e547d9217df3b03edeb/D.app`。同目录 D.xcarchive，开发签名，独立容器。先打开指定包，再从应用内新建自己的项目。1534 发现菜单过滤转图，已由本版替代。0313 和 0207 仍独立保留。

[批准计划](history/tasks/D-1.0-nonvisual-r4.zh-CN.md) · [逐项结果](history/tasks/D-1.0-nonvisual-r4-results.zh-CN.md) · [两种模型演练及复建](history/investigations/D-1.0-NONVISUAL-R4/README.md) · [七项接口及可转交文字](history/tasks/D-1.0-nonvisual-r4-claude.zh-CN.md)。真实首发目录仍 20 项，预览不含演练权重。默认思考策略不变。视觉和用户体验决策由产品方与 Claude 另行处理，暂不启动前端任务。

**停在独立验收。** 1608 同包四条开发机替代路径已走通，干净 Mac 和原标识升级仍缺独立环境。两个新模型仅在隔离签名包中演练。回退保留定义，仅撤供，不能用旧程序直接开启新增安装索引。启动首键空库 P95 2.528 秒、五安装 10.595 秒，近 1 MiB 单键读回中位 218 毫秒。后两项未达目标。桌面和旧包未切换，本轮测试实例已关闭。

## 历史交付 · D-1.0-NONVISUAL-R3

2026-12-19 · 开发线 `codex/ui-consolidated-20261020`，交接 a29c5994，产品 `e86016638dc989a00813129f1ca369f1dfdae1c5`，只推开发线。**试用版 2026.12.19-0313** 在外盘 `D-Development/AgentTrials/D-REL-01/run-20261218-nonvisual-r3/candidates/e86016638dc989a00813129f1ca369f1dfdae1c5/D.app`。单独打开该包，在应用内新建项目。独立 QA 容器，旧版关联不变，0207 回退保留。

[范围](history/tasks/D-1.0-nonvisual-r3.zh-CN.md) · [逐项结果与证据](history/tasks/D-1.0-nonvisual-r3-results.zh-CN.md) 第 0 节 SSD、第 2 节 Claude 可调用接口和反例、第 3–6 节验收与接入、第 7–8 节性能和实机回执 · [原接口约定](history/tasks/D-1.0-nonvisual-r3-interfaces.zh-CN.md)。本机两模型默认问答、Quick、完整图像模板、人工选择、冷开后仅导出通过。S0 同容器净增 92.005 GB，清理结束可用 125.478 GB，未达 200 GB。后续大写入前重读容量。

仍开放首键读回 P95 5.763 s、长单段草稿切换停顿、带图第三问出现两个关闭标记而保留部分结果。须另验干净 Mac、原标识升级、断网、只读介质及异常中断。独立演练为旧型号重接和同字节新修订。正式目录 20 项不变，视觉、首发名单及商店由产品方处理。

## 上一轮 · D-UI-START-01

2026-12-18 · [新手第一条路及验收](history/tasks/D-UI-START-01.md) · [问题表 R067](history/tasks/D-REL-01-issues.tsv)。开发线 `codex/ui-consolidated-20261020`，未合 main。**D 1.0 · 2026.12.18-1153**，外盘 `D-Development/AgentTrials/D-REL-01/run-20261218-start01/candidates/9819e62141146fbb4184e6d6a9d88d5919ec773a/D.app`，已读回 .dproject 关联。审阅图见同轮 `review/index.html`。

新沙盒已验 Qwen 对话、Klein 出图与单 PNG 导出、文字生图、明确运行目标冷开。完整图像流程的改写只支持既有 Qwen2.5 路由，指定 Qwen3.5 被拒绝。K10、K11、K13 和聊天采样测试宿主保持另项。停在用户试用与设计复核。

## 非视觉任务 · D-1.0-NONVISUAL-R2

2026-12-16 · `codex/ui-consolidated-20261020` · 接手 `d55c29dcb28e9fb91824b035bce7563ed660442b`。仅交开发线，保留 main、旧试用包及原文件关联。视觉与正式首发范围不变。

[执行依据](history/tasks/D-1.0-nonvisual-r2.zh-CN.md) · [16 个反例、36 项及 19 个阻断条件](history/tasks/D-1.0-nonvisual-r2-results.zh-CN.md)。普通签名沙盒 **1.0 · 2026.12.16-2240**，外盘 `D-Development/AgentTrials/D-REL-01/run-20261216-nonvisual-r2/candidates/39a740ec641d55e7938c1a6d03ed9c97553ea915/D.app`。请从此路径打开，只用独立副本。回退为下方 R1。

已改超限取回、导出中断恢复、历史归档、下载与联网意图、节点声明和供应校验、启动与临时对话。隔离真实 72B 接入未进入正式目录。仍缺普通包两条主链、各首发配置的同包质量与不同设备验证。产品方决定名单、许可、品牌和商店事项。停在独立验收。

## 上轮非视觉任务 · R1 历史与保护点

2026-12-16 · `codex/ui-consolidated-20261020` 从 `a45bd9e` 快进接手，只交开发分支。普通 Release **1.0 · 2026.12.16-1342**，生产 `d28afd511c800b0ddb5b12a5cc85937018eda453`。外盘入口 `D-Development/AgentTrials/D-REL-01/run-20261216-nonvisual-r1/candidates/d28afd511c800b0ddb5b12a5cc85937018eda453/D.app`。独立沙盒，保留原有应用和文件关联。视觉设计由用户与 Claude 负责。

[Mac 结果、未验项和本地证据](history/tasks/D-1.0-nonvisual-r1.zh-CN.md#mac-复核与非视觉续作)。已复验聊天容量、下载暂停与批量空间、模型目录、真实 0.5B 生成及无编辑退出。继续补撤供后的旧模板与跨后端接入、超限取回与确认重载、历史清理和中断恢复。普通包参数操作已验，独立测试宿主展开控件仍失败。

## 视觉历史 · D-UI-GLASS-04

[12 月 18 日裁定与验收](history/tasks/D-UI-GLASS-04.md#记录) 优先于下列历史停点。默认 70% / 100%，B1、B3 通过，表面与角落偏差保留。

2026-12-15 · [统一玻璃与外观设置 · R066](history/tasks/D-UI-GLASS-04.md#记录) · `codex/ui-consolidated-20261020` 从 `86cf89b1` 接续，未合 main。**第 3 节停点**。底色 70% 配合允许的透明度档位，浅色条纹仍有三处低于 4.5。等待设计方裁定下一档试测范围。保留起测值 70% / 100%，不作为通过验收的默认值。

试用包 **1.0 · 2026.12.15-1018**，生产 `8f2a67bcc69441dfdd2843ffbeb33257461a554d`。入口 `D-Development/AgentTrials/D-REL-01/run-20261215-glass04/candidates/8f2a67bcc69441dfdd2843ffbeb33257461a554d/D.app`，实图 `run-20261215-glass04/review/review.html`。保留旧包。1.0 修复线状态见下方。

## 上一批 · D 1.0 产品级修复

2026-12-13 · `codex/ui-consolidated-20261020` · [两轮试用与 P19–P80 逐项核查](history/tasks/D-1.0-plan.zh-CN.md#两轮试用核对与处置) · [七项产品选择](history/tasks/D-1.0-plan.zh-CN.md#需要产品决定的范围)。已串接原计划 13 个验收场景。独立 Release **1.0 · 2026.12.13-2328**，生产 `0e3c5416dbf05f1926ced5e2a7c5c17c776294ab`，资源 `24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564`。请直接打开 `D-Development/AgentTrials/D-REL-01/run-20261213-d1-product/candidates/0e3c5416dbf05f1926ced5e2a7c5c17c776294ab/D.app`，使用独立试用项目。

已处理上下文误拦、模型准备占用提示、思考与视频进度、画布视口及临时预览名称等。原 36 项仍按各自证据验收。优先复验 F02 历史带图与准备冲突、E08 画布手势与 R063、E02 首用返回。B/C 恢复、D 同架构独立扩展和 F 同包验收继续开放。保留首批回退，未合 main。商店由产品方负责。

### 首批修复记录与回退

2026-12-13 · `codex/ui-consolidated-20261020` 已从计划基线 `e68916f8` 完成首批修复。独立 Release **1.0 · 2026.12.13-1356**，生产 `b8087d274ee4263de70cf52f5c9a2762caa178ee`。直接打开 `D-Development/AgentTrials/D-REL-01/run-20261213-d1-product/candidates/b8087d274ee4263de70cf52f5c9a2762caa178ee/D.app`，用项目副本试用。双击项目仍打开下方旧包。

[首批修复与证据](history/tasks/D-1.0-plan.zh-CN.md#首批普通包复验与复查入口) · [36 项清单](history/tasks/D-1.0-acceptance.zh-CN.xlsx)。普通包验证了图像和数据换目录导出、重开无授权拦截、重复人工确认与拒绝。分叉状态、容量恢复及写入增长已做组件验证。下一步补普通包超限与中断恢复、R063 辅助功能状态、D 的新型号独立接入和 C 的历史写入治理。保留旧项目、旧包和独立外观分支。F 同包验收未完成，不合 main。商店、许可和外部账号由产品方处理。

## D-RUN-01 交付时的记录

工作分支 `codex/ui-consolidated-20261020` 从 `239f4def` 接续。普通 Release **D 1.0 · 2026.12.13-0036**，生产 `34db5a6ff2d3b0eed9930e3d972a3b4ae0b7437c`。试用入口 `D-Development/AgentTrials/D-REL-01/run-20261212-run01/candidates/34db5a6ff2d3b0eed9930e3d972a3b4ae0b7437c/D.app`。系统查询的中英两份 .dproject 默认打开路径均为该包。旧包 c0734fbb 保留。

[实跑矩阵与证据](history/tasks/D-RUN-01.md#交付矩阵) · [问题表](history/tasks/D-REL-01-issues.tsv)。P7、P8、P16、P18 已处理。隔离原生工作台跑到十个示例终点，九个达到目标，E02 的两个主题重复。保留 R060–065，实图及原始输出在本次 run 目录的 `review.html`。停在用户试用和独立审查。不合 main，不接入节点外观分支。

## D-FIX-06 交付时的记录

从 `6e3c3e20` 接续。试用工作分支 `codex/ui-consolidated-20261020`，普通 Release **D 1.0 · 2026.12.12-1500**，生产 `c0734fbb30e63ed78ce6f00d33eba5a59464e75d`。入口 `D-Development/AgentTrials/D-REL-01/run-20261212-fix06/candidates/c0734fbb30e63ed78ce6f00d33eba5a59464e75d/D.app`。打开后核对设置底部版本。已调用系统默认打开登记。旧普通版仍运行，两份 .dproject 的系统查询仍返回 5a7f90d4。先保存并退出旧版，直接打开上述候选；复核默认关联和 P7 后再依赖双击。
[本批规格与记录](history/tasks/D-FIX-06.md#交付记录) · [R036–R052](history/tasks/D-REL-01-issues.tsv)。独立卡片样式 `codex/node-card-20261212` @ `3ceb221c` 只交审，未合入。保留旧包 `5a7f90d4`。原试用 10–18 由用户复试，不扩做 r10 矩阵、下一批布局或 main 整合。

## r10 交付时的记录

r9 已获接纳，远端 main 读回 `c321caa61934381846070c5132a2da3eb8cef9d3`。本批沿 `codex/ui-consolidated-20261020` 施工，用户审阅后再同步 main。改动集中在实际鼠标拖放、画布边栏、Qwen3.5-9B Q4 文字请求的内存估算、旧 Quick 草稿及项目外观和系统窗口标题。[任务与测量](history/tasks/D-FIX-05.md#记录) · [逐项状态](history/tasks/D-REL-01-issues.tsv)

本轮补修生产源码为 `5a7f90d46481d78099f56a553862433e8f0b8296`，引擎资源为 `24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564`。[普通 Release](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-REL-01/run-20261206-r10/candidates/5a7f90d46481d78099f56a553862433e8f0b8296/D.app) · [补验与原始回执](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-REL-01/run-20261206-r10/review/resume.html) · [J11 逐行结果](history/tasks/D-REL-01.md#r10--j11-补验)。上次实跑包 `feded0da` 和 r9 回退 `67ebe7a9` 均保留。普通包与 Archive 已核配对。新包已从隔离空库后台启动并正常退出，Finder 对两个测试项目均读回新包。桌面旧别名仍指向 66301163，未替换。

已修正历史 Quick 与聊天记录缺内存余量字段时的读取失败，以及弹窗与后台菜单之间的点击遮挡。通过项目读回与组件检查，新包的前台交互仍缺。此前 6 条 Qwen 常驻请求均有正文，5 条由 `83ddc495` 生成，1 条由 `feded0da` 生成，6 条均在 `feded0da` 冷开读回。英文拖入节点已保存，随后的第六击未切页。补测遇到两路左键持续按下，已退出测试窗口、恢复原资料。输入恢复后先核第六击与旧 Quick，再补拖放、边栏、压力重试、旁白、壁纸和双击。见 [D-FIX-05](history/tasks/D-FIX-05.md#r10-补验与恢复)。

## r9 交付时的记录

r8 已获用户验收，远端 main 已快进至 `78246706ad0d8c71eb926241cebd2644e310489a`。r9 在同一施工分支实施，完成后由用户审阅再接纳。任务为 [Qwen 首次回答、模型名称和打开项目确认](history/tasks/D-FIX-04.md)、[546 行文字定稿](history/tasks/D-UI-TEXT-04.md)、[长聊天 F5](history/tasks/D-FIX-01.md)及[发布前走查](history/tasks/D-REL-01.md)。普通 Release 的生产源码为 `67ebe7a96168fd779cab3530ef287f1714b79c6b`，引擎资源为 `24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564`。试用请直接打开[本轮 D.app](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-REL-01/run-20261205-r9/candidates/67ebe7a96168fd779cab3530ef287f1714b79c6b/D.app)。同目录 Archive 的签名、主程序与七引擎资源已核对。r8 的普通包保留回退。双语截图与模型逐次记录见[本轮审阅页](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-REL-01/run-20261205-r9/review/review.html)。麦克风留到 r10，Finder 双击等用户实际试用，I017 按设计方决定留到 1.0 之后。

r9 中英文各三个从空库开始的真实 Qwen 对话均生成正文并经冷开读回。中英各有一次在自动思考上限后转入正文；两语的推荐设置均可用一次撤销还原整组。I012 的屏外旁白查找仍会卡死。546 行定稿已装入普通包，文字检查仍与一项大小写及两项重复命令冲突。具名材料拖入 Quick 后的错误图仍缺；缺少历史采样字段的旧 Quick 草稿保留原值，补齐推荐按钮需要将 Quick 草稿的写入接口纳入范围。[问题总表](history/tasks/D-REL-01-issues.tsv)

## r8 交付时的记录

r6、r7 已快进接纳，远端 main 读回 `8b0afce9b52ab6595da9651ce9875350e92f2327`。r8 施工分支为 `codex/ui-consolidated-20261020`。当前普通 Release 的生产源码为 `609857ad02997a2ae74f601a42cd5159a6d78c12`，七个随包引擎的资源身份为 `24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564`。普通包与同目录 Archive 的主程序、签名权限和资源身份已核对。试用请直接打开[本轮 D.app](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-REL-01/run-20261204-r8/candidates/609857ad02997a2ae74f601a42cd5159a6d78c12/D.app)。r7 普通包保留回退，r8 待用户审计后再接纳到 main。麦克风验证按用户决定放到下一批。

[H1–H8 修复与验收](history/tasks/D-FIX-03.md#记录) · [157 行中英文定稿](history/tasks/D-UI-TEXT-03.md#记录) · [35 处测试判定](history/tasks/D-TEST-01.md#记录) · [旧工作区退役条件](history/tasks/D-LEGACY-01.md) · [问题总表](history/tasks/D-REL-01-issues.tsv)

普通候选的两次 Qwen 首次对话都在 4,096 token 上限结束，思考已保存，正文为空。Finder 双击取得了目标项目，但原窗口未在五秒内显示目标画布。I012 在旁白稳定后的屏外查找再次卡死。中英文外部资料失联提示、跨卷恢复和编辑器撤销已有普通 App 证据。

普通模型库已完成 ACE 准备中退出、重开、另选型号及删除这份专属测试副本，外盘实增 38,199,173,120 字节。50 节点画布、聊天及快速生成的性能记录共有 21 个合格手势区间，另三次节点窗口缩放保留原始读数。逐次结果、未取得的指标及具名失败见[性能表](history/tasks/D-REL-01-perf.tsv)和[任务回执](history/tasks/D-REL-01.md#r8--视图更新的计数边界)。[本轮普通 App 实图与逐项验收](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-REL-01/run-20261204-r8/review/review-609857ad.html)

## r7 交付时的记录

普通候选和 Archive 已生成。产品源码为 `792f96a36835b908ad46d7e2e3fea1ea53fa7a29`，引擎资源为 `24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564`。试用从[本轮 D.app](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-REL-01/run-20261204-r7/candidates/792f96a36835b908ad46d7e2e3fea1ea53fa7a29/D.app) 启动。r6 候选和 r5 回退保留；r6 与 r7 一起等待用户审计后接纳到 main。

本轮已应用 97 行双语改写、接入 SwiftF0 显示名、修复左 ⌘ 输入残留，增加 ACE 恢复记录的安全搁置入口，并在启动和退出错误日志中隐去路径。旧工作区共享部件已移出原外壳；删层仍须满足全量测试要求。每项普通操作、失败和剩余条件分别见[修复](history/tasks/D-FIX-01.md)、[本轮三项小修](history/tasks/D-FIX-02.md)、[旧工作区](history/tasks/D-LEGACY-01.md)和[走查记录](history/tasks/D-REL-01.md)。本地证据根为 `D-Development/AgentTrials/D-REL-01/run-20261204-r7`。

中英普通 App 共走查 104 个步骤。100 项通过；两次 Qwen 首次对话都在默认 256 token 上限结束时只有思考内容；另有两项 ACE 中断步骤在对应语言下缺完整回执。两种语言各自实际生成了 Wan 视频、MRT2 音频和节点图像，并核对收藏及冷开。当时的 r7 候选仍可打开旧工作区。旧数据保留决定已落实，下一层删除须先通过全量测试。

优先看两项仍开放的一级问题：已经打开自动工作区时，Finder 偶尔没有把项目交给正确窗口；长对话的查找目标已证实在屏外，尚未完成三次合格的旁白查找。50 节点实色窗口缩放三次的主线程运行比例中位数为 95.85%，录制尚无法给出内容帧率。桌面“D 最新版”仍指向 Dec1 的旧包，试用请用本节首行的 r7 入口。

[中英逐步走查](history/tasks/D-REL-01-journeys.tsv) · [问题及验收条件](history/tasks/D-REL-01-issues.tsv) · [普通 App 实图审阅](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-REL-01/run-20261204-r7/review/index.html)

## r6 交付时的记录 · 1.0 核心流程与发行准备（2026-12-03）

本轮普通候选的生产源码为 `7935265ffaf21fca0b9cfe6596fabac8083c829c`，引擎资源为 `24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564`。[普通 D.app](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-REL-01/run-20261203-r6/candidates/7935265ffaf21fca0b9cfe6596fabac8083c829c/D.app) 与同目录 D.xcarchive 已核对。试用请直接打开此包；桌面“D 最新版”在本次核对时指向早先的 Dec1-Final-66301163。上一批普通候选 `9aafa0698444a91107377b2f0dcb144581cecfe5` 仍可回退。

已接纳的 r5 交付使 main 从 `3ec0e75c76019f5c0e24b59efb54c6f4ceb527cd` 快进至 `8dfb4aa4e947bc3d3b4bba1c943f504096478f46`。r6 在原施工线上交审。图片参考输入、ACE 启动恢复、重开项目画布、子面板外观与背景图复用已有产品修补。[核心修复与分层验收](history/tasks/D-FIX-01.md#记录) · [子面板](history/tasks/D-UI-CHILD-01.md#记录) · [问题总表](history/tasks/D-REL-01-issues.tsv) · [走查及打包](history/tasks/D-REL-01.md#记录)。

外盘证据根为 `D-Development/AgentTrials/D-REL-01/run-20261203-r6`。第 0 段在输入恢复后实跑了 XCUITest、截图、录屏和 trace。此后系统与 HID 又同时读到左 ⌘ 按下（R017）。普通包已在隔离的空配置和有问题的 ACE 库中实际冷开并正常退出，原偏好、项目和模型库已还原。逐步走查状态见[中英流程表](history/tasks/D-REL-01-journeys.tsv)。

旧工作区退役已在 [WP0](history/tasks/D-LEGACY-01.md#wp0--旧数据可见性与退役停点2026-12-03) 遇到 R6.1 停点。已有非空未发布文稿、摘录和录音备注依赖旧入口，设计方需决定它们的查看或导出位置。当时的 r6 施工线保留旧入口及已有数据。1.0 已移除旧入口，历史项目的保留与导出见 [旧工作区退役记录](history/tasks/D-LEGACY-01.md)。

## r5 交付时的记录 · 顶栏、子窗口玻璃与文字校对第一期（2026-12-03）

本轮普通 Release 为 `9aafa0698444a91107377b2f0dcb144581cecfe5`，随包引擎资源为 `24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564`。应用位于 `D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/candidates/9aafa0698444a91107377b2f0dcb144581cecfe5/D.app`。上一批 MENU-01 和 GLASS-02 已获用户接纳，main 已快进至 `3ec0e75c76019f5c0e24b59efb54c6f4ceb527cd`。本轮产品在施工分支供审阅，用户确认后再接纳到 main。当前普通 App 的实际见证按任务分别登记。[顶栏与点击](history/tasks/D-UI-HIT-01.md#记录) · [子窗口玻璃](history/tasks/D-UI-GLASS-03.md#记录) · [文字校对](history/tasks/D-UI-TEXT-01.md#记录)

本批验收入口见[普通 App 实图与实测值](/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-UI-HIT-01/run-20261203-r5/review/delivery/review.html)。玻璃 84 个测值均符合峰值要求；未保存提示叠加后的固定点差 7。英文实图覆盖 55/89 处迁移文字。普通按钮网格有 1,992 个不同位置通过。当前 Mac 持续读到左 ⌘ 按下，余下物理点击待系统输入恢复后续验。

## 前一批已接纳候选 · 菜单与左右边栏

MENU-01 r3 的菜单修正和 GLASS-02 r1 的边栏着色已进入同一普通 Release。产品源码为 `cddaaf775339e02abc52c1ce75572f3ea0d87c15`，资源为 `24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564`。试用入口为 `D-Development/AgentTrials/D-UI-GLASS-02/run-20261203-r4/candidates/cddaaf775339e02abc52c1ce75572f3ea0d87c15/D.app`。WP9 普通对照保存在 `D-Development/AgentTrials/D-UI-MENU-01/run-20261203-r4/candidates/cb5774f182ac4e44801af2483e57d18519ed25f1/D.app`。本段保留上一批交付时的试用路径。

菜单可见区已覆盖两种语言，四类样例均在普通 App 中实际比较了“更多”和右键。侧栏取实测着色下限 0.70，默认通透度下的最强染色由深浅各 16 降为 8 和 5；导航、全局胶囊、输入框及收起开关的固定点差值均为 0。菜单的键盘缩放已读到 100% → 83% → 100%；Escape 收起菜单后焦点落到未识别的 AXGroup，原搜索框焦点恢复仍开放。三个外观组件方法未通过，包括已登记的两个宿主焦点问题和一个原生玻璃上离屏读不到选中标签悬停像素的问题。逐项菜单动作、真实截图、普通 App 读数与测试边界见[菜单验收](history/tasks/D-UI-MENU-01.md#menu-wp9-r3)和[边栏验收](history/tasks/D-UI-GLASS-02.md#记录)。

已接纳的 GLASS-01 在远端 main `e31b16a257259abc63bdf5860b33d33fcd4ccfd5`。上一批 MENU-01 r2 与 DIAG-02 的依据保存在[停点 B](history/tasks/D-UI-MENU-01.md#menu-r2-stop-b)和[颜色对照](history/tasks/D-UI-GLASS-DIAG-02.md#r3-光学验证与默认材质交付2026-12-03)。

## 12 月 2 日交付时的历史状态

施工线从 `850189eadf9f63143e804199f50b930ed3040c73` 接续。用户已选择 XCUITest 免逐次本人认证；同线普通候选 `36f470a1` 在具名图像项目中通过 material 场景。截屏、单窗口录屏、AX 读控件与发送按键、系统外观往返、外盘原子读写、开发密钥签名均已实测。证据在 `D-Development/AgentTrials/D-UI-GLASS-01/run-20261202-r19-closeout/preflight/` 和同级 `tests/permission-material.xcresult`。[本批记录](history/tasks/D-UI-GLASS-01.md#glass-r19-start)

普通 Release 与归档的生产源码为 `e31b16a257259abc63bdf5860b33d33fcd4ccfd5`，资源为 `24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564`。同一候选串行跑完停点 B 九场、WP7 五场和本次三场，17 场各有 XCTest 方法通过记录。14 张实图已整理供远程目视；用户确认前保留现用桌面入口和 main。[普通候选、读数与实图](history/tasks/D-UI-GLASS-01.md#glass-r19-native)

**待用户与独立审计决定（D-I018）**　同一版 D 在全新外观配置中采用玻璃，在缺少本地材质字段的旧配置中沿用预混实色。已在同一普通 Release 分别冷开：前者勾选“玻璃”，后者勾选“实色”；退出后均保留原配置。是否统一材质、旧偏好如何过渡，由用户和独立审计在下一任务裁定。[诊断记录](history/tasks/D-UI-GLASS-DIAG-01.md#appearance-defaults)

**玻璃根因诊断已交审。** 普通包与独立 DEBUG 分别完成 28 组红蓝对照。玻璃侧栏在部分条件下随窗后颜色改变，旧配置实色五点相同。已测时刻窗口均不透明，合成图中的条纹可透过玻璃；实屏两端见证仍受无关浮层阻挡。此次只诊断，默认材质统一和后续改动交下一轮裁定。[图片、逐点表与三个假设](history/tasks/D-UI-GLASS-DIAG-01.md#optical-results)

英文工作流左侧的 Video 露出半个，位于“已登记条目”的**模型类型筛选**，实现是 `SharedLibraryBrowser.modelGroups` 中的横向滚动按钮。它与顶端页签分属两个控件；用户决定留到下一批与独立审计一起裁定。Klein Q8 的两张可读 JPEG 参考图触发“参考 PNG 已损坏或数据不完整”，原始专属输入与失败请求保存在上一轮证据，另作产品问题处理。工作流菜单混合键盘与 AX 输入后父行高亮不随已打开子菜单更新，在 [D-UI-MENU-01](history/tasks/D-UI-MENU-01.md) 处理。

**菜单停点 A 待审。** 已对照两版设计基准和现行代码，整理 1,702 行双语提案，覆盖 1,632 个旧键，逐项区分动作、对象、删除后果及语言包库存。跨项目窗口中文名及菜单差异待裁定。当前可试用版本仍为上述玻璃候选。[停点 A 记录](history/tasks/D-UI-MENU-01.md#menu-wp0-stop-a) · [双语 TSV](history/tasks/D-UI-MENU-01-copy-changes.tsv)

## 玻璃界面阶段 3 · r1.8

WP8 与 WP9 的普通 Release 源码为 `36f470a17498e11e97ddff7a44b8ab892ab5a40a`。本轮审阅目录为 `D-Development/AgentTrials/D-UI-GLASS-01/run-20261202-r18-wp89`，其中的 `review-36f470a17498e11e97ddff7a44b8ab892ab5a40a/review.html` 汇集中英深浅的菜单、弹窗、设置与测量。候选已完成四种快速生成、聊天、四步工作流，以及视频、音频、单次文字收藏的写入与冷开查找。[r1.8 交付与差异](history/tasks/D-UI-GLASS-01.md#glass-r18-wp89)

256 pt 英文右栏有四个选中状态放不下，八处既有居中浮层没有可沿用的锚点。需本人认证的 XCUITest 待用户在场后串行补停点 B 九场、WP7 五场。两份原审阅包保留，待用户补看。[停点 B](history/tasks/D-UI-GLASS-01.md#glass-stop-b-r16) · [WP7](history/tasks/D-UI-GLASS-01.md#glass-wp7-r17-native)

- 独立项目打开问题：Finder 打开文件、重新打开窗口后，以 ⌘O 打开同一具名项目，画布可能持续显示“正在读取项目工作流…”。WP0 普通包与停点 A 调查均已记录；直接从 Finder 冷开同一项目可进入画布。后续独立检查 `WorkflowHostView` 和 `ProjectSession.openWorkflow()` 的项目任务归属。本玻璃界面任务保持现行打开逻辑。
- 聊天重生成宿主的末条消息边框断言按 WP0 与端点隔离对照归为既有问题，与 I012 并列。WP7 的 1100 × 700 英文空画布图文已在可见中栏居中。桌面“D 最新版”仍为 12 月 1 日日用候选。

## 当前交付：模型文件二选一与既有工程收口（2026-12-01）

施工树 `/Volumes/CodexProjects/Codex/D-Worktrees/D-UI-CONSOLIDATED-20261020`，分支 `codex/ui-consolidated-20261020`；起点 **5303749e126e51a788562976ed3ea011d6eb3664**。生产 **66301163da6d2995f6c9ed6a70d21591d4aeef3f**，资源 **24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564**。正常候选 `/Volumes/CodexProjects/Codex/D-Development/CurrentD/Dec1-Final-66301163/D.app`；桌面“D 最新版”已读回并实际冷开。完整Archive为M01/Archive-66301163/D.xcarchive，Release/开发签名/沙盒/七引擎/零权重/无测试诊断残留及双架构符号已核。最终文档SHA、远端main/施工分支精确读回见CurrentD/receipt.json与M01/final-delivery.json，不回填包内生产标记。

- **文件规则与错误修补**：持久权重处理共用原文件/独立副本门禁；全局自动低内存不代替复制许可。ACE完整依赖、F32分层数据、容量、准确复用、取消和保存恢复归同一安装。错误参数/系统码按原原因传递。新下载明确同意后的应用任务准备已接线，旧filesOnly意图不变。完整Content同步失败保留、同一复制入口重开空白、完成提示随语言变化均已修正。
- **普通App与真实模型分层**：8dde正常界面创建完整副本并隔离专属QA原目录后，准确ACE 6秒/50步生成、播放、保存/正常Quit/冷开通过。e1e另完成同配置新请求BB172313并播放/保存Quit；无许可原件在global allow下仍弹复制门禁，取消零新增/零推理，输入与结果保持。最终663冷开同四条运行、同WAV摘要并播放至288000末帧；Wan表单中英禁用原因/容量、同一B427复用/取消零新增、已有成功提示即时切语均已实看。663只改提示显示，未冒称重跑GPU。
- **文件与保留**：完整ACE副本D185BC02…共56文件、38,174,169,002 B，含原格式组件和F32分层，未隐藏额外权重。历史16,675,878,809 B局部decoder保留供历史回退/恢复，不能当完整模型；QA原件已恢复，用户原件未动。只删除本轮7个确证被替代的App/资源包体，逻辑18.675GB、同卷可用净增5.748GB；既有接纳规则另退役e1de旧候选（未单独量得其净增）。当前外盘约445.123GB、内盘5.551GB可用。模型/项目/原始证据/缓存/符号不删；70ab/e1e残余归档仅历史元数据与符号，不再称完整Archive。有效回退c07与4898等具名反例已核保全。
- **仍开放**：I012未取得即时可确认的VO Find控件/输入，未提交无资格查询；正常布局日志不能定位旧循环创建者。I017排除错目标/错导出，但拖动段缺可归因的提交/内容呈现；没有新性能修复。Qwen温热约64.9%阶段墙钟为权重物化/建图及安装，不能全归物理SSD；选择性读取候选慢约2.1倍已撤净，生产不冒称加速。SA3文件与单位增益离线混音逐位一致，设备听感未验。
- **具名未验**：空库普通App的新下载→准备全组合，需要正常独立账户/空库及准确下载预算；当前已有库不可改成空库。首次运行中确认复制→新建→生成的普通正向完整组合未亲跑；管理器真实创建/断源、运行时取消/已有许可复用、组件正向分别有效。详细位置、已尝试方法及最小下一条件见任务/矩阵。正式账号、许可证/公开资料、用户体验各自保留，不以模型权重许可阻塞。
- **证据与协作**：M01=`D-Development/AgentTrials/D-UI-CONSOLIDATED-01/run-20261201-model-files-closeout`；入口 `native/final-663-native-result.json`、`final-package-66301163.json`、`final-readonly-review.json`、`evidence-gallery.html`、`own-intermediate-retirement-result.json`。用户已允许多个角色按范围并行，Lead整合，Mac/构建/GPU按冲突串行；[任务](history/tasks/D-UI-CONSOLIDATED-01.md#model-file-use-20261201)、[矩阵](RELEASE_MODEL_MATRIX.zh-CN.md)、[性能记录](history/investigations/D-PERFORMANCE-ATTRIBUTION-01/regression-20261022/README.zh-CN.md)保存有限结论。个人scheme未改。QA已保存关闭，31520与桌面冷开31669均正常Quit；简中/ask恢复，输入源与VO未新增改变，无当前必须本人处理的系统步骤。停在用户试用/独立审计，不恢复暂停文案、不发布、不操作正式账号/支付/可见性。

## 11月30日历史交付：统一语言包阶段 1（2026-11-30）

`D-UI-I18N-PRINCIPLES-01` 已完成本批迁移、定向检查及普通 App 双语验收，待用户试用与独立审计。[任务回执](history/tasks/D-UI-I18N-PRINCIPLES-01.md#final-acceptance-20261130)列计数、分级与范围外问题；不因此关闭 I012/I017 或开始后续阶段。

- 开工 main/施工分支共同基线 **69156f7b9179694779b2c440271f12db594b2543**；唯一写入树 `/Volumes/CodexProjects/Codex/D-Worktrees/D-UI-CONSOLIDATED-20261020`、分支 `codex/ui-consolidated-20261020`。生产 **c07d00a710d04b8d466c0b0c17ccfac46420af7e**，最后文档交付/远端读回见 `CurrentD/receipt.json` 和 N30/final-delivery.json，不回填包内生产标记。根目录旧 inference-foundation 与个人 scheme 保持。
- 桌面“D 最新版”已实际打开 `/Volumes/CodexProjects/Codex/D-Development/CurrentD/Nov30-I18n-c07d00a7/D.app`；资源 **a1226881d0c6d19d8750f239cd484dd7bb8de447155409eb05acafa0f8b2b227**，完整 Archive 为 `N30/Archive-c07d00a7/D.xcarchive`。Release、strict/deep 开发签名、七引擎、零第三方权重、无测试/诊断注入及双架构符号已核。
- 六项计数450/851/475/197/62/1均降为0；专用分支13、圆角112、plain按钮38未增加。中英各8067键；稳定错误code/参数、模型说明、默认命名和B7共用key已接线。原始诊断留存储/日志，显示不再反查中文原句。
- 同一普通包取得中英各15张验收图：项目、四种Quick、聊天、示例、功能库、模型库、设置与五类实际错误。旧项目独立副本21个内容文件及原15份流程文件未变，新快照仅修订标识变化；新示例保存冷开保留名称/连接。普通新建、错误操作、保存/Quit与桌面冷开已实做，不是离屏或AX文本代图。
- 完整8067-key `ja` 文件通过组件和单独签名夹具App的文件发现、选择、正常Quit/冷开；106个Mach-O section与普通包相同。它是带前缀的发现夹具，不是正式日语翻译，不随普通包发布。稀有错误仅定向组件/源码级，不称全部普通App触发；本批未重跑GPU或StoreKit，沿用未受影响证据。
- 最近可用回退为 `Nov27-Copy-e1de72e7/D.app`；4898保留为最新合格I012反例，745/f928/5607与既有具名对照仍保护。接纳删除集合为空。普通QA实例73642/74364/74777及独立语言夹具74544/74698均正常退出，最后普通语言简中；输入源/VO/全局ask未改变，无新增本人步骤。
- N30=`D-Development/AgentTrials/D-UI-CONSOLIDATED-01/run-20261130-ui-i18n-principles`：`native-acceptance.json`、`evidence-gallery.html`（30张双语原图）、`native/actions.jsonl`、`metric-comparison.json`、`final-package-c07d00a7.json`、`package-language-check.json`、`old-project-cold-final.json`。范围外专用分支逐组在任务回执；节点划分/operationID/布局未改，旧名称不猜改。README原图不冒称本轮重新采集。

## 11月27日历史交付与沿用结果

更新：2026-11-27。上一轮Qwen官方设置、I012/I017有限调查与低内存补验已形成 **b712c80cac5fac7946d94b466b5d6acfb47e70ec** 交付点。本轮串行实施用户批准UI文本第1–20组，归I013；21–40未批准、不实施。唯一Lead写入与Mac操作，一位非实施者只读固定快照；不重新运行未受影响的GPU矩阵。

## 11月27日历史对象

- 施工树 `/Volumes/CodexProjects/Codex/D-Worktrees/D-UI-CONSOLIDATED-20261020`，分支 `codex/ui-consolidated-20261020`；开工main/施工分支均为 **b712c80cac5fac7946d94b466b5d6acfb47e70ec**，本批生产提交 **e1de72e705c1ebd46f0b5ede36a4fdda592a10be**。最后文档提交与包内生产身份分别记录。
- 本批证据 C27=`D-Development/AgentTrials/D-UI-CONSOLIDATED-01/run-20261127-ui-copy-01-20`。31项双语正文更新，52个指定帮助条件及文件详情重复段删除；正式中英各5766键，重复键/键集/占位符/帮助引用通过。第9条分流归档、缺记录、运行/保存、缺消息与缺种子，冻结请求保持；历史错误原文继续精确识别。
- 定向19项UI/错误/帮助测试与4项Workbench方法（含3种种子情况）通过；非实施者只读复核固定16文件通过。新普通Release/完整Archive、签名/包内文本/双架构dSYM/七引擎/零权重已核；同包中英代表界面、实际新建/导入/选择保留草稿、保存/正常Quit/桌面冷开通过。稀有错误分支按组件或源码/资源级记录，不冒称普通App全部触发。
- 11月27日当时桌面 `/Users/lfrledh/Desktop/D 最新版` 已读回 `/Volumes/CodexProjects/Codex/D-Development/CurrentD/Nov27-Copy-e1de72e7/D.app`；生产为上述e1de，七引擎资源继续为 **a1226881d0c6d19d8750f239cd484dd7bb8de447155409eb05acafa0f8b2b227**。完整Archive `C27/Archive-e1de72e7/D.xcarchive`，构建 `C27/release-final/build-report.json`，门禁 `C27/final-package-e1de72e7.json`；最终文档交付SHA/远端读回另记CurrentD/receipt.json，不伪改包内标记。
- 4898为已验最近回退，745作为仍开放I012的旧基线额外保护；f928及825de3/d4ebddb/5d8ced/5607具名对照、模型和用户资料保护，本批接纳未删除App。个人scheme内容与未暂存状态保持。
- 上轮证据 N27=`D-Development/AgentTrials/D-UI-CONSOLIDATED-01/run-20261127-qwen-chat-low-memory`；其普通App/GPU/保存冷开与失败证据按本批影响继承，以下为前轮有效结果和仍开放项。

## 11月27日历史结果与当时剩余

| 项目 | 实际结果 | 仍缺什么 |
|---|---|---|
| Qwen3.5-9B Q4 | 补topK/minP/presence/repetition持久化、普通配置与重现接线；存在惩罚只计本次生成、不含prompt、不限20。准确官方参数/32768额度/seed42三档22、8142、16379输入均自然EOS结束并有正文，输出2282、8269、4735。短档普通App保存/Quit/冷开；长档同生产后端受控真实GPU。 | 默认未改；旧小额度无正文不等于丢正文。约2.1token/s的分层路线下短样本等正文约18分钟。尚未隔离GPU/读取/采样各自耗时；不将“预填充＋首ID返回”冒作纯预填充。新默认策略交用户决定。 |
| I012历史卡死 | 早先限定滚动负结果保留；最终4898原QA取得合格VO Find：sample30逐字读回、即时确认焦点至Return约25微秒，随后AX空/单核持续、正常Quit失败，已核保存内容后定向恢复。 | **仍未修复。** b18同资格失败，48e4完整撤回。最后单次内层诊断确认SwiftUI更新链将clip上移195pt，随后报告范围增加820pt，但未定位循环属性创建者；不能据此猜改高度/阅读/焦点。下一条件是保留故障的最小源码构造或该属性来源证据，由Lead负责；VO关闭、原SCIM输入源恢复。 |
| I017 resize | 12秒Animation Hitches可以保存、重开导出并关联真实输入；无有效最终内容呈现/FPS表。新详情观察对照没有稳定收益，且B存在场景差异，已完整撤回。 | **仍开放。** 现有链只能证明更新/主线程停顿，缺失效创建者及内容最终呈现归因；不再重复旧冻结/缓存实验。用户手感接纳另列。 |
| Stable Audio Small Music | 补迁入音频创建页的同一加载方式选择。557普通包原模型、显式分层6秒/8步/CFG6/seed42完成；最终4898冷读保持同doc/job/asset/摘要，真实播放0→2.9→6.0秒。WAV与原常驻参考字节相同。 | 不代替听感接纳；浮点峰8.39与旧参考相同，不称无削波。创建页既有中文状态/候选名漏接列I013，不冒称全界面本地化已通过。 |
| LTX2.3 Q8 | 最终4898普通App完成保留ED2准确副本、512×320/25帧/30步，automatic/12GiB单次同意；全解码、播放、保存、正常Quit和冷开同成果再播放已验。 | 作品质量仍待用户；低频RSS峰4.183GB、系统压力含normal/warning，不称完整App峰或全程无压力。 |
| Wan512 | 512²/17帧FP32 VAE峰7.824GB已测，策略v3只补准确几何；832×480历史普通成功有效。最终4898正常界面512²/17帧/50步请求8096C516完成，automatic/12GiB单次同意、FP32 VAE，17帧全解码/播放、正常Quit及冷开同成果再播放通过。 | 普通执行MLX峰7.812GB；provider峰RSS2.185GB与低频采样0.559GB分列，不相加、不外推所有几何或用户质量接纳。 |
| 旧加载策略显示 | 4898使旧缺字段节点实际fixed/resident/staged时显示相应兼容值；新建automatic与明确手选保持，六个消费者共用纯投影，不改冻结/存储。 | 2项UI、21项配方/服务组件和只读审查已过；不泛称所有历史项目亲跑。 |

## 证据与边界

- [当前UI文本1–20增量](history/tasks/D-UI-CONSOLIDATED-01.md#ui-copy-01-20-20261127)、[前轮三档数据](history/tasks/D-UI-CONSOLIDATED-01.md#2026-11-27-官方思考参数历史组合与低内存补验固定交付)、[模型矩阵](RELEASE_MODEL_MATRIX.zh-CN.md)、[性能记录](history/investigations/D-PERFORMANCE-ATTRIBUTION-01/regression-20261022/README.zh-CN.md)、[唯一D-I清单](FAILURE_AND_PERMISSION_AUDIT.zh-CN.md)。N27/qwen/comparison-final.json与window-speeds.csv保留生产端32个速度窗口；每窗按N−1个间隔，EOS不计yield输出。
- MLX峰、进程RSS采样与系统压力分别记录，不相加；三档使用同一分层路线，未显示持续降速，单样本不能外推全部长上下文。8k/16k不是普通UI双跑；运行时任务释放不等于allocator全部为零。
- 无效实验/采集资格失败保留原因，诊断改动撤净。I018仍用户暂缓；NODE/PAN改善、ZOOM多数满意反馈不改。README已认可，未变化18图保留真实来源，不称本轮重拍。
- 本体免费、五档自愿打赏、Apple真实结果、零权重、准确精度、低内存知情选择、部分成果和运行原图保护保持。正式账号/证书、第二Mac、名称/许可证及公开联系方式按既有项单列，模型权重许可不重新开放。

前轮4898包、桌面冷开与正常退出已核；当时简中、SCIM、VO关闭和全局ask已恢复。前轮仅退役10个中间App包体，外盘实测净增11.721GB、批后可用546.634GB；当前/回退/反例、模型和项目保全，详见N27/intermediate-retirement-result.json。沿同线提交/推送及正常FF main，精确远端读回与完整交付SHA见CurrentD/receipt.json；不强推或整合分叉。没有标签、商店、收费、部署或可见性操作。本批e1de的两次正常Quit（530/1239）与桌面冷开完成；最后为简中，输入源/VO/全局ask未改变，未留QA窗口。C27/native-acceptance.json按普通App/组件/未触发分别记录；交用户试用和独立审计，不代替体验接纳。
