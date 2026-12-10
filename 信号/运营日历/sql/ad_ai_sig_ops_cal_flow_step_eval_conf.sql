-- ============================================================================
-- 表名  : ad_ai_sig_ops_cal_flow_step_eval_conf
-- 中文名: Agent 动作评估规格（运营日历 · 处置流程逐步骤的目的与评估标准）
-- 粒度  : 一个 (flow_id, step_no, action_type) 一行（21 行，覆盖全部 14 个流程）
-- 定位  : 回答"Agent 做的这个动作，目的是什么、按什么指标评估、观察多少天"。
--         Agent 动作走固定流程，目的不需要推断——执行规格里 observe.metric 已经声明，
--         本表把 14 个流程规格里的每一步原样落成一张可查询的表，
--         outcome_df 按 (flow_id, step_no, action_type) 查本表，命中即用。
--
--         本表只做"Agent 一侧"的声明；目的的具体含义（评估指标+目的+目的描述）
--         统一放在 ad_ai_sig_ops_cal_metric_type_conf，本表用 purpose_code 指向它。
--
-- 与上一版 ad_ai_sig_ops_cal_flow_metric_exception_conf 的区别（已改名、语义变更）：
--   上一版只存"偏离 conversion 默认的例外"，全表 2 行，因此"没有这一行"无法区分
--   "这一步确实是 conversion"和"这一步还没梳理"。改名后改为全量登记：14 个流程 21 个组合
--   全部列出，命中即说明"规格已核实"，未命中才落入推断/默认，口径可分辨。
--
-- 为什么全量登记比只登记例外好：
--   1) 例外表只能回答"哪些不是默认"，回答不了"Agent 一共有多少种动作、分别想看什么变好"；
--   2) 每个流程改版（版本号都在涨）时，只维护例外会漏掉"默认步骤被悄悄改掉"的情况；
--   3) 全量登记后，verdict 规则的覆盖率可以直接算：本表 21 行里有多少行已经有对应判定族。
--
-- step_no 留空规则（沿用上一版约定，已核实）:
--   留空 = 该行适用于该 flow_id 下所有该 action_type 的步骤。只在"同一 flow 内同一
--   action_type 的多个步骤评估规格完全相同"时才能留空。
--     · BF_TRGT_01 S1/S2 都是 BID_DOWN、规格相同 → 1 行 step_no 留空
--     · BF_CAMP_03 S1/S2 都是 BUDGET_DOWN、规格相同 → 1 行 step_no 留空
--   必须显式填 step_no 的反例只有一个：
--     · BF_PLMT_01 S0 与 S1 都是 SET_PLACEMENT_BID，但 S0 是 terminal（降到 0）、
--       S1 是 conversion（观察 14 天）→ 两行分别填 0 和 1，不能留空。
--
-- action_type 归一（对齐 action_ds.action_type 的 11 值枚举）:
--   执行规格里的动作原语不是日志动作名，必须先归一，否则 join 不上：
--     BUDGET_RESTORE                      → BUDGET_UP    （日志是"提高预算"）
--     PLACEMENT_DOWN / PLACEMENT_UP       → SET_PLACEMENT_BID（日志是"提高/降低Bid+..."）
--     PAUSE_CAMPAIGN / PAUSE_TARGETING /
--     PAUSE_PRODUCT_AD                    → PAUSE
--     NEGATE                              → ADD_NEGATIVE
--     CREATE_CAMPAIGN / CREATE_CAMPAIGN_
--     OR_REUSE / ADD_TARGETING_OR_CREATE  → CREATE        （action_ds 当前不产出 ADD_TARGET）
--     WITHDRAW（CF_PROB_01 S2）           → 不单独登记：它是 CREATE 的配套还原动作，
--                                          随 S2 的 CREATE 一起评估，撤销本身不产生独立结论
--
-- 观察窗口口径（base_days 只落表存档）:
--   本列记录执行规格 declare 的观察天数，用于对拍和文档化；outcome_df 目前仍固定按
--   7/14/28 三个窗口计算（见该表头注释"已知问题"）。window_struct 标明结构：
--     SIMPLE        = 单窗口，前 N 天 vs 后 N 天
--     TERMINAL_7_7  = _common.yaml 终止复查结构：前 7 天 vs 后 1–7 天，第 14 天取数（留 7 天归因）
--     FLOW_LEVEL    = 无独立步骤观察期，按流程级指标评估（如库存保护的断货天数）
--
-- 维护  : 不分区，不由日任务覆盖；处置流程执行规格改版时人工同步。
--         新增行直接插入；废弃行改 valid_to 不删除，历史可回溯。
--         source_doc 必须写到 step 级，便于复核"这一行是从哪句规格推出来的"。
-- ============================================================================

create table if not exists ad_ai_sig_ops_cal_flow_step_eval_conf
(
 flow_id        string comment '处置流程编号，如 BF_TRGT_04'
,flow_name      string comment '流程中文名，便于人工核对'
,step_no        int    comment '步骤序号，对应 action_ds.step_no；留空=该 flow 内该 action_type 的所有步骤（见头注释留空规则）'
,action_type    string comment '该步骤执行的动作（归一值，同 action_ds.action_type）'
,purpose_code   string comment '动作目的，指向 ad_ai_sig_ops_cal_metric_type_conf.purpose_code'
,eval_metric    string comment '该步骤规格声明的评估指标（原样摘自执行规格 evaluation 段，用于复核）'
,base_days      int    comment '规格声明的观察天数（只落表存档，见头注释观察窗口口径）'
,window_struct  string comment '窗口结构 SIMPLE/TERMINAL_7_7/FLOW_LEVEL'
,is_terminal    int    comment '1=不可逆步骤（暂停/否定/降到 0）'
,source_doc     string comment '来源执行规格文件路径（step 级）'
,valid_from     string comment '生效日期'
,valid_to       string comment '失效日期（空为长期）'
)
comment 'Agent 动作评估规格（运营日历-处置流程逐步骤目的与评估标准）'
;

insert overwrite table ad_ai_sig_ops_cal_flow_step_eval_conf
select flow_id, flow_name, step_no, action_type, purpose_code, eval_metric
      ,base_days, window_struct, is_terminal, source_doc, valid_from, valid_to
from (
    -- ---------- 基础流程：活动 ----------
    select 'BF_CAMP_01' as flow_id, '活动减损' as flow_name
          ,cast(null as int) as step_no, 'BUDGET_DOWN' as action_type
          ,'CONV_COST' as purpose_code
          ,'campaign_wasted_spend, campaign_acos' as eval_metric
          ,7 as base_days, 'SIMPLE' as window_struct, 0 as is_terminal
          ,'处置流程/执行规格/BF_CAMP_01.yaml#S1' as source_doc
          ,'2026-12-10' as valid_from, cast(null as string) as valid_to
    union all
    select 'BF_CAMP_01', '活动减损', null, 'PAUSE', 'TERMINAL_STOP'
          ,'asin_acos, asin_orders', 14, 'TERMINAL_7_7', 1
          ,'处置流程/执行规格/BF_CAMP_01.yaml#S2+evaluation.final', '2026-12-10', null
    union all
    select 'BF_CAMP_02', '活动放量提预算', null, 'BUDGET_UP', 'CONV_EXPAND'
          ,'orders, acos', 7, 'SIMPLE', 0
          ,'处置流程/执行规格/BF_CAMP_02.yaml#S1', '2026-12-10', null
    union all
    -- 库存保护：评估的是断货天数/预算恢复时延，不是订单或 ACOS
    select 'BF_CAMP_03', '活动库存保护', null, 'BUDGET_DOWN', 'INV_PROTECT'
          ,'stockout_days, budget_restore_lag_days', cast(null as int), 'FLOW_LEVEL', 0
          ,'处置流程/执行规格/BF_CAMP_03.yaml#S1,S2+evaluation', '2026-12-10', null
    union all
    -- withdraw 恢复预算（BUDGET_RESTORE → BUDGET_UP），评估预算恢复是否及时
    select 'BF_CAMP_03', '活动库存保护', null, 'BUDGET_UP', 'INV_PROTECT'
          ,'budget_restore_lag_days', cast(null as int), 'FLOW_LEVEL', 0
          ,'处置流程/执行规格/BF_CAMP_03.yaml#withdraw', '2026-12-10', null
    -- ---------- 基础流程：广告位 ----------
    union all
    -- AD_PERF_01 分支：一步降到 0%，视为不可逆，走终止复查
    select 'BF_PLMT_01', '广告位降溢价', 0, 'SET_PLACEMENT_BID', 'TERMINAL_STOP'
          ,'placement_spend_share, campaign_acos', 14, 'TERMINAL_7_7', 1
          ,'处置流程/执行规格/BF_PLMT_01.yaml#by_diagnosis.AD_PERF_01.S0', '2026-12-10', null
    union all
    -- AD_PERF_02 分支：每次降 20 个百分点，观察 14 天
    select 'BF_PLMT_01', '广告位降溢价', 1, 'SET_PLACEMENT_BID', 'CONV_COST'
          ,'placement_spend_share, campaign_acos', 14, 'SIMPLE', 0
          ,'处置流程/执行规格/BF_PLMT_01.yaml#S1', '2026-12-10', null
    union all
    select 'BF_PLMT_02', '广告位提溢价', null, 'SET_PLACEMENT_BID', 'CONV_EXPAND'
          ,'placement_orders, campaign_acos', 14, 'SIMPLE', 0
          ,'处置流程/执行规格/BF_PLMT_02.yaml#S1', '2026-12-10', null
    -- ---------- 基础流程：推广品 / 搜索词 ----------
    union all
    select 'BF_PRAD_01', '推广品止损暂停', null, 'PAUSE', 'TERMINAL_STOP'
          ,'ad_group_wasted_spend, ad_group_acos, asin_orders', 14, 'TERMINAL_7_7', 1
          ,'处置流程/执行规格/BF_PRAD_01.yaml#S1+evaluation', '2026-12-10', null
    union all
    select 'BF_TERM_01', '搜索词与搜索品否定', null, 'ADD_NEGATIVE', 'TERMINAL_STOP'
          ,'ad_group_acos, ad_group_cvr, asin_orders', 14, 'TERMINAL_7_7', 1
          ,'处置流程/执行规格/BF_TERM_01.yaml#S1+evaluation', '2026-12-10', null
    -- ---------- 基础流程：投放对象 ----------
    union all
    -- S1 与 S2 都是 BID_DOWN、规格相同，合并为一行 step_no 留空
    select 'BF_TRGT_01', '投放对象减损', null, 'BID_DOWN', 'CONV_COST'
          ,'acos', 7, 'SIMPLE', 0
          ,'处置流程/执行规格/BF_TRGT_01.yaml#S1,S2', '2026-12-10', null
    union all
    select 'BF_TRGT_01', '投放对象减损', null, 'PAUSE', 'TERMINAL_STOP'
          ,'obj_wasted_spend, asin_orders', 14, 'TERMINAL_7_7', 1
          ,'处置流程/执行规格/BF_TRGT_01.yaml#S3+evaluation.final', '2026-12-10', null
    union all
    select 'BF_TRGT_02', '投放对象放量提价', null, 'BID_UP', 'CONV_EXPAND'
          ,'clicks, orders, acos', 7, 'SIMPLE', 0
          ,'处置流程/执行规格/BF_TRGT_02.yaml#S1', '2026-12-10', null
    union all
    select 'BF_TRGT_03', '投放对象降本', null, 'BID_DOWN', 'CONV_COST'
          ,'cpc, acos, orders', 7, 'SIMPLE', 0
          ,'处置流程/执行规格/BF_TRGT_03.yaml#S1', '2026-12-10', null
    union all
    -- 唯一显式声明 traffic 的基础流程，观察 1 天（不看归因）
    select 'BF_TRGT_04', '投放对象冷启动提价', null, 'BID_UP', 'TRAFFIC_NEW'
          ,'impressions, clicks', 1, 'SIMPLE', 0
          ,'处置流程/执行规格/BF_TRGT_04.yaml#S1', '2026-12-10', null
    -- ---------- 组合流程 ----------
    union all
    -- S1 执行新建（分支：大词独立活动 / 小词共享活动 / 搜索品），S2 观察 14 天后移交基础流程
    select 'CF_OPPT_01', '优质搜索词与搜索品收割', null, 'CREATE', 'CONV_STRUCT'
          ,'new_targeting_orders, asin_orders, asin_acos', 14, 'SIMPLE', 0
          ,'处置流程/执行规格/CF_OPPT_01.yaml#S1,S2', '2026-12-10', null
    union all
    -- 捡漏：加词或建活动后立即进入 END_PROTECTED，没有步骤观察期，按流程级指标评估
    select 'CF_OPPT_02', '低价捡漏', null, 'CREATE', 'CONV_STRUCT'
          ,'lowbid_cpc_vs_source_cpc, lowbid_acos', cast(null as int), 'FLOW_LEVEL', 0
          ,'处置流程/执行规格/CF_OPPT_02.yaml#S1+evaluation', '2026-12-10', null
    union all
    -- S1：先在来源活动降价；S2：还原出价 + 隔离到独立活动；S3：原广告组否定；S5：隔离活动词试探加价
    select 'CF_PROB_01', '核心词引流隔离', null, 'BID_DOWN', 'CONV_COST'
          ,'source_campaign_cvr, source_campaign_acos', 7, 'SIMPLE', 0
          ,'处置流程/执行规格/CF_PROB_01.yaml#S1', '2026-12-10', null
    union all
    select 'CF_PROB_01', '核心词引流隔离', null, 'CREATE', 'CONV_STRUCT'
          ,'isolate_term_clicks, isolate_term_orders', cast(null as int), 'FLOW_LEVEL', 0
          ,'处置流程/执行规格/CF_PROB_01.yaml#S2', '2026-12-10', null
    union all
    select 'CF_PROB_01', '核心词引流隔离', null, 'ADD_NEGATIVE', 'TERMINAL_STOP'
          ,'source_campaign_cvr, source_campaign_acos', 14, 'TERMINAL_7_7', 1
          ,'处置流程/执行规格/CF_PROB_01.yaml#S3', '2026-12-10', null
    union all
    -- S5 显式声明 5 天、metric: traffic（框架默认 1 天，这里是被规格覆盖的第二个已知例外）
    select 'CF_PROB_01', '核心词引流隔离', null, 'BID_UP', 'TRAFFIC_NEW'
          ,'isolate_term_clicks', 5, 'SIMPLE', 0
          ,'处置流程/执行规格/CF_PROB_01.yaml#S5', '2026-12-10', null
) t
;
