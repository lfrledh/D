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


### F3 · 修前六种入口

普通 Release 的生产源码为 `9aafa0698444a91107377b2f0dcb144581cecfe5`。在自动工作区经 Finder 事件重开窗口、用 ⌘O 选择同一具名项目，再经快速生成设置回到工作流，项目锁已属于具名项目，超过 20 秒仍显示读取。独立的诊断包记录了自动工作区的一次加载。具名窗口的 store、会话、manifest 均已就位，直到关闭都没有收到宿主读取任务。只更换视图任务的键无法覆盖该入口。

| 修前入口 | 项目打开与控制器结果 |
|---|---|
| Finder 冷开 | 读到目标项目的专属画布。区间内共 2 次调用。 |
| ⌘O | 在已经就绪的同一具名窗口可复用画布，0 次新调用。上面的自动工作区转交序列仍可卡住。 |
| 文件 › 最近项目 | 到达具名画布，共 3 次调用，其中有 store 未就位、控制器已存在的提前返回。 |
| 关窗再从窗口菜单打开 | 打开自动工作区，1 次已有控制器的返回。具名内容恢复仍需另验。 |
| A → B | 目标 B 的专属画布可辨，共 3 次调用，包含 store 未就位和控制器已存在。 |
| 快速生成 → 工作流 | 具名项目已就绪时，回到该项目画布，0 次重复打开。 |

固定诊断版本 `de684e430b2f20537cb2305ed271a2d3c47a9843`。逐入口的任务身份、时序及项目归属保存在外盘本轮 `f3-audit/baseline-continued/`、`f3-audit/baseline-cold-mode/` 和 `f3-audit/trace-stderr.log`。修前重复测试中没有取得资格的步骤不计入修后五次验收。

### F4 · 同一查找目标的屏外资格

在 1280 × 800 英文普通窗口打开同一专属项目副本，核对末条消息、45 行正文、查找词及滚动到底的位置。历史失败时目标行底部在可见正文上方 36 pt；本次它在可见正文内 121 pt。可见正文从 840 × 523 变为 908 × 640 pt。没有提交不合资格的 Return。普通退出耗时 1.42 秒，原件摘要、输入源与旁白状态已读回。独立复核没有找到读取错误滚动层的证据。

I012 保持一级。上一次已知失效链包括裁切位移 −195 pt、范围增长约 820 pt，尚缺能单独开关的创建者。七条消息的原 Find 专案与三百条消息的滚动回归分开计。剩下一项有判别力的操作是在同一布局等目标行首次可读，分别在开启旁白前后取同一组边界；只有目标确实屏外才执行查找。无需再做此前无收益的代码块隔离。证据为 `AgentTrials/D-REL-01/run-20261203-r6/f4/run-20261203-221219311671/result.json`。

### F1 · 参考图

生产提交 `94fce50f`。Quick 与节点按实际签名核对 PNG/JPEG 和资产格式；在解析模型之前检查图片属性、方向、尺寸与输入上限。旧配方默认严格，打开自动调整才会等比缩小、居中裁切。界面分别显示 Quick 提示、节点提示和运行后的实际尺寸。原件留在项目内，运行的 RGB8 sRGB 像素单独保存。无法可靠转换到 sRGB 的颜色声明保留具体错误。

本机组件覆盖方向 6/8、渐进 JPEG、灰度、CMYK、P3、PNG 色型和位深、透明合成、尺寸边界、旧字节、项目冷读与双语提示。最初 JPEG 测例含两个方向标记，改为单一标记后核对 ImageIO 读回；另补颜色声明与源字节身份。定向结果见本轮 `tests/f1-final.log`、`tests/f1-final-ui.log` 和 `tests/fixes-third.log`。普通 App 警告、真实生成、坏文件和两语截图不由组件结果代替。专用素材与操作入口为 `f1-native/`。

### F2 · ACE 恢复和可用操作

生产提交 `aaade080`。启动分开检查准备、附接、清理记录。能验证记录归属时将错误写到对应模型；归属不明的记录保留在库级，保护共用写入。已完整发布但最后的目录同步失败时，已验证模型仍可读取。确认归属和字节后才允许重试，旧数据格式继续读取。

| 触发分支 | 这个模型还能做什么 | 恢复所需条件 |
|---|---|---|
| 准备或清理记录无法解码、模型 ID 缺失、文件名或并存记录冲突 | 已安装的完整模型可运行；新 ACE 准备与清理共用位置暂停 | 找回可信记录或明确处理冲突。当前界面没有修复孤立记录的操作，列为二级。 |
| 准备请求、来源身份、派生目录、文件清单或总量与记录不符 | 对 X 暂停使用、移除、重做、删副本。其他模型可租用及管理 | 恢复可验证的原文件、目录和来源。未知文件与现有内容保留。 |
| 清理所需的使用权未释放，或原目录、文件身份与记录不符 | X 的变更停止，已生成作品保留，其他模型可操作 | 结束占用，或恢复原先的卷、目录和准确字节；不能从界面修复的身份冲突归同一二级项。 |
| 暂存、发布地址被占，目录不可写、ACL 拒绝，或状态尚未提交便写入失败 | X 等待恢复，其他模型可用 | 重新取得原位置和写入条件。回滚只接回同一份文件，不替换占位者。 |
| 索引已提交，退役文件、日志或其父目录仍待同步 | 完整可读文件可继续运行。X 的破坏性操作等到退役完成 | 下次操作或重开重试。旧名下有新文件时保留，即便新文件与原日志内容相同。 |

`tests/f2-final-closure.log` 的两个套件共 28 个测试函数，含逐分支参数化用例。验证覆盖其他模型替身执行、来源与日志摘要、失败前后文件列表、同名替换、断点重开、清理和再次准备；运行的对象均为专属夹具。普通候选的中英文库界面按 `f2-native/` 的隔离方案另验。


### F3 · 修后窗口与项目归属

修复提交 `bca4af2e20ae2b5ef70711310f108f1373989b83`。每次打开项目获得独立的读取身份。原生工作流窗口从隐藏切回可见时，用当前项目发起一次读取。只有实际读取期间显示进度，失败后保留具体错误与重试入口。可撤销的关闭操作保留同一次读取结果；切换项目后丢弃旧请求的迟到回调。隐藏的旧项目只有在实际展示工作流时才开始读取。

在真实 NSWindow 与 RetainedContentHost 组件内，先前的实现会在已经显示的视图保留隐藏时的空读取身份。该用例在 `tests/f3-presentation-source.log` 失败；按原生挂窗、显隐及当前打开身份触发后，在 `tests/f3-native-owner.log` 通过。覆盖隐藏期间无快照写入、重新展示进入首个已保存画布、从 A 切到 B 后读出另一个具名画布及普通关闭。项目组件另覆盖等待关闭时读取成功或失败、拒绝关闭后复用结果、重试、文件身份改变及将来版本只读。修前六个系统入口的测量见上表；最终普通 App 的六个系统入口和连续五次关闭重开，仍以单独的真实操作记录为准。

### F1 · 普通原件与完整像素复核

收尾提交 `7935265ffaf21fca0b9cfe6596fabac8083c829c`。普通资产保存与跨项目复制使用原件的读取上限。参考图准备继续单独限制压缩数据、元数据和像素；原件可以保留无法转换的颜色声明。Quick 保留原有的 48 像素缩略图，尺寸提示独立计算，容器安全检查失败时停止取缩略。4096 × 3072 的合法低压缩 PNG 超过参考解码的 32 MiB 压缩数据预算，已验证它仍能入库、在另一项目读回相同字节，而作为参考输入时给出具体限制。见 `tests/f1-original-copy.log`、`tests/f1-chip-final.log`。

旧版本九份成功 PNG 与修后版本逐字节比较，1,769,472 字节 RGB、原文件 SHA-256 和宽高全部一致。旧版拒绝的 20 份另列，全部原断言保留。对照的两个固定源码及逐文件结果在 `f1-native/compat/sources.json`、`f1-native/compat/result.json`。这是原图转换组件的证据。

### 最终候选的 ACE 冷开

在 `7935265ffaf21fca0b9cfe6596fabac8083c829c` 普通签名包，用仅含一份已知所有者的 ACE 记录和 850 字节恢复日志的独立库冷启动。模型根不可访问时，日志记录了该模型的唯一 ID、`ace-attachment` 和 `model.failure.libraryVolumeUnavailable`。工作台实际打开自己的 Quick 项目并取得模型库锁，坏记录及恢复日志字节保留，随后正常退出。另一次普通冷开从空库建立了独立项目与空模型库。两次均核对了原项目和库索引的文件身份、摘要及完整偏好。另一个可用模型执行仍只有组件证据；中英文模型详情及真实重试操作仍缺普通 App 证据。

依据为本轮外盘 `native/support-run-80fcf6bb-3725-4a04-bd67-2891b23f5f89/state.json`、`native/support-run-bd76815d-9905-4514-9dcb-615a82b2790c/state.json`、`rel-audit/startup-logs/summary.json`。F3 六入口及五次重开的 Xcode 测试已在最终源码编译，运行结果单列。F4 保留原失败，后继未碰聊天查找代码。

两语空库普通窗口已补取，见 [REL 首开记录](D-REL-01.md#r6-普通候选及各节结果)。F3 的 Finder 冷开仅凭文件锁不能证明读出画布：当普通候选默认留在快速生成，必须从具名项目切到节点工作流，读出图名，并在所有者一致时记录时限与正常退出。输入恢复后优先运行已编译的六入口用例，再做同一项目五次关闭重开与错误重试。

<a id="fix01-designer-20261204"></a>
### 设计方结论 · 2026-12-04（r6 回执之后）

**F1 参考图**
- 实现按组件证据接受。
- 新增的“参考解码压缩数据 32 MiB”预算接受：超出时用 `image.reference.resourceLimitExceeded`，原件仍能入库、复制。
- 待普通 App 验收：按 F1 验收第 6、7 条。

**F2 ACE 恢复**
- 实现按组件证据接受。
- R2.5 表中“无法从界面处理”的库级情况，即 R016，由 [D-FIX-02](D-FIX-02.md) G1 处理。
- 待普通 App 验收：
  - 同一模型库里另一个模型真实运行一次；
  - 中英文的模型详情截图；
  - 修复后的重试。

**F3 重开卡在读取**
- 查实的原因与本文推测不同：原生工作流窗口从隐藏回到可见时，仍拿着隐藏期间的空读取身份。修法接受。
- 待普通 App 验收：六个入口，同一项目连续五次关闭重开，失败后重试。
- Finder 冷开一项，要从具名项目切到节点工作流，读出图名，才算到达画布。

**F4 I012**
- 同意回执提出的下一步。r6 这次没有复现，是因为前提不成立：
  - 当前布局下，可见正文是 908 × 640 pt，目标行在视口内；
  - 历史失败时是 840 × 523 pt，目标行在视口上方。
- 下次先**还原屏外前提**：
  - 调整窗口和边栏，使可见正文回到 840 × 523 pt；
  - 或者不改原项目内容，只改滚动位置，使目标行确实在视口之外。
  - 打开 VoiceOver 前后，各取一次同一组边界，确认目标在屏外，再执行查找。
- **判定**：
  - 连续 3 次合格的执行都没有卡死（目标先确认在屏外，查找已执行且读回）：本项改为二级“当前版本未复现”，留在 J7 继续观察，不提交修改。
  - 复现了：按 R4.2 找根因。
- 时限不变。


### r7 · 普通候选验收

在生产版本 `792f96a36835b908ad46d7e2e3fea1ea53fa7a29` 的普通 App 中，英文与简体中文都用专属具名项目触发工作流快照不可读，保存原字节后原位还原。点击错误页的重试按钮后，同一进程出现预期图名，重试按钮消失；随后正常退出。失败与恢复的原图和可访问性读数在本轮证据根的 `normal/en/retry/` 及 `normal/zh-Hans/retry/`。其他入口、重复重开、图像参考输入和旁白查找各自验收。

#### F4 的屏外位置与旁白交接

在完整普通候选 `792f96a3` 打开有 7 条消息的具名原始 QA 的独立副本。第一场窗口 1212 × 683，目标仍在可视范围，未提交查找。第二场的检查工具将停放的原自动项目与临时 QA 自动项目混用，两份实际打开的锁都属于 QA。复核进程、启动时刻及文件归属后，0.508 秒正常退出，原配置完整恢复。

第三场在 1464 × 683 窗口中实际将聊天滚动条移至底部。内容视口为 840 × 523，上边 y=211；目标 `sample30` 的文字范围为 [823, 14]，矩形 y=194、高 15，底边 209，确在屏外。启动旁白后，欢迎窗口和正式服务的身份发生交替，未取得可归属的查找输入，也未提交 Return。普通 D 在 0.84 秒内正常退出。另以同次启用的系统服务和专属窗口确认旁白已恢复关闭、输入已松开。该窗口资格仅证实屏外条件。I012 保持一级，下一步是在同一布局先稳定核实正式旁白服务与查找控件，再执行原操作。三场原始结果和还原读数见本轮 `evidence/f4/792f96a36835b908ad46d7e2e3fea1ea53fa7a29/`。


#### F2 故障隔离与真实图像生成

普通包保留了一份可确定归属的损坏 ACE 准备记录。在英文和简体中文模型详情，只有对应模型显示恢复提示和准确原因。以同一故障库普通添加 FLUX.2 Klein 4B Q8 的原文件后，实际生成了一张图。运行 `671656CA-23CD-4ACE-939C-EB28BD369D91` 已完成，输出 PNG 共 413,559 字节，SHA-256 为 `4df23fa6a7b0986889f4f49346387d41aead54053521100f9071a368154b4ae7`。正常退出并冷开后，生成记录、作品和原 ACE 故障各自保留。另一份可修复的专属恢复记录在原位重试与冷开后解除。首场测试工具把后台禁用的“添加模型”和当前弹窗的同名按钮混为一项，已通过当前弹窗的准确操作标识重新验收。见 `normal/en/f2-real-q8-target-en/receipt.json`、两语 `f2-bilingual-*/model-detail.png` 及 `normal/en/ace-retry-complete-index-en/receipt.json`。

### r7 · 普通 App 重开工作流

Finder 冷开、⌘O 重开同项目、A 切到 B、最近项目、从窗口菜单重新显示工作台、快速生成与节点往返这六个入口均已在普通候选 `792f96a3` 实跑。具名项目逐一读回准确图；返回空的自动工作区时，核对零张已保存图与提示“Choose a workflow”。同一项目连续五次关闭重开均读回原图，进入工作流后读到该图用时依次为 0.809、0.814、0.818、0.807、0.803 秒。中英文各在恢复原快照之后点击一次重试，读回最初的图名与保存状态，正常退出。六入口的 XCUITest 宿主在操作前报告辅助功能读取不可用；普通应用的实际结果与该自动化要求分别保留。原图、时间口径、失败尝试及逐项回执见本轮外盘 `workers/text-native/f3-c2-final.md`。

中文普通 App 关窗后的复核中，原项目锁先释放，再从系统打开面板用 ⌘O 重开。同一项目、图 ID 和快照摘要均读回。另一次在自动工作区已经接管窗口后重复向已启动 D 发送文件打开事件，15 秒内没有取得具名项目锁。保留这一组合的记录；与 Finder 冷开、系统打开面板及英文五次重开分别计证。见 `r7-evidence/J6-ordinary-v1-closed-picker-zh-Hans/` 与 `r7-evidence/J6-ordinary-v1-closed-finder-zh-Hans/`。

### r7 · 普通手机照片、尺寸拒绝与结果详情

同一张有方向信息的 iPhone 7 JPEG，原文件为 4032 × 3024，按方向读取为 3024 × 4032。英文普通 App 关闭自动调整时在执行前指出不支持的尺寸，运行数维持为零。打开自动调整并明确同意本次低内存运行后，Klein 4B Q8 使用调整到 1536 × 2048 的输入，成功生成 PNG。原件摘要未变，输出 SHA-256 为 `04c7a134b87dde9c0f4a3804848557797b59d9ac00a5151fde51bafe79fe9545`。

对这份已保存作品，中英两次冷开分别在结果前景展开技术信息。两种语言都完整显示了两组尺寸和自动调整说明，随后分别正常退出。早先检查曾在背景的材料条命中尺寸，已用前景、同一作品身份和可视行框逐项复核。原图、输出、冻结请求和双语截图见本轮 `workers/legacy-review/f1-saved-details.json`。两次重开复用同一真实结果。

节点工作流的中英文双参考图分别运行并正常重开。两场都把一张 512 × 512 JPEG 和一张 PNG 接入同一图像节点，解码后的两份输入逐字节与各自独立读取得到的像素相符，顺序保持。两语的真实手机原图在关闭自动调整时均保存节点专用尺寸拒绝原因，对应推理执行数为零。英文节点打开调整后的运行 `6E10BEC5-4D6C-4423-B2D4-D28305949361` 完成，八项像素方向抽样符合预期，重新打开后开关及原件均保留。Quick 与节点各有独立运行身份。节点的冻结请求、结果文件与冷开验收见 `workers/test-gate-review/F1-J5-release.md`。

两种语言的节点现在也分别取得了严格拒绝的可见全文。使用各自原有失败运行的“记录”入口，定位准确节点；中文文字框为 391 × 64 pt，英文为 391 × 80 pt，均完整位于 416 × 208 pt 的前景区域。关闭自动调整时，Quick 的系统悬停说明也在中英两种普通窗口取得完整原图。补测时，两种语言均在已保存作品上实际悬停灰色图标。弹出的系统说明完整显示目标尺寸 1536 × 2048，并说明原图保留。两次均正常退出，原图和已保存作品的摘要相同。四张严格模式与自动调整的原始提示图及文字核读见本轮 `workers/test-gate-review/quick-tooltip/`。中文节点开启调整后独立运行 `2E079CC3-378F-497E-84F2-FABED72A17D9` 成功并冷开，同一原图和开关得到保留。六次推理或拒绝对照使用各自的专属项目。见 `workers/test-gate-review/node-rejection/`、`quick-tooltip/` 和同目录 F1 索引。


随后在中英两个原项目中，各自把同一个图像节点的参考输入从已连好的 JPEG、PNG 换为手机照片。通过普通“属性”入口和系统文件选择器导入，核对新资产文件与原照片相同，再断开旧边、连接新边。图像节点身份未变。在该节点把自动调整从关切到开，正常退出并以新进程重开后仍为开。旧运行及作品摘要保持。此项验证实际换图与保存，前述严格拒绝和真实 GPU 输出按各自运行记录计证。两语的节点、边、照片、截图与冷开回执见本轮 `workers/legacy-review/f1-same-node-index.json`。

<a id="fix01-designer-20261204b"></a>
### 设计方结论 · 2026-12-04（r7 回执之后）

- **F1、F2 关闭。** 普通 App 中英文都已验收：
  - 严格拒绝、开关调整、节点双参考图、同一节点换图；
  - 同一故障库里真实生成。
- **F3 关闭。** 六个入口和连续五次重开都已验收。剩下的“D 已在运行、自动工作区占着窗口时从访达打开”另立 D-FIX-03 H2，问题总表 R001 仍为一级。
- **F4（I012）继续。** 屏外前提已经搭好，r7 没能拿到可归属的 VoiceOver 查找输入。下一步：
  - 先在同一布局里等 VoiceOver 的正式服务稳定（欢迎窗口关闭、服务进程身份不再变化），再执行查找；
  - 判定规则不变：连续 3 次合格执行都没卡死，就降为二级“当前版本未复现”。

### r8 · 正常包再次复现屏外查找挂起

在普通候选 `609857ad`、原 QA 的独立副本中，先后在启用旁白前后测得同一目标位于 840 × 523 pt 的视口上方。欢迎窗口关闭、正式服务的进程和创建时间稳定后，查找框依次读回全部八个字符，随即提交 `sample30`。

提交前一秒 D 约占单核 0.01%；提交后五个一秒区间为 99.09%、99.99%、99.98%、99.97%、99.96%。两次辅助功能读取超时，⌘Q 等待 5.15 秒仍未退出。读数由原始进程 CPU 计数按本机 Mach 时间基准 125/3 换算，同一进程的系统 CPU 时间增量另行核实。最初采集器将 Mach 时钟单位当纳秒而读出约 2.4%，原始记录保留。

79 条变化通知来自同一元素，均为 AXValueChanged。它与预先登记的正文、外层滚动区、窗口和应用都不相等。普通包的匹配符号文件在事务中读到消息工具、气泡及原生可选文字的尺寸计算。读数尚不能识别第一个反复写入属性的控件；已撤回的代码块和工具栏对照不重复。I012 保持一级。下一项有判别力的取证是在查找前识别该可访问元素及其所有者，核对它的值和裁切区位置的先后次序。

仅对进程、创建时间、两个独占项目锁和原件摘要均相符的测试实例作受控终止。原项目和用户配置已核对，旁白已恢复关闭。判定、原始读数、符号化采样及恢复回执在本轮 `evidence/f4/609857ad02997a2ae74f601a42cd5159a6d78c12/verified-startup/attempt-1/responsive-check/`。

### 设计方结论 · 2026-12-05（r8 回执之后）

**F4 的取证接受。** 屏外查找卡死已在普通包上稳定复现，读数换算的更正也已说明。I012 仍是一级。

**F5 · I012 本批限时处理**

1. **先识别元素。** 执行查找之前，先登记对话正文区里所有可访问的元素，并订阅它们的 AXValueChanged。每个元素记下：
   - role、subrole、identifier、description；
   - 屏幕坐标和父元素链；
   - 能对上的 SwiftUI 视图或 AppKit 类。

   提交查找后，把 79 条通知对到具体的元素和它的所有者。
2. **再找触发链。** 判定第一个被反复写入的属性，以及写入从哪里来。同一条消息放到屏幕内再查一次，看是否同样反复写值，作为对照。
3. **修复方式由 agent 按证据决定。** 有两条限制：
   - 不得让 VoiceOver 读不到对话正文；
   - 不得让查找跳过屏外消息。
4. **验收。** 在原前提下，中英文各连续 3 次：
   - 提交查找后 2 秒内，CPU 回到单核 10% 以下；
   - 两次辅助功能读取成功；
   - ⌘Q 在 3 秒内退出。

   另外，300 条消息历史的回归测试通过。
5. **时限是本批。** 本批结束时还没修好，就停在识别结果，写清元素和触发链，由设计方决定 1.0 怎么处理。
