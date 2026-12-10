-- ============================================================================
-- 表名  : ad_ai_sig_ops_cal_intent_infer_conf
-- 中文名: 非 Agent 动作目的推断规则（运营日历 · 无固定流程的动作怎么定性）
-- 粒度  : 一条推断规则一行（13 行，覆盖全部 11 个动作原语）
-- 定位  : Agent 动作有流程规格直接声明目的（见 ad_ai_sig_ops_cal_flow_step_eval_conf），
--         非 Agent 动作（运营人工、系统策略、规则配置）没有流程，目的只能推断。
--         本表把"什么动作 + 什么对象状态 → 什么目的"显式写出来，命中即用，
--         并标注证据等级——"动作原语自身属性"和"猜的"必须能分开。
--
-- 判定优先级（rule_id 越大越先，命中即停）:
--   outcome_df 2b 步的执行顺序是：
--     ① 查 flow_step_eval_conf（Agent，精确 (flow_id, step_no, action_type)）
--     ② 查 flow_step_eval_conf（Agent，step_no 留空的流程级兜底）
--     ③ 查本表（非 Agent，但 Agent 动作没登记规格时也会落到这里兜底）
--     ④ 诊断兜底：flow_id 空 + diagnosis_code='AD_TRAF_01' + BID_UP/ADD_TARGET → TRAFFIC_NEW
--     ⑤ 默认 CONV_COST
--   metric_source 相应记为 FLOW_STEP / INFERRED / DIAGNOSIS_FALLBACK / DEFAULT。
--   （上一版的 TERMINAL_RULE 已并入本表的 rule_id=100 两行，取值收敛为 4 个。）
--
-- 证据等级（evidence_level）——本列是本表最重要的字段:
--   PRIMITIVE  动作原语本身就是这个目的，不需要看上下文，也不该被推翻。
--              （暂停/否定 = 止损；新建 = 结构扩张；开启 = 复投。）
--   INFERRED   由动作方向 + 业务常识得出，方向性明确但没有量化验证。
--              （降价 = 降本、加价 = 放量、加预算 = 放量、降预算 = 降本。）
--   HYPOTHESIS 需要对象状态才能判定，且状态判据尚未验证，默认关闭（enabled=0）。
--              目前只有一条：新对象 + 低曝光 + 加价 = 引流。
--              关闭原因：需要类目平均点击率 ctr_base 才能区分"低曝光"和"有曝光点击少"，
--              该基准数据来源未确认（设计文档 §7 待确认 8）。规则先登记、先不生效，
--              避免用未验证的规则改历史动作的目的。
--
-- 为什么允许"未判定"而不是硬猜:
--   推断错的目的会让 verdict 按错的指标族评判（比如把"新品引流加价"当"放量加价"，
--   用 ACOS 标准判它无效）。宁可按默认 CONV_COST 落、并标 source=INFERRED，
--   也不要把一条 HYPOTHESIS 规则默认打开后不声不响地改写全体历史。
--
-- 维护  : 不分区，不由日任务覆盖；规则上线需先在 S7 回测里看命中分布，
--         验证通过后把 enabled 由 0 改 1；废弃规则改 valid_to 不删除。
-- ============================================================================

create table if not exists ad_ai_sig_ops_cal_intent_infer_conf
(
 rule_id        int    comment '优先级，越大越先命中（命中即停）'
,action_type    string comment '归一动作，同 action_ds.action_type（11 值枚举）'
,action_direction string comment '动作方向 UP/DOWN；空=不限'
,condition_expr string comment '对象状态判据（可执行伪 SQL，引用 action_ds 字段与动作前窗口指标）；空=不限'
,purpose_code   string comment '命中后的目的，指向 ad_ai_sig_ops_cal_metric_type_conf.purpose_code'
,evidence_level string comment '证据等级 PRIMITIVE/INFERRED/HYPOTHESIS'
,enabled        int    comment '1=生效 0=关闭（HYPOTHESIS 默认关闭）'
,rule_desc      string comment '规则说明：为什么这么定、典型场景'
,valid_from    string comment '生效日期'
,valid_to      string comment '失效日期（空为长期）'
)
comment '非 Agent 动作目的推断规则（运营日历-无固定流程动作的目的定性）'
;

insert overwrite table ad_ai_sig_ops_cal_intent_infer_conf
select rule_id, action_type, action_direction, condition_expr, purpose_code
      ,evidence_level, enabled, rule_desc, valid_from, valid_to
from (
    -- ===== 100：不可逆动作，目的固定为止损，不看上下文 =====
    select 100 as rule_id, 'PAUSE' as action_type, cast(null as string) as action_direction
          ,cast(null as string) as condition_expr, 'TERMINAL_STOP' as purpose_code
          ,'PRIMITIVE' as evidence_level, 1 as enabled
          ,'暂停即是止损：动作原语不可逆，目的没有歧义，评估只能做事后复查。覆盖日志里的"暂停广告活动/暂停广告组/暂停推广品/暂停投放词"。' as rule_desc
          ,'2026-12-10' as valid_from, cast(null as string) as valid_to
    union all
    select 100, 'ADD_NEGATIVE', null, null, 'TERMINAL_STOP', 'PRIMITIVE', 1
          ,'否定即是止损：否词/否品不可逆，且否定之后被否对象自己不再有数据，只能看所属范围的订单有没有守住。'
          ,'2026-12-10', null
    -- ===== 90：新增对象，目的是结构扩张 =====
    union all
    select 90, 'CREATE', null, null, 'CONV_STRUCT', 'PRIMITIVE', 1
          ,'新建即是结构扩张：评估的是新活动/新广告组/新增推广品自己能不能起量，不与原对象的前后对比混算。'
          ,'2026-12-10', null
    union all
    select 90, 'ADD_TARGET', null, null, 'CONV_STRUCT', 'PRIMITIVE', 1
          ,'加词/加定向即是结构扩张：新增投放对象自己的点击与订单。注：action_ds 当前把"新增广告组/新增推广品"归到 CREATE，本行是为枚举完整性预留。'
          ,'2026-12-10', null
    -- ===== 80：重新开启 =====
    union all
    select 80, 'ENABLE', null, null, 'CONV_RESTORE', 'INFERRED', 1
          ,'开启已暂停对象＝复投：不增加投入强度，只是恢复；评估开启后订单/曝光是否回到暂停前水平，没起色说明暂停原因未解决。'
          ,'2026-12-10', null
    -- ===== 70：加价但对象缺流量（唯一 HYPOTHESIS，默认关闭） =====
    union all
    select 70, 'BID_UP', 'UP'
          ,'lifecycle in (''NEW'') and pre_impr_avg < 100'
          ,'TRAFFIC_NEW', 'HYPOTHESIS', 0
          ,'新对象 + 低曝光 + 加价＝引流：与 BF_TRGT_04 的判定标准同构，但非 Agent 动作看不到 flow_id，只能靠对象状态推断。需要类目平均点击率 ctr_base 才能区分"曝光不足"与"有曝光点击少"，基准未接入，先关闭。'
          ,'2026-12-10', null
    -- ===== 60：广告位溢价调整，方向决定目的 =====
    union all
    select 60, 'SET_PLACEMENT_BID', 'DOWN', null, 'CONV_COST', 'INFERRED', 1
          ,'降广告位溢价＝降本：广告位花费占比过高时压缩该位置的投入，评估活动 ACOS 是否改善。'
          ,'2026-12-10', null
    union all
    select 60, 'SET_PLACEMENT_BID', 'UP', null, 'CONV_EXPAND', 'INFERRED', 1
          ,'提广告位溢价＝放量：该广告位转化好于其余位置时加大投入，评估广告位订单是否增加且活动 ACOS 不恶化。'
          ,'2026-12-10', null
    -- ===== 50：预算调整，方向决定目的 =====
    union all
    select 50, 'BUDGET_UP', null, null, 'CONV_EXPAND', 'INFERRED', 1
          ,'加预算＝放量：活动订单受预算限制（超预算/花费贴顶）时放量。注意排除 BF_CAMP_03 的 BUDGET_RESTORE（那属于库存保护，Agent 动作由流程规格定为 INV_PROTECT，不落到本规则）。'
          ,'2026-12-10', null
    union all
    select 50, 'BUDGET_DOWN', null, null, 'CONV_COST', 'INFERRED', 1
          ,'降预算＝降本/减损：活动零单或 ACOS 超线时压缩预算。与"暂停"的区别：仍保留投放，属于可逆调整，不走终止复查。'
          ,'2026-12-10', null
    -- ===== 40：出价调整，方向决定目的（加价引流那条已在 70 拦截） =====
    union all
    select 40, 'BID_UP', 'UP', null, 'CONV_EXPAND', 'INFERRED', 1
          ,'加价＝放量（默认）：对象已有流量、ACOS 在目标线内时提价换更多订单。缺流量的场景由 rule_id=70 先行拦截（关闭时落到本行）。'
          ,'2026-12-10', null
    union all
    select 40, 'BID_DOWN', 'DOWN', null, 'CONV_COST', 'INFERRED', 1
          ,'降价＝降本（默认）：ACOS/CPC 超线时压单位成本，评估花费下降且订单降幅可控。零单对象的降价同属此目的——动作可逆，不按止损处理。'
          ,'2026-12-10', null
    -- ===== 0：兜底 =====
    union all
    select 0, 'OTHER', null, null, 'CONV_COST', 'INFERRED', 1
          ,'未归一出价/预算/结构动作的兜底：按降本评估，与 metric_type 列新增前的默认行为一致。若该动作占比超过 10%，应先补 action_ds 的动作名映射，而不是靠本规则兜。'
          ,'2026-12-10', null
) t
;
