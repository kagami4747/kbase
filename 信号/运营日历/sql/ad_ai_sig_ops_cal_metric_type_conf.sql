-- ============================================================================
-- 表名  : ad_ai_sig_ops_cal_metric_type_conf
-- 中文名: 评估目的字典（运营日历 · 全体操作行为"目的"的唯一枚举）
-- 粒度  : 一个 purpose_code 一行（7 行，全量）
-- 定位  : 回答"这次动作的目的是什么"。每个目的固定三件事——
--           评估指标(eval_metric) + 目的(purpose) + 目的描述(purpose_desc)，
--         并映射到 outcome_df 落表的机器枚举 metric_type。
--
--         本表是 Agent 动作与非 Agent 动作共用的目的词汇表，两条来源都指向它：
--           Agent 动作   → ad_ai_sig_ops_cal_flow_step_eval_conf.purpose_code
--                          （固定流程，目的由执行规格直接声明，不推断）
--           非Agent 动作 → ad_ai_sig_ops_cal_intent_infer_conf.purpose_code
--                          （无固定流程，按动作原语+对象状态推断，允许未判定）
--         outcome_df 2b 步解析出 purpose_code 后 join 本表，物化成 metric_type/metric_label。
--         这样"全体操作行为"最终都落到同一套目的上，可横向对比"同样目的的 Agent 动作和
--         人工动作，谁做得更好"。
--
-- 为什么不是只有 traffic/conversion/terminal_review 三个值：
--   那三个是 outcome_df 判定规则族（机器用），不是业务目的。同一个 conversion 既能是
--   "放量"（ACOS 好，要更多单）也能是"降本"（ACOS 差，要更少钱），评估指标都是订单+ACOS，
--   但预期方向相反，混成一个值就无法解释"这次动作到底想看什么变好"。
--   所以本表把"net 目的"和"机器枚举"拆成两列：purpose_code 是目的，metric_type 是判定族。
--
-- 关于 metric_type 的 4 个取值：
--   traffic / conversion / terminal_review 是 outcome_df 现有判定规则能表达的三族；
--   inventory 是为 BF_CAMP_03 库存保护新增的第四族（评估断货天数、预算恢复时延，
--   既不是流量也不是转化）。outcome_df 目前的 verdict 仍按 action_type 判定，
--   metric_type 是说明性字段，新增 inventory 不改变现有判定行为。
--
-- 维护  : 不分区，不由日任务覆盖；人工追加/修改后重跑本脚本。
--         新增目的必须同时给出 eval_metric——只加标签不给指标，这个目的就无法被验证，不允许。
-- ============================================================================

create table if not exists ad_ai_sig_ops_cal_metric_type_conf
(
 purpose_code       string comment '目的代码（主键），如 TRAFFIC_NEW'
,metric_type        string comment '判定规则族（outcome_df 落表值）traffic/conversion/terminal_review/inventory'
,eval_metric        string comment '评估指标：这个目的要看哪些数变好'
,purpose            string comment '目的（人类可读短标签），如 引流'
,purpose_desc       string comment '目的描述：判定前提 + 典型场景'
,agent_usable       int    comment '1=Agent 流程步骤会用到该目的'
,non_agent_usable   int    comment '1=非 Agent 动作推断会产出该目的'
,sort_no            int    comment '展示排序'
)
comment '评估目的字典（运营日历-全体操作行为的目的枚举）'
;

insert overwrite table ad_ai_sig_ops_cal_metric_type_conf
select purpose_code, metric_type, eval_metric, purpose, purpose_desc
      ,agent_usable, non_agent_usable, sort_no
from (
    -- 1. 引流：对象还没有流量，先解决"有没有人看到、有没有人点"，不谈出单和成本
    select 'TRAFFIC_NEW' as purpose_code, 'traffic' as metric_type
          ,'曝光、点击' as eval_metric
          ,'引流' as purpose
          ,'对象曝光/点击不足，本次动作只要求把流量做起来，不要求出单、也不控 ACOS。典型场景：BF_TRGT_04 冷启动提价、CF_PROB_01 S5 隔离活动词无流量时的试探加价。判定前提：对象仍处于缺流量状态（曝光或点击低于分档线），此时用转化标准评判会误判为无效。' as purpose_desc
          ,1 as agent_usable, 1 as non_agent_usable, 10 as sort_no
    union all
    -- 2. 放量：对象已经跑通，用更多钱换更多单
    select 'CONV_EXPAND', 'conversion'
          ,'订单、ACOS、花费'
          ,'放量'
          ,'对象表现好（ACOS 在目标线内、库存充足、预算有余量），通过加价/加预算/提溢价换更多订单。预期方向：花费上升、订单上升、ACOS 不显著恶化。典型场景：BF_CAMP_02 活动放量提预算、BF_TRGT_02 投放对象放量提价、BF_PLMT_02 广告位提溢价。'
          ,1, 1, 20
    union all
    -- 3. 降本：单位成本太高，压成本，接受单量小幅回落
    select 'CONV_COST', 'conversion'
          ,'ACOS、CPC、花费'
          ,'降本'
          ,'单位成本偏高（ACOS/CPC 超线）或零单烧钱，通过降价/降预算/降溢价压缩成本。预期方向：花费下降、ACOS 下降、订单降幅可控。这是 Agent 与非 Agent 动作里最常见的默认目的。典型场景：BF_TRGT_03 投放对象降本、BF_CAMP_01 活动减损、BF_PLMT_01 广告位降溢价、BF_TRGT_01 投放对象减损、CF_PROB_01 S1 核心词先降价。'
          ,1, 1, 30
    union all
    -- 4. 结构扩张：新增对象，看新对象自己能不能成长
    select 'CONV_STRUCT', 'conversion'
          ,'新增对象订单、新增对象ACOS/CPC'
          ,'结构扩张'
          ,'新建活动、新增投放词、复制到独立活动，评估的是"新增出来的这个对象自己能不能起量"，而不是原对象的前后对比。典型场景：CF_OPPT_01 收割新建活动、CF_OPPT_02 低价捡漏建活动/加词、CF_PROB_01 S2 核心词隔离到独立活动。注意：被复制/被否定的原对象表现要与新对象分开算，否则会把"结构调整"误读成"原对象变好/变差"。'
          ,1, 1, 40
    union all
    -- 5. 复投：把停掉的再开起来
    select 'CONV_RESTORE', 'conversion'
          ,'订单、曝光'
          ,'复投'
          ,'重新开启已暂停的活动/广告组/投放词，评估开启后表现是否回到暂停前的预期水平。与"放量"的区别：复投不增加投入强度，只是恢复；若开启后仍无起色，说明暂停原因没解决，应回退而不是继续观察。典型场景：日志里的"开启广告活动/开启广告组/开启投放词"。'
          ,0, 1, 50
    union all
    -- 6. 止损：不可逆动作，事后复查
    select 'TERMINAL_STOP', 'terminal_review'
          ,'花费、订单（范围级）'
          ,'止损'
          ,'暂停或否定类不可逆动作，没有常规观察期，动作后第 14 天做一次事后复查（动作前 7 天 vs 动作后第 1–7 天，再留 7 天归因）。评估的是"停掉之后有没有丢掉不该丢的单"，不是"停得对不对"。典型场景：BF_CAMP_01 S2 暂停活动、BF_PRAD_01 暂停推广品、BF_TRGT_01 S3 暂停投放对象、BF_TERM_01 否定、BF_PLMT_01 S0 溢价直接降到 0、CF_PROB_01 S3 原广告组否定，以及日志里所有人工暂停/否词。'
          ,1, 1, 60
    union all
    -- 7. 库存保护：目标既不是流量也不是转化，是别断货
    select 'INV_PROTECT', 'inventory'
          ,'断货天数、预算恢复时延'
          ,'库存保护'
          ,'库存不足时收缩预算避免断货、库存恢复后恢复预算。评估的是"断货有没有被避免"和"预算恢复是否及时"，不是订单或 ACOS——用转化标准评判会把"主动压量"误判为无效。典型场景：BF_CAMP_03 活动库存保护（S1 降至原预算 50%、S2 降至 1、库存恢复后 BUDGET_RESTORE）。'
          ,1, 0, 70
) t
;
