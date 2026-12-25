# 内容提示可行性 · 待产品决定

苹果的 [SensitiveContentAnalysis](https://developer.apple.com/documentation/sensitivecontentanalysis/detecting-nudity-in-media-and-providing-intervention-options) 可以在本机判断图片或视频是否可能含裸露内容，适合在显示前给用户选择。它不能审查文字、音乐或所有不适宜内容，无法替代投诉和联系方式。将生成结果作为分析输入是否符合能力用途，需在申请时让苹果确认。

应用需要 `com.apple.developer.sensitivecontentanalysis.client` 权益和对应签名配置。系统「敏感内容警告」与「屏幕使用时间」里的「通信安全」都没开启、用户关闭本应用开关，或权益缺失时，策略会返回 [disabled](https://developer.apple.com/documentation/sensitivecontentanalysis/scsensitivityanalysispolicy/disabled)。这时不能调用检测，更不能把结果标成已检查。

如果批准，建议放在预览前，在本地对已经保存的输出异步检查。所有能提前显示内容的缩略图和查看器要共用同一决定。视频会增加等待和读取成本，需支持取消、区分未检查与检查失败，并保持原件和工作流结果不变。用户选择、失败时是否允许显示、离线模型与系统能力覆盖的差异仍需裁定。

本轮不加权益和过滤逻辑。报告入口只准备由用户决定是否发送的邮件，不附带提示词或生成内容。联系方式及审核指南适用范围另行确认。
