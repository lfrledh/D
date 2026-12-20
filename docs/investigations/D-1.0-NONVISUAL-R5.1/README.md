# R5 独立审计复现材料 · 供 R5.1 使用

[执行计划](../../tasks/D-1.0-nonvisual-r5.1.zh-CN.md) · [验收清单](../../tasks/D-1.0-nonvisual-r5.1-results.zh-CN.md) · [R5 原演练及源码增量](../D-1.0-NONVISUAL-R5/README.md)

审计对象 `lfrledh/D` 的 `f8638b0c6378832be587cfe0fb96fcff16cb6b48`，普通包 F 的源码 `6f897ce9b1a39726eb12a83835cdf0c76b74e955`。云端 Linux、Git、Python 3.12.14。这里只包含独立审核使用的脚本与去敏结果。两项恢复风险来自源码审阅，必须在 Mac 用 A、B 对照验证。下列脚本不操作用户项目、真实库、App 或桌面。

## 先复现，修后再用当前提交验证

在 D 仓库根检查真实挂载、可用空间和历史提交，使用 Python 3.12+ 开启断言，禁止 Git 目录、索引和对象库重定向。将 `D_TEST_TEMP_DIR` 预先指向已存在、可写、仓库外、本轮专属的外盘临时目录。命令在同一 shell 使用。遇历史对象缺失只补取正常分支历史，不能改基线或在主工作树回退版本。

~~~sh
: "${D_TEST_TEMP_DIR:?先核验并设置专属外盘临时目录}"
test -d "$D_TEST_TEMP_DIR" && test -w "$D_TEST_TEMP_DIR" || exit 1
export D_TEST_TEMP_DIR TMPDIR="$D_TEST_TEMP_DIR" PYTHONDONTWRITEBYTECODE=1
audit=docs/investigations/D-1.0-NONVISUAL-R5.1
python3.12 -B "$audit/check-catalog.py" baseline
~~~

**baseline** 从固定 R5 提交导出最小所需输入。核对 [21 条修前观察](r5-extra.expected) 和 23 项组合。旧版的漏检是这里的预期，退出 0 只表示复现成功。固定历史对象还包括 `6a94adb75948f3790df9ec55b11df24c70af270f`。临时目录由脚本持有并按次释放。

~~~sh
git rev-parse HEAD
python3.12 -B "$audit/check-catalog.py" current
~~~

**current** 只测试已经提交的 HEAD 输入，不会检查尚未提交的修复。在未改产品的交接提交上预期失败，报告 9 条差异。先保存实际失败及原因。修正后在隔离的工作提交和最终产品提交上复测。成功要求 5 条合法观察通过、16 条负例观察拒绝，且 23 项组合测试通过。此处只核对状态，仍须在正式单测中断言字段、错误原因、合法样本和应用行为。

~~~sh
python3.12 -B scripts/generate-text-nodes.py --review
python3.12 -B docs/investigations/D-1.0-NONVISUAL-R5/verify-current.py
~~~

第一条检查工作树的实际内容，第二条从 HEAD 隔离生成并测试 20、21、22 项。对照两个命令的输入版本，记录新增的正式测试实际执行数量。使用 `scripts/test-workbench.sh` 时先核实外盘上的 `D_DEVELOPMENT_ROOT`、`D_WORKBENCH_CACHE` 和 `D_TEST_TEMP_DIR`，避免落到不合适的默认位置。按实际 Swift 测试名选择过滤器并核对命中数。

## 实验与结论

[check-catalog.py](check-catalog.py) 是本次交接增加的检查入口。它调用原始 [r5-extra.py](r5-extra.py) 和 [independent-23.py](independent-23.py)。前者会打印观察，单独执行时的成功退出并不代表误配被拒绝。后者保留独立运行时的原提交检查，给组合入口增加了显式传入已选择提交的参数。请勿取消断言或把历史反向断言直接复制为修后预期。

| 对照组 | R5 修前实测 | R5.1 应证明 |
|---|---|---|
| 合法输入 | original-20、cli original、text-base、image-base、image-offered-in-module 均通过 | 5 条继续通过。最后一条确实生成停供状态。 |
| Dev 和 Klein | Klein 对错误摘要键、中文许可、精度、无效访问类型均拒绝。Dev 对应 6 条观察被放行，含两种入口。 | Dev 同样拦截，增加英文对照。模拟更新摘要后非法 access 仍须失败。 |
| 引擎 ID | qwen2 拒绝，mlx.text 与 mlx.image.flux2-klein 被放行。 | 对齐实际运行时，补 mlx.vlm.qwen35 等保留值和自定义 ID 正例。 |
| 新图像模块 | 把 offered=false 放进目录条目后生成仍启用，正确写入模块时确实停供。 | 错层级不允许，两处冲突不允许，合法位置可撤供并与实际使用一致。 |

六加二加一共 9 条偏差，包含同一个错误分别通过函数与命令行的情况。测试使用合成数据，模拟审核仅在临时副本生效。未发现正式 20 项已出现对应误配。若修后测试辅助接口或依赖结构改变，在本轮正式测试中提供等价适配并说明差异。不可将缺文件、异常退出、审核记录过期、无关字段错误视作验证成功。

### 目录扩展复验

| 目录 | 修前 SHA-256 前缀 | 修前四组测试 |
|---|---|---|
| 正式 20 项 | 2c064e21 | 44/44 |
| 加 Coder | 7a8e2ccf | 44/44 |
| 再加 Ink | ce84bfd2 | 44/44 |
| 再加 TinyStory | f20f210f | 44/44 |

见 [23 项记录](catalog-23.expected)。首次组装时沿用了仅 TinyStory 叠加原目录的 21 项摘要，后续扩展检查正确地报告未登记。随后对临时 23 项组合使用它自己的模拟登记摘要，未改产品和测试断言。23 项只验证目录、生成、旧条目与脚本。没有证明 23 款都在 Mac 实际推理，也不对应旧的停供演练版本。修后新增测试时总数应据实记录。

## 两个辅助实验（历史验证，按影响复用）

- [rebuild.py](rebuild.py) 与 [重建结果](rebuild.expected) 核对 A3+B4、F+B 两个历史演练源码树和登记摘要。已将云端路径改为专属临时目录，写入使用独立对象目录与索引。可在上述环境从 D 根运行 `python3.12 -B "$audit/rebuild.py"`。每次演练 14 个文件，旧 20 项保留，每种语言各加 19 个键。该脚本不构建 Mac 应用。
- [verify-reference.py](verify-reference.py) 与 [参考输出](reference.expected) 核对两份固定输入的原始参考程序输出。运行是可选的。只在已有经核验材料时，用独立新目录放置三个输入，保存脚本的绝对路径，在该目录用 Python 3.12 -B 执行。脚本先核对摘要，再用 cc 生成本目录的 run 文件并执行两次。禁止在源码根或已有同名输出的目录执行。
- 输入为 [karpathy/llama2.c 的 run.c](https://github.com/karpathy/llama2.c/blob/350e04fe35433e6d2941dce5a1f53308f87058eb/run.c) 与 [karpathy/tinyllamas 指定修订](https://huggingface.co/karpathy/tinyllamas/tree/0bd21da7698eaf29a0d7de3992de8a46ef624add/stories260K) 的 stories260K.bin 和 tok512.bin。来源和许可依据见上轮演练资料。已有输出 759、636 字节，各自摘要与 Mac 记录一致。这只验证 C 参考输出。本轮无需为此下载权重或再接入模型。

本目录不含权重、用户内容、私有日志或应用构建物。正式回归进入产品仓库相应测试套件，Mac 逐行证据写到本轮验收表。
