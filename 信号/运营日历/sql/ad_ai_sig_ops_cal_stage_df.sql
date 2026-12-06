-- ============================================================================
-- 表名  : ad_ai_sig_ops_cal_stage_df
-- 中文名: 商品生命周期与打法阶段日快照（运营日历 · 时间轴上下文）
-- 粒度  : 租户 × 站点profile × 判断对象（快照日一行）；判断对象由配置 target_level 决定：
--         PARENT=父ASIN，ASIN=子ASIN。同一租户只出一层，用 stat_level 区分。
-- 分区  : ds = 快照日期
-- 上游  : fenghuo_db.adv_eva_amzn_order_amt_all_df（总销量/销售额/首次入库日/类目）
--         fenghuo_db.adv_eva_amzn_sku_df（首次开广日）
--         fenghuo_db.ad_ai_sig_ops_cal_stage_conf（租户阶段划分配置，含 target_level / scale_level）
--         ad_ai_sig_ops_cal_event_df（当天是否处于事件阶段）
-- 下游  : ad_ai_sig_ops_cal_timeline_df / 诊断层阈值分档 / 处置层步长
-- 临时表: temp_ad_ai_sig_ops_cal_stage_df_xxx，每次先 drop 再 create（按天调度，前一天的临时表被当天任务自动清理）；
--         同名临时表不分区，并行回填多个 bizdate 会互相覆盖，回填请串行
-- 说明  : 1) 层级由 target_level 决定，取值来自该租户打法分析的“投放粒度”：
--            按父ASIN 投放的租户（子不语）出 PARENT 行；按子ASIN 投放的（森帛、美卓）出 ASIN 行。
--            选 ASIN 后，新品期、开广周、季节、走势、水平全部按子ASIN 算，父ASIN 只作归属列；
--         2) 规模档 scale_level 可单独配：森帛的执行粒度是子ASIN，但规模口径是款/父ASIN，
--            此时 ASIN 行会继承父ASIN 的规模档；
--         3) 所有窗口按租户实际可用历史自适应：
--            as_of_dt = 该租户销量数据最新日期；走势需要 hist_days >= min_trend_days；
--            峰值参照窗口 = min(max_level_weeks, 可用整周数)，不足 min_level_weeks 周则水平不判；
--         4) 事实指标带有效性标记 trend_status / level_conf，使用方必须一起看；
--         5) 成熟期细分用中性名称：MATURE_GROWING / STEADY_HIGH / DECLINING / LOW / STEADY；
--            “季前/季中/季后/过季”只是季节叫法 season_label，仅 season_flag=1 输出；
--         6) 新品期起算基准可配；入库日缺失回退首次开广日；首次开广日被报表起点截断且年龄未达
--            新品期天数时，lifecycle 记 UNKNOWN，不乱判；
--         7) 租户全店级的时间段（平稳期、大促备战）不属于商品阶段，见事件日历配置。
-- ============================================================================

create table if not exists ad_ai_sig_ops_cal_stage_df
(
 stat_date         string comment '快照日期 yyyy-mm-dd'
,tenant_id         string comment '租户ID'
,profile_id        string comment '广告配置ID（站点）'
,stat_level        string comment '判断层级 PARENT=父ASIN / ASIN=子ASIN'
,entity_id         string comment '判断对象ID：stat_level=PARENT 时为父ASIN，=ASIN 时为子ASIN'
,parent_asin       string comment '父ASIN（ASIN 层也填，用于归属与规模档继承）'
,asin              string comment '子ASIN；stat_level=PARENT 时为空'
,cat1              string comment '一级类目'
,cat3              string comment '三级类目'
,title             string comment '标题'
,first_instock_dt  string comment '首次FBA入库日（判断对象粒度）'
,first_ad_dt       string comment '首次开广日（判断对象粒度，首个有花费的广告日）'
,first_ad_censored int    comment '首次开广日是否被报表起点截断 1/0'
,age_days          int    comment '商品年龄（天），按 stage_basis 对应的起算日，截至 stat_date'
,ad_week_no        int    comment '开广第N周（无开广记录为空，最大13）'
,lifecycle         string comment '生命周期 NEW/MATURE/UNKNOWN'
,stage_scheme      string comment '本行采用的阶段划分 BASIC/WEEKLY/TREND/WEEKLY+TREND'
,stage_computed    string comment '阶段 NEW/NEW_W1..13/MATURE/MATURE_GROWING/MATURE_STEADY_HIGH/MATURE_STEADY/MATURE_DECLINING/MATURE_LOW/UNKNOWN'
,season_label      string comment '季节叫法 PRE/PEAK/POST/OFF，仅 season_flag=1 且成熟期细分后有值'
,stage_basis       string comment '新品期起算依据 INSTOCK/FIRST_AD/FIRST_AD_FALLBACK(入库日缺失回退)/NONE'
,conf_source       string comment '配置来源 TENANT_CONF=租户配置行 / DEFAULT=框架默认'
,as_of_dt          string comment '销量窗口的截止日（该租户销量数据最新日期）'
,hist_days         int    comment '该租户销量数据可用历史天数'
,trend_status      string comment '走势有效性 OK/NO_HISTORY(历史不足)/NO_BASE(前4周无销量)/OFF(trend_flag=0)'
,level_conf        string comment '水平可信度 FULL(参照窗口够max周)/SHORT(够min周不够max周)/NONE(不足min周，水平不判)'
,level_weeks_used  int    comment '峰值参照窗口实际周数'
,units_1w          double comment '截至 as_of_dt 近7天销量（件）'
,units_4w          double comment '近28天销量（件）'
,units_prev4w      double comment '前28天销量（件）'
,units_win         double comment '参照窗口内总销量（件）'
,sales_win         double comment '参照窗口内总销售额（本币）'
,trend_ratio       double comment '近4周/前4周 销量比；trend_status<>OK 时为空'
,peak_week_units   double comment '参照窗口内单周销量峰值；level_conf=NONE 时为空'
,level_flag        string comment '所处水平 HIGH/LOW；level_conf=NONE 时为空'
,scale_tier        string comment '规模档 HEAD/WAIST/TAIL，按 scale_level 排名；无法归类时为空'
,season_inferred   string comment '季节推断 WINTER/SUMMER/ALL/UNKNOWN（标题关键词启发式，仅 season_flag=1 有值）'
,is_promo          int    comment '当天是否处于平台大促(PLATFORM_PROMO)期内 1/0'
,event_id          string comment '当天平台大促事件ID'
)
comment '商品生命周期与打法阶段日快照（运营日历-时间轴上下文）'
partitioned by (ds string comment '快照日期')
lifecycle 180
;

-- ---------------------------------------------------------------------------
-- 1. 租户阶段配置：租户行 > 框架默认（不设全租户默认行）
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_stage_df_conf;
create table if not exists temp_ad_ai_sig_ops_cal_stage_df_conf as
select t.tenant_id
      ,coalesce(c.target_level,       'PARENT')   as target_level
      ,coalesce(c.scale_level,        c.target_level, 'PARENT') as scale_level
      ,coalesce(c.new_basis,          'FIRST_AD') as new_basis
      ,coalesce(c.new_days,           90)         as new_days
      ,coalesce(c.new_weekly_flag,    0)          as new_weekly_flag
      ,coalesce(c.trend_flag,         1)          as trend_flag
      ,coalesce(c.season_flag,        0)          as season_flag
      ,coalesce(c.trend_up_th,        1.25)       as trend_up_th
      ,coalesce(c.trend_down_th,      0.8)        as trend_down_th
      ,coalesce(c.high_level_ratio,   0.6)        as high_level_ratio
      ,coalesce(c.min_trend_days,     56)         as min_trend_days
      ,coalesce(c.min_level_weeks,    8)          as min_level_weeks
      ,coalesce(c.max_level_weeks,    26)         as max_level_weeks
      ,if(c.tenant_id is not null, 'TENANT_CONF', 'DEFAULT') as conf_source
from (select distinct tenant_id from fenghuo_db.adv_eva_amzn_order_amt_all_df where ds = '${bizdate}') t
left join (select tenant_id, target_level, scale_level, new_basis, new_days, new_weekly_flag
                 ,trend_flag, season_flag, trend_up_th, trend_down_th, high_level_ratio
                 ,min_trend_days, min_level_weeks, max_level_weeks, valid_from, valid_to
           from fenghuo_db.ad_ai_sig_ops_cal_stage_conf
           where to_date('${bizdate}','yyyymmdd') >= to_date(nvl(valid_from,'1970-01-01'),'yyyy-mm-dd')
             and to_date('${bizdate}','yyyymmdd') <= to_date(nvl(valid_to,'2999-12-31'),'yyyy-mm-dd')) c
  on t.tenant_id = c.tenant_id
;

-- ---------------------------------------------------------------------------
-- 2. 租户×站点的销量数据覆盖：数据起止、可用历史、参照窗口周数、有效性
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_stage_df_cov;
create table if not exists temp_ad_ai_sig_ops_cal_stage_df_cov as
select v.tenant_id, v.profile_id, v.data_start, v.as_of
      ,v.hist_days
      ,cast(least(c.max_level_weeks, floor(v.hist_days / 7)) as int) as level_weeks_used
      ,case when floor(v.hist_days / 7) >= c.max_level_weeks then 'FULL'
            when floor(v.hist_days / 7) >= c.min_level_weeks then 'SHORT'
            else 'NONE' end as level_conf
      ,if(v.hist_days >= c.min_trend_days, 1, 0) as trend_ok
from (
    select tenant_id, profile_id
          ,min(to_date(to_char(purchase_date,'yyyy-mm-dd'),'yyyy-mm-dd')) as data_start
          ,least(max(to_date(to_char(purchase_date,'yyyy-mm-dd'),'yyyy-mm-dd')), to_date('${bizdate}','yyyymmdd')) as as_of
          ,datediff(least(max(to_date(to_char(purchase_date,'yyyy-mm-dd'),'yyyy-mm-dd')), to_date('${bizdate}','yyyymmdd'))
                   ,min(to_date(to_char(purchase_date,'yyyy-mm-dd'),'yyyy-mm-dd')), 'dd') + 1 as hist_days
    from fenghuo_db.adv_eva_amzn_order_amt_all_df
    where ds = '${bizdate}'
    group by tenant_id, profile_id
) v
join temp_ad_ai_sig_ops_cal_stage_df_conf c on v.tenant_id = c.tenant_id
;

-- ---------------------------------------------------------------------------
-- 3. 销量日汇总：按配置层级取一个粒度（PARENT 或 ASIN），同一租户只出一种行
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_stage_df_sales_day;
create table if not exists temp_ad_ai_sig_ops_cal_stage_df_sales_day as
select o.tenant_id, o.profile_id, c.target_level as stat_level
      ,o.entity_id, o.parent_asin, o.asin, o.d
      ,o.units, o.sales, o.first_instock_dt, o.cat1, o.cat3, o.title
from (
    -- 父ASIN 层
    select tenant_id, profile_id, parent_asin as entity_id, parent_asin, cast(null as string) as asin
          ,to_date(to_char(purchase_date,'yyyy-mm-dd'), 'yyyy-mm-dd') as d
          ,sum(tol_order_quantity)        as units
          ,sum(tol_sale_amount)           as sales
          ,min(fba_first_instock_date)    as first_instock_dt
          ,max(pasin_category_one_name)   as cat1
          ,max(pasin_category_three_name) as cat3
          ,max(title)                     as title
    from fenghuo_db.adv_eva_amzn_order_amt_all_df
    where ds = '${bizdate}'
      and purchase_date >= dateadd(to_date('${bizdate}','yyyymmdd'), -210, 'dd')
      and purchase_date <= to_date('${bizdate}','yyyymmdd')
      and parent_asin is not null and parent_asin <> ''
    group by tenant_id, profile_id, parent_asin, to_date(to_char(purchase_date,'yyyy-mm-dd'), 'yyyy-mm-dd')
    union all
    -- 子ASIN 层
    select tenant_id, profile_id, asin as entity_id, max(parent_asin) as parent_asin, asin
          ,to_date(to_char(purchase_date,'yyyy-mm-dd'), 'yyyy-mm-dd') as d
          ,sum(tol_order_quantity)        as units
          ,sum(tol_sale_amount)           as sales
          ,min(fba_first_instock_date)    as first_instock_dt
          ,max(pasin_category_one_name)   as cat1
          ,max(pasin_category_three_name) as cat3
          ,max(title)                     as title
    from fenghuo_db.adv_eva_amzn_order_amt_all_df
    where ds = '${bizdate}'
      and purchase_date >= dateadd(to_date('${bizdate}','yyyymmdd'), -210, 'dd')
      and purchase_date <= to_date('${bizdate}','yyyymmdd')
      and asin is not null and asin <> ''
    group by tenant_id, profile_id, asin, to_date(to_char(purchase_date,'yyyy-mm-dd'), 'yyyy-mm-dd')
) o
join temp_ad_ai_sig_ops_cal_stage_df_conf c
  on  o.tenant_id = c.tenant_id
 and c.target_level = case when o.asin is null then 'PARENT' else 'ASIN' end
;

-- ---------------------------------------------------------------------------
-- 4. 判断对象粒度的窗口指标
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_stage_df_agg;
create table if not exists temp_ad_ai_sig_ops_cal_stage_df_agg as
select s.tenant_id, s.profile_id, s.stat_level, s.entity_id, s.parent_asin
      ,max(s.cat1) as cat1, max(s.cat3) as cat3, max(s.title) as title
      ,min(s.first_instock_dt) as first_instock_dt
      ,sum(case when s.d >  dateadd(cv.as_of,  -7, 'dd') then s.units end) as units_1w
      ,sum(case when s.d >  dateadd(cv.as_of, -28, 'dd') then s.units end) as units_4w
      ,sum(case when s.d >  dateadd(cv.as_of, -56, 'dd')
                 and s.d <= dateadd(cv.as_of, -28, 'dd') then s.units end) as units_prev4w
      ,sum(case when s.d >  dateadd(cv.as_of, -7 * cv.level_weeks_used, 'dd') then s.units end) as units_win
      ,sum(case when s.d >  dateadd(cv.as_of, -7 * cv.level_weeks_used, 'dd') then s.sales else 0 end) as sales_win
from temp_ad_ai_sig_ops_cal_stage_df_sales_day s
join temp_ad_ai_sig_ops_cal_stage_df_cov cv
  on s.tenant_id = cv.tenant_id and s.profile_id = cv.profile_id
where s.d <= cv.as_of
group by s.tenant_id, s.profile_id, s.stat_level, s.entity_id, s.parent_asin
;

-- ---------------------------------------------------------------------------
-- 5. 父ASIN 层的窗口销售额与排名（供 scale_level=PARENT 时使用）
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_stage_df_parent_rank;
create table if not exists temp_ad_ai_sig_ops_cal_stage_df_parent_rank as
select tenant_id, profile_id, parent_asin
      ,rank() over (partition by tenant_id, profile_id order by sales_win desc) as sales_rank
from (
    select o.tenant_id, o.profile_id, o.parent_asin
          ,sum(case when o.d > dateadd(cv.as_of, -7 * cv.level_weeks_used, 'dd') then o.sales else 0 end) as sales_win
    from (
        select tenant_id, profile_id, parent_asin
              ,to_date(to_char(purchase_date,'yyyy-mm-dd'), 'yyyy-mm-dd') as d
              ,sum(tol_sale_amount) as sales
        from fenghuo_db.adv_eva_amzn_order_amt_all_df
        where ds = '${bizdate}'
          and parent_asin is not null and parent_asin <> ''
        group by tenant_id, profile_id, parent_asin, to_date(to_char(purchase_date,'yyyy-mm-dd'), 'yyyy-mm-dd')
    ) o
    join temp_ad_ai_sig_ops_cal_stage_df_cov cv
      on o.tenant_id = cv.tenant_id and o.profile_id = cv.profile_id
    where o.d <= cv.as_of
    group by o.tenant_id, o.profile_id, o.parent_asin
) p
;

-- ---------------------------------------------------------------------------
-- 6. 判断对象自身上一层的排名（供 scale_level=ASIN 时使用）
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_stage_df_entity_rank;
create table if not exists temp_ad_ai_sig_ops_cal_stage_df_entity_rank as
select tenant_id, profile_id, stat_level, entity_id
      ,rank() over (partition by tenant_id, profile_id, stat_level order by sales_win desc) as sales_rank
from temp_ad_ai_sig_ops_cal_stage_df_agg
;

-- ---------------------------------------------------------------------------
-- 7. 参照窗口内单周销量峰值（以 as_of 为终点倒推的 7 天桶）
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_stage_df_peak;
create table if not exists temp_ad_ai_sig_ops_cal_stage_df_peak as
select tenant_id, profile_id, stat_level, entity_id, max(wk_units) as peak_week_units
from (
    select s.tenant_id, s.profile_id, s.stat_level, s.entity_id
          ,floor(datediff(cv.as_of, s.d, 'dd') / 7) as wk
          ,sum(s.units) as wk_units
    from temp_ad_ai_sig_ops_cal_stage_df_sales_day s
    join temp_ad_ai_sig_ops_cal_stage_df_cov cv
      on s.tenant_id = cv.tenant_id and s.profile_id = cv.profile_id
    where s.d <= cv.as_of
      and floor(datediff(cv.as_of, s.d, 'dd') / 7) < cv.level_weeks_used
    group by s.tenant_id, s.profile_id, s.stat_level, s.entity_id, floor(datediff(cv.as_of, s.d, 'dd') / 7)
) w
group by tenant_id, profile_id, stat_level, entity_id
;

-- ---------------------------------------------------------------------------
-- 8. 首次开广日（判断对象粒度）与被截断标记
-- ---------------------------------------------------------------------------
-- 注意：adv_eva_amzn_sku_df.parent_asin 在所有分区都是空的（实测 3 个分区各 11.7 亿行，非空 0 行），
-- 父ASIN 层的首次开广日不能直接用它，改为：子ASIN 首次开广日 → 经父子映射表归并到父ASIN 取最早。
-- 映射 = sku 表自带的站点 market_place_code（即 marketplace_id，与站点维表在 2,745 个 profile 上 100% 一致）
--        + open_dw.dwd_itm_sku_amazon_asin_to_parent_df(marketplace_id,asin→parent_asin)。
-- 实测映射表 (marketplace_id,asin) 唯一、与订单表自带父ASIN 在 270 万对上 100% 一致；
-- 有花费的子ASIN 中 92.1% 能映射；其余约 7.9% 绝大部分属于不在站点维表的 607 个 profile，
-- 这些 profile 在 sku 表里 market_place_code 也为空，站点信息不存在，无法映射，父ASIN 为空、不参与父层。
drop table if exists temp_ad_ai_sig_ops_cal_stage_df_asin_first;
create table if not exists temp_ad_ai_sig_ops_cal_stage_df_asin_first as
select tenant_id, profile_id, asin, min(report_date) as first_ad_dt
      ,max(market_place_code) as marketplace_id
from fenghuo_db.adv_eva_amzn_sku_df
where ds = '${bizdate}'
  and cost > 0 and asin is not null and asin <> ''
group by tenant_id, profile_id, asin
;

drop table if exists temp_ad_ai_sig_ops_cal_stage_df_asin_parent;
create table if not exists temp_ad_ai_sig_ops_cal_stage_df_asin_parent as
select a.tenant_id, a.profile_id, m.parent_asin, min(a.first_ad_dt) as first_ad_dt
from temp_ad_ai_sig_ops_cal_stage_df_asin_first a
join (select marketplace_id, asin, parent_asin
      from open_dw.dwd_itm_sku_amazon_asin_to_parent_df
      where ds = max_pt('open_dw.dwd_itm_sku_amazon_asin_to_parent_df')
        and parent_asin is not null and parent_asin <> '') m
  on m.marketplace_id = a.marketplace_id and m.asin = a.asin
group by a.tenant_id, a.profile_id, m.parent_asin
;

drop table if exists temp_ad_ai_sig_ops_cal_stage_df_first_ad;
create table if not exists temp_ad_ai_sig_ops_cal_stage_df_first_ad as
select f.tenant_id, f.profile_id, f.stat_level, f.entity_id, f.first_ad_dt
      ,if(f.first_ad_dt <= s.data_start, 1, 0) as first_ad_censored
from (
    select tenant_id, profile_id, 'PARENT' as stat_level, parent_asin as entity_id, first_ad_dt
    from temp_ad_ai_sig_ops_cal_stage_df_asin_parent
    union all
    select tenant_id, profile_id, 'ASIN' as stat_level, asin as entity_id, first_ad_dt
    from temp_ad_ai_sig_ops_cal_stage_df_asin_first
) f
join temp_ad_ai_sig_ops_cal_stage_df_conf c
  on f.tenant_id = c.tenant_id and f.stat_level = c.target_level
join (
    select tenant_id, profile_id, min(report_date) as data_start
    from fenghuo_db.adv_eva_amzn_sku_df
    where ds = '${bizdate}'
    group by tenant_id, profile_id
) s
  on f.tenant_id = s.tenant_id and f.profile_id = s.profile_id
;

-- ---------------------------------------------------------------------------
-- 9. 当天所处的平台大促（同一天多个大促取系数最大者）
--    is_promo 只代表平台大促（event_type=PLATFORM_PROMO）进入 DURING。不能直接用 event_df.is_primary：
--    主事件按 priority 选，租户事件(TENANT_NODE/TENANT_PHASE)的 priority 可能高于大促，
--    会把大促日的 is_promo 误判成 0；TENANT_PHASE（如整季平稳期）也不应使 is_promo 长期为 1。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_stage_df_ev;
create table if not exists temp_ad_ai_sig_ops_cal_stage_df_ev as
select tenant_id, profile_id, event_dt, event_id
from (
    select tenant_id, profile_id, event_dt, event_id
          ,row_number() over (partition by tenant_id, profile_id, event_dt order by coef desc, event_id) as rn
    from ad_ai_sig_ops_cal_event_df
    where ds = '${bizdate}'
      and phase = 'DURING'
      and event_type = 'PLATFORM_PROMO'
) t
where rn = 1
;

-- ---------------------------------------------------------------------------
-- 10. 合并：配置、覆盖、销量指标、开广日、规模档；确定起算日
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_stage_df_age;
create table if not exists temp_ad_ai_sig_ops_cal_stage_df_age as
select a.tenant_id, a.profile_id, a.stat_level, a.entity_id, a.parent_asin
      ,a.cat1, a.cat3, a.title, a.first_instock_dt
      ,a.units_1w, a.units_4w, a.units_prev4w, a.units_win, a.sales_win
      ,f.first_ad_dt, nvl(f.first_ad_censored, 0) as first_ad_censored
      ,cv.as_of, cv.hist_days, cv.level_weeks_used, cv.level_conf
      ,if(cv.level_conf = 'NONE', null, pk.peak_week_units) as peak_week_units
      ,c.new_basis, c.new_days, c.new_weekly_flag, c.trend_flag, c.season_flag
      ,c.trend_up_th, c.trend_down_th, c.high_level_ratio, c.conf_source
      ,c.scale_level
      ,case when c.trend_flag = 0 then 'OFF'
            when cv.trend_ok = 0 then 'NO_HISTORY'
            when nvl(a.units_prev4w, 0) <= 0 then 'NO_BASE'
            else 'OK' end as trend_status
      ,case when c.new_basis = 'INSTOCK' and a.first_instock_dt is not null then 'INSTOCK'
            when c.new_basis = 'INSTOCK' and f.first_ad_dt is not null      then 'FIRST_AD_FALLBACK'
            when c.new_basis = 'FIRST_AD' and f.first_ad_dt is not null     then 'FIRST_AD'
            else 'NONE' end as stage_basis
      ,case when c.new_basis = 'INSTOCK' and a.first_instock_dt is not null then a.first_instock_dt
            else f.first_ad_dt end as base_dt
      ,case when c.scale_level = 'ASIN' then er.sales_rank else pr.sales_rank end as scale_rank
from temp_ad_ai_sig_ops_cal_stage_df_agg a
join temp_ad_ai_sig_ops_cal_stage_df_conf c on a.tenant_id = c.tenant_id
join temp_ad_ai_sig_ops_cal_stage_df_cov  cv on a.tenant_id = cv.tenant_id and a.profile_id = cv.profile_id
left join temp_ad_ai_sig_ops_cal_stage_df_first_ad f
  on a.tenant_id = f.tenant_id and a.profile_id = f.profile_id
 and a.stat_level = f.stat_level and a.entity_id = f.entity_id
left join temp_ad_ai_sig_ops_cal_stage_df_peak pk
  on a.tenant_id = pk.tenant_id and a.profile_id = pk.profile_id
 and a.stat_level = pk.stat_level and a.entity_id = pk.entity_id
left join temp_ad_ai_sig_ops_cal_stage_df_entity_rank er
  on a.tenant_id = er.tenant_id and a.profile_id = er.profile_id
 and a.stat_level = er.stat_level and a.entity_id = er.entity_id
left join temp_ad_ai_sig_ops_cal_stage_df_parent_rank pr
  on a.tenant_id = pr.tenant_id and a.profile_id = pr.profile_id and a.parent_asin = pr.parent_asin
;

-- ---------------------------------------------------------------------------
-- 11. 生命周期与水平、走势分类
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_stage_df_cls;
create table if not exists temp_ad_ai_sig_ops_cal_stage_df_cls as
select a.tenant_id, a.profile_id, a.stat_level, a.entity_id, a.parent_asin
      ,a.cat1, a.cat3, a.title, a.first_instock_dt
      ,a.units_1w, a.units_4w, a.units_prev4w, a.units_win, a.sales_win
      ,a.first_ad_dt, a.first_ad_censored, a.as_of, a.hist_days, a.level_weeks_used, a.level_conf
      ,a.peak_week_units, a.new_basis, a.new_days, a.new_weekly_flag, a.trend_flag, a.season_flag
      ,a.trend_up_th, a.trend_down_th, a.high_level_ratio, a.conf_source, a.scale_level
      ,a.trend_status, a.stage_basis, a.base_dt, a.scale_rank
      ,case when a.base_dt is null then null
            else datediff(to_date('${bizdate}','yyyymmdd'), a.base_dt, 'dd') end as age_days
      ,case when a.base_dt is null then 'UNKNOWN'
            when datediff(to_date('${bizdate}','yyyymmdd'), a.base_dt, 'dd') >= a.new_days then 'MATURE'
            when a.first_ad_censored = 1 and a.stage_basis <> 'INSTOCK' then 'UNKNOWN'
            else 'NEW' end as lifecycle
      ,case when a.level_conf = 'NONE' then null
            when a.units_1w >= a.high_level_ratio * nvl(a.peak_week_units, 0) then 'HIGH'
            else 'LOW' end as level_flag
      ,case when a.trend_status <> 'OK' then null
            else a.units_4w / a.units_prev4w end as trend_ratio
from temp_ad_ai_sig_ops_cal_stage_df_age a
;

-- ---------------------------------------------------------------------------
-- 12. 写入当天分区
-- ---------------------------------------------------------------------------
insert overwrite table ad_ai_sig_ops_cal_stage_df partition (ds = '${bizdate}')
select
    to_char(to_date('${bizdate}','yyyymmdd'), 'yyyy-mm-dd')                         as stat_date
   ,x.tenant_id, x.profile_id, x.stat_level, x.entity_id, x.parent_asin
   ,case when x.stat_level = 'ASIN' then x.entity_id end                             as asin
   ,x.cat1, x.cat3, x.title
   ,to_char(x.first_instock_dt, 'yyyy-mm-dd')                                       as first_instock_dt
   ,to_char(x.first_ad_dt, 'yyyy-mm-dd')                                            as first_ad_dt
   ,cast(x.first_ad_censored as int)                                                as first_ad_censored
   ,cast(x.age_days as int)                                                         as age_days
   ,case when x.first_ad_dt is not null
          then cast(least(floor(datediff(to_date('${bizdate}','yyyymmdd'), x.first_ad_dt, 'dd') / 7) + 1, 13) as int) end as ad_week_no
   ,x.lifecycle
   ,case when x.new_weekly_flag = 1 and x.trend_flag = 1 then 'WEEKLY+TREND'
         when x.new_weekly_flag = 1 then 'WEEKLY'
         when x.trend_flag = 1      then 'TREND'
         else 'BASIC' end                                                           as stage_scheme
   ,case when x.lifecycle = 'UNKNOWN' then 'UNKNOWN'
         when x.lifecycle = 'NEW' and x.new_weekly_flag = 1
              then concat('NEW_W', cast(least(greatest(floor(x.age_days / 7) + 1, 1), 13) as string))
         when x.lifecycle = 'NEW' then 'NEW'
         when x.trend_status <> 'OK' then 'MATURE'
         when x.trend_ratio > x.trend_up_th then 'MATURE_GROWING'
         when x.trend_ratio < x.trend_down_th
              then case when x.level_flag = 'LOW' then 'MATURE_LOW' else 'MATURE_DECLINING' end
         else case when x.level_flag = 'HIGH' then 'MATURE_STEADY_HIGH'
                   when x.level_flag = 'LOW'  then 'MATURE_LOW'
                   else 'MATURE_STEADY' end
         end                                                                        as stage_computed
   ,case when x.season_flag = 0 or x.lifecycle <> 'MATURE' or x.trend_status <> 'OK' then null
         when x.trend_ratio > x.trend_up_th then 'PRE'
         when x.trend_ratio < x.trend_down_th
              then case when x.level_flag = 'LOW' then 'OFF' else 'POST' end
         else case when x.level_flag = 'HIGH' then 'PEAK'
                   when x.level_flag = 'LOW'  then 'OFF'
                   else null end
         end                                                                        as season_label
   ,x.stage_basis
   ,x.conf_source
   ,to_char(x.as_of, 'yyyy-mm-dd')                                                  as as_of_dt
   ,cast(x.hist_days as int)                                                        as hist_days
   ,x.trend_status
   ,x.level_conf
   ,cast(x.level_weeks_used as int)                                                 as level_weeks_used
   ,cast(x.units_1w as double)                                                      as units_1w
   ,cast(x.units_4w as double)                                                      as units_4w
   ,cast(x.units_prev4w as double)                                                  as units_prev4w
   ,cast(x.units_win as double)                                                     as units_win
   ,cast(x.sales_win as double)                                                     as sales_win
   ,cast(x.trend_ratio as double)                                                   as trend_ratio
   ,cast(x.peak_week_units as double)                                               as peak_week_units
   ,x.level_flag
   ,case when x.scale_rank is null then null
         when x.scale_rank <= 20 then 'HEAD'
         when x.scale_rank <= 100 then 'WAIST'
         else 'TAIL' end                                                            as scale_tier
   ,case when x.season_flag = 0 then null
         when lower(nvl(x.title,'')) rlike '(winter|coat|jacket|sweater|cardigan|down|fleece|thermal)' then 'WINTER'
         when lower(nvl(x.title,'')) rlike '(summer|dress|swim|bikini|shorts|sandal|tank)'                then 'SUMMER'
         when nvl(x.title,'') = '' then 'UNKNOWN'
         else 'ALL' end                                                             as season_inferred
   ,cast(if(ev.event_id is null, 0, 1) as int)                                      as is_promo
   ,ev.event_id
from temp_ad_ai_sig_ops_cal_stage_df_cls x
left join temp_ad_ai_sig_ops_cal_stage_df_ev ev
  on  ev.tenant_id = x.tenant_id
 and ev.profile_id = x.profile_id
 and ev.event_dt = to_char(to_date('${bizdate}','yyyymmdd'), 'yyyy-mm-dd')
;
