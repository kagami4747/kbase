-- ============================================================================
-- 表名  : ad_ai_sig_ops_cal_memory_df
-- 中文名: 对象记忆/判例（运营日历 · 经验沉淀层）
-- 粒度  : 对象 × 记忆类型（当前态，每日重算覆盖）
-- 分区  : ds = 快照日期
-- 上游  : fenghuo_db.ad_ai_sig_ops_cal_action_ds / fenghuo_db.ad_ai_sig_ops_cal_outcome_df
--         fenghuo_db.adv_eva_amzn_sku_df
-- 下游  : ad_ai_sig_ops_cal_timeline_df / Agent 决策（判例引用）
-- 临时表: temp_ad_ai_sig_ops_cal_memory_df_xxx，每次先 drop 再 create（按天调度，前一天的临时表被当天任务自动清理）；
--         同名临时表不分区，并行回填多个 bizdate 会互相覆盖，回填请串行
-- 说明  : 1) 记忆分三类来源：DERIVED（本任务算法产出）、CURATED（人工确认）、
--            DECLARED（租户/知识库输入）；本任务只产出 DERIVED；
--         2) 每条记忆都带 evidence（证据动作ID/统计窗口），Agent 引用时必须能回溯；
--         3) memory_type 目前实现 LAST_ACTION / BID_RAISE_FAIL_STREAK / REACH_FAIL_STREAK /
--            NEW_CAMPAIGN_SUCCESS_RATE / LAST_PAUSE；CAMPAIGN_ROLE 等由业务维护；
--         4) 同一对象同一类型只保留一行（当前态），历史变化可由每日分区回溯。
--
-- 表结构变更（2026-12-10 跟随 outcome_df 重做）：outcome_df 改为"一动作一行"，
--   verdict 枚举由 EFFECTIVE/INEFFECTIVE 改为 ACHIEVED/NOT_ACHIEVED，
--   metric_type 列被 intent_code 取代。本文件相应调整：
--     · 删掉所有 o.win_days = 7（outcome 不再按窗口拆行，每个动作只有一行、
--       窗口由它的意图决定：引流 1 天、降本/放量 7 天、止损 14 天），
--       并新增 o.intent_code is not null 作为"窗口已走完"的可评估条件——
--       INCONCLUSIVE 的行不应参与失败次数统计；
--     · REACH_FAIL_STREAK 的过滤条件由 metric_type='traffic' 改为 intent_code='TRAFFIC_NEW'；
--     · 失败判定由 verdict in ('INEFFECTIVE','HARMED') 改为 ('NOT_ACHIEVED','HARMED')。
--   BID_RAISE_FAIL_STREAK 仍统计全部 BID_UP 动作、不区分意图；
--   REACH_FAIL_STREAK 只统计 intent_code='TRAFFIC_NEW' 的动作。
--   两者并存、互不排除，是否收窄/改名/下线前者见设计文档第 7 节待确认第 10 条。
-- ============================================================================

create table if not exists ad_ai_sig_ops_cal_memory_df
(
 tenant_id        string comment '租户ID'
,profile_id       string comment '广告配置ID'
,obj_type         string comment '对象类型 CAMPAIGN/TARGET/ASIN'
,obj_id           string comment '对象ID'
,obj_key          string comment '对象唯一键'
,campaign_id      string comment '所属活动ID（ASIN 层可空）'
,ad_group_id      string comment '所属广告组ID（可空）'
,parent_asin      string comment '父ASIN（可空）'
,memory_type      string comment '记忆类型 LAST_ACTION/BID_RAISE_FAIL_STREAK/REACH_FAIL_STREAK/NEW_CAMPAIGN_SUCCESS_RATE/LAST_PAUSE/CAMPAIGN_ROLE'
,memory_key       string comment '记忆键（同类型下的细分键，如动作类型）'
,memory_value     string comment '记忆值（文本）'
,memory_num       double comment '记忆值（数值，便于阈值判断）'
,evidence         string comment '证据：动作ID列表/统计窗口'
,window_start     string comment '统计窗口开始'
,window_end       string comment '统计窗口结束'
,confidence       double comment '置信度 0-1'
,valid_from       string comment '生效日期'
,valid_to         string comment '失效日期（空为长期）'
,source           string comment '来源 DERIVED/CURATED/DECLARED'
,updated_at       string comment '更新日期'
)
comment '对象记忆/判例表（运营日历-经验沉淀）'
partitioned by (ds string comment '快照日期')
lifecycle 730
;

-- 1) 对象最近一次动作
drop table if exists temp_ad_ai_sig_ops_cal_memory_df_last_act;
create table if not exists temp_ad_ai_sig_ops_cal_memory_df_last_act as
    select tenant_id, profile_id, obj_type, obj_id, obj_key, campaign_id, ad_group_id
          ,action_id, action_type, action_direction, action_source, action_date_site, before_value, after_value
          ,row_number() over (partition by obj_key order by action_date_site desc, action_time_site desc) as rn
    from (
        select tenant_id, profile_id, obj_type, obj_id, obj_key
              ,campaign_id, ad_group_id, action_id, action_type, action_direction, action_source
              ,action_date_site, action_time_site, before_value, after_value
        from fenghuo_db.ad_ai_sig_ops_cal_action_ds
        where ds >= to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -90, 'dd'), 'yyyymmdd')
          and ds <= '${bizdate}'
          and is_revoke = 0
          and nvl(is_rhythm, 0) = 0
    ) t
;

drop table if exists temp_ad_ai_sig_ops_cal_memory_df_last_act_out;
create table if not exists temp_ad_ai_sig_ops_cal_memory_df_last_act_out as
    select a.tenant_id, a.profile_id, a.obj_type, a.obj_id, a.obj_key, a.campaign_id, a.ad_group_id
          ,a.action_id, a.action_type, a.action_direction, a.action_source, a.action_date_site
          ,a.before_value, a.after_value, a.rn
          ,o.verdict, o.lift_orders_pct, o.delta_acos_pct
    from temp_ad_ai_sig_ops_cal_memory_df_last_act a
    left join fenghuo_db.ad_ai_sig_ops_cal_outcome_df o
      on  o.ds = '${bizdate}'
     and o.action_id = a.action_id
    where a.rn = 1
;

-- 2) 连续加价未跑起来的次数（BID_UP 且 verdict 为 NOT_ACHIEVED/HARMED）
drop table if exists temp_ad_ai_sig_ops_cal_memory_df_bid_up;
create table if not exists temp_ad_ai_sig_ops_cal_memory_df_bid_up as
    select o.tenant_id, o.profile_id, o.entity_id
          ,concat_ws('|', o.tenant_id, o.profile_id, 'TARGET', o.entity_id) as obj_key
          ,o.action_id, o.action_date_site, o.verdict
          ,row_number() over (partition by concat_ws('|', o.tenant_id, o.profile_id, 'TARGET', o.entity_id)
                              order by o.action_date_site desc, o.action_id desc) as rn
    from fenghuo_db.ad_ai_sig_ops_cal_outcome_df o
    where o.ds = '${bizdate}'
      and o.action_type = 'BID_UP'
      and o.verdict in ('ACHIEVED','NOT_ACHIEVED','HARMED')
;

drop table if exists temp_ad_ai_sig_ops_cal_memory_df_bid_up_brk;
create table if not exists temp_ad_ai_sig_ops_cal_memory_df_bid_up_brk as
    select b.tenant_id, b.profile_id, b.entity_id, b.obj_key, b.action_id, b.action_date_site, b.verdict, b.rn
          ,sum(case when verdict in ('NOT_ACHIEVED','HARMED') then 0 else 1 end)
              over (partition by obj_key order by rn) as brk
    from temp_ad_ai_sig_ops_cal_memory_df_bid_up b
;

drop table if exists temp_ad_ai_sig_ops_cal_memory_df_bid_up_streak;
create table if not exists temp_ad_ai_sig_ops_cal_memory_df_bid_up_streak as
    select tenant_id, profile_id, entity_id, obj_key
          ,count(*) as streak
          ,concat_ws(',', collect_list(action_id)) as evidence_ids
          ,min(action_date_site) as win_start
          ,max(action_date_site) as win_end
    from temp_ad_ai_sig_ops_cal_memory_df_bid_up_brk
    where brk = 0
    group by tenant_id, profile_id, entity_id, obj_key
;

-- 2b) 连续引流未成功的次数（intent_code='TRAFFIC_NEW' 且 verdict 为 NOT_ACHIEVED/HARMED）
--     与上面 BID_RAISE_FAIL_STREAK 的区别见本文件头注释"表结构变更（2026-12-10 跟随 outcome_df 重做）"：
--     只统计"意图是引流"的动作（按 outcome_df.intent_code 判断，不限 action_type），
--     不是只看 action_type='BID_UP'。限定 perf_level='TARGET'，与 obj_key 固定写 'TARGET' 的口径一致
--     （TRAFFIC_NEW 目前的已知来源 BF_TRGT_04/CF_PROB_01-S5/AD_TRAF_01 兜底都是对 TARGET 对象的 BID_UP，
--     perf_level 理论上恒为 TARGET；这里显式过滤只是避免未来引入其他 perf_level 的引流动作时把口径搞错）。
drop table if exists temp_ad_ai_sig_ops_cal_memory_df_reach;
create table if not exists temp_ad_ai_sig_ops_cal_memory_df_reach as
    select o.tenant_id, o.profile_id, o.entity_id
          ,concat_ws('|', o.tenant_id, o.profile_id, 'TARGET', o.entity_id) as obj_key
          ,o.action_id, o.action_date_site, o.verdict
          ,row_number() over (partition by concat_ws('|', o.tenant_id, o.profile_id, 'TARGET', o.entity_id)
                              order by o.action_date_site desc, o.action_id desc) as rn
    from fenghuo_db.ad_ai_sig_ops_cal_outcome_df o
    where o.ds = '${bizdate}'
      and o.intent_code = 'TRAFFIC_NEW'
      and o.perf_level = 'TARGET'
      and o.verdict in ('ACHIEVED','NOT_ACHIEVED','HARMED')
;

drop table if exists temp_ad_ai_sig_ops_cal_memory_df_reach_brk;
create table if not exists temp_ad_ai_sig_ops_cal_memory_df_reach_brk as
    select b.tenant_id, b.profile_id, b.entity_id, b.obj_key, b.action_id, b.action_date_site, b.verdict, b.rn
          ,sum(case when verdict in ('NOT_ACHIEVED','HARMED') then 0 else 1 end)
              over (partition by obj_key order by rn) as brk
    from temp_ad_ai_sig_ops_cal_memory_df_reach b
;

drop table if exists temp_ad_ai_sig_ops_cal_memory_df_reach_streak;
create table if not exists temp_ad_ai_sig_ops_cal_memory_df_reach_streak as
    select tenant_id, profile_id, entity_id, obj_key
          ,count(*) as streak
          ,concat_ws(',', collect_list(action_id)) as evidence_ids
          ,min(action_date_site) as win_start
          ,max(action_date_site) as win_end
    from temp_ad_ai_sig_ops_cal_memory_df_reach_brk
    where brk = 0
    group by tenant_id, profile_id, entity_id, obj_key
;

-- 3) 商品近 180 天新建活动 28 天出单率
-- 注意：sku 表的 parent_asin 全为空，父ASIN 经 sku 自带站点 market_place_code + 父子映射表 取得（见 stage_df 第 8 节说明）。
-- 活动推多个子ASIN 且父ASIN 不同时，取字典序最大的父ASIN（与旧写法 max(parent_asin) 一致，仍是近似口径）；
-- 映射不到父ASIN 的活动不进入出单率统计（与旧写法 parent_asin 非空过滤一致）。
drop table if exists temp_ad_ai_sig_ops_cal_memory_df_camp_first;
create table if not exists temp_ad_ai_sig_ops_cal_memory_df_camp_first as
    select a.tenant_id, a.profile_id, a.campaign_id
          ,max(m.parent_asin) as parent_asin
          ,min(a.first_dt)    as first_dt
    from (
        select tenant_id, profile_id, campaign_id, asin, min(report_date) as first_dt, max(market_place_code) as marketplace_id
        from fenghuo_db.adv_eva_amzn_sku_df
        where ds = '${bizdate}'
          and campaign_id is not null and campaign_id <> ''
          and asin is not null and asin <> ''
        group by tenant_id, profile_id, campaign_id, asin
    ) a
    join (select marketplace_id, asin, parent_asin
      from open_dw.dwd_itm_sku_amazon_asin_to_parent_df
      where ds = max_pt('open_dw.dwd_itm_sku_amazon_asin_to_parent_df')
        and parent_asin is not null and parent_asin <> '') m
      on m.marketplace_id = a.marketplace_id and m.asin = a.asin
    group by a.tenant_id, a.profile_id, a.campaign_id
;

drop table if exists temp_ad_ai_sig_ops_cal_memory_df_camp_28;
create table if not exists temp_ad_ai_sig_ops_cal_memory_df_camp_28 as
    select c.tenant_id, c.profile_id, c.campaign_id, c.parent_asin, c.first_dt
          ,sum(case when s.report_date < dateadd(c.first_dt, 28, 'dd') then s.order_cnt else 0 end) as ord_28d
          ,sum(case when s.report_date < dateadd(c.first_dt, 28, 'dd') then s.cost    else 0 end) as cost_28d
    from temp_ad_ai_sig_ops_cal_memory_df_camp_first c
    join fenghuo_db.adv_eva_amzn_sku_df s
      on  s.ds = '${bizdate}'
     and s.tenant_id = c.tenant_id
     and s.profile_id = c.profile_id
     and s.campaign_id = c.campaign_id
    where c.first_dt >= dateadd(to_date('${bizdate}','yyyymmdd'), -180, 'dd')
    group by c.tenant_id, c.profile_id, c.campaign_id, c.parent_asin, c.first_dt
;

drop table if exists temp_ad_ai_sig_ops_cal_memory_df_asin_create_rate;
create table if not exists temp_ad_ai_sig_ops_cal_memory_df_asin_create_rate as
    select tenant_id, profile_id, parent_asin
          ,count(*)                                                        as camp_cnt
          ,sum(case when ord_28d > 0 then 1 else 0 end)                    as camp_success
          ,sum(case when ord_28d > 0 then 1 else 0 end) * 1.0 / count(*)   as success_rate
          ,concat_ws(',', collect_list(campaign_id))                       as evidence_ids
    from temp_ad_ai_sig_ops_cal_memory_df_camp_28
    group by tenant_id, profile_id, parent_asin
;

-- 4) 最近一次暂停
drop table if exists temp_ad_ai_sig_ops_cal_memory_df_last_pause;
create table if not exists temp_ad_ai_sig_ops_cal_memory_df_last_pause as
    select tenant_id, profile_id, obj_key, campaign_id, ad_group_id
          ,action_id, action_date_site
          ,row_number() over (partition by obj_key order by action_date_site desc, action_id desc) as rn
    from (
        select tenant_id, profile_id
              ,concat_ws('|', tenant_id, profile_id, 'CAMPAIGN', campaign_id) as obj_key
              ,campaign_id, ad_group_id, action_id, action_date_site
        from fenghuo_db.ad_ai_sig_ops_cal_action_ds
        where ds >= to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -90, 'dd'), 'yyyymmdd')
          and ds <= '${bizdate}'
          and action_type = 'PAUSE'
          and entity_type = 'CAMPAIGN'          -- 只看“暂停广告活动”，暂停投放词/推广品不算
    ) t
;

insert overwrite table ad_ai_sig_ops_cal_memory_df partition (ds = '${bizdate}')
select tenant_id, profile_id, obj_type, obj_id, obj_key, campaign_id, ad_group_id, parent_asin
      ,memory_type, memory_key, memory_value, memory_num, evidence
      ,window_start, window_end, confidence, valid_from, valid_to, source, updated_at
from (
    -- 最近一次动作
    select tenant_id, profile_id, obj_type, obj_id, obj_key, campaign_id, ad_group_id
          ,cast(null as string) as parent_asin
          ,'LAST_ACTION' as memory_type
          ,action_type   as memory_key
          ,concat(action_type, '|', nvl(verdict,'UNKNOWN'), '|', nvl(action_direction,'NA')) as memory_value
          ,nvl(lift_orders_pct, 0) as memory_num
          ,action_id as evidence
          ,action_date_site as window_start
          ,action_date_site as window_end
          ,case when verdict is null then 0.5 when verdict = 'INCONCLUSIVE' then 0.3
                when verdict = 'NOT_EVALUABLE' then 0.2 else 0.8 end as confidence
          ,action_date_site as valid_from
          ,cast(null as string) as valid_to
          ,'DERIVED' as source
          ,'${bizdate}' as updated_at
    from temp_ad_ai_sig_ops_cal_memory_df_last_act_out
    union all
    -- 连续加价未跑起来
    select tenant_id, profile_id, 'TARGET' as obj_type
          ,entity_id as obj_id
          ,obj_key
          ,cast(null as string), cast(null as string), cast(null as string)
          ,'BID_RAISE_FAIL_STREAK' as memory_type
          ,'BID_UP' as memory_key
          ,concat('continuous_fail=', cast(streak as string)) as memory_value
          ,cast(streak as double) as memory_num
          ,evidence_ids as evidence
          ,win_start as window_start, win_end as window_end
          ,case when streak >= 3 then 0.9 when streak = 2 then 0.75 else 0.6 end as confidence
          ,win_end as valid_from, cast(null as string) as valid_to
          ,'DERIVED' as source
          ,'${bizdate}' as updated_at
    from temp_ad_ai_sig_ops_cal_memory_df_bid_up_streak
    where streak >= 2
    union all
    -- 连续引流未成功
    select tenant_id, profile_id, 'TARGET' as obj_type
          ,entity_id as obj_id
          ,obj_key
          ,cast(null as string), cast(null as string), cast(null as string)
          ,'REACH_FAIL_STREAK' as memory_type
          ,'TRAFFIC' as memory_key
          ,concat('continuous_fail=', cast(streak as string)) as memory_value
          ,cast(streak as double) as memory_num
          ,evidence_ids as evidence
          ,win_start as window_start, win_end as window_end
          ,case when streak >= 3 then 0.9 when streak = 2 then 0.75 else 0.6 end as confidence
          ,win_end as valid_from, cast(null as string) as valid_to
          ,'DERIVED' as source
          ,'${bizdate}' as updated_at
    from temp_ad_ai_sig_ops_cal_memory_df_reach_streak
    where streak >= 2
    union all
    -- 新建活动出单率
    select tenant_id, profile_id, 'ASIN' as obj_type
          ,parent_asin as obj_id
          ,concat_ws('|', tenant_id, profile_id, 'ASIN', parent_asin) as obj_key
          ,cast(null as string), cast(null as string), parent_asin
          ,'NEW_CAMPAIGN_SUCCESS_RATE' as memory_type
          ,'LAST_180D' as memory_key
          ,concat('rate=', cast(round(success_rate, 3) as string)
                 ,';camp=', cast(camp_cnt as string), ';success=', cast(camp_success as string)) as memory_value
          ,success_rate as memory_num
          ,evidence_ids as evidence
          ,to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -180, 'dd'), 'yyyy-mm-dd') as window_start
          ,to_char(to_date('${bizdate}','yyyymmdd'), 'yyyy-mm-dd') as window_end
          ,case when camp_cnt >= 5 then 0.8 when camp_cnt >= 3 then 0.6 else 0.4 end as confidence
          ,to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -180, 'dd'), 'yyyy-mm-dd') as valid_from
          ,cast(null as string) as valid_to
          ,'DERIVED' as source
          ,'${bizdate}' as updated_at
    from temp_ad_ai_sig_ops_cal_memory_df_asin_create_rate
    where camp_cnt >= 2
    union all
    -- 最近一次暂停
    select tenant_id, profile_id, 'CAMPAIGN' as obj_type
          ,campaign_id as obj_id, obj_key, campaign_id, ad_group_id
          ,cast(null as string)
          ,'LAST_PAUSE' as memory_type
          ,'PAUSE' as memory_key
          ,concat('last_pause=', action_date_site) as memory_value
          ,cast(null as double) as memory_num
          ,action_id as evidence
          ,action_date_site as window_start
          ,action_date_site as window_end
          ,0.9 as confidence
          ,action_date_site as valid_from
          ,cast(null as string) as valid_to
          ,'DERIVED' as source
          ,'${bizdate}' as updated_at
    from temp_ad_ai_sig_ops_cal_memory_df_last_pause
    where rn = 1
) m
;
