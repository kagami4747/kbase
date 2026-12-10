-- ============================================================================
-- 表名  : ad_ai_sig_ops_cal_flow_metric_exception_conf
-- 中文名: 流程步骤评估指标例外表（运营日历 · 偏离 conversion 默认的步骤）
-- 粒度  : 一个 (flow_id, step_no, action_type) 例外规则一行
-- 定位  : 处置流程执行规格里 observe.metric 不是 conversion 默认值的步骤，摘出来维护在这里。
--         outcome_df 按 (flow_id, step_no, action_type) 查本表，命中则取例外值；
--         未命中但 action_type 属于终止类（PAUSE/ADD_NEGATIVE）→ terminal_review（全局规则，不进本表）；
--         都未命中 → 默认 conversion。
-- 口径  : step_no 对应 action_ds/agent_log_ds 的 step_no（从 1 开始，Agent 回写）。
--         step_no 留空 = 该规则适用于该 flow_id 下所有步骤，仅当该 flow 只有一个步骤原语时才能留空——
--         例：BF_TRGT_04 执行规格里只声明一个步骤 S1（repeat 重复执行同一步骤，不是多个不同步骤），
--         不论 Agent 把 step_no 记成第几次重复，这一步的评估指标都是 traffic，所以留空、按 flow_id+action_type 匹配。
--         有多个步骤且评估方式不同的 flow（如 CF_PROB_01 的 S1=conversion、S5=traffic）必须显式填 step_no，不能留空，
--         否则会把 S1 也误判成 traffic。
-- 已知例外（已核实处置流程执行规格原文，不是推测）:
--   BF_TRGT_04 执行规格只有一个步骤 S1（BID_UP，observe: {base_days:1, metric: traffic}），
--     上一版方案草案曾按"曝光不足/有曝光点击少"拆成两行，实际是同一个 step 在 repeat.until 里的两种退出条件，
--     不是两个不同 step_no，本表按 1 行（step_no 留空）处理，不再区分。
--   CF_PROB_01 状态 S5（BID_UP，observe: {base_days:5, metric: traffic}），显式覆盖框架默认的 1 天。
-- 维护  : 不分区，不由日任务覆盖；处置流程执行规格变更时人工同步、追加新行（旧行作废改 valid_to，不删除）。
-- ============================================================================

create table if not exists ad_ai_sig_ops_cal_flow_metric_exception_conf
(
 flow_id       string comment '处置流程编号，如 BF_TRGT_04'
,step_no       int    comment '步骤序号，对应 action_ds.step_no；留空=适用于该 flow_id 所有步骤（仅限单步骤流程，见头注释）'
,action_type   string comment '该步骤执行的动作原语，归一值同 outcome_df.action_type'
,metric_type   string comment '偏离默认(conversion)的评估指标，目前只会出现 traffic'
,base_days     int    comment '该步骤声明的观察天数（本轮只落表存档，尚未接入 outcome_df 的窗口计算，窗口仍固定 7/14/28，见该表头注释"已知问题"）'
,source_doc    string comment '来源执行规格文件路径，便于追溯'
,valid_from    string comment '生效日期'
,valid_to      string comment '失效日期（空为长期）'
)
comment '流程步骤评估指标例外表（运营日历-偏离 conversion 默认的步骤）'
;

insert overwrite table ad_ai_sig_ops_cal_flow_metric_exception_conf
select flow_id, step_no, action_type, metric_type, base_days, source_doc, valid_from, valid_to
from (
    select 'BF_TRGT_04' as flow_id, cast(null as int) as step_no, 'BID_UP' as action_type
          ,'traffic' as metric_type, 1 as base_days
          ,'处置流程/执行规格/BF_TRGT_04.yaml#S1' as source_doc
          ,'2026-12-10' as valid_from, cast(null as string) as valid_to
    union all
    select 'CF_PROB_01', 5, 'BID_UP'
          ,'traffic', 5
          ,'处置流程/执行规格/CF_PROB_01.yaml#S5'
          ,'2026-12-10', cast(null as string)
) t
;
