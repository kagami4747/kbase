-- ============================================================================
-- 表名  : ads_goal_progress
-- 中文名: 运营目标-目标进度（ASIN × 指标，长表）
-- 粒度  : tenant_id × asin × 指标 × 天；一个 ASIN 一天最多 6 行；只在运营填了对应目标时才有行
--         （ACOS 行：填了目标 ACOS 或 ACOS 上限之一即有；没有设定的 ASIN 一行也没有）
-- 分区  : dt = 生效日期（和 ads_goal_eff 同一个 bizdate，信号层日快照）
-- 定位  : "实际值 vs 运营目标"的 ASIN 级进度。只产出事实和偏差，不判断好坏、不触发任何诊断、
--         不改变处置倾向和动作门槛（方案 §4.1.2.2、§4.1.2.3）。
--         消费方：运营后台/小织（展示"订单进度落后 18%"）、Agent 路径（软目标上下文）、
--         模式建议的输入（独立机制，待设计，方案 §8）。确定性处置流程不读本表。
--         在信号层每日流水线中是 S2-6，紧接 S2-4（ads_goal_eff）之后；
--         不依赖 S3 以后各步，也不被诊断层读取，调度上可与 S3 并行。
-- 上游  : ads_goal_eff（运营设定的目标值 + goal_start_dt；稀疏表，只处理有设定的 ASIN）
--         dwd_ad_obj_perf_di（广告花费、点击、订单、销售额；与信号层其他步骤同口径，只取投放层对象）
--         dws_asin_sales_di（总销量 units、总销售额 sales，含自然单）
-- 下游  : 运营后台、小织、Agent 路径
-- 临时表: temp_ads_goal_progress_xxx，每次先 drop 再 create；并行回填多个 bizdate 会互相覆盖，请串行。
-- 回刷禁忌: 同 ads_goal_eff，日快照不回刷历史分区。
--
-- 指标定义（metric / direction / 实际值口径）:
--   ACOS          LOWER   广告花费 ÷ 广告销售额；目标 = ads_goal_eff.target_acos（运营填写值；没填时不做比较，
--                         status = NO_TARGET，不引入类目基线默认值）；
--                         另带 limit_value = acos_cap 和 over_limit（实际值超过上限），
--                         这是 ASIN 整体层面的上限越线信号，只展示，不触发诊断（方案 §4.1.2.2）
--   TACOS         LOWER   广告花费 ÷ 总销售额（含自然单）
--   CVR           HIGHER  广告订单 ÷ 广告点击
--   AD_SPEND      AROUND  日均广告花费（窗口总花费 ÷ 窗口天数）；花费目标既不是越多越好也不是越少越好，
--                         偏离目标两侧都标出（ABOVE=超花、BELOW=欠花），由消费方结合其他指标解释
--   AD_ORDERS     HIGHER  日均广告订单（7 天归因）
--   TOTAL_ORDERS  HIGHER  日均总订单（含自然单）；口径待确认：dws_asin_sales_di 目前只有 units，暂按 units
-- 状态 status（只描述偏离方向，不做好坏判断，好坏由 direction 决定，消费方解释）:
--   ABOVE      实际值 > 目标 × (1 + 容差)
--   BELOW      实际值 < 目标 × (1 − 容差)
--   ON_TARGET  在容差内
--   NO_DATA    窗口内分母为 0（如无销售额、无点击），无法计算实际值
--   NO_TARGET  仅 ACOS 行：运营只设了 ACOS 上限没填目标 ACOS，没有目标可比较；over_limit 仍然计算
--   INSUFFICIENT 窗口天数不足 goal_progress_min_days（目标刚生效、或目标行刚设置），先不下结论
-- 窗口:
--   终点 = ${end}（和信号层其他步骤一致，去掉最近 attr_lag_days 天，避开归因延迟）；
--   起点 = max(终点往前 goal_progress_days 天, goal_start_dt)——目标生效之前的数据不算进进度；
--   窗口天数 window_days 用日历天数做分母（没有花费的日子也算一天），不是"有数据的天数"。
-- 参数（kb_param，信号层 S0 解析，见信号层工程实践方案 §2.3）:
--   goal_progress_days        默认 7     进度窗口天数
--   goal_progress_min_days    默认 3     最少窗口天数，不足为 INSUFFICIENT
--   goal_progress_tol         默认 0.1   偏离容差（±10%）
-- 币种: 广告花费用报表本币，AD_SPEND 目标是同币种；跨站点租户的同一 ASIN 在不同站点是不同 (asin) 行的前提，
--       见运营目标数据模型设计 §5 "ASIN 是否带站点维度"。
-- ============================================================================

create table if not exists ads_goal_progress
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
partitioned by (dt string comment '生效日期')
lifecycle 730
;


-- ---------------------------------------------------------------------------
-- 1. 每个 ASIN 的进度窗口
--    起点取"往前 goal_progress_days 天"和"目标生效日 goal_start_dt"中较晚的；
--    窗口天数用日历天数；目标刚设置、起点晚于终点时窗口天数为 0，后面标 INSUFFICIENT。
-- ---------------------------------------------------------------------------
drop table if exists temp_ads_goal_progress_win;
create table if not exists temp_ads_goal_progress_win as
select  tenant_id, asin,
        target_acos, acos_cap, target_tacos, target_cvr, target_ad_spend, target_ad_orders, target_total_orders,
        window_start, '${end}' as window_end,
        greatest(datediff(to_date('${end}','yyyymmdd'), to_date(window_start,'yyyymmdd'), 'dd') + 1, 0) as window_days
from (
        select  tenant_id, asin,
                target_acos, acos_cap, target_tacos, target_cvr, target_ad_spend, target_ad_orders, target_total_orders,
                greatest(
                    to_char(dateadd(to_date('${end}','yyyymmdd'), -(${goal_progress_days} - 1), 'dd'), 'yyyymmdd'),
                    nvl(to_char(to_date(goal_start_dt,'yyyy-mm-dd'), 'yyyymmdd'), '19700101')
                ) as window_start
        from    ads_goal_eff
        where   dt = '${bizdate}'
          and  (target_acos is not null or acos_cap is not null or target_tacos is not null or target_cvr is not null
                or target_ad_spend is not null or target_ad_orders is not null or target_total_orders is not null)
     ) t
;


-- ---------------------------------------------------------------------------
-- 2. 窗口内的广告表现（花费、点击、订单、销售额）
--    和信号层其他步骤同口径：只取投放层对象，避免和搜索词重复计数；
--    obj_perf 里 asin 是广告组主推广子 ASIN。
--    先用常量范围裁剪分区，再用每个 ASIN 自己的窗口过滤（窗口起点因 ASIN 而异）。
-- ---------------------------------------------------------------------------
drop table if exists temp_ads_goal_progress_ad;
create table if not exists temp_ads_goal_progress_ad as
select  w.tenant_id, w.asin,
        sum(p.cost) as cost, sum(p.clicks) as clicks, sum(p.orders) as orders, sum(p.sales) as ad_sales
from    temp_ads_goal_progress_win w
join    dwd_ad_obj_perf_di p
  on    p.tenant_id = w.tenant_id and p.asin = w.asin
where   p.dt >= to_char(dateadd(to_date('${end}','yyyymmdd'), -(${goal_progress_days} - 1), 'dd'), 'yyyymmdd')
  and   p.dt <= '${end}'
  and   p.dt >= w.window_start and p.dt <= w.window_end
  and   p.obj_type in ('KEYWORD', 'TARGET', 'AUTO_TARGET')
group by w.tenant_id, w.asin
;


-- ---------------------------------------------------------------------------
-- 3. 窗口内的总销量和总销售额（含自然单）
--    TOTAL_ORDERS 暂按 units 计，口径待确认（运营目标数据模型设计 §5）。
-- ---------------------------------------------------------------------------
drop table if exists temp_ads_goal_progress_sales;
create table if not exists temp_ads_goal_progress_sales as
select  w.tenant_id, w.asin, sum(d.units) as total_units, sum(d.sales) as total_sales
from    temp_ads_goal_progress_win w
join    dws_asin_sales_di d
  on    d.tenant_id = w.tenant_id and d.asin = w.asin
where   d.dt >= to_char(dateadd(to_date('${end}','yyyymmdd'), -(${goal_progress_days} - 1), 'dd'), 'yyyymmdd')
  and   d.dt <= '${end}'
  and   d.dt >= w.window_start and d.dt <= w.window_end
group by w.tenant_id, w.asin
;


-- ---------------------------------------------------------------------------
-- 4. 实际值：窗口 × 广告表现 × 总销售
--    左连接：窗口内一天广告都没有的 ASIN 也要有行（actual 为空，status = NO_DATA / INSUFFICIENT）。
--    比率类分母为 0 时为空，不当 0 处理。
-- ---------------------------------------------------------------------------
drop table if exists temp_ads_goal_progress_act;
create table if not exists temp_ads_goal_progress_act as
select  w.*,
        cast(a.cost    / nullif(a.ad_sales, 0)     as double) as acos_actual,
        cast(a.cost    / nullif(s.total_sales, 0)  as double) as tacos_actual,
        cast(a.orders  / nullif(a.clicks, 0)       as double) as cvr_actual,
        cast(nvl(a.cost,   0) / nullif(w.window_days, 0) as double) as ad_spend_daily,
        cast(nvl(a.orders, 0) / nullif(w.window_days, 0) as double) as ad_orders_daily,
        cast(nvl(s.total_units, 0) / nullif(w.window_days, 0) as double) as total_orders_daily
from    temp_ads_goal_progress_win w
left join temp_ads_goal_progress_ad    a on a.tenant_id = w.tenant_id and a.asin = w.asin
left join temp_ads_goal_progress_sales s on s.tenant_id = w.tenant_id and s.asin = w.asin
;


-- ---------------------------------------------------------------------------
-- 5. 展开成长表写入分区
--    每个指标只在运营填了对应目标时才有行（ACOS 行：填了目标 ACOS 或 ACOS 上限之一即有）。状态模板：
--      没有可比较的目标（仅 ACOS）→ NO_TARGET；窗口天数不足 → INSUFFICIENT；实际值为空 → NO_DATA；
--      偏离超过容差 → ABOVE/BELOW；否则 ON_TARGET
-- ---------------------------------------------------------------------------
insert overwrite table ads_goal_progress partition (dt = '${bizdate}')
select tenant_id, asin, 'ACOS' as metric, 'LOWER' as direction,
       target_acos as target_value, acos_actual as actual_value,
       acos_actual / target_acos as ratio,
       case when target_acos is null                                         then 'NO_TARGET'
            when window_days < ${goal_progress_min_days}                     then 'INSUFFICIENT'
            when acos_actual is null                                         then 'NO_DATA'
            when acos_actual > target_acos * (1 + ${goal_progress_tol})      then 'ABOVE'
            when acos_actual < target_acos * (1 - ${goal_progress_tol})      then 'BELOW'
            else 'ON_TARGET' end as status,
       acos_cap as limit_value,
       case when acos_cap is not null and acos_actual is not null
            then if(acos_actual > acos_cap, 1, 0) end as over_limit,
       window_start, window_end, window_days
from   temp_ads_goal_progress_act
where  target_acos is not null or acos_cap is not null

union all
select tenant_id, asin, 'TACOS', 'LOWER', target_tacos, tacos_actual,
       tacos_actual / target_tacos,
       case when window_days < ${goal_progress_min_days}                      then 'INSUFFICIENT'
            when tacos_actual is null                                         then 'NO_DATA'
            when tacos_actual > target_tacos * (1 + ${goal_progress_tol}) then 'ABOVE'
            when tacos_actual < target_tacos * (1 - ${goal_progress_tol}) then 'BELOW'
            else 'ON_TARGET' end,
       cast(null as double), cast(null as int), window_start, window_end, window_days
from   temp_ads_goal_progress_act
where  target_tacos is not null

union all
select tenant_id, asin, 'CVR', 'HIGHER', target_cvr, cvr_actual,
       cvr_actual / target_cvr,
       case when window_days < ${goal_progress_min_days}                    then 'INSUFFICIENT'
            when cvr_actual is null                                         then 'NO_DATA'
            when cvr_actual > target_cvr * (1 + ${goal_progress_tol})   then 'ABOVE'
            when cvr_actual < target_cvr * (1 - ${goal_progress_tol})   then 'BELOW'
            else 'ON_TARGET' end,
       cast(null as double), cast(null as int), window_start, window_end, window_days
from   temp_ads_goal_progress_act
where  target_cvr is not null

union all
select tenant_id, asin, 'AD_SPEND', 'AROUND', target_ad_spend, ad_spend_daily,
       ad_spend_daily / target_ad_spend,
       case when window_days < ${goal_progress_min_days}                         then 'INSUFFICIENT'
            when ad_spend_daily is null                                          then 'NO_DATA'
            when ad_spend_daily > target_ad_spend * (1 + ${goal_progress_tol}) then 'ABOVE'
            when ad_spend_daily < target_ad_spend * (1 - ${goal_progress_tol}) then 'BELOW'
            else 'ON_TARGET' end,
       cast(null as double), cast(null as int), window_start, window_end, window_days
from   temp_ads_goal_progress_act
where  target_ad_spend is not null

union all
select tenant_id, asin, 'AD_ORDERS', 'HIGHER', target_ad_orders, ad_orders_daily,
       ad_orders_daily / target_ad_orders,
       case when window_days < ${goal_progress_min_days}                           then 'INSUFFICIENT'
            when ad_orders_daily is null                                           then 'NO_DATA'
            when ad_orders_daily > target_ad_orders * (1 + ${goal_progress_tol}) then 'ABOVE'
            when ad_orders_daily < target_ad_orders * (1 - ${goal_progress_tol}) then 'BELOW'
            else 'ON_TARGET' end,
       cast(null as double), cast(null as int), window_start, window_end, window_days
from   temp_ads_goal_progress_act
where  target_ad_orders is not null

union all
select tenant_id, asin, 'TOTAL_ORDERS', 'HIGHER', target_total_orders, total_orders_daily,
       total_orders_daily / target_total_orders,
       case when window_days < ${goal_progress_min_days}                                 then 'INSUFFICIENT'
            when total_orders_daily is null                                              then 'NO_DATA'
            when total_orders_daily > target_total_orders * (1 + ${goal_progress_tol}) then 'ABOVE'
            when total_orders_daily < target_total_orders * (1 - ${goal_progress_tol}) then 'BELOW'
            else 'ON_TARGET' end,
       cast(null as double), cast(null as int), window_start, window_end, window_days
from   temp_ads_goal_progress_act
where  target_total_orders is not null
;


-- ============================================================================
-- 分区校验（建议做成 DataWorks 数据质量规则，或单独跑一遍）
-- ============================================================================
-- -- 1) (tenant_id, asin, metric) 当天不允许重复；期望 0 行
-- select tenant_id, asin, metric, count(1) n
-- from ads_goal_progress where dt = '${bizdate}' group by tenant_id, asin, metric having count(1) > 1
-- ;
--
-- -- 2) ads_goal_eff 里填了目标 ACOS 或 ACOS 上限的 ASIN，都应有一行 ACOS 进度；期望 0 行
-- select e.tenant_id, e.asin
-- from ads_goal_eff e
-- left join ads_goal_progress p
--   on  p.dt = '${bizdate}' and p.tenant_id = e.tenant_id and p.asin = e.asin and p.metric = 'ACOS'
-- where e.dt = '${bizdate}' and (e.target_acos is not null or e.acos_cap is not null) and p.asin is null
-- ;
--
-- -- 3) 状态分布：INSUFFICIENT 占比高说明目标普遍刚设置，不是错误；
-- --    NO_DATA 占比高说明窗口内没有广告表现或销售数据，需检查上游
-- select metric, status, count(1) n from ads_goal_progress where dt = '${bizdate}' group by metric, status
-- ;
--
-- -- 4) 进度目标一致性：ads_goal_eff 里填了目标 TACOS 的行数应等于进度表里 TACOS 行数；
-- --    差异大说明本任务的窗口过滤或展开有遗漏
-- select 'TACOS' as metric, count(1) n from ads_goal_eff where dt = '${bizdate}' and target_tacos is not null
-- union all select 'TACOS(progress)', count(1) from ads_goal_progress where dt = '${bizdate}' and metric = 'TACOS'
-- ;
-- ============================================================================


-- ============================================================================
-- 消费端读取方式（本文件不含）
-- ============================================================================
-- 运营后台 / 小织（展示某 ASIN 当天的全部进度）：
--   select metric, direction, target_value, actual_value, ratio, status, limit_value, over_limit, window_start, window_days
--   from ads_goal_progress where dt = '${bizdate}' and tenant_id = '<tenant_id>' and asin = '<asin>'
--   ;
--
-- Agent 路径：随该 ASIN 下走 Agent 路径的对象一起，把上面的结果和 ads_goal_eff 的约束类字段
--   （acos_cap、daily_budget_cap）、agent_note（目标描述）作为上下文提供。
--   进度只是软目标：Agent 不得为了追进度突破约束类目标，也不得为此放宽目标 ACOS。
--
-- 确定性处置流程：不读本表。
-- ============================================================================
