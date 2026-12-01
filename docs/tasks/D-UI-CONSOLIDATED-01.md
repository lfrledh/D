# D-UI-CONSOLIDATED-01

<a id="model-file-use-20261201"></a>
## 2026-12-01 模型文件二选一与既有工程收口（固定产品与分级验收）

从 `5303749e126e51a788562976ed3ea011d6eb3664` 接续。最终生产为 **66301163da6d2995f6c9ed6a70d21591d4aeef3f**，相对e1e仅修现有模型操作提示的随语言显示；资源仍为 **24c4066cc4b73a6986eaf46cab1380140a095ef0448bfdbba42dd112df85b564**。普通Release `D-Development/CurrentD/Dec1-Final-66301163/D.app` 与完整 `M01/Archive-66301163/D.xcarchive` 已构建并核对。M01=`D-Development/AgentTrials/D-UI-CONSOLIDATED-01/run-20261201-model-files-closeout`。`final-package-66301163.json` 及 `final-readonly-package-66301163.json` 分别记录开发签名/沙盒、七引擎、零权重、无XCTest/诊断残留，以及源码/资源、包与Archive可执行/Info、双架构dSYM对应；不是Store验收。首次构建入口因输出父目录未建立而安全停止，修正后完成，不列产品失败或当前阻塞。文档提交与真实生产身份分开。

2026-12-01补充协作决定：撤销唯一实施者/最多一位只读角色限制，可按明确文件范围并行调查、修改和测试，Lead协调共享状态并完成整合/最终验证。分工见 `M01/collaboration.json`；Mac、GPU、构建缓存与共享数据按冲突串行，不因分工重复复制模型/环境。历史回执不倒写，暂停的其他文案批次不恢复。

**已落实的修补。** 准确可读模型仍可原位使用；需要持久准备文件时，原文件选项禁用并进入同一个明确复制入口。复制许可与自动低内存许可分开，取消不提交生成。ACE全部源依赖与F32派生文件归同一受管理模型；复用、空间、来源/位置和删除权限分别按记录判断。下载后准备只接续明确同意的新任务，旧filesOnly/无同意任务不升级，迟到完成不能恢复主动移除的子项。音频播放、规则/标签、保存及原生转交保留错误code、arguments和cause参数，原始诊断与主失败/保存失败分离。

复核发现的模型库位置lease、重试空间、来源角色、队列提前恢复、删除后alias、原始/实际执行身份及资源漏接均已修正。e1e另修：转换器在完整Content发布后同步失败，保留准确stage/intent，冷开只重试后续步骤；复制/恢复表单task纳入可见状态及操作owner，避免首开空白和迟到回写。正式推理不再隐式创建ACE权重缓存，临时探针撤净。

**组件与准备器。** F2 UI32方法、模型库125方法通过，4个真实环境方法显式跳过；最终ACE18方法含完整Content后置失败/零新增冷开重试通过，模型展示33方法含复制/恢复表单两次开关、零文件副作用通过。首轮缺Wan tokenizer的两个夹具补齐准确测试输入后重跑通过，失败日志保留。Wan准备器18项实际CPU文件测试覆盖混合dtype、取消/失败仅清本次未完成文件，以及未知/替换/完整文件保留；包内继承签名Python直接终端启动曾在初始化前SIGTRAP，改用既有同依赖开发环境验证，未改签名/权限。见 `f2-components.log`、`ace-post-publish-recovery/tests.log`、`local-form-lifecycle/tests.log`、`error-regression-fixture-recheck.log`、`qwen-attribution/preparation-cleanup/python-development-result.json`。运行复制契约、错误映射和冷读回归按影响继承，不将组件计数称为全部普通入口或GPU已验。

**普通App与独立性。** 8dde经正常界面确认复制建立ACE安装D185BC02…，56个普通文件共38,174,169,002 B，含22个源依赖及34个F32分层/清单，无软/硬链接。只隔离本轮QA原目录后，准确F32、6秒/50步/CFG7/seed42生成、播放、保存、正常Quit及冷开同成果播放通过；原用户模型未动。最终复验前已按原目录inode及22文件记录恢复QA原目录，不能继续称它目前不可访问。证据 `native/{ace-copy-closure,ace-source-isolated,ace-provider-result,ace-cold-final,ace-cold-quit,ace-qa-source-restored}.json`，不冒充最终版本亲验。

e1e普通App的Wan原始包复制入口已显示禁用原位选项及原因，关闭重开正确；取消前后Installations/Staging集合不变。明确确认复用B427207D… child，显示14.764GB及零新增，没有新增安装。ACE从正常界面重新选用QA原件后，已获复制同意的D185BC02…正确复用，无新复制弹窗；新准确F32/6秒/50步/CFG7/seed42请求 `bb172313-6091-4601-baee-fd1536240538` 已完成，生成2,304,044 B、288,000帧WAV，SHA256 `c2814a0c…24697` 与既有同参数结果一致，普通预览播放到6秒末帧；库中没有新增安装。这证明既有明确复制许可及完整文件复用。另选无对应已同意child的准确原件后，即使全局allow仍先显示二选一：原位禁用，保留/新增约38.18GB、处理需求约38.25GB；取消后的320EBD70…为cancelled/executionStarted=false，无provider、无新增安装，输入与两份结果保留。BB172313执行记录分别保留原QA选择与D185实际副本及准确F32身份。e1e已保存四条运行（两完成/两取消）、正常退出PID26082且确认消失，恢复全局ask/简中；随后663已冷读同四条运行及同WAV摘要，详见最终普通复验。见 `native/{final-wan-cancel,final-ace-run-result,final-ace-provider-result,final-frozen-runs,final-e1e-native-result}.json`。

**仍未验组合。** 首次运行中出现复制门禁后，用户确认并在同次请求内新建独立副本、准备后继续生成的普通App正向全链仍未亲跑。8dde的正常管理器创建/断源运行、e1e的运行时取消及已有明确许可副本复用、组件中的正向确认分别有效，不能合并冒称首次runtime正向创建已验；下一步由实施者在准确且无已同意child的专属原件、足够目标空间下补这条普通入口。F2新下载→校验→已同意准备→可选子项的普通App全链未验。当前库只有旧filesOnly/Qwen下载及已有Wan原件/child，复用不能冒充新下载；已配置库不能无损切成空库。最小条件是正常独立账户/空模型库，以及准确Wan下载17.567GB、准备14.771GB预算；当前库另下H3/LTX2.5则增加144.024/70.937GB下载，后者还有准确来源访问条件。本轮不抹旧记录或重复取得大权重制造该组合。九项新反例、真实准备器与已有文件普通入口分别有效；条件具备后由实施者补正常组合。

**Qwen与音频。** N27三档官方参数自然结束/有正文及32个生产窗口沿用。本轮64-token准确Q4诊断保持32768上限、随后取消并等待释放；约64.9%阶段墙钟为权重物化/建图/安装、25.5%层前向、5.7%处理器和采样，温热区间只读盘1,392,640 B。主机复制/GPU/同步尚未完全分离，不能全归物理SSD；额外完成屏障下2.427 token/s不是生产收益。选定张量候选原字节/dtype相同，单层暖缓存A/B/A中位8.362/17.484/8.313ms，慢约2.1倍，已逐字撤回。下一缺口是保留全部dtype/身份/释放且无额外复制的可验证读取方式；现有API和本次候选不足以安全交付优化，不换名重试。详见 `qwen-attribution/qwen-final-attribution-and-candidate.json`。Stable Audio原Float32 WAV与同格式单位增益离线播放器529,200样本逐位相同，写入/混音段未新增截幅；峰8.392/7.936及约5%超±1样本来自原文件，未归一化或覆盖作品。硬件输出/听感未验，见 `qwen-attribution/sa3-{file-facts,offline-render}.json`。

**I012/I017仍未修复。** I012正常挂载的body/tools/clip范围已取证，但受支持控制通道未得到可确认的VoiceOver Find框、即时查询/焦点及原目标上方提交；没有向不明控件输入或Return。正常高度变化不能指定持续循环创建者。下一步由Lead补真实Find入口资格并对齐既有日志，或取得保留故障的源码缩减，不删阅读/选择/Lazy保护。I017的30秒录制可重开，但profile/runloop活动未覆盖真实拖动，末Blocked状态延续不等于连续采集，内容呈现表空；缺同PID/launch/窗口即时对应和输入/提交阳性事件，无依据交付优化。没有已查明配置修正理由，不重复冻结/缓存/等价录制。详细位置、失败、排除项和下一条件见[现有性能调查](../investigations/D-PERFORMANCE-ATTRIBUTION-01/regression-20261022/README.zh-CN.md)及 `M01/chat-resize/{final-open-conditions,i012-lead-tail-result}.json`；UserNotificationCenter拒读已遵守，之后D操作恢复，没有已确认仍待本人处理的权限提示。

663仅把10处现有提示赋值改为保存资源key、显示时按当前语言解析，保留4处清空，不新增中文、资源或模型动作。34项模型展示方法通过，其中新原位/副本两case验证原观察随语言失效、同记录不变及后续错误清旧提示；首轮把副本正常保留的来源记录误计为只有一条，已按既有来源＋副本契约修正夹具并保留失败日志，不是产品缺陷。证据 `preparation-notice-localization/tests-r2.log` 与 `qwen-attribution/preparation-notice-localization-readonly-review.json`。663普通App已验证原中文成功提示在切英文后立即显示英文；没有重复模型操作，见 `native/663-notice-en.txt`。

**最终663普通复验。** 冷开四条运行与旧快照相同，BB172313的WAV摘要仍为 `c2814a0c28e66426f78fa52c114d344f1079a403ae69f0f6f05369f8c7324697`，真实播放从13312推进到288000末帧。Wan复制表单中英均显示原位禁用、原因及零新增空间；复用同B427、英文取消后Installations/Staging及四条运行不变。全局ask经实际选中菜单确认，恢复简中，QA保存并关闭后正常退出PID31520且核消失，本次未改输入源/旁白。09–14图均来自663；见 `native/{663-cold-read,663-after-reuse-cancel,final-663-native-result}.json`。语言变化导致视图重建时一次AXError及关闭QA后一次截图-3811，经新界面树核实状态后完成，不作为产品失败或权限请求。663没有重新跑GPU，e1e生成/取消与8dde断源保持各自真实来源；首次runtime正向复制与新下载普通组合等未验仍按上段保留。

固定累计差分的非实施者复核见 `M01/qwen-attribution/final-e1e89ec4-cumulative-readonly-audit.json`：原ACE恢复发现已修，当前模型二选一/副本/取消删除/错误参数范围无剩余确定阻断；另读最终Info、可执行摘要及七个相关provider/manifest对应，没有代跑普通App或GPU。当前、有效回退、具名失败构造、原件及证据保护；旧PreparedACE只作历史回退/重建材料，不称完整独立副本。用户听感/手感接纳、正式发行及未批准文案单列，不启动B10。

<a id="ui-i18n-stage1-20261130"></a>
## 2026-11-30 统一语言包阶段1

接续main/施工分支69156f7，按用户批准D-UI-I18N-PRINCIPLES-01完成区域迁移和单调护栏。生产c07d00a710d04b8d466c0b0c17ccfac46420af7e，资源a1226881…b2b227；桌面普通包Nov30-I18n-c07d00a7，完整Archive与源码/签名/七引擎/零权重已核。六计数450/851/475/197/62/1→0，专用分支13不增加；正式en/zh各8067键。稳定code/参数、显式key、A8创建语言与B7四模态共用名称落地，冻结请求/用户名称/operationID保持。

同普通App中英各15张原图覆盖规定入口及5类安全真实错误；独立旧项目冷读保留内容，正常保存/Quit/桌面冷开完成。完整ja文件独立签名夹具自动发现/冷开通过，不随普通App发布，不是正式日语翻译。定向组件、原生与未验分级；唯一只读角色固定差分复核修正已纳入。任务详细回执、全部前后计数、截图索引、13处范围外个例规则和未验原因集中在[阶段1任务](D-UI-I18N-PRINCIPLES-01.md#final-acceptance-20261130)，不重复抄正文。

N30=`D-Development/AgentTrials/D-UI-CONSOLIDATED-01/run-20261130-ui-i18n-principles`；native-acceptance.json/evidence-gallery.html、final-package-c07d00a7.json、old-project-cold-final.json与最终Git读回为入口。e1de有效回退、4898最新I012失败对照及原有保护保持，无App删除。普通与夹具均正常退出，简中已恢复，输入源/VO/全局ask未改变。I012/I017仍开放，GPU和StoreKit不重跑；未启动后续阶段或21–40，交用户试用与独立审计。


<a id="ui-copy-01-20-20261127"></a>
## 2026-11-27 已批准UI文本第1–20组

接在b712完整交付之后实施，保留前轮Qwen、I012、I017和低内存证据，不重开其无效实验；21–40未批准。真实开工main/施工分支b712，索引/施工树干净，个人scheme在另一主树保持原摘要与未暂存状态。产品 **e1de72e705c1ebd46f0b5ede36a4fdda592a10be**；本批证据简称C27=`D-Development/AgentTrials/D-UI-CONSOLIDATED-01/run-20261127-ui-copy-01-20`。

| 批次 | 实际修改 |
|---|---|
| 1–7 | 聊天预设及真实设置导入预览、回答规则范围、附件类型、原回答错误及选择说明；正式双语和可见fallback同步。既有普通预设flush重试与编辑保护不变。 |
| 8–9 | 文字附件错误及按原请求重现错误摘要同步；历史原始中英错误保留精确匹配，显示使用当前语言。 |
| 10–13 | 数据输入说明及真实定义fallback、缺分词器说明、准备中状态、复制未完成标题；不改变准备/复制/原件行为。 |
| 14–18 | 项目元数据/共用标签/备份范围说明、目标变化、来源缺失；移除文件详情重复Text与无用key，不留空串。 |
| 19–20 | 45个指定帮助条目和7个缩放/素材条目的conditions_key及双语正文删除；缩放对象为画布、6类对象为当前工作区的素材。127条帮助仍保留65条真实条件及实时不可用原因。 |

**第9条具体分流：** `ChatController.reproduce`原组合guard拆为现有稳定原因：归档/删除→reasonArchived，找不到回答→missingAttempt，运行或待保存→chatBusy，缺原用户消息→missingMessage，必要seed缺失/不能解析→replayMissingParameters。继续先执行原加载/保存保护；实际提交沿用冻结node/messages/inputs/systemPrompt/outputFormat与种子，不使用当前默认。比较面板保留WorkflowIssue.code交给现有错误显示。无效/负seed在既有Store校验先被拒绝，缺消息的不一致存储也不绕过校验来制造普通App反例。

**源码与组件：** 精确31项值、52条帮助配置变更和无引用键清理见C27/approved-copy-and-help-changes.json；中英各5766键，重复键/键集/占位符/正式help引用通过，见resource-check.json。19项UI/错误/帮助方法和4项Workbench方法通过（缺seed/非数字/负值3情况）；原冻结format/memory重现回归沿用本轮实跑。首轮两个测试构造问题（等待异步提交位置、非法seed先被Store拒绝）已修正并复跑，记录保留，不当作产品失败或抹掉。非实施者只读固定16文件快照和最终两测试差分，无阻塞发现，见readonly-result.json。

**普通App与交付：** 同一e1de普通Release在1280×800检查中英预设新建/编辑、实际JSON导入预览、回答比较（附件类型/保留输入说明）、模型管理、素材详情/标签和帮助；英文标签说明另检查1080×612。真实键鼠创建FA8D预设，明确导入产生57AB新身份；取消中文导入预览不产生条目。选择已有回答后真实输入草稿仍在，随后清除本次QA输入。两预设保存、正常退出530、桌面冷开1239并重新打开专属QA后ID/内容相同；最终关闭QA并正常Quit，恢复简中，未改变输入源/VO/全局ask。未运行新推理。模型历史成果只作界面材料，不算本批生成。

帮助普通App抽查FLOW-SELECT/WORKSPACE-ZOOM-SPEED/WORKSPACE-RESOURCE-IMAGE双语，额外英文MENU-FILE-NEW/DECISION-ACCEPT，无已删条件标题；MODEL-CHANGE真实条件仍显示。中英AXHelp继续读出用途，原生hover事件及layer103独立提示窗留证；提示窗不在父窗口截图中，不伪称截图证明悬停动作。文件详情实际展开/滚动后只保留位置及原导出说明。缺附件、原回答错误、重现失败、缺分词器/准备进度/复制失败、目标/来源失效未在普通App强造，分别沿错误组件或源码/资源核对；不称这些异常全部亲测。首次启动就绪等待、AXSet未进入编辑绑定、被遮挡/屏外目标和未匹配名称均由输入守卫停止，改以就绪状态、当前AX命中和真实键入完成；无权限绕过或产品“修复”冒名。

**固定候选：** `/Volumes/CodexProjects/Codex/D-Development/CurrentD/Nov27-Copy-e1de72e7/D.app`，生产 **e1de72e705c1ebd46f0b5ede36a4fdda592a10be**；资源 **a1226881d0c6d19d8750f239cd484dd7bb8de447155409eb05acafa0f8b2b227**。C27/release-final/build-report.json、Archive-e1de72e7/D.xcarchive、final-package-e1de72e7.json：Release、strict-deep开发签名/沙盒、七引擎、零第三方权重、无XCTest/诊断注入，Archive可执行与两架构dSYM匹配。正式zh/en/help字节与源码一致，见packaged-text-resources.json。桌面入口已核，4898最近回退、745额外反例及已有具名保护保持，candidate-acceptance.json删除集合为空。

**实图/动作索引：** C27/native-acceptance.json、native/actions.jsonl、native/presets-cold.json、native/quit-first.json及quit-final.json。代表原始截图captures/03-import-preview-zh.png、05-preset-editor-en.png、09-comparison-inputs-en.png、21-metadata-scope-zh.png、22-tags-scope-zh.png、27-help-zoom-zh.png、33-presets-cold-zh.png；稀有错误及VoiceOver导航不由这些截图代替。31项值均为本批实际更新，既有正确用语/保存保护沿用，没有以新框架重复建设。完整文档SHA与远端读回以CurrentD/receipt.json及C27/final-delivery.json为准。I012/I017前轮开放事实不因本批通过而关闭；21–40仍未批准。本批不重跑GPU或StoreKit，不新增永久总表。


## 2026-11-27 官方思考参数、历史组合与低内存补验（固定交付）

起点 `1ed6a251d32717629317e269f1c44bee6c01341c`，唯一Lead串行写入/构建/GPU/原生操作，一位只读固定快照复核。N27=`AgentTrials/D-UI-CONSOLIDATED-01/run-20261127-qwen-chat-low-memory`。以下是本轮新证据；上节之前的清理、745及旧失败不倒写。

- `159a7e51`补Qwen可保存的topK/minP/presence/repetition请求与界面接线、重放及采样语义。显式presence只计本次已生成token，不包含prompt、不限最近20；旧缺字段保持原语义。显式topK先筛选后归一化再topP，保留边界并列及至少一个token。确定性反例、26项请求/运行时、26项工作台及36项后端定向检查通过；全5819语言键结构/占位符通过，不冒称全部UI已验。Vendor准确上游与补丁重放一致。两条批准的输出截断提示进入正式中英资源。
- `3b7ab9ac`将Wan新增已测512×512、≤17帧解码边界纳入策略v3；不泛化所有相近像素几何。固定latent五段17帧、FP32 VAE 24.118秒，MLX峰7,824,491,296B；8GiB解码准入估算与13GiB原常驻下限分开。11项准入/身份组件通过；完整普通App请求尚未据此宣称完成。
- 普通开发签名Release及Archive `CurrentD/Nov27-Validation-3b7ab9ac/D.app`，资源仍为a1226881，包内生产3b7、Release优化、七引擎、零随包权重及签名通过。桌面已接纳入口暂保持745；3b7是本轮验证候选，不以构建替代最终接纳。
- **普通App短输入已完成：** 新建QA项目，经可见模型选择选择保留Qwen3.5-9B Q4原文件；真实键入并提交官方参数、思考On、seed42。22实际输入token，automatic/默认12GiB经单次同意采用原Q4分层；输出2282token（思考2272、正文通道9、控制1），EOS248046自然结束，正文为“I have remembered the phrase blue lantern.”。保存→正常Quit→冷开由正常文件入口打开，同一会话/attempt/参数/内容逐值保持，没有重新推理。该样本不是所有默认请求均成功，也不能倒推旧四条无完整token记录的确切原因。
- 短档生产返回边界解码2.116token/s；预填充加首token返回3.762秒，不标成纯预填充。32,768输出预留使常驻估算14.096GB超过12GiB，分层估算7.686GB；加载方式本身影响速度，不能与旧低额度常驻请求直接作参数A/B。MLX峰1.420GB、5秒RSS采样最大1.875GB、系统压力正常分别报告。完整计时、一次诊断采样干扰和生产/消费差见N27/qwen/short-app。8k受控生产后端（非普通App）8142实际输入、8269输出（8057思考、211正文、1控制）以EOS248046结束；3961.889秒，预填充加首token53.564秒、解码2.116token/s，首正文约3861.76秒。MLX峰2.070GB、压力正常、runtime释放，原始/思考/正文增量与最终结果一致；16k实际16379输入/4735输出（4526思考、208正文、1控制）也以EOS248046自然结束，2315.516秒；详细对照见下表。
- I012在3b7真实2282-token回答、合成思考/工具/无正文及原QA/迁入音频返回先记录36次目标输入；动作复核排除了处于顶端的零位移，不将其称为等距深滚动。随后新进程冷开原QA及经Audio返回各组六步、合成长思考深部7637.5px往返和工具说明深部1465.5px八次400px往返均响应，正常Quit通过。该限定集合本轮未复现，仍不关闭历史组合复发。VO的屏外sample30已定位，但系统服务未进入启用状态，Find守卫未提交查询；不是普通搜索成功或权限不足的替代说法。详见N27/ordinary-i012；合成数据不算模型运行，最后一次未发出的Cmd-S不计保存通过。
- `6e7b4c59`补Stable Audio迁入创建页的既有Automatic/常驻/分层选择，传入同一请求并保存；旧缺字段保持automatic，显式选择不丢失。17项Workbench和16项UI/详情定向检查通过；只读复核通过。普通557正常入口选择原SA3 sm-music文件、显式SSD分层，固定6秒/8步/CFG6/seed42完成；44.1kHz双声道264600帧Float32 WAV与N25同参常驻/分层字节一致，正常Quit通过；最终4898普通包正常打开同QA，doc/job/asset/参数与WAV摘要保持，没有重新推理。通过资料库真实Preview→Play，位置0→2.9→6.0秒/末帧264599，补齐冷开播放。生成版本557与冷开播放4898分开；证据ordinary-sa3/cold4898.json、playback-cold4898.json。5秒采样与MLX指标分开；浮点峰8.39与原常驻相同，不称听感/无削波通过。
- `4898b024`修普通表单的旧缺字段显示：历史节点实际按fixed/resident/staged执行时不再显示新建默认automatic；Quick、聊天、节点及只读参数说明共用纯投影。显式值、未知字段、原节点/冻结请求均不改；SA3独立草稿nil=automatic保持。只读复核及2项UI投影、21项配方/目录/服务组件通过。首轮启动器漏传D_TEST_TEMP_DIR，既有服务夹具在注册前force-unwrap退出；补齐既定外盘隔离目录后r2通过，未改产品绕过。最终普通4898已完成Release及完整Archive，包内资源a122未改；最终三项普通生成/播放/冷开结果见后。
- I017的12秒Animation Hitches已能保存/重新导出并对齐真实输入，最终内容呈现/FPS表仍为空。3a只改当前详情缺失观察，A均值46.263/p95 52.422ms，B46.810/51.161ms，未建立稳定收益；B还含未选中示例与额外可见MRT2条目，非严格同条件反证。`557c52ec`已完整撤回，未作为优化交付；专属QA原快照恢复并留前后证据。详见现有性能调查新增段。

- 最终4898普通LTX2.3 Q8/Gemma3 Q4：经正常选择保留ED2副本，固定512×320/25帧24fps/30步/CFG3/seed42/STG0请求C24302C6完成；automatic/默认12GiB→allowOnce→streaming v2，冻结输入为空绑定、准确模型和文件seal保持。25帧H264+AAC48k双声道MP4207,514B（e7098e85…）全解码通过；正常播放到25/24秒。正常Quit83091→新进程84887正常File Open同QA，run/asset/文件摘要完全相同，时间线0→1.0416667秒，没有重新推理。引擎报告967.4秒；192次低频RSS样本最大4,183,457,792B，压力码含1/2，不称全程无压力、完整App峰或MLX峰。本次一秒采样仅确认MLX/Metal正在计算，非性能归因。详见N27/ordinary-ltx-q8/{summary,terminal-run,provider-result,full-decode,cold-result}.json；普通结果质量交用户评估，不以旧两步噪声样本代替。

**I012最终4898新合格复发（保持开放）：** 原Nov6 VO Anchor的sample30在代码第30行、bounds y176–193位于可见区上边229的上方。先前启用状态未建立的原因进一步核为系统VoiceOver欢迎页；正常“使用旁白”后，唯一focused Find框逐字真实读回sample30，最后查询/焦点核对至Return为25.3微秒。随后三次targetCount0、state/fields空、PID86445约99.1%CPU，正常Quit回执sameInstanceTerminated=false（helper exit0不作退出成功）。一秒同段样本与截图保留；已保存专属QA JSON摘要未变，按持续授权只恢复该准确实例。通过系统设置实际开关将VO恢复off、原SCIM输入源恢复。已对实际可达CodeBlockView的macOS静态文本宿主做单因素原生AttributedString对照，结果及撤回见下；其链没有显式textSelection，不能误称已证明选择修饰符根因。N27/ordinary-i012/final4898-vo-result.json与qualified日志为新当前证据，前述负组不关闭此复发。

- **I012代码块宿主单因素无效**：b18普通Release仅改代码块为原生富文本，其sample30仍为45行、目标bounds [426,176,121.16015625,17]、代码bounds [426,-317,264,765]，与4898一致。真实Find逐字读回、最后焦点核对至Return约27微秒；仍AX空、99.3%CPU、正常Quit失败。已核保存QA摘要后定向恢复、关闭VO并恢复输入源。48e4bcbd完整撤回b18五文件，`git diff 4898b024 48e4bcbd`为空；不交付无效宿主替换。其UTF-16选区审阅风险随试验撤回，未形成正式缺陷。证据N27/ordinary-i012/b18-{result,recovery}.json及qualified-hang.sample.txt。构建/两组件通过不升级为I012修复。


**I012来源补证与停点：** 自身沙盒日志及单一QA内层clip观察已取得合格记录；即时Find后155.62ms，SwiftUI更新链使clip上移195pt，随后offset不变但报告范围增820pt。仍未定位持续失效属性/创建者，没有安全产品补丁依据。两诊断及无效b18均撤净；原QA/准确操作/同步栈保留，下一最小工程是保持故障的源码缩减或具体属性来源追踪，不重复旧H/J/L/M或聚合采样。通道资格、系统重定向拒绝、数值与解释边界详见[现有性能调查](../investigations/D-PERFORMANCE-ATTRIBUTION-01/regression-20261022/README.zh-CN.md#2026-11-27测量资格与有限反证固定交付记录)及N27/i012-inner-clip-source/result.json；不把此工程问题转用户排错。

**Qwen三档一次受控对照（同一准确9B Q4、官方一般思考参数、seed42、最大输出32768）：** 短档为普通3b7 App；8k/16k为相同生产后端Release的受控真实GPU，不冒称普通UI。后继4898仅UI兼容显示，后端未变。三档均分层/默认12GiB，同种路线，无EOS屏蔽/最小输出/截输入；新配置不写回旧冻结请求。 保存/重现接线属于源码与组件核验，普通短档实测保存冷开；未额外将最终4898的重新生成或重现再跑一次，不能称该组合GPU亲跑。

| 指标 | 短输入 | 约8k输入 | 约16k输入 |
|---|---:|---:|---:|
| 模板后实际输入token | 22 | 8142 | 16379 |
| 加载设置／输入准备（秒） | 0.783／0.010 | 0.708／0.094 | 0.712／0.175 |
| 预填充＋首个已完成ID返回（秒） | 3.762 | 53.564 | 109.507 |
| 上述组合边界输入token/秒（非纯预填充） | 5.85 | 152.01 | 149.57 |
| 提交→首生成ID（秒） | 33.741 | 54.439 | 110.470 |
| 提交→首正文生产／消费（秒） | 1108.254／1108.258 | 3861.759／3861.767 | 2217.469／2217.475 |
| 输出token：思考／正文通道／控制 | 2272／9／1 | 8057／211／1 | 4526／208／1 |
| 首末生成ID区间（秒） | 1077.973 | 3906.918 | 2204.522 |
| 解码token/秒（N−1个间隔） | 2.1160 | 2.1162 | 2.1474 |
| 准入常驻／分层估算（GB，预留32768输出） | 14.096／7.686 | 21.910／8.592 | 32.329／9.800 |
| 实际选择／预算 | 分层／12GiB | 分层／12GiB | 分层／12GiB |
| MLX峰／5秒RSS样本最大（GB，各自独立） | 1.420／1.875 | 2.070／1.391 | 2.529／1.416 |
| 终止／系统压力采样 | EOS248046／normal | EOS248046／normal | EOS248046／normal |

短档首token包括29.177秒单次许可等待，后端起点到首token为4.561秒，不能与两档无人工停留的值直接相比。边界复用nextThrowing返回的已完成ID，底层有一步前瞻；不声称完全隔离纯预填充或GPU每步耗时。加载是loader/setup，不包含之后所有按层读取。三档的逐512-token窗口分别5/17/10个，按511个间隔（尾窗按实际N−1）计算，完整值在N27/qwen/window-speeds.csv和comparison-final.json；输入＋生成的窗口末上下文一并保存，未到的区间不外推。EOS不计已yield生成数，控制token与正文分开。

三档窗口未显示持续降速；一次不同材料/输出长度不是统计显著性结论。8k文字解析35.774秒占总时长不足1%，生产/消费收尾差约0.015秒；16k约13.044秒/0.010秒，不能将消费积压作为当前慢速根因。未单独测GPU计算、逐层I/O与采样成本，不能据2.1token/s把差异全归因上下文或磁盘。RSS是低频下界、MLX是allocator口径，不相加；runtime released仅任务/预算释放，非断言所有MLX active=0。

**旧无正文结论：** 旧256/1024记录可证的是额度耗尽前未出现结束思考，不能证明丢正文或无限循环；4096旧记录缺完整token轨迹，不能唯一恢复。本轮补齐的完整官方参数得到正文并自然结束，但额度、采样及路线上有差异，不指定单一旧因。默认未全局改成32768；普通短请求等正文约18分钟，是否为9B新请求采用更高额度仍需用户决定，不承诺任意题目完成。

Wan512最终4898普通完整请求8096C516已完成：原混合BF16/FP32控制张量、FP32 VAE，512²/17帧16fps/50步/CFG6/shift8/seed42，automatic/12GiB/allowOnce→streaming-v3。provider 1149.084秒，MLX峰7,811,908,394B；provider峰RSS2,185,232,384B、5秒采样最大559,415,296B分列，224次压力码均1，不据此称无swap或整个App峰。17帧H264 MP4 682,738B、SHA c856869c…全解码通过。正常播放/保存/Quit84887→冷开86445同run/asset/摘要并播放0→1.0625秒，无新推理。证据N27/ordinary-wan512/summary.json；后来同86445在另一原历史QA的VO Find卡死，不倒写Wan冷开播放已验，也不将该进程最后强制恢复算正常Quit。

**固定交付：** 普通产品仍为 **4898b0246901b83ff6adebb3ced7e00ea19b016d**；48e4撤回后产品树与4898逐字一致，后续仅六份现有记录。候选 `CurrentD/Nov27-Final-4898b024/D.app`、完整 `N27/Archive-4898b024/D.xcarchive`，资源 **a1226881d0c6d19d8750f239cd484dd7bb8de447155409eb05acafa0f8b2b227**。strict-deep、Release -O/WMO、七引擎、零第三方权重、无测试/诊断残留、Archive可执行/Info及双架构dSYM匹配复核通过。正常入口已接纳；桌面别名冷开准确4898/PID95307，正常关闭窗口/退出成功。简中、SCIM输入源、VO关闭、全局ask已读回，本轮QA没有遗留运行实例，用户自动工作区内容未改。

按既有本轮自有生成物规则，仅退役4个中间普通App、4个中间Archive中的重复App包体和2个已被最后诊断替代的宿主，共10个准确对象；四Archive剩余只称历史符号/元数据，不称完整归档。当前4898、745回退、额外受保护f928和具名对照/原始证据/模型均保留。相同外盘APFS容器净增 **11,721,011,200B**，批后可用 **546,633,650,176B**；不是目录计费相加。准确集合/逐项占用核验/容量见N27/intermediate-retirement-{plan,result}.json。首个执行器因系统Python缺file_digest在删除前失败，流式摘要修正后执行，不隐去失败；不扩大清理。

只读复核覆盖实际产品差分、参数/计时、三项模型证据、I012反例和无效试验撤回；只读角色没有操作Mac或GPU。源码交付及main沿同线快进、精确最终读回存CurrentD/receipt.json，不将文档提交伪作生产身份。不操作Store/真实付款/发行标签/部署/可见性。Qwen默认额度/思考策略未全局改变，I012代码待修、I017测量/归因不足及用户作品质量/手感接纳分别开放；不等待这些局部条件阻止本轮已完成模型和候选交付。

## 2026-11-27 用途驱动清理执行

用户批准重新按“当前是否使用、近期是否复用、是否独有且可恢复”执行，替代前次仅盘点的停点。起点及开工远端main/施工分支为 `5be03e740f76b64830b46c5c5c6c1ebc9b0d0b0f`。本次只清理与记录，不改产品或重新构建；正常App生产仍为74599686、资源a1226881，与下节交付相同。

- 执行775个准确对象：内盘12旧App＋4缓存；外盘273旧App、314缓存叶、167干净且HEAD已接纳工作树、3重复引擎、2重复LTX安装。App仅删包体；旧Archive残余是历史符号/元数据，不再称完整Archive。工作树通过Git remove退出，分支/refs全部不变；没有clean、force、reset或删除未知修改。
- 两旧LTX安装56文件逐一比对保留副本：权重/配置/tokenizer字节相同，两个marker只序列化格式不同、语义相同。通过准确745普通App模型管理删除BFD7 BF16和C47 Q8，保留B0AD BF16与ED2 Q8；持久记录为filesDeleted，其他模型记录与下载记录逐值未变。仅旧`LTX23-Copy-Run.dproject`的13份JSON仍指旧身份；项目和输出不改，重跑时从正常界面显式选保留的准确副本。正常Quit核PID42612同启动身份消失。
- 整段外盘净增561,707,491,328B、最终577,658,408,960B；内盘净增35,037,601,792B、最终35,843,149,824B。分批与整段变化分别记录，不把共享块/目录计费当实际收益。三处引擎虽完整重复，仅释放8,781,824B。
- 保留当前/回退、5ee复发、5607及16日具名对照、U/V/X、当前完整Archive、准确七引擎输入/来源、近期普通及测试缓存、SourcePackages、原模型与用户项目/成果。两份未映射的ktrace、82个有本地/ignored/未接纳内容的工作树暂保留，不能凭临时路径/年龄删除。非D数据未动。
- 当前App可执行摘要与回执一致、strict-deep签名通过，Archive可执行一致，桌面别名仍为745。清理用普通App正常启动/删除/退出，不等于新增模型或性能验收。I012/I017开放，原I017内盘清理请求已获答复并完成；后续采集仍须现场预算和有效证据。

准确集合、各批前后容量与原始回执摘要见[既有SSD调查](../investigations/20261113-SSD-CLEANUP/deep-audit-20261117.md#10-11月27日按用途重新审视后的授权清理)及其`retirement-result-20261127.json`。原始材料在 `AgentTrials/D-UI-CONSOLIDATED-01/run-20261127-authorized-retirement`，含私有书签的index备份及原生日志不入Git。11月17日原批准集合/结果保持原字节。

## 2026-11-26 聊天、解码与入口质量续办

**本轮固定候选（2026-11-27跨夜完成）：** 生产 **74599686128617952997573681098552fb0026bd**，正常App `CurrentD/Nov26-Final-74599686/D.app`，资源 **a1226881d0c6d19d8750f239cd484dd7bb8de447155409eb05acafa0f8b2b227**。Release -O/WMO、Apple Development 3V4T79WLQS、七引擎、零随包第三方权重、无XCTest/诊断注入、strict-deep及Archive可执行文件/两架构dSYM对应通过；N26/release-final-74599686-r2/build-report.json、final-package-74599686.json。桌面别名已读回该包；f928为有效回退，5ee反例与具名旧对照保留。最后文档提交与包内生产标记分开，完整远端读回见CurrentD/receipt.json。

**六项最终分级：** 聊天历史为**部分完成**（两处原生可选宿主修补，最终原QA动作通过，但组合曾复发，不能关闭）；Qwen为**部分完成**（取消/错误部分内容保存已修，默认模式仍无正文）；Wan固定同精度代表为**完成**；新任务低内存入口统一为**实现完成、代表验收**；旧工作台退役/必要能力迁入为**实现完成、代表验收**；resize为**未完成**，三项无收益实验全部撤回。代码、组件、普通App、真实GPU及用户最终接纳不混写。

**I012最终反例与修补边界：** 5ee在迁入音频面板后进入原Nov6 QA，wide/尝试滚动序列后再次AX为空、主线程beginTransaction/flushTransactions持续，正常Quit失败；只恢复已核实、已保存的专属PID31489，保存内容未变（revision15→17单列）。该次工具stdout未在断言前落盘，不能断言首次scroll是准确触发点。冷开5ee直接同QA及再次经面板返回，两组即时目标/送达六步均未挂。只读复核发现V/Y/Z保持禁用的第二处literal SwiftUI选择在AA产品组合中重新出现；745仅把ChatMarkdownView解析前/流式literal接同一个原生可选控件，保留原文字、解析/cache/task、Lazy、阅读与焦点。10项组件通过，含实际streaming宿主、UTF8、Unicode选区及宽度；不声称生成追加期间已有选区不变。
最终普通745在1280×800、英文、VO关闭：冷开直接及经迁入Audio返回两组各六步400px真实滚动通过；160条合成历史另六步通过，匹配AX内容元素5–8，RSS约2.89百万KiB序列内变化约5MiB，非无限历史/完整峰值保证；sample30真实输入读回并打开搜索结果，非VO精确目标跳转。正常Quit PID36187/36708/36767均确认同启动身份消失。源码局部有独立合理性，但A触发时序不稳定，不能把B负结果说成严格因果闭合；I012仍开放。下一最小工程动作是在保持故障的D组合中固定冷挂载/解析过渡资格并记录首次失效者，再做单因素回加；当前不能安全删除阅读/焦点、换非懒列表或重复聚合栈猜补。N26/ordinary-i012/final-5ee-recurrence.json、cold-direct-5ee.jsonl、panel-return-5ee.jsonl、final745-summary.json及各原始动作。

**最终正常App和截图：** 745读回迁入音频、保存的两条片段及备注；5ee已完成普通英文未提交音频门禁、文稿/摘录/问题/片段冷读、图像设置带到Quick且无自动生成、真实打开失败返场和取消无旧错误。最终745保存Wan视频播放0→1.0625秒，桌面冷开后由正常文件打开明确进入Quick再播放同一7A4C结果；第一次冷读资格因打开项目进入节点模式而缺Video按钮，未开始推理，补明确模式切换后通过。N26-32/33/34均为745、EN1280×800真实完整窗口，分别为合成音频迁入、合成长历史搜索、真实Wan保存结果播放，已在会话展示。README未变18图保留原来源，没有冒称本轮重拍。
原生摘要N26/native/acceptance-index.json，ordinary-migrated/final745-audio.txt、ordinary-wan/final745-{playback,cold-play}、native/final-restored-state.json。最后已保存关闭QA并正常退出，D进程0、VO关闭、原日文输入源、简中与ask保持。桌面冷开起点是正常自动工作区，不是遗留诊断窗口；不称无开发环境首装。

**Qwen当前决定边界：** 默认1024-token新诊断53.669秒、MLX峰6,083,282,208B，过滤前token无EOS/结束思考，普通默认256两次也只有思考；不能用显式off成功替代。建议当前不擅改默认额度/思考；需要正文时用户可显式采用现有关闭思考选项，按新请求记录。若产品要改变默认策略须用户决定；现有证据不支持“加某个额度必完成”，也没有同参耗时/质量对照可保证代价。原始内容及停止原因已保留，原生强制执行错误未冒险制造，组件错误和真实取消分开。

**最终复核与空间：** 非实施者只读固定dc572→745的68文件（1818增/1847删），核先前51文件、协议r2、迁入r3和音频/正文叶补量均与已审摘要一致，未发现新增阻断；未亲跑Mac/GPU。普通745首次因17.318GB可用小于17.676GB峰值预算在大写入前停止，保留门禁。已替代本轮b8普通/Archive重复App包体净释放2,845,204,480B，cf包体17,534,976B；无当前用途的arm64普通构建Intermediates.noindex净释放2,737,909,760B，保留Products/符号/输入并复用独立通用Archive缓存，随后构建通过。b8残余仅历史元数据/符号，不再称完整Archive。具体执行清单/摘要在ordinary-i012/own-*-retirement-{scope,result}.json；没有删除模型、用户项目、当前/回退或具名反例。最终接纳按工具已有规则退役旧已登记5a，f928升为回退，final-retention-acceptance.json可核。

**迁入后现场纠偏：** b8c20c91修全文音频命名片段未带已选范围；新文稿名、模型/保存状态、Quick入口和fork提示漏语言；打开失败只在真实尝试后向原宿主报告，取消和过期导航不串错误。普通b8用可见原生控件添加两条全范围合成片段、保存、关闭/重开；系统导出45246采样/22050Hz/2.051973秒PCM与原合成音频逐样本一致。最后b8发现音频未提交输入阻止切换时英文摘要仍中文；5ee以稳定原因码接已有错误呈现/正式语言资源，原门禁和诊断保留。9项定向组件通过；首轮恢复测试选了无text后端fixture的Text，未进入门禁，改选明确可用Audio后通过，生产门禁未放宽。5811双语键无重复、键集合及占位符一致。证据ordinary-migrated、tests/migrated-fixes-r{1,2,3}.log、tests/audio-guard-summary.json；合成材料不算真实模型。新生产的普通摘要与迁入重开仍待下方最终动作回执。

**I017第三项反证已完成：** 同四节点、英文1080×612、Quick已访问、左模型栏可见/右栏隐藏，241事件约4.15秒，单独去模型栏嵌套RetainedHost的A1/B/A2没有稳定收益。outer-layout P95为11.418→11.679/11.729→11.725/11.642ms；几何宽差P95为14→16/16→16/16pt；B/A2完整窗口边界录制均P95保持75ms。A1右边缘裁切的视频不作呈现比较；重叠layout和录制边界不是FPS/整内容最终呈现。实验和探针已撤净，普通包保持既有有效实现。尚缺可见SwiftUI约束/偏好首个失效创建者与commit关联，不能安全猜删宿主或焦点。下一最小工程动作是足够内盘工具暂存条件下取得有效同输入commit/invalidation记录，再修已定位的单因素；未批准的四个内盘旧缓存清理不执行。证据i017-model-host-boundary/{analysis,decision}.json及现有性能报告。

**自有临时产物收口：** 在已记G—T十四App净释放4,259,336,192B之后，六个已替代诊断App净释放1,026,441,216B；准确生成构建根N20/diagnostic-resize-cache与本轮无效ktrace在保留配方、补丁、日志、摘要后退役，净释放8,959,381,504B。都是同外盘实测，不是逻辑目录大小。当前/回退/具名反例、模型和用户项目未删；机器清单仅在受控N26对应retirement JSON，不上传私人全盘目录。5ee第一次构建仅因Archive新父目录缺失在预检停止，补准确父目录后r2继续，未降低容量门禁。

普通cf93489a的Wan完整代表已成功（run 7A4C788E）：832×480、17帧、50步、CFG6、shift8、seed42、16fps，automatic→12GiB、allowOnce；原BF16混合T5/DiT与FP32 VAE，115条阶段摘要，MLX峰11,683,316,522B、进程ru_maxrss 2,976,071,680B，provider 1963.788s，释放active26/cache0、子进程结束。17帧MP4全解码/普通播放、正常Quit→同版冷开播放通过；原始帧摘要与先前后端相同。N26/ordinary-wan/full-success-cf.json、normal-quit-cf.json、cold-reopen-cf.json及N26-17/18实图。不是完整常驻路线或商店发行证明。


实际起点/远端main与施工线dc572e4b484881eecee4d603ef4b054705c9fb35；普通候选f928与资源36fa9cc5…a0c6继承，未回退。索引和施工树开工干净；旧根个人scheme摘要ca3635d8…206c保持。无D或GPU运行进程；外盘约29GiB、内盘约1.3GiB，后续大写入按实际峰值预检。N26=`AgentTrials/D-UI-CONSOLIDATED-01/run-20261126-chat-wan-closeout`。唯一Lead写入和操作，非实施者只读dc572固定快照。六项均为本轮授权续办，不以历史停点或单阶段通过结束。

### 旧入口能力去向（按现有消费者核对，实施结果另记）

| 现有能力/所有者 | 当前入口与迁入方向 | 保护与验收 |
|---|---|---|
| textDraft、TextWorkbenchView | 当前项目的文稿入口，复用原编辑器/选区改写/比较与采用 | 原文、Undo、未保存门禁、document/navigation身份及冷读 |
| textSources、TextSourcesView | 同文稿的资料问答页；原导入/摘录/引文/采用拒绝 | 部分回答、未保存已完成记录、Undo、原来源不迁移 |
| audioDraft、AudioWorkbenchView/PitchAnalysisView | 当前项目资料的音频编辑入口 | 原波形/录音/片段备注/范围导出/音高结果；运行原图保护 |
| 图像候选、ArtworkComparison/配方PNG | 当前项目资料的候选与查看操作；生成回Quick或节点 | 候选/采用分别、配方参数复用、原结果不重写 |
| Quick自动工作区打开失败 | 启动恢复页面打开既有具名项目 | 保留原件，不能落入完整旧工作台 |
| 重复图像/视频生成表单及openLegacy | 验证上述能力接续后移除表单、外壳和遗留跳转 | 不删除支持型号/共用服务；可达新请求遵循automatic，冻结旧参数不改 |

开工采用F保留故障构造，后续逐项缩减与回加已经推进到下列结果；原初假说不作为最终原因。Qwen正常完成与取消/异常分别取证；Wan固定832×480/17帧/50步，旧小尺寸后端成功不外推。I017仍需来源与呈现证据，不重复可见页冻结与无收益缓存。各项是否修复、普通App是否通过，以本节实际结果分级为准。


### 11月26日已形成的增量证据（尚未接纳最终候选）

- **Wan同精度后端**：原FP32 VAE改为同布局/因果padding的MLX原生conv3d，并在残差、上采样、head及时间cache边界物化后释放中间引用；保留注意力范围和分时解码。固定latent的832×480、17帧对照最大绝对差3.3557415e-5，原约定atol/rtol3e-4未放宽；基线MLX峰17,548,460,932B→修后11,702,485,784B。完整新代表d8c22fb7…以832×480/17帧/16fps/50步/CFG6/shift8/seed42、12GiB分层成功1491.678秒，原BF16/T5/DiT混合dtype及FP32 VAE保持。17帧RGB共20,367,360B，摘要f0ccc91f…c70e；全请求MLX峰11,683,316,522B，maxRSS2,927,902,720B、time峰footprint11,708,187,824B分别记录，不称整App峰值。估算v2只校准实测832×480且≤17帧范围，其他条件保守及溢出检查保持。正常App、MP4、取消/保存冷开仍待本轮补验。N26/wan/full-request-r1/summary.json、production-832-r1及固定latent对照。
- **Wan普通取得流程补证**：4a5普通App先拒绝旧Models/Wan2.1-T2V-1.3B-MLX-BF16-v1（缺独立tokenizer），未伪造登记。随后正常文件选择完整原始Wan目录→“复制到模型库”→App转换/校验/添加，创建B427207D…准确副本，1,261张量＋4分词文件＋清单共1,266文件/14,764,498,978B；转换150.381秒、该子进程峰RSS9,931,669,504B。原件保持，1261张量清单的shape/dtype/size/sha与既有后端输入相同。外盘实际预检30.18GB，转换后15.41GB，后续构建仍需再预检。首次AXSet只改控件值而未提交320×192草稿，已在确认阶段停止、没有推理；改用准确焦点键盘输入并读回冻结832×480/17/50/CFG6/shift8/seed42，E51A4900…以automatic/default12GiB、11.66GiB分层估算、allowOnce不记住开始完整请求。该请求完成50步及17原始帧、真实MLX峰11,683,316,522B/RSS峰3,228,319,744B、释放active26/cache0；原帧摘要与后端固定请求相同，却被Swift旧阶段记录上限119拒绝（实际分层加载产生3216条），未形成MP4。已保留失败、原帧并正常保存Quit；定向修正分层记录上限，同时有界合并连续加载记录避免1000步合法请求触发2MiB结果门禁，身份/精度/帧/释放及字节门禁不放松。真实记录CPU重放3216→115条、802028→22828B，峰值及所有非加载阶段不变；正常App修后复验仍待完成。N26/ordinary-wan/protocol-failure.json、tests/wan-stage-replay.json。
- **Qwen新受控实测**：准确Qwen3.5-9B Q4 revision8b2b98c0…、历史1024-token输入/seed新建副本，模板22 tokens以`<think>`起始；实际EOS为248044/248046。过滤前1024生成token中无EOS、无结束思考token，length结束，4,301B原文=思考、正文0，增量与终态一致。此新请求证明未在D过滤/解析中隐藏正文；旧四条缺token ID，不倒推相同序列。取消新请求保留已接收24段/88B思考并完成释放。产品补原文/思考/安全正文原子增量、总事件预算、取消/错误部分结果；完整终态优先，不把思考交给文稿采用或工具执行。未改默认思考/上限，未称默认完整作答通过。N26/qwen-partial/real-r1；临时token探针已撤回。
- **旧入口迁入**：新增当前项目文稿/资料/音频/候选面板，沿用ProjectSession、编辑器、保存门禁和准确文档归属；删除重复图像/视频生成表单、旧Workbench壳与openLegacy路径。源草稿带设置到Quick返回准确新draftID，保存失败保留同项只重试保存；旧原件/冻结记录不改。补随机seed完整UInt64与冻结重试/缓存身份、参考图增删后实际profile、复杂音频转节点时仅解除Quick专属限制、明确flush取消未开始的旧防抖写入。83项/7套CPU组件通过（legacy-r6，3.314秒），含旧项目冷读和可控写失败；另22项/5套原生宿主组件通过（migrated-ui-host-r1）；不升级为普通App验证。最终非实施者只读combined-v3固定51文件未发现新阻断，未操作Mac/GPU。
- **I012局部修补已在普通4a5acad5验证**：G—U逐项缩减均仍挂；V仅关闭三个可达SwiftUI文本选择后通过，回加U复现、再V通过。W仅关闭普通消息选择仍挂；X在V中只恢复普通消息选择即复现；Y替换为保留原生选择的NSTextView后通过，Z恢复段落宿主仍通过，AA恢复完整产品Lazy/工具/菜单/阅读/玻璃/Retained后通过。产品仅替换`attempt == nil`纯文本（用户及导入assistant）的选择宿主，没有一次创建全历史或删除阅读保护。普通Release 4a5acad5在原Nov6 VO Anchor反例完成同六步400px滚动、正常Quit，原chat字节不变；普通文字真实拖选/复制19字符、搜索sample30结果、拼音组字/Undo/Redo通过。正常UI导入160条合成历史后六步滚动，AX可见消息6–7条、所测RSS约2.90GB且序列内稳定，导入assistant的1084字符原文复制相同；不外推无限历史内存。两次正常退出与项目冷开已验。VO Find本次实际输入sample30→即时读回后0.000172秒Return，应用未挂，但没有取得准确屏外目标跳转证明，单列未验；旁白已关闭、原日文输入源恢复。9项聊天呈现组件涵盖Unicode选区、宽度、末尾换行及样式更新。源码db2548a4；N26/ordinary-i012、diagnostic-{U,V,W,X,Y,Z,AA}-*与tests/chat-native-r1.log。仅退役无持续用途G—T十四个自有诊断App本体，原证据保留，同外盘净释放4,259,336,192B。
- **普通Qwen默认与停止/冷开**：4a5acad5通过正常UI在新建专属项目选择准确9B/Q4文件；默认256-token首轮CD08B1F4为length、976B思考/正文0，未弹低内存确认（普通估算12,504,421,920B低于12GiB）。承接问题先因前答只有未完成思考被上下文守门拒绝，输入保留且未新增请求；明确从菜单排除该答后，冻结消息保留两条用户上下文，第二次A9134404仍length、984B思考/正文0。不是两轮完整回答通过。重新生成后正常Stop B3381407保留207B已接收思考，等待结束后可再次发送；保存、正常Quit、冷开同项目恢复两候选/准确模型与停止原因，没有再推理。未隐改思考、上限或旧记录。原生错误中断未强造，组件错误分支与真实取消分别记录。N26/ordinary-qwen/summary.json、context-continuation.json、normal-quit.json。
- **I017仍未修复**：同四节点、EN1080×612、Quick已访问、左模型栏可见/右栏隐藏，取得完整241事件对应三宿主日志。跳过同size setter的A/B/A、移除WorkbenchInputGeometry显式整树layout的C/A均无稳定收益，全部撤回。六秒Time Profiler已导出，确定具体宿主/资料库/节点及画布工具调用来源，但采样/计数不代表呈现收益。Animation Hitches六秒录制后保存明确ENOSPC，未得到有效呈现表；准确本轮1,225,169,624B工具临时文件已校验移到外盘，未删其他内容。进程TMPDIR不能改变Foundation实际临时根，第二次在预检停下、未重试同失败条件。内盘四个旧Xcode缓存目录约1.17GiB已提出具名清理许可，尚未执行；只阻此录制，不阻其他工程。N26/i017-{time-profiler,no-forced-content-layout,animation-hitches}及inner-cache-proposal.json。原trace含私有环境，仅本地保存。
- **组合源码**：f2b54a6、db2548a4、4a5acad591c721b6f7aa64ddaab489f82b42f354为本轮产品提交；新普通Release已构建并签名核验，路径CurrentD/Nov26-Review-4a5acad5/D.app、资源15a4ca845dc49235053a1a73ea82427dfc520c96f1b63949428b7d11a8ab2774；正在普通App补验，尚未推送或接纳桌面。六个未变引擎复用，Wan源文件/来源摘要进入N26/resources；构建首次因output父目录缺失在大写入前停止，补准确候选父目录后重试。当前用户候选仍f928，生产提交与后续文档提交分开。

## 2026-11-25 全局低内存与长期缺陷续办

**正常App补证：** f928已完成BF16完整请求521A0054，默认12GiB、automatic、allowedByPreference、streaming v2；固定512×320、25帧/24fps、30步、CFG3、seed42不变。MP4为217,072B，H.264及48kHz双声道AAC，全解码通过；正常Quit后冷开准确项目，成果、参数和策略保留，播放器0→1.041667秒。单次allowOnce不记住后取消，等待子进程67088消失才再提交，下一次仍询问；全局allow和恢复ask均经冷开保持。正常UI带设置到工作流后，新节点43435A79保留automatic，节点运行7C4DF7D4以同模型/预算再次询问并停止。N25/ordinary-ltx-full/summary.json、native对应记录及LM-04/05-r2/06图；5秒RSS采样、provider耗时、App记录耗时分开。

起点93fcca57，最终普通生产f92888533d6cf92f7acc089023617ac65dea0390已接纳桌面，5a409bdd成为回退；唯一Lead实施，非实施者只读固定快照。N25=`AgentTrials/D-UI-CONSOLIDATED-01/run-20261125-global-low-memory`。89e03bd9接全局默认/执行记录，436ebaa7补原dtype分层/阶段释放及EOS，f9288853使新建编辑请求与节点同为resident+automatic、旧显式nil保留。普通f928 Release/Archive已完成，资源36fa9cc5…a0c6。早先436前台未取得的记录保留；最终f928经真实D命中核对与一次鼠标激活恢复，无系统权限更改、无需本人动作，桌面别名已读回Nov25-Final-f9288853并正常冷开；测试窗口保存、关闭再Quit，最终无遗留D实例。仅按工具登记保留规则退役旧1c6720a3 App，所有具名反例/输入/用户资料保全。

20配置当前源码和分级证据见模型矩阵；本轮已有Wan完整50步provider、SA3完整WAV相同、MRT2 PCM相同、Klein Q8与Qwen2实际文件数值相同、SwiftF0真实CPU最大支持时长；不外推成普通App/GPU全部通过。Gemma3真实BF16 1024-token全部49状态→释放编码器→connector阶段完成，固定完整BF16代表请求曾在开发父进程完成30步后因包内ffmpeg的sandbox-inherit启动上下文不符退出-5，未生成完整视频；没有改安全属性。相同请求在正常f928的正确沙盒继承上下文完成，不再重复开发父进程试跑。deny与ask停止均已实测未推理；新建选择、提示及参数由UI输入，冻结记录核实。只读复核发现的Wan整数溢出、编辑策略丢传/记录、取消最后await及错误类型降级已修并有反例；所有失败留原日志。证据索引N25/tests/verification-index.json。

**内存证据口径：** BF16普通App记录1470.388秒、provider1437秒，边界不同。333次/5秒RSS采样的child最大3,914,727,424B、App最大2,880,733,184B、同刻总和最大4,111,532,032B；独立一次sample的child footprint峰8.6G。不是精确整App峰值，也不是MLX active/cache/peak。分阶段MLX记录另列。系统swap起末约2138.94→2245.06MB，期初已有交换内容，不能全部归给该任务或声称零swap；未测分页吞吐和交换归属，不能排除交换影响。准确文件与冻结请求证明未降精度或缩工作量。旧开发provider解码阶段MLX峰只覆盖其reset后的阶段，不能改称全请求峰值。

**I012实质缩减：** 正常f928同一已保存QA、英文1280×800、VO关闭，准确400px down/up仍挂；依次去原生菜单锚点、完整ChatMessageTools子树、完整Chrome状态/hover/动画包装均保留故障。在去工具/锚点构造中仅LazyVStack→VStack不挂且正常Quit；回加原Lazy二进制再次挂。相同quick-chat摘要84e12…、实际命中1096/555.5已核，外围JSON在正常Quit后的保存变化单列。此时只证明惰性物化/尺寸估算参与，未证明LazyVStack自身缺陷，不能直接交付整列非惰性布局。随后F仅去行级ChatReadingMarker仍挂；工具、Chrome与marker均非本组必要条件。F还含正文原生控件、自定义行布局、滚动观察和RetainedHost，未取得首个失效属性，因此不能安全删除保护或交付全历史非惰性替代。保留F作为下一精简起点，消失时回加，不重复旧焦点/Binding试验。诊断源码逐次恢复；挂起QA的正常Quit失败与获持续授权的准确实例恢复不算正常退出通过。原始证据N25/diagnostic-*-reduction、review/i012-cumulative.json；非实施者核实际动作与反证。

**I017：** 新增对齐既有b4cd24b2同段真实resize的投递/应用更新/渲染/等待：65组唯一frame键，慢更新约67–73ms，对应渲染约6–7ms；这是Instruments归属时间，非最终像素呈现、FPS或修补收益。本轮f928来源诊断71800/8160在同Resize Fields QA、英文1080×612、Quick已访问/左模型栏可见/右资产栏隐藏，实际241事件4.153秒。800条同步日志只覆盖1.365秒前缀：native导航测量66次但未观察到实际nav偏好更新或Dual body，hidden Quick宽1080保持；可见workflow宿主有嵌套layout，不能按计数或重叠耗时定因。attach45秒未启动且未发输入；改all-process后录制/输入成功，整理SIGTRAP(-5)、export MissingTemplate，因此无可用新呈现表。内盘当时余445MiB、外盘22GiB仅伴随事实，未证崩溃原因；不重试同条件或扩大清理。诊断源码恢复。正常f92872421同条件低干扰宽差P95 14pt、正常Quit，非FPS/收益A/B。仍缺可导出的同段提交/呈现和首个约束创建者，不能安全猜补；下一步Lead先在足够工作空间核录制链，沿保留边界追具体来源。原始记录N25/i017/diagnostic-source-boundaries及normal-final，旧历史对齐仍有效。隐藏Quick既有修补保留。

默认思考取证：只读专属First Use已保存8次请求，4次model-default分别在256/256/1024/4096长度截止，原始字节与reasoning一致、无`</think>`/`<|im_end|>`、正文为空；另4次显式off请求分别完成，不冒称原请求成功。N25/review/thinking-saved-attempts.json仅留身份、参数、原因、长度与摘要，不复制正文。实际tokenizer/template检查与嵌套EOS组件见contracts-r1各用例；该套件的其他失败不抹掉。确实修正VLM工厂未读取Qwen3.5 `text_config.eos_token_id`的独立缺陷：保留generation_config/顶层显式优先及tokenizer EOS，显式空集合不被覆盖、畸形嵌套值拒绝。当前4条length记录没有EOS终止证据，不能将此补丁宣称为它们的原因或完成。用户若希望简短直接作答，可明确选择现有关闭思考后另发请求；D不自动切换或增加上限，既有思考内容继续保留。历史记录没有完整生成token ID序列，不能从字节没有特殊文本反推内部永未产生该token；当前结论是已记录length而非解析丢正文。

**最终正常包补充代表：** f92872537从已保存专属First Use正常打开，普通Qwen3.5-9B Q4新请求782E3801直接resident完成（automatic/12GiB/估算12,504,421,920B，MLX峰6,220,432,180B，2个生成token），未询问；显式off不改。Klein Q8通过实际加载菜单选择Layered，run46C24A90固定512²/4步/CFG1/seed42，原Q8权重生成444,571B PNG。MRT2从普通库准确选用，run39BADF73固定4秒/100帧/seed45，无音符条件，顺序释放路线生成192000帧/48kHz双声道float32 WAV并实际播放到结尾。正常CmdS/Quit72537消失，冷开72966后两份完整冻结run逐字段相同、chat文件字节相同，creation外层导航字节变化不冒称整文件相同；MRT再播放到终点。未重新绑定/复制权重，没有测试启动参数。随后恢复Klein草稿automatic（历史显式run不改）、全局ask冷读1、简中及原日文输入源；关闭QA窗口再正常Quit。N25/ordinary-additional含记录/媒体验证/冷开，LM-07/08/09为同版EN1280×800真实图，非合成模型结果，听感/质量未替用户接纳。

**交付门禁与复核：** f928 Release/Archive使用资源36fa9cc500e9221ec153e20c41ebb1774a72cd7eb272c26169d71ea11da3a0c6；七引擎固定来源、零权重、strict-deep签名、无测试/诊断残留通过，arm64/x86_64可执行与dSYM匹配。源码仅3个分组产品提交；独立只读角色核f928实际差分、运行回执及C-D-C/E/F反证，未发现新确定产品阻断，不冒称其亲跑Mac/GPU。普通最终桌面启动73135准确命中，无QA项目窗口恢复；正常关闭/Quit，旧5a回退保留。最终工作分支/main完整读回及个人scheme摘要在N25/integration-final.json，生产身份不改写为文档交付SHA。README认可状态保持，本轮不重拍未受影响18图。I012/I017开放、按矩阵未跑普通组合/大常驻硬件、Store/来源缺件及用户质量接纳分别保留；无新增必须本人点击。

## 2026-11-24 模型首用、默认名称及局部交互修补

本轮正常候选与可执行验收已完成，停在用户试用与顾问独立审计。真实接续6dbdcf99，无远端分歧、无抢写；唯一Lead实施与操作Mac，nov24_readonly_review只读固定快照。原始证据N24=`AgentTrials/D-UI-CONSOLIDATED-01/run-20261124-model-first-use`。旧试用仅查当前自动聊天及上一交付专属QA，不能唯一对应用户未保存窗口，结论为“此次旧失败原因无法恢复”；未阻塞当前修复，不公开正文和私有路径。

### 已固定的产品差分

| 提交/范围 | 实际变化与保护 |
|---|---|
| 3e4b5e74 / 两条LTX2.3旧兼容入口 | 本地添加识别准确BF16 Full、Q8/Gemma3 Q4原始文件及分离编码器；缺编码器通过正常文件选择补齐，由App创建内部执行清单。沿既有复制/发布/登记/准备所有者，不要求用户制作内部包，不改精度。精确完整文件校验、复制后验证、取消、重试journal、发布成功而保存失败的结果保全；当前无原位可执行结构时明确只能选择含必要准备的独立副本。70af普通App已从原始文件完成两条完整添加，后续选用/运行证据分别见下文，不以旧内部包导入成功替代。 |
| e8f7abcd / 选择、恢复、名称、输入与资料库 | 取得具体文件前不先覆盖会话型号；回调核项目/Store/草稿/会话/配置/导航意图，取消保持旧选择。聊天和单次生成就地使用已有模型恢复流程，不新增手动加载或缓存禁发。新建对话、普通节点、内置图/节点、自动工作区由创建语言命名，用户旧名称不批改。正式中英5793对、增175键；批准示例名Text Prompt Input/Select Images仅用于对应示例用途。保留原生编辑器，按系统preferredScrollerStyle/小号滚动条；36pt发送/停止同位。资料库普通PNG不再出现伪准备入口，常用操作等宽，文件位置进更多。 |
| 5607c312、0810bb6e / 原生反例修正 | 已失效旧绑定仍允许进入准确安装选择器；新空聊天不再借旧Quick草稿型号。同一准确安装只在明确恢复意图允许重选，普通选择仍保留重复选择及失效目标守门；目标标题取实际聊天/Quick对象。 |
| 70af731a / 冷开状态 | 准确逐安装cell为registered、执行状态unknown且无具体问题时显示已有“已添加”，隐藏重复恢复段；不把unknown改成ready。失联、未准备、不支持、错误、缺失和歧义仍显示恢复。没有轮询、普通资产查盘或全库观察。 |
| 37f940e7 / 普通App暴露的准备包选择路由 | 70af普通App已从原始model与text_encoder目录完成Q8/BF16独立复制、完整校验及添加，但“用于此处”实际报noRoute。根因是operation(for:)误按下载revision匹配，准备包是profile@revision；修为目录准确workflowIdentity，保持类型/SwiftF0检查，裸revision不冒充执行身份。11项目录测试通过（新增反例修前11失败），只读复核通过；37f普通包已成功选用新Q8准确安装。 |

949ce258补充普通失联反例暴露的3条自有诊断映射，复用已有正式语言键；4条历史英文fallback同步既有en正文。没有改变错误分类、原始诊断存储或执行门禁。ChatErrorTextTests 6项通过；初次测试调用缺fallback及随后4项历史正文断言失败均保留，已修正实际来源。只读复核无阻断发现。

37f普通受控恢复：仅暂移本轮新Q8安装的D-VIDEO-PACK清单，未动源权重；Generate准确拒绝，输入、参数、准确型号和旧成果保持。原字节恢复后，在当前位置进入模型管理→重新校验→同一ED2D安装“用于此处”，模型恢复ready且没有自动生成。N24/native/q8-recovery-*及37f-q8-recovery-complete.json。此为正常App实操，不是直接调用gate；英文诊断已在949补正，最终包再检查。

非实施者已核实际差分，修正发布后sync失败、未知journal不得猜无、迟到选择对象、精确源重试和encoder目录清理等发现；最终五文件状态差分无阻断发现。定向检查覆盖原始BF16/Q8组合/分离、小型完整闭包、取消/错编码器/发布后重试、状态精确cell、默认语言及选择归属。最后状态套件13项通过；CPU夹具不是完整模型/GPU。早期宿主测试未取得key-window及玻璃证据目录的资格失败保留，补正目录后的相关测试通过，不把未发事件算通过。详细日志与复核N24/tests、review。

70af原始文件普通添加：Q8 26原文件＋App生成清单（36,826,797,226B）、BF16 28原文件＋清单（72.58GB）均完成；新准确安装分别ED2D448A…与B0AD8B5A…。通过正常两次系统文件选择及明确“复制到模型库”，未选旧D-VIDEO-PACK根、未脚本预写模型绑定。源inode/size/mtime保持、目标无符号链接且inode独立；完整源/目标摘要由App真实校验。BF16 GPU仍受硬件限制。N24/native/raw-{q8,bf16}-*。70af模型添加后正常保存Quit10162消失；不是37路由修后的选用通过。

### 普通App阶段证据（不冒称最终包重跑）

本轮普通链从UI新建First Use项目、无聊天模型绑定开始；e8f7经NSOpenPanel完成首次Qwen添加，遇失效旧绑定禁选后由5607修正并完成准确选用、生成与冷开；同一Mac账户原库存保留，不冒称干净Mac或Store首次安装。通过普通NSOpenPanel添加Qwen3.5-9B Q4和FLUX.2 Klein4B Q8原文件，取消具体选择保持未选状态；选好后直接发送/生成，无手动预加载。Qwen默认思考在256/1024/4096内只有思考前缀，均保留；显式在UI关闭思考后的新候选/新请求完成两轮上下文对话，未把它冒称原请求完成。保存文件中的配置与回答核对见N24/native/two-turns-result.json；未确认D模板/stop-token缺陷，默认思考这一观察仍单列，不以增加上限再试代替判断。

FLUX真实512×512、4步图像生成、预览与正常导出成功，PNG完整解码。Cmd-S、正常Quit、Finder同包冷开后两轮回答、图像、准确选择与运行身份保持。证据native/first-image-result.json、first-use-{normal-quit,cold-reopen}.json。949冷开后既有两轮回答和图像仍保留；e937包已正常退出，最终5a包及Archive已核，桌面已更新；准确层级见本节末的最终交付。

### 最终候选前的新增原生结果

949普通App从新ED2D Q8独立副本完成真实GPU请求`57B4AD14-8D10-40CD-9CE4-18607712504D`：256×256、9帧/24fps、2步、CFG1、seed42，用户界面明确同意本次低内存streaming，记住选择关闭；没有替换型号或精度。新视频资产`1DF8AF75…`、74,180B，SHA256 `01dc30f145a3aac082d02809d38cef216dce4f707283a7702bd1fe5a78734f4c`，执行记录指向本轮新安装。固定seed输出与旧测试字节相同，但本轮有独立执行开始/完成和新运行记录，不是旧图复用。独立shell调用包内ffmpeg退出-5且无stderr，具体原因未证实，未当作可播放证据；e937正常播放器实际播放时间推进到0.375秒；现有独立ffmpeg完整解码H264的9帧及AAC 48kHz音频退出0，见final-q8-playback.json、949-q8-independent-decode.json，不把早期-5改写为通过。完整记录N24/native/949-q8-run.json。

949另从UI选用新B0AD BF16副本，准确型号/精度恢复；未发起超硬件预算的GPU请求。新建聊天明确显示New conversation、没有借用Quick型号；新建内置图像示例显示Text Prompt Input/Select Images，旧用户名称不重写。真实拼音`ni hao`组字→`你好`、Undo/Redo、Quick/节点往返后Undo/Redo通过；原生overlay滚动条在长草稿滚动时可见、闲置后隐藏，系统未显式设常显，未改系统偏好。发送按钮普通/1080宽度均36×36pt。均为正常包证据，非组件替身；操作、截图在N24/native/949-*及captures。

本组发现低内存确认框按原始revision匹配会显示安装UUID，无法显示准备模型规格。e9375391局部复用既有准确类型与执行身份解析；不改确认、remember、请求或准入。一个覆盖全部ExternalVideo档案及Qwen/FLUX/ACE正确/错误capability的定向测试通过，非实施者只读复核无阻断。e937正常App已确认准确Q8/GemmaQ4名称、参数量及精度，本次记住选择关闭；点停止本次运行后没有开始推理。949的GPU请求按仅展示差分沿用，不声称在e937重跑。

### I012/I017有界调查与保留边界

I012普通5607在原45行合成代码历史、英文1280×800、VO关闭下真实滚动仍挂。新有界属性日志首次确认尾部两消息工具在事务期间重复报告`@identity/_accessibleItem`失效，外层没有同样的无限记录；这是失效属性，不能推定真实值写入源或唯一根因。完整EnvironmentValues不继承、按钮局部焦点所有者、只去原生focus绑定、再去未连接AX属性四项受控诊断均仍挂，已撤净。最后一项仅首次down送达，之后目标0的up/down未发，不算完整动作对照。正常Quit失败后仅定向恢复已保存专属QA，同三文件摘要保持。缺口仍是上游失效来源/保故障精简组合；删阅读/旁白保护没有因果依据。下一步由Lead定位该来源，不要求用户复现或排错。定位入口为`ChatMessageTools.swift:122–176`的accessibleItem/工具焦点、`ChatWorkbenchView.swift:359–449、1224、1498–1521`的原生marker/阅读恢复，以及`RetainedContentHost.swift:89`的宿主；这些是待关联位置，不是已判根因。证据diagnostic-*/result.json及property-reasons/reason-summary.json，源中无探针。

I017同0810诊断（仅有界body原因记录、无行为干预）新采实际4秒/241事件横向resize：短聊天1段及3节点2连线工作流2段，1280→1518/1520→1280；固定52观测宽差P95为14、10、12pt。仅窗口几何，不是最终呈现/FPS，也不是修前修后收益。根/消息body原因在操作区间未打印，但探针只首7及2幂次，不能据此说零更新。尚未取得外层约束/偏好首个创建者或最终呈现关联，未叠加旧无收益缓存/可见页冻结；隐藏Quick有效修补保留。候选入口`DualWorkbenchView.swift:484、494–558`的外层几何/保留宿主及`RetainedContentHost.swift:51–76`尺寸协调；尚未证明哪个消费者为热点，不能据文件出现就删边界。证据diagnostic-property-reasons/resize-result.json。原NODE/PAN改善及ZOOM多数满意用户反馈不改。


### 同轮e937普通App补验及最终显示修正

e937正常App未绑定的新聊天经普通模型选择器选Qwen3.5-9B Q4、UI明确关闭思考后，直接发送两轮：首答给出Blue Lantern标语，第二轮准确恢复项目名称；Cmd-Return发送，无手动预加载。独立First Use项目另一次真实FLUX Klein Q8图像运行`3F607EC9…`完成，正常导出到新.dexport包；新建Visual Studio并正常启用本项目Quick后，新增草稿自动名为Generate Images，真实图像运行`7CAADD48…`完成。旧项目中文草稿名保留，不按字符串批改。native/final-two-turns.json、final-image-run.json、final-new-project-image.json、final-new-quick-name.json记录准确配置/身份；不是预写绑定或用历史成果代替新请求。

正常e937英文资料库PNG详情暴露“Content Type: 图像”：SharedLibraryBrowser.dataName引用的18个baseline02.library.data.*键均不存在。5a409bdd最小改接既有workflow.kind.*正式资源，18种中英覆盖均核对；查询枚举、保存及资产身份不变，非实施者只读复核无阻断。该图不能作为最终通过，最终5a所有README图片重拍。e937经正常Cmd-Q结束，PID24613消失，未强退。

演示副本首次打开失败也保留：准备脚本排除旧Tasks时误漏必需空Tasks根，ProjectStore.open要求该根。只在无jobs的独立副本补空目录，正常UI重开确认；原项目、冻结运行和模型输出未改，无产品补丁。原媒体摘要不变，current示例名及人工标题列表只用于演示，不冒称模型生成。

### 最终同版交付与边界

- 生产 **5a409bdd7f5f28efa5c6e2f14a68e69701ef75f2**；正常App `CurrentD/Nov24-Final-5a409bdd/D.app`、完整Archive `N24/Archive-Final-5a409bdd/D.xcarchive`。资源65efd77e…46265沿用，Release -O/WMO、DEBUG_DYLIB=NO、Apple Development 3V4T79WLQS/hardened sandbox；deep/strict签名、App/Archive执行字节及dSYM UUID相符，七引擎、54,496文件零第三方权重门禁与无XCTest/诊断宏通过。可执行SHA256 `f727a08bb587701bb24a44294a732439de5ce6d9586bf4650959849578f1e8ab`。build-report及review/release-package-independent.json保留；开发签名不是Store分发通过。
- 5a由Finder正常打开28533，正常保存Cmd-Q后PID消失；再次Finder同包28954冷开。UI重新打开First Use，e937两轮完整回答/所选模型保留；LTX QA的949新Q8记录仍在，普通播放器再次从0播放至0.375秒。最终未重复GPU：e937→5a只改资料库内容类型显示，真实两轮与图像/导出沿用同轮e937，Q8 GPU沿用949，原始添加沿用70af及37f路由/恢复反例。不得将这些写成5a重新推理。
- 最终5a真实拼音nihao组字→你好，Undo空/Redo恢复，切Node Workflow再回Quick后的Undo/Redo保持；最后撤销测试草稿并保存。1080×612英文窄窗36pt发送按钮和原生输入区位置可见，1280×800恢复。原系统日文输入源已还原、旁白保持关闭。正常Cmd-Q后28954消失，不强退、不留测试对话窗口给用户；CurrentD现场D进程为0。
- README中英各9图全部来自5a正常包，1280×800pt、1×，源图/仓库SHA逐一相同。聊天/灯笼图使用本轮e937真实成果；杯子视频与ACE音乐为此前真实结果；图像工作流仅展示结构，不宣称该图已推理；标题选择在5a实际运行人工英文列表并选一项，旧冻结中文历史保留。英文项目/当前示例名为独立演示内容，没有翻译/篡改模型原输出。所有18图完整前景、背景和窗口边界均核，资料库Content Type实际读回Image/图像。系统捕获共享指示出现的r1保留为原始尝试；正常Quit/冷开后用已授权原生窗口通道重拍相应r2，未修图遮挡。精选图来源N24/readme-captures.json。
- Markdown用GitHub GFM产物在独立Chrome本地实际加载：18图成功、18锚点引用/14显式锚点、双向语言跳转及无水平溢出，英文/中文渲染人工查看。非实施者只读全部18图摘要、英文9图/中文代表4图、README链接及实际差分，没有新增阻断；其不操作Mac、不冒称独立原生通过。复核纠正首次Qwen添加e8f/生成5607版本归属、发行文档旧“当前”候选和ffmpeg -5未知原因。
- 既有accept-built-report核最终和有效1c回退身份/签名后接纳；仅退役已登记且无占用的旧d1a App本体，原回执/Archive不改；825/d4/5d及新增5607长历史反例均保护。未扩大清理、未删模型/用户项目，个人scheme字节和索引不动。桌面别名准确读回5a；剩余外盘容量现场22.949GB，不用旧不足结论阻止已经完成的构建。证据final-protection.json、normal-final-5a409bdd/candidate-acceptance.json及CurrentD/receipt.json。
- 最终源码之后仅文档/README精选图交付，完整提交和main/施工远端准确读回见N24/integration-final.json及CurrentD/receipt.json，不伪改包内生产标记。未上传商店/付款/变更可见性/发布。I012、I017、BF16 GPU和正式发行的具体停止理由/下一条件见当前行动；它们没有因截图、正常Quit或归档而关闭。

<a id="2026-11-20-英文对齐与工程续办"></a>

## 2026-11-20/21 英文对齐与工程续办（固定候选交审）

从 `1fa5ce1659fc27964f3715c73755e521c931ae0b` 原施工树接续，main/施工远端开工相同。唯一 Lead 写工程/文档及操作 Mac；非实施者只读固定基线及差分。N20=`D-Development/AgentTrials/D-UI-CONSOLIDATED-01/run-20261120-language-engineering`。最终生产 **1c6720a3f91d645cf3720a8c7e7f3d95e3a6563b**，普通候选 `CurrentD/Nov21-Final-1c6720a3/D.app`；完整Archive `N20/Archive-Final-1c6720a3/D.xcarchive`，桌面“D 最新版”指向此包。包内生产/构建交付标记均为1c，最后文档提交及main精确读回另存N20/integration-final.json，不伪改App身份。个人scheme摘要ca3635d8…206c及原项目/模型/具名对照保持。

### 文案范围与18组处置

现行原5583对正文按模块完整对应阅读，结合实际消费者；Lead审模型/工作流/Quick/文件/资料等，非实施者审聊天/功能帮助/打赏及其余。结构核当前5618键/语言，无重复、缺键或占位符不一致；EN209、ZH77项相对起点改变（含新增），正式正文只在两份JSON。两份InfoPlist各3项、127功能帮助引用另核。语义阅读不等于每个异常已在正常App触发。11组最低修改均落入正式资源及可达消费者：发送内容与设置、Categories、添加重试、Quick Generation、Status、匹配型号、模型文件位置、Markdown表格复制、该回答模型/参数、异步打开工作流、原回答保留。具体字节差分/模块范围留N20/review，不提交文案镜像。

下表按原“待审增量”18行顺序接收，不倒写11月13/16时已批准，也不将建议整体批准。

| 原组 | 本轮准确处置 | 尚待中文决定或证据边界 |
|---|---|---|
| 1 退出保存 | 复用已批准“模型操作未完成”及继续按钮；原始错误保留，不把任意失败归因磁盘 | 新措辞“模型库状态尚未保存”等不另行实施 |
| 2 Quick导入 | 原有各原因进入稳定key；名称/已导入与绑定结果分离，当前语言摘要＋原始详情 | 未采用整段新建议；罕见文件错误主要组件证据 |
| 3 Viewer | UTF-8/音频规格原因分开，复用现有编码摘要及原有缺规格原句；原诊断保留 | 未改内容、未自动转码 |
| 4 元数据 | 失效对象与暂忙分开，稳定key；保存仍复核捕获对象，草稿和诊断保留 | 新建议“这份资产当前无法编辑…”不套所有原因 |
| 5 外部副本 | NSWorkspace打开失败保存code/path/raw；换语言后重新投影，不再次导出 | 系统外部应用故障未强造 |
| 6 模型准备 | 下载按钮复用“下载模型”，已批准添加术语覆盖相关状态；registered不等于ready | 精确执行准入保留 |
| 7 保留音频页 | 实核已有音频创建/添加路径；只将同义登记改为添加 | 不采用省略后续动作的新短句；不声称当前节点支持 |
| 8 创建与来源 | createdAt及parents为空的事实核实 | 仍待“资产创建时间（本地时区）”“未记录直接来源资产”两项中文；不是保存到资产库时间 |
| 9 冻结附件/参数 | 稳定分类已有资源，未发现新的字符串旁路 | 更口语的新解释仍待决定；不放宽冻结证明 |
| 10 模型说明 | deploymentNote实际资料详情消费者接本地化；c138/c158清过时权重分发许可句 | c004准确32B普通App未验保留；不扩大能力 |
| 11 用途 | 模型/独立适配/程序/自定义节点及资产角色用已有同义显示名；缩略图补同义键 | 内部role/分类条件/查询持久身份不变；独立适配不假称可在当前节点运行 |
| 12 条件AX | 缺键补“筛选条件”/Filters，复用现行同义名称 | 最终普通App真实AX已读回Filters/筛选条件；查询身份未变 |
| 13 标签/来源索引 | 原有两条原因分别语言化；不改旧raw标记或历史诊断 | 新建议语气不额外实施 |
| 14 附件预览 | 说明独立于原正文，按语言显示；用户文档不改写 | 不声称当前不支持的预览可用 |
| 15 节点用于Quick | 两个原有原因各有code，无自动解绑、执行或复制 | 新建议全文不另行实施 |
| 16 录音/转写 | 原有摘要与原始诊断分开；保存尚未成功时不宣称原录音已保留 | 未录音/未重跑Speech授权；保存前后分支以代码/定向检查分级 |
| 17 内部依赖 | 三个原原因按稳定code显示，层数/定义缺失/摘要递归合并原因保持 | 不猜单一原因，不自动选择新版本 |
| 18 空间 | required明确为所需总空闲非差额；typed数值传UI，并可随下载任务/记录冷读 | 原诊断保留；旧没有typed字段的记录仍显示原诊断，不解析人类字符串 |

新增语言记录共35键；没有新建语言框架、永久术语表或改变用户内容。原无消费者的“玻璃绝不取桌面”旧key未作为可见缺陷扩改，I018仍按用户暂缓；实际资源帮助已修掉旧“窗口→模型与下载”入口引用。

### 当前验证与复核

N20/tests/localization-r5：76项UI/语言/命令测试及1项真实小文件模型库空间失败/保存/冷读测试通过。包括查询语言变化身份不变、Quick原诊断、精确已采用版本、旧格式无新增字段读取。r1/r3编译失败已修；r2/r4旧预期/缺键已按真实批准语义修正，行为断言保留。r4原生host的keyWindow前置失败及contextMenu无终结记录继续记失败/未完成，不删门禁、不把其他成功用例作其通过；r5不再重复这两条无新条件路径。非实施者在revision-r4.patch发现外部副本消费者漏接；dfa已含修正，随后只读核dfa/a0c无新增阻断；其未操作Mac或跑测试。

**I012版本切换：** d1a正常App独立演示对话，48段人工编辑版本先向上阅读离开末尾，再经真实菜单换短原始回答，消息区为空白；修前记录和图保留。a0/c9普通包同路径仍空白，Reader提前物化尝试无效；4d拒绝隐藏marker，避免把无效定位误记为成功，但仍有空白。b4cd24b2在准确版本变更成功后、SwiftUI重排前，先让已有效的目标消息可见；既有ticket/owner及后续几何验证保持，不全局滚顶/底。同一普通App两次长→向上527px→菜单选原始短答均可见，随后保存、正常Quit/新PID冷开保留。1项原生marker组件＋4项ChatContext版本身份测试通过；正常App动作与组件分别存N20/tests/pre-reflow.log、native/i012-b4-repeat-actions.json。非实施者只读复核未见阻断。

**I012旧事务挂起：** 与版本切换空白分别处理。新增独立公开SDK最小程序，无D的Store/窗口/模型服务，保留36条45行代码、LazyVStack、阅读几何与固定Markdown依赖，对照纯Text。首次rich因3个滚动区被工具拒绝发事件；取得真实外层边界后仅对其投递7次滚轮，plain/rich均能上移到更早内容并正常关闭退出，未复现旧挂起。不换聊天渲染器、不把最小样例正常当D缺陷已解决。随后补一个同二进制rich对照：仅增加与生产同形的NSViewRepresentable被动marker（hitTest nil、弱引用登记，无align/capture/强制布局），两进程各14次真实滚动，目标sample34→31→34均可见、正常退出；review/i012-passive-marker-comparison.json。此有限尾部区间未挂，不证明整段历史或D组合通过。现缺D保留宿主/焦点组合中首个失效视图属性；直接把全部D装回样例会失去因果隔离，继续聚合采样或轮换已失败锚点没有新信息，故该局部停在具体来源未定位，不改生产渲染器。N20/i012-minimal及review/i012-independent-reduction.json留原样例、无效输入、实际动作。旁白保持关闭。

**模型具名补验：** 重新核实际空间后补36.83GB Q8及72.58GB BF16完整副本。Q8准确27文件闭包，普通4d包原生添加→关闭管理器后台完成→隔离本轮源副本→再次校验→真实GPU运行149.8秒→保存→正常Quit→冷开同一运行/资产。实际256²/9帧/24fps/2步/CFG1，允许一次且未记住默认；输出是低步数噪声片段，只证明执行链，不作质量或README示例。此前AX数字写入未提交真实绑定的30步请求已正常取消，保留为无效设置对照。BF16准确29文件闭包，同样添加/断源/校验/保存/冷开通过；真正请求由准入拒绝，executionStarted=false：最低计划28,536,034,184B（26.58GiB）高于本机16GiB及12GiB执行预算。尚缺BF16 GPU运行；最小条件为足够内存的Mac，由用户提供设备条件，Lead届时沿同一已验副本执行，不换Q8或放宽预算。N20/review/q8-native-summary.json、bf16-native-summary.json列准确安装、run、输出及原件保护；原模型未改。

**本轮现场纠偏：** 本地副本根未配置原始错误改为typed原因＋既有本地化摘要；已保存低内存准入失败按稳定原因显示当前语言摘要、保留原诊断；英文设置分类允许两行。9项定向测试通过，未动准入/同意策略。容器批次/运行日期按当前界面语言格式化，不改时间戳；英文运行数量模板消除单复数错误。新增1项语言日期测试通过，最终普通App画面另验。


### 最终正常包、同版图片与交付核验

- 正常Release -O/WMO、DEBUG_DYLIB=NO、Apple Development 3V4T79WLQS/hardened sandbox；普通包与完整Archive的deep/strict签名通过。资源身份65efd77ebb7dc44e5e63449a0e809b4018e169ddd0aee3bce7f9571274546265，产品输入66439b1dc243b9c095eedd0fe264c3ad2be4c0914917d7b0b01fd96ac9d13957，可执行d00950b0a864188c533b1f5ca246aa0210ae8528dda815b1d9c2d4ff1a00474a；零第三方权重/无XCTest/无默认诊断门禁沿真实构建入口通过。六运行时54份notice与6份来源逐字节核对；没有重新构建引擎或替换精度。
- 最终包普通进程57812：两语九类页面、Sources说明与“View sent content and settings”实际按钮/请求详情、资料用途/Filters AX、模型真实不可用/已添加状态、容器本地化日期亲跑。英文Model storage分类两行完整。菜单和子面板仍按正常路径关闭；无购买/推理或用户内容改写。
- 同包重验48段人工版本→底部上滚527px→多级菜单→短原始回答，正文立即位于窗口可见区；编辑消息用系统拼音真实键入zhongwen→中文，Undo回原文、Redo恢复；Cancel进入未保存确认，本轮临时编辑明确不保存后原消息保持。待发送草稿拼音提交“问”→切Node Workflow再回Quick→Undo/Redo仍正确，最后撤销至空；Cmd-S。鼠标取消后AX焦点读回工作区组，不把它扩称已遍历全部键盘/旁白路径。旧I012事务问题另列。
- 保存后正常Cmd-Q，57812确实消失；冷开同包58556，已保存聊天原始短答与空草稿恢复，quick-chat.json字节相同。通过Open Project重开LTX QA后，Q8完成/原输出、BF16准入失败的精确ID/参数/executionRecords不变，三条run集合不增；project/navigation因保存变化，不声称项目所有字节不变。已保存BF16失败在同包两语即时显示准确摘要，原始诊断和执行未开始事实不改。native/final-actions.jsonl、final-cold-reopen.json及截图留N20。
- README两语各9图全部重采自最终1c包，1280×800pt/像素、1×，不裁改/重写图中文字。聊天/图片/视频/音乐使用已保存真实成果，工作流图未运行，标题选择为真实CPU操作的演示内容；不称本轮新模型产物。英文中的中文项目名/标签/原文保留用户内容边界。模型页未提交的AX搜索文字已清空后重拍r4，避免把非筛选列表称为搜索结果。原图/哈希/生产身份集中N20/readme-captures.json，Git仅纳入18张精选图。
- Markdown按GitHub API生成GFM，再用独立本机Chrome实际加载：18图完整、14显式锚点/18处跳转引用、双向语言跳转、无水平溢出；中英渲染人工检查。浏览器预览只映射本地图片和GitHub锚点前缀，不替代产品原生证据。所有相对文件存在。review/readme-browser-check.json及render图留N20。
- 非实施者只读生产1c、18张图与README，确认隐私/能力范围和数据证据边界；指出的模型截图遗留查询已修。其未操作Mac/运行模型，不宣称独立原生通过。既有普通预设重试、真实模型代表请求、打赏本地StoreKit与未变I019测试沿用，不无理由重跑。
- 当前及d1a回退通过accept-built-report真实身份/签名检查，自动退役0；781及825/d4/5d旧具名对照、原模型、QA记录、历史清理JSON均保留。本轮不扩大清理、改可见性或正式账号。外盘最终容量与所有D进程/桌面回执见N20/final-protection.json。

两组仍需中文决定（不将旧建议整体批准）：`SharedAssetMetadataPanel`的`metadata.panel.registered`现为“项目登记时间（本地时区）”，事实是createdAt，建议“资产创建时间（本地时区）”；`metadata.panel.noParents`现为“未登记直接来源资产”，parents为空，建议“未记录直接来源资产”。`ChatErrorText`的`chat.error.missingTextSnapshot`现为“文字附件缺少冻结快照。”，建议“缺少这份文字附件在本次请求中使用的内容副本。”；`chat.error.replayMissingParameters`现为“旧尝试缺少可重现的冻结参数或种子，不能按当前设置冒充重现。”，建议“这次回答缺少已记录的参数或随机种子，无法按原设置重新生成。”这些是新的中文解释；英文按现批准含义润色，存储/失败分类不变。只阻这四处新中文，不阻其他已完成工作。

### 当前剩余的准确条件（不等于新增缺陷清单）

| D-I/对象 | 本轮新证据、已尝试与停点 | 最小下一步/责任及影响 |
|---|---|---|
| I012旧事务；`ChatWorkbenchView.swift`阅读投影/原生marker、`RetainedContentHost.swift` | 原聚合采样及edge/anchor/Binding/variant无效差分不重跑。独立固定Markdown+LazyVStack+阅读几何、纯Text及新增被动原生marker的有限尾部往返均正常，不能重现D组合首个属性循环；当前证据不足以安全删除阅读/焦点保护。版本空白已另修，不拿它关闭旧缺陷。 | Lead须取得D保留宿主/焦点组合中可隔离的具体失效属性或能够保持该故障的精简构造；被动marker对照已做，再重复同样动作不能补证。无安全依据删保护或整体换渲染器；不需用户排错。只阻旧历史/旁白问题关闭，不阻本轮语言/正常包交付。 |
| I017 resize；`RetainedContentHost.swift`与外层SwiftUI布局/提交 | 真实输入时间线和可见模型frame A/B/A已做；子宿主成本可减少但宽差P95全14pt，所有诊断撤净。没有能保持实时正确几何且稳定改善的已证明补丁，不能把冻结可见内容当修复。 | Lead须先取得外层约束/偏好失效源或保持问题的最小复现，再实施；当前继续同类冻结/缓存只重复已削弱假设。手感接纳仍用户判断。 |
| I020 LTX2.3 BF16 GPU | 完整独立副本、断源、校验/保存冷开已验；真实准入最低26.58GiB，本机物理16GiB/预算12GiB，executionStarted=false。Q8真实GPU不是BF16替身。 | 用户提供足够内存Mac/已有资源访问条件后，Lead在同一准确BF16权重运行；仅阻该精度GPU与对应冷读输出。 |
| I026/I027 CPython旧输入重打包命令 | 官方固定源码/full/install/配方、8依赖源码、构建指纹/743stdlib/MachO节对应已核；检查现有N13输入/旧来源与打包脚本，缺当时Codex输入strip/repackage的完整命令。已补当前准确notice，不能由同版本推断完全同字节。 | 取得原输入制作日志，或在另行审阅的准确重建范围内重建并比对；Lead技术材料。只阻该输入逐字节可重建证明，不等同当前运行失败。 |
| I013原18组8/9 | 已核创建时间不是入库时间、parents为空不等于无历史；冻结附件/参数新口语解释无新批准。不把旧草案整体实施。 | 用户/顾问决定“资产创建时间（本地时区）”“未记录直接来源资产”及冻结说明正文后，仅更新相应资源消费者；其余已批准英文不等待。 |
| I022/026/027/028/029/031发行外部条件 | 当前开发签名、零权重/资源门禁可亲跑；正式账号/适用证书、另一Mac、正式名称/自有代码许可、公开主体/邮箱URL与商店分发取舍未提供。无正式商品/真实付款/发布动作。 | 用户分别决定/提供；Lead仅执行依赖步骤。私库访问/可见性不在本轮变更范围。I030本地StoreKit有效历史沿用。 |
| I018与最终视觉/听感 | 外部背景染色用户暂缓；真实模型低步数链不证明质量，截图不证明连续流畅。 | 用户集中评估；不据源码/组件/签名替代接纳，不阻可独立工程。 |


<a id="2026-11-18-readme与i019回退保护"></a>
## 2026-11-18 README 与 I019 回退保护

起点 main/施工分支均 `e2432a08809915d2388f9a2e605ba00bb41cf89f`，原树串行接续；生产与普通候选保持 `d1a58d3e498b47f71da9b1696b850e07c4bd20e2` / `CurrentD/Nov17-Final-d1a58d3e/D.app`。不重建、不变更可见性、不退役包、不重跑模型。个人 scheme、当前/回退/具名对照与用户内容保护。N18=`D-Development/AgentTrials/D-UI-CONSOLIDATED-01/run-20261118-readme-retention`。

**工具修补。** `371f04f67ebe691bc400a99fb15114d326759031`：旧 current 提升 fallback 前验证真实 App 路径、Info、可执行文件、已有源码/资源/字节身份、签名。owned 记录按保存的构建身份核；旧手工 fallback 只核可得 Info/签名，不冒称历史字节完全重建，也不接管删除。缺失或改变时选已核 fallback，暂停退役；两者都失效时新候选仍可登记、fallback 为空并暂停退役。重复接纳继续保护，不靠尚未核的路径放行删除。旧实现两测试方法出现五失败，修后八方法通过（正常轮换/重复、missing/source/resource/executable 改变、手工回退、无效签名、均失效、忙对象和失败不推进等）。`retention-before.log` / `retention-after.log`；codesign/lsof 为替身，其余选择、JSON和临时文件删除真实执行。非实施者只读固定371差分，无新增阻断；没有证据推定此前现场误删。

**用户正文。** 直接重写 README：英文在前、中文完整对应、14个显式锚点，九图共用。遵循用户基础稿，实际入口修为“模型管理/下载管理器”；Quick MRT2仅文字、ACE纯音乐/歌词，参考音频在支持的节点工作流。运行原图的编辑副本与外部资产副本分开，低内存保留准确权重与同意。删除旧10月截图、Pitch含权重旧说法、长篇构建/内部测试正文；既有 Development/导航/模型矩阵链接保留。免费本体、预览无公开包、正式打赏未配置、自有代码许可证未定、公开Issues当前可用如实写，不新增UI语言资源或长期术语表。

**同版实图与动作。** 2026-11-18，同一正常签名 App d1a，PID74710（Nov17 19:05:40 JST启动）、window2711、1280×800pt、中文；macOS指定窗口原生截图，不裁改内容。原始 `captures/`、精选来源/字节摘要 `readme-captures.json` 留N18，Git只纳入README使用的九张PNG（1,674,259B）；历史证据图不删。演示项目由专属已保存QA内容独立复制，项目实例新身份；图像/视频/音频/聊天的原始输出不改。第一次完整复制预算发现QA目录124GB，写入前停止，改取本次必需的项目/工作流/实际媒体，未复制Tasks或模型，也不把选择性演示副本称完整备份恢复。

| README 图片 | 本轮实际内容/动作与边界 |
|---|---|
| `readme-chat.png` | 已保存Qwen3.5-9B真实回答；经实际版本菜单查看原始模型输出，人工版本保留；左栏当前文件授权不可用，未重新推理。 |
| `readme-image.png` | 已保存FLUX.2-dev BF16小船结果，512图；当前模型需准备，不称本轮生成。 |
| `readme-video.png` | 已保存LTX2.5-dev BF16红杯视频，真实播放器；当前模型需准备，未重新推理。 |
| `readme-audio.png` | ACE现有真实音频候选、描述/歌词与播放器；没有新增试听或模型质量验收结论。 |
| `readme-workflow.png` | 三个真实已接入操作：文字→FLUX.2→筛选容器，真实端口连线与底部运行条；普通演示图尚未执行。 |
| `readme-results.png` | 三个普通示例标题经实际数据输入→容器执行到人工等待，勾选一项，保存显示已保存，关闭并重新打开该子面板选择仍在；未调用模型、未点采用继续、未冷开App。最初自建夹具的列表结构不符已纠正，不记产品失败。 |
| `readme-models.png` | 窗口→模型管理，真实键入ace后现有模型状态、添加/下载入口；没有造下载历史或泄露位置详情。 |
| `readme-library.png` | 导入已保存小船图的原字节，查找/选中/详情/预览入口；独立演示库，没有用户私人素材。 |
| `readme-settings.png` | 普通设置分类与外观页，没有账户/付款测试页面。 |

**新增观察仅登记。** 节点下载按钮仍消费旧“登记”key、资料用途显示raw role归I013；长人工回答换短原始回答后旧滚动位置空区归I012观察，向上滚动可恢复，未归因旧事务挂起。本轮不修改UI/阅读机制。Viewer另外留存的局部缩放图及早期构图不选入README；不为图强改功能。

**文档验收。** 所有相对文件与锚点检查通过；GitHub Markdown API生成GFM HTML，本机Chrome以只读页面验证18处图片加载（两语各9）、全部锚点和无水平溢出，英文与中文阅读画面人工检查。预览只将API的user-content锚点前缀和图片路径映射为本地展示，README正文不变；不是HTML产品实现或原生证据。IAB不能连接本机地址、Chrome桥未提供，有限失败保留后用本机浏览器完成渲染；没有重复调用或改权限。渲染日志/图/链接报告留N18。英文/中文锚点实际click后分别回到相应标题（中文scrollY8957、标题top0.28125pt，英文scrollY40/top0）。headless深片段的两次截图为空，未计通过；中文同一GFM片段置顶后实图检查通过。普通App deep/strict签名、DSourceCommit、可执行摘要、桌面alias与原个人scheme摘要已核相同，`final-current-app-check.json`；最终完整交付SHA由N18/integration-final.json记录。

**最终非实施者复核。** 固定8d5只读核14锚点/18图引用与九张原图摘要、目视隐私和事实边界，发现“首次编辑副本”未限定运行期间；已按 `DWorkbench/Workflow/WorkflowController.swift:556–588` 的真实条件收紧中英文，不改变行为。其余无阻断；不代Lead亲跑Mac。

本轮完成后停在顾问审计与用户视觉接纳。I012/I017、模型/发行真实余项继续保持；没有新本人操作、正式付款、发布标签、上传、提审或部署。历史清理原始JSON不动；只显式暂存本轮README、九图、两个工具文件和三份现有状态文档。



### 2026-11-17 接续main：开发产物治理与明确另发打赏（固定候选已验；待顾问/用户接纳）

真实起点main/施工分支均8bef865e6bbaabd94a79ce418cb47195e1d3a37d，已包含前轮main快进；施工树不迁移。原普通781/PID49028已核已保存QA状态并正常Quit，最终d1a已通过桌面冷开74710，个人scheme在原根保持ca3635d8。一个Lead写工程/文档/Mac，只读角色固定快照检查。第二批清理执行及回收量见现有SSD调查§9，原始回执留同一受控run；27App/2540数据文件/8导出/3工作树已退役，原件/符号/当前/必要对照保全。

当前实现：正常构建容量预算、按工具链/配置/用途隔离缓存、同卷克隆/跨卷复制重检、明确验收后有限候选保留已定向复验；打赏旧未决与不可安全发起分开，新商品/价格/账户捕获确认、取消零新请求、一次确认一次派发，保留旧请求与真实验证结果，组件首轮33项中1项旧fixture缺ready前置，修正后通过；非实施者指出旧unknown未标明验证状态不安全，补守卫与反例后34通过。正式配置/真实支付不执行。最终正常App/Archive及桌面冷开已验，下列本地API与UI证据仍单独分级。

定向证据（N=`run-20261117-retirement-build-tips`）：

| 等级/范围 | 本轮实际结果与边界 |
|---|---|
| 工具 | `tool-regression-r3.log`54项通过；第一次TMP与第二次Python版本前置不符均保留。发布复制runner复核修正后`tool-review-fix-tests-r2.log`7项通过，覆盖真实子进程clone/完整fallback超时和drain；不弱化阶段取消。 |
| 资源 | 正式中英各5583键，无重复/集合/占位符差异；6对`tips.additional.*`逐字与批准稿核对。总键数不是全UI审计完成率。 |
| 组件 | `tip-review-fix.log`34项通过；取消、nonce一次消费、商品价格/账户代次过期、旧未知verification安全、重复交易、冷读、失败只保存。 |
| 本地StoreKit | `storekit-run-r2.log`Swift Testing实际2项通过：取消0新增purchase，确认1，两个attempt/两笔精确receipt及冷读不重购；写入失败0实际购买，修复后明确派发1。首次无括号筛选0项，不计通过；iOS模拟器版本警告未影响本机macOS两项。未重复25币种矩阵。 |
| 原生本地测试UI | d1a58d3e、PID71480/window2629、640×640内容区；实际按钮打开中文确认→暂不打赏→关闭父面板，平台交易/attempt仍1；英文打开确认→确认$50→Processing→Thank you与旧未确认并存→关闭，计数2。`panel-run.log`1实际用例通过，`panel-native-actions.json`记录路径。CUA初始绑定截图取到同PID主窗口，已按准确QA窗口Raise后截取，不改产品迎合工具。 |
| 同版画面 | `TIP-01-r1-local-confirm-zh.png`、`TIP-02-r1-local-confirm-en.png`、`TIP-03-r1-local-new-success-old-pending.png`已直接在会话展示；均真实App的本地StoreKit宿主，非普通发行App/正式收费，不用它证明正式账户或连续性能。 |
| 非实施者 | 固定6bb/d070/fdf/d1a只读审差分与原记录。两处有效发现修正；最后归档目标/缓存身份与截图测试增量无新阻断。未代Lead亲跑或称独立原生通过。 |


开发入口用法：沿用`build-development-app.py --prepared-resources --config … --run-root …`，本轮配置增加`buildCacheRoot`（普通App专属根）和`buildBudgetReference`（只读已有缓存的实测峰值参考）；可选`archivePath`以同一次Xcode archive产生普通签名App和完整Archive，generic macOS与arm64 build的缓存身份分开。回执记录容量构成、真实目标APFS容器、缓存owner/toolchain/config、copy方法与受控阶段退出。现有资源目录复用仍全量核manifest/输入字节，不能仅看名称。冷缓存预算为实测参考/已有缓存与源大小估算的较大值，另加资源暂存、发布副本、归档与符号；是前置保守预算，不保证编译器永不超出。

候选正常验收后才调用同一脚本`--accept-built-report … --retention-file CurrentD/retention.json`。该小回执保留current/fallback/protected具名反例，只有此前由该入口登记的owned App可退役；签名/身份变化或仍被打开即跳过，未知手工目录不纳入。构建失败不推进current、不删旧候选；App包独占发布，不覆盖运行包。桌面alias及用户保存/正常Quit仍由Lead明确完成；注册验收不代替原生验收。旧手工缓存/Archive符号与唯一输入不按年龄自动删，新工具链旧缓存另核用途。本轮不引入常驻清理器或新数据库。


### 最终普通包、容量与剩余

- 生产`d1a58d3e498b47f71da9b1696b850e07c4bd20e2`；CurrentD/Nov17-Final-d1a58d3e/D.app，与N/FinalArchive/D.xcarchive同一次正常Archive输出。566.372秒exit0；Release -O/WMO、Apple Development 3V4T79WLQS/hardened sandbox、无StoreKit测试标志/XCTest/默认诊断。资源5889c310…b0a514，产品输入0d13d3e5…932706，可执行SHA256 6ed00a359a1c98973f7a4893e45cf427aad87896c285902dadc071732ea5cfe6；两架构dSYM UUID精确匹配，Privacy及中英资源与源码相同。`normal-release/build-report.json`、`final-package-validation.json`。
- 正常App PID74582/window2676：旧B6–B8测试历史和空草稿恢复，帮助→支持开发者进入实际面板，正式商品/账户不可用如实显示；Reload不出现购买、不用本地价格。关闭面板→实际应用菜单Quit→PID消失；更新桌面alias后冷开74710/window2711（1280×800中文），同session/message ID、0.820512阅读位置与空草稿保持。`native-switch.json`、`final-runtime.json`；精确ID/滚动值是Lead本会话CUA前后实际读回，转记`native-observations.json`，不是独立自动比对；TIP-04/05/06均同版正常App真实图已展示。首次CUA绑定timeout，精确PID激活后绑定恢复，未归因为锁屏或改产品绕工具。无模型重跑/用户编辑/丢弃/强退。
- 真实构建入口按同容器预算20,422,733,022B，当时空闲386,815,713,280B；缓存12,174,809,229B参考＋暂存/复制后备/归档/符号各自计入。6.376秒同卷克隆发布成功。CurrentD/retention.json已用实际accept入口登记新current、781fallback及具名825/d4/5d保护；无已登记过期项故本次自动退役0，不凭manual旧目录数量删除。当前完整Archive为d1a；先前明确保护的781完整归档保留为本轮回退恢复材料，5d/825残余只称符号/历史资料。后续旧Archive、工具链缓存须在准确用途复核后定向退役，不能仅按日期自动删除。
- 清理分批净释放103.102GB，清理两端差99.469GB，最终构建/测试后同容器可用379.427GB；相对本轮清理起点净增89.573GB，差额包括本轮新测试/普通缓存及归档写入，不将目录计费冒充实测释放。`final-protection-capacity.json`再次核原受保护根、个人scheme和两份历史JSON保持；旧App和原始模型没有被覆盖。
- 实际未闭：I031仅顾问自己的私库D安装/非默认分支/固定文件/比较权限未证，Lead认证不足以替代，保留public。I030正式商品/账户/跨设备/真实付款未验，1024容量政策与旧无验证标记unknown继续保护；不造服务、不清旧请求。I012/I017与既有模型/发行/视觉接纳余项沿下文真实范围，不扩大本轮、不开B10。正常包商品不可用由正式配置条件解释，不写成支付成功。
- 最终仅显式提交5份相关记录；工作分支与已授权main正常FF接纳，完整读回记N/integration-final.json及CurrentD/receipt.json，包内源码仍d1a、不伪改文档SHA。旧main91bef备份与回退分支保留；无标签、上传、提审、发布、部署或真实收费。

## 2026-11-17 第一批空间清理执行完成

用户在深度盘点后明确批准第一批，其余留后续任务。从本地/远端`88ae60deb006bb9ae4857be791a305370f38650b`的准确清单，仅删除847个旧缓存根及27个D废纸篓包；874根全部核不存在、日志集合吻合、0失败。同容器15:26–15:31 JST可用35,664,257,024→290,076,708,864B，净增加254,412,451,840B；aroma同期不变。非实施者只读补核27包源码/配置/实际资源恢复依据；保留小回执、项目、运行时和全部原始证据，不承诺重建签名字节相同。当前781/桌面alias/运行PID49028及个人scheme未变，普通App deep/strict签名通过；未重建/操作UI/运行模型。其他批次、源码工作树、模型、备份、Steam及系统目录未动。详见[既有SSD记录](../investigations/20261113-SSD-CLEANUP/deep-audit-20261117.md)与[逐根回执](../investigations/20261113-SSD-CLEANUP/first-wave-result-20261117.json)。只提交去敏记录并推原分支；不以清理完成关闭产品余项，不自动启动下一批。

## 2026-11-17 外SSD深度只读盘点

用户要求调查构成、提出进一步清理方案并复盘空间工程问题；不等于再次批准删除。固定e765工程/781产品未变。全可读开发卷＋准确D废纸篓元数据、模型恢复关系、实际备份/Steam构成、构建复制链与容量缺口已核，非实施者只读复核。报告、清单及证据限制见[现有空间调查后继](../investigations/20261113-SSD-CLEANUP/deep-audit-20261117.md)；本轮未清理、迁移、改系统或实施产品治理。

## 2026-11-16 A–I续办最终固定开发交付（781c211d；待审计/用户接纳）

起点`7c16154aaaa6bb2deb7747659f70878975f0e008`，唯一工作树/分支未迁移；最终生产`781c211dbb2a1089bf1c2e10e754b453fc5ffbd3`。原4份未提交文档先备份后接续，个人scheme及main未改。上次停止的证据与责任见本页“已核停点”：11月13日真实ENOSPC后仍有小型原生工作，用户随后转为SSD盘点/清理；清理交付后未返回产品任务。未找到足以解释此后全包不能继续的外部阻塞，不能把工作组织停点包装成技术原因。

最终正常包`CurrentD/Nov16-Final-781c211d/D.app`已构建；Release -O/WMO、Apple Development 3V4T79WLQS、hardened sandbox、七引擎/零第三方权重、无XCTest/默认诊断。产品输入摘要`ab2ff8425f100d0f0be65fdaf4f4c4d478e7d3aac022a4c980e09bfd45b2da69`，资源`5889c310193efc11cdff5ac8d9e3a7a7fdf6cf5967e7e9537a6f004240b0a514`，可执行文件`6b8cd5aec9432ae3cb45d7613de2c63cf0845b8f5de10a570d1553a6f0ab365d`。隔离QA仅包身份/根签名不同，106个文件字节Mach-O区段相同；不将重签名差异隐去。

### 最后一个原生反例与修补

825真实生成前后模型库/Quick已就绪，未建立工作流安装绑定的目录卡却固定显示Not Prepared。781只修`SharedLibraryProjection`准确catalog fallback的就绪投影，并给该fallback保留进入配置的资格；并非把unavailable当ready。非实施者发现多副本未绑定时仍须允许进入准确副本选择，修补保留此路径；已有绑定不可用、unsupported/incompatible、非模型、过期卡片均继续拒绝。卡片解析/搜索取当前投影，不信旧捕获值。无轮询、查盘、加载模型、执行许可或保存身份变更。

- 旧实现真实RED：两方法20断言失败；修后UI报告29测试/2 suite、Workbench19测试/1 suite通过，其中原生树用例明确条件跳过，不算普通App。`A-catalog-readiness-before/after.log`；非实施者只读固定781差分与原始记录。
- 最终781普通QA PID45419冷开→原生播放器实际CG点播放：00:01/00:04可见红杯；图`N16-I01-r1`。并非重推理，也不把825冷开暂停黑屏图解释成播放器缺陷。模型卡真实滚入可见区后显示Available（图`N16-I02-r6`），BF16/未知参数量保持；r1/r2未露目标、r3–r5取景不完整，原图保留但不充最终就绪画面。
- 再关闭/打开/关闭模型选择页、Cmd-S/正常Quit45419并核PID消失；准确run逐字段、4个run的ID集合、资产版本/摘要不变，前后两个工作流绑定表均无该LTX身份，浏览没有改绑/新执行。重开未滚到下方LTX卡，不能把该次短AX树当第二次可见状态证据；第一次完整画面和组件缓存反例独立成立。`I-781-quit-and-no-bindings.json`。

### 最后同版原生、Archive及桌面入口

- 781独立合成副本从已保存Mixed项目的准确pre-adopt快照建立新instance920BA338…，不复位原项目、不删除其锁文件。48593由实际系统Open进入，按钮可见frame651.5/529/151.5×32，CG点击727.25/545、同PID AXScrollArea命中，创建唯一child DED32E2E…completed/stageBEED4888…finished；两项CPU下游继续，失败候选仍未采用，无新模型推理。保存/正常Quit48593→48871冷开实际Open，runs/决定/图按语义相同、Saved，再正常Quit；其后保存的Codable字典/Set顺序及revision变化已按真实类型归一核对，不称JSON字节全等；`I-781-container-mouse-result.json`、N16-I03-r1/r2（英文1280×800/100%，合成历史与真实CPU续跑分开）。这补齐旧825 AXWindow未投递的鼠标证据，不倒改旧失败。首次Open面板尚未ready时GoTo未生效，停止后按当前真实GoTo字段即时读回准确路径再打开；按钮同名2项也在发送前拒绝，改准确identifier+description后成功。
- 781 Archive567.884秒exit0；`H-Archive-781c211d/{receipt,validation}.json`，54,436文件/2,681归档成员零权重检查、七引擎、Privacy原字节、无测试残留、Apple Development/sandbox、双架构UUID与dSYM吻合。非实施者只读核实际产物，没有把开发签名升级为发行资格。
- QA正常退出后核无D实例，旧桌面alias/receipt与先前备份摘要仍一致，才更新到781新目录。实际从桌面入口冷开49028，22:29:01 JST、窗口2549/1280×800、准确源码/资源/路径/BID均核回；唯一实例。N16-I04-r1中文实图恢复旧B6–B8专属测试对话、空草稿，未编辑/保存/推理。旁白关、SCIM.ITABC及音量未改。包内delivery=781；后续文档完整提交另在远端及CurrentD/receipt读回，不篡改已签包。
- 私有图均已直接展示会话：I01真实LTX播放，I02-r6准确状态卡，I03-r2容器真实鼠标续跑完成，I04桌面正常包。截图不证明流畅度；历史图按旧生产版本保留，未充新包验证。

### 空间与保留边界

最后容器2,000,189,177,856B，可用43,344,941,056B；开发卷1,715,462,062,080B、aroma241,082,232,832B，内盘余13,670,846,464B。复用11月13日目录计费摘要：AgentTrials约2.300TB（大量APFS clone重复，非物理占用）、Models804.985GB、工作树21.509GB、BuildCaches11.665GB；CurrentD29.555GB为清理前历史值，不冒充当前值，旧TestKit已按上一授权清掉。aroma为备份卷未清；虚幻引擎实际在内盘`/Users/Shared/Epic Games/UE_5.8/Engine`。本轮没有全盘逐文件重新哈希或物理块归因。

只额外删除用户明确批准的新Q8测试副本，实际释放36.829GB；源与记录保留。当前App、两种必要构建产物、沿用的DD/资源缓存、反例候选和唯一原始trace/夹具继续保留。模型资源/执行包和开发缓存分开，非当前使用且可重建的历史物也不自动扩大本次清理授权。普通最终构建已完成；LTX2.3 BF16原件+独立副本约145GB峰值仍不满足。`I-final-space.json`及原`storage-audit/directory-summary.json`。

### A–I交付范围与证据等级

| 项 | 本轮结果 | 严格边界/原始入口（均在本run，历史另标） |
|---|---|---|
| A 文案/消费者 | 217已批位置保持；中英长移除确认、H3准确规格、空目录及恢复不匹配/多副本、Viewer上限、系统面板取消、帮助省略等实际入口补验；末段就绪显示反例已修 | 194正式资源+7说明视图+10帮助条件+6typed摘要不是217张原生截图；Viewer失效owner/source由实际组件guard验证。下方18条新文案候选只待审，未实装/翻译；罕见错误未穷举 |
| B 添加/准备/恢复 | 冷开准确库owner/就绪、下载与本地添加串行、取消/lease、精确prepared child写失败冷读重试；普通Q8完整36.83GB复制、关管理器后继续、保存/正常Quit/冷开 | SwiftF0真实399114B网络下载→自动添加沿用Nov13，本轮冷开节点就绪；SwiftF0断源/独立副本历史与Q8新证据分开。Q8未断源/GPU，已按单项许可删除本次测试副本；LTX2.3 BF16缺准确源及复制峰值空间 |
| C 可读性 | 声明式子面板从实际window继承弱画布owner；主面板/两级菜单中英操作，off/0.5/1与保存/正常Quit冷开 | d4正常包原生+23组件/2参数；后继未改此链按资源/源码沿用。像素差本身不是玻璃验收；I018桌面染色仍用户暂缓 |
| D 持久打赏 | 同host pending真实更新/落盘/finish；跨进程原始监听反例及第三host同笔history恢复、匿名保护、保存失败不重复购买 | 825本地StoreKit：跨host监听就绪后批准，5.282秒0yield但冻结后history有准确交易；exit65保留。不是正式账户/真实付款，也不能外推5秒以外或指定平台根因；1024容量/未知请求政策未擅改 |
| E I012 | 合格即时输入/滚动复现、控制页/目标页取证；最终捕到事件返回后的事务/布局不收敛 | 明确未修复。目标layout追踪设备不支持，受支持trace收尾ktrace失败/0表；前置sample仅聚合栈，首个失效属性未知。已授权恢复仅准确已保存QA；VO/输入法/音量恢复，不算正常Quit |
| F I017 | 5d隐藏Quick尺寸更新隔离，正常包六段同条件B/B→A/A→B/B实际resize，SCIM/Undo/跨模式/节点/画布回归 | B平均宽差9.90–11.53pt、A12.12–12.52pt，方向有限稳定；不是FPS/最终呈现，仍未达体验目标。旧无效Binding/cache撤回保留，不重跑 |
| G 原生/准确模型 | 27B原始BF16、H3 BF16、Dev BF16、LTX2.5 BF16均补完整普通App代表请求→输出/保存/正常Quit/冷开；混合容器准确选择/失败项禁用/脏标签关闭保护/两项CPU下游续跑/冷读 | 各固定版本/请求详见矩阵及下文，不声称所有模式/模型质量通过。825容器采用按钮两次CG资格失败后使用准确AXPress；781另在合格可见边界补真实CG鼠标通过，旧失败保留。4e命名checkbox保留业务绑定，Tab/Space只验证实际路径 |
| H 发行技术准备 | 九份固定依赖源码/bottle、四OpenSSL patch、FFmpeg/VMAF/x264、WASI五builtins闭包与native wheel对应源码补齐；Audio/Pitch签名沙盒父宿主实际导入；隐私七路径事实 | 精确Python3.12.14九月分发配方/来源、全部wheel可重现/传递编译依赖仍缺；不是许可/Store分发通过。最后781 Archive567.884秒exit0，五项身份/七引擎/零权重/无测试残留/严格签名/Privacy/双架构dSYM均通过，不用旧825替代 |
| I 固定交付 | 781正常Release/Archive、同版播放/就绪卡/无改绑/正常退出已验；桌面入口已更新并实际冷开PID49028，完整交付SHA由最后记录提交远端读回及CurrentD/receipt给出 | 开发签名≠商店安装；独立QA容器≠第二台Mac；本轮无正式商品/真实付款/上传/发布/部署 |

### 未闭合子项：原因、停点与最小下一动作

| 范围/准确位置 | 证据、已试方法、为什么现在不能安全关闭 | 下一最小动作/责任 |
|---|---|---|
| I012 `ChatWorkbenchView`阅读geometry/`ChatMessageTools`生命周期/原生SwiftUI宿主 | 825 down400真实scrollWheel后空闲、up400后observer/CA事务循环；getter及内部taskState setter是消费帧，不能定为触发源。旧edge/anchor/Binding/variant无效，公开trace无法收尾，聚合sample没有首失效时序；删task/阅读保护没有因果依据 | Lead从既有最小合成历史取得首个失效attribute及具体视图归属，或隔离公开SDK最小复现；无需用户排错，不重复同聚合采样 |
| I017 `RetainedContentHost`及父约束/提交 | 已保留有收益的隐藏Quick边界；六段几何跟随改善有限，未贯通最终呈现，不能将局部更新数当FPS。无新可判别假说时继续旧缓存实验无信息收益 | Lead仅沿可见宿主提交/呈现取得新判别证据再修；最终手感由用户接纳 |
| B LTX2.3 BF16 / Q8 `ModelLibrary.performLocalAddition` | BF16准确本地源缺、原件+独立副本约145GB峰值超现有空闲；不以Q8替代。Q8已复制冷开，但未执行断源/GPU且副本按用户许可删除 | Lead在准确资源及空间具备时只补此分支；需要新的空间处置由用户明确批准。本轮不恢复整个旧TestKit |
| H `H-audio-pitch-source-index`/发行来源表 | 九月解释器的原Codex Python3.12.14分发/源码/配方在有限现有根/相邻metadata中未找到；新版26.1111材料不能证明旧字节。已补固定wheel源、包内来源和签名变换，未完成全部历史可重现 | Lead取得当时发行方精确材料或可对应字节的构建来源；许可/分发取舍另由用户及专业审查，不用最新源码冒充 |
| I030 `TipStore`/本地StoreKit | 同host通过；跨host裸监听也未即时yield，历史准确恢复成立；未获正式账户/跨设备证据。未知请求再次购买与1024条容量政策待决定，不能猜清或重启绕过 | 用户/顾问决定最小政策；Lead在获准正式账户条件下核交付，维持当前保护；不新建服务器 |
| I024/I026–029 发行/外部条件 | 仅开发签名/本机独立容器，缺已获准Distribution身份/配置、另一真实Mac及正式主体/许可/地区/URL决定 | 本人只处理对应账号/法律/公开信息决定；Lead完成后续相应预检，当前不上传/提审/发布 |
| I013/I014/I018 文案/体验/玻璃外部背景 | 下方18项新措辞待审，未变成已批217；视觉/听感/流畅度不能用文件解码或组件替代；外部染色由用户暂缓 | 用户集中视觉/听感/手感及中文决定；顾问固定差分审计，不把全部工程归到人工待验 |


### 11月16日 LTX2.5普通825完整请求（已完成及冷读）

- 40067为准确`NormalQA16Final825/D.app`正常开发签名沙盒实例；现成LTX2.5 execution原目录经系统Open→直接原位添加，20文件70,937,200,161B（含D-VIDEO-PACK），revision e378b7e1…；未复制70GB或重新下载。模型库显示已添加/完整/原件位置，选用后Quick显示Model ready。
- 实际键入并提交704×480/97帧/24fps/30步/CFG3/STG1/seed42、negative空/无首帧、15GiB fixed+streamWeights；冻结草稿与真实request逐值核对，保持原BF16和既定低内存许可。run4566DBC2…已由真实Generate按钮提交，provider沿普通43200秒边界，不用15分钟短限或缩步数。N16-G18-r1为英文1280×800真实运行状态；尚不算输出/保存/冷开通过。后续结果在此段增补。
- 完整请求随后成功，provider自报9328.5秒，冻结run创建至发布资产9361.606秒（不同边界，均非UI性能/FPS）。输出资产929AA71A…/版本0DB12A6A…、239852B，SHA256 `dd9a05eb7a983050e3b38559e2242d559611cf84f2e1a09c50c8e57f8f7a81b3`；704×480/97帧/24fps、48kHz双声道，完整视频与音轨解码exit0，发布副本摘要相同，源20文件inode/大小/mtime不变。provider41021自然结束，无第二请求、缩步数或换精度。
- 正常Cmd-S/Quit40067消失→43274同825冷开，准确run逐字段、输出身份/摘要/运行数均保持，再正常Quit；不是新建对象冒充进程冷开。N16-G19-r1实际显示红杯视频，G20-r1冷开播放器当时黑屏，仅作为工作面恢复图，不将它冒称已看见冷开画面；最终候选补真实播放。均英文1280×800、内部棋盘背景。`G-LTX825-{completed,validation,normal-quit,cold-validation}.json`。首个验证脚本误读manifest.json而失败，修为真实project.json后再核；未改变产品或数据，不将失败步骤算通过。

### 11月16日 E最后转换期取证与H最终Archive（825）

- E安全页面控制可正常录制/导出，目标长代码开启公开layout选项却明确报`Cannot enable layout tracing on an unsupported device`，不归因为权限。改受支持选项，在tracing-ready后99.5ms即时核目标/CG所属并向下400px，动作在录制0.818–0.930s内；D持续100%单线程，record20s收尾仍`Failed stopping ktrace session`/exit2，causes、updates、time三表0行。旧失败不隐藏，不继续重采同通道。
- 进一步唯一一组前置`sample`、无Instruments并行：同825/1280×800/英文/45行合成历史，down400真实捕到`sendEvent→scrollWheel→HostingScrollView→NSScrollingAnimator`后恢复等待（4276中4263主线程样本mach_msg）；反向up400的sample开始确认比动作早163ms，4181主线程样本中3107位于RunLoop observer→beginTransaction→flushTransactions，另有CA提交/窗口layout/render→flush。采样为聚合树无逐样本时序；Python monotonic与Swift uptime原点不同，关联用两端epoch墙钟，未强行对齐。
- 新证据将已捕获挂起限定为事件分发返回后的事务/布局不收敛，削弱“只有Instruments导致”和“滚轮函数持续重入”；不能找到首个失效attribute。仅一帧`ChatWorkbenchView:1275→saveScrollState:1469→ChatReadingStateStore:319`在普通内存getter，无发布/I/O；另一State setter来自SwiftUI task内部，不能指定为D某个task。没有因果充分的安全局部修法；删阅读保存/task/hover或恢复旧anchor/variant/Binding均越过证据。Lead下一最小责任是取得具体视图失效属性，或从这一最小已保存复现隔离公开SDK例子；更多同类聚合sample不会补齐此信息。本轮有界取证结束，I012工程未完成，非等待用户排错。
- 两个已保存专属PID36621/39764正常Cmd-Q未结束；22份QA文件逐字节未变后，按持续许可只终止对应准确实例并冷开，未触碰普通D/未知进程；VO保持关闭、输入源与音量未改。N16-E10/E11是真实前后视野，不证明缺陷修复。`E-target-825-r2-*`、`E-transition-825-{sample,reverse-*}`含完整动作与恢复记录，非实施者独立复核。
- H同825正常Archive实际502.902秒成功；签后五项身份与普通包相同，7引擎/零权重/无测试残留、Apple Development 3V4T79WLQS/hardened sandbox、Privacy原字节、arm64/x86_64与dSYM UUID均通过。`H-Archive-825de3f8/{receipt,validation}.json`。这不是Store分发/安装、正式许可或普通App真实模型通过。


### 11月16日 825容器实际选择、关闭保护及续跑

- 普通825隔离QA（仅包身份与根签名不同，106文件字节Mach-O区段一致）实际将两项有效候选读为有名称的AXCheckBox/value=1，失败项value=0/disabled；物理点击失败项未改变选择。现有AXSelected原本存在，本次只补有名称的选择语义，不新增业务状态。系统Tab实际落到资产拖动项，Space打开其只读Viewer、不采用；未把AXFocus返回0冒称已落到指定第三项，也不宣称所有Tab路径通过。
- 实际容器设置中切自动保存、物理输入尚未加入的标签；Esc和×均触发未保存门禁，Keep Editing保留输入，Close Without Saving未写规则。N16-G16-r1英文1280×800/100%，内部棋盘背景/合成项目。没有绕过保存门禁或操作用户项目。
- 正常Cmd-S/Quit35945消失→36621冷开，通过真实系统Open重开Mixed项目，两个选择仍在；N16-G17-r1。底部按钮两次坐标资格返回AXWindow，均未发送鼠标事件；随后准确按钮AXPress执行采用续跑，不能称该按钮CG鼠标已通过。
- 原父run2D627D70…/图像partial前缀保持，决定只采用D4ED9E1B…与0B974E4B…，失败3A456577…未进入；新child6CD25515…completed，stage16072E36…finished，两个Map项各CPU-CoreGraphics缩放/PNG转换，新四资产。旧图像/文字冻结记录除继承的新stepID外相同，无新增模型执行。历史父run仍waiting但旧stage已finished，当前活动摘要不再显示未处理关卡。非实施者对前后快照独立核对；这不是新模型生成。`G-final825-{before,after}-adopt-snapshot.json`及原生动作/冷读记录。


### 11月16日 D 原始跨host监听对照（825de3f8，仅本地StoreKit）

- 新独立session93AA497E…，Release测试宏已从实际D编译命令核实，全局TipStore空IDs早退。测试宿主不嵌普通包DSourceCommit字段，因此不伪称包内源码读回；r1固定4e普通消费者、r2仅DTests差分至825de3f8，成功构建日志、测试模块摘要和bundle `first-test.D.storekitlocal.D`共同确定对象。最初身份脚本对此缺字段拒绝、未运行购买；改为准确测试产物证据后执行，不向普通包放松门禁。
- 34807只创建一个本地pending请求并落盘后退出；34836核同bundle/精确attempt/保存scope/已验证同账户/准确平台pending后，只建立原始Transaction.updates监听，不构造D消费者/不读取历史。监听就绪1.026秒后批准，5.282秒窗口events=[]、拒收/未验证0；窗口冻结后Transaction.all有准确交易。自动监听断言失败（exit65）如实保留，不能以历史成功覆盖。
- 第三host34860使用同checkpoint从已批准历史恢复，单笔journal/finish成立、不再次购买；匿名pending仍保留且canPurchase=false。准备/恢复exit0，原始观察失败。反证支持“本地跨host即时交付缺口在D消费者之外也存在”，不指定Apple根因、正式沙盒结果或五秒外结论；已有同host真实即时更新成功沿用。普通App启动/开面板/重激活有限history恢复已实现，无需轮询、猜清请求或新服务。
- 非实施者只读提出同账户准入与拒收计数命名，两项在825补入再构建。`D-raw-{1,2,3}.log/.xcresult`、`D-raw-host-identity.json`及`D-raw-stages-result.json`；测试诊断不默认进入普通App。未知请求再次打赏政策与1024容量归档仍待决定，未借局部工具缺口停止其他工程。

### 11月16日 af7 Dev与系统面板／帮助补验

- af7普通App使用既有准确Dev revision26afe3a78bb242c0a8bb181dcc8937bb16e5c66c、32文件112.823GB原位资源；512²/50步/CFG4/seed42/无参考图、明确15GiB分层。run D2C8375E…完整完成，PNG资产4D470BC7…/版本BD5475E9…，419244B、512²/sRGB；SHA256 `8129bb869bfb4415145913427ad1f934a7c4f11f027806fc2b705e98267f8182`，完整解码通过。创建请求至资产发布2679.195秒，不是纯推理计时/FPS。
- 保存→正常Quit29348消失→32752冷开，同一冻结run及输出身份/版本/摘要保持、无新尝试。Quick全文件在完成快照到Cmd-S/冷读间摘要不同，未将整份字节一致写为通过；精确运行与内容核对独立成立。N16-G10/G11/G12为运行、完成、冷开的真实普通图，中文1280×800/100%，不是通用画质接纳。`G-Dev-{start,completed,cold,image-validation,cold-validation}.json`。
- 同版Mixed合成项目实际从项目文件子面板打开系统恢复Open和创建备份Save，Esc分别只取消系统面板，父面板继续存在，未触发恢复/备份写入；随后明确关闭父面板。帮助HAND正常中英显示用途/对象、不显示已移除的条件；READABILITY仍保留条件，未扩改其待审文字。N16-A09-r1/r2同版中英实图，`A-G-help-panel-cancel.json`，不冒称全部帮助项或文件操作已执行。
- 容器实际基线已能读到选中项AXSelected=1，但三个选择按钮均只称“勾选此项”，缺当前资产名。4e0dfa67只为现有选择按钮增加命名checkbox表示、复用原绑定与禁用守卫；非实施者只读无业务身份阻断；后续825正常包验证见本页最新增量。未把原基线改写为没有任何选中状态。

### 11月16日最终af7普通包的A补验（正在续办）

- 正常生产`af7aba358c9c47fe80f281a8fb7bbbd4203bad95`，独立`CurrentD/Nov16-Final-af7aba35/D.app`。Release/Apple Development/七引擎/零权重门禁完成；隔离`NormalQA16Closeout/D.app`只改包身份和根签名，106个文件字节Mach-O区段相同。未切桌面、未完成最终Archive，不能提前称整个收口完成。
- c6c规格消费者与af7真实Viewer准入反例通过6方法/7参数（`A-model-and-viewer-tests.log`）；非实施者只读无阻断。普通af7已核H3管理行、详情及Quick均33B生成主干/BF16，N16-A05-r1英文1280×800，非新事实推算。
- 普通af7经实际查看器按钮连续打开到4个，第5次显示已批准上限摘要；关闭1个后数量3，再打开回4，最后逐个正常关闭。N16-A07-r1中文1280×800。对象为专属音高元数据夹具，不冒称音频渲染/GPU。owner/source失效两个分支通过实际无owner和关闭source的组件guard，未注入预设错误；普通UI已有门禁不安全绕过，仍非该两异常的普通App画面。
- 两份恢复夹具初次因catalogID含空格被合法模型身份校验拒绝，未进入目标分支。保留r1，另生成合法ID的r2，不改产品/项目原字节或故意错误摘要。af7真实系统选择器→唯一新目标→恢复：mismatch中文、ambiguous英文均项目成功保留，模型分别显示批准的typed摘要、添加禁用，原诊断保留。新instance分别73AF2324…/56B8D218…，当前Pitch项目未切换或重写。N16-A06-r4、A08-r1为滚到实际结果后的同版画面；A06-r1/r2是前置失败、r3尚未滚到摘要，不冒称可见摘要通过。`A-typed-fixtures-r2.json/A-restored-projects-final.json`。
- 其余未改动组件/实际网络/输入保护按精确证据版本沿用；Dev普通App已完成（见上），LTX2.5仍待串行执行，H3和27B已完成结果详见下文。未增加新文案/下载模型/清理范围。


### 11月16日 H3完成、A原生补验及规格遗漏

- cd5普通H3 run673F79C3…真实完成，原144GB BF16路径/固定50步和显式streaming不变；512²22帧、32kHz双声道，124,883B MP4完整视频/音轨解码通过。模型进程正常结束；保存、正常Cmd-Q26354消失后27319冷开，run/资产版本/输出摘要逐一相同，未重推理。N16-G09-r1直接展示真实产物，非夹具。用户听感/画质仍待接纳。
- A同cd5实际经系统文件面板选专属空目录，中文/英文均显示已批准的noSupportedModel摘要和可展开原诊断；N16-A04-r1为英文1280×800。切设置会关闭当前添加表单，因此英文是同一空目录再次选择，不冒称原表单一直保留；稳定原因随语言投影仍有原组件证据。
- 普通管理列表H3两规格误报“未记录”，同一Quick有33B/BF16。只读定位到ModelLibraryView与ModelAcquisitionInformation重复旧名称匹配，H3 repository与descriptor的FL2VA身份不同；实际已有精确revision规格。当前局部修补统一operation+identity的固定route，再核revision；未知/不一致仍nil，无workflow字段沿用旧精确映射。不据144GB或名称推算参数，不改库存/运行。定向测试和修后原生正在补齐。

### 11月16日16:10 当前执行增量

- cd5正常Release完成，源/包/资源/签名/七引擎/零权重及无XCTest残留已核，非实施者只读确认。独立普通QA副本106个文件字节Mach-O区段一致。N16-G08-r1已直接展示中文1280×800全景，H3顶部与卡片名称一致。
- 同一H3准确参数新run673F79C3…已跨过旧`bookmark is stale`失败并启动原生H3；尚在运行，不算完整生成。旧13D10A64失败与r1/r2无效probe保留。新编译AX辅助程序未获信任的前置失败后，使用既有已授权Swift宿主，未改系统权限。
- 用户明确批准删除本轮已验Q8副本。仅删除`ManagedModels/.d-model-library/Installations/D029FD05-6EC2-4A54-92BC-736ACC720FB8`，删除前无D实例/打开文件；27个原文件inode与大小保持，证据/索引保留。可用26.09→62.92GB，差36.829GB。该副本此后不可运行；已有冷开证据对应删除前。此前可用空间已经自行回升，未声称由本次清理之外动作释放。原始`B-Q8-approved-cleanup.json`。

### 11月16日 G：普通H3准入反例与局部修补中

- 正常5d经当前系统文件面板选择保留的H3原始BF16执行包，完成完整校验/添加及用于当前Quick。真实物理录入并从持久Quick草稿读回512²/22帧/24fps/50步/CFG1/seed42/fixed streaming/15GiB，未使用AXValue仅显示的值。run13D10A64…在provider文件访问阶段exit2：`bookmark is stale`，模型未加载，失败记录保留，未重复发起重推理。
- `ExternalVideoProcess`原样序列化环境，遗漏其他provider已有`LocalProviderProcess.childEnvironment`。有界签名沙盒宿主使用同版本完整解释器、原`d_audio_access`和原ExternalVideoProcess，同批自有空目录fresh书签，父解析均非stale/samePath；A1/A2现有环境均两grant stale，B仅保留父已存在且等于NSHomeDirectory的CFFIXED_USER_HOME，两grant准确解析/可读且drain。`G-access-probe-r3.log`支持有限因果修补，不冒称原H3目录或推理通过。r1签名资格失误、r2父解析误用security-scope选项导致Code259/空grant均无效保留；原书签字节不进回执。
- cd5c7d77只复用现成容器上下文白名单，不合成home、不继承全环境、不放宽stale/路径/权限检查，不改取消和drain。ExternalVideoProcessTests 8项通过（含实际spawn环境/取消/超时/drain），非实施者只读无阻断。普通App跨过准入及完整生成仍须修正包复验。
- 同场景顶部错误“指定模型未准备”由旧kind:revision猜法无法匹配video:profile@revision；实际Quick owner正确，未按错误假说改owner。a4747b08只让标题复用卡片准确route/目录本地化，保留库存与就绪独立。真实目录全项/unknown/非模型operation定向测试通过，非实施者只读无阻断；普通H3修后实图待补。


### 11月16日 B/A：真实Q8独立副本与双语移除确认

- 正常5d在新隔离身份`first-test.D.preview.q8copy20261116`和空专属库中，从保留的准确LTX2.3 Q8/Gemma3 Q4执行包选择“复制到模型库”。真实普通复制27个必要文件36,826,797,244B；不是clone/hardlink/symlink。源29项inode/大小/mtime不变，副本27项新inode、完整闭包/无额外项。准备包身份revision6671a757…不变，不以Q8代替BF16。
- 复制约9.89GB时实际关闭本地添加表单及管理器，后台继续到完成；重新打开看到managed child `D029FD05…`已添加/完整。PID20603正常退出→20884冷开同一child、唯一副本/原位未添加记录均保持；20884再正常Quit消失。没有重新复制/生成，Q8源未断开，不能将既有SwiftF0专属源隔离证据改称本次36GB副本断盘实测。
- A普通界面：同一5d在1080×612pt中文和英文分别实际打开“更多→将模型移除出可选列表”及确认，长按钮/完整后果可见，选择“保留/Keep”后记录未变。图N16-A01-r1菜单、A02-r1中文确认、A03-r1英文确认；本次不删除模型。冷读原生显示校验完整、prepared copy与36.83GB，精确文件/身份与状态见`B-Q8-complete-before-cold.json`、`B-Q8-cold-final.json`。
- 本次Q8验证已占用真实独立文件36.83GB，15:31外盘余3.287GB。保留该已添加副本，不扩清理。两次收据脚本读取错误字段发生在只读核验，未启动后续App；修为真实嵌套record/availability后完成读回，不作为产品失败或成功。


### 11月16日 G：27B普通App真实完成与冷开

- 5d正常隔离App经严格QA副本完成真实执行，不修改产品准入。准确原始BF16、revision1d4bf0f2…、输入上限1024/输出256、temperature0/topP0.95、seed42、thinking off、自动策略/15GiB。数值最初仅AXValue改变显示、未提交的资格失败已识别；停止尚未推理的请求，改用可见字段物理点击/键入/Tab，再核真实冻结参数，未把错误条件混入通过证据。
- 实际低内存确认显示同一权重分层加载，remember=false，CGEvent只允许本次。请求BD95666E…的execution record为allowOnce/executionStarted/completed，90 prompt tokens、10 generation tokens、MLX峰值6,047,113,946B；不是整机内存/FPS。原始输出及response均为合法JSON `{"answer":42,"ok":true}`，finishReason stop/cause completed。
- 普通App实际保存；PID15456正常Cmd-Q消失→PID17751同包冷开，准确session/attempt/output不变、quick-chat.json SHA256仍1c0501ff…2a8bf，没有新attempt或再次推理；实际画面显示同一回答。冷开首屏的模型准备状态待核验与已保存输出分开，不据此称重推理通过。17751再正常Quit，未强退。
- 图N16-G05-r1为低内存确认，G06-r1为完成，G07-r1为冷开；中文1080×612，D内部棋盘测试背景。正文渲染显示圆引号，保存的rawText/response仍ASCII JSON。私有`G-27B-request-before-consent.json`、`G-27B-completed-before-cold.json`、`G-27B-cold-disk.json`、`G-27B-cold-native.txt`。
- 原始目录准入失败与第一次明确停止的QA记录继续保留；这条完整执行使用显式QA独立副本，不冒充原带下载缓存/来源记录目录可原位运行。其他准确大模型继续；本地Archive已完成，见发行材料11月16日增量，未整体交审。

### 11月16日准确27B准入反例（普通App，未冒称推理通过）

- 5d正常隔离App先实际选27B BF16、添加已有原目录，31项清单文件检查后库存显示已登记/已校验；用于当前Quick后，执行准入明确拒绝“文字模型目录仅允许预定义的普通文件”。没有加载模型或生成内容。源目录额外存在下载缓存和开发来源记录，权重未损坏。
- 只读复核确认库存与执行契约不同：`ModelLibraryTypes`区分文件可用与执行ready；`externalVerificationIgnoresUnrelatedContent`刻意允许库存源目录的无关项，`TextModelProfiles`执行目录更严格。不能为取得验收结果放宽执行校验或全局收紧其他模型的来源目录。
- 本轮按冻结manifest在同一APFS卷建立专属严格QA副本：31个普通文件、55,586,113,293逻辑字节，逐文件clonefile且无普通复制回退、无hardlink/symlink；源inode/大小/mtime未变，QA inode独立。来源回执置目录外。普通App已选择这份副本并发起添加；结果继续核。此证据不算原始带额外项目录的原位执行成功。
- 私有证据：本run `G-Qwen27B-Strict-QA-receipt.json`，正常进程与失败消息留在专属QA记录；不把AXPress返回0当作成功选用，后续以真实准入、输出和冷读确认。

### 11月16日普通5d组合验收增量（仍在施工）

- 正常Release `5d8ced39bffea72f22ec2390795e22ba3ab17e83`已构建为`CurrentD/Nov16-Resize-5d8ced39/D.app`；首次因旧受控DTests产物被门禁拒绝，两个已知产物移至本run隔离保留后，重新正常构建/签名/七引擎/零权重/测试残留门禁通过，未从最终签名包拔文件交付。独立QA副本仅bundle身份和根签名不同，106个Mach-O文件区段一致。
- F普通包B/B→A/A→B/B，A为d4、B为5d，1080×612中文同Fields四节点/背景/面板/100%及Quick预热；每段241真实边缘拖动。B宽度平均几何误差11.53/9.98/10.64/9.90pt，A12.52/12.12pt；P95 B16/14/14/12、A16/16。回到B保持改善方向；几何不是呈现FPS，仍有迟滞，I017不关闭。前述诊断inclusive耗时不能当普通包CPU时间。原始`F-normal-geometry-summary.json`及6段输入。
- 同5d亲跑Quick→Canvas调整宽度→Quick，原草稿追加英文后Undo/Redo并恢复；SCIM物理nihao显示组字，Space提交你好，再切页/resize/返回Undo恢复原草稿；未发送/推理，输入源未改。`N16-F01-r1`为1080×612全景、`N16-F02-r1-ime`为1280×800真实组字。61事件节点拖动只有目标移动60/30pt；手形空白拖动所有节点同移，指针空白不平移；现有节点撤销快捷键为Cmd-Option-Z（Cmd-Z保留文本），实测撤回节点移动。实际30正/30反滚轮放缩、两栏收放完成，侧栏不推动节点；这些为行为/几何冒烟，不声明四动作新性能达标。
- B同一SwiftF0既有实际下载项目在5d直接打开即显示节点BB153…模型已就绪且已保存；正常Quit15034消失→新PID15456重开同项目仍一致，无需进入管理器。网络下载沿用Nov13精确记录，未重下。
- H直接终端启动两包内Python均exit133、libsecinit sandbox继承在Python前拒绝，保留前置失败。复用已有F28签名沙盒父宿主模式，最终包Audio/Pitch字节不改，顺序实际导入全部四个Audio provider、numpy/mlx/sentencepiece、13个vendor校验，以及独立Pitch provider/numpy/onnxruntime和包内SwiftF0类；两者exit0。`H-sandbox-import-result/identity.json`。不是模型推理，也不是普通D沙盒任务执行。
- G27B原BF16源在普通App按精确文件校验加入成功；实际用于/发送被执行器拒绝，原诊断“文字模型目录仅允许预定义的普通文件”。源含31个正确manifest文件及两个额外开发项`.cache`、`D-DEVELOPMENT-PROVENANCE.json`；未修改/清理原件，未用Q4替代，正在核现有严格运行输入及两层校验契约，不能把已添加写成可运行。

### 11月16日 E 单因素结论与 F 产品检查点（5d8ced39，普通包尚待复验）

- E跳过variant生命周期写入的单因素失败：准确PID11303/37a诊断Release，日志armed后所有尝试均skipped=true、无返焦token，真实scrollUp400后仍约99% CPU/事务持续。绕过已撤净，无E产品修补。独立复核找到旧8dc3a22已将候选keyboard/AX/menu状态完全隔离而真实VO-F仍失败、403fed4撤回，因此不再把variant+action当新实验。
- 最后一次现有SwiftUI Instruments来源记录（PID13168、20s）覆盖真实滚动：start 14:04:21.038、scroll interacting约14:04:35；工具结束报`Failed stopping ktrace session`、退出2。导出swiftui-full-causes、swiftui-updates均0行，未得到起始attribute/事务所有者；不把空表当D没有更新。真实OS26.6.2(25G83)/Xcode Instruments27.2(27B52)，原trace/TOC含环境信息仅受控本地、不提交。测试实例项目逐字节未变；先正常退出不完成，按持续授权仅恢复此已核QA。没有反复采同一失败条件。
- 同trace只读复核进一步确认：不只是SwiftUI两表空，time-profile/time-sample及10个kdebug原始store亦仅初始化载荷、无事件索引；tick/SystemCPUUsage有内容。动作在窗内，导出run/schema无过滤错误，不能只解释为D事务未结束。模板为Deferred、Layout Updates未包含；它不解释底层流也空。旧TimeProfiler有效不代表SwiftUI来源通道合格。下一次仅先在安全页面验证单次已完成侧栏动作的采集/停止及原始行，资格不成立就停止该通道，不再对挂起空采样。
- E具体未闭：ChatWorkbenchView的phase/geometry/visibleMessageID与ChatMessageTools的生命周期之后，SwiftUI `GraphHost.flushTransactions/SizeFittingState/LazyLayout/Focus`仍循环；已观测D回调不提供初始事务来源。返焦guard未通过、跳过variant写入仍挂、旧候选焦点隔离仍挂；据现有证据不能选择可靠局部修法，不能靠更换renderer/ID/焦点或关闭辅助功能掩盖。下一最小动作由Lead恢复现有SwiftUI来源采集条件后，用这一已合格VO-off反例取得首个循环的源attribute；若公开工具仍不可观测，提供最小复现给SDK调查。E保持工程未完成，非“待用户排错”，不阻塞其他项。
- F产品5d8ced39只给Quick根opt-in几何壳：隐藏页保留非零尺寸，每次root/environment仍更新；真正异步unhide前同步最新bounds，显示后正常跟随，编辑器不重建，不加缓存/计时器。非实施者核实际patch与因果记录未发现阻断；普通包仍需复验，I017不关闭。
- F定向4方法/6参数通过：隐藏尺寸、延迟显示前新尺寸、同一NSTextView与Undo、快速隐藏/显示/失效、组字/门禁和默认未启用路径。一次较宽59方法组中同4方法通过，但原生关键窗口前置失败1、未配置媒体fixture目录2失败；保留`F-retained-tests.log`，不改产品/删断言让该组伪通过。随后只跑直接受影响4方法`F-retained-targeted.log`通过；其余无关媒体历史证据沿用。
- B历史核收：Nov13普通8b新SwiftF0任务AD39…399114B、attempt1→register→resource6F4F…，正常退出33569→33887冷开同ID/完整字节/无重复任务，实际已选节点BB153…；这条网络链不重下。旧QB08/QB09同时暴露owner/cold-readiness消费者缺陷，本轮510已修，最终包仅复验该同对象的显示/绑定。下载中关闭管理器未验，不由完成后的关闭补称。

### 11月16日 C/E/F 有界原生增量（37a + 明示诊断，尚非最终交付）

- C修后真实两级菜单draw：parent 220×76、child 220×44，所属画布1280×800；sameWindow=true、sourceImage=true，分别产生2/1片局部补层，实际screen draw。读取中途NSLog缓冲造成JSON尾部截断，正常Quit后22行完整，不能当产品缺陷。on/off截图差小但非零；正常d4中英操作与此绘制证据互补，诊断图不是普通包最终图。
- E同一45行专属历史、1280×800、VO关闭，实际scrollUp400进入D后挂起。第一组标记API调用编译失败，不用其无回调推论；修正后先确认mark再送事件，得到interacting、geometry、visible row与两轮tools appear/disappear。所有return-request token=false，在guard即返回，未发生返焦操作；最后回调后约0.72s开始短sample，主线程持续flushTransactions。只能确认真实事务挂起，不能按栈占比指认初始触发源。限量日志前8及128/512策略不代表实际geometry≤8。两个已保存专属QA均先正常terminate未结束，再依持续授权精确恢复，项目字节不变；这不算正常Quit通过。现只验证armed且无真实返焦token时跳过variant生命周期写入的新单因素，失败不叠实验。
- F 1080×612中文、Fields四节点、100%、左栏开/右栏关、D棋盘背景、readability off，241个原生边缘拖动事件/段、同包同wrapper，仅B保持隐藏Quick子host尺寸。A1/A2同进程访问过设置，计数/耗时明显不同，**不作为干净单因素耗时基线**；B1/B2与重启后同访问条件A3/A4比较：隐藏Quick尺寸变更从61/63次降0；inclusive宿主layout累计1579.8/1575.5ms 对1948.8/1963.1ms（嵌套累计，非独占CPU）；CGWindow宽度平均偏离输入位置10.86/11.16pt 对12.57/12.47pt，P95 14 对18/16。241事件均保留，投递迟延相近；几何与layout不是呈现FPS，尚不能称resize达到用户目标。B返回Quick时尺寸同步，正常Quit两次均结束。
- 原始入口：`C-fixed-probe.log/C-fixed-probe-extracted.json`、`E-scroll-callback-r2.sample.txt/E-callback-probe-r2.log`、`F-diagnostic-geometry-summary.json/F-{A1,A3,B}.log`；6文件诊断第一组按备份字节撤净。单因素后续与正式修补需分开记录，原旧实验失败不改写。

### 11月16日 D 持久化验证增量（37a59b9f，尚非最终交付）

- 本地StoreKit、正常优化测试宿主，未用正式账户/商品/付款。固定精确pending申请：prepare PID6549→recover PID6570→history冷开PID6692；新同宿主对照PID7407。原始日志只留本run，正式产品未保留诊断。
- 跨宿主审批前即时核对同一测试transaction仍为deferred/pending；listener已进入await，批准后5.32s未yield，未进入D的receive/保存。之后独立历史枚举见同交易purchased且验证通过，但不倒写为自动成功。监听结束发生在失败收尾，不能据此推断期间早退。
- 随后真正新进程通过启动history恢复精确已验证记录；无未完成交易。此host未观测finish调用，不声称它重新finish。匿名pending仍无准确关联，保持原请求与禁止重复购买。
- 同宿主对照只创建一笔本地pending：审批后约0.593s进入listener，随后verified→凭据→journal→finish；冻结结果在Transaction.all前，1条精确记录且原匿名请求未被猜清。测试通过。与上一失败的差别是平台请求的创建/批准是否跨host；证据不足以归因SDK缺陷，也不支持修改D付款保护或添加轮询。
- 非实施者只读链路/原始日志复核一致。≤64事件临时诊断已按保存字节撤净；新增正式回归只保留显式环境启用的一组同宿主反例，不扩25币种矩阵。具体原始入口：`run-20261116-resume-closeout/D-pending-{prepare,recover,refresh,same-host}.log`。1024请求容量及未知请求新购买决策继续按既有I030待决。

## 2026-11-16 续办：已核停点，继续工程（进行中）

实际起点/远端`7c16154aaaa6bb2deb7747659f70878975f0e008`，产品仍`8b41882a`；原4份dirty文档精确备份后接续，不以旧正文否定已实现217处。当前无运行D；CUA库存连接正常。开发卷/备份卷共享容器可用56.20GB，低于11月13日72.39GB历史点；不扩大清理。

停止原因：原始`filesystem-block.json`记录11月13日02:12约21MB可用和实际ENOSPC（截图/回执/缓存操作）；03:18恢复点仍标工程未完成。其后已有小型普通App下载、恢复、typed/两关卡保存冷开证据；用户再将当时任务转为只读盘点及获准清理，7c提交仅清理记录，结束后没有回到产品收口。未发现证明清理后整包仍不可继续的外部条件；材料核查、已有小场景与确定缺陷仍须继续，不能用清理交付替代本任务完成。历史原因只据现存日志，不推测其他会话/工具硬限制。

本轮证据根`run-20261116-resume-closeout`；先补已证模型owner/冷开就绪、batch冷读误报dirty、人工关卡旧waiting状态，再按A–I继续；旧失败预算不刷新，用户决定仅阻塞直接依赖项。桌面仍a9，普通新8b尚未接纳，不把旧桌面当新包证据。未提交收口文档和个人scheme保持；唯一Lead写入/Mac，三路固定7c只读复核。此段不是最终回执。

### 11月16日已落地增量（进行中，非最终验收）

- `510215d9`：冷开读取准确graph模型就绪；Quick/Canvas各用自己的库owner；完成批次冷开不误写dirty；人工决定完成仅结算相同run/call/step/node的旧waiting，不覆盖releasing。旧失败及修后定向记录见本run `batch-cold-before/ownership-cold-after/container-after-r2/r3`。
- `380d874b`：正常诊断App两级菜单真实绘制中owner缺失，非opacity猜测。共享声明式Marker从其实际window取得弱画布owner，旧缺失/foreign继承反例失败→修后通过；23子面板/路由/视觉组件通过。只读复核建议的重复环境更新及编辑器身份已补，2参数通过；菜单/命中/关闭命令未改。
- `475cf9a1`：prepared-local副本最终registration.beforeWrite故障一次，完整唯一child未登记、lease0；owner释放后冷开，重试ID与完整文件闭包不变。保留原CancellationError反例，两参数通过。第一次测试未释放旧owner而遇busy是测试前置失败，修正后通过；不是崩溃/断电或大权重验证。
- `d4ebddb1/cf29f3bd`：本地StoreKit每次审批前核相同测试ID/deferred/pending；自动账本快照必须在Transaction.all之前冻结。后续历史同步不能使自动路径伪通过。平台本轮验证进行中。
- 普通510包（独立包身份、106个Mach-O数据区段相等）N16-G01/G02/G03：合成finished批次冷读已保存、mixed失败选项disabled/正常项可选、保存退出→新PID冷读selection1；pitch reference只读查看不伪造文本。PID97570→正常退出→97945→正常退出；模型GPU未运行。
- 正常d4包N16-C01-r1/r2、C02/C03/C04：1280×800pt/100%、专属棋盘背景，中英真实设置/一级/子菜单，off/0.5/1读回，CGEvent命中确属PID5472；首r1预览触发器屏外，r2滚入可见区后再测。像素差不能单独证明补层有效，修后draw归属核对仍继续。正常Quit5472消失；桌面仍a9未切最终。
- 模型目录设置打开的是Locate Existing Library，当前QA根在内盘；已取消而未误将空新目录当原库。真Q8副本使用另一个专属库，避免改变已验证旧QA记录。原件/普通D不动。

阶段正常候选`CurrentD/Nov16-Visual-d4ebddb1/D.app`；完整源`d4ebddb1949dd0580ae79eaf550c910f89e95891`，源/资源/签名门禁通过，运行不是XCTest。单次构建先因未提交DTests拒绝、后因输出父目录缺失拒绝；均未绕过门禁，提交对应测试及创建明确新目录后正常构建。当前平台探针不混入该普通包，最终交付另固定。

## 2026-11-13 完整合并包施工与分级证据

本节承接用户11月12日完整任务，替代未转交11月10日包；不是B10。实际起点/fetch远端`f7977b8ed385e7c36bf13e9b8f24af770f470156`、祖先0、初始索引/树干净，唯一Lead写入/桌面；其他角色固定SHA只读。下表保留11月13日当时状态，11月16日补验见本文顶部及CURRENT_ACTIONS；不能把下方11月6日截图算成本轮修后画面，也不能拿旧“待验”覆盖已完成增量。本节不是整体验收通过。

| 范围 | 已实现及本轮证据 | 仍须区分/补验 |
|---|---|---|
| A 批准文案 | 4905759e落实194正式资源正文、中英5577键无重复/集合/占位差；精确移除7处实际说明视图、10项帮助条件；6个稳定原因摘要接真实消费者。21f7b074另修Viewer菜单守卫错误确实显示于Viewer，不只保存语言键。194处资源正文机械核对在copy-resource-audit.json（该文件明确resources only）；7处说明视图删除/10项帮助条件省略另核真实源码和WorkbenchAddendumTests，6条摘要另核消费者/23 UI+2备份错误方法及本轮普通App可达分支。不是217处全部原生通过 | 原始错误、身份、后台状态未改；正常App长按钮/中英文/语言切换尚待修后候选。其余可达文本只列待审，不翻译实装 |
| B 整条添加所有权 | e1d66a22/181b4411使本地检查→复制/准备→登记全部由同一private UUID job持有槽；关闭shutdown等待实际作业、取消传播，公共idle不放宽。旧raw准备后register遇busy反例保留，修后排队不能抢槽。准备副本取消原误报unavailable，e88801aa保留CancellationError；成功已发布不因迟到取消撤回 | 小型CPU夹具证明同child冷读、源隔离、失败重试/取消，不是完整真权重GPU。真实新下载自动加入、恢复单项失败的正常App仍补 |
| C 可读性 | 36e8170e修nativeGlass设置误禁用；复用原弱窗口背景可读性登记，仅启用且强度>0附透明局部补层，命中nil、不加第二层重型shader；一级/子菜单接同一真实背景摘要。5方法/9参数通过，含0/off字节一致、层级/命令/四主题保留 | 旧a9正常App已亲见设置禁用并贴图UI-C-01-r2；修后普通App两级弹层/强度/关闭冷开和连续交互尚待，不由组件宣称原生观感 |
| D 请求持久化 | 4495d238/001bbd39在原TipStore账本增加有界请求，dispatch前保存、direct success先存准确key、凭据/账本失败不finish、未知不猜关联。31组件通过，含并发容量反例；非实施者只读未见新产品阻断。真实StoreKit存盘前失败零购买→恢复后显式一次购买通过 | 两宿主保留原pending/禁止重购已证；首次两组批准未自动落盘，第二组平台已验证history=1而journal=0。失败保留；第三宿主26072读取原25230已批准history，收据1/unfinished0/未重购通过，匿名pending不误解锁。即时通知路径仍未关闭。测试宿主不是正常包或正式账户；匿名pending不自动解除 |
| H 打包/来源 | 5dba0adf Audio精确四provider闭包，16打包+12候选检查通过；重建资源仅删除13个无调用provider/测试文件，独立Pitch能力不变。9份精确源码/9份bottle/4 OpenSSL patch已取存校验，旧FFmpeg/VMAF/x264证据沿用 | 许可证及Store适用不由NOTICE/源码齐全自动通过；最终普通包/Archive、七引擎/零权重另核。旧a9包含DTests.xctest及dSYM，本轮prepared入口新增拒绝门禁，不修改旧包；6项身份/残留检查通过 |

证据根：`AgentTrials/D-UI-CONSOLIDATED-01/run-20261113-approved-closeout`。模型队列旧失败`model-queue-before`、修后`local-add-owned-r1/r2`；取消`prepared-cancel-before/after`；可读性`readability-r2`；打赏`tip-durable-r4`及`storekit-*.log/xcresult`；资源/来源`audio-resource-diff.json/native-source-materials/evidence.json`。原始日志/大文件不进Git。

构建受阻记录：首次StoreKit Release在DTests对象及Engines复制阶段ENOSPC，保留r1退出65。只将该次失败的可重建Engines输出改为同卷APFS独立克隆，r2编译签名通过；使用`EXCLUDED_SOURCE_FILE_NAMES=Engines`避免Xcode再次普通复制，但仍预置完整七引擎、运行现有资源验证。普通候选必须重新走最终身份/引擎/零权重/正常签名门禁，不把测试宿主升级交付。

E/I012、F/I017及G普通App矩阵仍在本轮顺序中，不因上述部分完成停工；旧Binding A/B/A无收益及用户NODE/PAN/ZOOM改善评价原样保留。无新系统本人请求。

### 剩余可达文案一次盘点：待审增量（未实施/未翻译）

11月13日只读固定64e42b8扫描正式UI/App的151个Swift消费者及5577资源键；11月16日按510215d9并差分核对至37a59b9f，补用途筛选、标签、附件、语音、内部依赖和空间错误的实际消费者；这不是全App每个状态的正常界面遍历。下列仅是一次本轮调查增量，正文仍只在正式语言资源；不另建术语库或映射平台。建议均待用户，不能反写为已批准。本轮217位置已批准正文不受影响。

| 实际入口与当前文字 | 最小待审建议/边界 |
|---|---|
| `WorkbenchBootstrap.prepareLibraryForTermination`：模型安装进度暂未保存／请恢复磁盘访问后再次退出；任意shutdown错误均进入 | “模型库状态尚未保存”“保存失败，请处理下方原因后再次退出。”原诊断保留，不把所有错误归因磁盘；继续使用按钮可复用app.quit.continue |
| `Quick/QuickInputImport.swift:32,107,121,137`→QuickGenerationView：空剪贴板、类型不符；单项端口有多个兼容项 | “剪贴板中没有可用的本地文件或 PNG 图像。”“{名称}：内容已保留在当前项目，但类型不符合这个输入端口。”“此输入只接受一项，目前有{count}项可用内容。请选择其中一项；已导入的内容会保留。”空、类型、多项歧义、来源失效与绑定失败分开；不把导入等同保存到资产库 |
| `WorkflowViewer.swift:197,213,461`：文字不是完整UTF-8；Audio format is unavailable／音频规格未登记 | “无法读取这份文字：内容不是有效的 UTF-8。”“缺少这份音频的格式信息，暂时无法播放。”编码/缺格式/来源失效/播放失败分流，不自动修正文；窗口上限等三条已批摘要不重开。缩略图可复用workflow.preview.invalidImage |
| `SharedLibraryTagEditor`→SharedAssetMetadataPanel：Metadata target is no longer open／元数据所属项目实例或对象已改变。草稿未提交 | “这份资产当前无法编辑，本次修改未保存，草稿已保留。”包括只读/失效，不强套staleAnnotation；只读owner失效可复用本轮已批sourceUnavailable |
| `DualWorkbenchView.openExternalLibraryCopy`：副本已保存，但外部应用未能打开；文件保留在… | “副本已保存，但未能在外部应用中打开。文件位置：{路径}”保留两阶段和原路径，不重新导出 |
| `WorkflowModelPreparationState`：下载模型并登记／文件已校验并登记；执行适配另行检查；保留GenerationInspector“已登记，等待校验” | 下载动作可复用已批“下载模型”；复合句建议“文件已校验，模型已添加；运行前还需检查执行条件。”不能省掉等待校验/准入事实 |
| `ModelLibraryView` stable-audio-small-music保留分支：此模型用于保留的声音创作页面…从已下载文件登记模型；不适用于当前节点 | “此模型用于声音创作页面，不适用于当前节点。”须先实核该保留入口取得路径，不把一般自动添加外推到旧页面 |
| `SharedAssetMetadataPanel`：项目登记时间（实际createdAt）／未登记直接来源资产（parents为空） | “资产创建时间（本地时区）”“未记录直接来源资产”；不是资产库保存时间，技术实例ID继续折叠 |
| `ChatErrorText`：文字附件缺少冻结快照／旧尝试缺少可重现的冻结参数或种子… | “缺少这份文字附件在本次请求中使用的内容副本。”“这次回答缺少已记录的参数或随机种子，无法按原设置重新生成。”仅措辞，不放宽历史证明 |
| 保留`ModelNodeViews`：modelNode.owned.c004的32B CLI/普通工作台未验；c138音高/AP1/MIDI未接纳及权重许可未知 | 分别建议“此版本已有命令行测试记录；尚未验证普通 App 中的完整使用，也不保证当前 Mac 可以运行。”及“音高分析已接入；音符编辑和 MIDI 功能尚未纳入当前产品。模型权重的分发许可仍待核实。”先对最新准确型号/许可事实核对，不直接用旧资源改承诺 |
| `SharedLibraryQueryEditor.swift:51`及`SharedLibraryProjection.swift:80–134`用途筛选：primary-model/separate-entry/program/workflow-tool、original/result/preview/thumbnail | 显示名候选“模型／独立入口／处理操作／自定义节点”“原始内容／生成内容／预览／缩略图”；仅展示层，保存查询的稳定值不变；独立入口不能假称可直接用于当前节点 |
| `SharedLibraryBrowser.swift:1099`标签筛选图标的辅助功能名称：英文界面仍为“条件” | 普通825模型选择器AX实际读回中文；调用`baseline02.library.conditions`，两份正式资源均缺该key，回退到中文。建议“筛选条件”，仅表示打开当前查询条件面板，不修改对象标签；列为待审新措辞，未自行翻译或修改资源 |
| `SharedLibraryTagEditor.swift:20`旧标签损坏双语正文；`SharedLibraryProjection.swift:126`来源索引失败 | “旧标签已损坏，原记录保留，暂时不能合并。”“暂时无法读取来源记录。”不声称已恢复；两个原因分别处理。pending标签删除AX已用现有metadata.tags.removePending修复，不是新文案 |
| `QuickGenerationView.swift:791–792`→聊天/Quick附件预览：原始文档已保留，可加入聊天后读取文字；此素材不支持文本预览 | “原始文档已保留。可将其加入对话后读取文字。”“此内容暂不支持文字预览。”应作独立展示状态，不能改写文档正文或把提示充作内容 |
| `DualWorkbenchView.swift:1162–1166`节点用于Quick：项目切换拒绝；连线输入拒绝 | “项目正在切换，当前快速生成草稿未改变。”“此节点使用连线输入。请先保存所需输出，再在快速生成中选择；原节点和连线未改变。”两个真实原因分开，不自动解绑、复制或执行 |
| `DWorkbench/State/ProjectSession.swift:2284,2288,2305,3677`→`ChatSpeechPanel.swift:105`录音/转写原始错误 | “未能开始录音。”“转写未完成，原录音已保留。”权限、开始、收尾、转写失败仍按原因分流，原始诊断保留；不宣称转写已采用 |
| `WorkflowToolRegistration.swift:94,96,109`→WorkflowRegistrationView内部依赖：超16层、缺失或预算、版本摘要/递归合并guard | “嵌套层数超过限制（16 层）。”“无法检查依赖：部分定义缺失，或数量超出限制。”“嵌套自定义节点版本无效，或存在循环引用。”未经分支拆开不能猜单一原因，失败不采用新版本 |
| `ModelLibrary.swift:1565–1572`/`ModelLibraryTypes.swift:273–274`→`ModelLibraryModel.swift:759–765`空间不足：还需required字节 | “磁盘空间不足。此次操作至少需要{required}可用空间，目前有{available}。请选择空间足够的位置。”required为剩余文件量加64MiB安全量，不是差额；显示容量本地化但保留准确数值，其他存储错误不并入 |

两处初筛已撤回：Viewer.reconcile的中英raw failure在关闭状态被正式sourceClosed摘要覆盖；WorkflowDataForms的英文字段异常由正式invalidEdit显示。均没有已证明的可见旁路，不为凑条数新增改稿。系统文件/权限面板、用户名称/路径/正文/历史原诊断不归D正文改写；动态格式、模型保留页和罕见故障的全部原生呈现未穷举，不能以资源5577键一致宣称全UI验收。

## 2026-11-06 历史最终交付（a9dc46dd，待顾问审计/用户接纳）

- 最终生产`a9dc46dd549072b03afeb2acfdd8ab109f52599a`，桌面“D 最新版”→`CurrentD/Nov6-Models-a9dc46dd/D.app`。正常Release -O/WMO、Apple Development hardened sandbox、七引擎/零第三方权重，主执行文件SHA256 `4349170635c930d916b2bcd15bfe10411347a4d5cbda452a9cca9ddb16aa281c`；产品输入`cbe8c320…`、资源清单`e66db1da…`。a7因只读发现主动取消未交付；a9使用同一正常构建入口和本轮私有缓存、独立APFS克隆发布，门禁未跳过。此段为11月6日交付结论，下文中间版失败/待验按当时状态保留。
- **最终普通App**：真实Finder英文/中文两组，准确源/目标与新drag pasteboard会话→型号识别→原位/副本选择→真实点击添加。原位ID9DA63881…未新建副本；管理副本8533C86A…复用已完成文件，库存10→10，不重复复制。源目录临时改名隔离后，以真实滚轮移到可见按钮并重新校验管理副本，完成后源目录还原；源/副本/恢复项399114字节、相同SHA fa91bb45…、不同inode、非符号链接。没有物理卸载整个盘，也不是GPU运行。两次校验按钮屏外导致owner守卫拒发，原失败保留，不能当作已经点击；r3实际到达按钮。
- 同版实际畸形预设导入，批准中英摘要随语言变化，原DecodingError不变。UI-Add-11-r1停在页面上部未见错误；r2滚到实际摘要取代其证据用途，旧图不覆盖。表单/菜单仍可正常关闭，当前规则和预设未修改。
- 同版将明确合成的小备份恢复为`SwiftF0-Restored-a9dc46dd.dproject`，2文件/400KB；自动进入准确Models路径的同一添加表单，无第二次选文件夹。原位完成ID88FD42B5…，发起恢复的旧项目没有被改指向；小备份不是本轮真实模型生成。
- 正常Quit13260确认消失→桌面入口冷开13917（22:00:51 JST，1280×800pt），三个准确模型记录均available/registered/installed、lease0；QA quick-chat SHA仍bda7b7d9…，此前预设和会话不变。旁白off、原中文输入法保持，音量未改；当前无必须本人立即操作。大权重/模型推理、正式安装/账户/付款仍未升级为通过。
- 最终同版真实图：UI-Add-10-r1拖入英文；11-r2解析英文；12-r1同一错误中文；13-r1恢复路径；14-r1副本选择；15-r1冷开全景，均正常包/1280×800pt，已直接展示。动作日志与文件/冷开身份分别在`native-a9-*`；21项ExternalVideo实包摘要与旧包相同见`external-video-a9dc46dd-comparison.json`。最终资源/签名门禁不是运行时或许可验收。
- 末段组件亲跑：准备/恢复r7为24 UI方法＋19准备方法，1真实LTX环境门禁跳过；原生drop-r1为38方法，复核修正回退后drop-r2为14子面板方法。不是把重跑相同方法累加成覆盖总量。非实施者固定ba95与a7只读发现已修；其未操作Mac或亲跑测试。

### 末段修正与反证

- fac正常包在真实Finder拖放会话后，模型表单未触发检查。临时有限诊断确认680×180接收视图已注册且可见，但没有isTargeted/drop回调；AX/原生坐标一致。最小独立宿主在内容树内/兄弟位置均可接收同样Finder输入，不能据此归因共享overlay。早期探针受自动缩窗和前置遮挡影响的无效输入分开保留。364将目的地从滚动document移至完整viewport；未改玻璃/关闭门禁，临时日志全部撤去，ba95正常包在准确Finder/D目标、pasteboard新会话下仍无回调，证明viewport方案无效；已撤掉该SwiftUI接收路径。a7改为同一表单的原生宿主opt-in目标，anchor不截点击；当前bounds、顶层owner、保存/嵌套/系统面板每次准入重核，仍调用同一模型inspection。38组件通过，非实施者发现无target时updated错误回退entered；a9修回super.draggingUpdated，14项子面板测试再过。最终正常包实拖另记。
- 独立复核另确认：下载后原始模型的准备按钮仍走旧“生成执行包后另行登记”分支。257f在同一preparation job内核准确child、保留父子lease、适配验证/持久登记后再释放槽和调度下一下载；不放宽公共idle守卫。UI成功用已有“执行包已准备”状态，并选准确库条目，不宣称直接使用原件/已开始推理。
- 失败重试复用唯一parent/recipe/型号/版本匹配的已发布child，不用最新行。仅这条明确prepare+add分支在发布前写容量1 `prepared-publication.json`，记录父目录授权/物理身份、准确stage/final叶和完整文件；恢复核对后原子不覆盖发布/库存写入，再退役。原件不变；未知/替换路径拒绝。目标暂不可访问或来源被移除时保留该项错误/journal，其他库存可读，不把离线盘变成全库启动前置。
- `tests-prepare-add-r7`：24个UI方法、19个准备方法通过，1个真实LTX环境门禁跳过。新增队列未抢占、父子移除门禁、验证/登记保存失败、真实Task.cancel、prepared.beforeWrite/afterRename且退出flush持续失败后的冷恢复同ID，以及目录权限拒读/替换/来源移除隔离。小型CPU夹具不等于全量模型/GPU。早期测试编译和URL目录尾斜线失败保留，修后没有削弱物理身份/文件校验。
- 非实施者复核了原槽释放竞态、文案原件/副本误述、库存发布失败和启动隔离；Lead已修。固定364复核另发现恢复bookmark未写回及待发布journal可能复活已移除项，ba95已修；连续两次冷开resolve及移除/解除登记/登记后冷开反例通过。处理只针对准确pending child，不让其他资源牵连恢复。非实施者固定ba95只读差分和r7日志确认两项关闭，未操作Mac。364构建在该发现后取消、无候选交付；ba95随后完成正常包对照，最终被a9接续。


## 2026-11-06 批准文案与模型添加流程（8c0a后继，实现与中间验收记录）

实际起点/远端 `8c0a381e2c6bd971b7b9c9429453d903107f1cba`；祖先0、fetch无新后继、初始索引/工作树干净。Lead独占写入/Mac，个人scheme保持。初始生产检查点 `aebbcffe57d5e851910905638a8bdc7b98e617fb`，分为aba4批准文案/解析、f4d4模型流程与反例、aebbc来源登记。原3b4候选/普通预设重试保护保留。本轮不是B10，续审13–32不实施。

- 最终ba95正常Release编译、签名及零权重门禁通过，发布前普通ditto复制遇ENOSPC，guard保留失败回执并移除自身未发布半成品。未删旧候选/用户文件，改用同卷APFS独立克隆已签名产物后重核源码身份、引擎/资源、签名、零权重与主执行文件；原失败不改写为首次成功。准确恢复结果见`release-ba95fcf8/package-recovery.json`。

### 实现范围与证据边界

- **正式双语资源**：26个既有批准键逐字采用中文并配英文；新增`chat.presetFile.invalidStructure`仅映射JSONDecoder的DecodingError，原诊断保留。容量、版本、未知字段、空名及读取权限错误仍各自分流。资源5571键，无重复/集合差/占位符差，组件包括畸形JSON和字段类型反例。实际管理入口沿ChatSettingsPanels→稳定原因→WorkbenchIssueText，兼容旧ChatWorkbench入口也保留原因码。没有修改3b4保存消费者/原生编辑器双守卫。
- **入口消费者**：`chat.systemPrompt/clearSystem/systemPromptMeaning/defaultRulesSettings/organization.defaults.*`是当前对话/新对话规则；`commonPresets/manageCommonPresets/organization.presets.*`是同一chat.state.presets；`workflow.language.control.chooseTool/noTools/missingTool/error.{missingTool,changedTool,mismatchedToolFields}`保留工具ID/版本/摘要；两资产名仅`baseline02.library.kind.asset/metadata.panel.sourceAsset`；`modelManagement.task.publishing`保留内部状态；四张`consistency.help`按批准purpose/object，不增加固定模型节点更换能力。`tips.partial`补明确重新加载。正文只在原JSON，不另造文案镜像。
- **普通下载**：ModelAcquisitionView移除自动登记勾选，新普通请求使用既有`.register`；旧`.filesOnly`意图不重写。finishPostAction再次核任务所有者和持久撤销标记，主动移除后迟到完成不恢复登记。原始视频文件完成时显示需要准备，不伪装可运行；后续失败复用已完成文件。
- **本地添加**：ModelLocalFilesForm共用文件夹/拖入/恢复已知路径，固定目录文件闭包识别，唯一匹配直接预填；歧义才选实际型号。仅原位与副本两选项，添加命令由应用ModelLibraryModel持有，不靠视图存活。完成身份通过捕获selection/inspection token及实际返回ResourceID传递，不读取后来selectedResource。关闭后后台继续；旧回调不关闭新表单。
- **兼容副本**：原有explicitRegistration中未有下载目录的两个LTX2.3 dev（BF16 full、Q8+Gemma Q4 test）按已有固定四份适配manifest补中央localPreparedOnly规则：model/编码器/tokenizer完整28/26项，再加准备manifest。保持18个真实可下载型号，两个兼容配方不能下载。原位既有校验不删，完整副本沿原发布/恢复机制；所需物理文件不允许符号链接的现有限制保持，不暗中借源文件。不是新增模型或运行时。小文件结构夹具证明复制/源隔离/冷读，不能据此声称真实LTX权重或GPU已跑。
- **恢复衔接**：备份新增可选relativeRoot；旧备份以清单内闭包/摘要唯一匹配，歧义明确不猜目录。原子恢复后给新项目的模型回执，UI直接打开同一添加表单无需重选文件夹；两选项仍由用户选择，单项失败留表单重试，不重跑项目恢复，不访问发起恢复的旧Store。无模型旧项目不强迁移。
- **组件亲跑**：保存原失败tests-model-r1（测试改动定位错误）、r2（备份根元数据与嵌套读取区分错误，已修）、review-r5（旧断言把local-only误当下载项，改为负向断言）。r3恢复21 UI/24备份等通过；final-r4语言/解析及针对模型/备份通过；review-r6新增捕获身份/旧草稿替换与目录/下载选择通过。没有删除行为断言或把夹具当真实下载/模型运行。
- **非实施者复核**：只读review-r1发现运行时不就绪会丢兼容目录身份、旧添加回调/共享选择误归属；本轮改中央目录与捕获提交身份。review-r2重新核固定摘要/实际接线，未见新增确定阻断。复核者不操作Mac、不写入、不冒称亲跑。

### 既有有限收口

I026/I027：x264精确官方commit归档848719字节，SHA256 `6eeb82934e69fd51e043bd8c5b0d152839638d1ce7aa4eea65a3fedcf83ff224`，已记录源码/安装配方/无声明补丁。bottle→安装→D重定位重建→签后副本9个有文件字节的命名Mach-O section一致；另外2个zero-fill结构及LINKEDIT不在这些摘要覆盖内，whole-file/loadcommand/signature差异分列，不外推LINKEDIT/可重现编译/许可通过。native/SOURCES的sourceSHA256明确指输入二进制。最终资源独立APFS副本只更新来源JSON及对应清单，不重建/替换19库/2工具。FFmpeg/VMAF沿用原精确归档，Audio旧pitch仍未调用，建议后续先核是否需保留再单独决定，不擅删能力。

I030：批准商品Description中文24字符、英文41字符均≤45，仅待录入材料，不改App说明/正式后台。最小平台建议在既有发行材料：请求发出前持久化有界attempt，真实交易按transactionID单独账本；pending无平台请求ID不能以SKU/时间/同账户猜归属。当前Bool及未匹配状态只在内存，跨进程未知请求保护尚未完成；本轮未改付款代码/重跑25币种/部署服务。

I017：仍未达标；原A/B/A无收益与完整撤回沿用，本轮不重复实验。NODE/PAN改善及ZOOM多数满意的用户事实保持。I012按本次即时入口取证授权另外记录；未取得有效输入就不Return，不扩产品修补。

### 正常候选实测与本轮发现

- aebbcffe正常Release（1280×800pt）实际导入畸形JSON，显示批准摘要；切英文后同一错误按当前语言显示，展开原始DecodingError保持。schemaVersion错误另外分流，未被解析摘要吞掉；3b4普通预设保存逻辑未改，故其故障/冷开证据沿用。
- 既有真实SwiftF0 399114字节小文件：文件夹入口唯一识别；原位添加后源路径/摘要不变。独立副本新ResourceID `8533C86A…`，非符号链接、inode不同、摘要相同；暂时改名仅本轮专属源目录后，正常App对副本“再次校验文件”通过，随后恢复源目录。不是推理/GPU验收。首次副本提交遇已有QA库路径未重新连接，保留表单/原件，通过现有位置选择器重选同一授权目录后重试成功，无新系统权限修改。
- 普通App下载确认实际识别上述完整模型，预计0 KB，动作转“查看已有模型”，没有重复任务。新普通下载完成自动登记、旧filesOnly、移除后迟到完成仍为本轮组件＋未受影响的历史下载证据，不冒称本轮重新网络下载。
- 恢复使用Store生成的合法空QA project.json＋同一真实SwiftF0文件构成的明确合成备份，不声称由本轮App创建备份。正常恢复在32 MiB QA卷因安全空间预检拒绝（卷尚有29 MiB，不等于物理完全写满）；改专属外盘目录后实际生成新项目/准确Models路径并自动进入共用添加表单，无模型文件夹二次选择。原位“添加模型”完成，回执对应本次恢复项；旧Nov6 Preset Retry的聊天摘要仍bda7b7d9…，恢复权重与源相同。恢复不会自行推理。
- **原生发现并修补拖入**：aebbcffe的Transferable URL路径未进入识别。前两次目标被另一应用盖住，脚本拒发；纠正前后关系后真实Finder源/目标PID匹配、drag pasteboard为public.file-url引用URL，送达后仍无结果。d1fea749改用既有`.onDrop(.fileURL)`数据路径及文件引用URL规范化。只读复核再发现A检查/B provider和关闭期间检查两个时序，fac7329a在接收拖入即推进模型inspection intent、写回前核呈现有效性；不取消已提交复制/登记。新增4项定向反例通过；r1/r3目录URL尾斜杠测试构造失败保留，改为真实目录URL，不删断言。
- d1中间正常包构建按上述复核主动取消，guarded runner记录cancelled并清理子进程，未交付/运行；fac为新正常构建。当前fac正常包实际Finder拖入仍未进入表单，局部诊断中（未通过）和冷开收尾，aeb图片不能冒称fac新增拖入路径通过。
- **I012有界取证**：aeb正常App/专属45行历史，sample30处于当前视口sample33上方；启用VO后的即时资格未取得唯一聚焦的Find字段；随后只读观察前台为VoiceOver Quickstart，独立字段读取未返回字段。即时资格脚本exit3，未键入/未Return/未采样，不重复无效入口。旁白已实读关闭、SCIM.ITABC恢复、音量未改，Quickstart正常退出；D可操作，聊天逐字节未变。本组没有合格Find，不判断旧焦点事务根因。下一最小方法是先排除Quickstart入口占用，再经真实Find字段即时核对；新产品修补仍须先审有限差分。

构建中不操作Mac。原始证据统一`AgentTrials/D-UI-CONSOLIDATED-01/run-20261106-model-add-copy`，不提交大trace/私有样本。下列历史三项未批准是当时事实，今天批准不倒写旧回执。

## 2026-11-06 顾问dc860审计续办（开发交付，待用户接纳）

起点完整交付 `dc8600db76482966d76772bdec1825f7872d3cbb`，参考生产aff734d3；实际祖先检查0、开工索引/工作树干净、Lead唯一写入，未发现待接外部后继。本次产品 **3b4ffcd57481320fc0c8cba3c14ca7f7d2ca2275**，只有ChatConfigurationPanels.swift及现有测试文件；其余为以下现有记录的必要增量。三项待审中文未实施，无B10/付款/性能产品实验。

### I015：普通预设保存失败的原位重试

旧aff正常App实际新建“Nov6 Retry Old”并在专属quick-chat.json路径制造可逆目录写失败，应用ID A091C302…后按钮禁用；恢复文件后经外层保存门禁恢复（证明不是完全不可恢复）。3b4把整板禁用缩至保存中，已应用未落盘时仅开放原“重试保存”，列表/字段/恢复/取消仍锁定，原生文本编辑器同时isEditable=false及onEdit守卫。重试沿原saveAndFlush的flush分支，不再次setPreset或创建UUID；成功清除saveIssue并恢复操作。Task起始重复检查saving，准入与关闭gate保留。

- **组件亲跑**：现有ChatConfigurationPanelsTests 8方法通过，新反例普通新建动作→目录写失败→同ID仅flush→已有项编辑→冷读，0推理。最初尝试用组件NSHostingView读SwiftUI AX子按钮，3次未取得子树，测试未到按钮；原失败留tests-red*.log，不把它算产品失败/原生通过，未引入测试平台。
- **正常App亲跑**：3b4新建“Nov6 Retry Fixed”，真实保存后511CB97C-EBC1-4EB2-9D77-E61AD69C530E已应用但flush失败，面板“重试保存”可点，原生规则/描述AXValue不可写，名称/取消禁用。×仍有继续编辑/保存关闭门禁；返回后恢复目录，实际原位点击重试得到4项（原2项+修前/修后各1项），ID/内容准确，旧预设与所有session不变，未运行模型。
- 通过现有行菜单编辑同一预设，保存内容“Edited existing preset; identity stays unchanged.”，仍同ID。正常Quit74917消失→桌面冷开75120→实际打开QA，4项可见；quick-chat.json与保存后逐字节一致，SHA256 bda7b7d9d32d9f37cafce385e4c1e3a439132d82c78b25acb6adb58925a1a933。
- 原生验证边界：名称AXSet仅改变控件未发布SwiftUI绑定，改用真实点击/输入/Tab才开始反例；只读规则负向键入探针的firstResponder仍在默认规则框，未把该输入算已送达预设。只读能力由AX不可写、消费者双守卫及重试内容准确证明，探针产生的专属默认草稿已清空未保存。未声称覆盖全部输入法、物理断电或重复ENOSPC矩阵；实际导入重试沿上轮证据。
- 非实施者只读固定3b4两文件实际差分，未发现阻断；指出组件不经过按钮/不覆盖已有项编辑后失败，此处正常App补的是新建原位失败与已有项正常保存，未扩称全部分支。

### I026/I027与付款边界

见[现有发行事实表](../RELEASE_FREEZE_TRY.zh-CN.md#2026-11-06-审计续办当前包来源事实i026i027)。2工具+19库摘要/声明依赖对应，漏写libvpx已纠正；FFmpeg精确源码归档原已存在，x264精确commit从安装配方定位，归档/安装变换仍缺。七引擎/ACE/WASI/MCP按实际代码来源和执行边界分开，Audio未调用旧pitch副本保留为来源一致性缺口，不擅删能力。本轮未下载源码或重建引擎/模型。

固定aff包只读事实经最终3b4复核：7份engine.json、2份runtime-origin及全部引擎文件逐字节相同，Resources共54,433文件差异仅10个SwiftPM资源包Info.plist/签名，资源清单摘要相同。声明依赖不等于动态实际加载、源码配方不等于完整许可通过；arm64引擎不被主App双架构掩盖。非实施者只读来源/实包，未冒称跑模型。 最终只读复核发现runner来源摘要与二进制摘要的措辞混淆，已分开修正为runnerSourceSHA256对runner.c、二进制对engine.json；没有改随包字节。

I030 pending请求与全局updates不能准确归属；已验证交易落盘/finish不清除unknownPaymentOutcome，当前进程仍可能不允许再购，Reload不解除。无清标记/猜关联/重启绕过；不重跑25币种或改付款代码。服务端账本恢复未来额外承诺条件，不是首发必建服务。五档已定金额保留，正式商品/账户/地区/真实付款未验。

### I012一组资格核验与恢复；I017沿用无收益结论

3b4正常Release、1280×800pt、中文、1×60Hz、45行合成历史（不是新模型生成）；sample30在已加载文本中但屏外，当前可见sample33–45。初启旁白落Quickstart/未启动engine，先解决真实系统入口；中文输入法下物理键查询变形即停止Return。临时选择已有ABC后八次前缀逐字读回sample30；原中文输入源已恢复，旁白已关闭，音量未改。

Return后焦点读取-25204，截图仍sample33起；2秒短sample的152/152主线程样本在beginTransaction→flushTransactions，关闭旁白后仍不可响应。精确查询读回与Return相隔约41.3秒，Return仅核前台/包，未即时再读框；因此证明这组曾取得准确Find输入及提交后挂起现场，不证明成功跳转或把根因指定为锚点/AXFocusState。没有新产品插桩/布局改动。下一最小方法先在同入口即时读query/目标并提交，再收同段系统焦点/事务来源；本次不继续循环或轮换实现，具体修补范围须先审。

专属75120正常Quit请求已送达但5秒未终结；已核PID/启动/路径/专属QA，落盘字节等于保存后的cold-chat，短sample已保留，无未保存用户内容/模型任务。按持续授权定向受控终止，PID消失→桌面冷开75556，实际打开同一QA/4项预设，内容字节不变。另做正常关闭设置→正常Quit75556消失→桌面冷开75798（16:25:11 JST），唯一个D实例准确新路径；受控终止不算正常Quit通过。旁白实读false，无新本人权限请求。

I017不重测：沿用219 A/B/A无稳定收益和46e完整撤回；仍未达标，不宣布解决/延期。原NODE/PAN改善和ZOOM多数满意的用户事实保留，无FPS。

### 正常候选、图号与停点

- 桌面“D 最新版”→`CurrentD/Nov6-Retry-3b4ffcd5/D.app`。正常Apple Development hardened sandbox Release -O/WMO，deep-strict签名通过，七引擎、零第三方权重、无debug dylib/诊断宏。产品树eafa9a61…，资源清单a85e58b9…。首个构建因输出父目录不存在前置失败，创建明确候选目录后release-r2成功；模型runtimeVerification仍not-run。
- 所有原始动作/图/受控失败/包身份留 `AgentTrials/D-UI-CONSOLIDATED-01/run-20261106-audit-followup`，不提交原始trace或私有资源。UI-Retry-01-before为旧aff反例；**UI-Retry-02-r2-failed、03-saved、04-r2-cold均3b4正常App/中文/1280×800pt**，已直接会话展示。02-r2含完整可点重试；03保存后；04-r2冷开滚到完整四项。04原图停在上部未全见列表，保留并以r2更正，不覆盖图号。截图证明画面，动作/字节证据另记。
- I012-before/after图为同3b4合成历史，不作为正常旁白通过或流畅度证据。只读复核数据与解释，指出提交前即时读回缺口，已保留。
- 本轮不改中英资源；批准35对及B9-02保留。待用户中文确认仍是tips.partial扩句、真实JSON/结构解析摘要、商店后台短说明，不替用户批准。UI_CAPABILITY_WIRING已修正B9旧预设覆盖口径，集中待办头部不再指旧1c2。
- 完整交付SHA/远端读回与当前候选记录见本节所属提交及CurrentD/receipt.json；未合并main/上传/发布/付款/部署。当前无必须立即本人操作步骤，停在用户视觉接纳与顾问审计；来源/许可、正式账户/地区及I012/I017剩余按原I项保留。

## 2026-11-06 已批准文案、五档打赏与有限收口（开发交付，待用户接纳）

起点/远端 `a81dd54250753d94ab7476a66b26a8af53e38541`；原正常包源码 `1c2f37ed525595492e907f4874e9253404b9eb1d`，最终生产 `aff734d339c25e727322baedcee670e69e8a4835`。已核清祖先、唯一施工树、干净索引与未暂存；个人scheme摘要不变。原始规格/证据留 `AgentTrials/D-UI-CONSOLIDATED-01/run-20261106-approved-copy-tips`。

用户批准12项文案和对应行为、免费本体、五档地区打赏；第6/7项称聊天预设，不做自定义金额。先完成独立工程，再按批准边界对I012/I017各做一组新判别；只读角色分别复核固定13d41855、779f26df、fa037d8a、21950944，无并行写入。正式商品/地区写入、真实支付和发布仍不在授权内。以下逐项区分组件、普通App、本地StoreKit、历史及未验；开发交付不等于用户最终接纳。

- 第一实现检查点 `f19c5fc2152244ea39c789e8da50859b1f6904d3`：12项消费者及双语资源、自定义节点稳定原因码、预览/已应用待保存分离、普通预设保存也等待持久化、容量与身份保护保持。五档拟定生产ID与本地ID隔离；商品载入不再覆盖recorded/pending/uncertain付款保护，记录恢复保留具体原诊断。
- 本轮定向组件：最终49 UI + 12 Workbench通过（`tests-review-r3.log`）；覆盖本地化动态诊断/破损资源fallback、原身份只保存重试/两项全量预设导出、空标题/保留用户名称、节点选区与内部端口ID反例、支付账本及账户保护。它们不是正常App或正式支付通过。
- 固定779f26df独立复核后，账户不匹配与旁笔保存失败叠加、相同交易非fresh重送、旧finish跨await误清新失败及未知purchase outcome均有防线/反例；未匹配付款直接参与防重购门禁。61通过为Lead亲跑，复核者只读差分和测试边界。
- 本地StoreKit真实API：五币种25个实际返回金额/格式、五档选择/购买/准确平台交易ID/持久记录、同进程重读不重购通过（`five-tiers-r3`）。取消平台尝试仍留记录，不能按全部记录数推定付款次数；待确认批准后准确交易已入账并finish，因StoreKit pending没有交易身份，客户端不把全局更新虚构为该请求已核实，仍保护重购。退款需平台准确已验证历史可见后明确Reload；该路径通过（`states-panel-r2`）。自动退款投递旧失败保留；正式商店及真实账户/跨设备未验，0真实收费。
- 首轮测试零方法、finished consumable的latest为空、取消尝试总数前提错误及过早退款读取均保留原失败，随后修正的是测试证据口径，未弱化校验。首次面板截图为后台缩略图，无效；置前重拍发现旧440pt高度不足完整显示五档，fa037d8a仅增至520pt；本地StoreKit测试宿主r4中英均完整显示五档，真实点击第五档显示$100/付款按钮同价，未支付。
- 新增必要缺档提示 `tips.partial` 为本轮工程摘要，正式资源可供用户审阅；不宣称局部商品可用代表全部五档可用。其余12项使用已批准正文。
- I012本组没有合格的屏外查找复现场景。真实键入读回不符即停止Return，AXSet成功不代表目标跳转；采样非旧刷新循环，不能排除锚点假说。旁白已恢复关闭，音量不变。此工程缺口保持开放，不转给用户排错。
- I017同219优化包A/B/A五段无稳定收益：A宽差中位12/12/12、p95 16/14/16，B中位12/12、p95 16/16pt。Binding构造去除未带来宿主布局/跟随改善；46e23fbe逐字撤回全部三探针文件，产品净树与fa037相同。不称FPS、不保留无效缓存。[计量及覆盖范围](../investigations/D-PERFORMANCE-ATTRIBUTION-01/regression-20261022/README.zh-CN.md#本组结果与撤回21950944--46e23fbe)。
- 独立复核者只读原始xcresult/日志、反例源码及窗口数据，未代Lead运行。StoreKit五档/状态为fe63对应逻辑、最终本地面板为fa037；共享DerivedData后来被诊断构建覆盖，不以当前DD身份倒推旧证据。旧xctestrun的Bundle提示残留由实际日志/签名独立核对，后续入口以正确storekitlocal身份准备；未修改既有失败原记录。

| 批内项 | 实际产品路径 / 行为 | 本轮组件与边界 |
| --- | --- | --- |
| 01 对话导入 | ChatController注入当前语言空标题；ChatWorkbench文件入口稳定错误码 | 空标题、有效名称保留通过；不改B9历史损失/保存机制 |
| 02 固定节点说明 | WorkflowToolPanel + 双语资源 | 真实调用已核；固定版本/编辑副本不变 |
| 03 节点失败分流 | WorkflowToolEditing + Controller.toolPublicationContext | 无输出/选区变化/保存中/不可编辑/内部ID冲突与原图Undo通过；未给显示名加唯一限制 |
| 04 导入并使用语言包 | LanguageSettingsView importPack→select | 原行为保持；最终普通包见下面原生记录 |
| 05 动态启动诊断 | UILanguageDiagnostic稳定reason/name/details→当前language | 缺失/损坏/额外键/回退、不递归兜底通过；技术详情保留 |
| 06 导出全部聊天预设 | ChatPresetsPanel全列表导出，批准文案/悬停 | 两项完整导出组件通过，历史用户名称不改 |
| 07 预览/保存保护 | ChatPresetImportDraft与同窗原关闭gate | 预览清洁、实际导入新ID、保存失败仅flush重试不重导、真实编辑保护通过 |
| 08 缓存位置说明 | refinement.settings.cacheNote | 对照canChooseRoot真实占用限制；不变更文件机制 |
| 09 核对记录 | TipPanel + 既有recoverHistory | 读取不发购买；商品载入与付款状态分离 |
| 10 具体记录失败 | TipStore typed record failure +详情 | platform/verification/storage/credentials/capacity保留已存记录及诊断；叠加失败反例通过 |
| 11 已付款归属未知 | matched/unmatched key保护 + recorded正文 | 验证/持久化/finish完成才显示；旧finish不误清新失败、非fresh同key重送能核销 |
| 12 未配置/载入失败 | 独立catalogStatus | empty allowlist/缺档/全部不可用分开，不覆盖pending/uncertain/recorded保护 |

正常Release 46e23fbe亲跑（1280×800pt、1×60Hz、专属合成历史项目）：
- 实际文件选择→两项聊天预设预览→点击×，无丢弃确认、项目字节完全相同。再次选择并点击批准导入后2个新UUID持久化，所有原session与selectedSessionID相同，未应用到聊天。
- 真实“导出全部聊天预设…”→专属目录→正式.dexport/presets.json及receipt，内容和项目完整2项逐对象相等。首次验证脚本把.dexport目录当文件读取失败，已按真实包结构修正；产品导出没有失败。
- 默认规则原生编辑器写入测试草稿，同时保留导入预览，点击×仍出现保存/不保存/继续编辑门禁；仅放弃此次明确QA草稿，未改变既有默认或预设。不复做历史磁盘写满；仅保存重试仍以本轮反例组件和未受影响历史分级。
- 真正导入en-QA小语言包后立即英文；再选version99无效包，仍保持原语言与包。切回中文后动态错误/未用条目摘要随语言改变，技术身份en-QA保留。
- 原生发现新增详情标题用了不存在的error.original键，中文仍显示Original diagnostic。aff734d3仅两处接回既有consistency.error.original，19项UILocalizationTests通过；独立复核新增直接键/动态族未发现同类遗漏。修前46e图不可冒充此修后标签通过。
- 普通包实际获取正式ID失败、记录platform失败分开准确显示，未显示本地价格/付款按钮。真实重新加载后仍只读取，无付款；两层面板正常关闭、Cmd-S后正常Quit PID67163消失。

模型权重/运行后端未改，B1—B9有效未受影响证据沿用，不重跑模型矩阵。冻结/付款身份组件与实际App各自报告，未在正常包制造内置文件损坏、记录容量、凭据保存失败或节点发布所有故障。最终aff候选原生/冷开与精确SHA见本段收口记录。



### 最终开发候选与证据（aff734d3）

- 正常完整Release包 `CurrentD/Nov6-aff734d3/D.app`，包内源/生产均 `aff734d339c25e727322baedcee670e69e8a4835`，产品树摘要bde55611…、资源清单a85e58b9…；Apple Development、hardened sandbox、deep-strict通过、arm64/x86_64主程序、七引擎、零第三方权重。未带D_STOREKIT_TEST_HOST/诊断宏/临时日志。脚本runtimeVerification仍not-run（本轮未重跑模型），不能把封包当引擎运行通过。
- 普通aff同版：中英文“原始诊断”标题正确；真实箭头点击后AX值1且原始version99原因可见。标签中心/AXPress尝试未展开，未冒称成功，未为工具改产品命中。坏语言包仍保留当前语言；本轮en-QA测试包在正常Quit后按精确字节核验归档并移除，只恢复自己的QA设置，不删除任何用户包。
- 冷开后真实界面显示2项已导入聊天预设，项目记录逐字节一致；aff再次纯预览关闭无确认、无数据改变。保存失败只重试仍为本轮组件与历史证据，不冒称最终App重做了磁盘写满。
- 正常Quit68700完成且PID消失→通过桌面“D 最新版”冷开68890，启动14:16:38 JST，执行路径/Bundle/包内SHA准确；只存在一个D应用实例。再用正常打开项目入口读回同一QA文件，2个预设ID、所有原session及选择完全一致。旁白实读关闭，音量未改，无新本人权限步骤。
- 61项定向组件通过，最终两行标题修补后19项语言测试复跑；5569双语键集合、重复、占位符检查通过。独立只读复核13d/779/fa/219/46e/aff真实差分与xcresult、原始动作数据；复核者未冒称本人运行。最终正常包身份另由Lead核对，未使用被XCTest/诊断覆盖的DerivedData当交付App。

| 图号（同轮保留修订，不覆盖旧图） | 源码 / 环境 | 实际内容及限制 |
| --- | --- | --- |
| UI-TIP-LOCAL-zh-Hans/en-r4 | fa037d8a，本地StoreKit测试宿主，640×640pt窗口 | 五档完整/第五档实点$100；未点击付款，不是正常App或正式定价 |
| UI-NOV6-01-r2、02 | 46e23fbe正常Release，中文1280×800pt | 纯导入预览、真实草稿+预览的保存门禁；原生动作另有日志 |
| UI-NOV6-03-r2、04-r2 | aff734d3正常Release，英文1280×800pt | 语言与动态诊断、冷开2项预设及完整导出入口 |
| UI-NOV6-05-r2/r4 | aff734d3正常Release，中文1280×800pt | 修后中文详情标题；r4为真实展开后的原始诊断 |
| UI-NOV6-06-r2 | aff734d3正常Release，英文1280×800pt | 正式商品不可取与平台记录不可取分开显示，无假价格 |
| UI-NOV6-07 | aff734d3从桌面冷开，中文1080×612pt | 专属合成历史聊天全窗；非本轮真实模型结果、非性能证明 |

所有图已直接在本会话展示，原图及动作、签名、构建、失败保留本轮AgentTrials。完整交付SHA以本段所属提交与远端读回为准；生产与文档交付分开，CurrentD/receipt.json记录精确对应。桌面入口只指最终aff，旧候选按本轮要求保留。

**剩余与最小本人步骤**：I012仍有旧旁白屏外查找挂起，当前组因目标输入资格不足不能判断锚点；I017缓存组无收益，resize仍未达标，实验撤净。两项下一判别见性能分区，均非需要用户代做手势。正式IAP商品/精确price point/销售地区未读回、真实账号/跨设备/付款未验；软件免费和五档金额不再待决，需账户持有人以后确认地区并授权对应后台配置。I024/026/027/028/029/031保留准确发行/许可/主体缺口，见既有D1—D5表。本轮没有必须立即操作Mac的请求；下一步为用户视觉接纳与顾问审计，不自动开新架构轮或B10。

## 上一检查点：B9 续验 · 2026-11-06

### 当前交付检查点（部分收口）

- 起点完整交付64cf7c237b97cdcf2014f5da3eba000a43b3e286。正常候选生产1c2f37ed525595492e907f4874e9253404b9eb1d，当前产品净树与该提交一致。桌面“D 最新版”已指向CurrentD/B9-Followup-1c2f37ed/D.app。Apple Development、Release -O/WMO、DEBUG_DYLIB=NO、七引擎/零权重，deep-strict签名再次通过。实际交付SHA以本回执所属提交及远端读回为准。
- 已修并有正常App证据。消息编辑取消/保存后返回准确消息操作，短长分支两轮切换不再同步滚动卡死；旧命令桥解绑不会清除同窗新owner。保护原消息、保存失败草稿及仅保存重试。当前21个UI及1个Workbench定向方法通过；不同版本的旧测试不累计为本包实测。
- 1c2本轮亲跑。45行代码历史正常显示，VO Space取消再开当前编辑，英文取消后准确Edit焦点，8消息/2合成attempt冷读，Cmd-S/正常Quit 49613→PID消失→桌面冷开52517，准确QA项目文件字节相等。图B9-F6-07—11均为本生产，直接会话展示；合成记录不冒充真实模型。
- resize仍未达标。轮换实验无稳定收益已撤回；1c2同场终验241投递/81观测，宽差中位12pt、p9516pt、末10pt，松手0.5秒后1080×612。无FPS或稳定收益结论。宿主布局归属与未覆盖提交区间见既有性能分区。
- 工程未完成。正常App旁白VO-F查找屏外历史标题、段落和代码均会持续刷新。已排除“仅工具/标题trait/新增VO注册/自动回底”作为充分解释。候选焦点隔离、段落失效守卫、显式edge及内层ID试验没有修复，全部撤净。查找区间内已插桩聊天scroll调用及转录区出现/消失事件均为0，仍不能归因SwiftUI内部某个环节。下一最小判别是该自动焦点滚动的布局/焦点事务来源，不能再用无关计数或调整锚点充当修复。此项是Lead工程缺口，不转为本人操作或“环境受限”。
- 交付只包含已验证改动。没有保留无收益性能补丁、Vendor修改或Release诊断。旧B9导入/导出/备份、B1—B8、模型与发行证据按未受影响范围沿用。旁白测试每段EXIT关闭，交付时已实读关闭，音量未改。用户视觉接纳及顾问审计继续，B10未进入。

<details>
<summary>本轮实施、反例、撤回及中间版本记录</summary>


用户视觉审计期间继续已批准的 resize 与长代码历史消息旁白/编辑焦点验收。起点及远端 `64cf7c237b97cdcf2014f5da3eba000a43b3e286`，生产 de6dbf40。原施工树无未提交，主树 scheme 摘要 ca3635d8 保持。核对原进程 84595 启动于11月4日20:31:14、准确包与已保存专属项目后继续。唯一证据目录为 AgentTrials `run-20261106-b9-followup`，Lead 唯一写入和 Mac 操作者。

- resize 小反例确认本 SDK 构造闭包 Binding 时同步取初值，滚动字典因此成为父体读取依赖。68f9d211 将读取限定于原滚动位置 modifier，保持32容量及全部动作。真实模型库宿主测试8次位置更新、父body为0、查询/选择/动作不变。正常Release 2b01ce00 三段 p95 宽差32/18/18pt，轮换原de6为16/16/18pt，未取得稳定原生收益。d06a628f撤回实验和专属探针/测试，保留原记录，不以组件通过宣布优化。
- 新 SwiftUI 模板9秒已停止采集，但文件终结超过80秒，导出 Document Missing Template Error；记录无效，停止该路线，未反复采同参数。可用 Time Profiler 与相同真实CGEvent计划完成后续对照。
- 长代码夹具由真实 Controller/Store 接收确定性引擎的45行Swift文本和后续短回答，四条消息、两个已完成记录，经正式备份恢复入口打开。属于合成模型响应，无真实模型/网络调用。历史标题、段落、复制代码及代码首行均有系统旁白字幕，旧未含attempt的导入文件未作为Markdown证据。
- de6正常包复现：聚焦历史用户Edit，取消后AX焦点为quick-retained-surface，VO-F3落到WindowSharingSessionButton；保存新分支同样丢失消息焦点。原消息/两次结果仍保留，确认为UI返回接线缺陷。修补按真实编辑实例/会话/owner/当前分支绑定目标，成功保存取得新消息ID，真正关闭后再复核窗口和页面归属。
- 临时 VoiceOver 已通过系统面板恢复关闭；输入源/系统权限未变。正常退出原测试实例后，实验及轮换包均准确识别，无未知实例清理。

- ad085eb6首次签名复验在打开长代码历史分支时主线程持续更新、CUA超时，正常Quit未终结。仅有已保存的专属5消息/2次合成结果，按持续恢复规则定向结束99873；短采样29/31主线程样本处在SwiftUI事务刷新，未证明保存/推理阻塞。417268f2撤掉新增AccessibilityFocusState注册，保留既有键盘FocusState返回，重新验证；不把该候选当最终通过。
- 宿主归属诊断在独立包内按窗口resize一次性记录有限layout/root赋值区间、隐藏/desired状态及嵌套关系，结束后后台写沙盒缓存。正常候选不会保留这段探针。首个诊断构建因捕获未Sendable通知失败，改为先取得MainActor隔离的NSWindow，再进入主actor，不添加unchecked/unsafe。


- 后续反证已修正归因。撤掉新增旁白焦点注册后仍卡；未修改的de6正常包也复现短编辑分支切回45行代码历史后持续更新，代码自动换行开启同样复现。不能将新焦点注册当作已证明根因。以上专属已保存实例的正常Quit失败和定向恢复分别留本地receipt。
- 宿主归属2249条记录连续、无溢出/嵌套重叠。3.993217秒窗口resize区间内，layout并集1458.640ms、root赋值6.036ms；隐藏祖先下布局523.389ms，可见935.252ms。工作流730.401ms、隐藏Quick251.611ms，固定模型页167.829ms。未覆盖的外层宿主、提交和等待不能归给GPU。76938dc2已完整撤掉诊断。
- 原生段落同宽反复失效的组件反例成立，但d582正常包仍卡在原分支切换，ecff5a79完整撤回该Vendor实验、provenance和专属测试。未把局部失效减少作为原生修复。
- 21d462b9仅检验分支应用期间同步scrollTo的时机，将底部定位延至下一主队列并验证最新会话/leaf/跟随意图。真实NSWindow宿主短长往返组件通过；尚不能替代正常App复验。后续缺口是退出宿主时取消异步ticket和最终正常包动作。


- 21d462正常Release的实际“对话分支”菜单完成短→长→短→长两轮，45行代码末尾及后续回答显示，空闲CPU回0；普通键盘Cancel两次回到当前消息Edit，保存新分支回到新ID的Edit。按Cmd-S→Cmd-Q正常退出，PID7698消失。原反例通过，区别于只读Store/组件直接selectLeaf。
- VoiceOver开启后，同一候选由VO导航/Space进入Edit再取消，VO仍落WindowSharingSessionButton，键盘回焦不足以代表旁白通过。be22b158补VO专属焦点，退出宿主取消滚动ticket，并按独立复核清除每轮测试几何，避免读取前轮值。11项UI及1项Store定向验证通过，普通App终验继续。

- be22正常包长历史切换继续通过，但开启VO后取消编辑仍落窗口AXGroup/WindowSharingSessionButton。新增AccessibilityFocusState尚不足以关闭反例。e993临时≤32条阶段诊断仅用于区分dismiss、scope守卫、row接收和焦点应用，桌面入口仍保持de6，诊断不作交付。旁白启动曾出现开关on而核心进程退出；核实空窗口Quickstart后正常结束该教程进程，经欢迎页实际“使用旁白”恢复核心进程及字幕，没有改权限或系统安全策略。


- e993诊断的真实阶段记录为dismiss→scope/owner/path全通过→row→accept→set Edit。VO关闭时键盘成功；VO开启时准确AX按钮enabled=1/focused=0，F3和F4仍读窗口控件。未将setter作为成功。统一日志未收到该NSLog，正常退出后同包直接执行并捕获stderr取得记录；LaunchServices带stderr请求返回-10810，未循环重试。
- b493候选保留同一请求到目标焦点状态变化，pending期间显示原28pt图标，不改变气泡/工具尺寸。校验失败、叶切换、命令失去准入、App失活和宿主退出取消旧请求。两项定向组件通过，实际VO验证继续。此候选仍含有限诊断，不作最终交付。


- b493实际仍未使VO返回，保持工具可见不是充分解释，已撤回该完成/可见性实验。自有AX树通知尝试仅到组件前置，不具备正常App成功证据，未提交或进入最终包；相关失败本地保留，源码已撤净。
- 对照观察路径时，be22通过原生AXPress关闭后AXFocused为准确Edit；D窗口捕获后的结果会落WindowSharingSessionButton。两者分开记录。旁白F3仍为列表、F4为无可用操作，不能将键盘AX状态当VO成功。系统键盘帮助已确认F3/F4及Shift-F4组合实际含义。
- c3e8d7fa将VO焦点身份限定到实际ViewThatFits候选及动作，保持键盘原路径。真实组件300→100→64→300依次只显示candidate/regular/compact/candidate；紧凑版回到实际存在且可用的Copy。新增等待候选期间的leaf/App失活/宿主卸载取消。12项UI、1项Workbench通过；临时探针与AX桥完全移除。正常签名包正在补VO与保存失败现场。

- c3 正常包已由真实 VO Space 进入编辑、Esc 返回，再次 VO Space 打开原消息编辑；保存后再次打开准确的新分支编辑。现存7消息、2合成attempt，原内容保持。后续长历史旁白导航触发另一次事务更新循环，正常Quit未完成。准确PID21341、保存文件与前快照核对后依持续授权定向恢复，未操作未知进程。
- 全面撤掉sizeChanges锚点的试验会使短→长历史分支空白。固定宿主sizingOptions后仍复现，改定位整列也无效，均撤回。原锚点四状态可见。保留原锚点，只在VO启用且可滚动范围稳定、视口实际向上移动离开末尾时退出跟随，待正常包复验；组件不能证明AX事件来源。
- 新测试直接读取当前已挂载且未隐藏的消息marker，避免旧Preference几何冒充本轮可见。首轮比较错误地复用短分支322pt视口，长分支实际343pt，已按当前布局修正，保留原失败。流式长表格完成解析和1080→900pt宽变均检查尾部，显式关闭锚点的反例失败，恢复策略通过。测试还保护隐藏marker不覆盖阅读位置。

- 04d32e2f正常包对屏外历史标题发出AX聚焦后仍出现持续事务刷新，75/76主线程样本在flushTransactions链；因此VO范围稳定判断不足以关闭缺陷。已保存7消息/2attempt与前快照相同，正常Quit未完成后仅定向恢复32048，旁白恢复关闭。
- 后续最小对照将持续尺寸锚点替换为SwiftUI显式ScrollPosition底边请求，保持原异步ticket和身份校验。自写document底部路径已撤净，未提交。旧“到底部”指针组件在04d基线也失败，补明active/key窗口前置后确认前置不成立；该一项明确skip，不删行为断言，改由正常App补验。其余5个原生宿主XCTest及17个Swift Testing通过，包含真实末行、流式解析/宽变、短长分支、隐藏宿主和精确阅读身份。
- 非实施者发现搜索Task.yield前仍可能执行旧bottom请求。05caa58f同步取消pending并撤跟随，bottom闭包拒绝当前searchJump，切会话/隐藏/重新出现清旧edge；5项受影响复测通过。05caa58f正在正常签名复验，尚不计最终原生通过。

- 05c正常包真鼠标上卷→到底部通过。旁白正文段落、复制代码、代码与结尾读出，复制45行与原代码相同（含原代码末尾换行）。38543正常Quit消失→38743同版冷开通过，冷开后原生截屏没有CUA引入的WindowSharingSessionButton额外AX窗口。该系统捕获窗口的导航影响与D页面分开记录。
- 05c专属32MiB卷写满后编辑保存报ENOSPC，原聊天字节相同。关闭只提供继续编辑/保存并关闭，面板与草稿保留。释放填充文件后重试保存只加同一个消息，原6条消息/2次attempt保持。c683冷开7条消息的文件字节相同，再由稳定VO Space进入编辑、Esc取消并再次打开，保存新分支后VO Space再次打开新消息编辑，最终8消息、2attempt及全部旧前缀保持。
- c683修命令桥同窗替换解绑。真实NSView A/B反例在旧实现有4断言失败，修后16项通过。原Key/Sheet/Child/隐藏门禁保留。正常包在VO编辑往返后系统Open/Save为可用，Cmd-O实际打开并切换精确项目。现场旧菜单禁用不单凭源码反例归因。
- 显式edge方案仍在部分屏外AXFocused准备中卡住，且正常项目打开曾出现历史区空白，因此1c2f37ed撤回该实验，恢复原尺寸锚点。独立保存/焦点/命令桥修补保留。19项复测通过。直接写标题AXFocused尚待核验settable及与旁白自身查找的区别，不再将未资格化准备动作作为用户导航证据。

- 屏外标题AXFocused的settable实测为true，另有AXScrollToVisible与AXShowMenu，先前“待资格化”现已明确。改走旁白自身VO-F，向真实AccessibilityVisualsAgent查找栏输入唯一标题后仍复现持续刷新。21d较早正常包在独立克隆项目上同样复现。因此这不是CUA捕获失败，也不能单独归因c3的新代码。两次均按保存快照核验恢复专属实例，旁白已关闭。后续语音段用EXIT清理保证关闭，系统音量不变。
- 8dc3a22a仅对工具栏ViewThatFits候选进行焦点存储隔离。键盘、旁白、menu焦点和mounted各归当前候选，父显隐状态不再用于候选登记，复制状态/尺寸/命令保持。12项组件通过，非实施者复核精确token、卸载与compact回退。仍须同一真实Find决定保留或撤回，未先计修复通过。

- 8dc候选焦点隔离在真实VO-F仍失败，403fed撤回。24dda仅重试原生段落同宽失效守卫，14项组件覆盖文字/字号/行距/零宽/附件，但相同正常VO-F仍卡住，640bd再次完整撤回Vendor源码、patch与测试。产品净树恢复为1c2f37ed；撤回并不回退其他累计成果。
- 反证进一步收窄。真实滚轮先上卷80pt并出现“到底部”，即已退出跟随，VO-F仍卡住。旁白自身查找普通屏外段落“Synthetic review content.”同样触发持续GraphHost事务刷新，不能只归因heading trait。阅读位置保存只写非Observable快照，未发现自动恢复闭环。当前9b7993cc诊断包仅记录最多64次实际scroll/根出现消失，不含正文，完成后撤除，不作产品交付。
- 1c2正常Release补验。相同Fields四节点、1080×612、中文、100%及同样页面预热顺序，241事件/81观察单段宽差中位12pt、p9516pt、末事件10pt，回到1080×612。没有稳定收益结论，性能仍开放。普通App长历史图B9-F6-07-r1、画布08-r1、编辑09-r1及英文10-r1直接会话展示。
- 1c2冷开准确QA项目，8消息/2合成attempt逐值等于c683保存快照。VO Space→Esc→VO Space再次打开同一消息编辑，随后旁白关闭；英文编辑取消后AX焦点准确返回6D537E5E消息的Edit。未编辑原正文，恢复中文，Cmd-S与正常Quit完成，PID49613消失。最终保留产品树定向复测21个UI方法及1个Workbench方法通过，未将旧各轮数量累加。

- 9b归因包真实VO-F查找SwiftUI代码“sample30”同样复现。最后一次D主动滚动uptime331423.427706，Find的Return为331445.750646；之后已插桩聊天scroll调用及转录区出现/消失事件均为0，探针只有5条，未达64上限。故本次持续循环不由D阅读恢复反复发scroll构成。b3c7cb18撤净全部17行诊断。首次构建因指定产物父目录未建立被门禁拒绝，建立准确外盘目录后正常构建，失败记录保留。
- f02ff683仅撤内层Markdown重复的message.id作单变量比较，外层ForEach/row ID、准确版本及缓存保持。非实施者核对正式ChatMessageContent只有该父层入口，其他固定夹具及直接Markdown编辑器不受影响。尚未以此源码风险认定旁白循环根因，正常复验后决定保留或撤回。

- f02正常VO-F仍持续刷新，dc4981e0恢复内层ID。没有为“ID清理”保留无收益实验。9b/f02专属已保存实例按正常Quit尝试、准确身份/保存快照核对后定向恢复，恢复不计正常退出通过。
- 最终49613正常Quit后由桌面冷开52517，启动09:06:05 JST，准确1c2路径/Bundle；QA项目8消息2attempt与退出前文件字节相同。旁白设置实读0，只有这一个D进程。当前冷开图B9-F6-11-r1，其他图号07—10与其同生产。17个核实归属且未运行的旧候选目录已移到系统可恢复废纸篓，专属项目、模型和证据保留。完整身份/摘要、清理映射及远端读回留CurrentD receipt和本轮受控证据。

</details>

## 当前接续 COPY-B9-RELEASE-CLOSEOUT-20261104-r1

本轮从完整交付 `c25d98b6f82c96d56028e0bc7953f3aad5314f45` 接续。指定工作树和远端分支一致，开工时索引与工作树无未提交差异。主树个人 scheme 单独保留。任务包 SHA256 为 `306b7716988a0c3f39e2fa4b3d4d055ea44b8f915e033935601b3eed2d8f35b3`，原包、同版图和动作记录放在 AgentTrials 的 `run-20261104-copy-b9`。B1—B8、已核收的只读报告、en-US 语音及本地支付证据按已验范围沿用。

顺序为正常包 resize 基线与具体绑定调查、B9 导入导出与节点、重跑/对比搜索来源、定向回归、D1—D5 决策材料及正常签名包交审。11月4日开工时没有 D 进程，通过桌面入口启动准确的 328d 正常包。Fields 专属项目使用四节点、0 连线（按保存图核对，含三个数据节点和一个资产引用）、中文、左栏展开、右栏收起的场景。初段横向 241 个拖动事件、81 次观察，起终均 1080×612pt。窗口与计划宽度差中位 14pt、p95 18pt、最大 20pt。后续对照须保持这些条件。

### 工程与复核

- f9a0900a 导入/导出与备份。预览、选择及勾选使用表单的临时状态。真正的导入保存失败才保护已经创建的会话，按原 importID 重试保存。新原因由类型、数量、消息/字段与正式双语资源展现，旧历史原文保留。HTML 的语言与三个角色标题取自导出时同一份展示参数，实际文件沿原导出事务写盘。
- f9188c8c、36a63634 自定义节点。组合确认核对准确选区/图/版本，已知输出类型在实际提取前核对。配置过的资产容器及集合来源保留准确 schema。输入输出展示区分文字值与文字资产，可修改显示名。已有外连所用输出固定保留。两个复制入口均传入当前语言的新副本后缀。
- d809ce31、71b0ade5 搜索来源。派生记录沿同会话、同提问的既有来源 ID 有界追溯，检测环、缺失及冲突。气泡和详情共用投影。一次来源缺失的负索引绑定到单个准确数组快照。真实查网活动仅属于发生查询的请求。41d50daa、98d75771 对比在读取冻结媒体时共用准备归属和取消，失效请求停止，旧 Stop 不会取消后来取得执行权的请求。
- 非实施者复核固定差分。4ce490a8 补优先识别未完成的空正文消息、限制不可信消息序号、按真实包装/数组/转义键展示 JSON Pointer。79c1597c 补边生成边累计的 2 MiB 省略详情预算和 4096 项上限。小于文件限制但展开路径超限的反例在首次预览被拒绝。实际 ENOSPC 检查中发现关闭提问不相称，改为同一保存回调。首次构建前检查因使用不存在的 NSSavePanel 属性失败，改用正式 accessory API。坏树此前受字典遍历顺序影响，已优先验证父链并保留原反例。
- 定向验证实际终结。导入/原件/导出组初次编译失败、第二轮有一条坏树顺序失败，修正后21方法通过。候选复验 38 个 Workbench 和 27 个 UI 方法通过。备份选择、重跑/对比、当前设置重新生成、取消等按受影响组复测。没有运行全模型矩阵。中英文5542键一致、无重复、占位符匹配。任务书八组及来源说明共60对批准文本均在正式资源找到。
- 性能实验 afe1632d 的两个闭包从捕获整个浏览器改为持有原状态和滚动键。两份正常Release同场各三段，跟随 p95 均为18/16/18pt，严格条目比较加 FunctionalLocation 样本50→47。段内同宽停留未一致缩短。eb244a19撤回，该提交到79c1597c产品差分为空。原始数据与下一次判别见[性能分区](../investigations/D-PERFORMANCE-ATTRIBUTION-01/regression-20261022/README.zh-CN.md)。
- I015/I016。71b0正常包将专属32 MiB映像填至0可用字节，预览提交失败时旧聊天文件完整保留，重试后只多一个准确会话、2条导入消息、0次生成。原目录被同路径新目录替代时拒写，替代目录为空，原inode恢复后草稿保存成功。正常退出后干净卸载、重挂，项目聊天字节相同。初次自定挂载点被拒，改用系统默认挂载点完成，无提权。该用例覆盖受控真实空间耗尽、目录身份及重挂，物理设备意外断电仍未验。
- D1—D5 的事实、备选、成本/数据与具体阻塞已归入[发行复现材料](../RELEASE_FREEZE_TRY.zh-CN.md)。本地有效身份预检为 Apple Development 1，Apple Distribution 及 Mac 商店应用/安装包分发身份各0。历史开发 Archive 沿用。本轮最终正常包另核签名与包内身份。用户尚未决定正式商品/定价、公开主体与 Store 提交。

### 正常包发现并修正的备份缺陷

98d75771 在真实 v4 项目中以同一会话生成了 Markdown、纯文本、HTML 三种文件，HTML 为英语角色标题，包含规则并转义正文。选择“备份此对话”时却返回源归档无效，没有产生备份。12a819d0 让单会话投影与工作流读/写共用已支持的 v1—v4 范围，仍仅选取所需资产依赖。只读复核还发现未知工作流会被空归档替代。de6dbf40 对未知格式、节点或字段保留原来只读原因并拒绝生成不完整的会话备份。无工作流快照的项目继续按有效空图处理。最终 35 个受影响方法通过，含 v3/v4、v0/v5、未知操作/字段、当前及历史资产身份、完整恢复。新增一个错误摘要后语言资源为中英各 5543 键。

98d75771 实际导入时同一 32 MiB 测试卷可用空间为零，导入失败后原聊天文件逐字节不变。点击关闭只给出继续编辑或保存并关闭，再次保存失败保留对象与具体诊断。释放测试卷填充文件后选择保存并关闭，仅增加选定的 B9 branch B 会话，2 条消息、0 次推理，既有两会话内容相同。B9-02 标题、选择另一条后许可复位、单项预览直接取消和英文错误详情已实测。此证据与后续最终包截图分别标注。

### A01—A24 分级回执

| 项目 | 工程和证据范围 |
|---|---|
| A01 | 主树个人 scheme 工作区摘要 ca3635d8 保留；分支开工对象与远端一致，祖先检查退出 0。沿用原只读审计与实际 Speech 授权。 |
| A02—A03 | D JSON / Open WebUI 解析及导入夹具覆盖。正常 App 对 Open WebUI 当前分支的预览和选择、切换后再次授权、受控保存与会话身份读回见 V1。 |
| A04—A06 | 结构错误和限制反例含非法/超预算/重复键/坏树/未完成及诊断优先级；旧说明与新消息/字段/原因区分。实际非法 JSON 和真实 ENOSPC 的首次保存、失败保留、只保存重试分别验证。 |
| A07—A09 | 三种分支导出走实际目标授权。备份单独包括草稿，独立恢复；未知源不允许无声遗漏。路径、语言、隐私及恢复证据见 V2，其他分支/历史记忆和身份边界另由持久化反例覆盖。 |
| A10—A12 | 发布前核对选区、版本及准确包含对象，分清文字/文字资产，已有外连保留，失败不改图；固定引用、可编辑副本与已有 Undo 走原控制器。组件与正常操作分别记录于 V3。 |
| A13—A15 | 原查询失败、无结果、取得资料共六次冻结重跑/比较，测试实际查询次数增量 0。普通重新生成重新取当前设置；无历史、防环、同会话同提问、冷读、取消及失效均有反例。V4 使用受控生成记录，无新增外网或模型运行。 |
| A16—A17 | 正常签名对照各三段；采样与截图、构建分开。绑定捕获已定位到浏览器滚动键，但未证明是 resize 主要开销。原始成对 p95 完全相同；撤回实验；I017 仍开放。 |
| A18 | 已保留节点局部拖动、字号缩放、原生编辑器和保留宿主。旧 328d 的四动作及真实拼音/Undo 成立；最终包另见 V5，截图不能计作速度测量。 |
| A19—A20 | 71b0 的目录换身份拒写/恢复、卷安全重挂和 98d 写满/保存通过。未模拟物理断电。既有本地支付跨进程恢复和退款顺序沿用；跨设备真实账号、自动退款事件及服务方对账未验。 |
| A21—A22 | 真实包依赖、签名与 D1—D5 见发行材料。八组入口映射在 UI_CAPABILITY_WIRING；下一批尚未审阅，仅保留入口。 |
| A23—A24 | 正常 Release、分组提交、非实施者只读复核、最终包和交付回执分开登记。本机开发签名与本地验收不构成商店交付。用户视觉审阅待接纳。 |

### 最终正常包与原生证据

生产 `de6dbf4071443740053110b283381edcb367a270`，Apple Development，Release 通用包，七引擎、零权重，通过深层严格签名校验。产品源文件集 SHA256 `ffd77eebc7a39ab099d02ff444ae49a9c398f1eb14cd5b5182441c63a4f0d1ec`，资源清单 `a85e58b9c30a8adb9756d0392c6373a19d4b76f8822e4e88d3ea24f4bbbe43f9`，可执行 `3afaa616d9d8d626e9c34e4bff78d672b621497f2c7ac43481d067ca46d7a287`。prepared 构建器自身字段 runtimeVerification=not-run，以下操作在另行启动的正常签名 App 中完成。41d 的中间打包因修正只读复核发现而主动中止。

| 图组（均为 de6dbf40，D 主窗口1080×612pt，2×，专属数据） | 实际动作与结果 |
|---|---|
| V1a—d · 英/中导入 | 英文单项直接关闭；无效 JSON 摘要和原始系统诊断可展开。中文多项切换清除许可，第二项显示“本次无法导入的内容”。D JSON 导入保存时专属卷实际写满，原文件字节相同，保存并关闭再次失败仍保留。释放空间再次保存并关闭，新会话 30D7CDC5，原 system 规则、2 条消息、0 次生成，其他三会话完全相同。Open WebUI 实际提交见 98d 的同路径记录。 |
| V2a—c · 分支导出、备份及冷恢复 | de6 在同一选中会话分别写出中英 HTML。lang=zh-Hans/en、对应三种角色标题、回答规则、HTML 转义及 CSP 已读盘，两份均排除未发草稿。98d 另亲跑 Markdown 和纯文本。de6 保存 B9-final.dbackup 后通过“项目文件与备份→从备份恢复”创建新项目。源有三会话，恢复项目仅 D6F5455F，消息和原草稿相同，未来记忆读取为空；项目实例 D515459C 与 ACD486DD 不同。 |
| V3a—e · 组合与版本 | 真实打开编辑→节点编辑→组合表单，更换输入展示名，已外连的输出被锁定保留。一次替换后两条外连、0 运行。创作→管理自定义节点实际添加固定 v1、复制为可编辑工作流、调整显示名并保存 v2。原图两实例的 v1 身份和摘要 1fc6e275 相同。V3e 英文窄窗展示两行版本与独立动作。 |
| V4a—b · 原搜索与沿用来源 | 正常包打开含三个确定性测试回答的项目。第1条显示原请求搜索失败，第2、3条分别为重跑及比较，显示沿用原输入、未重新搜索。本轮未调用外网/真实模型验证这条来源投影；调用次数由确定性测试单独证明。 |
| V5 · 画布与编辑 | 空白在指针模式无平移；切手形后原生空白连续拖动使三节点各同移 (190,264)pt。真实节点拖动 (409,103)pt，另两节点零位移；节点专用 Undo 复原。100→400→100，两个侧栏收放；工作区切换后同一编辑器中拼音 ni hao 经 Space 为“你好”，文本 Undo 去除、Redo 恢复，未发送。真实系统 tooltip 及旁白字幕/键盘“更多”按 I012 记录，临时旁白恢复关闭。 |
| V5g · resize | 最终版同 Fields 项目/中文/四节点、左侧模型页展开、右侧收起，单段 241 事件，81 次宽度观察。中位14pt、p95 20pt、末事件14pt，回到1080×612。此终验独立于三段对照，图片仅供查画面。非实施者复算宽差与节点锚点，再核对最终生产、三个摘要和冷开身份。 |

84165 正常 Quit，PID 消失。桌面别名冷开 84595 后，显式打开已恢复的独立测试项目，确认唯一会话、消息和带“你好”的草稿，退出前后聊天文件 SHA256 均 `ee58b559fa785a478e3b656ad525420e6339bff5a8a570b140f1f0fc470b99ee`。专属测试映像正常卸载。四个已确认退役的试用 App 包移到可恢复废纸篓，项目、证据、模型与个人 scheme 保留。工作分支远端读回与当前交付提交的一致性见桌面候选 receipt。

## 当前接续：CLOSEOUT-REPORT-COPY-B6-B8-20261102-r1

2026-11-02实际起点/远端1825b6a0ffcb1d5e372f087208f4ea520464caf3，正常包生产3ff94ad4；原树无未提交产品改动、无运行D，主树个人scheme保持。Lead唯一写入/Mac，其他仅只读。包SHA256 2950de59bbfb8644d60e86e878901994d591b6dfe05c34c16937bb033812bde9，原文/证据固定在AgentTrials `run-20261102-closeout-copy-b6-b8`。

- 沿用：上一轮A1、支持记录客户端及2本地StoreKit方法、3ff真实ACE同权重许可/保存冷开与预检；不重做。
- 本轮：B6搜索异常严格降级/取消保护及8组文案，随后B7/B8各8组真实接线；补可执行resize/恢复/发行检查，最终同版Release和中英实图。
- 初次有界定位（当时未核收）：已读当前/主树跟踪与未跟踪文件名、本地refs相关历史与远端分支名、已知AgentTrials及Downloads/Documents交接文件名；仅命中引用。未扫描模型/全盘或其他活跃树，不声称报告不存在。请求准确文件/链接，只阻塞报告差分接收；不以内部复核替代。
- 报告接收更新：用户指出桌面后读取 `/Users/lfrledh/Desktop/D_READONLY_PREFLIGHT_11637899.md`；SHA256 feab867ab5e9125968c1d1c48a2f0fd9c3d121a30ff9fc2cebc096e4543a7e2f，正文READONLY-PREFLIGHT-20261030-r1、审查11637899、日期2026-10-30匹配。未署作者具体身份、Git承载提交未知；原文固定于本run一次，不并入旧分支。对1825差分：R1-02原生依赖登记差集、R4-01语言包错误、R4-02发布节点错误仍成立，合入I027/I013本轮修；R5主体/A1及A2主体已解决沿用。退款撤回/部分退款先核SDK证据；其余发行/账号/矩阵限域保持，不将旧报告当新产品缺陷。
- 证据与剩余按原D-I维护；批准实施不等于用户最终接纳，不合并/上传/发布/收费/部署。

### 本轮实施检查点（2026-11-02；原生验收尚在进行）

- 9a01eee6：报告R1-02的已观察原生依赖必须全部登记，重复身份／未登记／摘要不匹配拒绝；6个Python3.12包装测试通过。第一次系统Python3.9失败与TMP别名失败保留，不算通过。
- 3ed5f3a1：报告R2退款快照按平台signedDate排序，准确记录可选退款比例／类型，撤回退款保持同笔购买身份；旧JSON不提供平台事实。Keychain按签名摘要有界保留，旧购买／撤销槽同凭据幂等，冷开旧回调不覆盖较新证据。2MiB／4096项上限、保存失败不finish、账户及恢复代次保护保持。部分退款／撤回为组件事实测试，尚非StoreKit平台事件实测。
- be151a55：B6—B8的24组正式中英文本与消费者接线；共享Controller／资源／状态按依赖合并一个聊天提交，与支付和包装分开。报告R4语言包错误及自定义节点名称错误一并走稳定键、保留原诊断；用户名称和历史原文不批量重写。
- B6：软件强制搜索的服务错误／超时／无结果／网页失败保留提示后仅生成一次；取消、失效、改输入与保存错误不降级继续。提示保存在准确attempt，保存重试不搜索／推理。MCP按实际调用分三态记录，响应或发送回调只作正向证据，未回调不冒称未发送；停止空闲连接不继承旧调用。
- B7：来源失败按真实文档ID／名称投影，排序预算键独立；摘要与记忆启用／永久停用保持；辅助阶段按会话归属，冷恢复pending保存可取消且不重推理。B8：语音状态复用完整准入，保留宿主重新展开／应用激活按事件刷新；附件仅选择不构成脏编辑；字段路径、首次／版本保存与预览许可保留真实身份。
- 非实施者已检查真实差分并发现、修正：辅助冷恢复取消／owner、语音alias／重新展开、回答默认名、Keychain冷开和旧槽去重、MCP缺回调三态及空闲状态。最终复核另发现非MCP错误误带远端未知字段，7bd0d7ca已修并经17方法及独立复核；未把复核摘要当亲跑。
- 定向终结：36个UI语言／Tip方法通过；179个Workbench方法中2个新增测试初始期望遗漏既有可信边界包装／提交后附件冻结，修正后search-tool17方法全部通过，其余原通过沿用；实际官方loopback MCP10方法通过，非付费／无外部凭据。6条旧Lifecycle断言按既有B2/B5语义修正，整套生命周期通过，未回退固定模型、自动许可或A2。
- 本机Xcode27.2缺Metal工具链导致最初编译前失败；用户授权后官方Metal27B47组件安装成功，未改系统策略、未弹新增本人批准。这是首次构建前历史检查点；后来c7d正常包亲跑见下，桌面3ff入口尚未替换。
- c7d310cc：9a初版仅检查生成入口且漏列FFmpeg自有七库，未视为完整关闭。现在生成／prepared复用／实际Xcode消费者共享有界契约：19库准确登记、文件集合、源摘要、VMAF两处来源与签后摘要、FFmpeg来源配方及许可正文均校验；无前缀通配。29 Python方法与新七引擎资源集通过，独立只读复核无阻断。测试round3因TMP目录未建立失败，建立受控实际目录后round4通过；不削弱symlink保护。既有引擎字节未改，只在新资源集补准确来源登记，原cache保留。
- 7bd正常包亲跑：专属会话16058CCA…／attempt8362DF6B…，未设Brave凭据→搜索失败提示→同Qwen Q4真实生成一次；到既有256token限长，保留思考而无正文，不算完整回答。保存后正常Quit→同包冷开，准确会话JSON逐值相同，2消息／1attempt／1工具，无重推理。过程中ScreenCaptureKit -3812与显示scale由2×变1×同时观测，非锁屏判断；已授权窗口截图通道可用，有限重绑后AX恢复。原始图V1-中文-r1/r2和冷开JSON留本run；最终包仅包装后继的相关证据沿用，并另取同版画面。


### 正常候选增量（c7d310cc；同版实图／动作）

- 1080×612pt／1×60Hz，PID31289启动2026-11-02 11:02:56 UTC，准确CurrentD/Copy-B6-B8-c7d310cc/D.app；Release正常签名、七引擎零权重，exec 5b2df2bb33d95b64e7bca3c841c483d62f11e82ac95574e624545aa26268390b。V1中文r3、V2中文r1、V4中文r1、V5中文r1直接会话展示；截图不是性能证据。
- V2：专属新记忆保存后条目许可=false、两对话范围=false；明确停用后正文/历史保留。用未采用partial作为摘要来源被拒绝，未绕过；手写有效摘要保存的组件证据沿用，不能把此次拒绝算成功保存。摘要原生编辑器删除→Cmd-Z恢复→Shift-Cmd-Z清空已验。
- V4：不指定格式→D示例仅编辑，磁盘仍无format；点击Apply后准确schema保存，再显式恢复automatic。V5：独立HTML资产JS默认禁用，勾选不执行、明确刷新才执行；改正文后许可归零。首次保存revision1、再保存revision2，共同逻辑ID／不同输出身份，原消息/attempt/tool逐值不变。均为手工测试内容，不是假模型产物。
- V3准备：已装Samantha系统声音产生约2.052秒、22.05kHz单声道Int16 WAV；未冒充真人输入。正常App选en-US并请求Speech授权，系统本人提示待处理；尚未导入／转写，不算ASR通过。
以下是c7d验收后的源码／测试后继，不在上述c7d画面内：

- 6d7cc496：现场发现旧提示误指右侧资料；改为真实左侧素材，稳定键／3个调用资源位置保持，5498中英键／重复／占位检查通过，独立源码复核认可为B7事实纠错。
- 20fcc1a0／36518914：支付测试补平台序列总数、verified/unverified与一次history/latest对照；自动退款断言在显式查询前冻结，原断言保留，不把同步后事实算自动成功。独立源码复核无阻断；updateTotal含购买阶段，不能称退款后事件数。

- c7d专属会话已保存，准确PID31289收到正常terminate请求并结束，没有强退；Speech系统请求未代选。英文、resize、真实ASR和字段交接等具体原生缺口仍保留。
- 365平台复验：新宿主PID34016／34070／34102，Swift Testing实际1失败／1失败／2通过，不能误读XCTest外壳0项。首笔已验证购买后unfinished总0、unverified0，后续未恢复；退款观察总0（含购买阶段），自动快照账本未撤销，之后all/latest才有verified撤销。已finish消费型丢账本恢复、明确刷新退款两方法通过。自动更新与真正跨进程unfinished仍开放，不归因本轮合并、不撤回校验。Release+enable-testing宿主不是普通App，0真实收费；非实施者核实际日志和xctestrun，无混宿主或零方法误判。

### 2026-11-03接续检查点（同一轮，尚未最终交付）

- 普通36518914：1080×612pt／1×60Hz、英文切换即时生效；V1/V6英文搜索失败与partial原因、V3附件选择、V5冷开资产v2均为真实窗口并直接展示。只选择B8专属附件再关闭，无伪保存确认、无自动添加；v2内容未改，JS许可false、静态预览、保存新版本禁用。Speech重新选en-US仍为notDetermined，未重复请求；真实ASR继续仅受该本人步骤限制。
- 365真实输入：手形空白平移50×110pt；Qwen节点单独45×30pt，其他节点不动，Cmd-Option-Z恢复；100→400→100缩放、双栏收放及Cmd-S完成。初次CUA误用屏幕坐标落到右栏，保留为工具坐标失败；后续按窗口坐标验证。不是FPS或所有原生路径通过。
- resize同场三段：前两段无采样，第三段8秒Time Profiler；均241个60Hz计划事件／81次CGWindow观察，窗口1080×612→观测峰值1305→1080×612。输入计划误差中位3.20/1.82/2.24ms，几何差中位18pt、p95 24/22/24pt；末次事件仍差22/16/24pt，0.5秒后恢复。几何查询中位约8.5–9.5ms，不称零干扰或呈现指标。
- h3输入对应trace 1.435–5.438秒；3804个主线程样本中3474含layout、2280含ViewGraph更新，四段持续布局。163个样本含库条目全值比较；隐藏聊天measure43、IME强制layout65只作次级线索，未删输入保护。非实施者复核时钟和栈，未把出现次数当唯一根因。
- b4d6ac0b因果候选：详情失效观察仅检查当前key是否存在；无详情不取数组，不再为此观察器比较完整值。编辑、标签、导出与详情内容仍取最新对象并作精确校验。27个库测试通过，含header／同ID新内容／删除／关闭不读；初轮测试宏提前求值造成2个计数失败，改为先计算后断言，未改预期。正常包同条件收益尚待复测，不能提前关闭I017。
- aa98c1b5测试增量：无TipStore的单一原生退款监听实际仍0事件，随后平台历史有已验证撤销，1方法1失败保留；购买前后.require已限定本地Xcode环境／准确商品与bundle。另增加显式两阶段跨宿主unfinished：检查点绑定完整平台身份、不能重复prepare先清交易、恢复前平台前置失败即停、不重购，恢复后还查finish；当前尚未执行，不冒充冷开通过。
- 随后实际两阶段终结：PID40676准备已验证未finish交易并结束，PID40703使用同一隔离测试会话，未reset/clear就读到平台保留的准确交易（unfinishedTotal=1）；完整购买时间／originalID／商品／环境／账户／bundle匹配后才启动D owner，账本准确1笔、交易退出unfinished且总笔数仍1。两方法均通过；这是本地StoreKit测试宿主真实冷开，非正式账户／跨设备。原同进程unfinished=0失败与自动退款0事件仍原样保留。
- 以上测试／性能候选与本轮已批准B6–B8同线，原1825继承不变；桌面旧入口仍待最终正常候选核对后切换，不覆盖运行包。

#### 随后复验与撤回

- b4d正常App，PID41925：系统拼音真实n/i/h/a/o形成marked text、Space提交“你好”，Quick→Workflow→Quick后文字保留；文本Cmd-Z清空、Shift-Cmd-Z恢复，未发送，最后Undo清空并保存。V6英文r1/r2为同版1080×612实图，不以AX填字代替组字。
- A20正常App：从既有`AnswerField-9930…/Fields.dbackup`经系统恢复面板写入本轮唯一`Files/B8 Fields Native.dproject`，不改原备份。Quick/Structured已采用回答→更多→保存结构化字段→选择字面`a.b`→保存并加入工作流。新资产92EA3DB8…／节点95D85D94…，值“新 é 🎨”、路径数组`["a.b"]`，source指向准确采用版本A49D6570…；父回答/消息不改，运行/任务仍0。该内容是已有合成结构回答，不是模型新生成；本次完成真实App命令与落盘。CUA文件菜单索引过期，改用已授权准确PID的原生AX/CGEvent；一次CG命中发现系统提示遮挡，未发送该鼠标点击，菜单随后用准确AXPress执行，不能把此项算全程鼠标通过。b4d保存后正常Quit，41925消失。
- resize b4d三段与365持续几何差中位均18pt、p95不降；完整条目EQ样本163→176，主要仍经FunctionalLocation比较。独立复核不支持收益，37f14c12精确撤回b4d产品及专属测试，不把它作为正式优化；具体条件/反证见既有性能报告。窗口resize仍未达标，NODE/PAN用户改善与ZOOM多数满意的事实保留。
- 两阶段StoreKit首次通过只排除了准确verified目标；独立复核要求同时排除unverified及其他unfinished。已补总数/未验证计数和最终三条件，另用新隔离会话复验；旧结果不改写为更强结论。
- 328d1aa0终结：新的隔离StoreKit session，PID43900准备并退出，43965恢复，两个实际Swift Testing方法各通过。恢复前平台保留准确unfinished=1；D账本确认后unfinishedTotal=0、unverified=0、exactRemaining=false，总交易仍1、未重购。仅本地Xcode平台范围，不称普通Release/正式账户通过；自动退款0事件缺口保持。正常最终Release从328d另建，测试宿主不交付为产品。

### 最终正常候选328d1aa0（2026-11-03）

- 生产完整SHA `328d1aa0d2bb2dadf142f85877d8ff97f3a7ae6c`；Release/-O/WMO/DEBUG_DYLIB=NO，通用架构、Apple Development Team3V4T79WLQS，七引擎/零权重，strict/deep重新通过。正常包不含StoreKit测试环境。执行SHA256 `62c925025a19dfa342a8c0be2d3305cbbbfa70a8b08f04905c65672fa7c5bdb0`；产品输入`08a45ce79a619b1b09e592e008f4ca831e507b2508bb737f228f4fbef08c6e11`，资源清单`a85e58b9c30a8adb9756d0392c6373a19d4b76f8822e4e88d3ea24f4bbbe43f9`。
- 候选 `CurrentD/Copy-B6-B8-328d1aa0/D.app`；PID45162启动02:30:31 JST，专属项目保存后正常Quit并确认消失。桌面“D 最新版”改为该准确包，实际从别名启动PID45707/02:51:52 JST，再明确打开专属项目；不是自动恢复项目通过。现场仅该D应用实例，历史PID不复用；无新文件授权请求。完整交付为本节所在文档提交，远端精确读回与外部receipt记录，不反写已签名包。
- A09普通App：本轮独占localhost官方MCP测试服务，明确许可/连接后无调用；add_numbers(17,25)→42，test_error_handling→真实服务错误，test_progress发出后停止→本地已停止/远端结果未知。三条准确记录落盘，原2消息/1attempt未变。空闲断开、服务进程正常结束；冷开许可未启用、无重连/重放。非私人服务/付费请求，不能由本地停止证明服务端撤销。
- A11普通App：原始44字节合成回答导入搜索资料，初始未选；明确勾选后搜索original→采用片段→保存→从搜索资料移除。范围与待发片段清空，原件/副本SHA相同、消息与尝试未变；不把移除检索资料当删除文件。
- A13普通App：有效已采用来源生成手写摘要94B48BBE…，r1默认false；明确启用r2，编辑新版本r3保留true，再明确停用r4。冷开保持版本4/false、两条覆盖消息和准确采用来源，未运行模型。此前partial来源拒绝仍是正确反例。
- A18–A19：最终中文附件选择已有资产后关闭，不添加、不发送、不弹伪保存确认，冷开attachments仍0。格式示例仅改编辑器，Apply前磁盘仍automatic；Apply后准确schema，随后明确恢复automatic，冷开保持；原历史请求格式与回答不变。
- A20普通App最终新增对象与b4d历史分开：字面路径["a.b"]、值“新 é 🎨”，通过“保存并加入工作流”产生资产8B6B7BF4…及节点CA5C7EF2…；完整来源指向采用版本A49D6570…，typed Codable记录/原始摘要均核对，runs/jobs=0。合成结构回答不是本轮真实推理。
- A21–A22：独立HTML成果63579609…首次v1/151字节、v2/167字节，输出7934429A…/CA9989E2…不同，v2父源准确指v1。JavaScript默认关、勾选不执行、刷新才执行；编辑复位许可；冷开v2原文及静态预览保留，JS=false、无改动保存新版本禁用。不访问网络或外部文件，原回答/attempt逐值不变。
- A24最终正常App：系统拼音实际n/i/h/a/o→marked ni hao，Space→你好；Quick→工作流→Quick保持，Cmd-Z清空/Shift-Cmd-Z恢复，最后Undo清空不发送。3节点/0线合成图，目标单独+50/+30，其他不动，Cmd-Option-Z恢复；手形空白全图+40/+30往返，100→400→100，双栏收放。只证明真实动作归属与终态，不是连续流畅/FPS；resize仍按365/b4d无收益和撤回结果保留。
- 冷开保护：quick-chat会话逐值相等；项目首次整文件比较因正常退出保存产生revision/时间/快照代际变化未通过，进一步比较证明workflow仅revision UUID变，全部业务内容/图/资产/运行不变。字段文件初按纯文本读预期失败，按已登记D.WorkflowDatum.Codable.v1解码后准确值/源/路径/摘要通过；未为此修改产品或测试校验。原备份与44字节原始内容未改。
- 原生图全部正常328d、1×60Hz：V1-en-r1搜索partial(1080×612)，V1-en-MCP-r2终态；V2-en-r1摘要/V2-en-material-r2资料/V2-zh-cold-r3冷开；V3-zh-r1语音状态/V3-zh-attachments-r2附件；V4-en-r1字段/V4-zh-format-r2格式；V5-zh-permission-r1/run-r2/version2-r3/cold-r4/r5；V6-en-IME-r1/Undo-r2(1080×612)/workflow-r3。其余均1280×800，中英按图名标注；直接在会话展示，原图留本run不进Git。截图不证明动作/性能，动作与落盘记录为native-328-*。
- 在818e0d3c交审时，Speech仅到en-US“尚未请求授权”，没有再次触发或代点系统批准；实际转写/采用未验。resize、自动退款更新0事件、正式账号/跨设备/发行权利保持D-I开放。旧真实ACE与其他未变链路沿用，不重跑模型矩阵。
- 非实施者只读复核328包/配置、六份状态快照、最终字段/来源/原件摘要、四动作坐标及实图，无新增阻断；其要求区分b4d历史身份、保存代际、窗口尺寸和测试宿主的意见已纳入。复核者未另跑Mac或模型。
- 交付检查：五份文档153个本地文件链接、31个D-I身份、57行当前入口及diff空白检查通过；主树个人scheme摘要与本次接续保护点相同，未暂存。准确核对来源且均非运行的前交付3ff及本轮5个旧App包移入可恢复废纸篓；只移App，不删除项目/模型/偏好/历史证据。清单留本run `cleanup-old-apps-328.json`，正常328运行包不覆盖。

### 语音识别授权后补验（2026-11-03）

同一正常Release 328d1aa0，专属Fields项目及会话6751F199…。用户批准后重新展开语音面板，选英语（美国），D显示“可开始转写”。明确选入2.052秒合成WAV后开始识别。两次均得到 “The blue lantern is beside the window”，保存记录均为 `Apple Speech on-device` / `en-US`。

第一次点击“不采用本次转写结果”。待采用项清空，原草稿保持，来源附件为0。音频10EC4167…与转写3B191C55…仍可读。第二次点击“添加到输入框”，在同一草稿下一行追加文字并持有第二份转写D3FFCAD6…的准确来源引用。其父音频是ED122903…。两对资产逐文件校验，原WAV摘要保持。原2条消息、1次生成及采用版本逐值相同。

保存后正常退出45707，从桌面入口冷开50588并明确打开同一项目，草稿和来源附件读回一致。中文V3-r4展示待采用文字和两个按钮，V3-r6展示冷开后的草稿及来源数量，均为328d真实窗口1080×612pt、2×。验收覆盖en-US文件转写。没有使用麦克风。本次仅补验与回执，无需更换已签名产品。

### A01–A26分级回执（交审状态，未验明确保留）

| 条件 | 已取得证据与限制 |
|---|---|
| A01 | 1825累计祖先／真实remote／原工作树／个人scheme保护已核；本轮无分支全量合并 |
| A02 | 桌面指定报告原文、SHA、11637899审查基线已核收；承载Git提交与作者未知如实保留；后继差分接收 |
| A03 | B6/B7/B8各8组消费者与正式资源接线；5498双语键／重复／占位通过；实际中英菜单和保留页面增量见下 |
| A04 | 三种搜索语义分开；普通App软件强制与手动入口可见；无自主闭环假开关；请求边界测试 |
| A05 | 错误／超时／空资料／网页失败降级反例通过；普通App缺搜索凭据后真实Qwen生成一次，partial非完整回答 |
| A06 | 取消／失效／切换／关闭不迟到生成，手动资料保留及单次消息反例通过；未把UI点击当provider实调 |
| A07 | 正常保存Quit冷开同2消息／1attempt／1工具，原因保留无重推理；保存失败仅重试为受控测试 |
| A08 | 凭据状态与服务验证分开；超过8192输出保完整及目标／保存反例通过；无真实凭据写聊天或证据 |
| A09 | 官方loopback MCP10方法与发送／取消三态反例；328d普通App三终态/落盘/冷开未重连已补，未实调私人MCP |
| A10 | 小型工具／单位／时区既有执行证据沿用，本轮文本／类型ID定向检查；不冒称本轮重跑所有工具 |
| A11 | 资料范围／采用／移除／个人副本的保存与引用反例；328d普通App搜索/采用/移除及原件保护已补 |
| A12 | 精确片段集合／一次排序／非法结果／只保存恢复测试；本轮未新跑模型排序 |
| A13 | 新摘要不自动启用、来源／保存保护测试；partial来源正确拒绝；328d有效手写摘要r1默认停用、r3保留许可、r4停用冷开已补 |
| A14 | 专属新记忆保存默认不启用，明确停用后历史保留，普通App亲跑；许可三条件与旧版本反例 |
| A15 | 整理owner／冷恢复／标题标签并发保护定向测试；原来源可读；未新增轮询与全图投影 |
| A16 | 语音完整准入/事件刷新组件已验。328d本人授权后重新展开、选en-US可用，真实文件本机转写成功，冷开后准入仍有效 |
| A17 | 328d实际点击“不采用本次转写结果”和“添加到输入框”，原音频和转写保留，采用只追加草稿/来源，保存冷开仍为2消息/1次生成 |
| A18 | 声音设置独立、附件在途归属测试；普通App仅选择已有附件后关闭，无伪保存确认 |
| A19 | 普通App示例仅编辑、Apply才保存以后请求、恢复automatic；旧回答不变；格式失败反例 |
| A20 | 点号／Unicode路径数组、采用版本／保存恢复测试；328d实际Fields合成回答经正常App交接/冷开，精确字段与采用源已核 |
| A21 | 普通App首次保存v1、编辑保存v2，同逻辑ID／不同输出ID，冷开保留，原回答和attempt不变 |
| A22 | 普通AppJS勾选不执行、刷新才执行、编辑重置许可、冷开默认关闭；隔离边界安全测试沿用 |
| A23 | 本地原生依赖19库／七引擎完整性已补；真实跨宿主未完成交易恢复落盘通过；自动退款仍0事件；resize见实际对照 |
| A24 | 普通AppNODE/Undo、PAN、ZOOM、双栏与保存；328d真实拼音组字与跨模式文本Undo/Redo已补；不作FPS结论 |
| A25 | 当前入口有界、31ID原文及失败保留、报告只归档一次、无新译文镜像；最终链接／去敏及非实施者实际差分复核完成 |
| A26 | 正常328d签名Release/桌面别名启动/冷开完成；完整交付与远端SHA见本次提交及receipt，同版图已展示，用户最终接纳尚未发生 |

源码检查、组件、合成数据、正常App与历史沿用以上分别列明；未验项不因构建或截图关闭。

## 上轮串行接续：CLOSEOUT-SERIAL-20261030-r1

起点完整a9978ed68e8501a1048b9fa17f46204bd734b1e9，最终正常候选3ff94ad467fde285f8ad43017198a2fcc2d9f35c，Release/正常签名；本轮交审，具体未验不关闭。原工作树/分支沿用，Lead唯一写入/Mac；只读复核不操作桌面。准确当前入口见[CURRENT_ACTIONS](../CURRENT_ACTIONS.zh-CN.md)，余项只记[唯一D-I清单](../FAILURE_AND_PERMISSION_AUDIT.zh-CN.md)。

用户接续包已固定SHA256 3dd77c3361d3f56c9c68f8a0beb52fb420d2ce4613ebff2a0382f1d0cf53a81b，外盘queued原文不变。当前严格按以下已批准范围，不回退11637899旧审计快照。

| 段落 | 已批准范围 | 当前进展／验收边界 |
|---|---|---|
| A1 | 当前入口约40–80行；唯一D-I短表；任务历史归档；轻量语言覆盖索引 | 已整理：当前57行/任务209行/清单45行，原文三份归档；356本地链接检查，31ID保持，非实施者逐句/ID复核通过；其发现的31个历史锚点断表已修正 |
| A2 | 支持早期开发；已验证逐笔金额/币种/账户范围/退款/恢复，复用StoreKit | 已实现应用/环境/交易去重、准确金额/账户范围、Keychain凭据和历史恢复；15组件反例及2本地平台方法通过；正式跨设备未验 |
| A3 | 现成模型/文件/输入验收、正常包及发行预检、有证据局部修补 | 已补三份实际链接许可证；正常包ACE自动许可/同F32生成/入库冷开通过，16 helper/七引擎/零权重读回通过；其余矩阵缺口保持 |
| A4 | 复用发行材料，最小必要产品/账号/服务决定 | 不编造主体/邮箱/域名/价格；不部署/上传 |

支付成功与本地记录同步分开；未知历史金额不从现价倒推，应用/环境/平台账户隔离，凭据不进项目/Git/公开日志。正常Release与本地StoreKit测试区分；实测/夹具/源码/历史沿用/未验分别报告。

2026-10-30接续时只读11637899报告尚未收到；此历史状态已由页首2026-11-02核收记录替代。报告按仍成立／后继已解决／仅历史事实／证据不足／需决定分类，原失败预算不刷新。

## 本轮接手与完成索引

- 2026-10-30：上轮P/L/R/T完成稳定交付检查点a9978ed6，生产8101正常App已桌面冷开，R/T具体未验保持；随后开始本轮。
- A1迁移基线为该固定提交，原文完整归档及迁移/链接统计见[历史索引](../history/README.md#ui-closeout-20261030)。常驻入口不强制读历史。
- A1常驻三入口由4061行/840843字节变为311行（正文与索引；字节规模约26KB）；AGENTS及授权规程不变。原事实逐句保留，仅链接及历史声明变化；发现旧A–D锚点错误并定向修正。轻量覆盖索引只列模块/键前缀/代码/状态，无译文镜像。
- 产品、测试及本轮回执按组追加于此，不重新堆叠历史全文。

## 本轮实现与证据（2026-10-31增量）

- A1：e5ddeec7归并三入口，356链接/31ID/逐句历史保留检查通过；非实施者发现历史锚点破坏表格，已放回ID单元格修复。
- A2：0aec693d起实现逐笔支持记录；67ce5bc2补发行材料/许可证；59e2bebc将安全凭据I/O移到专用actor并核对await后的账户代次；2c0f5bb0修启动/面板同时恢复互相打断；3ff94ad4在记录范围未核对时禁止新付款。每笔金额取经验证Transaction.price（已含数量）、币种/时间/匿名应用账户；未知不猜，app/env/tx复合去重，原购买/撤销签名分槽。JSON及Keychain各2MiB/4096项有界，满额明确失败，不删除旧记录或提前finish。
- 已验证事实与可展示范围分离；本地文件不能自行认领账户或补出平台未知金额。启动/面板共用有限读取，重新激活明确重核；不自动调用refresh/sync触发账号认证。新购买、历史合并、同步错误与退款分别处理，支持记录不进项目/截图/公开证据。小面板增加必要双语同步状态草稿，随正式语言文件交审，不扩文案批次。
- 定向组件：15个TipStore方法通过（其中参数化重复回调2例）；3个notice与16个语言检查在未变路径通过。非实施者两轮提出支付状态被历史抢先写卡住、撤销签名被旧凭据覆盖、较新错误被清除、恢复失败未显示等；均已修并保留反例。另一个非实施者核59e异步持久化差分，无阻断发现。
- 平台证据：最终3ff本地Xcode完整App测试宿主内，2笔独立真实StoreKit测试购买→删除专属账本→从已验证历史恢复、明确Reload恢复退款，两方法通过；0真实收费。删除前先证明平台已含两笔，退款测试先证明平台历史已暴露撤销；这不是绕过生产校验。自动退款updates未收到仍开放；取消/pending批准断言通过但该旧方法整体因自动退款缺失失败，不改成整体通过。
- 失败保留：初次数据保护Keychain -34018，真实包无所需app-identifier能力，改用D已有macOS登录Keychain机制后通过，无新增系统权限；中途即时历史序列仅返回1/2笔与尚未暴露退款，先保留失败再分离平台前置。客户端没有新增轮询。跨真实账号/设备恢复、正式SKU和外部对账未验。
- 所有原始日志/xcresult留AgentTrials既有 `run-20261030-partial-shell-tips/a2-*`；不提交交易凭据/账户/金额。正常最终Release 3ff另行完成下列原生验收；本地支付测试不冒充普通App正式交易。

- 3ff最终包：Release/-O/WMO/DEBUG_DYLIB=NO，arm64/x86_64，Apple Development正常签名；strict/deep通过。包内源码3ff94ad467fde285f8ad43017198a2fcc2d9f35c，product输入摘要822267ce3f6cdb333a2e7fbf125e7cb1fd84fee09f4e1cb93adcd1545d5fab93；执行摘要916c2b5e08e01114966a8529b2194f805221d38ee16f91eb9521f7c7e6505ce8。七引擎/零权重，16个实际Mach-O helper全部仅sandbox+inherit；正常包无正式商品，不能付款。不是Intel实机或Store分发通过。
- A3普通App实跑：新建专属Serial ACE Consent项目，ACE XL同F32/no-LM revision d06de46b…、5.2秒/2步/seed42/en歌词、automatic。3200100E…明确拒绝→cancelled/userStopped/executionStarted=false/0输出；990670D6…再次询问→allowOnce→同identityToken 8ae4b4f9…/layered/completed。一个249600帧/48kHz/双声道FP32 WAV，SHA256 7e85dbff404eb10beee647f1d06db486affc5701df1099692dd5495f96367262；显式保存到项目资产库、播放时钟前进。2步是链路证据，不是听感质量。
- 60770正常保存Quit/PID消失→61140同包冷开→明确重新打开专属项目：两run/一asset/草稿/冻结记录/内容摘要均不变，无再次推理；设置仍ask。独立Quick旧runs/drafts/chat/assets及B5完整manifest/workflow与8101快照相等，仅允许的导航切到音频。普通D、模型/旧项目未搬移或覆盖。
- 原生图CS-V01–06-r1均为3ff中文1080×612pt/2×：冷开停止前缀、支持早期开发/正常不可付款、ACE许可、运行、冷开结果、每次询问。原始图直接会话展示并留AgentTrials；静态图不证明流畅度。新增许可证正文包内及reader组件核对，正常App声明面板可打开；未逐条人工滚读全部许可证。
- 工具失败如实保留：系统菜单期间CUA返回旧菜单树/invalidated或截图unavailable；准确PID的AX/CGEvent和窗口9463原生截图可用，菜单动作后CUA恢复。不是锁屏/权限结论，不修改产品命中；细节见a3-native-actions.jsonl。正常8101和3ff bundle/team/designated requirement一致，3ff两次冷启未复弹。未知旧系统提示不能倒推为每次构建重置权限；未改TCC/全盘权限/用户存储位置。
- A2最后3ff相对59e又经非实施者只读复核：恢复合并、账户代次、ready购买门禁、平台前置与失败边界无新阻断。报告不是外部11637899顾问报告；后者尚未核收。
- A4已在既有发行材料列最小推荐：当前不部署外部服务，正式沙盒先验证跨设备；需要集中识别/回馈时再批准有鉴权与隐私边界的收据服务。正式SKU/金额、公开主体/URL、FFmpeg分发方案、D许可证和Store账号/上传授权仍待决。无真实收费/上传/发布。
- 交审余项：R resize无稳定收益；自动退款updates/完整unfinished及真实账户跨设备、干净机/Store签名安装、矩阵剩余实模与全VoiceOver/输入组合仍按唯一D-I保留；不扩本轮结论。普通可独立A1/A2/A3所选链路与预检已完成，停在用户看图与顾问审阅。

## 已结束轮次与原锚点

下列仅为精确历史入口，不是新的开工许可；完整正文固定于a9978ed6。

### 部分输出、统一外框、resize与打赏（2026-10-30，收口中）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#部分输出统一外框resize与打赏2026-10-30收口中)。

### B5 v2窗口resize、同权重许可与聊天文案（2026-10-30）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#b5-v2窗口resize同权重许可与聊天文案2026-10-30)。

### B4原生补验与冷开视野（2026-10-29）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#b4原生补验与冷开视野2026-10-29)。

### WORKFLOW-RUN-COPY-B4-20261029

[当时全文](../history/UI-TASK-THROUGH-20261030.md#workflow-run-copy-b4-20261029)。

### PROJECT-FILES-COPY-B3-20261029

[当时全文](../history/UI-TASK-THROUGH-20261030.md#project-files-copy-b3-20261029)。

### QUICK-AUDIO-SIMPLIFY-COPY-20261029（交审）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#quick-audio-simplify-copy-20261029交审)。

### 截图通道恢复补验（2026-10-29）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#截图通道恢复补验2026-10-29)。

### MODEL-FILES-READINESS-COPY-B2-20261028

[当时全文](../history/UI-TASK-THROUGH-20261030.md#model-files-readiness-copy-b2-20261028)。

### 顶区、焦点与Quick侧栏反馈（2026-10-28）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#顶区焦点与quick侧栏反馈2026-10-28)。

### 文案批次原生补验（2026-10-28）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#文案批次原生补验2026-10-28)。

### UI文案第一批v2（2026-10-27，交审）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#ui文案第一批v22026-10-27交审)。

### 原生质量收口（2026-10-27，交审）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#原生质量收口2026-10-27交审)。

### 资产原生拖放续验（2026-10-27）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#资产原生拖放续验2026-10-27)。

### 资产容器与资产库（2026-10-27，交审）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#资产容器与资产库2026-10-27交审)。

### 统一视觉、模型取得与节点库（2026-10-26，交审）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#统一视觉模型取得与节点库2026-10-26交审)。

### App Store v2续办（2026-10-26）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#app-store-v2续办2026-10-26)。

### 工程质量收口（2026-10-26）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#工程质量收口2026-10-26)。

### 子面板命中与红绿灯间距（2026-10-26）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#子面板命中与红绿灯间距2026-10-26)。

### 聊天消息信息层级（2026-10-26，交审）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#聊天消息信息层级2026-10-26交审)。

### 悬浮聊天、子窗口与真实模型（2026-10-25，收口）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#悬浮聊天子窗口与真实模型2026-10-25收口)。

### 工作流入口、下载与模型登记（2026-10-25）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#工作流入口下载与模型登记2026-10-25)。

### 系统菜单统一与悬浮窗口控件（2026-10-23，交审）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#系统菜单统一与悬浮窗口控件2026-10-23交审)。

### 切换控件、面板留白与命令归位（2026-10-23，交审）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#切换控件面板留白与命令归位2026-10-23交审)。

### 模型规格双栏统一（2026-10-23）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#模型规格双栏统一2026-10-23)。

### 指针归属与平移续修（2026-10-23）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#指针归属与平移续修2026-10-23)。

### 可双击 App 交付（2026-10-23）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#可双击-app-交付2026-10-23)。

### A–D 产品续验（2026-10-22，进行中）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#ad-产品续验2026-10-22进行中)。

### 单节点拖动命中修正（2026-10-22）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#单节点拖动命中修正2026-10-22)。

### 用户补充辅助功能授权后的复验（2026-10-22）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#用户补充辅助功能授权后的复验2026-10-22)。

### 实例、桌面桥与正常退出专项（2026-10-22）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#实例桌面桥与正常退出专项2026-10-22)。

### 严重性能回归有限修补（2026-10-22，前轮43c2回执）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#严重性能回归有限修补2026-10-22前轮43c2回执)。

### P / U 续办与 UI审阅待决（2026-10-22）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#p--u-续办与-ui审阅待决2026-10-22)。

### 安全切包后的原生收口（2026-10-22）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#安全切包后的原生收口2026-10-22)。

### 解锁后原生续验与有界修正（2026-10-21）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#解锁后原生续验与有界修正2026-10-21)。

### 第一批已批准文案（2026-10-21）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#第一批已批准文案2026-10-21)。

### 待后续整理的维护债

[当时全文](../history/UI-TASK-THROUGH-20261030.md#待后续整理的维护债)。

### 上一轮文案、结果定位与运行值注解回执（历史：41e20d2d）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#上一轮文案结果定位与运行值注解回执历史41e20d2d)。

### 上一轮原生续验回执（历史：abb 候选）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#上一轮原生续验回执历史abb-候选)。

### 上一轮 A—F 收口接续（历史：83cf 候选）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#上一轮-af-收口接续历史83cf-候选)。

### 原任务开工基线与保护（历史证据）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#原任务开工基线与保护历史证据)。

### 实施与验证

[当时全文](../history/UI-TASK-THROUGH-20261030.md#实施与验证)。

### 原开工历史：2026-10-21 增补基线核验（通过，沿原树继续）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#原开工历史2026-10-21-增补基线核验通过沿原树继续)。

### 实施范围与证据等级（持续收口）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#实施范围与证据等级持续收口)。

### 上一交付与未验边界（721bb 历史；工程余项由顶部本次结果覆盖）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#上一交付与未验边界721bb-历史工程余项由顶部本次结果覆盖)。

### 已批准布局与性能续办（2026-10-22）

[当时全文](../history/UI-TASK-THROUGH-20261030.md#已批准布局与性能续办2026-10-22)。
