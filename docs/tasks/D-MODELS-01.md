# D-MODELS-01 · 扩展分支实测

## 来源与文件核验

12 月 29 日清单按交换仓 64b4247b 修订。仅选定组件，不执行来源仓脚本。慢盘舟的 D-Model-Storage/D-MODELS-01 下核对了 137 个选定文件 123,383,899,830 字节，另有 10 个 Qwen4 配置文件 24,154,447 字节。合计 114.93 GiB，包含之前已核文件。未下载 Qwen4 权重。另在原盘只读核对 Wan2.2 和共用编码器 12 件。文件到位、引擎接入、数值、三个真实输入和签名应用分别验收。此表只证明文件。

| 仓库 | 修订 | 件数 | 字节 | 文件清单摘要 |
|---|---|---:|---:|---|
| Tongyi-MAI/Z-Image-Turbo | f332072aa78be7aecdf3ee76d5c247082da564a6 | 19 | 32848305533 | 49733a674a41c00b6c183bc7847eaebbc44053c89ba04a1b3a6bd35c632c9d20 |
| mlx-community/ZONOS3-Mini | c3b1320037be83fdbe57586bd6678573de1789f4 | 34 | 1362968030 | 0862e1a80ed3e197aac3e56ba2af2055266aed83b73a071927782175fd8ef5c0 |
| kandinskylab/Kandinsky-ImageSR-2.0-Flash | 18fa6a871d88c80bc02c92cfe36e8d8eaf98bff6 | 5 | 4240607181 | 653a9251d9087ea8ef5f4d979ce3f07e26ec007475935217ca80efff72366d81 |
| baidu/Unlimited-SVG | 63a509cb38ff64917dbc76662bf2fdf4856e47b2 | 8 | 6683919635 | f202ee43a2ec66a636f5e96e47523c5353a33667808f4963e42f97e16019e7c5 |
| google/magenta-realtime-3 | d432ee581d834114ee99e1b11cca1b1d91f5b61b | 11 | 4048778699 | cb866e1d98fd4eddd2fbe90a674a964b4d3557ce431224f9cdd55899c371ada9 |
| mlx-community/gemma-4-12B-it-4bit | 73bcf09092aa277861d5a191b989b666f7f32e8f | 9 | 6773371194 | 01a69e456a8e08441669c5b6455f2e2d9c5e435971832c7ccc19d373c6a76f96 |
| OpenMOSS-Team/MOSS-Image-SFT | f972bd4b4b9e3852133cc5da954d87bc32cd8fb9 | 18 | 27219772520 | 6bfa3d7f0c214f01fd15eaa3e8b49142f759ed0522a6392f96bf004301e901af |
| Qwen/Qwen-Image-2.1-Turbo | fc13ba1986fcb905854dc8de2f52eee395f49b5b | 15 | 32451599267 | d2d5ae6a8e8c9b7916575ecd80dcc702379f37032923117ce54d87c675f1f05b |
| ACE-Music/ACE-Music-V1-Flash | 24af681c6be59f85cca8213a898de2e0b854ea04 | 18 | 7754577771 | 7f44a17ec7bb4ea983133067d0c31c5c596a2c4c8ad5b57207e58ece2cb7b496 |
| mlx-community/Qwen4-35B-A3B-4bit | 8f55c0174eea7d6ee46ccaefdc1b59b219800209 | 10 | 24154447 | 5c8068d9764f6adee881eaf76e8f44d8fa3566f31193a05ce7622f71f851d745 |

证据根 D-REL-01/run-20261229-arch-tail/downloads。download-final.json 摘要 f5352d57a592dc0ff9b74578090d2299b0ed4b191a4b5c57b0760f4151cbd82f。逐文件校验及固定修订见 plan-v2.json、receipts.jsonl、source-manifests，许可原文位置见 source-licenses-v2.json，张量形状、偏移和分片索引见 tensor-final.json，已有视频文件见 wan-local.jsonl。Qwen Image 2.1 使用官方 Turbo 版。没有把其他精度或普通版当作本次输入。

## 扩展线实跑与反例 · 12 月 29 日

- Z-Image-Turbo 在 5f8a2810 用固定夹具核分层选择、数值及坏请求。第一次合成夹具把共享词表写成不共享，按所选分片索引修正输入后通过，参考值与容差未动。日志 z-small1、z-small4。
- 首次真实运行 cd95ddf8，512×512、9 步、seed 42。约 13 分钟时测试子进程 physical footprint 31.5 GiB，峰值 32.6 GiB，普通堆分配 30.7 GiB。只终止该子进程，未获得图片。见 z-run1、z-run1-memory。相同独立任务用 384 MiB 输入核摘要，逐块 FileHandle 峰值 408191744 B，改为循环使用同一缓冲区后 3080672 B，两个 SHA-256 均为 3201548f7070f0ae5adf2c869b15df99b5f85ca51feda443c1597c130976619a。见 digest-probe1。cd500beb 统一文件核验，保留校验中取消、身份和尾段检查。这个微测未证明真实执行峰值已达标。
- 384e9f73 抽取图文快照。增加 Gemma 4 12B 4-bit 独立 MLX 适配器，按原模板、抑制项和三种结束标记解析。常驻执行，未提供分层路径，尚不对用户开放。gm-sm1 报可选字段无默认值，改为声明明示默认，gm-sm3 三组 26、5、3（两条真实任务按条件跳过）。小规模数值、实权重质量和普通 App 另验。
- 先前下载清单外补齐同一 d432ee58 的逐帧编码器与初态，新增 106135848 B。两文件名、SHA-256 在 logs/mrt-steps.log 和 downloads/receipts.jsonl。此前清单的 11 件仍是下载当次快照。未执行仓库附带的脚本。

### Gemma 4 12B 4-bit 独立引擎实测

试验适配器 1b1d8fc8。第一次改写失败后只改测试入口，允许用环境变量明确指定该次测试的输出上限。三条输入均为本轮自有测试，seed 42，12 GiB 预算，原始权重从舟直接读。耗时从 engine.run 到返回，含校验与加载，不等于解码用时。每次起独立进程，峰值只计 MLX，单位为字节。证据在本轮 logs/同名.log、tests/同名/result.json，含输入、终止码、正文和原始输出。

| 测试 | 输出上限 / 已生成 | 秒 | MLX 峰值 | 判定 |
|---|---:|---:|---:|---|
| gm-real1 中文问答 | 512 / 34 | 122.97 | 6870756519 | 106 正常结束，解释了海面月光反射 |
| gm-rewrite 英文改写，开思考 | 512 / 512 | 149.98 | 7088282853 | 失败，额度耗尽，无正文 |
| gm-rewrite2 原题原种子，开思考 | 2048 / 636 | 162.03 | 7088282853 | 106 正常结束，正文为 We’d love for you to join us at the observatory this Saturday evening. |
| gm-look 图文 | 512 / 27 | 129.99 | 7625479809 | 106 正常结束。原图 Vendor/flux2-swift/examples/klein4b_i2i_cat.jpg，核对灰猫、黑墨镜与背景 |

没有调整用户默认值。尚缺小尺寸参考数值对照和隔离签名应用全链验证，保持未供应。
