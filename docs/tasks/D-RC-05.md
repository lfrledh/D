# D-RC-05 · 1.0 修补与架构合流

2026-12-29。按交换仓当前指令逐项接收试用反馈，逐项回读分支。证据根为 D-REL-01/run-20261229-arch-tail/logs。下列受控检查均不代替普通应用试用。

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
