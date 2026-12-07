-- ============================================================================
-- 表名  : ad_ai_sig_ops_cal_timeline_df
-- 中文名: 运营日历服务宽表（对象 × 天）
-- 粒度  : 对象 × 天（近 90 天内有花费或有动作的对象）
-- 分区  : ds = 快照日期
-- 上游  : fenghuo_db.ad_ai_sig_ops_cal_stage_df / fenghuo_db.ad_ai_sig_ops_cal_event_df
--         fenghuo_db.ad_ai_sig_ops_cal_action_ds / fenghuo_db.ad_ai_sig_ops_cal_memory_df
--         fenghuo_db.adv_eva_amzn_sku_df / adv_eva_amzn_target_df
--         open_dw.adm_amazon_adv_camp_status_df
-- 下游  : Agent 决策读侧（MCP 工具 get_object_timeline / get_object_state）
-- 临时表: temp_ad_ai_sig_ops_cal_timeline_df_xxx，每次先 drop 再 create（按天调度，前一天的临时表被当天任务自动清理）；
--         同名临时表不分区，并行回填多个 bizdate 会互相覆盖，回填请串行
-- 说明  : 1) 本表是“服务投影”，不是事实源：事实在动作表、效果表、阶段表，
--            这里只是把 Agent 每轮要看的字段拼成一行，可按需重建；
--         2) flow_* 来自 Agent 回写日志表 ad_ai_sig_ops_cal_agent_log_ds：
--            每个流程对象取截至当天的最近一条带 process_id 的记录，按天展开后关联；
--         3) 7 天指标用自关联区间汇总，避免对象无花费的空档被 window 当成 0；
--         4) 只保留近 90 天内“有花费或有动作”的对象，控制体积；
--         5) 阶段按租户配置的层级关联：活动先找到花费最大的子ASIN 与父ASIN，再分别去 stage_df 的
--            ASIN 行和 PARENT 行取，同一租户只会有其中一层有数据，取有数据的那层（stage_level 记录）；
--         6) 阶段取自 stage_df 近 90 天分区的逐日快照，stage_df 开始运行之前的日期没有阶段（需要回填
--            stage_df 历史分区才能补齐，且 stage_df 依赖的上游快照要仍在）。
--         7) spend_today/cost_7d/sales_7d 在 temp_perf 聚合处统一 cast(... as double)：
--            源表 cost/sale_amt 是 decimal(18,6)，sum 后是 decimal(38,6)，结果表这些列是 double，
--            insert 不会隐式转换（ODPS-0130071），acos_7d 由它们相除得到，跟着一起变成 double；
--            days_since_action 同理 cast(... as int)：datediff 返回 bigint，目标列是 int。
-- ============================================================================

create table if not exists ad_ai_sig_ops_cal_timeline_df
(
 stat_date          string comment '日期 yyyy-mm-dd'
,tenant_id          string comment '租户ID'
,profile_id         string comment '广告配置ID'
,ad_type            string comment '广告类型'
,obj_type           string comment '对象类型 CAMPAIGN/TARGET'
,obj_id             string comment '对象ID'
,obj_key            string comment '对象唯一键'
,campaign_id        string comment '活动ID'
,ad_group_id        string comment '广告组ID（活动层为空）'
,parent_asin        string comment '父ASIN（活动花费最大的父ASIN）'
,primary_asin       string comment '子ASIN（活动花费最大的子ASIN）'
,stage_level        string comment '阶段所属层级 PARENT/ASIN，取自租户配置；无阶段数据时为空'
,stage_entity_id    string comment '阶段对应的判断对象ID（父ASIN或子ASIN）'
,lifecycle          string comment '生命周期 NEW/MATURE/UNKNOWN'
,stage_computed     string comment '打法阶段，见 stage_df'
,ad_week_no         int    comment '开广第N周'
,scale_tier         string comment '规模档 HEAD/WAIST/TAIL'
,is_promo           int    comment '是否处于平台大促期内 1/0（取自 stage_df）'
,event_id           string comment '销售事件ID'
,event_phase        string comment '事件阶段 PRE/DURING/POST'
,is_enabled         int    comment '是否投放中 1/0（仅活动层有值）'
,action_cnt         int    comment '当天该对象动作数'
,action_types       string comment '当天动作类型列表'
,last_action_type   string comment '最近一次动作类型'
,last_action_date   string comment '最近一次动作日期'
,days_since_action  int    comment '距最近一次动作天数'
,spend_today        double comment '当天花费'
,impr_7d            bigint comment '近7天曝光'
,clicks_7d          bigint comment '近7天点击'
,cost_7d            double comment '近7天花费'
,orders_7d          bigint comment '近7天订单'
,sales_7d           double comment '近7天广告销售额'
,acos_7d            double comment '近7天ACOS'
,memory_top         string comment 'Top3 对象记忆摘要'
,flow_instance_id   string comment '当天所处处置流程实例ID（来自Agent回写日志，截至当天的最近一条）'
,flow_step_no       int    comment '当天所处流程步骤'
,observe_until      string comment '观察期截止日'
,flow_status        string comment '流程状态 RUNNING/FINISHED/HANDOVER；空=无流程记录。Agent 判断“是否在观察期”必须同时看 RUNNING 与 observe_until'
)
comment '运营日历服务宽表（对象×天）'
partitioned by (ds string comment '快照日期')
lifecycle 180
;

drop table if exists temp_ad_ai_sig_ops_cal_timeline_df_perf;
create table if not exists temp_ad_ai_sig_ops_cal_timeline_df_perf as
    select tenant_id, profile_id, advertising_type as ad_type
          ,'CAMPAIGN' as obj_type
          ,campaign_id as obj_id
          ,concat_ws('|', tenant_id, profile_id, 'CAMPAIGN', campaign_id) as obj_key
          ,campaign_id, cast(null as string) as ad_group_id
          ,to_date(to_char(report_date,'yyyy-mm-dd'), 'yyyy-mm-dd') as stat_date
          ,sum(impressions) as impr, sum(clicks) as clk, cast(sum(cost) as double) as cost
          ,sum(order_cnt) as ord, cast(sum(sale_amt) as double) as sales
    from fenghuo_db.adv_eva_amzn_sku_df
    where ds = '${bizdate}'
      and report_date > dateadd(to_date('${bizdate}','yyyymmdd'), -90, 'dd')
      and report_date <= to_date('${bizdate}','yyyymmdd')
      and campaign_id is not null and campaign_id <> ''
    group by tenant_id, profile_id, advertising_type, campaign_id
            ,to_date(to_char(report_date,'yyyy-mm-dd'), 'yyyy-mm-dd')
    union all
    select tenant_id, profile_id, advertising_type as ad_type
          ,'TARGET' as obj_type
          ,target_id as obj_id
          ,concat_ws('|', tenant_id, profile_id, 'TARGET', target_id) as obj_key
          ,campaign_id, ad_group_id
          ,to_date(to_char(report_date,'yyyy-mm-dd'), 'yyyy-mm-dd') as stat_date
          ,sum(impressions) as impr, sum(clicks) as clk, cast(sum(cost) as double) as cost
          ,sum(order_cnt) as ord, cast(sum(sale_amt) as double) as sales
    from fenghuo_db.adv_eva_amzn_target_df
    where ds = '${bizdate}'
      and report_date > dateadd(to_date('${bizdate}','yyyymmdd'), -90, 'dd')
      and report_date <= to_date('${bizdate}','yyyymmdd')
      and target_id is not null and target_id <> ''
    group by tenant_id, profile_id, advertising_type, target_id, campaign_id, ad_group_id
            ,to_date(to_char(report_date,'yyyy-mm-dd'), 'yyyy-mm-dd')
;

drop table if exists temp_ad_ai_sig_ops_cal_timeline_df_perf7;
create table if not exists temp_ad_ai_sig_ops_cal_timeline_df_perf7 as
    select a.tenant_id, a.profile_id, a.ad_type, a.obj_type, a.obj_id, a.obj_key
          ,a.campaign_id, a.ad_group_id, a.stat_date
          ,a.cost as spend_today
          ,sum(b.impr)  as impr_7d
          ,sum(b.clk)   as clicks_7d
          ,sum(b.cost)  as cost_7d
          ,sum(b.ord)   as orders_7d
          ,sum(b.sales) as sales_7d
    from temp_ad_ai_sig_ops_cal_timeline_df_perf a
    join temp_ad_ai_sig_ops_cal_timeline_df_perf b
      on  b.obj_key = a.obj_key
     and b.stat_date between dateadd(a.stat_date, -6, 'dd') and a.stat_date
    group by a.tenant_id, a.profile_id, a.ad_type, a.obj_type, a.obj_id, a.obj_key
            ,a.campaign_id, a.ad_group_id, a.stat_date, a.cost
;

-- 注意：sku 表的 parent_asin 全为空，父ASIN 经 sku 自带站点 market_place_code + 父子映射表 取得（见 stage_df 第 8 节说明）。
-- 只对每个活动花费最大的那个子ASIN 做映射，映射不到则 parent_asin 为空，阶段只能走 ASIN 层。
drop table if exists temp_ad_ai_sig_ops_cal_timeline_df_camp_parent;
create table if not exists temp_ad_ai_sig_ops_cal_timeline_df_camp_parent as
    -- 活动 → 花费最大的子ASIN 与父ASIN；一个活动推多个子ASIN 时，阶段取花费最大的那个
    select t.tenant_id, t.profile_id, t.campaign_id, t.asin as primary_asin, m.parent_asin
    from (
        select tenant_id, profile_id, campaign_id, asin, max(market_place_code) as marketplace_id
              ,row_number() over (partition by tenant_id, profile_id, campaign_id order by sum(cost) desc, asin) as rn
        from fenghuo_db.adv_eva_amzn_sku_df
        where ds = '${bizdate}'
          and asin is not null and asin <> ''
        group by tenant_id, profile_id, campaign_id, asin
    ) t
    left join (select marketplace_id, asin, parent_asin
      from open_dw.dwd_itm_sku_amazon_asin_to_parent_df
      where ds = max_pt('open_dw.dwd_itm_sku_amazon_asin_to_parent_df')
        and parent_asin is not null and parent_asin <> '') m
      on m.marketplace_id = t.marketplace_id and m.asin = t.asin
    where t.rn = 1
;

-- 阶段历史：stage_df 每个分区只有“当天”一行，日历表逐日关联，所以要取近 90 天的分区
drop table if exists temp_ad_ai_sig_ops_cal_timeline_df_stage_hist;
create table if not exists temp_ad_ai_sig_ops_cal_timeline_df_stage_hist as
    select stat_date, tenant_id, profile_id, stat_level, entity_id
          ,lifecycle, stage_computed, ad_week_no, scale_tier, is_promo, event_id
    from fenghuo_db.ad_ai_sig_ops_cal_stage_df
    where ds >= to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -89, 'dd'), 'yyyymmdd')
      and ds <= '${bizdate}'
;

drop table if exists temp_ad_ai_sig_ops_cal_timeline_df_act_day;
create table if not exists temp_ad_ai_sig_ops_cal_timeline_df_act_day as
    select tenant_id, profile_id, obj_type, obj_key
          ,coalesce(nullif(action_date_site,''), action_date_bj) as stat_date
          ,cast(count(*) as int) as action_cnt
          ,concat_ws(',', collect_list(action_type)) as action_types
    from fenghuo_db.ad_ai_sig_ops_cal_action_ds
    where ds >= to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -90, 'dd'), 'yyyymmdd')
      and ds <= '${bizdate}'
      and is_revoke = 0
      and nvl(is_rhythm, 0) = 0
    group by tenant_id, profile_id, obj_type, obj_key
            ,coalesce(nullif(action_date_site,''), action_date_bj)
;

drop table if exists temp_ad_ai_sig_ops_cal_timeline_df_act_last;
create table if not exists temp_ad_ai_sig_ops_cal_timeline_df_act_last as
    select tenant_id, profile_id, obj_key, action_type, action_date_site
          ,row_number() over (partition by obj_key order by action_date_site desc, action_time_site desc) as rn
    from (
        select tenant_id, profile_id, obj_key
              ,action_type, action_date_site, action_time_site
        from fenghuo_db.ad_ai_sig_ops_cal_action_ds
        where ds >= to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -90, 'dd'), 'yyyymmdd')
          and ds <= '${bizdate}'
          and is_revoke = 0
          and nvl(is_rhythm, 0) = 0
    ) t
;

drop table if exists temp_ad_ai_sig_ops_cal_timeline_df_mem;
create table if not exists temp_ad_ai_sig_ops_cal_timeline_df_mem as
    select obj_key
          ,concat_ws(';', collect_list(concat(memory_type, '=', nvl(memory_value,'')))) as memory_top
    from (
        select obj_key, memory_type, memory_value
              ,row_number() over (partition by obj_key order by confidence desc, memory_type) as rn
        from fenghuo_db.ad_ai_sig_ops_cal_memory_df
        where ds = '${bizdate}'
    ) m
    where rn <= 3
    group by obj_key
;

drop table if exists temp_ad_ai_sig_ops_cal_timeline_df_camp_status;
create table if not exists temp_ad_ai_sig_ops_cal_timeline_df_camp_status as
    select tenant_id, profile_id, campaign_id
          ,max(case when status = 'ENABLED' then 1 else 0 end) as is_enabled
    from open_dw.adm_amazon_adv_camp_status_df
    where ds = '${bizdate}'
    group by tenant_id, profile_id, campaign_id
;

-- ---------------------------------------------------------------------------
-- 流程状态：Agent 回写日志 -> 每个流程对象每天一条 -> 按“最近一条”展开成逐日状态
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_timeline_df_flow_last;
create table if not exists temp_ad_ai_sig_ops_cal_timeline_df_flow_last as
select tenant_id, profile_id, obj_key, event_date_bj, process_id, step_no, process_status, observe_until
      ,lead(event_date_bj) over (partition by obj_key order by event_date_bj) as next_dt
from (
    select tenant_id, profile_id
          ,concat_ws('|', tenant_id, profile_id, obj_type, obj_id) as obj_key
          ,event_date_bj, process_id, step_no, process_status, observe_until
          ,row_number() over (partition by tenant_id, profile_id, obj_type, obj_id, event_date_bj
                              order by event_time_bj desc, agent_log_id desc) as rn
    from fenghuo_db.ad_ai_sig_ops_cal_agent_log_ds
    where ds >= to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -90, 'dd'), 'yyyymmdd')
      and ds <= '${bizdate}'
      and process_id is not null and process_id <> ''
      and obj_type is not null and obj_id is not null
) t
where rn = 1
;

drop table if exists temp_ad_ai_sig_ops_cal_timeline_df_flow_day;
create table if not exists temp_ad_ai_sig_ops_cal_timeline_df_flow_day as
select f.obj_key
      ,to_char(dateadd(to_date(f.event_date_bj,'yyyy-mm-dd'), e.pos, 'dd'), 'yyyy-mm-dd') as stat_date
      ,f.process_id, f.step_no, f.process_status, f.observe_until
from (
    select tenant_id, profile_id, obj_key, event_date_bj, process_id, step_no, process_status
          ,observe_until, next_dt
          ,least(datediff(coalesce(to_date(next_dt,'yyyy-mm-dd'), dateadd(to_date('${bizdate}','yyyymmdd'), 1, 'dd'))
                         ,to_date(event_date_bj,'yyyy-mm-dd'), 'dd') - 1, 89) as span_n
    from temp_ad_ai_sig_ops_cal_timeline_df_flow_last
) f
lateral view posexplode(split(space(cast(f.span_n as bigint)), ' ')) e as pos, val
;

insert overwrite table ad_ai_sig_ops_cal_timeline_df partition (ds = '${bizdate}')
select
    to_char(p.stat_date, 'yyyy-mm-dd')                       as stat_date
   ,p.tenant_id
   ,p.profile_id
   ,p.ad_type
   ,p.obj_type
   ,p.obj_id
   ,p.obj_key
   ,p.campaign_id
   ,p.ad_group_id
   ,cp.parent_asin
   ,cp.primary_asin
   ,case when la.entity_id is not null then 'ASIN'
         when lp.entity_id is not null then 'PARENT' end     as stage_level
   ,coalesce(la.entity_id, lp.entity_id)                     as stage_entity_id
   ,coalesce(la.lifecycle,      lp.lifecycle)                as lifecycle
   ,coalesce(la.stage_computed, lp.stage_computed)           as stage_computed
   ,coalesce(la.ad_week_no,     lp.ad_week_no)               as ad_week_no
   ,coalesce(la.scale_tier,     lp.scale_tier)               as scale_tier
   ,nvl(coalesce(la.is_promo,   lp.is_promo), 0)             as is_promo
   ,coalesce(la.event_id,       lp.event_id)                 as event_id
   ,ev.phase                                                 as event_phase
   ,case when p.obj_type = 'CAMPAIGN' then cs.is_enabled end  as is_enabled
   ,nvl(ad.action_cnt, 0)                                    as action_cnt
   ,ad.action_types
   ,al.action_type                                           as last_action_type
   ,al.action_date_site                                      as last_action_date
   ,case when al.action_date_site is not null
          then cast(datediff(p.stat_date, to_date(al.action_date_site,'yyyy-mm-dd'), 'dd') as int) end as days_since_action
   ,p.spend_today
   ,p.impr_7d
   ,p.clicks_7d
   ,p.cost_7d
   ,p.orders_7d
   ,p.sales_7d
   ,case when p.sales_7d > 0 then p.cost_7d / p.sales_7d end  as acos_7d
   ,mm.memory_top
   ,fl.process_id                                            as flow_instance_id
   ,fl.step_no                                               as flow_step_no
   ,fl.observe_until                                         as observe_until
   ,fl.process_status                                        as flow_status
from temp_ad_ai_sig_ops_cal_timeline_df_perf7 p
left join temp_ad_ai_sig_ops_cal_timeline_df_camp_parent cp
  on  cp.tenant_id = p.tenant_id
 and cp.profile_id = p.profile_id
 and cp.campaign_id = p.campaign_id
left join temp_ad_ai_sig_ops_cal_timeline_df_stage_hist la
  on  la.tenant_id = p.tenant_id
 and la.profile_id = p.profile_id
 and la.stat_level = 'ASIN'
 and la.entity_id = cp.primary_asin
 and la.stat_date = to_char(p.stat_date, 'yyyy-mm-dd')
left join temp_ad_ai_sig_ops_cal_timeline_df_stage_hist lp
  on  lp.tenant_id = p.tenant_id
 and lp.profile_id = p.profile_id
 and lp.stat_level = 'PARENT'
 and lp.entity_id = cp.parent_asin
 and lp.stat_date = to_char(p.stat_date, 'yyyy-mm-dd')
left join (
    -- 取 event_df 算好的主事件（DURING > PRE > POST，再按 priority、coef），不再自己 max(phase)：
    -- 旧写法 max(phase) 的字典序是 'DURING' < 'POST' < 'PRE'，实际取到 PRE，大促当天会被判成预热期
    select tenant_id, profile_id, event_dt, phase
    from fenghuo_db.ad_ai_sig_ops_cal_event_df
    where ds = '${bizdate}'
      and is_primary = 1
) ev
  on  ev.tenant_id = p.tenant_id
 and ev.profile_id = p.profile_id
 and ev.event_dt = to_char(p.stat_date, 'yyyy-mm-dd')
left join temp_ad_ai_sig_ops_cal_timeline_df_act_day ad
  on  ad.tenant_id = p.tenant_id
 and ad.profile_id = p.profile_id
 and ad.obj_key = p.obj_key
 and ad.stat_date = to_char(p.stat_date, 'yyyy-mm-dd')
left join temp_ad_ai_sig_ops_cal_timeline_df_act_last al
  on  al.tenant_id = p.tenant_id
 and al.profile_id = p.profile_id
 and al.obj_key = p.obj_key
 and al.rn = 1
left join temp_ad_ai_sig_ops_cal_timeline_df_mem mm
  on mm.obj_key = p.obj_key
left join temp_ad_ai_sig_ops_cal_timeline_df_flow_day fl
  on  fl.obj_key = p.obj_key
 and fl.stat_date = to_char(p.stat_date, 'yyyy-mm-dd')
left join temp_ad_ai_sig_ops_cal_timeline_df_camp_status cs
  on  cs.tenant_id = p.tenant_id
 and cs.profile_id = p.profile_id
 and cs.campaign_id = p.campaign_id
;
