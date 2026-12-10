-- ============================================================================
-- 表名  : ad_ai_sig_ops_cal_flow_step_eval_conf
-- 中文名: Agent 动作意图映射（运营日历 · 处置流程步骤 → 意图）
-- 粒度  : 一个 (flow_id, step_no, action_type) 一行（21 行，覆盖全部 14 个流程）
-- 定位  : 只回答一件事——"Agent 的这个动作属于哪个意图"。
--         指标、方向、窗口、阈值一律不在这里定义，全部由 ad_ai_sig_ops_cal_intent_conf 提供。
--         本表输出 (intent_code, eval_days)，与 ad_ai_sig_ops_cal_intent_infer_conf 的
--         输出完全同构，两者只是"Agent 动作"和"非 Agent 动作"两条不同的解析路径。
--
-- 与上一版的区别（语义与字段都变了）:
--   上一版叫 flow_metric_exception_conf，只存"偏离 conversion 默认的例外"，全表 2 行；
--   中间一版改成全量登记但仍自带 eval_metric / base_days，导致同一件事在两处定义，
--   和意图字典各自演化、对不上。本版删掉 eval_metric / base_days / metric_type，
--   只保留映射关系和一个可选的窗口覆盖。
--
-- step_no 留空规则:
--   留空 = 该行适用于该 flow_id 下所有该 action_type 的步骤，只在"同一 flow 内同一
--   action_type 的多个步骤意图完全相同"时可用。
--     · BF_TRGT_01 S1/S2 都是 BID_DOWN、意图相同 → 1 行留空
--     · BF_CAMP_03 S1/S2 都是 BUDGET_DOWN、意图相同 → 1 行留空
--   必须显式填 step_no 的唯一反例：
--     · BF_PLMT_01 S0 与 S1 都是 SET_PLACEMENT_BID，但 S0 是终止（降到 0%）、
--       S1 是降本（观察 14 天）→ 两行分别填 0 和 1。
--
-- action_type 归一（对齐 action_ds.action_type 的 11 值枚举）:
--     BUDGET_RESTORE                      → BUDGET_UP（日志是"提高预算"）
--     PLACEMENT_DOWN / PLACEMENT_UP       → SET_PLACEMENT_BID（日志是"提高/降低Bid+..."）
--     PAUSE_CAMPAIGN / PAUSE_TARGETING /
--     PAUSE_PRODUCT_AD                    → PAUSE
--     NEGATE                              → ADD_NEGATIVE
--     CREATE_CAMPAIGN / CREATE_CAMPAIGN_
--     OR_REUSE / ADD_TARGETING_OR_CREATE  → CREATE（action_ds 当前不产出 ADD_TARGET）
--     WITHDRAW（CF_PROB_01 S2）           → 不单独登记：它是 CREATE 的配套还原动作，
--                                          随 S2 的 CREATE 一起评估
--
-- eval_days_override 为什么需要:
--   意图字典给的是该类意图的默认周期；执行规格显式声明了不同天数时，在这里覆盖。
--   全表只有一处：CF_PROB_01 S5 声明 5 天（traffic），而 TRAFFIC_NEW 默认 1 天。
--   留空 = 用字典的 eval_days。
--
-- 维护: 不分区，不由日任务覆盖；处置流程执行规格改版时人工同步。
--       新增行直接插入；废弃行改 valid_to 不删除，历史可回溯。
-- ============================================================================

create table if not exists ad_ai_sig_ops_cal_flow_step_eval_conf
(
 flow_id            string comment '处置流程编号，如 BF_TRGT_04'
,flow_name          string comment '流程中文名，便于人工核对'
,step_no            int    comment '步骤序号，对应 action_ds.step_no；留空=该 flow 内该 action_type 的所有步骤'
,action_type        string comment '该步骤执行的动作（归一值，同 action_ds.action_type）'
,intent_code        string comment '动作意图，指向 ad_ai_sig_ops_cal_intent_conf.intent_code'
,eval_days_override int    comment '评估周期覆盖（动作后第几天可判定）；留空=用意图字典的 eval_days'
,is_terminal        int    comment '1=不可逆步骤（暂停/否定/降到 0）'
,source_doc         string comment '来源执行规格文件路径（step 级）'
,valid_from         string comment '生效日期'
,valid_to           string comment '失效日期（空为长期）'
)
comment 'Agent 动作意图映射（运营日历-处置流程步骤到意图）'
lifecycle 3650
;

insert overwrite table ad_ai_sig_ops_cal_flow_step_eval_conf
select flow_id, flow_name, step_no, action_type, intent_code
      ,eval_days_override, is_terminal, source_doc, valid_from, valid_to
from (
    -- ---------- 基础流程：活动 ----------
    select 'BF_CAMP_01' as flow_id, '活动减损' as flow_name
          ,cast(null as int) as step_no, 'BUDGET_DOWN' as action_type
          ,'CONV_COST' as intent_code
          ,cast(null as int) as eval_days_override, 0 as is_terminal
          ,'处置流程/执行规格/BF_CAMP_01.yaml#S1' as source_doc
          ,'2026-12-10' as valid_from, cast(null as string) as valid_to
    union all
    select 'BF_CAMP_01', '活动减损', null, 'PAUSE', 'TERMINAL_STOP'
          ,cast(null as int), 1
          ,'处置流程/执行规格/BF_CAMP_01.yaml#S2', '2026-12-10', null
    union all
    select 'BF_CAMP_02', '活动放量提预算', null, 'BUDGET_UP', 'CONV_EXPAND'
          ,cast(null as int), 0
          ,'处置流程/执行规格/BF_CAMP_02.yaml#S1', '2026-12-10', null
    union all
    -- 库存保护：S1 降为原预算 50%、S2 降至 1，意图相同，合并为一行
    select 'BF_CAMP_03', '活动库存保护', null, 'BUDGET_DOWN', 'INV_PROTECT'
          ,cast(null as int), 0
          ,'处置流程/执行规格/BF_CAMP_03.yaml#S1,S2', '2026-12-10', null
    union all
    -- withdraw 恢复预算（BUDGET_RESTORE → BUDGET_UP），同属库存保护
    select 'BF_CAMP_03', '活动库存保护', null, 'BUDGET_UP', 'INV_PROTECT'
          ,cast(null as int), 0
          ,'处置流程/执行规格/BF_CAMP_03.yaml#withdraw', '2026-12-10', null
    -- ---------- 基础流程：广告位 ----------
    union all
    -- AD_PERF_01 分支：一步降到 0%，视为不可逆，走止损
    select 'BF_PLMT_01', '广告位降溢价', 0, 'SET_PLACEMENT_BID', 'TERMINAL_STOP'
          ,cast(null as int), 1
          ,'处置流程/执行规格/BF_PLMT_01.yaml#by_diagnosis.AD_PERF_01.S0', '2026-12-10', null
    union all
    -- AD_PERF_02 分支：每次降 20 个百分点，属降本
    select 'BF_PLMT_01', '广告位降溢价', 1, 'SET_PLACEMENT_BID', 'CONV_COST'
          ,cast(null as int), 0
          ,'处置流程/执行规格/BF_PLMT_01.yaml#S1', '2026-12-10', null
    union all
    select 'BF_PLMT_02', '广告位提溢价', null, 'SET_PLACEMENT_BID', 'CONV_EXPAND'
          ,cast(null as int), 0
          ,'处置流程/执行规格/BF_PLMT_02.yaml#S1', '2026-12-10', null
    -- ---------- 基础流程：推广品 / 搜索词 ----------
    union all
    select 'BF_PRAD_01', '推广品止损暂停', null, 'PAUSE', 'TERMINAL_STOP'
          ,cast(null as int), 1
          ,'处置流程/执行规格/BF_PRAD_01.yaml#S1', '2026-12-10', null
    union all
    select 'BF_TERM_01', '搜索词与搜索品否定', null, 'ADD_NEGATIVE', 'TERMINAL_STOP'
          ,cast(null as int), 1
          ,'处置流程/执行规格/BF_TERM_01.yaml#S1', '2026-12-10', null
    -- ---------- 基础流程：投放对象 ----------
    union all
    -- S1 与 S2 都是 BID_DOWN、意图相同，合并为一行
    select 'BF_TRGT_01', '投放对象减损', null, 'BID_DOWN', 'CONV_COST'
          ,cast(null as int), 0
          ,'处置流程/执行规格/BF_TRGT_01.yaml#S1,S2', '2026-12-10', null
    union all
    select 'BF_TRGT_01', '投放对象减损', null, 'PAUSE', 'TERMINAL_STOP'
          ,cast(null as int), 1
          ,'处置流程/执行规格/BF_TRGT_01.yaml#S3', '2026-12-10', null
    union all
    select 'BF_TRGT_02', '投放对象放量提价', null, 'BID_UP', 'CONV_EXPAND'
          ,cast(null as int), 0
          ,'处置流程/执行规格/BF_TRGT_02.yaml#S1', '2026-12-10', null
    union all
    select 'BF_TRGT_03', '投放对象降本', null, 'BID_DOWN', 'CONV_COST'
          ,cast(null as int), 0
          ,'处置流程/执行规格/BF_TRGT_03.yaml#S1', '2026-12-10', null
    union all
    -- 唯一声明 traffic 的基础流程，默认 1 天
    select 'BF_TRGT_04', '投放对象冷启动提价', null, 'BID_UP', 'TRAFFIC_NEW'
          ,cast(null as int), 0
          ,'处置流程/执行规格/BF_TRGT_04.yaml#S1', '2026-12-10', null
    -- ---------- 组合流程 ----------
    union all
    -- S1 执行新建（大词独立活动 / 小词共享活动 / 搜索品），S2 观察 14 天后移交基础流程
    select 'CF_OPPT_01', '优质搜索词与搜索品收割', null, 'CREATE', 'CONV_STRUCT'
          ,cast(null as int), 0
          ,'处置流程/执行规格/CF_OPPT_01.yaml#S1,S2', '2026-12-10', null
    union all
    -- 捡漏：加词或建活动后立即进入 END_PROTECTED，按意图字典的 14 天评估
    select 'CF_OPPT_02', '低价捡漏', null, 'CREATE', 'CONV_STRUCT'
          ,cast(null as int), 0
          ,'处置流程/执行规格/CF_OPPT_02.yaml#S1', '2026-12-10', null
    union all
    -- S1：先在来源活动降价
    select 'CF_PROB_01', '核心词引流隔离', null, 'BID_DOWN', 'CONV_COST'
          ,cast(null as int), 0
          ,'处置流程/执行规格/CF_PROB_01.yaml#S1', '2026-12-10', null
    union all
    -- S2：还原出价 + 隔离到独立活动（WITHDRAW 不单独登记，随 CREATE 一起评估）
    select 'CF_PROB_01', '核心词引流隔离', null, 'CREATE', 'CONV_STRUCT'
          ,cast(null as int), 0
          ,'处置流程/执行规格/CF_PROB_01.yaml#S2', '2026-12-10', null
    union all
    -- S3：原广告组否定
    select 'CF_PROB_01', '核心词引流隔离', null, 'ADD_NEGATIVE', 'TERMINAL_STOP'
          ,cast(null as int), 1
          ,'处置流程/执行规格/CF_PROB_01.yaml#S3', '2026-12-10', null
    union all
    -- S5：隔离活动词试探加价。规格显式声明 base_days=5、metric=traffic，
    --     是 TRAFFIC_NEW 默认 1 天的唯一覆盖点
    select 'CF_PROB_01', '核心词引流隔离', null, 'BID_UP', 'TRAFFIC_NEW'
          ,5, 0
          ,'处置流程/执行规格/CF_PROB_01.yaml#S5', '2026-12-10', null
) t
;
