# D 1.0 第四轮独立验收与 START-01 后端复核

2026-12-18 · [R3 已批准计划](../../tasks/D-1.0-nonvisual-r3.zh-CN.md) · [外盘清理](../../tasks/D-1.0-nonvisual-r3-ssd.zh-CN.md) · [接口交接](../../tasks/D-1.0-nonvisual-r3-interfaces.zh-CN.md) · [验收清单](../../tasks/D-1.0-nonvisual-r3-results.zh-CN.md)

[第四轮原始工作簿](D-audit-6a3dc92.xlsx) 的“待审批计划”保留报告当时状态。用户已批准合并后的 R3，明确先清理外盘，随后实施后端。START-02 的七项要求见接口交接。旧审计结论用于对照。

## 范围和限制

- [R2 的 16 个提交](https://github.com/lfrledh/D/compare/d55c29dcb28e9fb91824b035bce7563ed660442b...6a3dc927d864d50e42f507af4680c5a462bf289c) 改动 64 个文件。[R2 结果表](../../tasks/D-1.0-nonvisual-r2-results.zh-CN.md)中 36 项自评为 6 通过、26 部分、3 环境受阻、1 未测。独立复核仅在原范围内认可 A01、A02、B06 和 D03，D02 与 E07 补测后再判定。19 个阻断项中阶段认可 2 项，余下 17 项仍需补证或修复。D03 当时仅有 Qwen2 单提示接入的有限证据。
- [后续 21 个提交](https://github.com/lfrledh/D/compare/6a3dc927d864d50e42f507af4680c5a462bf289c...32043c5d2c91accb2b9cd40a9b1269a2488ee33b) 涉及 52 个文件。以 `32043c5d2c91accb2b9cd40a9b1269a2488ee33b` 为合并审阅基线，核对[START-01](../../tasks/D-UI-START-01.md) 的实际结果与旧限制。八项问题、两项新增风险见主计划，接口由用户提供。未在云端读取设计方未提交的本地文件。
- Linux 上的生成器、目录、脚本和静态检查与 Mac 原生试用分开。8 个可移植 Python 模块的 86 项测试通过。两代离线样本输出在 32043c5d 复跑确认。没有在本次云端交接中执行 Swift、真实模型或清理 Mac 外盘。23 GB 及硬件现状由 Mac 现场重新读取，旧清理回执不作本次收益。

## 离线复现

完成 S0 后在可信仓库根用 Python 3.12，提前将 `QA_TMP` 指向现有、已核对有余量且可弃的隔离临时目录。勿用优化模式。先跑接手基线，后补正式测试。运行以下命令前检查实际目录。

```bash
test -n "$QA_TMP" && test -d "$QA_TMP" && test -w "$QA_TMP" || exit 1
TMPDIR="$QA_TMP" python3 -B scripts/generate-text-nodes.py
TMPDIR="$QA_TMP" python3 -B scripts/tests/test_text_nodes.py
TMPDIR="$QA_TMP" python3 -B docs/investigations/D-1.0-NONVISUAL-R2/D-node-audit-725fcff.py
TMPDIR="$QA_TMP" python3 -B docs/investigations/D-1.0-NONVISUAL-R3/D-node-audit-6a3dc92.py
```

[八个旧样本](../D-1.0-NONVISUAL-R2/D-node-audit-725fcff.py)和[十个追加样本](D-node-audit-6a3dc92.py)使用合成临时夹具，不新增正式型号、下载或加载权重。退出 0 仅说明脚本完成，ACCEPTED 仅说明生成器放行。追加样本 first、append 是允许项，duplicate 应被精确拒绝，余下七项需追查。freeze 仅模拟下一版沿用旧冻结规则。image 的合法接入需要贯通应用，不能靠拒绝它通过验收。脚本依赖旧目录数量、内部 API 和夹具，修复后若结构变化应迁移为正式的逐项断言，不修改历史快照来美化输出。

## 第四轮审计的复现依据

下表是 6a3dc92 的原始观察。源码链接固定在该提交。新版接口和预期以 R3 为准。

### 13 个追加复现点

| 关联 | 证据类型 | 复现输入 | 用户风险或证据边界 | 验收动作 | 依据 |
|---|---|---|---|---|---|
| C01/C06 | 测试明确断言 | 512 条会话中含已删除项，继续新建或分叉。 | 删除只改标记，条目仍占名额。归档旧工作流快照无法腾出会话名额。 | 选中历史，验证副本、引用与确认后安全移出。原项目能再建和分叉，归档能独立恢复。 | [查看 L2084](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/Packages/UI/Tests/DWorkbenchTests/ChatTests.swift#L2084) |
| C01 | 代码与测试 | 单会话超出 16 MiB，导出后恢复、编辑、再做普通备份和第二次恢复。 | 首次恢复的原始会话在 Recovery 文件中。测试只编辑新会话。后续普通备份未见纳入 Recovery 的逻辑。 | 提示降级方式，确保原文和来源可取回。复核两次备份、跨项目恢复及续编。 | [查看 L5216](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/Packages/UI/Sources/DWorkbench/Project/ProjectStore.swift#L5216) |
| C02/C03 | 代码推演 | 有效项目已有 512 份独立 Quick 草稿。选择从未用过的型号，或从画布带入配置。 | 复制项目草稿有上限检查。selectDraft 直接追加并计划保存，可能变为 513 条并阻塞退出。 | 511、512、513 对照。先检查再修改，拒绝时原选择和磁盘版本不变，可以正常退出。 | [查看 L291](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/Packages/UI/Sources/DWorkbench/Quick/QuickGeneration.swift#L291) |
| C03/C06 | 代码推演 | Quick 生成新结果导致超限，项目中另有失联且与该运行无关的外部素材。 | 单项归档仍继承整个项目备份计划的缺件，默认禁止不完整备份。可能无从取回本次结果。 | 按运行依赖取回，真正缺件逐项列明。原项目不被覆写，避免重复生成，重开核对。 | [查看 L597](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/Packages/UI/Sources/DWorkbench/Quick/QuickGeneration.swift#L597) |
| C03/C04 | 代码推演 | 清单原子替换成功、目录同步失败。未触发额外保存便取回会话。 | 导出入口先拒绝待确认清单，可能没有机会补同步。原例测试覆盖的是替换前失败。 | 磁盘恰是本次发布内容才补确认。真实冲突走无覆盖独立取回路径。 | [查看 L5167](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/Packages/UI/Sources/DWorkbench/Project/ProjectStore.swift#L5167) |
| B02 | 代码推演 | 已记录输入，首次导出前立即中断或临时写入失败，重开后选原目录。 | 恢复按已绑定输入只核验结果，原目录没有成品时仍提示选原目录，可能无法就地恢复。 | 从执行器做发布前后两个断点，提供明确单步重导。已发布只补回执，不重算。 | [查看 L1087](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/Packages/UI/Sources/DWorkbench/Workflow/WorkflowServices.swift#L1087) |
| C07 | 源码明确限制 | 只读旧项目含多个位置的素材，分别有项目内副本、只有外链和外链失联。 | 任一素材有 fileLocations 就拒绝整份复制。若仅锁文件只读，普通入口可能没有复制选项。 | 先核验已有项目内字节，对外链取得授权或列出缺失，保留无关完整作品。不要绕过活动写锁。 | [查看 L285](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/Packages/UI/Sources/DWorkbench/Project/ProjectBackup.swift#L285) |
| E07 | 代码推演 | 在临时会话清理刚移除空 Audio 之后终止隔离测试进程，再启动。 | 下次要求 Audio、Tasks 和锁等均存在，不完整目录可能被保留，quick-chat.json 仍含临时内容。 | 逐删除点中断。凭已核验的清理记录继续处理，未知对象、活跃会话和被替换文件必须保留。 | [查看 L95](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/Packages/UI/Sources/DWorkbench/Chat/ChatTemporaryStorage.swift#L95) |
| C05 | 工程数据及源码 | 连续运行 100 次。增加大项目、缓存缺失、旧代记录达 8192、沙盒扩展属性等情况。 | 手工收至 3 份快照不代表卷占用下降，也未解决活动工作流记录的上限。旧代凭据截断后不能再按文件名回收。 | 分开记录主项目、外部归档及卷净占用。长期有界、归属不明不误删，验证归档再恢复。 | [查看 L3795](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/Packages/UI/Sources/DWorkbench/Project/ProjectStore.swift#L3795) |
| E02 | 代码与测试 | 目标仍有失效安装书签。勾选“将此模型用于目标”，完成下载，返回并尝试执行。 | 新下载的完成记录只含资源与条目，未保存绑定动作。无书签时唯一安装可能可用，有旧书签时仍优先解析它。 | 提供明确返回、确认选用具体副本的动作，回调前重新验证身份，目标变化不写入。 | [查看 L937](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/Packages/UI/Sources/UI/State/ModelLibraryModel.swift#L937) |
| E02 | 代码推演 | 管理页暂停时点击历史行的加入队列，同时恢复全部。 | 现有任务行只传任务身份和代次，可能与新确认页的仅入队约束不同。 | 先改变全局状态再执行旧行命令。若用户只选择入队，相关传输次数保持为零。 | [查看 L692](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/Packages/UI/Sources/UI/Views/ModelLibraryView.swift#L692) |
| E03 | 代码推演 | ACE 或 Wan 转换已写入一半，另一任务需要的空间按实际余量能够容纳。 | 已落盘部分可能仍计入全部转换预留，短暂误报不足。没有证据表明磁盘已被写满。 | 记录转换开始、中途、校验、完成与取消的可用量和预留，确认无重复。 | [查看 L5010](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/Packages/UI/Sources/DWorkbench/Models/ModelLibrary.swift#L5010) |
| F03 | 代码推演 | 7B、32B 已有书签，分别置于快盘、慢盘和离线目录。 | 启动时可能等待完整文件校验，现有后台计时不能外推到已安装大模型的项目。 | 以工作台能接受输入为终点，测前台首交互及响应。保留运行前完整校验。 | [查看 L920](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/Packages/UI/Sources/DWorkbench/State/ProjectSession.swift#L920) |

### 两组模型实验

| 实验 | 结论 | 测试条件 | 生成器实际结果 | 解释与验收建议 | 依据 |
|---|---|---|---|---|---|
| new_qwen2 | 符合预期 | 增加新 ID 单提示文字节点 | 20 → 21，重复生成一致，旧项未改。 | 在现有契约范围支持增量注册。 | [查看 L338](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/scripts/generate-text-nodes.py#L338) |
| same_repo | 符合预期 | 同一仓库旧修订撤供、新修订新增 | 以前拒绝，本次正常生成。 | 注意连续两次升级仍需独立验证。 | [查看 L315](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/scripts/generate-text-nodes.py#L315) |
| withdraw_both | 符合预期 | 撤供两款 9B 变体 | 20 项目录与后端不变，供应状态改变。 | 另有 N6 的旧项目重开和历史兼容记录。 | [查看 L144](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L144) |
| reserved | 符合预期 | 使用 .download.lock | 明确拒绝保留文件名。 | 历史条目也受校验。 | [查看 L289](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/scripts/generate-text-nodes.py#L289) |
| lost_shard | 符合预期 | 两片权重删除首片 | 按缺失的分片名拒绝。 | 不依赖发行摘要阻断。 | [查看 L130](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/scripts/generate-text-nodes.py#L130) |
| wrong_family | 符合预期 | 将已有 9B 误配 27B | 拒绝规模和操作冲突。 | 下方 scale 另测新的 Qwen2 结构。 | [查看 L252](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/scripts/generate-text-nodes.py#L252) |
| source_mismatch | 符合预期 | 引用与权重无关的网址 | 拒绝不合法权重来源。 | 来源真实性仍由人工审查。 | [查看 L87](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/scripts/generate-text-nodes.py#L87) |
| stale_id | 符合预期 | 替换原有 20 项中的既有 ID | 命中冻结身份保护。 | 仅对已冻结集合有效。 | [查看 L312](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/scripts/generate-text-nodes.py#L312) |
| first | 符合预期 | 独立添加另一同仓 Qwen2 修订 | 20 → 21，旧项不变，档案 ID 含新修订。 | 核对生成输出中的新 ID 和相同输入的确定性。 | [查看 L315](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/scripts/generate-text-nodes.py#L315) |
| append | 符合预期 | 再以不同目录 ID 追加第二个新修订 | 20 → 21 → 22，前 21 项保持原样。 | 正常追加可用，仍需真实安装与旧项目的重新解析。 | [查看 L362](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/scripts/generate-text-nodes.py#L362) |
| duplicate | 符合预期 | 新修订误用完全相同文件身份 | 明确拒绝重复清单。 | 与正常追加作对照。 | [查看 L355](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/scripts/generate-text-nodes.py#L355) |
| replace | 实测缺口 | 以刚生成的 21 项作为下一轮输入，换修订和权重，沿用第 21 项 ID | 仍能生成，原 20 项存在，第 21 项旧执行身份消失。 | 替换的是新加的测试项。未修改正式目录。需要逐版保存新身份。 | [查看 L368](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/scripts/generate-text-nodes.py#L368) |
| freeze | 实测缺口 | 模拟按现有规则将第 21 项加入下一版冻结表。仅变更夹具和进程内对照摘要。 | 新项档案 ID 从仓库加修订退回仓库名，生成两个同名档案。 | 属于未来版本维护实验。Swift 会拒绝重复 ID。将兼容旧 ID 规则和新增发布历史解耦。 | [查看 L291](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/Packages/UI/Sources/DWorkbench/Models/TextModelProfiles.swift#L291) |
| processor | 实测缺口 | 新 VLM 的预处理配置为合法摘要的空 JSON 对象 | 生成接受。后端要求 Qwen3VLProcessor 和合法 size。 | 按源码应在加载时失败。补发布前的实物配置核对。 | [查看 L224](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/Backends/MLX/Sources/DMLXBackend/QwenVLMInventory.swift#L224) |
| context | 实测缺口 | 新增 Qwen2 上下文长度为 1 | 生成接受。无法给正常的输入及输出留出空间。 | 执行前根据支持模式核验请求和真实预算。本次未实际调用后端。 | [查看 L108](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/Backends/MLX/Sources/DMLXBackend/LocalModelInventory.swift#L108) |
| scale | 实测缺口 | 给小模型形状的合成配置标注 72B | 生成器接纳不符的规模。 | 独立合成实验，与 Mac 所记录的真实 72B 无关。建议核对独立规格来源与结构。 | [查看 L163](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/scripts/generate-text-nodes.py#L163) |
| validation | 验证不足 | 将现有未实测 1.5B 标志改为已验证 | Swift 索引中已实测记录多 1 条。 | Swift 版本快照测试仍可能拦截。每条标记与真实版本证据相连。 | [查看 L245](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/scripts/generate-text-nodes.py#L245) |
| image | 实测缺口 | 第 4 份同类 Klein 图像清单、对应目录项及一致的新权重摘要 | 3 → 4，目录验证通过，新修订只出现在 release-model-catalog.json。 | 物料清单正确不能替代后端接入。Swift 仍只选两个固定 Klein 修订。 | [查看 L45](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/Backends/MLX/Sources/DMLXBackend/LocalImageModelInventory.swift#L45) |

### 36 项独立意见

| 编号 | 独立判断 | 独立意见和下一步 | 依据 |
|---|---|---|---|
| A01 | 阶段认可 | 核对 16 个提交，生产、补测、最终文档分开。保留旧包记录。 | [查看 L46](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L46) |
| A02 | 阶段认可 | 有空库、53 件副本和前后证据。未直接读取 Mac 原始材料。 | [查看 L47](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L47) |
| B01 | 部分通过 | R1 普通包有证据。R2 恢复逻辑改变后，2240 仍缺两类正式导出。降为部分源于重验，未证实回归。 | [查看 L53](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L53) |
| B02 | 部分通过 | 已发布后核对有效。补绑定输入后尚未发布即中断，以及重开重新授权后只重做该步。 | [查看 L54](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L54) |
| B03 | 部分通过 | 普通包已验恢复与新次等待。补双输入模板、多候选筛选、拒绝和重启。 | [查看 L55](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L55) |
| B04 | 部分通过 | 补嵌套子图在默认型号变更时的执行、编辑快照和历史重放。 | [查看 L56](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L56) |
| B05 | 部分通过 | 静态条件已有覆盖。补缺件、动态条件和项目热切时过期回调。 | [查看 L57](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L57) |
| B06 | 阶段认可 | 认可控制器层禁用异常内容。仍保留对普通包分叉来源及截断采用的回归。 | [查看 L58](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L58) |
| C01 | 部分通过 | 回答能取回。512 会话满额后已删除项仍占名额，超大单会话恢复为新空会话。需走原生备份和再编辑。 | [查看 L64](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L64) |
| C02 | 部分通过 | 已知单次越界预检有效。补 Quick 整批 1/3、512 草稿、满额嵌套及恢复。 | [查看 L65](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L65) |
| C03 | 部分通过 | 补无关外链失联时抢救已生成结果、切项目后恢复、冲突不覆盖。 | [查看 L66](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L66) |
| C04 | 部分通过 | 四个终止点有证据。补清单发布后未确认时直接取回，以及归档删除中途退出。 | [查看 L67](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L67) |
| C05 | 部分通过 | 无编辑未增长。100 次跨进程后 601 份，手工归档三次。不得把项目缩小当磁盘净节省。 | [查看 L68](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L68) |
| C06 | 部分通过 | 历史快照可选中、备份和回读。仍需活动工作流和聊天历史安全腾位、引用及再备份测试。 | [查看 L69](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L69) |
| C07 | 部分通过 | 只读面板未能提交。存在多位置记录时复制入口主动拒绝，包括已有项目内副本的情形。 | [查看 L70](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L70) |
| D01 | 部分通过 | 文字生成已贯通多处。应对照声明、注册、参数、请求、后端实收和结果，按契约分层。 | [查看 L76](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L76) |
| D02 | 建议重开 | 前轮 5 个坏样本均拒绝。新处理器空配置、极短上下文及规模声明仍可生成，补发布前拒绝与负例测试。 | [查看 L77](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L77) |
| D03 | 阶段认可 | 仅认可 Qwen2 单提示扩展。独立人员编写，Lead 运行。缺少隔离差异附件，无法独立逐行复核其 12 个文件。 | [查看 L78](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L78) |
| D04 | 部分通过 | 72B 有组件运行记录，测试手工构造会话和模型解析。补普通签名包的获取、选择、停止、导出与重开。 | [查看 L79](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L79) |
| D05 | 部分通过 | 已能防旧预设误覆盖。升级到下一批新 ID 的历史基准还不稳。补全入口与后一版本撤供演练。 | [查看 L80](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L80) |
| D06 | 部分通过 | 第四个图像修订进入清单，却未进入生成的执行注册。至少一个新的图像节点要用相同方法实跑。 | [查看 L81](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L81) |
| E01 | 环境受阻 | 空库已打开。需在可控制的离线环境完成无账号、无权重的图像导入、处理、导出和续编。 | [查看 L87](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L87) |
| E02 | 部分通过 | 仅入队的主要触发已修。完成后只登记副本，需在旧书签失效时提供明确的回到目标并选用操作。 | [查看 L88](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L88) |
| E03 | 部分通过 | 仅补记回执与批次空间曾测。转换中途实际余量与预留的组合仍需设备实测。 | [查看 L89](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L89) |
| E04 | 部分通过 | 缺 README 与错误摘要可区分，补拒绝授权和目标已变后的处理。 | [查看 L90](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L90) |
| E05 | 部分通过 | 并行引擎检查及启动中退出有修复。补慢盘、有真实模型书签、可选引擎组合和前台操作。 | [查看 L91](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L91) |
| E06 | 部分通过 | 搜索许可重开重置。真离线、拒绝麦克风和应用内政策入口待查，正式链接由用户提供。 | [查看 L92](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L92) |
| E07 | 建议重开 | 正常及活动中异常退出后可清理。删除流程自身中断后目录可能不再符合完整性检查，补恢复测试。 | [查看 L93](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L93) |
| E08 | 环境受阻 | 仅复核非视觉行为。需前台验证 VoiceOver、键盘、禁用状态、切换和实际定位。 | [查看 L94](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L94) |
| E09 | 部分通过 | 7B 到 Q8 的两组结果分别不同。历史现场证据不足，补按单项重做和错误复用对照。 | [查看 L95](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L95) |
| E10 | 部分通过 | 125 项是 Mac 报告数量。Xcode 后端宿主仍未启动，SwiftPM 替代结果分列。普通包继续核可选功能。 | [查看 L96](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L96) |
| F01 | 环境受阻 | 升级与空库在一台 Mac 上测过部分步骤。未完成一份候选的完整离线和模型路径。 | [查看 L102](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L102) |
| F02 | 部分通过 | 组件可生成，保留型号要逐一用同包验输入、质量、睡眠、低内存、停止和释放。0.5B 曾偏题。 | [查看 L103](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L103) |
| F03 | 部分通过 | 40 次后台样本有价值。补前台首交互、输入、键盘响应及停止释放分布和其他设备。 | [查看 L104](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L104) |
| F04 | 未测 | 仍缺 5 位陌生用户试用。建议在两条主路径稳定后安排，无法安排时保留未测。 | [查看 L105](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L105) |
| F05 | 部分通过 | 仅核包内工程事实。商店、商标、正式图标、许可和隐私网址等归产品方。 | [查看 L106](https://github.com/lfrledh/D/blob/6a3dc927d864d50e42f507af4680c5a462bf289c/docs/tasks/D-1.0-nonvisual-r2-results.zh-CN.md#L106) |
