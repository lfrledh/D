# 调查、审计与研究文档

这里统一归档 D 的非开发实施类材料：性能归因、问题调查、独立审计、可行性研究及专题分析。2026-10-18 起按用户要求使用本目录；既有历史材料保留原位，不为归档批量迁移或改写。

|日期|任务|类别|状态与入口|
|---|---|---|---|
|2026-12-20|D-1.0-NONVISUAL-R5.1|R5 独立验收与后端收尾|[模型误配、23 项组合与复建](../history/investigations/D-1.0-NONVISUAL-R5.1/README.md) · [收尾计划](../history/tasks/D-1.0-nonvisual-r5.1.zh-CN.md) · [验收回执](../history/tasks/D-1.0-nonvisual-r5.1-results.zh-CN.md)|
|2026-12-19|D-1.0-NONVISUAL-R5|第六轮独立验收与模型扩展实验|[复现方法与脚本](../history/investigations/D-1.0-NONVISUAL-R5/README.md) · [R5 后端五阶段计划](../history/tasks/D-1.0-nonvisual-r5.zh-CN.md) · [模型验收](../history/tasks/D-1.0-nonvisual-r5-models.zh-CN.md) · [逐项回填](../history/tasks/D-1.0-nonvisual-r5-results.zh-CN.md)|
|2026-12-19|D-1.0-NONVISUAL-R4|第五轮验收与九项图像节点实验|[复现方法和审计附件](../history/investigations/D-1.0-NONVISUAL-R4/README.md) · [R4 v2 五阶段计划](../history/tasks/D-1.0-nonvisual-r4.zh-CN.md) · [清理后交接](../history/tasks/D-1.0-nonvisual-r4-ssd.zh-CN.md) · [模型扩展](../history/tasks/D-1.0-nonvisual-r4-models.zh-CN.md) · [验收清单](../history/tasks/D-1.0-nonvisual-r4-results.zh-CN.md) · [给 Claude 的交接稿](../history/tasks/D-1.0-nonvisual-r4-claude.zh-CN.md)|
|2026-12-18|D-1.0-NONVISUAL-R3|第四轮验收与 START-01 后端复核|[审计、工作簿与离线复现](../history/investigations/D-1.0-NONVISUAL-R3/README.md) · [已批准计划](../history/tasks/D-1.0-nonvisual-r3.zh-CN.md) · [先清理外盘](../history/tasks/D-1.0-nonvisual-r3-ssd.zh-CN.md) · [七项接口](../history/tasks/D-1.0-nonvisual-r3-interfaces.zh-CN.md) · [验收清单](../history/tasks/D-1.0-nonvisual-r3-results.zh-CN.md)|
|2026-12-16|D-1.0-NONVISUAL-R2|1.0 第三轮非视觉审计|[725fcff 验收、16 个风险场景、Excel 和离线复现脚本](../history/investigations/D-1.0-NONVISUAL-R2/README.md) · [实施计划](../history/tasks/D-1.0-nonvisual-r2.zh-CN.md)|
|2026-11-13|D-UI-CONSOLIDATED-01 / SSD清理|获准维护与恢复审计|[精确删除范围、实际空间与恢复依据](../history/investigations/20261113-SSD-CLEANUP/README.md)；175缓存、12旧App、4旧模型根已清理；当前候选/源码/有效模型保留|
|2026-10-18|D-PERFORMANCE-ATTRIBUTION-01|性能归因调查|[Phase 2报告、数据与复算](../history/investigations/D-PERFORMANCE-ATTRIBUTION-01/phase-02/REPORT.zh-CN.md)：旧证据全线程/时间切片与有限显示关联已复算；原生及因果实验未通过准入，待独立复核，未批准性能修补；[Phase 1历史](../history/investigations/D-PERFORMANCE-ATTRIBUTION-01/README.md)保留|

## 归档约定

- 每项调查使用 `docs/investigations/<TASK-ID>/`，以 `README.md` 为该项入口；没有既有任务ID时使用日期加主题的目录名。同一调查追加日期/版本说明，不为每次反馈另造常驻入口。
- 记录实际对象完整SHA、目的和访问范围、方法/条件、当前实测、源码推断、历史沿用、支持证据、反证、未知项与审阅状态。报告不自动授权产品修改或实施下一阶段。
- Git只放去敏报告、必要的小型数据摘要和证据索引。原始trace、日志、用户内容、索引、书签、凭据与私人路径留在受控本地；用逻辑证据集标识及相对文件名关联，不能把它们作为附件整包上传。
- 经当前任务明确授权，可同时收录纯离线分析器、合成测试、去敏衍生表及方法验证回执，支持复算。诊断产品源码/插桩、构建产物和原始私有证据仍留本地，不能混入产品交付。
- 实施任务、代码修补及测试规程仍沿用原任务文档。当前授权/候选仍以[当前行动](../CURRENT_ACTIONS.zh-CN.md)为准；真正需要人类的事项与环境阻塞分别记入[集中待办](../FAILURE_AND_PERMISSION_AUDIT.zh-CN.md)，本目录不复制全项目当前状态。
- 新调查登记到上表；更新报告保留时间和版本边界，不覆盖原失败、未验或历史结论。需推送的范围依用户当前授权，不因归档约定自动推送私有证据或代码。
