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
--   TACOS LOWER 广告花费÷总销售额（含自然单）   CVR HIGHER 广告订单÷广告点击
--   AD_SPEND AROUND 日均广告花费，超花/欠花两侧都标   AD_ORDERS HIGHER 日均广告订单   TOTAL_ORDERS HIGHER 日均总订单（暂按 units）
-- 状态 status（只描述偏离方向）:
--   ABOVE/BELOW 偏离超过容差；ON_TARGET 容差内；NO_DATA 分母为 0；NO_TARGET 仅 ACOS 只设了上限；INSUFFICIENT 窗口天数不足
-- 窗口: 终点 = bizdate - 2 天（避开归因延迟，内联计算，不单设调度参数；2 对应 attr_lag_days 默认值，
--       若该值在别处调整，本表需手动同步）；起点 = max(终点往前 7 天, valid_from)；日均用日历天数做分母
-- 参数: 窗口天数 7、最少有效天数 3、偏离容差 0.1 直接写死在 SQL 里，不走调度参数、不接 kb_param（现无跨租户差异化需求；
--       需要可配置时再接入 ads_sig_param_eff，参照信号层 S0 的解析方式）
-- 调度参数：只需要 bizdate 一个
-- ============================================================================

create table if not exists ad_ai_sig_ops_goal_progress_df
(
 tenant_id      string comment '租户ID'
,asin           string comment 'ASIN'
,metric         string comment '指标 ACOS/TACOS/CVR/AD_SPEND/AD_ORDERS/TOTAL_ORDERS'
,direction      string comment '指标方向 LOWER 越低越好/HIGHER 越高越好/AROUND 贴近目标'
,target_value   double comment '运营填写的目标值；ACOS 行只设了上限时为空'
,actual_value   double comment '窗口内实际值；分母为 0 时为空'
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
-- 1. 每个 ASIN 的进度窗口
--    起点取"往前 goal_progress_days 天"和"目标生效日 valid_from"中较晚的，窗口天数用日历天数（起点晚于终点时为 0）。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_goal_progress_df_win;
create table if not exists temp_ad_ai_sig_ops_goal_progress_df_win as
select  tenant_id, asin,
        target_acos, acos_cap, target_tacos, target_cvr, target_ad_spend, target_ad_orders, target_total_orders,
        window_start, (to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -2, 'dd'), 'yyyymmdd')) as window_end,
        greatest(datediff(to_date((to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -2, 'dd'), 'yyyymmdd')),'yyyymmdd'), to_date(window_start,'yyyymmdd'), 'dd') + 1, 0) as window_days
from (
        select  tenant_id, asin,
                target_acos, acos_cap, target_tacos, target_cvr, target_ad_spend, target_ad_orders, target_total_orders,
                greatest(
                    to_char(dateadd(to_date((to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -2, 'dd'), 'yyyymmdd')),'yyyymmdd'), -(7 - 1), 'dd'), 'yyyymmdd'),
                    nvl(to_char(to_date(valid_from,'yyyy-mm-dd'), 'yyyymmdd'), '19700101')
                ) as window_start
        from    fenghuo_db.ad_ai_sig_ops_goal_asin_df
        where   ds = '${bizdate}'
          and  (target_acos is not null or acos_cap is not null or target_tacos is not null or target_cvr is not null
                or target_ad_spend is not null or target_ad_orders is not null or target_total_orders is not null)
     ) t
;


-- ---------------------------------------------------------------------------
-- 2. 窗口内的广告表现（花费、点击、订单、销售额）
--    只取投放层对象（同信号层其他步骤口径）；先用常量范围裁剪分区，再按每个 ASIN 自己的窗口过滤。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_goal_progress_df_ad;
create table if not exists temp_ad_ai_sig_ops_goal_progress_df_ad as
select  w.tenant_id, w.asin,
        sum(p.cost) as cost, sum(p.clicks) as clicks, sum(p.orders) as orders, sum(p.sales) as ad_sales
from    temp_ad_ai_sig_ops_goal_progress_df_win w
inner join dwd_ad_obj_perf_di p
  on    p.tenant_id = w.tenant_id and p.asin = w.asin
where   p.dt >= to_char(dateadd(to_date((to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -2, 'dd'), 'yyyymmdd')),'yyyymmdd'), -(7 - 1), 'dd'), 'yyyymmdd')
  and   p.dt <= (to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -2, 'dd'), 'yyyymmdd'))
  and   p.dt >= w.window_start and p.dt <= w.window_end
  and   p.obj_type in ('KEYWORD', 'TARGET', 'AUTO_TARGET')
group by w.tenant_id, w.asin
;


-- ---------------------------------------------------------------------------
-- 3. 窗口内的总销量和总销售额（含自然单）
--    TOTAL_ORDERS 暂按 units 计（口径待确认）。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_goal_progress_df_sales;
create table if not exists temp_ad_ai_sig_ops_goal_progress_df_sales as
select  w.tenant_id, w.asin, sum(d.units) as total_units, sum(d.sales) as total_sales
from    temp_ad_ai_sig_ops_goal_progress_df_win w
inner join dws_asin_sales_di d
  on    d.tenant_id = w.tenant_id and d.asin = w.asin
where   d.dt >= to_char(dateadd(to_date((to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -2, 'dd'), 'yyyymmdd')),'yyyymmdd'), -(7 - 1), 'dd'), 'yyyymmdd')
  and   d.dt <= (to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -2, 'dd'), 'yyyymmdd'))
  and   d.dt >= w.window_start and d.dt <= w.window_end
group by w.tenant_id, w.asin
;


-- ---------------------------------------------------------------------------
-- 4. 实际值：窗口 × 广告表现 × 总销售
--    左连接：窗口内没有广告的 ASIN 也要有行；比率类分母为 0 时为空，不当 0 处理。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_goal_progress_df_act;
create table if not exists temp_ad_ai_sig_ops_goal_progress_df_act as
select  w.tenant_id, w.asin,
        w.target_acos, w.acos_cap, w.target_tacos, w.target_cvr, w.target_ad_spend, w.target_ad_orders, w.target_total_orders,
        w.window_start, w.window_end, w.window_days,
        cast(a.cost    / nullif(a.ad_sales, 0)     as double) as acos_actual,
        cast(a.cost    / nullif(s.total_sales, 0)  as double) as tacos_actual,
        cast(a.orders  / nullif(a.clicks, 0)       as double) as cvr_actual,
        cast(nvl(a.cost,   0) / nullif(w.window_days, 0) as double) as ad_spend_daily,
        cast(nvl(a.orders, 0) / nullif(w.window_days, 0) as double) as ad_orders_daily,
        cast(nvl(s.total_units, 0) / nullif(w.window_days, 0) as double) as total_orders_daily
from    temp_ad_ai_sig_ops_goal_progress_df_win w
left join temp_ad_ai_sig_ops_goal_progress_df_ad    a on a.tenant_id = w.tenant_id and a.asin = w.asin
left join temp_ad_ai_sig_ops_goal_progress_df_sales s on s.tenant_id = w.tenant_id and s.asin = w.asin
;


-- ---------------------------------------------------------------------------
-- 5. 展开成长表写入分区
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
-- --    NO_DATA 占比高说明窗口内没有广告表现或销售数据，需检查上游
-- select metric, status, count(1) n from ad_ai_sig_ops_goal_progress_df where ds = '${bizdate}' group by metric, status
-- ;
--
-- -- 4) 进度目标一致性：ad_ai_sig_ops_goal_asin_df 里填了目标 TACOS 的行数应等于进度表里 TACOS 行数；
-- --    差异大说明本任务的窗口过滤或展开有遗漏
-- select 'TACOS' as metric, count(1) n from fenghuo_db.ad_ai_sig_ops_goal_asin_df where ds = '${bizdate}' and target_tacos is not null
-- union all select 'TACOS(progress)', count(1) from ad_ai_sig_ops_goal_progress_df where ds = '${bizdate}' and metric = 'TACOS'
-- ;
-- ============================================================================
