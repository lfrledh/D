# D-FIX-01：1.0 一级问题修复（参考图、ACE 恢复、重开项目卡在读取、对话卡死）

规格 r1（2026-12-03）。由产品负责人与设计方提供。稳定规则见[协作规程](../MULTI_AGENT_WORKFLOW.zh-CN.md)。

## 背景

本批目标从“界面打磨”转为“1.0 能发、能用”。分级如下：

| 级别 | 含义 |
|---|---|
| 一级 | 崩溃、丢数据、核心流程走不通、安全问题。 |
| 二级 | 核心路径上结果错误，或严重影响使用。 |
| 三级 | 非核心问题或外观问题。 |
| 1.0 之后 | 本版不处理。 |

1.0 发行前一级必须为零。本任务处理四项一级问题。来源是独立审计的“下一轮任务包待整合问题清单”（对照 `e498fa5`），以及当前行动里仍开放的 I012。

- 四项互相独立，可以按任意顺序做，每项单独提交。
- 每项先查实原因再改。原因与本文推测不同的，以查实的为准，并在记录里写明。

## F1 · 参考图按实际格式准备

### 现象与原因

- 工作流与快速生成导入图片时接受 PNG 和 JPEG：
  - `ProjectStore.importWorkflowFile` 按 `public.png` / `public.jpeg` 识别；
  - `QuickInputImport` 经 `importWorkflowMediaFile` 进入同一入口。
- 但运行时 `ProjectStore.prepareWorkflowImageReferences`（`ProjectStore.swift:296–303`）对每个参考图无条件调用 `ImageReferencePixels.decodePNG`。结果，合法 JPEG 报“参考 PNG 已损坏或数据不完整”。
- 同一个解码器还拒绝很多普通 PNG：
  - 没有色彩声明块的；
  - 16 位、灰度、调色板的；
  - 带非正常方向的。
- 推理层 `ImageReference.validate()`（`Sources/DInference/ImageReference.swift`）要求参考像素为 RGB8 sRGB，宽高 256…2048 且为 32 的倍数。现在没有任何一步替用户把原图准备成这个规格。所以一张 4032×3024 的手机照片，无论 PNG 还是 JPEG 都会失败。
- 失败发生在候选循环里，在 `resolveModel` 之后、提交请求之前（`WorkflowServices.swift:821–841`）。用户要等模型加载完才看到错误。
- 旧的单图参考路径（`importImageReference` / `setImageReference` / `prepareImageReference`，`ProjectStore.swift:205–293`）只服务“创作与资料”。它的界面 `ImageReferenceSection` 已无引用，整条路径随 D-LEGACY-01 处理。本项只要求共用解码器修好后它不出错，不为它补界面。

### 规则

**R1.1 · 按实际字节识别格式。**
- 用文件头识别：PNG 签名，或 JPEG 的 `FF D8 FF`。
- 识别结果必须与资产记录的 `mediaType` 一致。不一致按 C 类失败，不做任何更改。
- 不按扩展名判断。

**R1.2 · 能读的都读。** 下列输入都要能用：
- 单帧 PNG：8 位或 16 位；RGB、RGBA、灰度、灰度加透明、调色板；隔行或不隔行；有或没有色彩声明块。
- 单帧 JPEG：基线或渐进；YCbCr、灰度或 CMYK；有或没有 ICC。

色彩与方向：
- 有嵌入色彩描述的，转换到 sRGB；没有的，按 sRGB 处理。
- 透明部分合成在白色上，与现在 `ReferencePNG.decodeRGBA` 的结果相同（缓冲预填 255，正常混合）。
- EXIF 或 PNG `eXIf` 里的方向先应用，再做后面的尺寸处理。

**R1.3 · 尺寸：默认严格，用户可打开“自动调整参考图尺寸”。** 用户已决定：默认保持严格，不合规的直接拒绝；拒绝时告诉用户可以打开开关；打开后由 D 缩放裁切。要让用户始终知道发生了什么，也能自己决定。

- **开关**：在两个图像生成操作（`d.image.generate`、`flux2-dev`，`WorkflowImageOperations.makeGenerate`）上加一个字段。
  - 字段 id `referenceAutoFit`，类型 `.flag`，默认关；
  - 不放进 `WorkflowParameterPresentation.advanced`；
  - 只在接了参考图时显示：节点的参考图输入已连接，或快速生成里已加入参考图。没有参考图时隐藏，值保留；
  - 快速生成·图像的参数区与节点检查器都用现有的字段显示方式，不新增界面结构；
  - 这个值随配方保存，“带设置到工作流”“带设置到快速生成”照常带过去；
  - 旧配方没有这个字段，按关处理，与现在的行为一致。
- **关（默认）**：宽、高都在 256…2048 之内且为 32 的倍数，才接受；否则按 A 类拒绝，用 `image.reference.unsupportedDimensions`。提示里要写明可以打开开关。
- **开**：
  - 原图长边大于 2048 时，等比缩小到长边 2048，短边四舍五入到整数像素。插值用高质量。
  - 然后宽、高各自向下取到 32 的倍数，居中裁掉多出的部分。每边最多裁 31 像素。
  - 不放大。
- **开或关都拒绝的情况**：按 A 类拒绝，提示里带实际宽高。
  - 原图短边小于 256：`tooSmall`；
  - 缩放后短边小于 256，即长宽比太悬殊：`tooNarrow`。开关关时，如果打开开关也只会得到 `tooNarrow`，就直接报 `tooNarrow`，不提示开关。
- 同一份原图、同一台机器上，每次准备出的像素必须逐字节相同。

**R1.3a · 用户知情。**
- **快速生成**：参考图一加入素材区，就只读图像属性（不完整解码）做一次判断，并在这张参考图上显示结果：
  - 不合规：显示警告图标，悬停说明用对应的拒绝文字；
  - 开关打开、运行时会被调整：显示说明图标，悬停说明用 `image.reference.willAdjust`。

  位置和样式沿用素材条目现有的次要信息或悬停说明，不新增控件。
- **节点工作流**：参考图常来自上游输出，运行前不一定知道是哪张，所以只在运行开始时判断（R1.7）。失败提示写在节点上。
- **运行后**：生成详情的技术信息里，每张参考图写一行 `image.reference.adjustedDetail`。没有调整的不写。

**R1.4 · 安全限制不放松。**
- 读取上限仍是 64 MiB。
- 解码前先读图像属性：像素总数超过 1 亿，或帧数不为 1，都在解码前拒绝。
- 解码不得把未受限的元数据读进内存。

**R1.5 · 旧结果不变。** 旧解码器接受的 PNG，新实现输出的 RGB 字节和 `sourceSHA256` 与旧实现逐字节相同。现有 `ImageReferencePixelsTests` 全部保留并通过。

**R1.6 · 原件不动。**
- 资产库里的原件字节、摘要、元数据都不变。
- 派生像素照旧写到 `ImageInputs/<run>/reference-N.rgb`，每次运行一份，不覆盖旧的。
- 运行记录里写入每张参考图送进模型的宽高、是否缩放、是否裁切，供 R1.3a 的生成详情读取。运行记录已有可写的细节字段的，就用它；没有的，最小限度新增，旧记录解码不受影响。

**R1.7 · 先查参考图，再加载模型。**
- 运行开始时，在 `resolveModel` 之前，对本节点全部参考图做识别、属性检查和尺寸判断。
- 任何一张不合格，节点直接失败，不加载模型。
- 真正的解码和派生仍在原处做，不提前写文件。

**R1.8 · 提示文字。** 改用下表。“参考 PNG”一律改成“参考图”。key 的处理：
- 已有的 key 改值；
- `unsupportedOrientation` 不再可达，删除 key 和枚举值；
- `invalidPNG` 改名为 `image.reference.invalid`；
- 新增的 key 按表加入两份语言包。

| key | 类 | zh | en |
|---|---|---|---|
| `image.reference.inputTooLarge` | A | 参考图超过 64 MB，无法读取。请换一张较小的图片。 | The reference image is larger than 64 MB and can't be read. Choose a smaller image. |
| `image.reference.resourceLimitExceeded` | A | 参考图的数据量超出安全处理范围。请换一张图片，或先在其他应用中另存一份。 | This reference image has more data than D can safely process. Choose another image, or re-save it in another app first. |
| `image.reference.invalid` | A | 参考图已损坏或不完整，无法读取。请换一张图片。 | The reference image is damaged or incomplete. Choose another image. |
| `image.reference.unsupportedFormat` | A | 参考图只能是单帧的 PNG 或 JPEG。 | Reference images must be single-frame PNG or JPEG files. |
| `image.reference.tooSmall`（新） | A | 参考图太小（{width}×{height}）。短边至少需要 256 像素。 | The reference image is too small ({width}×{height}). Its shorter side must be at least 256 pixels. |
| `image.reference.tooNarrow`（新） | A | 参考图的长宽比太悬殊（{width}×{height}），缩小后短边不足 256 像素。请先裁剪。 | The reference image is too narrow ({width}×{height}). After scaling, its shorter side would be under 256 pixels. Crop it first. |
| `image.reference.unsupportedColor` | A | 无法把参考图的颜色转换为 sRGB。请在其他应用中另存为 sRGB 的 PNG 或 JPEG。 | D couldn't convert this reference image's colors to sRGB. Re-save it as an sRGB PNG or JPEG in another app. |
| `image.reference.decodeFailed` | A | 无法读取参考图的像素。请换一张图片。 | D couldn't read the pixels of this reference image. Choose another image. |
| `image.reference.formatMismatch`（新） | C | 参考图的文件内容与项目记录的格式不一致。未做任何更改。 | The reference image's contents don't match the format recorded in the project. Nothing was changed. |

开关与知情相关的文字：

| key | 类 | zh | en |
|---|---|---|---|
| `image.reference.unsupportedDimensions`（改值） | A | 参考图尺寸不符合要求（{width}×{height}）：宽、高都需在 256–2048 像素之间，且为 32 的倍数。可以先裁剪或缩放这张图；也可以打开此节点的“自动调整参考图尺寸”，由 D 等比缩小并居中裁切，原图不变。 | This reference image's size isn't supported ({width}×{height}). Each side must be 256–2048 pixels, in multiples of 32. Crop or resize the image first, or turn on Auto-Fit Reference Images for this node to have D scale it down and center-crop it. The original isn't changed. |
| `image.reference.willAdjust`（新） | — | 运行时会调整为 {width}×{height}，原图不变。 | Will be adjusted to {width}×{height} when run. The original isn't changed. |
| `image.reference.adjustedDetail`（新） | — | 参考图 {index}：{sourceWidth}×{sourceHeight} → {width}×{height}（已自动调整） | Reference image {index}: {sourceWidth}×{sourceHeight} → {width}×{height} (auto-fitted) |
| `workflow.operation.d.image.generate.field.referenceAutoFit`（新；`flux2-dev` 同值） | — | 自动调整参考图尺寸 | Auto-Fit Reference Images |
| 同上字段的说明（沿用现有字段说明的 key 写法） | — | 参考图的宽、高需在 256–2048 像素之间，且为 32 的倍数。打开后，不符合的参考图会等比缩小并居中裁切；原图不变。 | Reference images must be 256–2048 pixels per side, in multiples of 32. When this is on, images that don't fit are scaled down and center-cropped. The originals aren't changed. |

几点说明：
- `adjustedDetail` 的 `{index}` 从 1 起算。
- 在节点工作流里，`unsupportedDimensions` 的提示后面另起一句：
  - zh：也可以在前面接一个“调整图像尺寸”节点。
  - en：You can also add a Resize Image node before it.

  英文节点名以语言包里 `workflow.operation.d.image.resize.title` 的英文值为准。
- 快速生成里不出现这一句，也不出现“此节点”，改为“打开图像参数里的‘自动调整参考图尺寸’”。
  - zh 快速生成版：参考图尺寸不符合要求（{width}×{height}）：宽、高都需在 256–2048 像素之间，且为 32 的倍数。可以先裁剪或缩放这张图；也可以打开图像参数里的“自动调整参考图尺寸”，由 D 等比缩小并居中裁切，原图不变。
  - en 快速生成版：This reference image's size isn't supported ({width}×{height}). Each side must be 256–2048 pixels, in multiples of 32. Crop or resize the image first, or turn on Auto-Fit Reference Images in the image settings to have D scale it down and center-crop it. The original isn't changed.
  - 快速生成版用新 key `image.reference.unsupportedDimensionsQuick`，由调用处按所在模式选 key。

### 验收

1. **格式矩阵单元测试**：R1.2 列出的每种 PNG、JPEG 各一个夹具，另加以下几种：
   - 方向 6 和 8 的 JPEG；
   - 带 Display P3 ICC 的 PNG 和 JPEG；
   - CMYK JPEG。

   断言输出宽高、方向，以及一个已知像素的 sRGB 值（容差 ±1）。
2. **尺寸**：
   - **开关关**：
     - 2048×1536、512×512、256×2048 接受且不变；
     - 4032×3024、300×300 报 `unsupportedDimensions`，参数为原宽高；
     - 255×1000 报 `tooSmall`；
     - 4000×300 报 `tooNarrow`，不提示开关。
   - **开关开**：
     - 4032×3024 → 2048×1536；
     - 3000×2000 → 2048×1344（缩放后 2048×1365，裁成 1344）；
     - 300×300 → 288×288；
     - 255×1000 → `tooSmall`；
     - 4000×300 → `tooNarrow`；
     - 2048×2048 不变。

   同一输入准备两次，字节相同。

   **旧配方**：没有 `referenceAutoFit` 的配方按关处理；“带设置到工作流”和“带设置到快速生成”来回一次，值不丢。
3. **旧结果**：旧解码器的全部现有夹具，新输出逐字节相同。
4. **坏文件**：以下情况各自报对应的 key，项目里没有新文件，原件摘要不变：
   - 截断的 PNG 和 JPEG；
   - CRC 错的 PNG；
   - 扩展名为 .png 的 JPEG（记录为 `image/png` 时报 `formatMismatch`）；
   - 动画 PNG；
   - 超过 64 MiB 的文件；
   - 像素总数超限的文件。
5. **先查后载**：参考图不合格时，模型库的租用计数不变，没有模型加载事件。用测试替身记录 `resolveModel` 调用次数，应为 0。
6. **真实入口**（普通 App，中英文各一遍）：
   - **快速生成·图像，开关关**：拖入一张手机原图 JPEG（4032×3024、方向 6）作参考。
     - 素材区立即显示警告，悬停说明是快速生成版的拒绝文字；
     - 点生成，不加载模型，提示同上。
   - **同一张图，打开开关**：
     - 素材区改为说明图标，悬停显示“运行时会调整为 2048×1536，原图不变。”；
     - 生成成功，结果构图方向正确；
     - 生成详情里有 `adjustedDetail` 一行。
   - **节点工作流**：一个图像节点接两张参考图（一张合规尺寸的 JPEG、一张无色彩块的 PNG），开关关，运行成功。
   - **节点工作流**：换成手机原图，开关关，运行前失败，节点上的提示是节点版文字。打开开关后运行成功。
   - 关闭项目再打开，原件字节与摘要不变，开关的值保留。
7. **回复里直接插图**（中英各一）：
   - 快速生成素材区的警告与说明两种状态；
   - 参数区里的开关；
   - 节点检查器里的开关；
   - 手机 JPEG 作参考的生成结果；
   - 生成详情里的调整说明；
   - 坏文件的提示截图。

## F2 · 单份 ACE 恢复失败不得阻断启动

### 现象与原因

`ModelLibrary` 初始化时直接调用（`ModelLibrary.swift:224–225`）：

```swift
try recoverACEAttachment()
try recoverACECleanup()
```

两个函数（3252、3755）里任何一个检查失败都会抛错。错误一路传到启动层，整个模型库打不开，工作台也就进不去。下面几处也会先调用它们：
- `remove`（1153）；
- `deleteOwnedCopy`（2473）；
- `performLocalAddition`（2828）；
- `clearRebuildableModelFiles`。

所以一份坏记录会挡住对**所有**模型的这些操作。

同一个初始化里，`recoverPreparedPublication` 已经有隔离写法（226–229 → `preparedRecoveryIssue`，`snapshot()` 462 行投影到对应模型）。本项照这个先例做。

### 规则

**R2.1 · 能确认归属的失败，隔离到那个模型。**
- 恢复记录能解码，记录里的模型 ID 也在库里：失败只记到这个模型上。
- 这个模型显示为不可用，带具体原因：沿用各分支现有的 `presentationCode`。
- 恢复记录、原件、派生文件、未知文件全部保留，一个字节都不动。
- 模型库照常打开，其他模型照常可用。

**R2.2 · 不能确认归属的失败，记在库级。**
- 包括：恢复记录无法解码，或记录里的模型已不在库里。
- 模型库照常打开，已安装的模型照常可用。
- 只挡住会碰到 `Staging/` 或同一份恢复记录的操作：新的 ACE 准备、清理。挡住时给 B 类提示，说明原因。
- 模型库窗口顶部显示一条提示，文字见下表。

**R2.3 · 一份坏记录不挡别的模型。** 上面列出的各调用处：
- 恢复失败属于模型 X 时，对模型 Y 的操作照常执行；
- 对 X 本身的操作给 B 类提示。

**R2.4 · 不掩盖。**
- 不得用空 `catch`。不得删除或改写恢复记录来“让它通过”。
- 每次失败写一条日志：分支名、`presentationCode`、模型 ID。日志不写用户路径。
- 下次启动，以及下次对 X 做操作时，各再试一次恢复。成功后清除这个模型上的隔离状态。

**R2.5 · 用户还能做什么。**
- 对每个失败分支，在记录里写一行：用户这时还能对 X 做什么（移除、重新准备、什么都做不了）。
- 只能靠手工删文件才能走出来的分支，作为二级问题登记到 D-REL-01 的问题表，留给设计方决定，本任务不新增界面。

新增文字：

| key | 类 | zh | en |
|---|---|---|---|
| `model.library.recoveryPending`（新） | B | 模型库有一项未完成的操作没能恢复。已安装的模型仍可使用；新的模型准备会暂停，直到恢复成功。D 会在下次启动时再试。 | A model library operation couldn't be recovered. Installed models still work. New model preparation is paused until recovery succeeds. D will try again the next time it starts. |
| `model.failure.recoveryPendingForModel`（新） | B | 这个模型有一项未完成的准备操作没能恢复，暂时不能使用。文件都已保留。 | An unfinished preparation step for this model couldn't be recovered, so it can't be used for now. All files were kept. |

### 验收

1. **夹具**：为 3252 与 3755 两个函数里的每个 `throw` 分支各造一份恢复记录，再加两份：一份无法解码，一份指向已不存在的模型。对每份：
   - 模型库初始化成功；
   - 另一个正常模型可以租用并运行一次替身推理；
   - 受影响的模型（或库级）状态和原因正确；
   - 恢复记录与相关目录的文件清单和摘要，与测试前相同。
2. **调用处**：模型 X 有隔离状态时，对模型 Y 执行 `remove`、`deleteOwnedCopy`、本地添加，都成功；对 X 执行，得到 B 类提示。
3. **重试**：把夹具修复后重新初始化，隔离状态消失，恢复记录按原逻辑清除。
4. **真实入口**：普通 App 放入一份能确认归属的坏记录，冷启动能进工作台；模型库里只有那个模型显示待恢复。附截图，中英各一。
5. **记录**：R2.5 的分支表。

## F3 · 重开项目后工作流一直显示“正在读取项目工作流…”

### 现象

以下入口都会出现：
- 关闭项目窗口后重新打开；
- 用 ⌘O 打开已命名的项目。

画布一直停在“正在读取项目工作流…”。从 Finder 冷开同一个项目则能进入画布。

### 已读到的代码（推测，须查实）

- `WorkflowHostView` 用 `.task(id: model.manifest?.effectiveInstanceID)` 触发 `ProjectSession.openWorkflow()`（`WorkflowHostView.swift:89`）。
- `effectiveInstanceID` 是 `instanceID ?? id`（`ProjectModels.swift:242`）。同一个项目重开时它不变。
- 关闭项目时 `workflow = nil`（`ProjectSession.swift:3086`）。如果宿主视图在关闭与重开之间没有重建，task 的 id 没变，就不会再触发，界面停在读取状态。
- `openWorkflow()` 开头的 `guard workflow == nil, let store, let session, !closePending else { return }` 会静默返回。如果 task 在 store 或 session 就位前触发，也会停在读取状态。
- Finder 冷开时视图是新建的，所以不出问题。

### 规则

**R3.1 · 先对照，再改。** WP0 做入口对照表，每个入口一行。入口至少包括：
- Finder 冷开；
- ⌘O；
- 文件 › 最近项目；
- 关闭窗口后从“窗口”菜单或 Dock 重开；
- 打开 A 项目时切换到 B 项目；
- 在快速生成与节点工作流之间切换。

每一行记录：
- `openWorkflow` 是否被调用、调用了几次；
- 是否从 guard 返回，从哪一个条件返回；
- task 的 id；
- store 和 session 就位的先后。

**R3.2 · 读取状态只在真的在读时显示。** 界面只有三种状态：
- 有一次打开正在进行：显示“正在读取项目工作流…”；
- 打开成功：显示画布；
- 打开失败，或没有任何打开在进行而工作流仍为空：显示失败状态和“重试”。

不得出现“没有打开在进行，却一直显示读取”的情况。

**R3.3 · 每次打开项目都重新触发。**
- 触发键改为“这一次打开”的身份，每次打开、关闭、切换都会变化。
- 可以复用现有的代次值，也可以新增一个。不用 manifest ID。

**R3.4 · 静默返回改为明确结果。**
- `openWorkflow()` 里每个提前返回的条件，要么等条件满足后继续，要么进入失败状态。
- 因项目正在关闭而返回的除外：这时界面跟着关闭。

**R3.5 · 文字。**
- 失败状态：
  - zh：未能打开这个项目的工作流。
  - en：Couldn't open this project's workflow.
- 按钮：
  - zh：重试
  - en：Try Again
- 有原始错误的，在下方按 TEXT-01 的“原始错误”折叠显示。
- `WorkflowHostView.swift:86` 的回退文字“正在读取项目流程…”与语言包不一致，改为与 zh 语言包相同。

### 验收

1. R3.1 的对照表，改前、改后各一份。
2. **XCUITest**：R3.1 的每个入口各跑一遍。20 秒内出现画布，或出现失败状态。不允许超时仍停在读取。
3. 同一项目连续“关闭 → ⌘O 重开”5 次，每次都进入画布。
4. 人为让一次打开失败（测试替身让 `controller.load()` 抛错）：出现失败状态，点“重试”后进入画布。
5. **回复里直接插图**：⌘O 重开后进入画布的截图；失败状态的截图（中英各一）。

## F4 · 对话长历史与 VoiceOver 查找卡死（I012）

### 已知情况

摘自[当前行动](../CURRENT_ACTIONS.zh-CN.md)。

- 在合格的 4898 原 QA 条件下，VoiceOver 查找逐字读回后出现以下现象：
  - 辅助功能树变空；
  - 单核持续占满；
  - 正常退出失败。
- 最后一次内层诊断看到：SwiftUI 更新链把裁切区上移 195 pt，随后报告范围增加 820…
- 以下两个尝试已完整撤回，没有修复：
  - b18 同资格失败；
  - 48e4。

### 规则

**R4.1 · 用原条件复现。** 沿用原 QA 的触发条件和数据规模。偶然一次没复现，不能关闭本项。不要重复已经没有新信息的聚合采样。

**R4.2 · 找到最初的循环来源。**
- 要找的是“谁让布局或无障碍更新反复失效”，不是“哪里最耗时”。
- 方法自选：符号断点、更新计数、按视图层级二分禁用等。
- 判定标准：能用一个开关让卡死出现或消失，且换成别的条件开关不会有同样效果。

**R4.3 · 限时。**
- 本项最多投入一个工作包的时间。
- 到时仍没有满足 R4.2 的原因：
  - 写下已排除的假设和证据，转入 D-REL-01 问题表（仍为一级）；
  - 不提交推测性的修复，继续做别的任务。

**R4.4 · 修复要小。**
- 只改造成循环的那一处。
- 不改对话的数据结构、消息渲染方式和滚动行为。

### 验收

1. 原触发条件连续 3 次：
   - 查找完成后 5 秒内 CPU 回到空闲；
   - 辅助功能树非空；
   - ⌘Q 在 5 秒内正常退出。
2. 改前、改后各附一次采样或更新计数，说明循环已消失。
3. **回归**：300 条以上消息的对话，以下操作不比改前差（帧时间中位数与 P95 对比）：
   - 打开；
   - 滚动到底再到顶；
   - 普通查找（不开 VoiceOver）。

## 规格

- task_id：D-FIX-01；spec_revision：r1。
- source_base：`8dfb4aa4e947bc3d3b4bba1c943f504096478f46`。
- 允许路径：
  - `Packages/UI/Sources/DWorkbench/Media/**`
  - `DWorkbench/Project/ProjectStore.swift`
  - `DWorkbench/Workflow/WorkflowServices.swift`
  - `DWorkbench/Workflow/Operations/WorkflowImageOperations.swift`、运行记录所在的类型文件（只限 R1.6）
  - `UI/Views/Quick/QuickMaterialComposer.swift`、生成详情所在的视图（只限 R1.3a）
  - `DWorkbench/Models/ModelLibrary*.swift`
  - `DWorkbench/State/ProjectSession.swift`
  - `UI/Views/Workflow/WorkflowHostView.swift`
  - `UI/Views/ModelLibraryView.swift`
  - `UI/Views/Chat/**`（仅 F4 查实的那一处）
  - 两份语言包
  - 对应测试与夹具
  - 本任务文件
- **不改**：
  - `Sources/DInference` 的参考图契约（`ImageReference.validate()`）；
  - 模型库磁盘格式；
  - 项目文件格式。唯一例外是 R1.6 的运行记录字段：只能新增可选字段，旧记录照常解码，旧版 D 打开新记录不报错。

## 工作包

| WP | 内容 | 停点 |
|---|---|---|
| WP0 | F3 入口对照表；F4 复现与限时调查 | |
| WP1 | F1 | |
| WP2 | F2 | |
| WP3 | F3 | |
| WP4 | F4（仅在 R4.2 满足时） | |
| WP5 | 验收；回复里插图 | 停点 B |

## 记录

（对照表、原因、实测与截图写在这里。）
