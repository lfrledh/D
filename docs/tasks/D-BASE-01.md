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
