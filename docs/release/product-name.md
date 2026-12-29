# 换名时逐项核对

工程身份集中在 `Release/Identity.xcconfig`。显示名与文件名分开设置。改名时还需核对两种语言的权限说明 `D/*.lproj/InfoPlist.strings`、商店素材、隐私说明及支持页面。以下是统一语言包中保留产品名的全部例外，由 `scripts/check-ui-consistency.py` 检查。正式定名后同步更新脚本里的名称匹配式。

项目文档标识以 `ProjectModels.swift` 里的 `ProjectPackageFormat` 为准。运行 `python3 scripts/project-document-settings.py` 生成 Xcode 所需的两行输出，逐字对应 `Identity.xcconfig` 末尾两个字段。商店检查直接读取 Swift 常量，配置投影缺项、漂移或重复都拒绝。改名无需修改这两个字段。

保持模块名、target、模型库数据目录、项目 UTI 与扩展名、功能和商品编号不变。更换 Bundle ID 是另一次迁移，不能仅靠改名继承容器或安全书签。

| 语言包键 | 保留理由 |
|---|---|
| `build.settings` | 设置中的版本与构建标识，需明确这组版本号和构建号属于哪个应用。 |
| `chat.audioImport` | 音频导入的隐私说明，明确由哪个应用保留录音副本、在本机转写并等待审核，不会自动发送。 |
| `chat.organization.credentials.removeHelp` | 搜索密钥的移除范围仅限本应用，需将本地停用与删除密钥文件、在服务商处撤销密钥区分开。 |
| `chat.organization.credentials.scope` | 搜索密钥的隐私说明，明确哪个应用读取密钥文件，以及项目备份和网络请求的范围。 |
| `files.authorization.help` | 重新授权文件位置时，需说明获准访问所选文件的应用。 |
| `files.issue.authorization` | 单个文件的授权失效后，需说明重新选择文件将向哪个应用恢复访问权。 |
| `modelAcquisition.responsibility` | 标明 D 与发布模型的第三方各自的角色。 |
| `modelManagement.catalog.flux2-dev-bf16.memory` | 运行前由 D 检查本机是否能运行，保留产品名明确检查主体。 |
| `modelManagement.catalog.flux2-klein-4b-bf16.memory` | 运行前由 D 检查本机是否能运行，保留产品名明确检查主体。 |
| `modelManagement.catalog.mrt2-small-export-v1.memory` | 运行前由 D 检查本机是否能运行，保留产品名明确检查主体。 |
| `modelManagement.catalog.qwen35-9b-bf16.memory` | 运行前由 D 检查本机是否能运行，保留产品名明确检查主体。 |
| `modelManagement.catalog.qwen35-9b-q4.memory` | 运行前由 D 检查本机是否能运行，保留产品名明确检查主体。 |
| `modelManagement.catalog.qwen38-27b-bf16.memory` | 运行前由 D 检查本机是否能运行，保留产品名明确检查主体。 |
| `modelManagement.catalog.qwen38-27b-q4.memory` | 运行前由 D 检查本机是否能运行，保留产品名明确检查主体。 |
| `modelManagement.fileAuthorization` | 模型文件无法访问时，需说明重新选择模型文件夹将向哪个应用授权。 |
| `modelManagement.local.foreignHelp` | 外库只读引用的历史兼容提示，需明确无法打开含此引用索引的是旧版 D，避免与占用原库的其他应用混淆。 |
| `modelManagement.tokenMessage` | 下载令牌的权限和隐私说明，明确哪个应用只保存文件授权、按需读取令牌。 |
| `release.privacy.body` | 离线隐私说明的署名和数据处理主体。 |
| `release.privacy.title` | 离线隐私说明标题。 |
| `release.report.subject` | 反馈邮件主题中标明来源应用。 |
| `start.restore.needsAuthorization` | 恢复项目时需重新授权，需明确再次获得打开权限的应用。 |
| `tips.about` | 「关于」入口用产品名标明所查看的应用。 |
| `tips.menu` | 打赏菜单用产品名指明支持对象。 |
| `tips.settings` | 设置中的打赏入口需与菜单中的支持对象一致。 |
| `tips.title` | 打赏窗口标题明确款项用于支持该应用的开发。 |
| `workflow.preparation.authorization` | 工作流准备阶段需要重新授权模型文件夹，需指明接收授权的应用。 |
| `workflow.preparation.fileAuthorization` | 工作流准备时模型文件不可访问，需告知用户选择文件夹后获准读取的应用。 |
