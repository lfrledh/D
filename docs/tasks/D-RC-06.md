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
