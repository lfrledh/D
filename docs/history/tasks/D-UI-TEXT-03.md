# D-UI-TEXT-03：统一用词与去掉内部术语（第二批）

规格 r1（2026-12-04）。由产品负责人与设计方提供。稳定规则见[协作规程](../../MULTI_AGENT_WORKFLOW.zh-CN.md)。

## 背景

TEXT-02 的 97 行已在 r7 实装。r7 同时回报，中文语言包里还有：
- 123 个 key 含“流程”；
- 6 个 key 含“恢复保存”。

另外，帮助说明和若干错误里，仍有给开发看的说法：“准入”“门禁”“所有者”“运行原图”。

用户希望整理好的文字直接交给 agent 实装。本批共 157 行，都在 `D-UI-TEXT-03-rewrite.tsv` 里。

| 部分 | 行数 | 内容 |
|---|---:|---|
| A | 126 | “流程”改为“工作流”，“恢复保存”改为“重试保存”，顺带把几条说明改通顺 |
| B | 30 | 去掉“准入、门禁、所有者、运行原图”等内部说法 |
| C | 1 | TEXT-02 待查项 `confirmDraftUnchanged`：按 r7 查到的触发条件写好正文 |

**不改**的两个 key：`consistency.help.TAB-WORKFLOW-LEFT-PROGRAMS.purpose` 和 `metadata.panel.workspace.controlPrograms`。里面的“流程控制”是控制流的意思，保留。

## 写法（沿用 TEXT-01、TEXT-02）

- 概念名用“工作流”。
- 按钮“重试保存”与 `common.action.retrySaving` 同名。
- 带“并继续工作流”的按钮叫“重试保存并继续工作流”，英文为 “Retry Saving and Resume Workflow”。
  - 帮助里的同名条目，与按钮保持一致。
- “运行原图”改为“正在运行的工作流”。
- 帮助说明写给普通用户看：
  - 说这个操作什么时候可用、会不会改动东西；
  - 不说“准入”“门禁”“所有者”。
- 模型节点详情（`modelNode.owned.*`）是技术说明，保留 MiB、profile、token 等术语，只改中文的通顺度。

## 改写表

**列**：`key`、`part`、`zh_now`、`en_now`、`zh_new`、`en_new`、`note`。

**应用方法**：
- 用 `zh_new`、`en_new` 替换两份语言包里的值。
- 应用前逐行核对 `zh_now`、`en_now` 与语言包当前值一致；不一致的行跳过，列进记录。
- 文字里的换行就是真换行。
- 设计方已在 `8b0afce` 上复核：157 行的当前值全部一致；占位符前后相同；改后的中文不再含“流程”（两处“流程控制”除外），也不再含“恢复保存”。

**与 D-LEGACY-01 的关系**：若 LEGACY-01 删除了表中的某个 key，照删，在记录里列出。

## 验收

1. 应用的行数、跳过的行数及原因。
2. 复跑 TEXT-01 的盘点脚本：
   - 13 项语言检查为零；
   - 中文包里“流程”只剩两处“流程控制”；
   - “恢复保存”为零。
3. **普通 App 截图**（中英各一）：
   - 任一处 `consistency.help.MENU-*.object` 的功能指南；
   - 节点工作流“重试保存并继续工作流”按钮（能触发的话）；
   - “正在运行的工作流 · 编辑时会创建副本”标签。

## 规格

- task_id：D-UI-TEXT-03；spec_revision：r1。
- source_base：本批第 1 段把 r6 与 r7 合入 main 之后的 SHA。
- 允许路径：两份语言包；本任务文件及 TSV。只改值，不改 key，不改代码。

## 工作包

| WP | 内容 | 停点 |
|---|---|---|
| WP1 | 核对并应用 | |
| WP2 | 验收截图 | 停点 B |

## 记录

r8 已对照 `8b0afce9` 核对 TSV 的 157 行原值，并读回正式语言包中的 157 对定稿。A 组 126 行、B 组 30 行、C 组 1 行，跳过 0 行。中文改动 157 个值，英文改动 66 个值，其余英文已与定稿一致。用户裁定 `modelNode.owned.c183` 沿用“材料绑定”，其余文字保留改写；同一裁定已写回 TSV 与正式资源。

13 项语言检查均为 0。仅两条表达控制流的“流程控制”保留，“恢复保存”剩余 0 处。源码提交 `1a5ca835`，术语更正 `27cb2a63`。本轮本地证据目录 `D-Development/AgentTrials/D-REL-01/run-20261204-r8/` 内的 `text03-approved-readback.json` 和 `text03-guard-corrected.txt` 可分别核对逐行读回结果与检查器输出。

已从普通包 `40913986` 直接读取两份正式资源，对照本任务 TSV 的 157 行，两种语言共 314 个值全部一致，包含用户裁定的“材料绑定”。归档证据在 `evidence/text03-in-40913986.json`。界面实图另列。

最终普通 Release `609857ad` 的中、英文资源已从实际 App 读出。157 对定稿逐项相符。该次读回见本轮 `evidence/text03-609857ad02997a2ae74f601a42cd5159a6d78c12.json`。

两处指定截图涉及现行控件的文字来源。该版本的工作流标题显示图名和锁图标，编辑副本的说明来自 `consistency.copy.copyOnEdit` 的悬停帮助。运行处于保存状态时，历史面板的按钮取 `workflow.dock.retrySave` 或 `workflow.action.saveFailureRecord`。指定的 `workspace.runningOriginal` 和 `workflow.action.resumeSaving` 均在正式语言包中；生产显示代码里没有找到两者的调用。功能指南另有与第二个按钮同名的条目。后续若要在控件上显示这两段正文，需确认接到哪个现有位置；本批只改语言包值。固定版本源码、同值键和调用位置见本轮 `evidence/text03-consumer-readback-609857ad.json`。
