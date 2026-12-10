-- ============================================================================
-- 表名  : ad_ai_sig_ops_cal_intent_conf
-- 中文名: 意图字典（运营日历 · 动作意图的唯一权威定义）
-- 粒度  : 一个 intent_code 一行（7 行，全量）
-- 定位  : 回答"这个动作想达成什么"，并给出判定它达成没有所需的全部参数：
--           主指标(primary_metric) + 方向(metric_direction) + 达成/恶化阈值 + 观察窗口。
--         本表是唯一权威：指标和周期只在这里定义一次，别处一律引用 intent_code。
--
-- 为什么不再用中文当字段名/枚举值：
--   上一版用 metric_type='traffic' + metric_label='引流' + 自由文本 eval_metric，
--   结果是"意图里的指标"和"评估时的指标"对不上——eval_metric 写的是
--   'campaign_wasted_spend, campaign_acos' 这种文档描述，outcome_df 里根本没有这一列。
--   本版把中文降级为展示列 intent_name，判定只认 primary_metric 这个机器码，
--   且该码必须对应 outcome_df 真实算出来的一个指标（clicks/orders/acos/cpc/cost/impr）。
--
-- 与另两张表的关系（契约收敛）：
--   ad_ai_sig_ops_cal_flow_step_eval_conf  → (flow_id, step_no, action_type) 映射到 intent_code
--   ad_ai_sig_ops_cal_intent_infer_conf    → (action_type, direction) 映射到 intent_code
--   两张映射表都只输出 intent_code（和可选的窗口覆盖），不再各自携带指标和周期副本。
--   三方共用同一个 intent_code，从结构上消除"无法相互匹配"的问题。
--
-- 判定方式（outcome_df 第 8 步按此执行，三种 verdict_mode）：
--   LIFT      比较动作前后主指标的变化率，扣掉同租户同期大盘，得到 signed_lift：
--               UP  : signed_lift =  lift
--               DOWN: signed_lift = -lift
--             signed_lift >= achieve_th → ACHIEVED
--             signed_lift <= -harm_th   → HARMED
--             其余                       → NOT_ACHIEVED
--             guardrail 越线（guardrail_signed <= -guardrail_th）时，即使主指标达成也不判 ACHIEVED。
--   ABSOLUTE  新对象没有动作前数据，直接看动作后绝对值：post_value >= absolute_th → ACHIEVED。
--   EXTERNAL  指标不在本表计算范围内（如断货天数取自库存表），一律 NOT_EVALUABLE，先占位不判。
--
-- 关于"主指标 + 门槛"（用户确认要门槛）：
--   门槛不是第二个判据，只在一件事上生效——主指标达成但门槛被击穿时，否决"达成"。
--   例：放量类订单涨了，但 ACOS 上浮超过 10%，不能算放量成功；
--       止损类 ACOS 降下来了，但范围订单掉了 30% 以上，不能算止损成功。
--
-- 阈值全部是 v1 设计值，未回测，需按租户用 S7 校准（设计文档 §7 待确认 5）。
-- 维护：不分区，不由日任务覆盖；人工修改后重跑本脚本。新增意图必须给出 primary_metric，
--       且该指标必须已在 outcome_df 里可算，否则只能落 NOT_EVALUABLE。
-- ============================================================================

create table if not exists ad_ai_sig_ops_cal_intent_conf
(
 intent_code         string comment '意图代码（主键），如 TERMINAL_STOP'
,intent_name         string comment '意图中文名（仅展示，不参与判定）'
,primary_metric      string comment '主指标机器码 clicks/orders/acos/cpc/cost/impr/stockout_days，必须是 outcome_df 可算的指标'
,metric_direction    string comment '主指标方向 UP=越高越好 DOWN=越低越好'
,metric_scope        string comment '评估范围 OBJ=动作对象自身 SCOPE=对象归属的活动 NEW_OBJECT=新建对象 EXTERNAL=外部指标'
,verdict_mode        string comment '判定方式 LIFT=前后变化率 ABSOLUTE=动作后绝对值 EXTERNAL=不判'
,achieve_th          double comment '达成阈值（正数幅度）：signed_lift >= achieve_th 判 ACHIEVED'
,harm_th             double comment '恶化阈值（正数幅度）：signed_lift <= -harm_th 判 HARMED'
,guardrail_metric    string comment '门槛指标，可空；只在越线时否决"达成"，不是第二个判据'
,guardrail_direction string comment '门槛方向 UP/DOWN'
,guardrail_th        double comment '门槛阈值（正数幅度）：门槛指标恶化超过该幅度则否决达成'
,absolute_th         double comment 'ABSOLUTE 模式的达成门槛：post_value >= absolute_th'
,min_impr            int    comment '数据有效性下限：前后曝光均低于该值判 INCONCLUSIVE；引流类为 0（冷启动本来就没曝光）'
,pre_days            int    comment '动作前取数天数'
,post_days           int    comment '动作后取数天数'
,attr_days           int    comment '归因等待天数（取数延迟）'
,eval_days           int    comment '评估周期 = post_days + attr_days，动作后第几天可判定'
,intent_desc         string comment '意图说明：判定前提 + 典型场景'
,sort_no             int    comment '展示排序'
)
comment '意图字典（运营日历-动作意图的唯一权威定义）'
lifecycle 3650
;

insert overwrite table ad_ai_sig_ops_cal_intent_conf
select intent_code, intent_name, primary_metric, metric_direction, metric_scope
      ,verdict_mode, achieve_th, harm_th, guardrail_metric, guardrail_direction
      ,guardrail_th, absolute_th, min_impr, pre_days, post_days, attr_days
      ,eval_days, intent_desc, sort_no
from (
    -- 1. 引流：对象还没流量，看点击有没有起来；冷启动本来就没曝光，不能用 100 曝光下限
    select 'TRAFFIC_NEW' as intent_code, '引流' as intent_name
          ,'clicks' as primary_metric, 'UP' as metric_direction, 'OBJ' as metric_scope
          ,'LIFT' as verdict_mode
          ,cast(0.20 as double) as achieve_th, cast(0.20 as double) as harm_th
          ,cast(null as string) as guardrail_metric, cast(null as string) as guardrail_direction
          ,cast(null as double) as guardrail_th, cast(null as double) as absolute_th
          ,0 as min_impr, 1 as pre_days, 1 as post_days, 0 as attr_days, 1 as eval_days
          ,'对象曝光/点击不足，本次动作只要求把流量做起来，不要求出单、也不控 ACOS。看点击而不是曝光：曝光能靠抬价刷出来，点击才是第一个真实信号。动作前点击为 0 时，动作后有任意点击即视为 100% 改善。典型：BF_TRGT_04 冷启动提价、CF_PROB_01 S5 隔离活动词试探加价。' as intent_desc
          ,10 as sort_no
    union all
    -- 2. 放量：订单涨没涨；门槛是 ACOS 不能崩
    select 'CONV_EXPAND', '放量'
          ,'orders', 'UP', 'OBJ'
          ,'LIFT'
          ,0.10, 0.30
          ,'acos', 'DOWN'
          ,0.10, cast(null as double)
          ,100, 5, 5, 2, 7
          ,'对象表现好、有库存有余量，加价/加预算/提溢价换更多订单。主指标看订单是否增加；门槛是 ACOS 上浮不超过 10%——订单涨了但 ACOS 崩了，不算放量成功。典型：BF_CAMP_02 活动放量提预算、BF_TRGT_02 投放对象放量提价、BF_PLMT_02 广告位提溢价。'
          ,20
    union all
    -- 3. 降本：ACOS 降没降；门槛是订单不能被打没
    select 'CONV_COST', '降本'
          ,'acos', 'DOWN', 'OBJ'
          ,'LIFT'
          ,0.05, 0.10
          ,'orders', 'UP'
          ,0.30, cast(null as double)
          ,100, 5, 5, 2, 7
          ,'单位成本偏高（ACOS/CPC 超线）或零单烧钱，降价/降预算/降溢价压成本。主指标看 ACOS 是否下降 ≥5%；门槛是订单降幅不超过 30%——为了降 ACOS 把订单打没，不算降本成功。典型：BF_TRGT_03 投放对象降本、BF_CAMP_01 活动减损、BF_PLMT_01 广告位降溢价、BF_TRGT_01 投放对象减损、CF_PROB_01 S1 核心词先降价。'
          ,30
    union all
    -- 4. 结构扩张：新对象没有"动作前"，只能看动作后绝对值
    select 'CONV_STRUCT', '结构扩张'
          ,'orders', 'UP', 'NEW_OBJECT'
          ,'ABSOLUTE'
          ,cast(null as double), cast(null as double)
          ,cast(null as string), cast(null as string)
          ,cast(null as double), cast(1 as double)
          ,0, 0, 14, 0, 14
          ,'新建活动、新增投放词、复制到独立活动。新对象没有动作前历史，所以不比较前后，只看动作后 14 天内是否出单（post_orders >= 1）。评估对象是新建出来的那个对象本身，不与原对象混算。典型：CF_OPPT_01 收割新建活动、CF_OPPT_02 低价捡漏、CF_PROB_01 S2 核心词隔离到独立活动。'
          ,40
    union all
    -- 5. 复投：开启后订单是否恢复
    select 'CONV_RESTORE', '复投'
          ,'orders', 'UP', 'OBJ'
          ,'LIFT'
          ,0.10, 0.30
          ,'acos', 'DOWN'
          ,0.10, cast(null as double)
          ,100, 7, 5, 2, 7
          ,'重新开启已暂停的活动/广告组/投放词。不增加投入强度，只是恢复；看开启后订单是否回到暂停前水平，没起色说明暂停原因没解决。典型：日志里的"开启广告活动/开启广告组/开启投放词"。'
          ,50
    union all
    -- 6. 止损：对象停掉后自己没有数据，看它归属的活动 ACOS 有没有好转
    select 'TERMINAL_STOP', '止损'
          ,'acos', 'DOWN', 'SCOPE'
          ,'LIFT'
          ,0.05, 0.10
          ,'orders', 'UP'
          ,0.30, cast(null as double)
          ,100, 7, 7, 7, 14
          ,'暂停或否定类不可逆动作。被停对象执行后自己没有数据，所以评估范围提到它归属的广告活动/广告组，看范围 ACOS 是否下降 ≥5%；门槛是范围订单降幅不超过 30%——ACOS 降了但把订单打没了，不算止损成功。观察结构为动作前 7 天 vs 动作后第 1–7 天，第 14 天取数（留 7 天归因）。典型：所有暂停/否定。'
          ,60
    union all
    -- 7. 库存保护：指标不在本表，先占位
    select 'INV_PROTECT', '库存保护'
          ,'stockout_days', 'DOWN', 'EXTERNAL'
          ,'EXTERNAL'
          ,cast(null as double), cast(null as double)
          ,cast(null as string), cast(null as string)
          ,cast(null as double), cast(null as double)
          ,cast(null as int), cast(null as int), cast(null as int), cast(null as int), cast(null as int)
          ,'库存不足时收缩预算、库存恢复后恢复预算。目标是"别断货"，评估指标是断货天数和预算恢复时延，取自库存表，不在本表的计算范围内，本轮一律 NOT_EVALUABLE 占位。典型：BF_CAMP_03 活动库存保护。'
          ,70
) t
;
