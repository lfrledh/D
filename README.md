<a id="d-english"></a>

# D — AI creation on your own Mac

**English** · [简体中文](#d-chinese)

Write, make images, video and music with AI models that run on your Mac. Start from one sentence, or connect several steps into a workflow and choose the results you like along the way.

- **Your work stays with you.** Prompts, conversations and results are saved in projects on your Mac. No account needed.
- **You choose the model.** D shows its size, precision and requirements, and never swaps it for another one.
- **You keep the good parts.** Finished results are saved even if a later step fails.

D is getting ready for its first release. There is no public installer yet, and “D” is a working name.

![Image generation in D](docs/images/readme-image-en.png)

## What you can make

### Chat and writing

Ask questions, shape ideas, revise a draft, or attach pictures and files. Each project keeps its own conversations, with no built-in limit on how many. You can set a space limit yourself, and D asks before anything needs to go.

![Chat with a local model](docs/images/readme-chat-en.png)

### Images

Describe a picture, or start from a reference image with models that support it. Make several versions and keep the ones you like.

### Video

Start from text, or give the model a first frame. Some models also take a last frame. Photos in JPEG, HEIC and PNG work directly.

![Video generation and playback](docs/images/readme-video-en.png)

### Music

Create instrumental music or songs with lyrics, then listen, compare and export.

![Music generation](docs/images/readme-audio-en.png)

### Workflows

Connect text, images, video and audio steps on a canvas. Pause to choose between results, then let the next step continue. Batch image resizing and conversion work without any AI model.

![A workflow on the canvas](docs/images/readme-workflow-en.png)

![Choosing results before continuing](docs/images/readme-results-en.png)

## Your projects and library

A project keeps conversations, workflows, settings and results together. The library helps you find and reuse them. You can back up a project, restore it as a new one, and see exactly where each file lives.

![The library](docs/images/readme-library-en.png)

## Models

D doesn’t include AI models. Download them inside D, or add files already on your Mac. Most can be used where they are, without a second copy.

![Models in D](docs/images/readme-models-en.png)

Model files range from under 1 GB to more than 100 GB. D shows the size before you download, and tells you if your Mac’s memory may not be enough. Some models can run in a slower mode that uses less memory. By default, D asks first, and keeps the same model and precision.

Each model has its own license. You’ll see it before downloading.

## Requirements

- A Mac with Apple silicon
- macOS 26.2 or later
- Free disk space for the models you choose

Speed depends on the model and your Mac. Video takes the longest, often several minutes for a few seconds of footage.

## Settings and languages

Light and dark appearance, your own canvas background, adjustable glass and text size. The interface is available in English and Simplified Chinese.

![Settings](docs/images/readme-settings-en.png)

## When D uses the internet

Creating with a downloaded model doesn’t need the internet. D connects only to download models, to search the web or open pages when you allow it, to reach tool servers you add, and to check tips with the App Store.

## Free, with optional tips

D is free. Tips are voluntary and don’t unlock anything.

## Feedback and development

Report problems in [GitHub Issues](https://github.com/lfrledh/D/issues). Include short steps, your macOS version, chip and memory. Remove private content from screenshots and logs first.

Developers can start with the [development resources](Development/README.md) and the [repository guide](docs/REPOSITORY_MAP.zh-CN.md). Technical details of each model are in the [capability matrix](docs/RELEASE_MODEL_MATRIX.zh-CN.md). These documents are in Simplified Chinese.

The license for D’s own code hasn’t been decided. Third-party components keep their own licenses. See [Vendor](Vendor/README.md) and the notices next to each component.

[Back to top](#d-english)

---

<a id="d-chinese"></a>

# D：在自己的 Mac 上用 AI 创作

[English](#d-english) · **简体中文**

用运行在你自己 Mac 上的 AI 模型，写作，生成图片、视频和音乐。可以从一句话开始，也可以把几个步骤连成工作流，边做边挑满意的结果。

- **作品留在自己手里。** 提示词、对话和结果都保存在这台 Mac 的项目里，不需要注册账号。
- **用哪个模型由你定。** D 会写明模型的大小、精度和要求，不会悄悄换成别的。
- **做好的不会丢。** 后面的步骤失败了，前面完成的结果仍然保留。

D 正在准备第一个正式版本，目前还没有公开的安装包。「D」是开发代号。

![在 D 里生成图片](docs/images/readme-image-zh-Hans.png)

## 能做什么

### 对话和写作

提问、理思路、改稿子，也可以附上图片和文件。每个项目有自己的对话，数量没有预设上限。你可以自己设一个占用上限，到了上限 D 会先问你。

![和本地模型对话](docs/images/readme-chat-zh-Hans.png)

### 图片

写一句描述就能生成。支持的模型还可以参考一张图片。可以一次多做几张，留下喜欢的。

### 视频

从文字开始，或者给模型一张图片当第一帧，有的模型还能指定最后一帧。JPEG、HEIC、PNG 照片可以直接用。

![生成和播放视频](docs/images/readme-video-zh-Hans.png)

### 音乐

生成纯音乐，或带歌词的歌，然后试听、比较、导出。

![生成音乐](docs/images/readme-audio-zh-Hans.png)

### 工作流

在画布上把文字、图片、视频、音频的步骤连起来。中途可以停下来挑结果，再让后面的步骤继续。批量调整图片尺寸、转换格式不需要任何 AI 模型。

![画布上的工作流](docs/images/readme-workflow-zh-Hans.png)

![先挑结果，再继续](docs/images/readme-results-zh-Hans.png)

## 项目和资源库

一个项目把对话、工作流、设置和结果放在一起。资源库帮你找到并重复使用它们。项目可以备份，也可以恢复成新项目，每个文件放在哪里都能查到。

![资源库](docs/images/readme-library-zh-Hans.png)

## 模型

D 不附带 AI 模型。可以在 D 里下载，也可以添加电脑上已有的文件，其中大多数能直接使用，不用再复制一份。

![D 里的模型](docs/images/readme-models-zh-Hans.png)

模型文件从不到 1 GB 到 100 GB 以上都有。下载前会显示大小，内存可能不够时也会提醒。有些模型可以用更省内存、但更慢的方式运行，默认情况下 D 会先问你，模型和精度都不变。

每个模型有自己的许可，下载前可以看到。

## 需要什么样的 Mac

- 使用 Apple 芯片的 Mac
- macOS 26.2 或更新版本
- 足够存放模型的磁盘空间

速度取决于模型和你的 Mac。视频最慢，几秒钟的画面常常要等几分钟。

## 设置和语言

浅色和深色外观，自己选的画布背景，可以调节的玻璃效果和字号。界面有简体中文和英文。

![设置](docs/images/readme-settings-zh-Hans.png)

## 什么时候会联网

模型下载好以后，创作时不需要联网。只有这些时候会联网：下载模型；你允许它搜索网页或打开网页；连接你自己添加的工具服务器；向 App Store 核对打赏。

## 免费使用，自愿打赏

D 是免费的。打赏完全自愿，不会解锁任何功能。

## 反馈和开发

遇到问题可以在 [GitHub Issues](https://github.com/lfrledh/D/issues) 反馈，写上简短的步骤，以及 macOS 版本、芯片和内存。截图和日志里的私人内容请先去掉。

开发者可以从[开发资源](Development/README.md)和[仓库导航](docs/REPOSITORY_MAP.zh-CN.md)开始。每个模型的技术细节见[能力矩阵](docs/RELEASE_MODEL_MATRIX.zh-CN.md)。

D 自己代码的许可还没有决定。第三方组件保留各自的许可，见 [Vendor](Vendor/README.md) 和各组件旁边的声明文件。

[返回顶部](#d-chinese)
