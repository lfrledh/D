# D-CLOSE-03 · 视频、外观和交付核验

2026-12-25，`codex/ui-consolidated-20261020`，从 `bc01412b83136231caa5c05cb849c460e69650d9` 继续。单独的交付记录提交不改变包内身份。未合入 main。

普通开发签名 Release，build `2026.12.25-0639`，产品源码 `07990939eeb97483f799142e8f6a7df3636b68f7`。资源清单 `51ce87d296fd0376c668ca56789276b3483bd15924a6182436a7f1d90be0b58e`。两份均核签名、沙盒、七套引擎、无随包模型权重和 FFmpeg。各自的 `prelaunch.json`、`verify.out`、`release-facts.json` 和完整 `D.xcarchive` 与 App 同级。

证据根目录 `/Volumes/CodexProjects/Codex/D-Development/AgentTrials/D-REL-01/run-20261225-close03`。以下路径均相对于此处。对照页为 `review/index.html` 与 `review/LTX/index.html`。本地证据仅供验收，不上传项目和媒体。

|普通包|路径与标识|主程序 SHA-256|
|---|---|---|
|全新，未启动|`candidates/clean/07990939eeb97483f799142e8f6a7df3636b68f7/D.app` · `first-test.D.preview.close03cleanv07990939`|`bb6441bea0449d60ba5aee45e5183f5431ed05efabef463d652b3d939a7ed175`|
|QA，保存退出|`candidates/qa/07990939eeb97483f799142e8f6a7df3636b68f7/D.app` · `first-test.D.preview.close03qav07990939`|`dac85e278bfe119bcc8ab5a672a9fbf2e2f5f7dd0c283da1de21240c1c9ada9b`|

## 1. 首帧采用 B（R078）

先给 CVPixelBuffer、VTCompressionSession 与解码路径指定一致的 Rec.709 三项，不再多做传递函数转换。对 256² 独立纯色整图取所有像素、所有通道最大绝对差。白、黄、青、绿、品红、红、蓝、黑依次为下表数字。另加的 (60,103,126) 两路中心均为 (60,103,125)。相邻彩条 4:2:0 边界混色另记，未拿中心点冒充全图通过。

|A 的质量|苹果硬件|苹果软件|
|---|---|---|
|0.80|1 / 1 / 1 / 2 / 2 / 1 / 1 / 1|1 / 2 / 3 / 4 / 2 / 2 / 4 / 0|
|0.58|0 / 4 / 4 / 4 / 3 / 4 / 5 / 0|1 / 2 / 3 / 4 / 2 / 2 / 4 / 0|

山景、纹理、水彩和猫四组，旧处理相对原图的 RGB 平均绝对差为 1.2464、7.7435、5.1496、1.8384，A 硬件 0.58 为 1.2713、9.3646、5.2161、2.0430，比值 1.0200、1.2093、1.0129、1.1113。软件纯色超过 3，调质后纹理仍超过 1.15。依既定规则选 B，LTX 直接使用已核的输入 PNG 字节。H3 仍走原 RGB 路线。测试保留输入身份与变更拒绝。

- 读数见 `evidence/{multi,fine,solid}.log`、`tests/colors/A2-hw.580/measure.json`。A 是隔离试验，产品不保留已淘汰的有损处理。
- `review/LTX/index.html` 同组并排播放，`evidence.json` 可回查全部图片和视频。2.3 Q8 / Gemma3 Q4，256×256、9 帧、24 fps、30 步、CFG 3、STG 0、种子 42。每组固定提示与输入，前两组复用 D-MEDIA-01 的旧处理及 B，新增其 A 和后两组的三种处理，共 8 次新生成。后两组取水彩副本和 Vendor 中的猫图，未修改原件。样片用于比较色彩，未替设计方判断画质。

## 2. 进度

H3、LTX 固定上游的实际完成回调在各自运行目录追加结构化步数，LTX 在本步更新求值后才报数。独立通道 `progress.v1` 不解析控制台。Swift 从持有的目录描述符读、核文件身份和连续序号，进程退出、取消与失败都先回收任务。步前、解码、写出分别按实际阶段切换，Quick 和节点共用状态，跨类型显示来源。未增加估计百分比或倒计时。

## 3. 新建视频的时长

默认尺寸 256×256，24 fps，种子 42，分层方式，提示 A small boat on a calm lake.，负面为空。LTX 2.3 Q8 30 步、CFG 3、STG 0，H3 FL2VA BF16 20 步、引导 1。每档一次，从启动真实引擎到苹果写出及核验。RSS 是系统 time -l 最大驻留读数，另列约每 0.8 秒取样的进程树 RSS 和的峰值。两者都不是整机、GPU 或整个应用峰值，不相加。

|型号|帧|秒|相对首档|最大 RSS GB|进程树取样 GB|
|---|---:|---:|---:|---:|---:|
|LTX|9|635.92|1.000|4.085|3.946|
|LTX|25|663.38|1.043|4.489|4.415|
|LTX|49|746.97|1.175|4.734|4.512|
|H3|22|329.85|1.000|4.744|4.325|
|H3|39|348.60|1.057|4.845|4.826|
|H3|56|431.36|1.308|5.265|4.858|

六档均有完整步骤和解码事件及成片。见 `tests/real/bench/{ltx9,ltx25,ltx49,h322,h339,h356}/` 的 request.json、progress.v1、proof.json、output.mp4。按 1.5 倍规则新建 LTX 为 49 帧，H3 为 56 帧。其他 LTX 精度和 2.5 按要求共用新建默认，没逐个测速。Wan 只补时长。原节点保存的 9、22 等仍按存值生成。时长按有理帧率随字段变化，未填完不沿用旧数。

### 普通包实测第 2、3 节

全程使用最终 QA，隔离的独立工作区和 `qa/qa.dproject`，没有注入安装、改请求、启动交付全新包。用模型库系统选择器指向准确 H3 和 LTX 2.3 Q8 / Gemma3 Q4，均点原位使用。设置确认 “2, used in place”。单次允许低内存，没有记住偏好。证据是 `tests/native.jsonl` 与 `review/qa-*.png`、同名 AX 读回。

|操作|观察与落盘|
|---|---|
|H3 文字，256²，24 fps，56 帧，20 步|在 1/20 停，看到释放，恢复后同配置再生成。约 440 秒进入解码，466 秒写出。切到图像页显示 Generating video · 1/20。保存到 Replay，重开独立项目、从 Quick 结果导出。56 帧 H.264 + AAC，2.333 秒，238584 字节，SHA-256 `7ed4c866afd879a26f61b8cf04723f3cd4a46feff02662e0b30c054c882f8756`。|
|LTX 带首帧 source.png，256²，24 fps，49 帧，30 步|标注 First frame，1/30 停，原输入保留，再生成。约 767 秒解码、770 秒写文件。跨页读到 Generating video · 1/30。保存、正常退出、重开后导出 49 帧 H.264 + AAC，2.042 秒，89237 字节，SHA-256 `6205e761fd3642b162ba3ddcf458abf7d9b7af9df6bd303265fa5e931053a9e4`。|
|工作流|两次从成片继续到节点。H3 属性 56 帧约 2.3 秒，实际提交，节点和底栏均读到 1/20，点停止、释放、保存。LTX 属性 49 帧约 2.0 秒，实际键入 25 变 1.0，再输入 49 恢复 2.0。原请求未改。|

- 进度按界面采样开始计时，不能与上表引擎计时直接比较。两次完整界面采样分别捕获 1–19 和 1–29，末步即进入解码，未宣称图上停留过 20/20 或 30/30。见 `evidence/{h3full,ltxfull}.jsonl`、`{h3stop,node-real,ltxreal}.log`、`{h3,ltx}-export.json`。两份导出均与具名项目内对应文件逐字节相符。未对 Wan 再推理，未作用户画质或听感接纳。
- 导入另在同一包项目资产库通过系统面板实际导入四个 cfr-b{0,2}-a{0,1}.mp4，保存后项目清单有四条。见 `evidence/guimp2.log` 与重开后的 `review/qa-library-selected.ax.txt` 第 483–498 行。三原因组合弹窗及展开前后见 `qa-combo-import`、`qa-combo-details`。

## 4. 外观与回归

旧 QA 测完后修改。七处原生列表共用 WorkbenchListStyle，透明、无系统行分隔和蓝色选中底，使用主题选中、悬停及细线，保留原生选择语义。15 处小块用主题底和主文字。原来的层级 secondary 在承载视图内继续降低明度对比，浅色说明改用调色板实色，深色说明沿用原层级。原生选择仍保留。没有替用户验收旁白或玻璃手感。

发现并修复了一次新增回归。早期 78f71726 单行项目文件列表缺行且主线程忙，采样及 dSYM 定位 viewDidMoveToWindow → ListHighlight.attach → setSelectionHighlightStyle → reload → 行回收时恢复样式。a972669b 将样式生命周期移到整张表，避开挂窗时同步重载。单行挂窗初次和 reload 后仍选中且可见。普通包重新走相同路径，双语项目行与详情均在，关闭和重开正常。见 `evidence/project-timeout.{sample,symbol}`、`evidence/list-before/qa-project-check.png`。第二轮从原图找到键盘说明和搜索占位仍淡，07990939 修复后重新打包取证。

原始窗口 1280×820。以非禁用文字字芯与邻近主要背景按 sRGB 相对亮度计算，对比实图见 `review/index.html`。抽点并非所有字形的最低值。

|位置|旧浅色|最终浅色|
|---|---:|---:|
|外观说明|2.83|6.14|
|版本号|2.51|6.11|
|项目范围|2.94|7.09|
|节点左栏说明|2.93|7.25|
|对话引导|2.94|7.20|
|键盘说明|2.83–2.85|6.33|
|搜索命令、搜索模型（第二轮修前）|3.68、3.14–3.16|5.74、6.50–6.55|

外观说明和版本号取稳定后的中文窗口，见 `evidence/final-gallery.txt`，较早截取是 6.15、6.29。键盘说明和搜索框另取 review/qa-{zh,en}-light-{assistance,global-models}.png 独立抽测。其余固定点见 `evidence/contrast-qa.txt`。浅色选中行实测资源库 5.42，项目中文 5.45、英文 5.53。QA 实际按上下键并用 Shift 扩到两项，见 `qa-library-{selected,down,multi}.png`。单行挂窗回归见 `singleSelectedListRowSurvivesNativeStyleReload`。

中英各 20 个主画面按浅深排列，另列运行、确认和切页。两页本地文件引用均已检查。没有为穷举询问窗口破坏项目或授权，未覆盖所有弹窗、每一种列表选择和所有对比度位置。深色保留原说明层级，未全局改色。最终中文深色项目选中行的“待核对”区域 3.54，设置两段说明 4.11、3.86，版本号 3.45，英文首段说明和版本号 4.07、3.44，低于 4.5。按保留深色约束，将这部分留给设计方，不能写作双主题全面达标。

## 5. 视频导入（R075）

- 修前，旧组件可收无 B 帧无声文件和两种 48 kHz 双声道文件，但拒绝普通无声 B 帧、单声道和 44.1 kHz。见 `evidence/{import-before,stereo-before}.log`。有声带 B 帧并非一概失败。
- 修后，H.264 压缩样本按显示时间核对唯一完整恒定网格，解码时间单独校验。重复、缺帧、解码倒退、截断、音画不同步和大小门禁继续生效。导入可读单/双声道 AAC、32/44.1/48 kHz。带配方的生成结果仍按原采样率、声道和配方验证，包括重开及跨项目收录。
- 7/7 正例。无 B 帧、2 个 B 帧两组，每组无声、单声道和双声道，另加 44.1 kHz。每件都经 ProjectStore 导入、关闭、重开、读取、无覆盖导出，原文件和导出逐字节一致，导出件用 AVPlayer 静音播至末尾。见 `tools/reopen.swift`、`tests/import/`、`evidence/ok-2.log`。这是实际媒体与原生组件实跑，不是七次 GUI 或人工听感。
- 5/5 反例。offset、hevc、matrix、vfr，以及 matrix-offset-hevc 分别给出非零起点、HEVC、旋转、变帧率与三原因并列，原始诊断保留在技术信息。第一版 rotate.mp4 未写入旋转矩阵，不能当作反例。核对轨道后另制 90° 样本并重验。见 `evidence/{bad-1,bad-2}.log`、`tests/import/matrix*.json`。FFmpeg/ffprobe 仅在包外制作和核实测试输入。
- iPhone 仅按格式对照，未实拍。H.264、无方向矩阵、零起点、恒定帧率、兼容音轨且符合现有容器和大小限制的文件可以导入。高效格式的 HEVC、常见带旋转标记的竖片、变帧率或带非零起点的片段不能直接导入。单凭手机选项、后缀或横竖屏无法判定。没有扩大到 MOV 全格式或自动转码。

## 回归与独立复核

- `evidence/wb7.log` 与 `tests/workbench/Logs`，完整 `bash scripts/test-workbench.sh`，2,730 项，2,691 通过、1 项已知且用户接受、38 跳过、0 新增失败。原始前台日志保留玻璃深色同一用例 hover / press 的两处期望差异，按 D-CLOSE-02 已裁定的汇总方式，不改阈值。跳过的原生、特定模型与外部条件用例不算通过。
- `evidence/compile.log` 71 个视频断言，`close03-051517.json` DMLXTests 39 项。Python 见 `py-all.log` 132+7+11，`ltx-python-2.log` 7，`wan-python-2.log` 八组共 90，`wan-weight.log` 22。早先用通用 patch 套固定上游、同进程重复初始化 Torch、缺少权重会话模块搜索路径的失败日志均保留。改用打包时的定版补丁校验、各套件分进程、补正确模块路径复验。
- 独立静态复核过进度和默认值、列表与小项、导入与保存范围，修正了带生成配方视频的重开/跨项目核验、多个原因展示、系统语言恢复和收录目标提示。没有改主分支、商店配置、麦克风、打赏或许可。

## 6. 小项

18 项均有实现，表内保留具体未验范围。文件名以 review 下 QA 截图或相应 AX 记录为准。

|问题|改动|证据与边界|
|---|---|---|
|R076 · 顶部工具条接收文件|拒绝落在工具条上的外部文件，内部拖放类型仍分开。|组件通过。WorkflowDragBoundaryTests.toolbarRefusesExternalFilesOnlyOverTheCanvas 、WorkbenchLocalGlassTests.actualWorkbenchTopRowDoesNotRouteDragIntoCanvas 和 WorkbenchChildPanelTests 真实控件边界，普通包跨应用松手未重做。|
|R072 · 跨项目分类拖放|跨项目或失效载荷在分类入口显示 baseline02.library.invalidDrop。|组件通过。WorkflowDragBoundaryTests 断言异常编号，SharedLibraryBrowser 传到错误提示。普通包未实拖两个项目。|
|R074 · 菜单混用语言|仅在用户明确指定时写 D 的语言偏好，跟随系统时恢复原值，设置说明重开生效。|普通包通过。tests/native.jsonl 的 menu-en 和 menu-zh，重开后 File、Edit、View、Window 和对应中文，已恢复跟随。|
|R077 · 文稿图标偶现|保留文稿地址，隐藏自绘标题区多余的代理图标。|普通包复验。旧版第 7/10 次出现，修后深色对照 10 次无白块。最终包 10 次重开时系统已转浅色，原阈值不适用，改比同区范围和实图，均未见图标。见 evidence/proxy-{before-count,both-count,final-count,range}.txt 和 review/qa-proxy-*.png。不能排除偶发复现。|
|R079 / N1 · 原位视频漏计|设置按安装计数，执行文件不重复计数，不新增删除权限。|普通包通过。qa-models-two、externalVideoPackCountsOnceWithoutGrantingDeletion。|
|R080 / N2 · 模型卡悬停框|悬停覆盖卡片轮廓。|源码与构建。SharedModelLibraryCard，缺普通包悬停前后定点对照。|
|R081 / N3 · 询问时背景高亮|自绘询问出现时阻断后层卡片悬停。|源码与构建。DualWorkbenchView、SharedModelLibraryCard。普通包见 qa-ltxfull-ask，未覆盖每种询问的指针移动。|
|R082 / N4 · 准备标签|胶囊左右各留 8 pt。|源码与构建。WorkflowCanvasView，未逐状态量取像素。|
|R083 / N5 · 模型文件检查提示|进度旁显示检查阶段。|普通包通过。qa-checking-H3、qa-checking-LTX。|
|R084 / N6 · 首尾帧文件用途|文件名前按用途加首帧、尾帧。|普通包首帧通过，见 qa-ltx-first。尾帧分支查 QuickMaterialComposer，未另跑双图。|
|R085 / N7 · 资源库双标题|节点分支移除重复内标题。|普通包核对。qa-{zh,en}-{light,dark}-global-library，其他分支保留原语义。|
|R086 / N8 · 资源库搜索提示|短提示，原说明移到悬停。|普通包核对搜索框，见同组资源库图。说明经 SharedLibraryBrowser 核对，未单独抓取悬停气泡。|
|R087 / N9 · 项目文件重复关闭按钮|去掉额外文字按钮，保留窗口关闭入口。|普通包核对。qa-{zh,en}-{light,dark}-project，退出与重开正常。|
|R088 / N10 · 空值详情|没有值的元数据行不显示，保留有值行。|源码与构建。SharedAssetMetadataPanel，未覆盖不同媒体的每个空字段。|
|R089 / N11 · 右栏标题对齐|标题与下方内容共用左边界。|普通包实图。qa-{zh,en}-{light,dark}-workflow，未在所有栏宽量取。|
|R090 / N12 · 关于页版本与声明|显示版本和第三方声明入口，保持支持入口。|普通包通过。qa-{zh,en}-{light,dark}-{about,notices}，打开已有窗口。|
|R091 / N13 · 无音频模型引导|无模型时提示从模型开始。|普通包通过。qa-en-light-audio-ready、其他三组 audio。|
|R092 / N14 · 收录询问标题和按钮|标题与单目标按钮使用指定中英文，保留原有目标和确认规则。|源码和双语资源核对。QuickGenerationView.swift:1297–1312 在已有收录询问内用 quick.collect.title 和 quick.collect.add。两次实际保存见 qa-h3-save、qa-ltx-save，直接保存未验证此弹窗。|

## 7. 商店预检（只读）

取一次开发签名 QA 包，两个架构分别检查。没有登录、上传、请求商店验证或修改配置。表内“会被拒”用于现有包不应原样送审的明确阻断，未推断苹果人工审核结果。“需要账号才能验”含尚需正式归档验证或审核解释的项。证据在 `store/`，脚本在 `tools/{store,sumstore}.py`。

|项|结论|证据与发行前动作|
|---|---|---|
|1 签名、沙盒|没问题（开发签名）。原包直接送审会被拒|扫描 54,456 个文件和链接条目。按文件头识别 281 个 Mach-O，逐架构 288 次 codesign 严格验证，0 错误。主程序两片均有沙盒、用户选定文件读写、书签、音频录制和网络客户端。14 个辅助可执行文件均只有 sandbox、inherit。172 个模块和 100 个动态库切片无额外权限，无 get-task-allow。见 macho.json、summary.txt 和两个包的 verify.out。正式包须换分发签名、正式 ID、相应描述文件并复核嵌套代码。[发行签名](https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac/) · [Apple 沙盒辅助工具](https://developer.apple.com/documentation/Xcode/embedding-a-helper-tool-in-a-sandboxed-app)|
|2 架构|没问题（只支持 Apple 芯片的最低版本条件），当前混装需修|最低 macOS 26.2。274 个文件只有 arm64，主程序和 6 个库双架构，辅助可执行文件只有 arm64，无法承诺 Intel 上使用整套引擎。Apple 允许最低系统 13 及以上的通用 macOS App 移除 Intel。下一轮只为发行 Release 目标指定 ARCHS=arm64，逐库处理双架构依赖，归档前重签、再查 lipo、加载和商店验证。[Apple 发行说明](https://developer.apple.com/help/app-store-connect/release-notes/)|
|3 非公开接口|需要账号才能验|otool -L、nm -uj 按全部切片扫，未发现 PrivateFrameworks 依赖或足以判拒的导入。筛出的 CGSizeZero 是公开常量，另外两项是 SwiftObject 类及元类。无依据将 Python 扩展符号判成 Apple 私有 API。此检查不覆盖运行期动态查找和苹果验证器的匹配规则。见 suspects.json、errors.json。|
|4 下载与运行|需要账号才能验，先收窄下载|不能承诺只下数据。release-model-catalog.json 的 ACE 列出 apg_guidance.py、configuration_acestep_v15.py、modeling_acestep_v15_xl_base.py，ModelLibrary.swift 按清单下载。d_ace_offline_runtime.py:21–61,74,240–250 排除这些源码，使用随包核对的实现。建议区分下载清单和运行闭包，保留旧安装兼容。ChatToolsPanel:182–199 代码可见、可编辑、手动运行。ChatController:2755 限本会话，ChatPython.swift 与 tools/chat-python/runner.c:273–305 使用 WASI、Pulley、燃料和内存限制，只预开 runtime、inputs。准备审核演示，解释用户代码的目的与边界，不能以沙盒保证 2.5.2 通过。[审核指南](https://developer.apple.com/app-store/review/guidelines/)|
|5 安装目录|没问题（本轮读回）|实跑前后 `scan.json` 和 `after.json` 比对 54,456 项，变更 0，`__pycache__` 0。见 `after.log`。只能证明未发现留存变化。发行归档在签名后复查内容并在受限账户下复验。|
|6 隐私清单|需要账号才能验|主程序、ZIPFoundation、swift-crypto 共 3 份清单。主清单含 UserDefaults CA92.1、文件时间 C617.1/3B52.1、启动时间 35F9.1、磁盘容量 E174.1/85F4.1。关键词命中各 4、61、13、10 个文件，含底层库，不能直接当成必报调用。未见 activeInputModes 静态命中。需复核 UILanguageStore.swift:186–200 读取系统 AppleLanguages 及 WorkbenchWindowTitlebar 的系统双击偏好是否适用同一理由，逐 SDK 将实际用途对照归档隐私报告，补齐有依据的缺项。不能用类别齐全推断所有 SDK 均已合规。[Apple 所需理由 API](https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api)|
|7 信息与权限|会被拒（当前开发包缺商店类别）。加密申报需要账号才能验|Info.plist 中 1.0，最低 26.2，缺 LSApplicationCategoryType、NSHumanReadableCopyright、ITSAppUsesNonExemptEncryption。使用已定的图形与设计类别 public.app-category.graphics-design，版权等主体资料由用户提供。核对 Crypto、引擎、传输及实际用途后答加密问卷，不默认豁免。文件类型 com.lfrledh.d.project、dproject、Editor、LSHandlerRank=None，为试用包避免接管关联，正式版另验。中英都有麦克风、语音识别和项目名，外置卷 NSRemovableVolumesUsageDescription 仅有中文底稿，需补英文与中文资源并核查实际触发。[Apple 类别要求](https://developer.apple.com/library/archive/documentation/General/Conceptual/MOSXAppProgrammingGuide/BuildTimeConfiguration/BuildTimeConfiguration.html) · [类别取值](https://developer.apple.com/documentation/bundleresources/information-property-list/lsapplicationcategorytype) · [加密申报](https://developer.apple.com/documentation/security/complying-with-encryption-export-regulations)|
|8 首次使用|没问题（本地引导）。完整离线未测|QA 全新独立容器，普通启动可看到“先选一个本地模型，再写下第一句话”和“选择模型”，见 review/qa-first.png。启动后 lsof -nP -a -p PID -i 单次无连接，见 first.network。未断开整台 Mac 的网络，单次快照无法证明整个首次启动离线。待隔离断网环境重验。全新交付包未启动。|

## 8. 开发盘和归档

2026-12-25，以 10⁹ 字节为 1 GB。两盘各自按相同挂载点与对应 APFS 容器复测，核对 12 月 20 日的卷 UUID。下表为现场可用量，取自 `storage/space.jsonl`。包含同期系统写入，不把目录大小相加当作释放量。

|卷|前 GB|后 GB|可用量净变化 GB|
|---|---:|---:|---:|
|CodexProjects|308.51|429.53|121.01|
|舟|1892.40|1811.01|-81.39|

- 上轮遗留的 480 项全部完成，文件合计 9.12 GB。475 项复核既有归档，另 5 项图像或截图目录的系统隔离属性也有差异，在新位置保留原始属性后逐项重新比对，不改原件或原隔离标志，不覆盖旧副本。整轮复制也按原件保留目录时间和完整隔离属性，比较只忽略系统来源标记。整轮移走 85 个已结束目录（8.14 GB）。路径在舟的 `D-Archive/Media01-20261224`、`D-Archive/Close03-20261225` 下。
- 三组四目录共 72.53 GB，已归档到 `舟/D-Archive/Models/`。Wan2.2 TI2V 5B、Qwen2.5 72B Q4、Stable Audio 3 medium 和 small-music。最后一项仍有兼容目录记录，`ModelLibraryTypes.swift` 明确不提供。检查 59 份安装索引等记录、路径、书签和使用状态，包含对 first-test.D 模型索引的只读检查，未发现四目录被引用。每次移除原处前在另一卷回读 SHA-256、核权限和属性，再核来源状态、无占用和换链。终检 569 项原址链接、目标、清单均一致。使用时需要舟挂载。
- 9 套旧套件的 672 个文件共 501.98 GB，复用上轮逐文件 SHA-256 和未变的设备、文件号、时间、权限、大小与标志，本轮重算 86 份正本摘要。另有 J9 的 Qwen 0.5B、Wan 原始测试副本和准备副本，逐文件对正本，退役 1278 个重复文件（32.60 GB）。共享块使删除这些副本几乎不增加快盘可用量。保留套件记录、准备标记及恢复映射。
- 本轮中间版本 78f71726、a972669b 共 8 个 App 包体（含归档内副本）已退役，保留符号和记录，余下目录不是完整归档。退役 6 个专用 DerivedData。保留共享工作台缓存、依赖和有效资源。核过两套本轮包、两代回退包及 CurrentD 的 10 份主程序和路径，桌面入口仍指 Dec1-Final-66301163。其余九份有回退或保护记录，5ee5450c 见 11 月 27 日 protectedApps。
- 其余 178 个检查位置包含非独立轮次、最近轮次、当前输入、工作树和不确定项，详见本地保留表。保留有项目、安装或工作树依赖、底层权重不同、含转换数据或来源不确定的轮次。例子包括仍被索引使用的 Dev、LTX、Qwen，关联项目的 Klein，和大小相同但摘要不同的 Wan 测试输入。未触及用户原项目、其他卷、未命名文件夹和废纸篓。未扩大删除范围。

明细在本轮 `storage/` 的 `去向对照.csv`、`实际清理清单.csv`、`核对后保留.csv`、`manifests.jsonl`、`protected.json`、`refs.jsonl`、`other-proof.jsonl`、`verified-kit.jsonl`。有差异的初查见 `skip.jsonl`，最终以 `moved.jsonl` 和链接读回为准。恢复先按对照表在新位置核验，禁止向链接覆盖写入。

## 11. 设计方、等用户与后续

- 设计方裁定深色说明文字是否也改成实色。当前保留深色体系，若同样须达 4.5，建议先处理上述三处并复测。首帧已依规则选 B，四组画质可独立审阅。系统文件窗口下的玻璃细调留至 1.0 后。
- 等用户沿用既有旁白选中朗读和主观画面、听感验收。这轮没有新增需要当场处理的授权。完全离线首次打开需在独立断网环境补验，未改整机网络。正式签名、隐私、商店清单及审核答复按 §7 单列。
- 问题表见 [D-REL-01-issues.tsv](D-REL-01-issues.tsv)。U4 并入 R075，U1–U3、U5–U7 为 1.0 之后，U8 保留。没做依赖裁剪或许可决定。
