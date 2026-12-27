# 引擎登记

每个实现单独使用一个目录。目录名必须匹配 `engine.json` 的 id，version 是正整数，mode 为 native 或 subprocess，tasks 是支持的任务类型，converters 记录准备动作及版本。程序入口由软件装配，模型声明和项目无权指定可执行路径。共用宿主保留目录为 `_host`。见[模型接入说明](../docs/MODEL_INTEGRATION.zh-CN.md)。
