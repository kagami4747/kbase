-- ============================================================================
-- 表名  : ad_ai_sig_ops_cal_outcome_df
-- 中文名: 动作效果评估（运营日历 · 效果配对层）
-- 粒度  : 动作 × 评估窗口（7/14/28 天）
-- 分区  : ds = 快照日期
-- 上游  : ad_ai_sig_ops_cal_action_ds（近 45 天分区）
--         fenghuo_db.adv_eva_amzn_target_df（投放对象效果，快照）
--         fenghuo_db.adv_eva_amzn_sku_df（活动效果 + 全店同期基准，快照）
-- 下游  : ad_ai_sig_ops_cal_memory_df / 信号层 S7 校准 / 知识库策略优化
-- 临时表: temp_ad_ai_sig_ops_cal_outcome_df_xxx，每次先 drop 再 create（按天调度，前一天的临时表被当天任务自动清理）；
--         同名临时表不分区，并行回填多个 bizdate 会互相覆盖，回填请串行
-- 说明  : 1) 对象效果配对：obj_type=TARGET（调价、暂停/开启投放词(品)）走 target 表，
--            CAMPAIGN/AD_GROUP/否定类 走活动汇总；对象侧无数据时该动作无 pre/post 行；
--         2) 对照基准为“同租户同期全店变化”（base_*），不是 1:1 同状态匹配；
--            lift = 对象变化 - 全店同期变化，用于初步剔除大盘波动，正式 DiD 放在 v2；
--         3) 判定阈值是 v1 设计值，未经回测，需按租户用 S7 校准后再收紧；
--         4) 只评估 is_revoke = 0 且 action_type <> 'OTHER' 的动作；
--
-- 已知问题（2026-12-03 记录，暂不修改）:
--   设计文档 3.2 节称“效果评估剔除大促周及前后各 1 周”，但本任务**没有引用
--   ad_ai_sig_ops_cal_event_df**，verdict 在大促周是照常算的。文档与代码不一致。
--   不现在改的原因：会改变 verdict 取值，进而影响 memory_df 的失败次数/出单率
--   统计与 S7 阈值校准，属语义变更，需先有回测或业务确认。
--   建议改法：新增 promo_overlap_days / promo_confounded 两列做“慎用”标记，
--   先不动 verdict 本身；memory_df 统计时排除 promo_confounded=1 的动作。
--   详见《运营日历_事件日历优化方案.md》第 10.1 节。
-- ============================================================================

create table if not exists ad_ai_sig_ops_cal_outcome_df
(
 action_id          string comment '动作ID，关联 ad_ai_sig_ops_cal_action_ds'
,tenant_id          string comment '租户ID'
,profile_id         string comment '广告配置ID'
,campaign_id        string comment '广告活动ID'
,entity_type        string comment '动作对象类型'
,entity_id          string comment '动作对象ID'
,action_type        string comment '归一动作类型'
,action_direction   string comment '动作方向'
,action_source      string comment '执行来源'
,action_date_site   string comment '动作日期（站点当地）'
,win_days           int    comment '评估窗口天数 7/14/28'
,perf_level         string comment '效果取数层级 TARGET/CAMPAIGN'
,pre_impr           bigint comment '动作前曝光'
,pre_clicks         bigint comment '动作前点击'
,pre_cost           double comment '动作前花费'
,pre_orders         bigint comment '动作前订单'
,pre_sales          double comment '动作前广告销售额'
,pre_acos           double comment '动作前 ACOS'
,post_impr          bigint comment '动作后曝光'
,post_clicks        bigint comment '动作后点击'
,post_cost          double comment '动作后花费'
,post_orders        bigint comment '动作后订单'
,post_sales         double comment '动作后广告销售额'
,post_acos          double comment '动作后 ACOS'
,delta_cost_pct     double comment '花费变化率'
,delta_clicks_pct   double comment '点击变化率'
,delta_orders_pct   double comment '订单变化率'
,delta_acos_pct     double comment 'ACOS 相对变化率'
,base_cost_pct      double comment '同租户同期全店花费变化率'
,base_orders_pct    double comment '同租户同期全店订单变化率'
,lift_orders_pct    double comment '订单相对大盘增量（对象变化 - 全店变化）'
,lift_cost_pct      double comment '花费相对大盘增量'
,verdict            string comment '评估结论 EFFECTIVE/INEFFECTIVE/HARMED/INCONCLUSIVE'
,evaluated_at       string comment '评估日期'
)
comment '动作效果评估表（运营日历-效果配对）'
partitioned by (ds string comment '快照日期')
lifecycle 730
;

drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_win;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_win as
    select 7 as win_days union all select 14 union all select 28
;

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
          ,coalesce(nullif(a.action_date_site,''), a.action_date_bj) as ad_str
          ,to_date(coalesce(nullif(a.action_date_site,''), a.action_date_bj), 'yyyy-mm-dd') as ad
          ,a.obj_type as perf_level
          ,a.obj_key  as perf_key
    from ad_ai_sig_ops_cal_action_ds a
    where a.ds >= to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -45, 'dd'), 'yyyymmdd')
      and a.ds <= '${bizdate}'
      and a.is_revoke = 0
      and nvl(a.is_rhythm, 0) = 0
      and a.action_type <> 'OTHER'
      and coalesce(nullif(a.action_date_site,''), a.action_date_bj) is not null
;

drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_perf_obj;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_perf_obj as
    select tenant_id, profile_id
          ,concat_ws('|', tenant_id, profile_id, 'TARGET', target_id) as obj_key
          ,'TARGET' as perf_level
          ,to_date(to_char(report_date,'yyyy-mm-dd'), 'yyyy-mm-dd') as d
          ,sum(impressions) as impr
          ,sum(clicks)      as clk
          ,sum(cost)        as cost
          ,sum(order_cnt)   as ord
          ,sum(sale_amt)    as sales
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
          ,sum(cost)        as cost
          ,sum(order_cnt)   as ord
          ,sum(sale_amt)    as sales
    from fenghuo_db.adv_eva_amzn_sku_df
    where ds = '${bizdate}'
      and report_date >= dateadd(to_date('${bizdate}','yyyymmdd'), -180, 'dd')
      and campaign_id is not null and campaign_id <> ''
    group by tenant_id, profile_id, campaign_id, to_date(to_char(report_date,'yyyy-mm-dd'), 'yyyy-mm-dd')
;

drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_pre;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_pre as
    select a.action_id, w.win_days
          ,sum(p.impr)  as pre_impr
          ,sum(p.clk)   as pre_clicks
          ,sum(p.cost)  as pre_cost
          ,sum(p.ord)   as pre_orders
          ,sum(p.sales) as pre_sales
    from temp_ad_ai_sig_ops_cal_outcome_df_act a
    cross join temp_ad_ai_sig_ops_cal_outcome_df_win w
    join temp_ad_ai_sig_ops_cal_outcome_df_perf_obj p
      on  p.tenant_id  = a.tenant_id
     and p.profile_id = a.profile_id
     and p.obj_key    = a.perf_key
     and p.d >= dateadd(a.ad, -w.win_days, 'dd')
     and p.d <= dateadd(a.ad, -1, 'dd')
    group by a.action_id, w.win_days
;

drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_post;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_post as
    select a.action_id, w.win_days
          ,sum(p.impr)  as post_impr
          ,sum(p.clk)   as post_clicks
          ,sum(p.cost)  as post_cost
          ,sum(p.ord)   as post_orders
          ,sum(p.sales) as post_sales
    from temp_ad_ai_sig_ops_cal_outcome_df_act a
    cross join temp_ad_ai_sig_ops_cal_outcome_df_win w
    join temp_ad_ai_sig_ops_cal_outcome_df_perf_obj p
      on  p.tenant_id  = a.tenant_id
     and p.profile_id = a.profile_id
     and p.obj_key    = a.perf_key
     and p.d >= dateadd(a.ad, 1, 'dd')
     and p.d <= dateadd(a.ad, w.win_days, 'dd')
    group by a.action_id, w.win_days
;

drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_base_daily;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_base_daily as
    select tenant_id, d, sum(cost) as cost, sum(ord) as ord
    from temp_ad_ai_sig_ops_cal_outcome_df_perf_obj
    where perf_level = 'CAMPAIGN'
    group by tenant_id, d
;

drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_base;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_base as
    select a.action_id, w.win_days
          ,sum(case when b.d <  a.ad then b.cost else 0 end) as pre_cost
          ,sum(case when b.d >= a.ad then b.cost else 0 end) as post_cost
          ,sum(case when b.d <  a.ad then b.ord  else 0 end) as pre_ord
          ,sum(case when b.d >= a.ad then b.ord  else 0 end) as post_ord
    from temp_ad_ai_sig_ops_cal_outcome_df_act a
    cross join temp_ad_ai_sig_ops_cal_outcome_df_win w
    join temp_ad_ai_sig_ops_cal_outcome_df_base_daily b
      on  b.tenant_id = a.tenant_id
     and b.d >= dateadd(a.ad, -w.win_days, 'dd')
     and b.d <= dateadd(a.ad,  w.win_days, 'dd')
    group by a.action_id, w.win_days
;

insert overwrite table ad_ai_sig_ops_cal_outcome_df partition (ds = '${bizdate}')
select
    a.action_id
   ,a.tenant_id
   ,a.profile_id
   ,a.campaign_id
   ,a.entity_type
   ,a.entity_id
   ,a.action_type
   ,a.action_direction
   ,a.action_source
   ,a.ad_str                                                                   as action_date_site
   ,w.win_days
   ,a.perf_level
   ,pr.pre_impr, pr.pre_clicks, pr.pre_cost, pr.pre_orders, pr.pre_sales
   ,case when pr.pre_sales > 0 then pr.pre_cost / pr.pre_sales end             as pre_acos
   ,po.post_impr, po.post_clicks, po.post_cost, po.post_orders, po.post_sales
   ,case when po.post_sales > 0 then po.post_cost / po.post_sales end          as post_acos
   ,case when pr.pre_cost > 0 then (po.post_cost - pr.pre_cost) / pr.pre_cost end as delta_cost_pct
   ,case when pr.pre_clicks > 0 then (po.post_clicks - pr.pre_clicks) * 1.0 / pr.pre_clicks end as delta_clicks_pct
   ,case when pr.pre_orders > 0 then (po.post_orders - pr.pre_orders) * 1.0 / pr.pre_orders end as delta_orders_pct
   ,case when pr.pre_sales > 0 and pr.pre_cost > 0 and po.post_sales > 0
          then (po.post_cost / po.post_sales) / (pr.pre_cost / pr.pre_sales) - 1 end as delta_acos_pct
   ,case when b.pre_cost > 0 then (b.post_cost - b.pre_cost) / b.pre_cost end             as base_cost_pct
   ,case when b.pre_ord  > 0 then (b.post_ord  - b.pre_ord)  * 1.0 / b.pre_ord end        as base_orders_pct
   ,case when pr.pre_orders > 0
          then (po.post_orders - pr.pre_orders) * 1.0 / pr.pre_orders
             - nvl(case when b.pre_ord > 0 then (b.post_ord - b.pre_ord) * 1.0 / b.pre_ord end, 0) end as lift_orders_pct
   ,case when pr.pre_cost > 0
          then (po.post_cost - pr.pre_cost) / pr.pre_cost
             - nvl(case when b.pre_cost > 0 then (b.post_cost - b.pre_cost) / b.pre_cost end, 0) end   as lift_cost_pct
   ,case
        when pr.action_id is null or po.action_id is null                                     then 'INCONCLUSIVE'
        when nvl(po.post_impr,0) < 100 and nvl(pr.pre_impr,0) < 100                          then 'INCONCLUSIVE'
        when a.action_type in ('BID_UP','BUDGET_UP','ADD_TARGET','SET_PLACEMENT_BID')
             and nvl(po.post_orders,0) > nvl(pr.pre_orders,0)
             and nvl(po.post_sales,0) > 0
             and (case when pr.pre_sales > 0 then (po.post_cost / po.post_sales) / (pr.pre_cost / pr.pre_sales) - 1 else 0 end) <= 0.10
                                                                                             then 'EFFECTIVE'
        when a.action_type = 'BID_DOWN'
             and pr.pre_sales > 0 and po.post_sales > 0
             and (po.post_cost / po.post_sales) < (pr.pre_cost / pr.pre_sales) * 0.95        then 'EFFECTIVE'
        when a.action_type = 'PAUSE'
             and nvl(po.post_cost,0) < nvl(pr.pre_cost,0) * 0.95
             and nvl(po.post_orders,0) >= nvl(pr.pre_orders,0) * 0.90                        then 'EFFECTIVE'
        when a.action_type = 'PAUSE'
             and nvl(po.post_orders,0) < nvl(pr.pre_orders,0) * 0.70                         then 'HARMED'
        when a.action_type = 'BID_DOWN'
             and nvl(po.post_orders,0) < nvl(pr.pre_orders,0) * 0.70                         then 'HARMED'
        else 'INEFFECTIVE'
      end                                                                        as verdict
   ,'${bizdate}'                                                                 as evaluated_at
from temp_ad_ai_sig_ops_cal_outcome_df_act a
cross join temp_ad_ai_sig_ops_cal_outcome_df_win w
left join temp_ad_ai_sig_ops_cal_outcome_df_pre  pr on pr.action_id = a.action_id and pr.win_days = w.win_days
left join temp_ad_ai_sig_ops_cal_outcome_df_post po on po.action_id = a.action_id and po.win_days = w.win_days
left join temp_ad_ai_sig_ops_cal_outcome_df_base b  on b.action_id  = a.action_id and b.win_days  = w.win_days
;
