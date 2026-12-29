# Qixuan 2.7.0 + BigVGAN

独立命令行使用签入的声明，显式指定两套材料。1.0 普通应用不供应。声学模型为原始 CPU ONNX，声码器按输入明确选 CPU 或 MPS FP32，保留历史近似投影、单声道 44.1 kHz 和无固定随机种子的约束。

在仓库根使用绝对路径。CPU 的 PROFILE 是 Backends/Audio/Fixtures/Singing/qixuan-bigvgan-profile-v1.json，MPS 使用同目录 qixuan-bigvgan-mps-fp32-profile-v1.json，乐句 profileID 必须匹配。OUT 为独立空目录。附加 --inspect 只做核验、估算并写入报告，不提交生成。--timeout-seconds 指定有限正数秒数。

    d-infer --request-file "$SCORE" --declaration qixuan-2.7.0-bigvgan \
        --model "$BANK" --component "$VOCODER" --python "$PYTHON" \
        --provider "$PWD/Backends/Audio/Python/d_singing_render.py" \
        --vendor "$PWD/Backends/Audio/SingingVendor" --manifest "$PROFILE" \
        --artifacts "$OUT" --memory-budget-mib 8192

SCORE 使用原 SING1/RENDER1 文件，包含旋律、歌词、显式发音和元音锚。旧版执行记录的 runs[i].request 可使用 --legacy-request 代替 --request-file，目录、修订和原有预算必须一致。成功后在 OUT 读取 cli-report.json 和对应子目录的 output/output.wav。任务停止仍等待子进程退出并核输入保护。

旧版 9fee58c8 的命令参数检查器仅用于旧二进制历史对照，记录在 Tests/LegacyMigration。现行测试在 ComponentTests，实际音频证据见 D-RC-05。
