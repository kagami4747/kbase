-- ============================================================================
-- 表名  : ad_ai_sig_ops_goal_asin_df
-- 中文名: 运营目标-ASIN 目标设定（日全量快照）
-- 粒度  : 每个 (tenant_id, asin) 一行；只含当天有效的设定，asin 现阶段是父 ASIN
-- 分区  : ds = 快照日期（等于上游 AI智投配置的 ODS 快照分区），保留 730 天，不回刷历史分区
-- 定位  : 运营对 ASIN 的目标设定（模式、处置倾向、八项目标数值、目标描述），诊断层、处置层、目标进度的唯一读取入口。
--         消费方读和自己业务日期相同的 ds 分区，没有行表示"运营没有设定"，须 left join。
--         设计见 [[运营目标数据模型设计]]。
--
-- 数据来源（现阶段，未来会切换）:
--   运营目标产品页面未上线，现阶段由本任务每天从 AI智投 的父ASIN托管配置生成，模式固定"平衡"，source = 'AI_HOST'。
--   切换来源时只改本任务的取数部分，表结构和下游不变。口径依据：取数与口径.md §1.1、§四。
--
-- 字段映射（本表 ← AI智投配置）:
--   tenant_id / asin   ← ods_fenghuo_ad_ai_host_asin_ds 的租户、父 ASIN
--   profile_id         ← ods_fenghuo_ad_ai_host_asin_ds 的广告账号配置ID（= marketplace_id + seller_id 的唯一键，
--                        即"哪个站点下的哪家店铺"）。下游 ad_ai_sig_ops_goal_progress_df 直接拿它去匹配
--                        adv_eva_amzn_sku_df / adv_eva_amzn_order_amt_all_df 自带的同名字段，按店铺精确匹配
--                        父子ASIN映射和广告表现。**不能只按站点（marketplace_id）匹配**：同一站点下常有多个
--                        店铺（profile_id），2026-12-09 实测子不语租户美国站下有 413 个不同 profile_id，
--                        按站点匹配会把同租户同站点下别家店铺的数据混进来（已查到真实案例，见
--                        ad_ai_sig_ops_goal_progress_df.sql 头注释）。
--   mode               ← 固定 '平衡'；disposal_tendency / agent_note ← mode_conf 中"平衡"的档位和描述；tendency_origin = 'MODE'
--   target_acos        ← target_type=ACOS：target_value/100；ROAS：1/target_value
--   acos_cap           ← acos_max/100，可空（不设上限）
--   daily_budget_cap   ← daily_budget_max（本币）
--   其余五项进度目标   ← 空（AI智投没有这些目标）
--   valid_from         ← gmt_modified 日期 + 1 天（有效托管日 = 快照 ds + 1）
--   valid_to           ← 托管配置结束日的前一日；无结束日为空
--
-- 口径要点（2026-12-08 快照实测：7 个租户、57 个父 ASIN，无重复）:
--   · 对象 = 父ASIN 托管：ASIN 配置和托管配置都启用且未删除、托管配置未到期（end_date 日期部分 > 快照日 + 1 天）、
--     至少关联 1 个广告活动；host_type 在 2026-09-21 前为空，用 (host_type='ASIN' or host_type is null)；
--   · 目标、上限、预算取 ASIN 表，不取 config 表；不限定租户；
--   · 当天有效 = valid_from <= ds 且 (valid_to 为空或 >= ds)；同一 (tenant_id, asin) 有多个托管组时取 gmt_modified 最新的一条；
--   · valid_from 用 gmt_modified 近似"目标最近一次变更生效"，偏晚时只会让目标进度窗口变短；
--   · 目标数值全部是最终值，不乘模式系数；约束类（acos_cap、daily_budget_cap）> 效率类 > 规模类。
-- ============================================================================

create table if not exists ad_ai_sig_ops_goal_asin_df
(
 tenant_id             string comment '租户ID'
,asin                  string comment 'ASIN（现阶段为父 ASIN）'
,profile_id            string comment '广告账号配置ID（= marketplace_id + seller_id 唯一键），下游按它精确匹配父子ASIN映射和广告表现，不按站点匹配'
,mode                  string comment '冲量/平衡/控本/清仓/自定义，可空；只决定处置倾向，不调整目标数值'
,disposal_tendency     string comment '运营意图对应的处置倾向 expand/neutral/shrink，可空；预设模式由 mode_conf 映射得到，自定义由 Agent 解析 agent_note 得到'
,tendency_origin       string comment '处置倾向来源 MODE预设映射/AGENT自定义解析，可空'
,target_acos           double comment '目标 ACOS，最终值；可空，不填则诊断层 S3 用类目平均 ACOS'
,acos_cap              double comment 'ACOS 上限（红线），可空；S3 用它截断高 ACOS 线，Agent 当硬约束；须 >= target_acos'
,target_tacos          double comment '目标 TACOS = 广告花费/总销售额，可空；只产出进度；须 <= target_acos'
,target_cvr            double comment '目标广告转化率 = 广告订单/广告点击，可空；只产出进度，不改变 CVR 事实阈值'
,target_ad_spend       double comment '日均广告花费目标（站点币种），可空；只产出进度；须 <= daily_budget_cap'
,target_ad_orders      double comment '日均广告订单量目标，可空；只产出进度'
,target_total_orders   double comment '日均总订单量目标（含自然单，口径待确认按 units），可空；只产出进度；须 >= target_ad_orders'
,daily_budget_cap      double comment '预算上限，可空；和风控层取最严'
,source                string comment '设定来源 AI_HOST（现阶段 AI智投托管配置）/OPERATOR（运营目标产品页面）'
,agent_note            string comment '目标描述文本：预设模式=mode_conf.description 快照+运营追加，自定义=运营自述；只传给走 Agent 路径的对象，不参与任何计算，不能突破约束类目标'
,valid_from            string comment '生效日期 yyyy-mm-dd，对整行生效；目标进度窗口不早于它'
,valid_to              string comment '失效日期 yyyy-mm-dd，空表示长期有效'
,updated_by            string comment '维护人/系统标识（现阶段 AI_HOST_SYNC）'
,updated_at            string comment '更新时间 yyyy-mm-dd hh24:mi:ss'
)
comment '运营目标-ASIN 目标设定（日全量快照；现阶段由 AI智投父ASIN托管配置每日生成，目标形态为运营目标产品页面）'
partitioned by (ds string comment '快照日期 yyyymmdd，等于上游 ODS 快照分区')
lifecycle 730
;


-- ---------------------------------------------------------------------------
-- 步骤 1. 计算当天有效的父ASIN托管设定，落临时表（列顺序同本表）
--   a: 父ASIN 的目标/上限/预算   c: 托管配置（启用、未删除、未到期）
--   r: ASIN × 活动关联，去重后要求至少 1 个   k: mode_conf 的"平衡"一行
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_goal_asin_df_cur;
create table if not exists temp_ad_ai_sig_ops_goal_asin_df_cur as
select  /*+ mapjoin(k) */
        t.tenant_id
       ,t.asin
       ,t.profile_id
       ,t.mode
       ,k.disposal_tendency                                                     as disposal_tendency
       ,'MODE'                                                                  as tendency_origin
       ,t.target_acos
       ,t.acos_cap
       ,cast(null as double)                                                    as target_tacos
       ,cast(null as double)                                                    as target_cvr
       ,cast(null as double)                                                    as target_ad_spend
       ,cast(null as double)                                                    as target_ad_orders
       ,cast(null as double)                                                    as target_total_orders
       ,t.daily_budget_cap
       ,'AI_HOST'                                                               as source
       ,k.description                                                           as agent_note
       ,t.valid_from
       ,t.valid_to
       ,'AI_HOST_SYNC'                                                          as updated_by
       ,t.updated_at
from (
        select  x.tenant_id, x.asin, x.profile_id, x.mode, x.target_acos, x.acos_cap, x.daily_budget_cap,
                x.valid_from, x.valid_to, x.updated_at,
                row_number() over (partition by x.tenant_id, x.asin
                                   order by x.gmt_modified desc, x.host_id desc) as rn
        from (
                select  a.tenant_id
                       ,a.asin
                       ,a.profile_id
                       ,'平衡'                                                  as mode
                       ,case when a.target_type = 'ACOS' then cast(a.target_value / 100 as double)
                             when a.target_type = 'ROAS' and a.target_value > 0 then cast(1 / a.target_value as double)
                        end                                                     as target_acos
                       ,cast(a.acos_max / 100 as double)                        as acos_cap
                       ,cast(a.daily_budget_max as double)                      as daily_budget_cap
                       ,to_char(dateadd(coalesce(a.gmt_modified, a.gmt_create), 1, 'dd'), 'yyyy-mm-dd') as valid_from
                       ,case when c.end_date is null then null
                             else to_char(dateadd(to_date(substr(c.end_date, 1, 10), 'yyyy-mm-dd'), -1, 'dd'), 'yyyy-mm-dd')
                        end                                                     as valid_to
                       ,to_char(coalesce(a.gmt_modified, a.gmt_create), 'yyyy-mm-dd hh:mi:ss') as updated_at
                       ,coalesce(a.gmt_modified, a.gmt_create)                  as gmt_modified
                       ,a.host_id
                from (
                        select  host_id, tenant_id, asin, profile_id, target_type, target_value, acos_max, daily_budget_max,
                                gmt_modified, gmt_create
                        from    fenghuo_db.ods_fenghuo_ad_ai_host_asin_ds
                        where   ds = '${bizdate}' and enabled = 1 and deleted = 0
                     ) a
                inner join (
                        select  id, end_date
                        from    fenghuo_db.ods_fenghuo_ad_ai_host_config_ds
                        where   ds = '${bizdate}' and enabled = '1' and deleted = '0'
                          and   (host_type = 'ASIN' or host_type is null)
                          and   (end_date is null
                                 or substr(end_date, 1, 10) > to_char(dateadd(to_date('${bizdate}', 'yyyymmdd'), 1, 'dd'), 'yyyy-mm-dd'))
                     ) c
                  on    a.host_id = cast(c.id as bigint)
                inner join (
                        select  host_id, asin
                        from    fenghuo_db.ods_fenghuo_ad_ai_host_asin_relate_ds
                        where   ds = '${bizdate}' and enabled = 1 and deleted = 0
                        group by host_id, asin
                     ) r
                  on    a.host_id = r.host_id and a.asin = r.asin
             ) x
        -- 当天有效：本版本已生效、且未失效
        where   x.valid_from <= to_char(to_date('${bizdate}', 'yyyymmdd'), 'yyyy-mm-dd')
          and   (x.valid_to is null or x.valid_to >= to_char(to_date('${bizdate}', 'yyyymmdd'), 'yyyy-mm-dd'))
     ) t
left join fenghuo_db.ad_ai_sig_ops_goal_mode_conf k
  on    t.mode = k.mode
where   t.rn = 1
;


-- ---------------------------------------------------------------------------
-- （步骤 1 与步骤 2 之间：DataWorks 数据质量规则，校验 1、3 不通过则阻断步骤 2，见文末）
-- ---------------------------------------------------------------------------


-- ---------------------------------------------------------------------------
-- 步骤 2. 覆盖写入当天分区
-- ---------------------------------------------------------------------------
insert overwrite table ad_ai_sig_ops_goal_asin_df partition (ds = '${bizdate}')
select  tenant_id, asin, profile_id, mode, disposal_tendency, tendency_origin,
        target_acos, acos_cap, target_tacos, target_cvr,
        target_ad_spend, target_ad_orders, target_total_orders, daily_budget_cap,
        source, agent_note, valid_from, valid_to, updated_by, updated_at
from    temp_ad_ai_sig_ops_goal_asin_df_cur
;


-- ============================================================================
-- 自检（只读；1~4 针对临时表，5~6 针对已写入的当天分区）
-- ============================================================================
-- -- 1) 空结果保护：必须有行，且不少于昨天分区的一半；期望 n > 0 且 n >= prev_n * 0.5
-- select count(1) as n from temp_ad_ai_sig_ops_goal_asin_df_cur
-- ;
-- select count(1) as prev_n from ad_ai_sig_ops_goal_asin_df
-- where ds = to_char(dateadd(to_date('${bizdate}', 'yyyymmdd'), -1, 'dd'), 'yyyymmdd')
-- ;
--
-- -- 2) 同一父ASIN 被多个托管组配置（取了 gmt_modified 最新一条）；期望 0 行，非 0 需人工确认以哪个为准
-- select a.tenant_id, a.asin, count(distinct a.host_id) as hosts
-- from fenghuo_db.ods_fenghuo_ad_ai_host_asin_ds a
-- inner join fenghuo_db.ods_fenghuo_ad_ai_host_config_ds c
--   on a.host_id = cast(c.id as bigint) and c.ds = a.ds
-- where a.ds = '${bizdate}' and a.enabled = 1 and a.deleted = 0
--   and c.enabled = '1' and c.deleted = '0' and (c.host_type = 'ASIN' or c.host_type is null)
--   and (c.end_date is null or substr(c.end_date, 1, 10) > to_char(dateadd(to_date('${bizdate}', 'yyyymmdd'), 1, 'dd'), 'yyyy-mm-dd'))
-- group by a.tenant_id, a.asin
-- having count(distinct a.host_id) > 1
-- ;
--
-- -- 3) 关键字段缺失：目标 ACOS 为空会回落到类目平均 ACOS；档位为空说明 mode_conf 缺"平衡"；
-- --    profile_id 为空会导致下游解析不出站点，父子ASIN映射和广告表现按站点精确匹配失败；期望 0 行
-- select tenant_id, asin,
--        case when target_acos is null then '目标ACOS为空'
--             when disposal_tendency is null then 'mode_conf 缺少"平衡"行'
--             when profile_id is null or profile_id = '' then 'profile_id为空，下游无法解析站点' end as problem
-- from temp_ad_ai_sig_ops_goal_asin_df_cur
-- where target_acos is null or disposal_tendency is null or profile_id is null or profile_id = ''
-- ;
--
-- -- 4) 值域：目标/上限在 (0,1]，上限不低于目标，预算大于 0，valid_from 不晚于 valid_to；期望 0 行
-- select tenant_id, asin, target_acos, acos_cap, daily_budget_cap, valid_from, valid_to
-- from temp_ad_ai_sig_ops_goal_asin_df_cur
-- where (target_acos is not null and (target_acos <= 0 or target_acos > 1))
--    or (acos_cap    is not null and (acos_cap    <= 0 or acos_cap    > 1))
--    or (acos_cap    is not null and target_acos is not null and acos_cap < target_acos)
--    or (daily_budget_cap is not null and daily_budget_cap <= 0)
--    or (valid_to is not null and valid_from > valid_to)
-- ;
--
-- -- 5) 孤儿 ASIN：设定的 ASIN 已不在 ASIN 维表里，设定不会被下游用到；期望 0 行或少量
-- select g.tenant_id, g.asin
-- from ad_ai_sig_ops_goal_asin_df g
-- left join dim_asin_lifecycle a on a.dt = g.ds and a.tenant_id = g.tenant_id and a.asin = g.asin
-- where g.ds = '${bizdate}' and a.asin is null
-- ;
--
-- -- 6) 模式与处置倾向一致：mode 在枚举内；mode 非空时档位非空且与 mode_conf 一致；期望 0 行
-- select g.tenant_id, g.asin, g.mode, g.disposal_tendency, g.tendency_origin
-- from ad_ai_sig_ops_goal_asin_df g
-- left join fenghuo_db.ad_ai_sig_ops_goal_mode_conf k on k.mode = g.mode
-- where g.ds = '${bizdate}' and g.mode is not null
--   and (g.mode not in ('冲量','平衡','控本','清仓','自定义')
--        or g.disposal_tendency is null or g.tendency_origin is null
--        or g.disposal_tendency not in ('expand','neutral','shrink')
--        or (g.mode <> '自定义' and g.disposal_tendency <> k.disposal_tendency)
--        or (g.mode = '自定义' and (g.agent_note is null or trim(g.agent_note) = '')))
-- ;
-- ============================================================================
