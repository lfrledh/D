# D-FIX-02：无法认领的 ACE 记录可以搁置；录音权限；启动日志

规格 r1（2026-12-04）。由产品负责人与设计方提供。稳定规则见[协作规程](../../MULTI_AGENT_WORKFLOW.zh-CN.md)。

## 背景

r6 的 D-FIX-01 F2 与 D-REL-01 §3 留下三项。都不大，放在同一个任务里：

| 项 | 问题总表 | 级别 |
|---|---|---|
| G1 | R016：模型库级的 ACE 恢复问题，用户在界面上没有办法处理，只能一直停着新的模型准备 | 二级 |
| G2 | R019：同时签入了两项录音权限，是否都需要没有证实，可能影响商店审核 | 三级 |
| G3 | R020：启动和退出失败时，日志里的系统错误说明可能带文件路径 | 三级 |

另外，D-REL-01 §3 提到“16 GB 机器的推荐输出上限只有 256 token”。经核对，`ExecutionRecommendations` 只被旧工作区的文字页使用（`ProjectDocumentsView.swift:411`），对话、快速生成、节点工作流都不读它。它随 D-LEGACY-01 一起处理，不在本任务里改（问题总表 R018）。

## G1 · 搁置无法认领的记录

### 现状

F2 之后，有两类失败：
- 能确认归属的，记到对应模型上。
- 无法确认归属的，记在库级，例如：
  - 记录无法解码、模型 ID 缺失；
  - 文件名或并存记录冲突。

库级的情况下：
- 已安装的模型照常可用；
- 新的 ACE 准备与清理暂停；
- 模型库顶部显示 `model.library.recoveryPending` 横幅（`ModelLibraryView.swift:83–91`）。

除了重启再试，用户没有任何办法。

### 规则

**G1.1 · 横幅加两个按钮。** 只对库级问题显示，排在横幅文字右侧：
- “在访达中显示”：沿用 `common.action.showInFinder`。在访达里选中这条记录文件；记录文件不在了，就选中它所在的文件夹。
- “搁置这条记录…”：打开确认框。

**G1.2 · 确认框。** 用工作台现有的确认样式，不新增样式。文字见下表。按钮：
- 主按钮：“搁置”；
- 取消：沿用通用的“取消”。

**G1.3 · 搁置做什么。**
1. 在模型库根目录下建 `Set Aside/<本地时间，形如 2026-12-04 0215>/`。
2. 把这条记录文件，以及记录里指向 `Staging/` 之内的临时目录，**移动**进去。要求：
   - 同卷重命名，不复制，不删除；
   - 记录指向 `Staging/` 之外的路径，一律不动；
   - 已安装模型的目录一律不动。
3. 移动成功后，清除库级问题，新的 ACE 准备恢复可用。
4. 在搁置文件夹里写一份 `README.txt`（英文即可），内容为：
   - 搁置时间；
   - 移走的每一项原路径；
   - “D 不会再读取这些文件，可以自行保留或删除”。

**G1.4 · 失败时原样还原。**
- 任何一步失败，已经移走的项按原路径移回，库级问题保留。
- 给出 B 类提示 `model.library.setAsideFailed`。
- 移回也失败的：
  - 不再尝试；
  - 在提示的“原始错误”里列出每一项现在的位置；
  - 写一条日志（不含用户主目录，见 G3）。

**G1.5 · 只处理库级。**
- 能确认归属的模型级问题不加“搁置”。这类问题由下次启动、下次操作时的自动重试处理（F2 R2.4）。
- 模型级问题在模型详情里加一个“在访达中显示”，选中这个模型的目录。

### 文字

| key | 类 | zh | en |
|---|---|---|---|
| `model.library.setAside`（新，按钮） | — | 搁置这条记录… | Set Record Aside… |
| `model.library.setAsideTitle`（新） | — | 搁置这条未完成的记录？ | Set this unfinished record aside? |
| `model.library.setAsideMessage`（新） | — | D 会把这条记录和它用到的临时文件移到模型库里的“Set Aside”文件夹，不删除任何文件。之后可以继续准备新的模型。已安装的模型不受影响。 | D will move this record and the temporary files it uses into the Set Aside folder in the model library. No files are deleted. You can then prepare new models again. Installed models aren't affected. |
| `model.library.setAsideConfirm`（新，按钮） | — | 搁置 | Set Aside |
| `model.library.setAsideFailed`（新） | B | 无法搁置这条记录，所有文件都已放回原处。 | Couldn't set this record aside. All files were put back where they were. |

### 验收

1. **单元测试**：沿用 F2 的库级夹具（无法解码、模型 ID 缺失、文件名冲突、并存记录冲突）。逐一搁置后：
   - 库级问题清除；
   - 新的 ACE 准备可以开始（用替身）；
   - 搁置文件夹里的文件与搁置前的原文件，字节和摘要相同；
   - 已安装模型的文件清单和摘要不变。
2. **失败还原**：在第 2 个移动时注入失败。第 1 个移回原处，库级问题保留，`setAsideFailed` 出现。
3. **边界**：记录指向 `Staging/` 之外的路径，不移动，并在 `README.txt` 里注明“未移动”。
4. **普通 App**：在独立模型库里放一份无法解码的记录，中英各做一次：
   - 冷开后横幅显示两个按钮；
   - “在访达中显示”选中记录；
   - 搁置后横幅消失；
   - 再冷开，不再出现。

   回复里直接插图：横幅与确认框。

## G2 · 录音权限只留需要的

### 现状

`D/D.entitlements` 同时有：
- `com.apple.security.device.microphone`
- `com.apple.security.device.audio-input`

1.0 用到录音的地方：
- 节点工作流的录音输入；
- 源码里其他打开音频输入的入口：`AVAudioEngine` 的 inputNode、音频类的 `AVCaptureDevice` 等。先检索列出。

旧工作区的录音随 D-LEGACY-01 删除。

### 规则

- 在沙盒的 Release 包里，分别只留其中一项，测试两件事：
  - 第一次录音时是否弹出系统麦克风授权；
  - 授权后能否录到非静音的声音。
- 只留一项就够的，删掉另一项。两项都要的，保留，并在记录里写明依据（实测加上 Apple 文档的出处）。
- `Info.plist` 的 `NSMicrophoneUsageDescription` 保留，中英文案不改。

### 验收

- 记录里写出两种组合的实测：授权框截图，录到的音频峰值。
- 最终 entitlements 的清单。
- 节点工作流录音一次，中英各一。

## G3 · 启动日志不带用户路径

### 现状

`D/WorkbenchBootstrap.swift` 用 `NSLog` 记录 `error.localizedDescription`：
- 333：启动被拒绝；
- 442：清理临时对话；
- 449：退出清理。

系统错误说明里可能带完整文件路径，包括用户主目录。

### 规则

- 这三处，以及同一文件里其他记录 `localizedDescription` 的 `NSLog`，改为 `Logger`，日志里只写以下几项：
  - 错误的 domain；
  - code；
  - D 自己的 `presentationCode`（如果有）。
- 说明文字作为 `privacy: .private` 参数，统一日志默认不显示。
- 不改变失败时的行为与界面提示。界面上的“原始错误”仍按现状显示给用户本人。

### 验收

- 用测试替身让这三处各失败一次。导出统一日志，没有用户主目录路径，能看到 domain、code。
- 源码检索：`D/` 与 `Packages/UI/Sources/` 中 `NSLog(` 加上 `localizedDescription` 的组合，列出剩余命中项及判断。只列，不改，下批再定。

## 规格

- task_id：D-FIX-02；spec_revision：r1。
- source_base：本批开工时的同线提交（`9cc597f` 之后）。
- 允许路径：
  - `Packages/UI/Sources/DWorkbench/Models/ModelLibrary*.swift`
  - `UI/Views/ModelLibraryView.swift`
  - `D/D.entitlements`、`D/WorkbenchBootstrap.swift`
  - 两份语言包
  - 对应测试
  - 本任务文件
- **不改**：
  - 模型库的磁盘格式。`Set Aside/` 是新的子文件夹，旧版 D 不读它，也不受它影响。
  - F2 已有的隔离逻辑。

## 工作包

| WP | 内容 | 停点 |
|---|---|---|
| WP1 | G1 | |
| WP2 | G2 | |
| WP3 | G3 | |
| WP4 | 普通 App 验收；回复里插图 | 停点 B |

## 记录

（实测与截图写在这里。）


### G2 · 录音签名对照

使用同一普通 Release 可执行文件（生产源码 `7935265ffaf21fca0b9cfe6596fabac8083c829c`），克隆为只改变录音签名权限的两个测试包；二者共用单独的测试身份，各自重置该身份的麦克风授权。正式候选的系统授权未重置。分别从独立项目的节点属性点击“录制原声”。

| 测试包 | 系统读回 | 录音 |
|---|---|---|
| 仅 device.microphone | 系统策略拒绝弹窗，Microphone 被拒，authReason=5 | 未取得采样 |
| 仅 device.audio-input | 系统日志记录请求并弹出麦克风授权框，已截取该系统窗口 | 现场只列出 Mac mini 扬声器，未取得非静音采样 |

现有节点与聊天的录音共用 ProjectAudioController，经 AVAudioApplication 请求授权及 AudioQueueNewInput 打开输入。AVAudioEngine 的播放不作为录音入口。保留现有签名与两种界面语言的权限说明。有可用输入设备并获系统授权后，用仅 audio-input 的包及普通候选确认非静音声峰、中英录制和保存，再决定是否可以删减权限。外盘证据 `D-REL-01/run-20261204-r7/g2/` 包含签后清单、TCC 请求、授权截图与音频设备清单。平台定义见 [App Sandbox 麦克风权限](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.device.microphone) 和 [Hardened Runtime 音频输入权限](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.device.audio-input)。


### G3 · 统一日志导出

首次测试中三个错误都到达用户界面，但 Xcode 收集的开发日志仍展开了 `.private` 说明中的路径。修订后，含文件路径的说明在进入日志前替换为 `<path omitted>`，界面继续保留原始错误。应用宿主测试通过真实启动入口触发 7901。另两项向普通退出也会调用的清理函数注入错误，分别触发 7902 和 7903。按宿主进程与时间段导出的系统日志保留 `D.QA.LogPrivacy` 和 7901、7902、7903，三行均未带路径。其余同类 NSLog 静态检索为零。证据在本轮外盘 `tests/g3-private-proof/Logger.xcresult` 和 `tests/lifecycle-final.txt`。


### G1 · 同卷恢复

普通模型库增加库级记录的访达定位、搁置确认和同卷归档；可辨明归属的错误仍显示在对应模型。每次移动前核文件身份、路径、其他使用者和模型占用。先写入可恢复的移动意图，最后才移动原记录。中断后按实际文件位置重查，未完成的归档仍保留恢复门禁和原始诊断。

生产提交 `792f96a36835b908ad46d7e2e3fea1ea53fa7a29`。两个 ACE 测试组共 36 项通过，含五类库级反例、文件异动、失败回滚、多个竞争记录、已登记或退役的目录、中断后重建模型库、超过 4 MiB 的损坏记录和实机两块卷上的 EXDEV 拒绝。各用例与断言在外盘 `tests/g1-device-check/ace.log`。应用支持目录与所选模型库分属不同卷时，无法把记录同卷重命名到指定归档，现实现保留两侧文件；若要在这种布局允许搁置，仍需决定相应的归档位置或跨卷操作方式。普通 App 冷开与这些组件反例分别计证。

### G1 · 普通窗口的搁置与重开

在 `792f96a3` 的英文和简体中文窗口中，分别引入一份专属 QA 损坏记录。界面显示记录及可操作范围，明确确认后在同卷搁置。复核了归档位置、文件身份、原字节及说明文件。正常退出再开，原提示消失，原偏好和项目已恢复。两语的前后实图见本轮证据内 `normal/en/g1-finder-en/`、`normal/zh-Hans/g1-finder-zh-Hans/`。这两场未取得 Finder 的全局选中结果。后续在同一普通候选上分别点击两语界面的“在访达中显示”：点击前均未打开目标目录，点击后各找到唯一对应目录的 Finder 窗口，并在该窗口读回选中的原始 ace-preparation.json。随后的同卷搁置、正常退出和重开均通过。两次独立读数见 `normal/en/g1-target-window-en/receipt.json` 和 `normal/zh-Hans/g1-target-window-zh-Hans/receipt.json`。

<a id="fix02-designer-20261204"></a>
### 设计方结论 · 2026-12-04（r7 回执之后）

- **G1**：同卷的情况关闭，中英文普通 App 都已验收。跨卷的情况由 D-FIX-03 H8 处理：每一项搁置到它所在卷的 `Set Aside/`。
- **G2**：放到下一批。用户晚上可以接上麦克风并批准一次授权。
  - 届时用只保留 `device.audio-input` 的包，录到非静音的声音后，删掉 `device.microphone`；
  - 再用正式包在中英文各录一次。
- **G3 关闭。**

### 设计方结论 · 2026-12-05（r8 回执之后）

**G2 推到 r10。** 用户的麦克风暂时坏了。做法不变，见上一条结论。R019 保持三级。

### 设计方结论 · 2026-12-06（r9 回执之后）

G2 继续推迟，等用户的麦克风修好。
