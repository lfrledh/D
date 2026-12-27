# D-BASE-01 · 服务与模块边界

2026-12-28，`codex/arch-20261228` 从 [D-RC-03](D-RC-03.md) 最终交付 `5241d0ddfbedea8f18279c9c5862eae7b6f2af0b` 分出。隔离证据在 `AgentTrials/D-REL-01/run-20261228-base/`。保留原分支、桌面回退包及用户容器。

## B1 · 识别依据与测试去向

`scripts/check-architecture.py` 用公开类型与跨文件夹引用交集计算双向对。服务层 22 对，UI 13 对。产品及对应测试内有 27 个 Swift 文件超过 1,500 行，逐文件比较。另按公开成员名扫描，去掉公开声明后仅出现在测试的有 75 处。同名引用会漏计，不能据此直接删代码。此数字覆盖多个模块，口径与仅查 ProjectSession 的历史估算不同。基线见 `evidence/{details-before,baseline-before.json}`。反例覆盖两层循环、新大文件、已有大文件增长与测试专用成员。

### 独立文稿封套

未找到产品、工作流或项目导入读取独立草稿封套的入口。旧项目实际使用 TextDraftDocument 和项目清单。保留正文、生成设置、修订与 Unicode 持久化，检查有无设置、未知配置往返、显式 null 拒绝、正文长度和错误记录兼容。移除已无消费者的封套与三条专用错误，项目版本校验不变。

- `archiveRejectsUnknownBooleanAndMalformedSchemaVersions` 仅测该独立封套的版本、布尔与无效 JSON。
- `archiveRejectsNonIntegerNumericVersionTokens` 和 `fractionalAndExponentVersionsAreNotIntegerTokens` 仅测该封套的版本数字词法。
- 旧 8 MiB 独立封套大小断言及 schema 2 专用字段约束随格式移除，正文和未知配置测试转到项目实际使用的 Codable 数据。原磁盘往返保留。

`evidence/archive.log` 新树实际编译后 3 组 13 项通过。语言引用与架构检查通过。

### 旧资料问答

旧独立资料页已无产品入口，移除 ProjectTextSourcesController、页面开关和会话装配。保留项目的 notebook、来源、引用、校验、文稿写入及聊天附件。以下为退役的 TextSourcesFlowTests，均依赖旧按钮或旧引擎会话。

| 测试 | 处置 |
|---|---|
| relocatingAnOpenProjectRetainsSourcesAndUsesReplacementRuntime | 旧控制器不再重绑，项目移动后读回落在 TextSourcesStoreTests |
| lateCancellationReturnCannotWaitForNextOperation | 仅旧询问次序，现行任务取消检查不变 |
| fullCompletedRecordSurvivesArchiveOverflowAndCanBeSavedAfterRemovingCurrentSource | 仅旧回答待写队列，保留 Context 与 LeadContract 预算校验 |
| productionImportAskAcceptUndoRejectAndColdReopen | 旧按钮退役，存储测试新增撤销及拒绝记录冷开 |
| inputChangedDuringGenerationKeepsNewQuestionAndMakesOldAnswerStale | 仅旧问题编辑器和询问控制器 |
| cancellationWaitsForOutcomeAndFailedModelCannotPublish | 仅旧控制器内生成及发布 |
| saveFailurePreservesAnswerAndAtomicAcceptFailurePreservesBody | 旧控制器移除，存储测试增加失效替换不得覆盖正文及资料的内存、磁盘断言 |
| targetChangedWhileDecisionIsSavingCannotBeOverwrittenOnReturn | 旧资料页专有决定回调 |
| disabledFeatureLeavesExistingTextHostUntouched | 随旧开关移除 |

使用真实的 NativeTextEditor 与 TextSourcesArchive 校验保留四项输入、标记文本、撤销和切换测试。首次用启动服务提至前台返回 -600，直接从脚本生成的宿主运行，前台自检及 4 项通过。6 组存储与文本 43 项通过。见 `evidence/{composition,sources,sources-i18n}.log`。公开成员指标 75 → 72。
