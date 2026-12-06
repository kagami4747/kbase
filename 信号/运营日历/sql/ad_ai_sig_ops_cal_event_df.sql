-- ============================================================================
-- 表名  : ad_ai_sig_ops_cal_event_df
-- 中文名: 销售事件日历（运营日历 · 时间轴上下文）
-- 粒度  : 租户 × 站点profile × 事件 × 天
-- 分区  : ds = 快照日期
-- 上游  : fenghuo_db.ad_ai_sig_ops_cal_event_conf（事件声明，唯一事实源）
--         open_dw.dim_sit_shp_amazon_seller_sites_store_manager_df（租户/站点清单）
--         open_dw.dwd_pub_dim_calendar（日期骨架）
-- 下游  : ad_ai_sig_ops_cal_stage_df / ad_ai_sig_ops_cal_timeline_df
--         / 信号层 S6-4 库存风险（大促系数 coef）
-- 临时表: temp_ad_ai_sig_ops_cal_event_df_xxx，每次先 drop 再 create（按天调度，前一天的临时表被当天任务自动清理）；
--         同名临时表不分区，并行回填多个 bizdate 会互相覆盖，回填请串行
--
-- 相对旧版的改动（详见《运营日历_事件日历优化方案.md》）:
--   1) 站点清单改为站点维表，不再取 adv_eva_amzn_sku_df：
--      断投一个月的店铺仍然需要大促日历，不该因为广告报表当天没数据就消失。
--   2) 日期骨架改为日期维表 open_dw.dwd_pub_dim_calendar（2018-01-01 ~ 2050-12-31），
--      不再取广告报表的 report_date（旧版注释已承认“事件前置预热日超出报表范围会缺行”）。
--      注意：open_dw_dev.dwd_pub_dim_calendar 是 0 行空表，必须用 open_dw 的。
--   3) 事件不再内联，改读 fenghuo_db.ad_ai_sig_ops_cal_event_conf；本任务只做“事件 × 天”的机械展开。
--   4) 新增 is_primary：同 (租户,站点,天) 只在一个事件行上为 1，
--      替代消费端各自的 max(phase) / max(event_id) 聚合。
--      旧写法有 bug：'DURING' < 'PRE'，max(phase) 实际取到 PRE，大促当天会被判成预热期。
--   5) 新增 marketplace_id / scope_type 列，便于排查“这个站点为什么没有黑五”。
--   6) event_type 不再包含断货/清货：两者的真实粒度是子ASIN状态，不是全店事件，
--      改由 stage_df 的 stock_status / clearance_flag 承载。
--
-- 稀疏性说明: 本表只在事件窗口内有行（start_dt - pre_days ~ end_dt + post_days），
--   不摊成稠密日历。消费端用 left join 得到 is_promo=0 即可。
--   稠密化等于把维度表做成事实表：行数被站点数乘一遍，新增 profile 还要回填历史。
--   “当天没事件”与“任务没跑”的区分靠分区行数校验，不靠打标（见文件末尾）。
--
-- 回刷禁忌: 本表是日快照，ds=20261101 的分区记录的是 11 月 1 日当时的配置认知。
--   配置变更后不要回刷历史分区，否则回测会穿越。确实配错了日期时，
--   只在 event_conf 新增修正行，并只重刷被影响的那几天。
--
-- ODPS 方言约束（已实测，直接决定下面的写法）:
--   · JOIN 条件里不支持 OR，写法会报 ODPS-0130252 / ODPS-0130071。
--     所以“站点精确 OR ALL 兜底”拆成三段 union all，每段只用等值条件。
--   · 非等值（区间）JOIN 必须带 /*+ mapjoin(...) */，否则报
--     “expect equality expression for join condition without 'mapjoin' hint”。
--     日期维表 12,053 行，mapjoin 完全放得下。
--   · CROSS JOIN 本身可用，但无 mapjoin hint 时会报 “cartesian product is not allowed”。
--   · dateadd 的偏移量可以传列（已实测），所以 pre_days/post_days 可配。
--   · 全程用 to_char(calendar_date,'yyyy-mm-dd') 做字符串比较，不混用 DATE/DATETIME。
--     open_dw 的 calendar_date 是 DATETIME，且只到天（实测 '2026-11-27' = '2026-11-27 00:00:00'）。
-- ============================================================================

create table if not exists ad_ai_sig_ops_cal_event_df
(
 tenant_id        string comment '租户ID'
,profile_id       string comment '广告配置ID（站点）'
,marketplace_id   string comment '站点ID（来自站点维表；为空表示该 profile 在维表里未配站点）'
,event_id         string comment '事件ID'
,event_type       string comment '事件类型 PLATFORM_PROMO/PLATFORM_SEASON/TENANT_NODE/TENANT_PHASE'
,scope_type       string comment '作用域 PLATFORM=站点所有卖家共有/TENANT=该店铺自有'
,event_name       string comment '事件名称'
,event_dt         string comment '事件日期 yyyy-mm-dd'
,phase            string comment '事件阶段 PRE/DURING/POST'
,coef             double comment '大促系数（库存与预算计算用），仅 PLATFORM_PROMO 有意义'
,is_planned       int    comment '是否计划事件 1计划/0已确认发生'
,is_primary       int    comment '是否当天主事件 1/0，同日多事件时消费方取 is_primary=1 的那行'
)
comment '销售事件日历（运营日历-时间轴上下文）'
partitioned by (ds string comment '快照日期')
lifecycle 730
;


-- ---------------------------------------------------------------------------
-- 1. 租户 × 站点清单
--    同一 profile 在维表里可能多行，取非空 marketplace_id 归并为一行。
--    维表有 156 个 (租户,profile) 的 marketplace_id 为空串，但 country_code 有值，
--    用“非空行里 country_code → marketplace_id”的一一对应关系补全（实测每个国家码唯一对应一个站点），
--    维表里英国在空站点行写成 GB、有站点的行写成 UK，需要别名。
--    实测补全后空站点 156 → 24，美国站 profile 1,469 → 1,536；
--    仍为空的 24 个是 AT/PT/GR/TH/VN/HU/CZ/PH/MY/SG 等没有对应站点的国家，只匹配 TENANT 事件和 ALL 兜底。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_event_df_site;
create table if not exists temp_ad_ai_sig_ops_cal_event_df_site as
select p.tenant_id
      ,p.profile_id
      ,nvl(coalesce(max(case when p.marketplace_id <> '' then p.marketplace_id end), max(cm.marketplace_id)), '') as marketplace_id
from open_dw.dim_sit_shp_amazon_seller_sites_store_manager_df p
left join (
    select country_code, max(marketplace_id) as marketplace_id
    from open_dw.dim_sit_shp_amazon_seller_sites_store_manager_df
    where ds = max_pt('open_dw.dim_sit_shp_amazon_seller_sites_store_manager_df')
      and marketplace_id is not null and marketplace_id <> ''
      and country_code is not null and country_code <> ''
    group by country_code
) cm
  on case when p.country_code = 'GB' then 'UK' else p.country_code end = cm.country_code
where p.ds = max_pt('open_dw.dim_sit_shp_amazon_seller_sites_store_manager_df')
  and p.tenant_id  is not null and p.tenant_id  <> ''
  and p.profile_id is not null and p.profile_id <> ''
group by p.tenant_id, p.profile_id
;


-- ---------------------------------------------------------------------------
-- 2. 事件配置（只取当前生效版本）
--    版本化规则：valid_from/valid_to 区间包含 bizdate 的那一行才生效，
--    与被新行取代的旧行（valid_to 已填）自然排除。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_event_df_conf;
create table if not exists temp_ad_ai_sig_ops_cal_event_df_conf as
select conf_id, event_id, event_name, event_type, scope_type
      ,nvl(marketplace_id, '') as marketplace_id
      ,nvl(tenant_id, 'ALL')   as tenant_id
      ,start_dt, end_dt
      ,nvl(pre_days , 7  ) as pre_days
      ,nvl(post_days, 3  ) as post_days
      ,nvl(coef     , 1.0) as coef
      ,nvl(priority , 100) as priority
      ,nvl(is_planned, 1 ) as is_planned
from fenghuo_db.ad_ai_sig_ops_cal_event_conf
where status <> 'CANCELLED'
  and to_date('${bizdate}','yyyymmdd') >= to_date(nvl(valid_from,'1970-01-01'),'yyyy-mm-dd')
  and to_date('${bizdate}','yyyymmdd') <= to_date(nvl(valid_to  ,'2999-12-31'),'yyyy-mm-dd')
  and start_dt is not null and end_dt is not null
;


-- ---------------------------------------------------------------------------
-- 3. 事件 × 站点 匹配（三段 union all，避免 JOIN 里的 OR）
--    m1 PLATFORM 精确站点：等值 join
--    m2 PLATFORM ALL 兜底：cross join + mapjoin
--    m3 TENANT：等值 join，站点为 ALL/空/精确三种，站点侧作为等值键展开
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_event_df_m1;
create table if not exists temp_ad_ai_sig_ops_cal_event_df_m1 as
select s.tenant_id, s.profile_id, s.marketplace_id
      ,c.event_id, c.event_type, c.scope_type, c.event_name
      ,c.start_dt, c.end_dt, c.pre_days, c.post_days
      ,c.coef, c.priority, c.is_planned, c.conf_id
      ,0 as is_all
from temp_ad_ai_sig_ops_cal_event_df_site s
join temp_ad_ai_sig_ops_cal_event_df_conf c
  on  c.marketplace_id = s.marketplace_id
 and  c.scope_type     = 'PLATFORM'
where s.marketplace_id <> ''
;

drop table if exists temp_ad_ai_sig_ops_cal_event_df_m2;
create table if not exists temp_ad_ai_sig_ops_cal_event_df_m2 as
select /*+ mapjoin(c) */
       s.tenant_id, s.profile_id, s.marketplace_id
      ,c.event_id, c.event_type, c.scope_type, c.event_name
      ,c.start_dt, c.end_dt, c.pre_days, c.post_days
      ,c.coef, c.priority, c.is_planned, c.conf_id
      ,1 as is_all
from temp_ad_ai_sig_ops_cal_event_df_site s
cross join (
    select conf_id, event_id, event_name, event_type, scope_type, marketplace_id, tenant_id,
           start_dt, end_dt, pre_days, post_days, coef, priority, is_planned
    from temp_ad_ai_sig_ops_cal_event_df_conf
    where scope_type = 'PLATFORM' and marketplace_id = 'ALL'
) c
;

-- TENANT 事件的三种站点写法拆成三段，保证每段都是等值 join
drop table if exists temp_ad_ai_sig_ops_cal_event_df_m3;
create table if not exists temp_ad_ai_sig_ops_cal_event_df_m3 as
select s.tenant_id, s.profile_id, s.marketplace_id
      ,c.event_id, c.event_type, c.scope_type, c.event_name
      ,c.start_dt, c.end_dt, c.pre_days, c.post_days
      ,c.coef, c.priority, c.is_planned, c.conf_id
      ,0 as is_all
from temp_ad_ai_sig_ops_cal_event_df_site s
join (select conf_id, event_id, event_name, event_type, scope_type, marketplace_id, tenant_id,
           start_dt, end_dt, pre_days, post_days, coef, priority, is_planned
      from temp_ad_ai_sig_ops_cal_event_df_conf
      where scope_type = 'TENANT' and marketplace_id in ('ALL','')) c
  on c.tenant_id = s.tenant_id
union all
select s.tenant_id, s.profile_id, s.marketplace_id
      ,c.event_id, c.event_type, c.scope_type, c.event_name
      ,c.start_dt, c.end_dt, c.pre_days, c.post_days
      ,c.coef, c.priority, c.is_planned, c.conf_id
      ,0 as is_all
from temp_ad_ai_sig_ops_cal_event_df_site s
join (select conf_id, event_id, event_name, event_type, scope_type, marketplace_id, tenant_id,
           start_dt, end_dt, pre_days, post_days, coef, priority, is_planned
      from temp_ad_ai_sig_ops_cal_event_df_conf
      where scope_type = 'TENANT' and marketplace_id <> 'ALL' and marketplace_id <> '') c
  on  c.tenant_id      = s.tenant_id
 and  c.marketplace_id = s.marketplace_id
where s.marketplace_id <> ''
;


-- ---------------------------------------------------------------------------
-- 4. 同一 (租户,站点,事件,开始日) 只留一行
--    精确站点优先于 ALL 兜底（is_all 升序），再按 conf_id 定序。
--    实测场景：美国站写成精确行、同时存在 ALL 兜底行时，
--    1,469 个美国 profile 走精确行、其余 4,204 个走 ALL，合计仍为 5,673、无重复。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_event_df_map;
create table if not exists temp_ad_ai_sig_ops_cal_event_df_map as
select tenant_id, profile_id, marketplace_id
      ,event_id, event_type, scope_type, event_name
      ,start_dt, end_dt, pre_days, post_days, coef, priority, is_planned
      -- 展开窗口在 map 阶段算好：dateadd 支持传入列偏移，实测可用
      ,to_char(dateadd(to_date(start_dt,'yyyy-mm-dd'), -pre_days , 'dd'), 'yyyy-mm-dd') as win_start
      ,to_char(dateadd(to_date(end_dt  ,'yyyy-mm-dd'),  post_days, 'dd'), 'yyyy-mm-dd') as win_end
from (
    select t.tenant_id, t.profile_id, t.marketplace_id, t.event_id, t.event_type, t.scope_type, t.event_name
          ,t.start_dt, t.end_dt, t.pre_days, t.post_days, t.coef, t.priority, t.is_planned
          ,row_number() over (
               partition by t.tenant_id, t.profile_id, t.event_id, t.start_dt
               order by t.is_all, t.conf_id
           ) as rn
    from (
        select tenant_id, profile_id, marketplace_id, event_id, event_type, scope_type, event_name,
               start_dt, end_dt, pre_days, post_days, coef, priority, is_planned, conf_id, is_all
        from temp_ad_ai_sig_ops_cal_event_df_m1
        union all
        select tenant_id, profile_id, marketplace_id, event_id, event_type, scope_type, event_name,
               start_dt, end_dt, pre_days, post_days, coef, priority, is_planned, conf_id, is_all
        from temp_ad_ai_sig_ops_cal_event_df_m2
        union all
        select tenant_id, profile_id, marketplace_id, event_id, event_type, scope_type, event_name,
               start_dt, end_dt, pre_days, post_days, coef, priority, is_planned, conf_id, is_all
        from temp_ad_ai_sig_ops_cal_event_df_m3
    ) t
) q
where rn = 1
;


-- ---------------------------------------------------------------------------
-- 5. 展开到天：事件窗口 × 日期维表（区间 join，必须带 mapjoin）
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_event_df_day;
create table if not exists temp_ad_ai_sig_ops_cal_event_df_day as
select /*+ mapjoin(d) */
       m.tenant_id
      ,m.profile_id
      ,m.marketplace_id
      ,m.event_id
      ,m.event_type
      ,m.scope_type
      ,m.event_name
      ,to_char(d.calendar_date, 'yyyy-mm-dd') as event_dt
      ,case when to_char(d.calendar_date,'yyyy-mm-dd') <  m.start_dt then 'PRE'
            when to_char(d.calendar_date,'yyyy-mm-dd') <= m.end_dt   then 'DURING'
            else 'POST' end                    as phase
      ,m.coef
      ,m.is_planned
      ,m.priority
from temp_ad_ai_sig_ops_cal_event_df_map m
join open_dw.dwd_pub_dim_calendar d
  on  to_char(d.calendar_date,'yyyy-mm-dd') >= m.win_start
 and  to_char(d.calendar_date,'yyyy-mm-dd') <= m.win_end
;


-- ---------------------------------------------------------------------------
-- 6. 主事件标记：同 (租户, 站点, 天) 只保留一行
--    优先级：DURING > PRE > POST → priority desc → coef desc → event_id
--    消费方一律 where is_primary = 1，不再自己做 max() 聚合。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_event_df_pr;
create table if not exists temp_ad_ai_sig_ops_cal_event_df_pr as
select tenant_id, profile_id, marketplace_id
      ,event_id, event_type, scope_type, event_name
      ,event_dt, phase, coef, is_planned
      ,case when row_number() over (
                 partition by tenant_id, profile_id, event_dt
                 order by case phase when 'DURING' then 0 when 'PRE' then 1 else 2 end
                         ,priority desc
                         ,coef desc
                         ,event_id
             ) = 1 then 1 else 0 end as is_primary
from temp_ad_ai_sig_ops_cal_event_df_day
;


-- ---------------------------------------------------------------------------
-- 7. 写入分区
-- ---------------------------------------------------------------------------
insert overwrite table ad_ai_sig_ops_cal_event_df partition (ds = '${bizdate}')
select tenant_id
      ,profile_id
      ,marketplace_id
      ,event_id
      ,event_type
      ,scope_type
      ,event_name
      ,event_dt
      ,phase
      ,coef
      ,is_planned
      ,is_primary
from temp_ad_ai_sig_ops_cal_event_df_pr
;


-- ============================================================================
-- 分区校验（建议做成 DataWorks 数据质量规则，或单独跑一遍）
-- ============================================================================
-- -- 1) 每个 (租户,站点,天) 有且只有一行 is_primary=1；期望 0 行
-- select tenant_id, profile_id, event_dt, sum(is_primary) s
-- from ad_ai_sig_ops_cal_event_df
-- where ds = '${bizdate}'
-- group by tenant_id, profile_id, event_dt
-- having sum(is_primary) <> 1
-- ;
--
-- -- 2) 行数核对：df 与 day 每一步都应完全相同；期望两条 n 相等
-- select 'df' as t, count(1) n from ad_ai_sig_ops_cal_event_df where ds = '${bizdate}'
-- union all
-- select 'day', count(1) from temp_ad_ai_sig_ops_cal_event_df_day
-- ;
--
-- -- 3) 站点覆盖：有 profile 但完全没有事件行的 (租户,站点)；
-- --    少量属正常（该站点确实无配置事件），集中出现说明 conf 的 marketplace_id 写错
-- select s.tenant_id, s.profile_id, s.marketplace_id
-- from temp_ad_ai_sig_ops_cal_event_df_site s
-- left join (select distinct tenant_id, profile_id from ad_ai_sig_ops_cal_event_df
--            where ds = '${bizdate}') e
--   on e.tenant_id = s.tenant_id and e.profile_id = s.profile_id
-- where e.tenant_id is null
-- ;
--
-- -- 4) 空站点 profile 数（维表 marketplace_id 为空串），只吃 ALL/租户事件
-- select count(1) from temp_ad_ai_sig_ops_cal_event_df_site
-- where marketplace_id is null or marketplace_id = ''
-- ;
--
-- -- 5) phase 分布：DURING 应占事件期天数比例；若 DURING 为 0，
-- --    说明 conf 的 start_dt/end_dt 写反了
-- select phase, count(1) n from ad_ai_sig_ops_cal_event_df
-- where ds = '${bizdate}' group by phase
-- ;
-- ============================================================================


-- ============================================================================
-- 消费端改造提示（本文件不含，需与 stage_df/timeline_df 同一批次上线）
-- ============================================================================
-- stage_df 的 temp_ad_ai_sig_ops_cal_stage_df_ev：
--   select tenant_id, profile_id, event_dt, event_id
--   from ad_ai_sig_ops_cal_event_df
--   where ds = '${bizdate}' and is_primary = 1 and phase = 'DURING'
--   ;
--   注意 is_primary 与 phase='DURING' 两个条件缺一不可：
--   is_primary 保证“同日一个事件”，但不保证“是 DURING”——预热期的主事件也是 is_primary=1。
--
-- timeline_df 的 ev 子查询：
--   select tenant_id, profile_id, event_dt, phase
--   from ad_ai_sig_ops_cal_event_df
--   where ds = '${bizdate}' and is_primary = 1
--   ;
--
-- 旧写法的问题（必须同时改掉，否则 is_primary 白加）：
--   timeline_df 用 max(phase) 并注释“DURING > PRE > POST”，
--   但字典序实际是 'DURING' < 'POST' < 'PRE'，max 取到的是 PRE。
--   stage_df 用 max(event_id)，取到的是字典序最大的 ID，不是最重要的事件。
-- ============================================================================
