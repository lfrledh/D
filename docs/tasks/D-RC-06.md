# D-RC-06 · 1.0 收尾

本轮在 `codex/arch-20261228` 从 `01bf011e` 接续。试用问题以 D-exchange `c2d2a889` 为起点，修改后逐项拉取。原始记录保存在外盘 `D-Development/AgentTrials/D-REL-01/run-20261231-rc06`，下文以此目录为根。1.1 单独走 `codex/ext-20261228`。没有合入 main。

## 试用更新

新容器能跟随接进来的内容选择类型。视频从空提示词开始，音频缺少描述时先给填写提示。添加模型与关闭面板的操作简化了。歌声可以接着改歌词，音频结果显示波形，等候排队的时间单独计算。绮萱整套文件和 Small SFX 已放好，仍需要在应用里选择要用的模型。

## 第一批

- N01–N11 逐项提交和失败复验见 [D-RC-05 末段](D-RC-05.md) 与 `logs/n01-*`、`logs/n02-*`、`logs/n348-*`、`logs/n08-*`、`logs/ns2-*`。这是组件、脚本与打包核验，界面和真实模型另记。N11 两条线共用，由 1.0 向 1.1 正向合并。
- N12 更正旧记录。未登录即可从固定修订 `da6edc54ddba10bfd79a077102ded687f80e882b` 取到音效权重，919,193,814 字节，SHA-256 `7e702d2640699a57fe436ca975fda16832040ba568c1e092c2ae826987558118`。舟盘 `D-Model-Storage/D-MODELS-01/stabilityai/Stable-Audio-3-small-sfx-MLX` 四个文件已全部按声明复核，三个相同文件复用同卷克隆。见 `logs/sfx-acquire.log`。
- `D-Development/Models/Qixuan-2.7.0-BigVGAN` 已复制 bank、vocoder 并回读，34 个文件，1,029,861,422 字节。原教学路径未改。见 `tests/qixuan-copy.json`。
- 产品 `87f30a7b66ad17a932bdcac716ee6a1fbe67254f`。`candidates/clean/87f30a7b66ad17a932bdcac716ee6a1fbe67254f/D.app` 为桌面「D 最新版」，版本 `2026.12.31-0040`，标识 `first-test.D.preview.rc01cleanvd23dd72b`，未启动用户包。隔离 QA 为 `candidates/qa/87f30a7b66ad17a932bdcac716ee6a1fbe67254f/D.app`，版本 `2026.12.31-0040`，标识 `first-test.D.preview.archqav87f30a7b`。
- 两套 arm64 Release 的签名、沙盒、归档、符号 UUID、引擎及包内清单已核，资源 `e760c4f2d21c4fe49f22d47430a0148480d171980bf4bfedd7784bf2beec32c2`。23 个供选配置的身份、修订、任务保留，MRT2 默认 100 帧改为 250 帧。隔离包首次启动与旧项目副本打开、正常退出、冷开和原件摘要检查见 `review/rc06-87f30a7b-*`、`tests/s46-3-open.json`、`tests/model-matrix-87f30a7b.json`、`tests/desktop-87f30a7b.json`。旧档的 3 份读回内容一致，未改动时的严格字节检查**失败**，详见 logs/early-first.log、logs/cold-three.log 和 logs/early-user-link.log。未把读回等价算作不写盘通过。原桌面回退 `eecd4a40` 保留。

### N12 · 已实跑

0040 隔离 QA 使用新建的具名测试项目，系统文件面板直接使用原文件，等待校验及添加完成。用 Small SFX 提示生成，添加预览容器，收录生成的声音并从项目资产库添加到画布的同一资产接入原始音频端口。变体和重绘强度 0.65，6 秒、8 步、种子 42，重绘范围 [2,4) 秒。三次运行各选中对应批次，播放位置各连续增长六次采样，保存后正常退出，冷开复查三份记录及文件。三份 44.1 kHz 双声道浮点 WAV 各 264600 帧，摘要各异，安装编号相同，重绘区间前、中、后变化帧数为 0 / 88200 / 0。未评价听感。

| 操作 | 确认运行至观察到完成（秒） | D 采样最高 RSS（KiB） | 引擎子进程采样最高 RSS（KiB） |
|---|---:|---:|---:|
| 生成 | 25.77 | 781728 | 1077152 |
| 变体 | 38.29 | 364160 | 1089360 |
| 重绘 | 13.14 | 367200 | 68736 |

包含自动化操作及轮询等待。生成的引擎采样覆盖后段，重绘仅采到子进程 3 次，均不能当作 GPU 峰值。证据在 `tests/sfx-{before-quit,reopened,timings}.json`、`logs/sfx-{03,09,11,12}.log` 和 `review/rc06-87f30a7b-sfx-*`。早期输入检查发现文本栏显示 0.65 时保存值仍是 1，聚焦编辑后核对保存值再提交，没有用错误参数生成。N01 自动容器随连接显示音频已在这次实际运行中验证。

冷开后再播放第三批，位置连续六次增长。见 `tests/sfx-cold-played.json`、`logs/sfx-13.log`。已正常退出隔离实例。

### 架构与回归

- 块 6。只在两份 Swift 索引及配套目录与审核后的生成结果逐字节相同时，免计这两份索引。其他路径同名文件照计。手改、替换注释、链接及复制反例与扫描器测试 7 项通过，独立复核固定树 `0cf33132`。直接引用 476 → 425，含间接拼写的并集 484 → 432。见 `logs/arch6-unit.log`。
