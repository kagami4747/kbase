-- ============================================================================
-- 表名  : ad_ai_sig_ops_cal_outcome_df
-- 中文名: 动作效果评估（运营日历 · 效果配对层）
-- 粒度  : 一次动作一行（不再按 7/14/28 固定拆三行）
-- 分区  : ds = 快照日期
-- 上游  : fenghuo_db.ad_ai_sig_ops_cal_action_ds（近 45 天分区）
--         fenghuo_db.ad_ai_sig_ops_cal_intent_conf（意图字典：指标/方向/窗口/阈值）
--         fenghuo_db.ad_ai_sig_ops_cal_flow_step_eval_conf（Agent 动作 → 意图）
--         fenghuo_db.ad_ai_sig_ops_cal_intent_infer_conf（非 Agent 动作 → 意图）
--         fenghuo_db.adv_eva_amzn_target_df / adv_eva_amzn_sku_df / adv_eva_amzn_term_df
-- 下游  : ad_ai_sig_ops_cal_memory_df / 信号层 S7 校准 / 知识库策略优化
-- 临时表: temp_ad_ai_sig_ops_cal_outcome_df_xxx，每次先 drop 再 create（按天调度，前一天的临时表被当天任务自动清理）；
--         同名临时表不分区，并行回填多个 bizdate 会互相覆盖，回填请串行
--
-- 本版结构与上一版的差异（2026-12-10 重做）：
--   1) 粒度从"动作 × 窗口(7/14/28)"改为"一次动作一行"，窗口由意图决定。
--      上一版固定拆三个窗口，导致配置里的观察天数永远进不了计算
--      （BF_TRGT_04 声明 1 天、BF_PLMT_01 声明 14 天，结果都按同一套算），
--      且 28 天窗口大量行因为"窗口没走完"被判 INCONCLUSIVE。
--   2) 目的解析改为两步：先按映射表定 intent_code，再查意图字典拿
--      主指标 / 方向 / 窗口 / 阈值。指标不再是自由文本，而是 outcome 能算的列。
--   3) verdict 从"按 action_type 的一长串 CASE WHEN"改为
--      "主指标 + 方向 + 达成/恶化阈值 + 门槛"，同一套规则适用于所有意图。
--   4) 删掉 win_days 列，新增 intent_* / pre_days / post_days / attr_days /
--      eval_days / eval_due_date / pre_value / post_value / lift_pct /
--      signed_lift_pct / guardrail_* 等列。
--   5) 修掉上一版第 7 步的已知口径问题：基线 post 窗口原本包含动作当天
--      （与对象 post 窗口差 1 天），本版基线统一为 [ad+1, ad+post_days]。
--
-- 已知问题（保留记录）：
--   本任务仍**没有引用 ad_ai_sig_ops_cal_event_df**，大促周的动作照常评估。
--   建议后续新增 promo_overlap_days / promo_confounded 两列做"慎用"标记，
--   先不动 verdict 本身（设计文档 §8 问题 6）。
-- ============================================================================

-- 步骤索引（按执行顺序，便于人工审核时逐段定位）:
--   2.  act      取近 45 天待评估动作，并对齐到"动作日"
--   2b. intent   动作意图解析：intent_code + metric_source + 窗口覆盖
--   2c. act2     act × intent × 意图字典，得到每个动作的完整评估参数
--   3.  perf_obj 对象级日表现（TARGET/CAMPAIGN/AD_GROUP 层 + 被否搜索词），供前后窗口取数
--   4.  pre      动作前窗口汇总 [ad - pre_days, ad - 1]
--   5.  post     动作后窗口汇总 [ad + 1, ad + post_days]
--   6.  base_daily 全店日汇总（租户级，只取 CAMPAIGN 层避免与 TARGET 重复计）
--   7.  base     全店同期基线的前后汇总（对照用，窗口与对象侧对齐）
--   7b. neg_share 否词动作：同范围同一天被否的词，在动作前窗口占范围的点击/花费/订单
--   7c. data_cut 各租户活动表现最新日期（判"观察期走完"用）
--   8.  结果写入 计算主指标前后值、lift、verdict 并写当天分区
--
-- 意图判定优先级（命中即停，见 2b 步）:
--   ① flow_id 非空且 (flow_id, step_no, action_type) 命中 flow_step_eval_conf → FLOW_STEP
--   ② flow_id 非空且 (flow_id, action_type) 命中 step_no 留空的行        → FLOW_STEP
--   ③ 命中 intent_infer_conf（enabled=1 且 condition_expr 为空）          → INFERRED
--   ④ flow_id 空 + diagnosis_code='AD_TRAF_01' + BID_UP/ADD_TARGET         → DIAGNOSIS_FALLBACK
--   ⑤ 默认 CONV_COST                                                      → DEFAULT
--
-- verdict 取值:
--   ACHIEVED        主指标按预期方向改善达到阈值，且门槛未被击穿
--   NOT_ACHIEVED    主指标改善未达阈值，或达成但门槛被击穿
--   HARMED          主指标按相反方向恶化超过阈值
--   INCONCLUSIVE    窗口没走完、样本不足、或前后值无法计算
--   NOT_EVALUABLE   意图是 EXTERNAL（指标不在本表计算范围内，如库存保护的断货天数）
-- ============================================================================

-- 关闭 CBO 自动把参与 join 的表转成 mapjoin。
--   本任务的 pre / post / base / neg_share 四步都是"等值键 + 日期区间"：
--   tenant_id / profile_id / obj_key 三列等值，再加 d 的区间条件。
--   这类 join 用普通 hash join 即可，不需要 mapjoin。
--   一旦被转成 mapjoin，act2（近 45 天全租户动作）远超小表内存上限，报：
--   ODPS-0123065: Hash Join Cursor small table exceeds limitation, limit: 671088640。
--   （event_df 里的 mapjoin 是另一回事：那里的日期维表只有 12,053 行，加 hint 是对的。）
set odps.optimizer.cbo.rule.filter.black=hj;

create table if not exists ad_ai_sig_ops_cal_outcome_df
(
 action_id            string comment '动作ID，关联 ad_ai_sig_ops_cal_action_ds'
,tenant_id            string comment '租户ID'
,profile_id           string comment '广告配置ID'
,campaign_id          string comment '广告活动ID'
,entity_type          string comment '动作对象类型'
,entity_id            string comment '动作对象ID'
,action_type          string comment '归一动作类型'
,action_direction     string comment '动作方向'
,action_source        string comment '执行来源 AGENT/MANUAL/SYSTEM/AUTO_RULE/UNKNOWN'
,action_date_site     string comment '动作日期（站点当地）'
,intent_code          string comment '动作意图，来自 ad_ai_sig_ops_cal_intent_conf'
,intent_name          string comment '意图中文名（展示用）'
,primary_metric       string comment '主指标机器码 clicks/orders/acos/cpc/cost/impr/stockout_days'
,metric_direction     string comment '主指标方向 UP/DOWN'
,metric_scope         string comment '评估范围 OBJ/SCOPE/NEW_OBJECT/EXTERNAL'
,verdict_mode         string comment '判定方式 LIFT/ABSOLUTE/EXTERNAL'
,metric_source        string comment '意图来源 FLOW_STEP/INFERRED/DIAGNOSIS_FALLBACK/DEFAULT'
,perf_level           string comment '效果取数层级 TARGET/CAMPAIGN/AD_GROUP'
,pre_days             int    comment '动作前取数天数'
,post_days            int    comment '动作后取数天数'
,attr_days            int    comment '归因等待天数'
,eval_days            int    comment '评估周期 = post_days + attr_days'
,eval_due_date        string comment '可判定日期 = 动作日 + eval_days'
,pre_impr             bigint comment '动作前曝光'
,pre_clicks           bigint comment '动作前点击'
,pre_cost             double comment '动作前花费'
,pre_orders           bigint comment '动作前订单'
,pre_sales            double comment '动作前广告销售额'
,pre_acos             double comment '动作前 ACOS'
,post_impr            bigint comment '动作后曝光'
,post_clicks          bigint comment '动作后点击'
,post_cost            double comment '动作后花费'
,post_orders          bigint comment '动作后订单'
,post_sales           double comment '动作后广告销售额'
,post_acos            double comment '动作后 ACOS'
,pre_value            double comment '主指标动作前值（按 primary_metric 取数与计算）'
,post_value           double comment '主指标动作后值'
,delta_pct            double comment '主指标对象自身变化率；动作前为 0 且方向 UP 时按 100% 改善处理'
,base_delta_pct       double comment '主指标同租户同期全店变化率'
,lift_pct             double comment 'delta_pct - base_delta_pct'
,signed_lift_pct      double comment '按 metric_direction 归一后的改善幅度：正=改善，负=恶化'
,guardrail_metric     string comment '门槛指标'
,guardrail_delta_pct  double comment '门槛指标对象变化率'
,guardrail_signed_pct double comment '门槛指标按方向归一后的幅度'
,guardrail_hit        int    comment '1=门槛被击穿，达成结论否决'
,verdict              string comment 'ACHIEVED/NOT_ACHIEVED/HARMED/INCONCLUSIVE/NOT_EVALUABLE'
,evaluated_at         string comment '评估日期（分区日）'
,delta_acos_pct       double comment '诊断列：ACOS 相对变化率'
,lift_orders_pct      double comment '诊断列：订单相对大盘增量'
,neg_click_share      double comment '否词类：同范围同一天被否的词，动作前窗口点击占范围点击的比例'
,neg_cost             double comment '否词类：被否词动作前窗口花费'
,neg_orders           bigint comment '否词类：被否词动作前窗口订单'
)
comment '动作效果评估表（运营日历-效果配对，一动作一行）'
partitioned by (ds string comment '快照日期')
lifecycle 730
;

-- ---------------------------------------------------------------------------
-- 2. act：取近 45 天待评估动作，并对齐到"动作日"
--    过滤：撤回（is_revoke=1）、节律摆动（is_rhythm=1）、OTHER 动作不评估。
--    perf_level / perf_key / neg_* 为第 3–5 步的取数键：
--      · ADD_NEGATIVE 看"词所在的范围"：否词(广告活动) 取活动，否词(广告组)/否品 取广告组；
--      · 其余动作取 action_ds 已算好的 obj_type/obj_key。
--    注：TERMINAL_STOP 的评估范围（SCOPE，归属活动）在 2c 步按意图改写 perf_key，
--        不在这里写死，避免和意图字典的 metric_scope 形成两处口径。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_act;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_act as
    select a.action_id
          ,a.tenant_id
          ,a.profile_id
          ,a.campaign_id
          ,a.entity_type
          ,a.entity_id
          ,a.action_type
          ,a.action_direction
          ,a.action_source
          ,a.diagnosis_code
          ,a.flow_id
          ,a.step_no
          ,coalesce(nullif(a.action_date_site,''), a.action_date_bj) as ad_str
          ,to_date(coalesce(nullif(a.action_date_site,''), a.action_date_bj), 'yyyy-mm-dd') as ad
          ,case when a.action_type = 'ADD_NEGATIVE'
                then case when a.action_name = '否词(广告活动)' then 'CAMPAIGN' else 'AD_GROUP' end
                else a.obj_type end as perf_level
          ,case when a.action_type = 'ADD_NEGATIVE'
                then case when (case when a.action_name = '否词(广告活动)' then a.campaign_id else a.ad_group_id end) is not null
                          then concat_ws('|', a.tenant_id, a.profile_id
                                        ,case when a.action_name = '否词(广告活动)' then 'CAMPAIGN' else 'AD_GROUP' end
                                        ,case when a.action_name = '否词(广告活动)' then a.campaign_id else a.ad_group_id end) end
                else a.obj_key end as perf_key
          ,case when a.action_type = 'ADD_NEGATIVE'
                then case when a.action_name = '否词(广告活动)' then 'CAMPAIGN' else 'AD_GROUP' end end as neg_scope_type
          ,case when a.action_type = 'ADD_NEGATIVE'
                then case when a.action_name = '否词(广告活动)' then a.campaign_id else a.ad_group_id end end as neg_scope_id
          ,case when a.action_type = 'ADD_NEGATIVE' then nullif(lower(trim(a.action_term)),'') end as neg_term
          ,case when a.action_type = 'ADD_NEGATIVE' and nullif(trim(a.action_term),'') is not null
                 and (case when a.action_name = '否词(广告活动)' then a.campaign_id else a.ad_group_id end) is not null
                then concat_ws('|', a.tenant_id, a.profile_id, 'SEARCH_TERM'
                              ,case when a.action_name = '否词(广告活动)' then 'CAMPAIGN' else 'AD_GROUP' end
                              ,case when a.action_name = '否词(广告活动)' then a.campaign_id else a.ad_group_id end
                              ,lower(trim(a.action_term))) end as neg_term_key
    from fenghuo_db.ad_ai_sig_ops_cal_action_ds a
    where a.ds >= to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -45, 'dd'), 'yyyymmdd')
      and a.ds <= '${bizdate}'
      and a.is_revoke = 0
      and nvl(a.is_rhythm, 0) = 0
      and a.action_type <> 'OTHER'
      and coalesce(nullif(a.action_date_site,''), a.action_date_bj) is not null
;

-- ---------------------------------------------------------------------------
-- 2b. intent：动作意图解析
--    只产出 intent_code / metric_source / eval_days_override 三列，
--    指标、方向、窗口、阈值一律不在这里出现——免得和意图字典形成两处口径。
--    关联拆成 e1/e2 + ir_dir/ir_any 四段，避免同一关联条件里出现 OR（ODPS JOIN 不支持 OR 条件）。
--    两段推断规则用 row_number 取 rule_id 最大的一行，防止配置表重复行导致 fan-out；
--    enabled=0 的规则（rule_id=70 的引流 HYPOTHESIS）不参与，落回方向默认规则；
--    condition_expr 非空的规则本轮不接入（判据依赖 stage_df 与动作前窗口指标）。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_intent;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_intent as
    select a.action_id
          ,case
               when e1.intent_code is not null then e1.intent_code
               when e2.intent_code is not null then e2.intent_code
               when ir_dir.intent_code is not null then ir_dir.intent_code
               when ir_any.intent_code is not null then ir_any.intent_code
               when a.flow_id is null and a.diagnosis_code = 'AD_TRAF_01'
                    and a.action_type in ('BID_UP','ADD_TARGET') then 'TRAFFIC_NEW'
               else 'CONV_COST'
           end as intent_code
          ,case
               when e1.intent_code is not null then e1.eval_days_override
               when e2.intent_code is not null then e2.eval_days_override
           end as eval_days_override
          ,case
               when e1.intent_code is not null or e2.intent_code is not null then 'FLOW_STEP'
               when ir_dir.intent_code is not null or ir_any.intent_code is not null then 'INFERRED'
               when a.flow_id is null and a.diagnosis_code = 'AD_TRAF_01'
                    and a.action_type in ('BID_UP','ADD_TARGET') then 'DIAGNOSIS_FALLBACK'
               else 'DEFAULT'
           end as metric_source
    from temp_ad_ai_sig_ops_cal_outcome_df_act a
    left join (select flow_id, step_no, action_type, intent_code, eval_days_override
               from fenghuo_db.ad_ai_sig_ops_cal_flow_step_eval_conf
               where step_no is not null and valid_to is null) e1
      on  e1.flow_id = a.flow_id and e1.step_no = a.step_no and e1.action_type = a.action_type
    left join (select flow_id, action_type, intent_code, eval_days_override
               from fenghuo_db.ad_ai_sig_ops_cal_flow_step_eval_conf
               where step_no is null and valid_to is null) e2
      on  e2.flow_id = a.flow_id and e2.action_type = a.action_type
    left join (select action_type, action_direction, intent_code
               from (select action_type, action_direction, intent_code
                           ,row_number() over (partition by action_type, action_direction
                                               order by rule_id desc) as rn
                     from fenghuo_db.ad_ai_sig_ops_cal_intent_infer_conf
                     where enabled = 1 and condition_expr is null
                       and action_direction is not null and valid_to is null) x
               where rn = 1) ir_dir
      on  ir_dir.action_type = a.action_type and ir_dir.action_direction = a.action_direction
    left join (select action_type, intent_code
               from (select action_type, intent_code
                           ,row_number() over (partition by action_type order by rule_id desc) as rn
                     from fenghuo_db.ad_ai_sig_ops_cal_intent_infer_conf
                     where enabled = 1 and condition_expr is null
                       and action_direction is null and valid_to is null) y
               where rn = 1) ir_any
      on  ir_any.action_type = a.action_type
;

-- ---------------------------------------------------------------------------
-- 2c. act2：act × intent × 意图字典
--    作用：把每个动作的完整评估参数展开到行动作粒度，后续 pre/post/base 都从这里取。
--    窗口：eval_days = coalesce(覆盖值, 字典默认)；attr_days = eval_days - post_days。
--    评估范围按 metric_scope 改写：
--      OBJ / NEW_OBJECT → 沿用第 2 步的 perf_key（对象自身）
--      SCOPE            → 被停对象执行后自己没有数据，只能看它归属的范围：
--                         已有 AD_GROUP/CAMPAIGN 范围的沿用（否词(广告组)/否品取广告组、
--                         否词(广告活动)/暂停活动取活动），其余（暂停投放词、降溢价到 0）
--                         升到归属活动，键 tenant|profile|CAMPAIGN|campaign_id
--      EXTERNAL         → 保持原键，但 verdict 走 NOT_EVALUABLE
--    campaign_id 为空时 SCOPE 无法升级，verdict 会因取不到数据判 INCONCLUSIVE。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_act2;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_act2 as
    select a.action_id, a.tenant_id, a.profile_id, a.campaign_id, a.entity_type, a.entity_id
          ,a.action_type, a.action_direction, a.action_source, a.ad_str, a.ad
          ,a.neg_scope_type, a.neg_scope_id, a.neg_term, a.neg_term_key
          ,i.intent_code, i.metric_source
          ,ic.intent_name, ic.primary_metric, ic.metric_direction, ic.metric_scope
          ,ic.verdict_mode, ic.achieve_th, ic.harm_th
          ,ic.guardrail_metric, ic.guardrail_direction, ic.guardrail_th
          ,ic.absolute_th, ic.min_impr
          ,coalesce(i.eval_days_override, ic.eval_days)                  as eval_days
          ,ic.pre_days
          ,ic.post_days
          ,case when coalesce(i.eval_days_override, ic.eval_days) is not null
                then coalesce(i.eval_days_override, ic.eval_days) - ic.post_days
           end                                                           as attr_days
          ,case when ic.metric_scope = 'SCOPE'
                     and coalesce(a.perf_level,'') not in ('AD_GROUP','CAMPAIGN')
                     and a.campaign_id is not null
                then 'CAMPAIGN' else a.perf_level end                     as perf_level
          ,case when ic.metric_scope = 'SCOPE'
                     and coalesce(a.perf_level,'') not in ('AD_GROUP','CAMPAIGN')
                     and a.campaign_id is not null
                then concat_ws('|', a.tenant_id, a.profile_id, 'CAMPAIGN', a.campaign_id)
                else a.perf_key end                                      as perf_key
    from temp_ad_ai_sig_ops_cal_outcome_df_act a
    join temp_ad_ai_sig_ops_cal_outcome_df_intent i
      on  i.action_id = a.action_id
    left join fenghuo_db.ad_ai_sig_ops_cal_intent_conf ic
      on  ic.intent_code = i.intent_code
;

-- ---------------------------------------------------------------------------
-- 3. perf_obj：对象级日表现
--    五段 union all：
--      TARGET       adv_eva_amzn_target_df，键 tenant|profile|TARGET|target_id
--      CAMPAIGN     adv_eva_amzn_sku_df，键 tenant|profile|CAMPAIGN|campaign_id
--      AD_GROUP     adv_eva_amzn_sku_df 按广告组汇总，只抽取否词涉及的广告组
--      SEARCH_TERM(AD_GROUP / CAMPAIGN)  adv_eva_amzn_term_df，只抽取被否的词
--    取数范围近 180 天；term 段近 80 天（动作最早 45 天前 + 前窗 28 天 = 73 天，留余量）。
--    cost / sales 统一转 double：源表是 decimal，下游比率是 decimal(38,18)，
--    结果表是 double，insert 不做隐式转换（ODPS-0130071）。
--    每个 (租户, 站点, 对象, 日) 只出一行，第 4/5 步区间 join 不会因重复行放大指标。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_perf_obj;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_perf_obj as
    select tenant_id, profile_id
          ,concat_ws('|', tenant_id, profile_id, 'TARGET', target_id) as obj_key
          ,'TARGET' as perf_level
          ,to_date(to_char(report_date,'yyyy-mm-dd'), 'yyyy-mm-dd') as d
          ,sum(impressions) as impr
          ,sum(clicks)      as clk
          ,cast(sum(cost) as double)     as cost
          ,sum(order_cnt)   as ord
          ,cast(sum(sale_amt) as double) as sales
    from fenghuo_db.adv_eva_amzn_target_df
    where ds = '${bizdate}'
      and report_date >= dateadd(to_date('${bizdate}','yyyymmdd'), -180, 'dd')
      and target_id is not null and target_id <> ''
    group by tenant_id, profile_id, target_id, to_date(to_char(report_date,'yyyy-mm-dd'), 'yyyy-mm-dd')
    union all
    select tenant_id, profile_id
          ,concat_ws('|', tenant_id, profile_id, 'CAMPAIGN', campaign_id) as obj_key
          ,'CAMPAIGN' as perf_level
          ,to_date(to_char(report_date,'yyyy-mm-dd'), 'yyyy-mm-dd') as d
          ,sum(impressions) as impr
          ,sum(clicks)      as clk
          ,cast(sum(cost) as double)     as cost
          ,sum(order_cnt)   as ord
          ,cast(sum(sale_amt) as double) as sales
    from fenghuo_db.adv_eva_amzn_sku_df
    where ds = '${bizdate}'
      and report_date >= dateadd(to_date('${bizdate}','yyyymmdd'), -180, 'dd')
      and campaign_id is not null and campaign_id <> ''
    group by tenant_id, profile_id, campaign_id, to_date(to_char(report_date,'yyyy-mm-dd'), 'yyyy-mm-dd')
    union all
    select s.tenant_id, s.profile_id
          ,concat_ws('|', s.tenant_id, s.profile_id, 'AD_GROUP', s.ad_group_id) as obj_key
          ,'AD_GROUP' as perf_level
          ,to_date(to_char(s.report_date,'yyyy-mm-dd'), 'yyyy-mm-dd') as d
          ,sum(s.impressions) as impr
          ,sum(s.clicks)      as clk
          ,cast(sum(s.cost) as double)     as cost
          ,sum(s.order_cnt)   as ord
          ,cast(sum(s.sale_amt) as double) as sales
    from fenghuo_db.adv_eva_amzn_sku_df s
    join (select distinct tenant_id, profile_id, neg_scope_id
          from temp_ad_ai_sig_ops_cal_outcome_df_act
          where neg_scope_type = 'AD_GROUP' and neg_scope_id is not null) k
      on  s.tenant_id = k.tenant_id and s.profile_id = k.profile_id and s.ad_group_id = k.neg_scope_id
    where s.ds = '${bizdate}'
      and s.report_date >= dateadd(to_date('${bizdate}','yyyymmdd'), -180, 'dd')
    group by s.tenant_id, s.profile_id, s.ad_group_id, to_date(to_char(s.report_date,'yyyy-mm-dd'), 'yyyy-mm-dd')
    union all
    select s.tenant_id, s.profile_id
          ,concat_ws('|', s.tenant_id, s.profile_id, 'SEARCH_TERM', 'AD_GROUP', s.ad_group_id, lower(trim(s.search_term))) as obj_key
          ,'SEARCH_TERM' as perf_level
          ,to_date(to_char(s.report_date,'yyyy-mm-dd'), 'yyyy-mm-dd') as d
          ,sum(s.impressions) as impr
          ,sum(s.clicks)      as clk
          ,cast(sum(s.cost) as double)     as cost
          ,sum(s.order_cnt)   as ord
          ,cast(sum(s.sale_amt) as double) as sales
    from fenghuo_db.adv_eva_amzn_term_df s
    inner join (select distinct tenant_id, profile_id, neg_scope_id, neg_term
                from temp_ad_ai_sig_ops_cal_outcome_df_act
                where neg_scope_type = 'AD_GROUP' and neg_scope_id is not null and neg_term is not null) k
      on  s.tenant_id = k.tenant_id and s.profile_id = k.profile_id
     and  s.ad_group_id = k.neg_scope_id and lower(trim(s.search_term)) = k.neg_term
    where s.ds = '${bizdate}'
      and s.report_date >= dateadd(to_date('${bizdate}','yyyymmdd'), -80, 'dd')
    group by s.tenant_id, s.profile_id, s.ad_group_id, lower(trim(s.search_term)), to_date(to_char(s.report_date,'yyyy-mm-dd'), 'yyyy-mm-dd')
    union all
    select s.tenant_id, s.profile_id
          ,concat_ws('|', s.tenant_id, s.profile_id, 'SEARCH_TERM', 'CAMPAIGN', s.campaign_id, lower(trim(s.search_term))) as obj_key
          ,'SEARCH_TERM' as perf_level
          ,to_date(to_char(s.report_date,'yyyy-mm-dd'), 'yyyy-mm-dd') as d
          ,sum(s.impressions) as impr
          ,sum(s.clicks)      as clk
          ,cast(sum(s.cost) as double)     as cost
          ,sum(s.order_cnt)   as ord
          ,cast(sum(s.sale_amt) as double) as sales
    from fenghuo_db.adv_eva_amzn_term_df s
    inner join (select distinct tenant_id, profile_id, neg_scope_id, neg_term
                from temp_ad_ai_sig_ops_cal_outcome_df_act
                where neg_scope_type = 'CAMPAIGN' and neg_scope_id is not null and neg_term is not null) k
      on  s.tenant_id = k.tenant_id and s.profile_id = k.profile_id
     and  s.campaign_id = k.neg_scope_id and lower(trim(s.search_term)) = k.neg_term
    where s.ds = '${bizdate}'
      and s.report_date >= dateadd(to_date('${bizdate}','yyyymmdd'), -80, 'dd')
    group by s.tenant_id, s.profile_id, s.campaign_id, lower(trim(s.search_term)), to_date(to_char(s.report_date,'yyyy-mm-dd'), 'yyyy-mm-dd')
;

-- ---------------------------------------------------------------------------
-- 4. pre：动作前窗口汇总 [ad - pre_days, ad - 1]
--    不含动作当天：动作当天往往半程生效，计入任一侧都会污染。
--    pre_days=0 的意图（结构扩张）区间为空，不出行，pre_value 为 NULL——
--    这类意图 verdict_mode=ABSOLUTE，不看前后对比。
--    对象在窗口内没有表现时不出行（不是 0），第 8 步据此判 INCONCLUSIVE。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_pre;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_pre as
    select a.action_id
          ,sum(p.impr)  as pre_impr
          ,sum(p.clk)   as pre_clicks
          ,sum(p.cost)  as pre_cost
          ,sum(p.ord)   as pre_orders
          ,sum(p.sales) as pre_sales
    from temp_ad_ai_sig_ops_cal_outcome_df_act2 a
    join temp_ad_ai_sig_ops_cal_outcome_df_perf_obj p
      on  p.tenant_id  = a.tenant_id
     and p.profile_id = a.profile_id
     and p.obj_key    = a.perf_key
     and p.d >= dateadd(a.ad, -a.pre_days, 'dd')
     and p.d <= dateadd(a.ad, -1, 'dd')
    group by a.action_id
;

-- ---------------------------------------------------------------------------
-- 5. post：动作后窗口汇总 [ad + 1, ad + post_days]
--    窗口没走完时 post 只汇总到有数据那天，第 7c/8 步用 data_cut 判"观察期走完"，
--    未走完一律 INCONCLUSIVE（不再像上一版那样照常判）。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_post;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_post as
    select a.action_id
          ,sum(p.impr)  as post_impr
          ,sum(p.clk)   as post_clicks
          ,sum(p.cost)  as post_cost
          ,sum(p.ord)   as post_orders
          ,sum(p.sales) as post_sales
    from temp_ad_ai_sig_ops_cal_outcome_df_act2 a
    join temp_ad_ai_sig_ops_cal_outcome_df_perf_obj p
      on  p.tenant_id  = a.tenant_id
     and p.profile_id = a.profile_id
     and p.obj_key    = a.perf_key
     and p.d >= dateadd(a.ad, 1, 'dd')
     and p.d <= dateadd(a.ad, a.post_days, 'dd')
    group by a.action_id
;

-- ---------------------------------------------------------------------------
-- 6. base_daily：全店日汇总（对照基线）
--    只取 perf_level='CAMPAIGN'：TARGET 行是活动内投放词的表现，与 CAMPAIGN 行是同一批
--    花费的不同切分，两层相加会重复计数；只取 CAMPAIGN 层即"全店一次"。
--    口径是"同租户全店"，不区分站点，与设计文档 v1 口径一致。
--    本版新增 impr / clk / sales，使基线与主指标口径覆盖到点击、曝光类意图。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_base_daily;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_base_daily as
    select tenant_id, d
          ,sum(impr)  as impr
          ,sum(clk)   as clk
          ,sum(cost)  as cost
          ,sum(ord)   as ord
          ,sum(sales) as sales
    from temp_ad_ai_sig_ops_cal_outcome_df_perf_obj
    where perf_level = 'CAMPAIGN'
    group by tenant_id, d
;

-- ---------------------------------------------------------------------------
-- 7. base：全店同期基线的前后汇总
--    窗口与对象侧严格对齐：[ad - pre_days, ad - 1] 与 [ad + 1, ad + post_days]。
--    （上一版基线 post 从 ad 起算、包含动作当天，与对象侧差 1 天，本版已修。）
--    性能（防数据倾斜）：基线只取决于 (租户, 动作日, pre_days, post_days)，与具体动作无关。
--    原写法按 action_id 分组、join 条件只有 tenant_id 一个等值键，大租户（占全部动作约 9 成）的
--    数百万条动作全部落到同一个 reducer，每条都和该租户全部日行逐行比范围条件，极慢。
--    现改为先对 (租户, 动作日, pre_days, post_days) 去重，只对去重后的组合（至多几万行）算基线，
--    最终结果表再按同一组合回挂；pre_days/post_days 为空的意图（INV_PROTECT）在原写法里
--    日期运算为空、不命中任何基线行，新写法等值条件遇空同样不命中，结果一致（基线列为 NULL）。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_base_key;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_base_key as
    select distinct tenant_id, ad, pre_days, post_days
    from temp_ad_ai_sig_ops_cal_outcome_df_act2
    where pre_days is not null and post_days is not null
;

drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_base;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_base as
    select k.tenant_id, k.ad, k.pre_days, k.post_days
          ,sum(case when b.d <= dateadd(k.ad, -1, 'dd') then b.impr  else 0 end) as pre_impr
          ,sum(case when b.d <= dateadd(k.ad, -1, 'dd') then b.clk   else 0 end) as pre_clicks
          ,sum(case when b.d <= dateadd(k.ad, -1, 'dd') then b.cost  else 0 end) as pre_cost
          ,sum(case when b.d <= dateadd(k.ad, -1, 'dd') then b.ord   else 0 end) as pre_ord
          ,sum(case when b.d <= dateadd(k.ad, -1, 'dd') then b.sales else 0 end) as pre_sales
          ,sum(case when b.d >= dateadd(k.ad,  1, 'dd') then b.impr  else 0 end) as post_impr
          ,sum(case when b.d >= dateadd(k.ad,  1, 'dd') then b.clk   else 0 end) as post_clicks
          ,sum(case when b.d >= dateadd(k.ad,  1, 'dd') then b.cost  else 0 end) as post_cost
          ,sum(case when b.d >= dateadd(k.ad,  1, 'dd') then b.ord   else 0 end) as post_ord
          ,sum(case when b.d >= dateadd(k.ad,  1, 'dd') then b.sales else 0 end) as post_sales
    from temp_ad_ai_sig_ops_cal_outcome_df_base_key k
    join temp_ad_ai_sig_ops_cal_outcome_df_base_daily b
      on  b.tenant_id = k.tenant_id
     and b.d >= dateadd(k.ad, -k.pre_days, 'dd')
     and b.d <= dateadd(k.ad, k.post_days, 'dd')
    group by k.tenant_id, k.ad, k.pre_days, k.post_days
;

-- ---------------------------------------------------------------------------
-- 7b. neg_share：否词动作的"被否词占范围的比例"（仅 ADD_NEGATIVE）
--    诊断用：范围的涨跌只有被否词占比足够大时才能算在否词头上。
--    本版 verdict 不再用它判定（止损统一看范围 ACOS），但保留列供人工核对。
--    口径：同一范围、同一动作日，被否的所有不同词在 [ad - pre_days, ad - 1] 的合计。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_neg_share;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_neg_share as
    select a.tenant_id, a.profile_id, a.neg_scope_type, a.neg_scope_id, a.ad_str
          ,sum(p.clk)  as neg_clk
          ,sum(p.cost) as neg_cost
          ,sum(p.ord)  as neg_ord
    from (select distinct tenant_id, profile_id, neg_scope_type, neg_scope_id
                ,ad, ad_str, neg_term_key, pre_days
          from temp_ad_ai_sig_ops_cal_outcome_df_act2
          where neg_term_key is not null) a
    join temp_ad_ai_sig_ops_cal_outcome_df_perf_obj p
      on  p.obj_key = a.neg_term_key
     and p.d >= dateadd(a.ad, -a.pre_days, 'dd')
     and p.d <= dateadd(a.ad, -1, 'dd')
    group by a.tenant_id, a.profile_id, a.neg_scope_type, a.neg_scope_id, a.ad_str
;

-- ---------------------------------------------------------------------------
-- 7c. data_cut：各租户活动日表现的最新日期
--    窗口走完 = 动作日 + eval_days <= 该租户 CAMPAIGN 层最新有表现的日期。
--    未走完判 INCONCLUSIVE：动作后窗口只累计到有数据那天，订单天然偏少，
--    否则会把"窗口短"误判成"订单下降"。
--    本版对所有意图生效（上一版只对 ADD_NEGATIVE）。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_data_cut;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_data_cut as
    select tenant_id, max(d) as max_d
    from temp_ad_ai_sig_ops_cal_outcome_df_perf_obj
    where perf_level = 'CAMPAIGN'
    group by tenant_id
;

-- ---------------------------------------------------------------------------
-- 8. 结果写入：主指标前后值、lift、verdict
--    用 left join 保留没有对象的行，判 INCONCLUSIVE——
--    "动作后完全没数据"恰恰是最需要看的情况，不能静默丢掉。
--    内层 s 先算派生值，外层用别名判 verdict（ODPS 不允许同一 SELECT 引用别名）。
--
--    派生口径：
--      pre_value/post_value  按 primary_metric 取数：
--                              impr/pre_impr  clicks/pre_clicks  cost/pre_cost
--                              orders/pre_orders
--                              acos = cost/sales   cpc = cost/clicks
--      delta_pct             (post-pre)/pre；pre=0 且方向 UP 时按 1.0（100% 改善）处理，
--                             方向 DOWN 且 pre=0 时无意义，留空
--      base_delta_pct        同租户同期全店同类指标变化率；cpc 不做全店基线
--      lift_pct              delta_pct - base_delta_pct
--      signed_lift_pct       UP 取 lift，DOWN 取 -lift，正=改善
--      guardrail_signed_pct  门槛指标按 guardrail_direction 归一，正=门槛没被击穿
--      guardrail_hit         guardrail_signed_pct <= -guardrail_th 时为 1
--
--    verdict 判定顺序（自上而下，命中即停）：
--      ① verdict_mode='EXTERNAL'                       → NOT_EVALUABLE
--      ② 动作后无任何表现                                → INCONCLUSIVE
--      ③ pre_days>0 但动作前无表现                       → INCONCLUSIVE
--      ④ 观察期没走完（data_cut）                        → INCONCLUSIVE
--      ⑤ 前后曝光均低于 min_impr（引流类 min_impr=0，不受此限）→ INCONCLUSIVE
--      ⑥ verdict_mode='ABSOLUTE'：post_value >= absolute_th → ACHIEVED，否则 NOT_ACHIEVED
--      ⑦ signed_lift_pct 为空                            → INCONCLUSIVE
--      ⑧ signed_lift_pct <= -harm_th                     → HARMED
--      ⑨ signed_lift_pct >= achieve_th 且门槛未被击穿     → ACHIEVED
--      ⑩ 其余                                            → NOT_ACHIEVED
--    ⑧ 在 ⑨ 之前是刻意的：主指标达成但恶化幅度也超过阈值时，按伤害处理。
-- ---------------------------------------------------------------------------
insert overwrite table ad_ai_sig_ops_cal_outcome_df partition (ds = '${bizdate}')
select s.action_id, s.tenant_id, s.profile_id, s.campaign_id, s.entity_type, s.entity_id
      ,s.action_type, s.action_direction, s.action_source, s.ad_str
      ,s.intent_code, s.intent_name, s.primary_metric, s.metric_direction, s.metric_scope
      ,s.verdict_mode, s.metric_source, s.perf_level
      ,s.pre_days, s.post_days, s.attr_days, s.eval_days
      ,to_char(dateadd(s.ad, s.eval_days, 'dd'), 'yyyy-mm-dd')       as eval_due_date
      ,s.pre_impr, s.pre_clicks, s.pre_cost, s.pre_orders, s.pre_sales
      ,s.pre_acos
      ,s.post_impr, s.post_clicks, s.post_cost, s.post_orders, s.post_sales
      ,s.post_acos
      ,s.pre_value, s.post_value, s.delta_pct, s.base_delta_pct
      ,s.lift_pct, s.signed_lift_pct
      ,s.guardrail_metric, s.guardrail_delta_pct, s.guardrail_signed_pct, s.guardrail_hit
      ,case
           when s.verdict_mode = 'EXTERNAL'                        then 'NOT_EVALUABLE'
           when s.post_impr is null and s.post_cost is null         then 'INCONCLUSIVE'
           when s.pre_days > 0 and s.pre_impr is null and s.pre_cost is null then 'INCONCLUSIVE'
           when s.max_d is null
                or dateadd(s.ad, s.eval_days, 'dd') > s.max_d      then 'INCONCLUSIVE'
           when nvl(s.min_impr,0) > 0
                and nvl(s.pre_impr,0) < s.min_impr
                and nvl(s.post_impr,0) < s.min_impr                 then 'INCONCLUSIVE'
           when s.verdict_mode = 'ABSOLUTE'
                then case when s.absolute_th is not null
                               and nvl(s.post_value, 0) >= s.absolute_th
                          then 'ACHIEVED' else 'NOT_ACHIEVED' end
           when s.signed_lift_pct is null                           then 'INCONCLUSIVE'
           when s.signed_lift_pct <= -s.harm_th                      then 'HARMED'
           when s.signed_lift_pct >= s.achieve_th
                and nvl(s.guardrail_hit, 0) = 0                     then 'ACHIEVED'
           else 'NOT_ACHIEVED'
       end                                                          as verdict
      ,'${bizdate}'                                                 as evaluated_at
      ,case when s.pre_sales > 0 and s.post_sales > 0 and s.post_cost > 0
            then (s.post_cost / s.post_sales) / (s.pre_cost / s.pre_sales) - 1 end as delta_acos_pct
      ,case when s.pre_orders > 0
            then (s.post_orders - s.pre_orders) * 1.0 / s.pre_orders
               - nvl(case when s.base_pre_ord > 0
                          then (s.base_post_ord - s.base_pre_ord) * 1.0 / s.base_pre_ord end, 0) end as lift_orders_pct
      ,case when s.pre_clicks > 0 then nvl(s.neg_clk,0) * 1.0 / s.pre_clicks end   as neg_click_share
      ,s.neg_cost
      ,s.neg_ord                                                    as neg_orders
from (
  -- 中间层：把 delta / base_delta 合成 lift、按方向归一、算门槛是否被击穿
  select s0.action_id, s0.tenant_id, s0.profile_id, s0.campaign_id, s0.entity_type, s0.entity_id
        ,s0.action_type, s0.action_direction, s0.action_source, s0.ad_str, s0.ad
        ,s0.intent_code, s0.intent_name, s0.primary_metric, s0.metric_direction, s0.metric_scope
        ,s0.verdict_mode, s0.metric_source, s0.perf_level
        ,s0.pre_days, s0.post_days, s0.attr_days, s0.eval_days
        ,s0.absolute_th, s0.achieve_th, s0.harm_th, s0.min_impr
        ,s0.guardrail_metric, s0.guardrail_direction, s0.guardrail_th
        ,s0.max_d
        ,s0.pre_impr, s0.pre_clicks, s0.pre_cost, s0.pre_orders, s0.pre_sales
        ,s0.post_impr, s0.post_clicks, s0.post_cost, s0.post_orders, s0.post_sales
        ,s0.pre_acos, s0.post_acos
        ,s0.pre_value, s0.post_value
        ,s0.base_pre_ord, s0.base_post_ord
        ,s0.delta_pct, s0.base_delta_pct, s0.guardrail_delta_pct
        ,s0.neg_clk, s0.neg_cost, s0.neg_ord
        ,s0.delta_pct - nvl(s0.base_delta_pct, 0)                     as lift_pct
        ,case when s0.metric_direction = 'UP'
              then s0.delta_pct - nvl(s0.base_delta_pct, 0)
              else -(s0.delta_pct - nvl(s0.base_delta_pct, 0))
         end                                                          as signed_lift_pct
        ,case when s0.guardrail_direction = 'UP' then s0.guardrail_delta_pct
              else -s0.guardrail_delta_pct
         end                                                          as guardrail_signed_pct
        ,case when s0.guardrail_metric is not null
                   and s0.guardrail_th is not null
                   and (case when s0.guardrail_direction = 'UP' then s0.guardrail_delta_pct
                             else -s0.guardrail_delta_pct end) <= -s0.guardrail_th
              then 1 else 0
         end                                                          as guardrail_hit
  from (
    select a.action_id, a.tenant_id, a.profile_id, a.campaign_id, a.entity_type, a.entity_id
          ,a.action_type, a.action_direction, a.action_source, a.ad_str, a.ad
          ,a.intent_code, a.intent_name, a.primary_metric, a.metric_direction, a.metric_scope
          ,a.verdict_mode, a.metric_source, a.perf_level
          ,a.pre_days, a.post_days, a.attr_days, a.eval_days
          ,a.absolute_th, a.achieve_th, a.harm_th, a.min_impr
          ,a.guardrail_metric, a.guardrail_direction, a.guardrail_th
          ,dc.max_d
          ,pr.pre_impr, pr.pre_clicks, pr.pre_cost, pr.pre_orders, pr.pre_sales
          ,po.post_impr, po.post_clicks, po.post_cost, po.post_orders, po.post_sales
          ,case when pr.pre_sales > 0 then cast(pr.pre_cost / pr.pre_sales as double) end  as pre_acos
          ,case when po.post_sales > 0 then cast(po.post_cost / po.post_sales as double) end as post_acos
          -- 主指标前后值
          ,case a.primary_metric
                when 'impr'   then cast(pr.pre_impr as double)
                when 'clicks' then cast(pr.pre_clicks as double)
                when 'cost'   then pr.pre_cost
                when 'orders' then cast(pr.pre_orders as double)
                when 'acos'   then case when pr.pre_sales > 0 then pr.pre_cost / pr.pre_sales end
                when 'cpc'    then case when pr.pre_clicks > 0 then pr.pre_cost / pr.pre_clicks end
            end                                                        as pre_value
          ,case a.primary_metric
                when 'impr'   then cast(po.post_impr as double)
                when 'clicks' then cast(po.post_clicks as double)
                when 'cost'   then po.post_cost
                when 'orders' then cast(po.post_orders as double)
                when 'acos'   then case when po.post_sales > 0 then po.post_cost / po.post_sales end
                when 'cpc'    then case when po.post_clicks > 0 then po.post_cost / po.post_clicks end
            end                                                        as post_value
          ,b.pre_ord                                                   as base_pre_ord
          ,b.post_ord                                                  as base_post_ord
          -- 主指标变化率
          ,case
                when pr.action_id is null then null
                when (case a.primary_metric
                           when 'impr'   then cast(pr.pre_impr as double)
                           when 'clicks' then cast(pr.pre_clicks as double)
                           when 'cost'   then pr.pre_cost
                           when 'orders' then cast(pr.pre_orders as double)
                           when 'acos'   then case when pr.pre_sales > 0 then pr.pre_cost / pr.pre_sales end
                           when 'cpc'    then case when pr.pre_clicks > 0 then pr.pre_cost / pr.pre_clicks end
                       end) > 0
                     then ( (case a.primary_metric
                                  when 'impr'   then cast(po.post_impr as double)
                                  when 'clicks' then cast(po.post_clicks as double)
                                  when 'cost'   then po.post_cost
                                  when 'orders' then cast(po.post_orders as double)
                                  when 'acos'   then case when po.post_sales > 0 then po.post_cost / po.post_sales end
                                  when 'cpc'    then case when po.post_clicks > 0 then po.post_cost / po.post_clicks end
                              end)
                           - (case a.primary_metric
                                  when 'impr'   then cast(pr.pre_impr as double)
                                  when 'clicks' then cast(pr.pre_clicks as double)
                                  when 'cost'   then pr.pre_cost
                                  when 'orders' then cast(pr.pre_orders as double)
                                  when 'acos'   then case when pr.pre_sales > 0 then pr.pre_cost / pr.pre_sales end
                                  when 'cpc'    then case when pr.pre_clicks > 0 then pr.pre_cost / pr.pre_clicks end
                              end) )
                         / (case a.primary_metric
                                when 'impr'   then cast(pr.pre_impr as double)
                                when 'clicks' then cast(pr.pre_clicks as double)
                                when 'cost'   then pr.pre_cost
                                when 'orders' then cast(pr.pre_orders as double)
                                when 'acos'   then case when pr.pre_sales > 0 then pr.pre_cost / pr.pre_sales end
                                when 'cpc'    then case when pr.pre_clicks > 0 then pr.pre_cost / pr.pre_clicks end
                            end)
                when a.metric_direction = 'UP'
                     and (case a.primary_metric
                              when 'impr'   then cast(po.post_impr as double)
                              when 'clicks' then cast(po.post_clicks as double)
                              when 'cost'   then po.post_cost
                              when 'orders' then cast(po.post_orders as double)
                          end) > 0
                     then cast(1.0 as double)
                else null
            end                                                        as delta_pct
          -- 全店同类指标变化率
          ,case a.primary_metric
                when 'impr'   then case when b.pre_impr > 0 then (b.post_impr - b.pre_impr) * 1.0 / b.pre_impr end
                when 'clicks' then case when b.pre_clicks > 0 then (b.post_clicks - b.pre_clicks) * 1.0 / b.pre_clicks end
                when 'cost'   then case when b.pre_cost > 0 then (b.post_cost - b.pre_cost) / b.pre_cost end
                when 'orders' then case when b.pre_ord > 0 then (b.post_ord - b.pre_ord) * 1.0 / b.pre_ord end
                when 'acos'   then case when b.pre_sales > 0 and b.post_sales > 0 and b.pre_cost > 0
                                        then (b.post_cost / b.post_sales) / (b.pre_cost / b.pre_sales) - 1 end
            end                                                        as base_delta_pct
          -- 门槛指标变化率（目前只有 acos / orders 两种）
          ,case a.guardrail_metric
                when 'acos'   then case when pr.pre_sales > 0 and po.post_sales > 0 and po.post_cost > 0
                                        then (po.post_cost / po.post_sales) / (pr.pre_cost / pr.pre_sales) - 1 end
                when 'orders' then case when pr.pre_orders > 0
                                        then (po.post_orders - pr.pre_orders) * 1.0 / pr.pre_orders end
            end                                                        as guardrail_delta_pct
          ,ns.neg_clk, ns.neg_cost, ns.neg_ord
    from temp_ad_ai_sig_ops_cal_outcome_df_act2 a
    left join temp_ad_ai_sig_ops_cal_outcome_df_pre  pr on pr.action_id = a.action_id
    left join temp_ad_ai_sig_ops_cal_outcome_df_post po on po.action_id = a.action_id
    left join temp_ad_ai_sig_ops_cal_outcome_df_base b
           on  b.tenant_id = a.tenant_id and b.ad = a.ad
           and b.pre_days  = a.pre_days  and b.post_days = a.post_days
    left join temp_ad_ai_sig_ops_cal_outcome_df_data_cut dc on dc.tenant_id = a.tenant_id
    left join temp_ad_ai_sig_ops_cal_outcome_df_neg_share ns
           on  ns.tenant_id = a.tenant_id and ns.profile_id = a.profile_id
           and ns.neg_scope_type = a.neg_scope_type and ns.neg_scope_id = a.neg_scope_id
           and ns.ad_str = a.ad_str
  ) s0
) s
;
