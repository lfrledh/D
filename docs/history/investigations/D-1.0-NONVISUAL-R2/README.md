# D 1.0 第三轮非视觉验收 · 开发基线 725fcff

2026-12-16 · D-1.0-NONVISUAL-R2 · [当前行动](../../../CURRENT_ACTIONS.zh-CN.md) · [已批准的实施计划](../../tasks/D-1.0-nonvisual-r2.zh-CN.md) · [新一轮验收记录](../../tasks/D-1.0-nonvisual-r2-results.zh-CN.md)

审计范围为 [a45bd9e 到 725fcff 的 11 次提交](https://github.com/lfrledh/D/compare/a45bd9e76c7432ab2af09fa2f247f09b7fd2cb8c...725fcff7308db6d0b4d5824f9da28f8b75a4ef24) 和相关存量代码。基线 `725fcff7308db6d0b4d5824f9da28f8b75a4ef24`，上轮最终普通包 1342 对应 `d28afd511c800b0ddb5b12a5cc85937018eda453`。原生数据来自[Mac 工作记录](../../tasks/D-1.0-nonvisual-r1.zh-CN.md#mac-复核与非视觉续作)。云端没有访问外盘原始日志、运行 Xcode 或实际推理。

## 判断与证据边界

相对上份累计表 `decd744`，C03、C04、C07、D02–D06、E03 共 9 项取得部分验证。按原有 36 项标准，证据较充分 4 项、部分改进 22 项、未闭环 10 项。19 个阻断条件中对应 2、14、3 项。类别反映证据覆盖程度，不能折算为完成率。原包可继续开发验证，暂不据此放行。

- 已看到单会话取回、空写修复、批量下载合计检查和文字模型生成的进步。超限后原项目安全退出、历史模型身份和同包覆盖仍是关键缺口。
- 测试断言、云端生成结果、静态推演和 Mac 记录分开使用。目前没有证据表明用户作品已损坏、真实发生越权外发或错误模型已经执行。以下 16 项有交叉，包含此前已有的风险。
- [原始验收工作簿](D-audit-725fcff.xlsx) 保持交审批次的原件，其中“待审批计划”是当时的工作表名。本轮授权与执行范围见用户转交的实施计划。下文保留源代码定位，无需 Excel 即可执行。

## 复跑离线节点实验

在仓库根目录使用 Python 3.12，先按 Mac 规则确认临时目录位于已挂载开发盘。执行时保留断言，使用可信的基线源码。该[原始脚本](D-node-audit-725fcff.py) 在临时副本中改合成样本，调用当前工作树的生成器。它不下载权重、不写正式目录、不更新发行摘要。

```bash
python3 -B scripts/generate-text-nodes.py
python3 -B scripts/tests/test_text_nodes.py
python3 -B docs/investigations/D-1.0-NONVISUAL-R2/D-node-audit-725fcff.py
```

| 场景 | 725fcff 观测 | 后续独立断言 |
|---|---|---|
| new_qwen2 | ACCEPTED，20 → 21 | 新增兼容 ID，两次结果相同，原有条目不变，单提示型号不出现在多轮聊天 |
| withdraw_both | ACCEPTED，仍为 20 | 两个 9B 版本撤供后，保留旧身份和作品，新模板与预设须核对可用能力 |
| same_repo | REJECTED，duplicate repository | 允许新旧修订并存并分别解析，旧项目身份不变 |
| reserved | ACCEPTED | 撤供条目也应拒绝内部保留文件名 |
| lost_shard | ACCEPTED | 缺分片时指明缺失文件 |
| wrong_family | ACCEPTED，9B 修订生成 27B 索引 | 发现型号规模、实际配置和操作冲突，实物加载仍保留独立核验 |
| source_mismatch | ACCEPTED | 拒绝无关的权重来源，合法上游引用另验 |
| stale_id | ACCEPTED，原执行身份消失 | 独立比对历史已发布映射，拒绝原 ID 被复用 |

脚本只报告生成阶段。它捕获 ValueError 后会继续，退出码 0 不能证明问题已修。旧断言依赖 20 个条目和特定 Swift 文本，保留作历史复现。在正式测试中隔离单一错因，例如给保留名用例额外加文件，保留 README。给复用 ID 用例同步新的合法来源与摘要，避免只因旧来源被拒。验证文件组合时需重新计算临时样本的清单摘要。禁止仅以正式发行摘要未更新或解析器整体失败来通过反例。

## 16 个复现场景

序号沿用工作簿风险页从上到下的原始顺序。每项先找能区分正常与错误的对照，再记录实际复现、反证或仍缺的条件。链接固定到审计版本。

### 01 · 取回回答后退出原项目

C01 · P1 · 测试已断言 · [ChatTests.swift L1812](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/Packages/UI/Tests/DWorkbenchTests/ChatTests.swift#L1812)

- **操作**　聊天剩余 96 KiB，生成 64 KiB 回答。按现有测试导出、校验、恢复单会话，然后走应用正常退出。
- **证据及风险**　已恢复回答，推理一次。测试末尾仍有 saveIssue 和未写更改，直接关闭了底层存储。控制器关闭会再次写入，项目关闭仍保护未写入状态。
- **复验要求**　能取回全部受影响内容，确认后安全重载，其他未存编辑不丢，应用正常退出。再让单会话本身超限。

### 02 · 单会话过大和恢复后再编辑

C01 · P1 · 代码推演 · [ProjectStore.swift L4968](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/Packages/UI/Sources/DWorkbench/Project/ProjectStore.swift#L4968)

- **操作**　让单会话本身超过存储预算。另用大量斜杠让会话包通过，恢复后再编辑一个字。
- **证据及风险**　包本身仍限 16 MiB。会话包和常规聊天写入对斜杠的编码不同，包能打开不一定还能写。
- **复验要求**　超限有可验证的分卷或独立取回办法。恢复后能编辑、保存、退出、再开。

### 03 · Quick 写入前的容量检查

C02/C03 · P1 · 代码推演 · [QuickGeneration.swift L588](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/Packages/UI/Sources/DWorkbench/Quick/QuickGeneration.swift#L588)

- **操作**　Quick 用可读的 10,000 条小记录或接近 16 MiB 的档案，普通执行、重试并测试连续多次。
- **证据及风险**　先追加运行再保存，失败会保留失败行。重试保存和退出可能重复写入超限状态。
- **复验要求**　已知超限时不写入临时运行、不启动模型。中途新增结果可另存，旧记录及草稿完好。

### 04 · Quick 连续两次保存失败

C04 · P1 · 代码推演 · [ProjectStore.swift L4704](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/Packages/UI/Sources/DWorkbench/Project/ProjectStore.swift#L4704)

- **操作**　Quick 从版本 N 写到 N+1，注入发布后同步失败。重试 N+2 时让磁盘在替换前写满。恢复空间后再重试。
- **证据及风险**　异常路径会记下未发布的 N+2，实际仍是 N+1。原写入者可能被当作外部修改，后读者可能越过保护。
- **复验要求**　按实际发布阶段记账。原写入者可只补确认，其他写入者不能覆盖。实测第三次保存、关闭及重开。

### 05 · 清单失败后取回会话

C03/C06 · P1 · 代码推演 · [ProjectStore.swift L4931](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/Packages/UI/Sources/DWorkbench/Project/ProjectStore.swift#L4931)

- **操作**　让项目清单在替换之前写失败。恢复空间，确认磁盘内容没变，尝试取回超限会话。
- **证据及风险**　未发布的清单也被记为待确认。恢复入口先拒绝再核对，可能继续阻断备份。
- **复验要求**　无关失败不能阻断取回。真实冲突保留保护，提供无覆盖的独立保存。

### 06 · 导出发布后中断

B02 · P1 · 代码推演 · [ProjectStore.swift L4340](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/Packages/UI/Sources/DWorkbench/Project/ProjectStore.swift#L4340)

- **操作**　A 已发布，回执未确认即终止。重启先不授权再选 A，另一轮改选 B。
- **证据及风险**　同目录同名结果能核对哈希。换目录后可能重复写入，同目录补回执也需覆盖父目录同步失败。
- **复验要求**　无授权不算完成。原目录一致只补确认，换目录须明确另存，重试不重算。

### 07 · 只读卷上的旧项目

C07 · P1 · 代码路径 · [ProjectStore.swift L2525](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/Packages/UI/Sources/DWorkbench/Project/ProjectStore.swift#L2525)

- **操作**　只读挂载包含有效旧项目的卷，尝试查看并另存作品。
- **证据及风险**　打开清单之前需要可写锁。迁移中断测试不能覆盖真实只读卷。
- **复验要求**　只读查看或经验证复制后打开，原卷零写入。兼顾并发修改、未知节点和满档。

### 08 · 确认入队与实际启动

E02 · P1 · 代码推演 · [ModelAcquisitionView.swift L95](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/Packages/UI/Sources/UI/Views/ModelAcquisitionView.swift#L95)

- **操作**　仅保留暂停但已删除安装的 A。冷开后在获取页选择 B，记录确认按钮、队列状态和实际请求数。
- **证据及风险**　确认页按所有未终止任务判断暂停。队列只认当前任务，可能把“加入队列”作为立即开始处理。全局明确暂停为另一种状态。
- **复验要求**　界面和执行层按同一规则判断。选择仅入队时零传输，必要时重新确认。

### 09 · 单独补记安装及空间预留

E03 · P2 · 代码推演 · [ModelLibrary.swift L2377](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/Packages/UI/Sources/DWorkbench/Models/ModelLibrary.swift#L2377)

- **操作**　A 已校验但安装回执失败。B 已单独暂停且剩余空间不足，冷开后继续。再测转换落盘至校验完成期间。
- **证据及风险**　全部继续可能同时激活 B，使 A 无法补记。转换落盘后可能短暂重复预留。
- **复验要求**　A 单独补记且不传输。B 保持暂停。用真实剩余量校验转换进度。

### 10 · 保存失败时撤回联网

E06 · P1 · 代码推演 · [ChatController.swift L2243](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/Packages/UI/Sources/DWorkbench/Chat/ChatController.swift#L2243)

- **操作**　满容量、已授权自动搜索时撤回许可，模拟保存失败后异常终止，重启并监测网络。
- **证据及风险**　当前进程会取消联网任务，但保存被拒时需确认重启不会恢复旧授权。没有观察到真实外发。
- **复验要求**　撤权立即生效，持久化不确定时重新询问，未重新授权前相关请求为零。

### 11 · 分片与保留文件名

D02 · P1 · 生成器实测 · [generate-text-nodes.py L87](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/scripts/generate-text-nodes.py#L87)

- **操作**　分别移除双分片中的第一片，或把撤供节点 README.md 换成 .download.lock，重算清单摘要。
- **证据及风险**　两次 generate 均成功。Swift 注册明确拒绝保留名，注册加载早于供应过滤。错误可能影响其他模型初始化。
- **复验要求**　发布前拒绝，指出节点、文件和原因。生成与 Swift 文件校验一致，历史定义也要检验。

### 12 · 规格和来源错配

D01/D02 · P1 · 生成器实测 · [generate-text-nodes.py L54](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/scripts/generate-text-nodes.py#L54)

- **操作**　保留原 9B 标题、文件、修订和摘要，将操作与 scale 改为 27B。另把权重说明链接换成无关地址。
- **证据及风险**　两项均能生成。后端索引错误标注 27B，按后端代码，实物维度检查应会拦截。来源错误可能随复制节点进入目录。
- **复验要求**　对照已审修订与真实配置，检查精度、规模、来源及引用。不得依靠最后加载才报告错配。

### 13 · 同仓修订与旧身份

D02/D05 · P1 · 生成器实测 · [generate-text-nodes.py L123](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/scripts/generate-text-nodes.py#L123)

- **操作**　保持旧 ID 并替换修订和权重摘要。另尝试保留已撤的旧定义，新 ID 引用同仓另一修订。
- **证据及风险**　前者可使旧执行身份消失。后者因仓库重复被拒，符合当前文档所列限制。
- **复验要求**　按本轮 2A 验证同仓新旧修订并存，旧 ID 与执行身份不被覆盖。工作簿中拒绝升级的旧备选不能算本轮通过。

### 14 · 撤下最后一个可用变体

D05 · P1 · 生成实测及推演 · [WorkflowCanvasView.swift L1353](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/Packages/UI/Sources/UI/Views/Workflow/WorkflowCanvasView.swift#L1353)

- **操作**　同时撤下 9B Q4 和 BF16，打开“生成、筛选与继续”模板，并尝试旧项目、旧预设。
- **证据及风险**　生成后旧信息仍在，适配器被过滤。新模板只看能否编辑，可能生成无可运行实现的必经节点。
- **复验要求**　无可用实现时禁用新建并说明条件。只撤一款时其余变体仍可选，旧图可读可导出。

### 15 · 旧聊天预设覆盖选择

D05 · P1 · 代码推演 · [ChatController.swift L658](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/Packages/UI/Sources/DWorkbench/Chat/ChatController.swift#L658)

- **操作**　将 9B 操作配 27B 的实际身份，导入旧预设并应用到已有有效参数的聊天。
- **证据及风险**　预设应用前未见与 Quick 相同的完整选择验证。用户可能先丢当前参数，执行阶段才报错。
- **复验要求**　新应用前拒绝错配与撤供配置，保留原草稿，可单独复制提示词。

### 16 · 图像路由与型号绑定

D06 · P2 · 代码路径 · [SharedLibraryProjection.swift L48](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/Packages/UI/Sources/UI/Views/Workflow/SharedLibraryProjection.swift#L48)

- **操作**　以相同图像契约检查新 ID 在共享库和适配器中的识别。
- **证据及风险**　目前 3 项检查通过。共享库、默认选择及 App 装配仍有具体型号判断。
- **复验要求**　声明决定能力和可见入口。匹配后端、文件和修订，旧记录按原身份查看。

## 证据索引

| 来源 | 对象 | 已记录的结果 | 适用范围 |
|---|---|---|---|
| GitHub | [a45bd9e → 725fcff](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/docs/CURRENT_ACTIONS.zh-CN.md#L5) | 相对上次交接新增 11 次提交，54 个文件，新增 2,059 行、删除 279 行。最后 1 次只改文档。 | 最后一次远端核对与审计快照相同。1342 生产源码为 d28afd511c800b0ddb5b12a5cc85937018eda453。 |
| 云端独立 | [Python 3.12.14](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/scripts/generate-text-nodes.py#L183) | 8 组 81 项通过。另通过 UI 一致性、Git 差异空白和节点生成一致性检查。 | 初次无环境变量重试报临时目录错误，按要求设独立临时目录后通过。未运行 Mac 专用的开发包和启动器两组。 |
| 云端独立 | [现有目录和摘要](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/Packages/UI/Tests/DWorkbenchTests/ReleaseModelCatalogTests.swift#L193) | 20 项中 18 项允许下载，334 条文件记录。现有目录摘要 2c064e21445fae5433908211959f6dc5296fcda4240ba82f1036d8a7656e0c6c。 | 核对的是清单和生成结果。未下载模型或重新哈希真实权重。版本快照测试仍有 20 和 18 的断言。 |
| 云端独立 | [临时生成实验](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/scripts/generate-text-nodes.py#L119) | 新合成单提示 ID 生成可重复，旧 20 项保持原内容。撤下两个 9B 变体后索引供应状态改变，目录及后端文件不变。 | 同仓双修订被拒。另五种异常输入均通过 generate。随附独立复现脚本。未改发布摘要或编译变体。 |
| Mac 记录 | [交接回归](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/docs/tasks/D-1.0-nonvisual-r1.zh-CN.md#L62) | 最初 5 套 148 项，147 通过，1 项 Pitch 跳过。三项指定新增测试有执行记录。 | 仅说明候选复核情况，不能代替全部验收。 |
| Mac 记录 | [组合与后端](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/docs/tasks/D-1.0-nonvisual-r1.zh-CN.md#L77) | 35 套 579 项，572 通过、7 跳过。SwiftPM 后端另报 31 项通过。脚本测试 120 项通过。 | 跳过含 Pitch、视频、准备、权重及计时。Xcode 后端宿主未启动。单独采样宿主测试失败，普通包 1320 手动操作成功。 |
| Mac 记录 | [1320 · 8f0be00](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/docs/tasks/D-1.0-nonvisual-r1.zh-CN.md#L75) | 已登记 Qwen2.5 0.5B Q4 在隔离演练由 19 重新接回 20。普通包实际添加、生成、导出、停止保留部分结果、画布和重开。 | 该型号支持单提示与改写。没有验证陌生真实模型的多轮聊天，也未验收生成内容质量。 |
| Mac 记录 | [1342 · d28afd5](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/docs/tasks/D-1.0-nonvisual-r1.zh-CN.md#L83) | Release 双架构、开发签名、沙盒。重验一次真实生成和重开，Quick 两次无编辑退出字节与版本不变，验证中文输入与撤销。 | 最终包只复测部分路径。不能把 1320 的取消和导出记为 1342 执行。 |
| Mac 记录 | [下载余量与冷开](https://github.com/lfrledh/D/blob/725fcff7308db6d0b4d5824f9da28f8b75a4ef24/docs/tasks/D-1.0-nonvisual-r1.zh-CN.md#L84) | 7 GiB 为组件控制值。真实外盘需 37.84 GB，可用 35.07 GB，索引不变。暂停后冷开 1,673,990 B，手动恢复至 8,757,845 B。 | 7 GiB 镜像没能挂载。断网、外盘中断、混合队列与转回原草稿仍要验证。 |

### 交接原件 SHA-256

```text
9de02c80c0de8663f790d2a5e365cebb07a613a488e7027af041b05373b38ffa  D-audit-725fcff.xlsx
9c36db03ac0af5da6cb24e65154d1cbfdbca5346671c2617c2767989b97721e7  D-node-audit-725fcff.py
```
