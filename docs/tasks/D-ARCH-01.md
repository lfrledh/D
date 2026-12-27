# D-ARCH-01 · 模型声明与引擎

独立分支 `codex/arch-20261228`。基线为 [D-BASE-01](D-BASE-01.md) 的提交 `0f89c20bec72d0f53e9775ca86b93d6f1156c1ad`，产品 `4f0d429dd98bece9d6e4fe19ca4a70186adec96b`。原回退分支及桌面入口冻结。实际运行、模型参数和界面分别核验。

## S0 · 清点

[接入说明](../MODEL_INTEGRATION.zh-CN.md)给出全部行号、差别、去向和现有声明表达不了的部分。三份隔离只读核对按模型库、其他服务及界面、推理及应用分工，原口径分别为 765、362、221 行。正式检查扩大识别范围，基线 1,461 行 81 文件。比对脚本与结果在 `AgentTrials/D-REL-01/run-20261228-base/evidence/` 的 `s0-hits.json` 和 `s0-details.txt`。本步不改执行代码，也未宣称已统一运行。
