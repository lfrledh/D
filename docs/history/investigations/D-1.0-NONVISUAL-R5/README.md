# D 1.0 · 第六轮独立验收与 R5 复现实验

2026-12-19 · [R4 v2 交付 b7c7857](https://github.com/lfrledh/D/commit/b7c7857b2ca293b632582ba3994bc3fe817eaf5c) · [R4 实机回执](../../tasks/D-1.0-nonvisual-r4-results.zh-CN.md) · [R5 执行计划](../../tasks/D-1.0-nonvisual-r5.zh-CN.md) · [模型接入要求](../../tasks/D-1.0-nonvisual-r5-models.zh-CN.md) · [验收表](../../tasks/D-1.0-nonvisual-r5-results.zh-CN.md)

## 证据边界

云端 Linux 从交付源码重建 [R4 两次接入、撤供及兼容回退](../D-1.0-NONVISUAL-R4/README.md#在最终产品源码上重建升级演练)。生成目录与登记顺序可复现，商业许可、实际权重和 Mac 运行另验。正式 1608 对应 `8647622ac201fccdcb460e547d9217df3b03edeb`，仍有 20 项。R4 的 Coder 与独立 CPU 生图 Ink 只在演练包出现。五个后续提交仅涉及资料和测试。

原 36 项中 8 项通过、26 项部分通过、2 项受阻。其中 19 项阻断为 7 项通过、11 项部分通过、1 项受阻。七个接口各有可操作路径，均未完整验收。R4 原始九项图像实验 8 项通过，BF16 停供后取回该精度旧作仍缺实证。云端可移植脚本 96 项通过。完整脚本集在 R4 计划和交付两版有相同的 19 个方法受 Mac 签名、构建与启动等环境影响，不能计为全过。Mac 结果以提交的回执为依据，云端没有运行 Mac 应用。

## 只复现修前行为

先在包含 `b7c7857b2ca293b632582ba3994bc3fe817eaf5c` 的 D 仓库根核实 HEAD、工作树、临时目录和容量。使用 Git、Python 3.12（复测 3.12.14），保留断言，勿设置 Git 目录与索引覆盖。`D_TEST_TEMP_DIR` 指向已核实挂载的外盘上实际存在、专用、可写的空测试目录。沿用任务的临时路径约束。脚本不安装依赖，不调用模型或应用，不编辑当前源码或真实库。缺历史对象先用正常 Git 获取所需提交，无法取得就记录受阻。

~~~sh
(
  set -eu
  : "${D_TEST_TEMP_DIR:?先指定本次实验专用的外盘临时目录}"
  test -d "$D_TEST_TEMP_DIR" && test -w "$D_TEST_TEMP_DIR" || exit 1
  export TMPDIR="$D_TEST_TEMP_DIR" PYTHONDONTWRITEBYTECODE=1
  python3.12 -B docs/investigations/D-1.0-NONVISUAL-R5/verify-baseline.py
)
~~~

[verify-baseline.py](verify-baseline.py) 调用 [replay.py](replay.py)，只取固定提交的小部分源码。在两个临时副本中分别运行原方法和测试对照，自动调用 [new-probes.py](new-probes.py)，并核对 [预期输出](baseline.expected) 的实验结果、目录摘要、失败方法名及数量。结束时只释放该次实验的临时副本。Mac 无 `python3.12` 别名时先确认解释器版本再用等价绝对路径。若发生差异，查明是工具差异还是行为变化，保留结果。不要改预期来消除差异。

| 临时副本 | R4 原测试通过的方法数 | 仅改测试准备与断言后的对照 | 目录 SHA-256 前缀 |
|---|---:|---:|---|
| 固定产品目录 | 19/19 | 19/19 | 2c064e21 |
| 加 Coder，共 21 项 | 17/19 | 19/19 | 7a8e2ccf |
| 再加 Ink，共 22 项 | 9/19 | 19/19 | ce84bfd2 |

同一方法内多次失败按方法名去重。原脚本写死编号、假定目录总数和文件片数，临时副本还漏拷了新图像模块。新旧两组的每档目录摘要相同。**退出成功仅说明成功重现旧结果。** R5 修好后重跑此入口仍会得到上表。R5 通过与否用当前修复提交和新测试判定。

## 本次新增实验与修后要求

按下表分别做正式回归，补正例、预期拒绝原因和产品行为。样本均为临时构造，模拟审核记录只写入测试副本。未发现当前正式目录已出现这些误配。

| 编号 | 文件中的实验名或起点 | 本次观测 | 修后至少证明 |
|---|---|---|---|
| G01 | original / control | 上表能重现。对照不改产品。 | 不改旧调查原件，按当前库动态构建 20、21、22 三档，旧项语义不漂移，故意破坏任一新增项仍能准确报错。 |
| G02 | same-backend-mixed-versions-1-and-2 | 同一引擎的两个型号各用 1.0、2.0，同为启用。严格生成通过。按 [装配代码](https://github.com/lfrledh/D/blob/b7c7857b2ca293b632582ba3994bc3fe817eaf5c/D/AppModelModules.swift#L70-L105) 推断会跳过整组，未在 Mac 验证。 | 冲突在打包前明确拒绝或两版正确共存。同版本双型号正例。运行时独立坏项不能拖垮可用旧项。 |
| G03 | flux2-klein-4b-q8-withdraw / flux2-dev-bf16-withdraw | 输入 offered=false，Q8 两个索引变化，Dev 三份输出都没变。 | Dev 等已有路径实现真实停供。废弃字段拒绝或迁移，决不能静默忽略。已安装及未安装均验。 |
| G04 | q8-unverified-with-bf16-summary | 仅把 Q8 未核实许可的摘要换成 BF16 Apache 文案，生成通过。 | 结构化许可、来源、修订与实际中英文文案匹配。合法共用有依据，未知保持未知。 |
| G05 | normal-add / all-4x9-byte-shards / all-4x128-byte-shards / strict-before 和 after | 每片 9 字节拒绝，4×128 字节加配套摘要通过普通检查。无审核严格拒绝，模拟已审核后接受。 | 已知架构按真实结构与精度检查，模拟已审核也不能放过不可能的大小。合法小型配套文件通过。 |
| G06 | normal-f32-module / f32-module-chinese-spec-is-klein-q8 | CPU F32 模块中仅改中文规格成 Klein Q8，未报错。 | 各语种与机读规格一致，合法新命名不被误伤。 |
| G07 | f32-module-invalid-date | 新模块核实日 2026-02-29 被接受。 | 拒绝不存在的日期，合法闰日通过。 |
| G08 | f32-module-source-is-klein-q8 | 新模块错用原 Q8 的来源声明仍被接受。 | 错型号、无依据的共用及错误修订不通过。另设能核验的合法上游引用。 |

`new-probes.py` 依赖 R4 的测试辅助方法。`ACCEPTED` 指生成器放行，不说明可以安装或推理。配置故障和 Swift 装配故障需分层定位。对负例先让新模块有真正有效的对照来源，避免因为测试样本先天不完整，所有反例都在同一处提前退出。

## 文件沿革

- `new-probes.py` 与原审计包逐字节一致。SHA-256 为 `8f6b2bdbd1b6729f6d05c6e49196bd88ae83afbc69c52e978ad7bf249b1fce96`。
- `replay.py` 与原审计包逐字节一致。SHA-256 为 `b4257686de0f71afeaf6b9342bb7ae366ff8bc79733d24ee65697a279fbd177f`。
- [test-control.diff](test-control.diff) 保留全部实验改动，只去掉补丁末尾一行空白上下文并更新行数。只能在临时副本使用，禁止对产品树直接应用。`baseline.expected` 由去敏结果去掉行尾空白得到。增加了一层核对程序以识别数量相同、实际原因不同的情况。
- 修后实现应放在当前正式测试中。旧实验与对照、R4 的 [九项历史实验](../D-1.0-NONVISUAL-R4/D-R3-image-check-59b6fbc.py)、此前 18 项正反例及已发布登记历史分别保留。

## 新文字实现的独立复建

产品目录继续保留 20 项。下列步骤只在开发分支可达的 A3 的**独立工作树**执行，不改变产品安装或首发名单。补丁取自包含本记录的交付提交。A2（c45b76ce）到 B2 的专属增量和 A3 到 B3 的增量逐字节一致，内附的接入者记录保留初始 A2。A3 在框架侧修正独立语言声明、结构化输出表单。B3 不再改这些文件。B3 的 SwiftPM 检查未发现应用目标中不同的并发默认值。实际签名构建在 TinyStoryModule.swift 失败。B4 在演练实现与测试观察器中显式标出 @concurrent，未改公共契约。复建以下面的 B4 为准。

```sh
# 从含本文件的开发线执行，使用不存在的 WORK 临时目录
A=6a94adb75948f3790df9ec55b11df24c70af270f
inc="$PWD/docs/investigations/D-1.0-NONVISUAL-R5/stories260K.patch.gz"
gzip -dc "$inc" | shasum -a 256
git worktree add --detach "${WORK:?}" "$A"
cd "$WORK" || exit 1
gzip -dc "$inc" | git apply --check --index -
gzip -dc "$inc" | git apply --index -
git diff --cached --check
git write-tree
python3.12 -B scripts/generate-text-nodes.py --review
git diff --exit-code
```

增量原文 SHA-256 为 `afe9a6ff1d6dec3cd88ca4a6bf03a94e0955fa024a1385bf0b6437aa72e37c61`。本机 B4 提交 `463c3aa61b87f8de9885ff47ee08030d0478d203`，以树 `6a82c0679a5c764ee196d9e095d1b766b4fe9a1f` 为复建对照，目录摘要 `d11a4d54d575a03cd8a66892992004fadd157c437eae042e5da4f355808a59b5`。不需推送演练分支。复建后打开 `ModelNodes/TextModules/tinystory-260k-f32/README.zh-CN.md`，按固定来源与哈希取得两个外置文件。授权其共同目录的上层，保留 stories260K 子目录。按原应用工程编译和运行 DTests/TinyStoryTests.swift。专用实现仅生成英文单轮续写，无对话上下文、思考或看图承诺。

14 文件包括工厂表中显式加入一个实现，三份适配源码、一份专属测试，三份独立模块资料，登记清单、三份生成结果、两语言正式资源。项目存储、调度、业务路由和通用视图无型号特判。新增技术仍需编写真实执行实现并在编译期装配。超出已定义类型的输入、结果、设备调度或安全能力需先扩展公共契约。

以固定 run.c 做独立对照。输入 `Once upon a time` 及其追加两个换行、`Content:`、一个换行、`A red ball` 的版本，贪心输出分别 759 和 636 字节。E/study/one.out、two.out 的 SHA-256 分别为 `5a6831eb4c3ea83999f097ad041bd164fe95d47160eca38e4674df17e343b60c` 和 `23a3eafdd2099c1bd274477faf01fd322432152b48a9415bf830bc35f4005450`。受控编译测试复用三份实现和测试体，剥去宿主 import，在 SwiftPM 目标执行。增量不带权重、容器或用户记录。

### 最终产品源码上的同一增量

F 为 `6f897ce9b1a39726eb12a83835cdf0c76b74e955`。本机隔离提交 `fa65c7853f90dc5dc1f72d3f6f227223faf82cff`，应得树 `58d7c5b5e8cb3996567d688ce906cab4b4cff9ed`。F 新增草稿恢复等文字使 B4 原补丁的两个末尾上下文不匹配。按原增量各加 19 项，无其他重写。仓库根目录执行以下子 Shell，先指定 REPLAY 为外盘证据目录下全新空目录。只用独立索引，未接管产品文件。可将所得树导入另一隔离源码副本，核对生成器并运行演练。请勿把演练索引用于产品提交。

```sh
(
set -e
export GIT_INDEX_FILE="${REPLAY:?}/index"
test ! -e "$GIT_INDEX_FILE"
A=6a94adb75948f3790df9ec55b11df24c70af270f
F=6f897ce9b1a39726eb12a83835cdf0c76b74e955
inc=docs/investigations/D-1.0-NONVISUAL-R5/stories260K.patch.gz
git read-tree "$A"
gzip -dc "$inc" | git apply --cached -
test "$(git write-tree)" = 6a82c0679a5c764ee196d9e095d1b766b4fe9a1f
git read-tree "$F"
gzip -dc "$inc" | git apply --cached --exclude='*/Localization/*.json' -
python3.12 -B - <<'PY'
import json, subprocess
def git(*args, data=None):
    return subprocess.check_output(['git', *args], input=data)
for lang in ('en', 'zh-Hans'):
    p = 'Packages/UI/Sources/UI/Resources/Localization/' + lang + '.json'
    a = git('show', '6a94adb75948f3790df9ec55b11df24c70af270f:' + p)
    b = git('show', '6a82c0679a5c764ee196d9e095d1b766b4fe9a1f:' + p)
    f = git('show', ':' + p)
    tail = b'\n  }\n}\n'
    assert all(v.endswith(tail) for v in (a,b,f))
    assert b.startswith(a[:-len(tail)] + b',')
    extra = b[len(a)-len(tail):-len(tail)]
    assert extra.count(b'\n') == 19
    out = f[:-len(tail)] + extra + tail
    def unique(items):
        assert len(dict(items)) == len(items)
        return dict(items)
    json.loads(out, object_pairs_hook=unique)
    oid = git('hash-object', '-w', '--stdin', data=out).decode().strip()
    git('update-index', '--cacheinfo', '100644,' + oid + ',' + p)
PY
git diff --cached --check "$F"
git write-tree
)
```
