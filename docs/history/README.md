# 历史与替代索引

2026-12-28 · 已结束任务、调查、研究、决策、设计图和旧截图按原目录归档。复算历史脚本或补丁请在对应原提交的独立工作树中进行，保留原始参数与相对路径。当前工作从[当前行动](../CURRENT_ACTIONS.zh-CN.md)进入。

current索引，2026-10-11更新；原2026-09-23资料不改义。历史正文保留原义，不自动作为当前需求、授权或“下一步”。现行入口为[AGENTS](../../AGENTS.md)、[当前行动](../CURRENT_ACTIONS.zh-CN.md)、[原则](../PRODUCT_PRINCIPLES.zh-CN.md)和[协作规程](../MULTI_AGENT_WORKFLOW.zh-CN.md)。

## 整理前固定正文

以下均固定在`b334920907de0324bf3e0146bb78433742356a6c`，不会随着分支变化。离线用`git show <完整SHA>:<仓库相对路径>`读取；不需要切换工作树或联网。旧锚点随这些固定正文阅读，不以当前文件同名推定语义仍有效。

- [AGENTS.md](https://github.com/lfrledh/D/blob/b334920907de0324bf3e0146bb78433742356a6c/AGENTS.md)
- [README.md](https://github.com/lfrledh/D/blob/b334920907de0324bf3e0146bb78433742356a6c/README.md)
- [docs/PRODUCT_PRINCIPLES.zh-CN.md](https://github.com/lfrledh/D/blob/b334920907de0324bf3e0146bb78433742356a6c/docs/PRODUCT_PRINCIPLES.zh-CN.md)
- [docs/PRODUCT_GOALS.zh-CN.md](https://github.com/lfrledh/D/blob/b334920907de0324bf3e0146bb78433742356a6c/docs/PRODUCT_GOALS.zh-CN.md)
- [docs/PRODUCT_STRATEGY.zh-CN.md](https://github.com/lfrledh/D/blob/b334920907de0324bf3e0146bb78433742356a6c/docs/PRODUCT_STRATEGY.zh-CN.md)
- [docs/CURRENT_ACTIONS.zh-CN.md](https://github.com/lfrledh/D/blob/b334920907de0324bf3e0146bb78433742356a6c/docs/CURRENT_ACTIONS.zh-CN.md)
- [docs/MULTI_AGENT_WORKFLOW.zh-CN.md](https://github.com/lfrledh/D/blob/b334920907de0324bf3e0146bb78433742356a6c/docs/MULTI_AGENT_WORKFLOW.zh-CN.md)
- [docs/TASK_SPEC_TEMPLATE.md](https://github.com/lfrledh/D/blob/b334920907de0324bf3e0146bb78433742356a6c/docs/TASK_SPEC_TEMPLATE.md)
- [docs/MODEL_SUPPORT_AND_RELEASE.zh-CN.md](https://github.com/lfrledh/D/blob/b334920907de0324bf3e0146bb78433742356a6c/docs/MODEL_SUPPORT_AND_RELEASE.zh-CN.md)
- [docs/DELIVERY_AND_MODEL_BUDGET.zh-CN.md](https://github.com/lfrledh/D/blob/b334920907de0324bf3e0146bb78433742356a6c/docs/DELIVERY_AND_MODEL_BUDGET.zh-CN.md)

规则去向与替代依据见[本轮任务](tasks/D-CONTEXT-RESET-01.md#规则去向)。旧模态导航/节点后置/模态全完成后组合已被P2026-09-23.1替代；安全、数值、兼容、许可与旧失败预算未删除。过去的当前状态及统计只对原版本有效。任务历史与外盘证据不批量搬迁、不清理。

## 最早用户材料（historical-fact）

本目录保留用户提供的三份旧 AI 协作材料，内容按原文复制。来源为本会话附件，2026-09-06 归档。

- ORIGINAL_VISION.md：原始愿景总结，文内未注明日期。
- PROJECT_PLAN_2026-02-25.md：技术规划 2.0。
- PROJECT_GUIDE_2026-02-25.md：项目与旧助手协作指南 2.0.0。

这是历史依据，不是当前代码状态或执行规范。尤其“所有 Actor 方法 nonisolated”“Module 一律 unchecked Sendable”“AI 不能改文件/构建”等条款已不适合作为本项目当前规则。当前规则见根目录 AGENTS.md 与 docs/decisions。

<a id="ui-presentation-takeover"></a>
## 2026-10-08 展示重构接手

UI-REFINEMENT-01 原位归档，展示被用户拒收，部分实现/证据保留；后继[UI-PRESENTATION-REBUILD-01](tasks/UI-PRESENTATION-REBUILD-01.md)。79f未原生验、阅读/fit/封装/拖放/宿主失败转接；常驻规则/保护/旧预算继续有效。

接手前完整正文固定于 **6abf4e1d4a1d1b6cd0cd454c338920a681e6d1e0**：
- [旧当前行动](https://github.com/lfrledh/D/blob/6abf4e1d4a1d1b6cd0cd454c338920a681e6d1e0/docs/CURRENT_ACTIONS.zh-CN.md)
- [旧集中审计](https://github.com/lfrledh/D/blob/6abf4e1d4a1d1b6cd0cd454c338920a681e6d1e0/docs/FAILURE_AND_PERMISSION_AUDIT.zh-CN.md)
- [旧79f试用入口与结论](https://github.com/lfrledh/D/blob/6abf4e1d4a1d1b6cd0cd454c338920a681e6d1e0/docs/RELEASE_FREEZE_TRY.zh-CN.md)
- [旧任务原位记录](tasks/UI-REFINEMENT-01.md)

离线：`git show 6abf4e1d4a1d1b6cd0cd454c338920a681e6d1e0:docs/CURRENT_ACTIONS.zh-CN.md`；集中队列将冒号后路径改为`docs/FAILURE_AND_PERMISSION_AUDIT.zh-CN.md`。只压缩当前入口，不搬/删旧证据或个人文件。

<a id="non-ui-20261011"></a>
## 2026-10-11 非 UI 有限整理

固定整理前版本 `bb821f1fe31a263d33b1feeb33ee3cf3e7294d74`（P）。离线使用 `git show <完整SHA>:<路径>`，无需切换/回退。

| 原位置及日期 | 固定全文 | 现行替代/保留 |
|---|---|---|
| 当前行动，2026-10-10 R1—R16回顾 | [P/current](https://github.com/lfrledh/D/blob/bb821f1fe31a263d33b1feeb33ee3cf3e7294d74/docs/CURRENT_ACTIONS.zh-CN.md) | [当前行动](../CURRENT_ACTIONS.zh-CN.md)只保留本轮身份、保护和下一动作；失败/反馈/预算仍在固定正文及原任务，未验项在集中队列。 |
| 导航，2026-09-24/26与10-08结构 | [P/map](https://github.com/lfrledh/D/blob/bb821f1fe31a263d33b1feeb33ee3cf3e7294d74/docs/REPOSITORY_MAP.zh-CN.md#L3-L33) | [现行导航](../REPOSITORY_MAP.zh-CN.md)；旧包/schema的兼容责任保留。 |
| T0/META共同回执，2026-09-08 | [唯一共同原文](https://github.com/lfrledh/D/blob/bb821f1fe31a263d33b1feeb33ee3cf3e7294d74/docs/tasks/D-T0-WORKBENCH-01.md#L142-L152) | [META摘要](tasks/D-META-PNG-01.md#最终本地接纳与恢复检查点2026-09-08)；T0原文不删。 |
| AUDIO/HUM授权续办，2026-09-10 | [唯一共同原文](https://github.com/lfrledh/D/blob/bb821f1fe31a263d33b1feeb33ee3cf3e7294d74/docs/tasks/D-AUDIO-BACKEND-01.md#L54-L66) | [HUM摘要](tasks/D-HUM-ENTRY-01.md)；AUDIO后继失败/预算及HUM后续录音故障保持。 |

原文→当前的双向定位由本表、当前行动和导航链接构成；旧提交内容不可更改，不在固定历史中伪造新链接。本轮完整前后位置/字节变化/链接核验记录由[非 UI 交付](tasks/D-NON-UI-REPAIR-20261011.md)关联。没有新复制一套完整历史、删除许可或清理旧候选。

<a id="ui-closeout-20261030"></a>
## 2026-10-30 UI串行收口归档

迁移基线完整 `a9978ed68e8501a1048b9fa17f46204bd734b1e9`。本次只归并入口与状态，不更改历史失败、预算、已验版本或承诺。

| 原文件 | 归档全文 | 当前责任 |
|---|---|---|
| CURRENT_ACTIONS | [UI-CURRENT](UI-CURRENT-THROUGH-20261030.md) | [唯一当前入口](../CURRENT_ACTIONS.zh-CN.md) |
| D-UI-CONSOLIDATED-01 | [UI-TASK](UI-TASK-THROUGH-20261030.md) | [活跃接续与交付索引](tasks/D-UI-CONSOLIDATED-01.md) |
| FAILURE_AND_PERMISSION_AUDIT | [UI-AUDIT](UI-AUDIT-THROUGH-20261030.md) | [原D-I001–031唯一状态](../FAILURE_AND_PERMISSION_AUDIT.zh-CN.md) |

原文可离线 `git show a9978ed6:docs/…` 对照。归档仅补历史声明、相对链接和D-I锚点；原始trace/图片不搬迁。旧任务锚点保留短跳转，仓库内跨文件旧锚点改指归档。现行永久决定仍在原则/协作规程，旧语句不从归档重新生效。
