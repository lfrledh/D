# D 界面术语

新增界面文字前先查这张表；表里没有的概念，先补表再写文字。

每个概念只用一个名字。“不再用”一列的词，在用户看得到的文字里不再出现（检查脚本拦截，例外名单见 `08` §5）。

| 概念 | 中文 | English | 不再用 | 共用 key |
|---|---|---|---|---|
| 跨项目的库窗口，列出模型、组件、程序、工具和资产 | 资源库 | Library | 资料库、共享资料库、全部资料库 | `common.term.library` |
| 本项目保存下来的那组资产 | 项目资产库 | Project Asset Library | 资产库（单说时）、素材库 | `common.term.projectAssetLibrary` |
| 项目里的一个文件，不论是导入的还是生成的 | 资产 | Asset / Assets | 素材、资源、作品 | `common.term.asset` / `common.term.assets` |
| 一次生成的产物 | 结果 | Result / Results | 生成结果、产出、作品 | `common.term.result` / `common.term.results` |
| 还没决定留不留的结果 | 候选 | Candidate / Candidates | — | `common.term.candidates` |
| 节点上的接口 | 输入 / 输出 | Input / Output | 只在节点和技术信息里用 | — |
| 给资产或消息加的星标 | 收藏 | Favorite | 与“保存到项目资产库”是两回事，不混用 | `common.action.favorite` |
| 对话这个模式 | 对话 | Chat | 聊天 | `common.term.chat` |
| 一段对话 | 对话 | Conversation | 会话、聊天 | `common.term.conversation` |
| 对话检索和引用的文档 | 资料（个人资料库 · 本项目资料） | References（Personal References · Project References） | 英文不再用 Sources | `common.term.references` |
| 回答引用的出处 | 来源 | Sources | — | `common.term.sources` |
| 生成时写的文字 | 描述 | Prompt | 提示词（“系统提示词”仍叫“回答规则”） | `common.term.prompt` |
| 管理本机模型的窗口 | 模型库 | Model Library | 模型管理 | `common.term.modelLibrary` |
| 一张节点图 | 工作流 | Workflow | — | `common.term.workflow` |
| 三个模式 | 快速生成 · 节点工作流 · 单次生成 | Quick Generation · Node Workflow · Single Generation | Quick、Single | `common.term.quickGeneration` 等 |
| 窗口两侧的栏 | 左边栏 / 右边栏 | Left Sidebar / Right Sidebar | 左侧工具、右侧结果、侧栏 | — |
| 一个对象的说明信息 | 详情 | Details | 详细信息 | `common.action.details` |
| 详情里折叠起来的技术字段 | 技术信息 | Technical Information | 技术详情 | `common.term.technicalInformation` |
| macOS 的文件管理器 | 访达 | Finder | 中文界面里的“Finder” | — |
| 对话的预设 | 对话预设 | Chat Presets | 聊天预设 | `common.term.chatPresets` |

节点库、模型节点、程序节点、自定义节点四个名字已经清楚，不改。
