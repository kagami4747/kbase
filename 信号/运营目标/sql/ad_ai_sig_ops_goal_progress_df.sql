-- ============================================================================
-- 表名  : ad_ai_sig_ops_goal_progress_df
-- 中文名: 运营目标-目标进度（ASIN × 指标，长表）
-- 粒度  : tenant_id × asin × 指标 × 天；只在运营填了对应目标时才有行（ACOS 行：填了目标 ACOS 或 ACOS 上限之一即有）
-- 分区  : ds = 日期（和 ad_ai_sig_ops_goal_asin_df 同一个 bizdate），保留 730 天，不回刷历史分区
-- 定位  : "实际值 vs 运营目标"的 ASIN 级进度，只产出事实和偏差，不判断好坏、不触发诊断、不改变处置倾向。
--         供运营后台/小织展示、Agent 路径作软目标上下文；确定性处置流程不读。信号层 S2-6，可与 S3 并行。
--
-- 指标（direction 为好坏方向）:
--   ACOS LOWER 广告花费÷广告销售额；目标取 target_acos，没填则 status=NO_TARGET；另带 limit_value=acos_cap、over_limit（只展示）
--   TACOS LOWER 广告花费÷总销售额（含自然单）   CVR HIGHER 广告订单数÷广告点击
--   AD_SPEND AROUND 日均广告花费，超花/欠花两侧都标   AD_ORDERS HIGHER 日均广告订单数   TOTAL_ORDERS HIGHER 日均总订单数（含自然单）
-- 状态 status（只描述偏离方向）:
--   ABOVE/BELOW 偏离超过容差；ON_TARGET 容差内；NO_DATA 分母为 0；NO_TARGET 仅 ACOS 只设了上限；INSUFFICIENT 窗口天数不足
-- 窗口: 终点 = bizdate - 2 天（避开归因延迟，内联计算，不单设调度参数；2 对应 attr_lag_days 默认值，
--       若该值在别处调整，本表需手动同步）；起点 = max(终点往前 7 天, valid_from)；日均用日历天数做分母
-- 参数: 窗口天数 7、最少有效天数 3、偏离容差 0.1 直接写死在 SQL 里，不走调度参数、不接 kb_param（现无跨租户差异化需求；
--       需要可配置时再接入 ads_sig_param_eff，参照信号层 S0 的解析方式）
-- 调度参数：只需要 bizdate 一个
--
-- ★ 真实数据源（2026-12-09 核实，替换早期误用的信号层占位表名 dwd_ad_obj_perf_di / dws_asin_sales_di，
--   那两个名字出自《广告策略引擎-信号层工程实践方案》，文档本身标注"均为占位"，数仓里并不存在）:
--   - 广告表现 ← fenghuo_db.adv_eva_amzn_sku_df（子ASIN粒度，日报表，全量快照：最新分区内部按 report_date
--     含全部历史，不是只有近几天；本任务只读最新一个 ds 分区，用 report_date 做窗口过滤，不逐 ds 扫描）。
--     这 7 个 AI智投租户里该表的 parent_asin 字段 100% 为空，不能直接按父ASIN聚合，须经下方父子映射卷到父ASIN。
--     口径取 advertising_type='商品推广'（SP）；order_cnt 是订单数，order_quantity 是销售件数，两者不同，
--     本表统一用 order_cnt（订单数）。
--   - 总销量/总销售额 ← fenghuo_db.adv_eva_amzn_order_amt_all_df（含自然单，自带 parent_asin，同样最新分区
--     内部 purchase_date 含全部历史）。tol_order_cnt 是订单数、tol_order_quantity 是销售件数；
--     TOTAL_ORDERS 用 tol_order_cnt，解决了早期"暂按 units 计"的口径待确认项。
--   - 父子ASIN映射依赖站点：同一子ASIN在不同站点可能对应不同父ASIN（实测 7 个租户范围内 118,480 个子ASIN
--     存在歧义，加站点后歧义清零），所以必须先用 ad_ai_sig_ops_goal_asin_df.profile_id 解析出
--     marketplace_id，映射和广告表现都按 (tenant_id, 站点) 精确匹配，不按 (tenant_id, asin) 兜底。
--   - profile_id 解析不出站点（站点维表当天缺该 profile）的 ASIN，各步聚合都左连接不上，
--     实际值为空 → NO_DATA，不是本任务的错误，是真实的数据缺口。
-- ============================================================================

create table if not exists ad_ai_sig_ops_goal_progress_df
(
 tenant_id      string comment '租户ID'
,asin           string comment 'ASIN（随 ad_ai_sig_ops_goal_asin_df 继承，现阶段为父 ASIN）'
,metric         string comment '指标 ACOS/TACOS/CVR/AD_SPEND/AD_ORDERS/TOTAL_ORDERS'
,direction      string comment '指标方向 LOWER 越低越好/HIGHER 越高越好/AROUND 贴近目标'
,target_value   double comment '运营填写的目标值；ACOS 行只设了上限时为空'
,actual_value   double comment '窗口内实际值；分母为 0 或解析不出站点时为空'
,ratio          double comment '实际值 ÷ 目标值，1 表示正好达成'
,status         string comment 'ABOVE/BELOW/ON_TARGET/NO_DATA/INSUFFICIENT/NO_TARGET，只描述偏离方向，不判断好坏'
,limit_value    double comment '上限，仅 ACOS 行有值（acos_cap），其他指标为空'
,over_limit     int    comment '实际值是否超过上限 1/0，仅 ACOS 行且设了上限时有值'
,window_start   string comment '进度窗口起点 yyyymmdd'
,window_end     string comment '进度窗口终点 yyyymmdd'
,window_days    int    comment '窗口日历天数'
)
comment '运营目标-目标进度（信号层 S2-6 产出，只供展示和 Agent 上下文，不进入诊断和确定性处置）'
partitioned by (ds string comment '生效日期')
lifecycle 730
;


-- ---------------------------------------------------------------------------
-- 1. 有进度目标的 ASIN 解析出站点（marketplace_id）
--    站点维表按"店铺使用人"展开成多行，先去重；profile_id 解析不出站点时 marketplace_id 为空，
--    下游各步左连接匹配不到，该 ASIN 的所有指标最终都是 NO_DATA。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_goal_progress_df_site;
create table if not exists temp_ad_ai_sig_ops_goal_progress_df_site as
select  distinct tenant_id, profile_id, marketplace_id
from    open_dw.dim_sit_shp_amazon_seller_sites_store_manager_df
where   ds = '${bizdate}'
;

drop table if exists temp_ad_ai_sig_ops_goal_progress_df_mkt;
create table if not exists temp_ad_ai_sig_ops_goal_progress_df_mkt as
select  g.tenant_id, g.asin, s.marketplace_id,
        g.target_acos, g.acos_cap, g.target_tacos, g.target_cvr,
        g.target_ad_spend, g.target_ad_orders, g.target_total_orders, g.valid_from
from (
        select  tenant_id, asin, profile_id, target_acos, acos_cap, target_tacos, target_cvr,
                target_ad_spend, target_ad_orders, target_total_orders, valid_from
        from    fenghuo_db.ad_ai_sig_ops_goal_asin_df
        where   ds = '${bizdate}'
          and  (target_acos is not null or acos_cap is not null or target_tacos is not null or target_cvr is not null
                or target_ad_spend is not null or target_ad_orders is not null or target_total_orders is not null)
     ) g
left join temp_ad_ai_sig_ops_goal_progress_df_site s
  on    s.tenant_id = g.tenant_id and s.profile_id = g.profile_id
;


-- ---------------------------------------------------------------------------
-- 2. 每个 ASIN 的进度窗口
--    起点取"往前 7 天"和"目标生效日 valid_from"中较晚的，窗口天数用日历天数（起点晚于终点时为 0）。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_goal_progress_df_win;
create table if not exists temp_ad_ai_sig_ops_goal_progress_df_win as
select  tenant_id, asin, marketplace_id,
        target_acos, acos_cap, target_tacos, target_cvr, target_ad_spend, target_ad_orders, target_total_orders,
        window_start, (to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -2, 'dd'), 'yyyymmdd')) as window_end,
        greatest(datediff(to_date((to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -2, 'dd'), 'yyyymmdd')),'yyyymmdd'), to_date(window_start,'yyyymmdd'), 'dd') + 1, 0) as window_days
from (
        select  tenant_id, asin, marketplace_id,
                target_acos, acos_cap, target_tacos, target_cvr, target_ad_spend, target_ad_orders, target_total_orders,
                greatest(
                    to_char(dateadd(to_date((to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -2, 'dd'), 'yyyymmdd')),'yyyymmdd'), -(7 - 1), 'dd'), 'yyyymmdd'),
                    nvl(to_char(to_date(valid_from,'yyyy-mm-dd'), 'yyyymmdd'), '19700101')
                ) as window_start
        from    temp_ad_ai_sig_ops_goal_progress_df_mkt
     ) t
;


-- ---------------------------------------------------------------------------
-- 3. 父子ASIN映射（按站点，仅限本批需要的父ASIN，来自 order_amt_all 当前归属）
--    这 7 个租户在 adv_eva_amzn_sku_df 里 parent_asin 100% 为空，广告表现只能先映射到父ASIN。
--    用当前映射（不是时点映射）：和 ad_ai_sig_ops_goal_asin_df 本身"当前生效设定"的口径一致。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_goal_progress_df_cmap;
create table if not exists temp_ad_ai_sig_ops_goal_progress_df_cmap as
select  m.tenant_id, m.child_asin, m.market_place_id, m.parent_asin
from (
        select  tenant_id, asin as child_asin, market_place_id, max(parent_asin) as parent_asin
        from    fenghuo_db.adv_eva_amzn_order_amt_all_df
        where   ds = '${bizdate}'
          and   parent_asin is not null and parent_asin <> ''
        group by tenant_id, asin, market_place_id
     ) m
inner join (select distinct tenant_id, asin, marketplace_id from temp_ad_ai_sig_ops_goal_progress_df_win) w
  on    w.tenant_id = m.tenant_id and w.asin = m.parent_asin and w.marketplace_id = m.market_place_id
;


-- ---------------------------------------------------------------------------
-- 4. 窗口内的广告表现（花费、点击、订单数、广告销售额），经父子映射卷到父ASIN
--    只读最新一个 ds 分区，窗口过滤走 report_date（DATETIME，须 to_char 转换），不逐 ds 扫描。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_goal_progress_df_ad;
create table if not exists temp_ad_ai_sig_ops_goal_progress_df_ad as
select  w.tenant_id, w.asin, w.marketplace_id,
        sum(k.cost) as cost, sum(k.clicks) as clicks, sum(k.order_cnt) as orders, sum(k.sale_amt) as ad_sales
from    temp_ad_ai_sig_ops_goal_progress_df_win w
inner join temp_ad_ai_sig_ops_goal_progress_df_cmap c
  on    c.tenant_id = w.tenant_id and c.parent_asin = w.asin and c.market_place_id = w.marketplace_id
inner join fenghuo_db.adv_eva_amzn_sku_df k
  on    k.tenant_id = c.tenant_id and k.asin = c.child_asin and k.market_place_code = c.market_place_id
where   k.ds = '${bizdate}'
  and   k.advertising_type = '商品推广'
  and   to_char(k.report_date,'yyyy-mm-dd') >= to_char(to_date(w.window_start,'yyyymmdd'),'yyyy-mm-dd')
  and   to_char(k.report_date,'yyyy-mm-dd') <= to_char(to_date(w.window_end,'yyyymmdd'),'yyyy-mm-dd')
group by w.tenant_id, w.asin, w.marketplace_id
;


-- ---------------------------------------------------------------------------
-- 5. 窗口内的总销量和总销售额（含自然单），父ASIN 字段直接可用，按站点匹配，不需要再经映射表
--    只读最新一个 ds 分区，窗口过滤走 purchase_date（DATETIME，须 to_char 转换）。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_goal_progress_df_sales;
create table if not exists temp_ad_ai_sig_ops_goal_progress_df_sales as
select  w.tenant_id, w.asin, w.marketplace_id,
        sum(o.tol_sale_amount) as total_sales, sum(o.tol_order_cnt) as total_order_cnt
from    temp_ad_ai_sig_ops_goal_progress_df_win w
inner join fenghuo_db.adv_eva_amzn_order_amt_all_df o
  on    o.tenant_id = w.tenant_id and o.parent_asin = w.asin and o.market_place_id = w.marketplace_id
where   o.ds = '${bizdate}'
  and   to_char(o.purchase_date,'yyyy-mm-dd') >= to_char(to_date(w.window_start,'yyyymmdd'),'yyyy-mm-dd')
  and   to_char(o.purchase_date,'yyyy-mm-dd') <= to_char(to_date(w.window_end,'yyyymmdd'),'yyyy-mm-dd')
group by w.tenant_id, w.asin, w.marketplace_id
;


-- ---------------------------------------------------------------------------
-- 6. 实际值：窗口 × 广告表现 × 总销售
--    左连接：窗口内没有广告、解析不出站点的 ASIN 也要有行；比率类分母为 0 时为空，不当 0 处理。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_goal_progress_df_act;
create table if not exists temp_ad_ai_sig_ops_goal_progress_df_act as
select  w.tenant_id, w.asin,
        w.target_acos, w.acos_cap, w.target_tacos, w.target_cvr, w.target_ad_spend, w.target_ad_orders, w.target_total_orders,
        w.window_start, w.window_end, w.window_days,
        cast(a.cost   / nullif(a.ad_sales, 0)    as double) as acos_actual,
        cast(a.cost   / nullif(s.total_sales, 0) as double) as tacos_actual,
        cast(a.orders / nullif(a.clicks, 0)      as double) as cvr_actual,
        cast(nvl(a.cost,   0) / nullif(w.window_days, 0) as double) as ad_spend_daily,
        cast(nvl(a.orders, 0) / nullif(w.window_days, 0) as double) as ad_orders_daily,
        cast(nvl(s.total_order_cnt, 0) / nullif(w.window_days, 0) as double) as total_orders_daily
from    temp_ad_ai_sig_ops_goal_progress_df_win w
left join temp_ad_ai_sig_ops_goal_progress_df_ad    a on a.tenant_id = w.tenant_id and a.asin = w.asin and a.marketplace_id = w.marketplace_id
left join temp_ad_ai_sig_ops_goal_progress_df_sales s on s.tenant_id = w.tenant_id and s.asin = w.asin and s.marketplace_id = w.marketplace_id
;


-- ---------------------------------------------------------------------------
-- 7. 展开成长表写入分区
--    状态判断顺序：NO_TARGET → INSUFFICIENT → NO_DATA → ABOVE/BELOW → ON_TARGET
-- ---------------------------------------------------------------------------
insert overwrite table ad_ai_sig_ops_goal_progress_df partition (ds = '${bizdate}')
select tenant_id, asin, 'ACOS' as metric, 'LOWER' as direction,
       target_acos as target_value, acos_actual as actual_value,
       acos_actual / target_acos as ratio,
       case when target_acos is null                                         then 'NO_TARGET'
            when window_days < 3                     then 'INSUFFICIENT'
            when acos_actual is null                                         then 'NO_DATA'
            when acos_actual > target_acos * (1 + 0.1)      then 'ABOVE'
            when acos_actual < target_acos * (1 - 0.1)      then 'BELOW'
            else 'ON_TARGET' end as status,
       acos_cap as limit_value,
       case when acos_cap is not null and acos_actual is not null
            then if(acos_actual > acos_cap, 1, 0) end as over_limit,
       window_start, window_end, window_days
from   temp_ad_ai_sig_ops_goal_progress_df_act
where  target_acos is not null or acos_cap is not null

union all
select tenant_id, asin, 'TACOS', 'LOWER', target_tacos, tacos_actual,
       tacos_actual / target_tacos,
       case when window_days < 3                      then 'INSUFFICIENT'
            when tacos_actual is null                                         then 'NO_DATA'
            when tacos_actual > target_tacos * (1 + 0.1) then 'ABOVE'
            when tacos_actual < target_tacos * (1 - 0.1) then 'BELOW'
            else 'ON_TARGET' end,
       cast(null as double), cast(null as int), window_start, window_end, window_days
from   temp_ad_ai_sig_ops_goal_progress_df_act
where  target_tacos is not null

union all
select tenant_id, asin, 'CVR', 'HIGHER', target_cvr, cvr_actual,
       cvr_actual / target_cvr,
       case when window_days < 3                    then 'INSUFFICIENT'
            when cvr_actual is null                                         then 'NO_DATA'
            when cvr_actual > target_cvr * (1 + 0.1)   then 'ABOVE'
            when cvr_actual < target_cvr * (1 - 0.1)   then 'BELOW'
            else 'ON_TARGET' end,
       cast(null as double), cast(null as int), window_start, window_end, window_days
from   temp_ad_ai_sig_ops_goal_progress_df_act
where  target_cvr is not null

union all
select tenant_id, asin, 'AD_SPEND', 'AROUND', target_ad_spend, ad_spend_daily,
       ad_spend_daily / target_ad_spend,
       case when window_days < 3                         then 'INSUFFICIENT'
            when ad_spend_daily is null                                          then 'NO_DATA'
            when ad_spend_daily > target_ad_spend * (1 + 0.1) then 'ABOVE'
            when ad_spend_daily < target_ad_spend * (1 - 0.1) then 'BELOW'
            else 'ON_TARGET' end,
       cast(null as double), cast(null as int), window_start, window_end, window_days
from   temp_ad_ai_sig_ops_goal_progress_df_act
where  target_ad_spend is not null

union all
select tenant_id, asin, 'AD_ORDERS', 'HIGHER', target_ad_orders, ad_orders_daily,
       ad_orders_daily / target_ad_orders,
       case when window_days < 3                           then 'INSUFFICIENT'
            when ad_orders_daily is null                                           then 'NO_DATA'
            when ad_orders_daily > target_ad_orders * (1 + 0.1) then 'ABOVE'
            when ad_orders_daily < target_ad_orders * (1 - 0.1) then 'BELOW'
            else 'ON_TARGET' end,
       cast(null as double), cast(null as int), window_start, window_end, window_days
from   temp_ad_ai_sig_ops_goal_progress_df_act
where  target_ad_orders is not null

union all
select tenant_id, asin, 'TOTAL_ORDERS', 'HIGHER', target_total_orders, total_orders_daily,
       total_orders_daily / target_total_orders,
       case when window_days < 3                                 then 'INSUFFICIENT'
            when total_orders_daily is null                                              then 'NO_DATA'
            when total_orders_daily > target_total_orders * (1 + 0.1) then 'ABOVE'
            when total_orders_daily < target_total_orders * (1 - 0.1) then 'BELOW'
            else 'ON_TARGET' end,
       cast(null as double), cast(null as int), window_start, window_end, window_days
from   temp_ad_ai_sig_ops_goal_progress_df_act
where  target_total_orders is not null
;


-- ============================================================================
-- 分区校验（建议做成 DataWorks 数据质量规则，或单独跑一遍）
-- ============================================================================
-- -- 1) (tenant_id, asin, metric) 当天不允许重复；期望 0 行
-- select tenant_id, asin, metric, count(1) n
-- from ad_ai_sig_ops_goal_progress_df where ds = '${bizdate}' group by tenant_id, asin, metric having count(1) > 1
-- ;
--
-- -- 2) ad_ai_sig_ops_goal_asin_df 里填了目标 ACOS 或 ACOS 上限的 ASIN，都应有一行 ACOS 进度；期望 0 行
-- select e.tenant_id, e.asin
-- from fenghuo_db.ad_ai_sig_ops_goal_asin_df e
-- left join ad_ai_sig_ops_goal_progress_df p
--   on  p.ds = '${bizdate}' and p.tenant_id = e.tenant_id and p.asin = e.asin and p.metric = 'ACOS'
-- where e.ds = '${bizdate}' and (e.target_acos is not null or e.acos_cap is not null) and p.asin is null
-- ;
--
-- -- 3) 状态分布：INSUFFICIENT 占比高说明目标普遍刚设置，不是错误；
-- --    NO_DATA 占比高说明窗口内没有广告表现或销售数据、或 profile_id 解析不出站点，需检查上游
-- select metric, status, count(1) n from ad_ai_sig_ops_goal_progress_df where ds = '${bizdate}' group by metric, status
-- ;
--
-- -- 4) 站点解析率：profile_id 解析不出 marketplace_id 的 ASIN 占比，是 NO_DATA 的一个常见原因
-- select count(1) n, sum(case when marketplace_id is null then 1 else 0 end) null_mkt
-- from temp_ad_ai_sig_ops_goal_progress_df_mkt
-- ;
--
-- -- 5) 进度目标一致性：ad_ai_sig_ops_goal_asin_df 里填了目标 TACOS 的行数应等于进度表里 TACOS 行数；
-- --    差异大说明本任务的窗口过滤或展开有遗漏
-- select 'TACOS' as metric, count(1) n from fenghuo_db.ad_ai_sig_ops_goal_asin_df where ds = '${bizdate}' and target_tacos is not null
-- union all select 'TACOS(progress)', count(1) from ad_ai_sig_ops_goal_progress_df where ds = '${bizdate}' and metric = 'TACOS'
-- ;
-- ============================================================================
