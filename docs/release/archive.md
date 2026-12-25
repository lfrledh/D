# 一点零本地归档

应用名称、产品文件名（不带扩展名）、版权、团队、正式标识、联系方式和加密声明放在 [Identity.xcconfig](../../Release/Identity.xcconfig)。网址用 `https:/$()/` 接域名，防止 Xcode 把双斜线当作注释。图标分别接入应用资产目录的 AppIcon 和工程复制资源里的项目图标。文档类型和数据目录独立于名称，详见[换名清单](product-name.md)。

在挂载项目盘的干净产品提交上，用既有七引擎开发签名配置作为路径模板。模板只复用引擎、缓存、团队和本地签名配置路径，输出目录必须全新，产品标识和输出不从旧包继承。输出、签名和证据留在受控盘。

```sh
python3.12 -B scripts/release/archive.py --config "$TEMPLATE" --output "$OUT" --rehearsal
```

团队及正式标识均为空时演练，生成独立标识的开发签名 Release 与 xcarchive。归档按商店规则声明 Owner，禁止用于日常打开项目。命令不启动应用，不改变默认关联，不登录，不上传。跟踪信息见 build/build-report.json。检查见 audit/checks.md、checks.json、inventory.json，导出判断见 export.json。

## 退出码和证据

- 0 表示成功导出本地包。1 表示检查未通过、配置待定或仅演练。2 表示参数、构建、检查工具或导出错误。
- 78 表示到了导出步骤，缺少发行凭据。仍要阅读检查表和 export.json 中的并列阻断项。开发签名不能用于正式发行。
- 首次检查只读归档，无法推断用户操作。请在具备隔离系统的环境对同一份包检查启动前后的安装目录以及隐私与支持入口。对照清单含目录、权限、时间、链接和文件摘要，不检测两次快照间又撤销的改动。无需改机器的默认应用。
- 将同包复验结果放在本地 JSON。顶层字段 `inventorySHA256` 取首检报告实值，`run`、`privacyOffline`、`privacyURL`、`aboutSupport`、`helpSupport`、`systemPreferencesReview` 分别以 `{"passed":true,"ref":"实际证据位置"}` 记录。仅填实测通过的项。不能借用试用包的回执。仅配置邮箱时应用内支持走邮件，隐私网址未配时只验离线入口。商店资料里的公开链接仍须另备。假名、图标缺失、支持地址未定等均不可豁免。
- 机器检查覆盖已知私有符号、动态装载及相关导入，不能证明商店一定接受，打包后也不能靠删文件或改 Info.plist 通过。

## 日后本地导出

由账号所有者在 [Certificates, Identifiers & Profiles](https://developer.apple.com/account/resources/) 创建并安装同团队的 Apple Distribution、Mac Installer Distribution 证书和私钥，以及与正式 App ID 匹配的 Mac App Store Connect 描述文件。配置本地开发签名，按换名清单更新工程并提交。指定已安装描述文件，去掉演练参数。补证时沿用同一 OUT 和产品提交，复检写在 独占的 verified-* 子目录，保留第一次检查结果。

```sh
python3.12 -B scripts/release/archive.py --config "$TEMPLATE" --output "$OUT" --profile "$PROFILE"
python3.12 -B scripts/release/archive.py --config "$TEMPLATE" --output "$OUT" --profile "$PROFILE" --evidence "$RECEIPT"
```

只有全表通过、配置及签名齐全才会本地执行 `xcodebuild -exportArchive`，手动签名，不自动更改版本号。Xcode 的本地导出设置见[发行步骤](https://developer.apple.com/documentation/xcode/distributing-your-app-for-beta-testing-and-releases/)。

## 日后由账号所有者另行上传

以下仅为[苹果上传说明](https://developer.apple.com/help/app-store-connect/manage-builds/upload-builds)和本机 `xcrun altool --help` 对照后的命令备忘。需要另行授权以及可用的 App Store Connect 记录和 API 凭据。私钥留在本机钥匙串或工具指定的受保护目录。

```sh
xcrun altool --upload-app -f "$SIGNED_PKG" --api-key "$KEY_ID" --api-issuer "$ISSUER_ID"
```
