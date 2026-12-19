# 第五轮独立验收 · R4 的图像模型复现实验

2026-12-19 · 审查范围 [a29c5994 到 59b6fbc](https://github.com/lfrledh/D/compare/a29c599487a86aed09013b6c1285070d286c0408...59b6fbcc9edc4910483005f2680dd626030add92) · [执行计划](../../tasks/D-1.0-nonvisual-r4.zh-CN.md) · [R4 回填表](../../tasks/D-1.0-nonvisual-r4-results.zh-CN.md)

[审计工作簿原件](D-R3-review-59b6fbc.xlsx)收录当时的 36 项判断、七项接口、历史场景、九项实验及外盘记录。工作簿是历史审计。用户已收到盘点和三个方案，选定的 200 GB 方案由 Mac 原任务执行。原任务收尾后按 [v2 交接说明](../../tasks/D-1.0-nonvisual-r4-ssd.zh-CN.md)继续后端，不重复调查或清理。新技术可以自带代码接入，深度思考开启时应显示本地模型实际提供的思考文字。交接和执行以本轮计划为准。

## 如何解读

[上一轮 Mac 记录](https://github.com/lfrledh/D/blob/59b6fbcc9edc4910483005f2680dd626030add92/docs/tasks/D-1.0-nonvisual-r3-results.zh-CN.md#L293-L305)为原 36 项中 4 通过、30 部分、1 失败、1 未测，阻断 19 项中 3 通过。独立复核暂保留 A01、B03、B06 的原范围，D02 的原有断言有效，新增错误输入需补。各表场景重叠，不能加总为项目完成率。

已复核代码、历史证据和清单。云端 Linux 可单独跑的八组脚本测试为 90 项通过，其中模型节点测试 13 项。完整脚本集在交接和验收两版上均有相同的 19 个测试方法报错或失败，涉及 Mac 的签名、Xcode、卷与构建环境。实机性能、断网、签名及推理结果需在 Mac 单独验证。本次实验仅测生成器的接受行为，不证明模型能运行或已有 20 项已损坏。

## 复现方法

[原始脚本，含九个命名实验](D-R3-image-check-59b6fbc.py) 与上次交给用户的文件逐字节相同。SHA-256 为 `0e5681b74432c7ee615c0f11fbf112b7812153ce367d65baeb73428a636ad852`。依赖仓库内 `scripts.tests.test_text_nodes` 创建的临时测试目录，不下载、不加载权重，不编辑正式注册表。原任务结束后，在有足够空间的独立临时目录执行脚本。脚本只创建和释放自己的临时文件。

先在包含交接文件、产品逻辑仍为 59b6fbc 的版本留一份基准。若开发线又前进，用原版本的隔离副本执行，另记实际版本。以下命令从可信仓库根执行，使用已存在、获准的独立测试临时目录 `QA_TMP`，关闭字节码写入，保留断言。

```bash
: "${QA_TMP:?请指定独立临时目录}"
export TMPDIR="$QA_TMP"
probe=docs/investigations/D-1.0-NONVISUAL-R4/D-R3-image-check-59b6fbc.py
python3 -B - < "$probe"
python3 -B -m unittest -v scripts.tests.test_text_nodes
python3 -B scripts/generate-text-nodes.py
python3 -B scripts/check-ui-consistency.py
python3 -B docs/investigations/D-1.0-NONVISUAL-R2/D-node-audit-725fcff.py
python3 -B docs/investigations/D-1.0-NONVISUAL-R3/D-node-audit-6a3dc92.py
```

单独复跑一个实验时将下面的 `replace` 改为表中任一名称。沿用上述 `probe` 和 `TMPDIR`。检查实际输出或拒绝原因。

```bash
python3 -B - "$probe" replace <<'PY'
import runpy, sys
audit = runpy.run_path(sys.argv[1])
case = sys.argv[2]
if case not in audit["OBSERVED"]:
    raise SystemExit("未知实验名称")
fixture = audit["TextNodes"]()
try:
    fixture.setUp()
    print(case, audit["observe"](case, fixture.root))
finally:
    fixture.doCleanups()
PY
```

**旧观察一致不代表修复成功。** 原脚本比较的是 59b6fbc 的旧行为。结束码 0 表示九项都复现，包括缺陷。修好后输出变化和非零结束码可能符合预期，也可能是测试入口已改。逐行解释，不能只看退出码，不能屏蔽异常。把每行目标移入正式测试并单独提交。保留旧脚本、旧样本和旧结论，不能改预期来让旧脚本全绿。若新接口不兼容，提供等价的新测试和对照表。

| 实验 | 59b6fbc 实际观察 | R4 正式测试必须确认 |
|---|---|---|
| normal | 同类 BF16 新修订可以登记 | 三份生成物有准确新身份，两遍生成相同，旧 20 项稳定 |
| unavailable | 新 BF16 的撤供标志生效 | 禁止新选和下载，旧身份、成果查看与导出仍可用 |
| q8extension | 新 Q8 被要求符合 BF16 规则 | 有效 Q8 用正确执行器登记，不能伪装 BF16，错误配置仍拒绝 |
| q8offer | 修改旧 Q8 的撤供标志，所有生成输出不变 | 有效撤供传到正式状态来源、推荐、模板和后端，新旧入口一致 |
| replace | 保留第 21 项编号，把 A 换成 B，生成通过且旧修订消失 | 在独立历史记录约束下拒绝换绑，换新 ID 则允许共存。目录摘要变化仍须复核 |
| label | 把 4B BF16 错写为 99B Q2，信息进入索引 | 拒绝规模、精度不符的标题，含双语说明错配。正确写法可通过 |
| date | 接受 2026-99-95 | 按真实日历校验，覆盖正常日期、闰日和无效值 |
| origin | 新版本引用旧版本授权材料也能生成 | 仅在确有适用证明、固定修订和可核验来源时共享，错引或遗漏应拒绝。不能凭此断言许可无效 |
| small | 两处都把权重文件标为 1 字节，仍能生成 | 拒绝不可能的权重声明，保留合法小型说明文件，运行前检查实际字节与摘要 |

R4 可采用比旧格式更明确的注册结构。若不再在旧清单写 `offered`，需对过期字段作明确拒绝或兼容迁移，并用新入口证明真实撤供。两份错误清单相互吻合或手工改目录摘要都不能单独证明正确。

## 复核入口

- [生成器与历史身份](https://github.com/lfrledh/D/blob/59b6fbcc9edc4910483005f2680dd626030add92/scripts/generate-text-nodes.py#L420-L465) · [图像配置匹配](https://github.com/lfrledh/D/blob/59b6fbcc9edc4910483005f2680dd626030add92/scripts/generate-text-nodes.py#L507-L566) · [旧图像正反测试](https://github.com/lfrledh/D/blob/59b6fbcc9edc4910483005f2680dd626030add92/scripts/tests/test_text_nodes.py#L149-L188)
- [上轮 18 项说明](../D-1.0-NONVISUAL-R3/README.md) · [上轮本机接入局限](https://github.com/lfrledh/D/blob/59b6fbcc9edc4910483005f2680dd626030add92/docs/tasks/D-1.0-nonvisual-r3-results.zh-CN.md#L181-L191) · [本轮接入验收](../../tasks/D-1.0-nonvisual-r4-models.zh-CN.md)
- 完整脚本集在 Mac 上从仓库根运行 `python3 -B -m unittest discover -s scripts/tests -v`，先为 `D_MB_TEST_TMP_ROOT`、`D_TEST_TEMP_DIR`、`D_UI_RESULTS_TMP` 和 `TMPDIR` 指定满足仓库要求的独立测试位置。记录系统、工具链、实际发现数、执行数、跳过数和失败原因。Swift、Xcode、签名包、GPU、真实文件面板及模型获取验证分别记录。

## R4 隔离复建与复核

起点 A 为开发线 9ee73d98d198756ebcffc0c9db4f7c7d28ab1302。三个压缩包只含 Git 文本差分。上游来源文件中的空格也属于摘要输入。按顺序在专用独立 A 工作树上应用。演练提交只在本机隔离线上，复核以重建的 Git 树为准。

| 顺序 | 本地提交 | 差异及应得树 |
|---|---|---|
| [文字](coder.patch.gz) | 7c659ec893d904d7992fda6060f331620f5f230d | 13 文件。coder 定义、上游证据、文件清单、目录和投影。无公共执行代码。04b2e55353abcf031fb8f9d4aeeb4fa9d6506bad |
| [独立图像](ink.patch.gz) | bfabd1bd569323740f95cf73dca098167c5dcffc | 13 文件。ModelNodes/Image/mnist-ink-f32，D/MNISTInk 三个 Swift 文件，一个签名工厂登记行，双语资源、目录和投影。fe0810045f87ba4bcff7656d77fa02ebb53066b0 |
| [复核修正](study-assembly.patch.gz) | 3d2d179cb911f605c6f7a2e731dacf8b56c9c2e4 | 同步可选实现隔离和规格说明，专属实现检查实际输入并上报未确认清理。185d3b47efa29622a68ef8ff5fd21bd24699e77a |

在独立 A 树里，以本目录绝对路径作为 REVIEW。每批核对上表树号。临时索引逐批重建已得上述三个树，见 tests/rebuild-3d2d179c.log。早期 reconstruct.log 对应先前装配版，末树不可混用。

```sh
for name in coder ink study-assembly
do
  gzip -dc "$REVIEW/$name.patch.gz" | git apply --index --whitespace=nowarn - || exit 1
  git write-tree
  python3 scripts/generate-text-nodes.py || exit 1
done
```

- 文字来自 mlx-community/Qwen2.5-Coder-0.5B-Instruct-4bit 固定 6b16732e5af5cd9bd600186ad59fa618867ef7a4，原 11 文件按清单校验，model.safetensors 为 278064920 B，SHA-256 162e6341bc937d1880cc7f76fbb80831f4fb30684345c59a7b055a5c716d25bd。
- 图像演练用 train.py 固定的两份 MNIST IDX 训练归档，来源和摘要见注册声明。在工程外以 python3 train.py DATA_DIRECTORY WEIGHTS_DIRECTORY 拟合十类、每类 16 种笔形和四个变化方向。627200 个 F32 参数，文件 2508808 B，SHA-256 960c2dc40747dddbfdeb36c5b163578d0b0b5d6a15dde91019ebaa75e39a65ff。输入为单个数字，512 × 512、四步、引导 1，不接受参考图。不能从通用图像控件推断支持其他选项。
- 两个演练模型均不进入正式清单，权重和训练数据不入库。每次比较已有条目逐对象相等。目录 SHA-256 由 21 项的 7a8e2ccfab5f54c2f7de47aa910e788339b8707a45e7754b417fa39bb33e7446 到 22 项的 ce84bfd2c674885a5990408546f6a69f537aff16c178f1b481b0914e6fb7598d。撤供仅改变模块声明及投影。声明重建与普通包运行分列。

### 用同一 Coder 接入复核反例 11、12

用上面的 coder.patch.gz 重建第一行的 21 项版本，核对树号后将其根设为 CODER_TREE。回到正常交付线的仓库根运行以下命令。只读演练节点、相关配置和来源材料，使用当前生成器的 definition 校验。临时文件不含权重。

~~~sh
: "${QA_TMP:?指定专属试验目录}" "${CODER_TREE:?指定隔离演练树}"
TMPDIR="$QA_TMP" python3.12 -B docs/investigations/D-1.0-NONVISUAL-R4/check-coder-extension.py "$CODER_TREE"
~~~

实测 E/tests/coder-confirm.log。准确的 6b16732e 首尾两次通过。把名称改成混合大小写的保留名或谎称两片但只提供一片时，即使更新清单摘要仍拒绝。根据实际配置算出 494032768，标题及声明同时改成 72B 仍拒绝。另三项分别拒绝未审阅的历史验证、权重来源修订不符及配置文件字节变化。这里核对声明与配套文件。安装及真实运算另见下文，图像处理器另看 R3 processor 实验。

### 在最终产品源码上重建升级演练

以下变体只做本地隔离演练。A 之后的公共装配修补已进入开发线，因此第二步的差分只含模块专属文件、生成物与一行工厂登记。每次均重新核对目录生成器，旧的 20 项不作身份替换。原始演练与本次演练的标识分开。

| 顺序 | 复建增量 | Git 树 |
|---|---|---|
| 20 项 | 从 7e900384f754b8d9ef1d62e664e883cb1af796bd 开始 | 907b7b439c44363b3b7e8016ab9ee3ef5d5d74c7 |
| 21 项 | 应用上表 coder.patch.gz | d87db997b84ffa6d23ec28de7cbe97d3554b3979 |
| 22 项 | 应用 [chain22.patch.gz](chain22.patch.gz) | 3c9b72f0a774404d8167c1f1563fdfdce4f68a50 |
| 22 项保留定义，9 种文字和 1 种独立图像全部撤供 | 应用 [study-withdraw.patch.gz](study-withdraw.patch.gz) | 98e2c09ec1a0625ad59ca93a642f0f088cfeabac |
| 额外撤供两种 Klein，不改精度与权重 | 在上行之后应用 [klein-withdraw.patch.gz](klein-withdraw.patch.gz) | 808f1b5eb4fb53f243c6c1e1ac9d30f3b08d10bd |

上述后三版 release-model-catalog.json 摘要相同，供应状态只改声明和生成的可用性。E/tests/study-withdraw-verify.log 单独检验 Coder、再撤图像实现、再撤余下文字的每次生成。最后一种属于整个文字类末项撤供，图像只到独立 CPU 执行器末项。

### 实际调用证据 · 2026-12-19

隔离普通签名应用 2026.12.19-1423，生产提交 3d2d179c，精确树见上表。D-REL-01/run-20261219-nonvisual-r4 下 tests/events-study.jsonl、review/study-* 和 QA/ink-out/7.png。正常界面原位添加两套独立文件。Coder 声明 orderedMessages 为 false，在单次生成里选用，不冒充多轮聊天。

| 模块 | 快速生成 | 从模型卡带到工作流 | 关闭重开 |
|---|---|---|---|
| Coder | 首次主动停止，改题后完成。mlx.text 输入 41、输出 11 token，返回代码计算 7 + 5 | 设为终点，计划确认后执行记录为 mlx.text | FB283C 开头的运行和执行器均保留。该演练版单次导出为 82 B 内部容器，触发正式产品通道修补 |
| MNIST Ink | 输入 7，记录为 d.study.mnist-ink.cpu，导出可解码的 512×512 PNG | 计划确认后由独立 CPU 实现执行 | DB9FB5 开头的运行和执行器均保留，Quick 冷开仍能选用和导出 |

该包来自框架提交与上列增量，不含后续正式线的聊天和文件修补。没有把上述操作等同于 20→21→22 连续升级或撤供验收。使用新算法但输入输出契约相同的图像接入已实证；独立图像操作 ID、额外端口、其他模态及混合资源调度仍须单独扩展契约。该实现的参考图和分层选项尚有展示范围过宽的问题，运行时由模型实现拒绝。

### 同标识逐版升级、撤供及回退

均是普通签名隔离包 \`first-test.D.preview.roll20261219\`，同一容器依次冷开。E/tests/chain.log 核对产品 SHA、20/21/22 个目录项和资源 24c4066c，签名逐包深验。E/tests/events-chain*-b.jsonl、E/review/chain*-b-*，小型隔离副本与导出在 E/QA/roll-*。正式候选 8647622a 比演练基底 7e900384 多长输入和转图菜单两次产品修正；正式包无演练模块。

| 顺序与源码 | 普通界面结果 |
|---|---|
| 20 项 7e900384f754b8d9ef1d62e664e883cb1af796bd | 空库原位选 Klein Q8，生成黄花 3E15AFC0，PNG 264330 B。 |
| 加 Coder d914fdf6486f2bb229d3201ad186f9124a894d85 | 保留旧图与安装。原位添加后切单次文字，45 输入、31 生成，02F760FD 的 TXT 82 B。代码算出 12，额外解释不符合只要代码的要求。 |
| 加 Ink 20ad626f5c19724f2082dcc5b21e495e9698292b | 前两次运行保留。原位添加 F32，输入 7，CPU 实现 A464B506 导出 PNG 34841 B。 |
| 撤供 4e1b38636dbb17d1d83e7ca3899044fc006a4db4 | 定义与安装仍在。按数字、黄花、代码依次导出，SHA-256 前缀 bbe62c0dfee1 / 9e7cd24b31aa / f25c8598bb83，均另做全文件字节比较。黄花从“以前的创作”进入。点击生成两次（图和文字各一）均拒绝，运行仍 3 条。无对应选择 / 新下载，三个模板 Text to Image、Rewrite Text、Complete Image Workflow 禁用。 |
| 再供 20ad626f | 重新打开三项安装与运行编号均保留，文字就绪。此前被撤的两种图像模块再次列在选择器。 |

**旧二进制的失败范围。** 在专用副本上另试原 21、20 两个程序，都在 ModelLibrary.swift 初始化校验返回 model.failure.modelIndexMismatch。旧程序从来没有新型号定义，不会用其他型号解释身份；此时工作台也未能打开。先保存独立快照，后逐个比对 12 个项目文件和 2 个索引目录文件，差异 0。请勿在用户数据上直接降版，更不能删安装索引或忽略校验。保留升级前成对的项目与安装记录。已有新作品时应以保留完整定义、关闭新供给的兼容包执行回退。

**兼容回退实测。** 从上表 22 项树 3c9b72f0 单独开始。只将对应 JSON 的 offered 从 true 改为 false，各步运行 \`python3 scripts/generate-text-nodes.py --write\`，再去掉 --write 验证，每步差异仅声明和 TextNodeIndex.generated.swift 各一行。E/tests/compat.log，两个包均为 2026.12.19-1735，须用完整提交区分。二者均在上面失败的同一隔离容器冷开，不重新绑定，不启动新推理。

| 调整 | 隔离提交 / 复建树 | 读回 |
|---|---|---|
| ModelNodes/Image/mnist-ink-f32/module.json | 1cb2d1cc8c5efd385933710ccbe9b77a1868d0d3 / f1b6edbcf95fac459d051d88aaa88409283dd3ed | Klein 就绪。以前的创作 → 7 已停供，导出 PNG 与初次相同。Coder 在选择器仍为当前、就绪。 |
| 继续修改 ModelNodes/Text/coder/node.json | 0d3d98d22793b3988387bd13dfa9bdbaa7694699 / c3d32a5f2ca8c51b3ccedd347c279df466f037a0 | Coder 停供，旧文本导出仍相同。原 Qwen2.5 仍可选，Coder 无新使用入口。三个安装和三条历史 ID 都未变。 |

结论仅适用于保留原声明、解码能力和安装身份的兼容回退。撤供后卡片有时显示文件或访问不可用，输入区另有版本不可用说明。可点击生成后仍被拒，不能据此称禁用状态均一致。无可选型号的空选择器需补明确的说明。
