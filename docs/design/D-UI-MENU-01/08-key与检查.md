# 08 key 与检查

用户裁定（2b 问题 6，交由设计方判断）：key 分两层处理，再加一套防止以后分叉的规则。

## 1. 两层

1. **共用的词改用按含义命名的 key。** 包括：
   - `07` 里列出共用 key 的名词和动作；
   - WP0 发现的、在两处以上出现的其他命令。

   它们统一放在 `common.term.*`（名词）和 `common.action.*`（动作，含它的成功提示）下。用到它的地方都指向这一个 key；旧的重复 key 直接删除，不留别名。
2. **其余 key 只改文字，不改名。** 它们大多只在一处使用，改名对用户没有可见变化。

## 2. 命名

- 形式：`common.term.<名词>`、`common.action.<动作>`，用小驼峰英文，按含义命名，不按位置或任务命名。例：
  - `common.action.export`
  - `common.action.saveToProjectAssetLibrary`
  - `common.action.savedToProjectAssetLibrary`
  - `common.term.library`
- 名词有单复数两种英文时，分成两个 key：`common.term.asset` / `common.term.assets`。中文可以相同。
- 以后新建的 key 按“区域.对象.动作”命名，例如 `chat.message.quote`、`workflow.node.duplicate`。**不再新增** `baseline02.`、`refinement.`、`consistency.` 开头的 key。这些前缀是任务名，不表示含义。

## 3. 在代码里怎么取

- 新建一个共用文字类型，例如 `enum CommonText: String, CaseIterable`。每个 case 对应一个 `common.*` key，调用写成 `CommonText.saveToProjectAssetLibrary.text(language)`。具体写法由实现决定，但必须满足：
  - 调用点不手写 `common.*` 字符串，打错字在编译时就会发现；
  - 有一个测试遍历全部 case，确认中英语言包都有对应 key 且非空；
  - 菜单项、按钮的悬停说明、无障碍标签都从同一个 case 取文字。
- 迁移顺序：
  1. 先在两个语言包里加 `common.*` key；
  2. 再把调用点逐个换过去；
  3. 最后删除旧 key。

  每一步都能单独编译、通过测试。
- `accessibilityIdentifier` 不随 key 改名。

## 4. 改动清单（WP0 产出，停点 A 核对）

文件：`docs/tasks/D-UI-MENU-01-copy-changes.tsv`，UTF-8，制表符分隔，第一行是表头：

| 列 | 内容 |
|---|---|
| `surface` | 所在界面：菜单栏 / 快速生成 / 对话 / 节点工作流 / 资源库 / 模型库 / 设置 / 其他 |
| `kind` | 类别：命令 / 字段 / 标签页 / 悬停说明 / 状态 / 出错 / 标题 / 正文 |
| `key` | 现在的 key |
| `new_key` | 迁到 `common.*` 时的新 key；只改文字时留空 |
| `zh_now` / `en_now` | 现在的中英文 |
| `zh_new` / `en_new` | 改后的中英文；要删除的 key 写 `(删除，并入 new_key)` |
| `basis` | 依据：`07 §2 第 n 行`、`01 §2.5` 等 |
| `uses` | 使用位置：文件:行，多处用分号分隔 |
| `note` | 需要判断的情况；拿不准的写“待定”及理由 |

清单开头另附一段统计：
- 每类改动的条数（改文字、迁移、删除、写法修正）；
- 拿不准的条数。

生成规则：

1. `07` 动作名对照、`02`–`06` 逐项写出的改名，全部列入。
2. 术语表“不再用”列的词，逐条扫描。意思不同的不改，在 `note` 里写明理由，并加入例外名单。例：“资源”指内存、算力时（如“系统资源不足”）不是资产的意思；“输出”在节点端口上是正确用法。
3. 写法修正：
   - 中英文、数字之间缺空格（现有约 151 条）；
   - 三个句点“...”（中文 14 条、英文 13 条）；
   - 命令类英文不是标题式大写；
   - 同一中文、英文只差大小写的 55 处，逐条按 `01` §2.6 判定。
4. 旧版界面（`consistency.legacy.*`）只做第 2 条的术语替换，不做写法以外的润色。

## 5. 检查脚本（WP8）

扩展 `scripts/check-ui-consistency.py`，新增以下检查。例外名单放在独立文件（例如 `scripts/ui-copy-allowlist.json`），每条都写原因。

| 检查 | 规则 | 失败时 |
|---|---|---|
| 禁用词 | 中文文字含 `07` §1“不再用”列的词 | 报错，除非 key 在例外名单 |
| 省略号 | 中英文含三个句点“...” | 报错 |
| 中英空格 | 中文字符与英文字母或数字直接相连 | 报错，除非在例外名单（如型号名） |
| 命令大小写 | 全部 `common.action.*`，以及传给菜单项、按钮标题的 key，英文不是标题式大写 | 报错 |
| 重复命令 | 两个命令类 key 的中文和英文都完全相同 | 报错，应合并为一个 key |
| 未使用的 key | 语言包里的 key 在代码里没有引用 | 报错。脚本要认识各个文字辅助函数自动补的前缀，例如 `baselineText` 补 `baseline02.ui.` |
| 新 key 前缀 | 新增 key 以 `baseline02.`、`refinement.`、`consistency.` 开头 | 报错。以本任务完成时的 key 集合为基准，存一份快照 |

现有检查保持不变，计数不得上升。

## 6. 术语文档

WP8 用 `07` §1 全文替换 `docs/UI_GLOSSARY.zh-CN.md`，加上共用 key 一列，作为以后新写文字的唯一依据。文档开头写一句：新增界面文字前先查这张表；表里没有的概念，先补表再写文字。
