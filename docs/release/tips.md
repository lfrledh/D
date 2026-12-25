# D-RC-01 · C9　五档打赏录入单 / Tip product worksheet

**待录入，未读回。** 依据 `docs/RELEASE_FREEZE_TRY.zh-CN.md:19,144–170` 的 2026-11-06 批准内容及工作树 `e6142113`。本体免费。每档一项消费型内购，付款自愿，单次选一档，无自定义金额、功能解锁、内容、余额或订阅。未操作账号、付款或提审。正式名称未定，以下保留批准原文中的 D。若换名，先复核参考名、显示名、说明和长度，商品 ID 不变。

The app is free. Each of the five consumable tips is optional and grants no entitlement. The amounts below are approved targets. Store availability, prices and review status remain unverified.

## 1　商品及目标价格 / Products and target prices

| 档 | 商品 ID / Product ID | 类型 / Type | 参考名称 / Reference Name | USD | EUR | GBP | JPY | CNY |
|---|---|---|---|---:|---:|---:|---:|---:|
| 1 | `d.tip.tier1` | Consumable | D Tip Tier 1 | 1 | 1 | 1 | 100 | 5 |
| 2 | `d.tip.tier2` | Consumable | D Tip Tier 2 | 5 | 5 | 5 | 500 | 10 |
| 3 | `d.tip.tier3` | Consumable | D Tip Tier 3 | 10 | 10 | 10 | 1000 | 20 |
| 4 | `d.tip.tier4` | Consumable | D Tip Tier 4 | 50 | 50 | 50 | 5000 | 50 |
| 5 | `d.tip.tier5` | Consumable | D Tip Tier 5 | 100 | 100 | 100 | 10000 | 100 |

## 2　每档分别填写以下两条本地化 / Apply both localizations to each product

| 语言 / Language | 显示名称 / Display Name | 说明 / Description |
|---|---|---|
| 英文 / English | Support D’s Development | Thank you! D is free. Tips are voluntary. |
| 简体中文 / Simplified Chinese | 支持 D 的开发 | 感谢你支持 D 的开发！软件免费，打赏完全自愿。 |

五档共用这两条，参考名称用于区分档位。显示名取 `Packages/UI/Sources/UI/Resources/Localization/{en,zh-Hans}.json:5259` 的 `tips.title`，英文 23、中文 8 字符。说明采用冻结表第 156 行的短版，英文 41、中文 24 字符，含空格和标点。按仓库记录的 30 / 45 上限均容纳，实际后台限制和可选语言变体待读回。不要复制第 5260 行应用内的 `tips.body`，也不按货币增补语言。

## 3　定价与读回 / Pricing and verification

- 建议以美国 USD 为基准，逐档查可选价格点。逐店面核对英国 GBP、日本 JPY、中国大陆 CNY、所有获准的 EUR 及其他 USD 店面，按表人工指定并维护。其余获准店面读取 Apple 自动生成价，保留手动覆盖。销售地区仍待确认。
- 找不到准确价格点时，记录商品 ID、店面、币种、目标值和实际可选值，留待决定，不代选近似价。Verify each storefront separately. Report any unavailable price point without rounding or substituting a different price.
- 有权账号后逐项读回 ID、类型、参考名、两条本地化、店面、价格和可售状态。主体、协议、税务银行信息、审核图与审核说明均待核对。未确认实际创建、正式价格、审核、商店沙盒或跨设备结果。

## 4　交付核对（不录入商品字段）

- `Packages/UI/Sources/UI/Support/TipStore.swift:8–15,463–465` 固定五个正式 ID 并核对消费型交易。`D/WorkbenchBootstrap.swift:222–238` 默认使用正式集合，DEBUG 下才可切本地测试，另有测试宿主条件会置空集合。`Packages/UI/Sources/UI/Views/TipPanel.swift:182,257` 取 StoreKit 的 displayPrice。
- `DTests/StoreKit/Tips.storekit:21,41,61,81,101` 仅供 Xcode 本地模拟。单独的打赏窗截图须注明「本地 StoreKit 测试环境 / Local StoreKit test environment」，显示测试价。面板测试提示受 DEBUG 和资源存在性限制（TipPanel.swift:136–145）。本单未附图。商店归档另查无测试编译条件、测试 ID 前缀 `d.localtest.tip.`、测试配置、TipPreview.strings、测试宿主和测试资源，源码条件不能证明成包结果。
- 保留 `docs/tasks/D-CLOSE-04.md:47–66` 家长拒绝后本地历史多一笔的失败记录，待商店沙盒独立复核，不按编号、时间或金额过滤。
