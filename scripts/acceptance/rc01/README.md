# D-RC-01 复查

在开发 SSD 的已有 D 工作树中执行，给本次证据留独立目录。不要指向真实作品。需要本机已准备的引擎和 SwiftPM 依赖，以及本次独占的桌面。不要同时运行编译、模型或其他自动化。

```bash
export E=/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-REL-01/run-20261226-rc01
export D_WORKBENCH_CACHE=/Volumes/CodexProjects/Codex/BuildCaches/D-Workbench
export D_DEVELOPMENT_RESOURCES=/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-REL-01/run-20261225-close04/resources
bash scripts/acceptance/rc01/run.sh all
```

- `inputs` 编译定向工具，制作 10 类图片、300 轮历史样本，检查语言资源。命令不下载模型。
- `components` 按本次工作树源码核对模块、重新生成 UI 调试对象，链接独立 AppKit 宿主。使用可输出 description.json 的 SwiftPM native 构建方式。每个语言与配色分别在隔离目录运行，按窗口号截取 37 个样本，保留缺图、重复和失败。组件图只证明该状态可渲染。76、81 共用同一详情视图。
- `audit` 仅在可用的 macOS 桌面和有效认证下执行。独立标识、本地离线的 Debug 宿主。首个语言失败即保留证据并停止该组，不点击系统认证。系统审计问题与路由不可达分别计数。
- `all` 按上述顺序执行。自动输出在 E/evidence/rc01-auto-*、E/rc01-panels-*、E/evidence/D15-*。失败的原始证据只留本地。

真实推理、决定、下载与导出仍在普通隔离 QA 上操作。WindowMovie 仅录指定标识和路径的 QA 窗口，STOP 文件控制正常收尾。Photos compare 对照方向和像素，observe.py 只观察该 QA 进程及其项目快照。FindHistory 需先用正常导入入口载入生成的历史样本。DragSource 和 DragGesture 需在本轮 tools 下编译，使用 QA 当下的窗口位置和独立收件箱。没有授权不得操作其他窗口或通过访问控制。
