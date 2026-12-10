-- ============================================================================
-- 表名  : ad_ai_sig_ops_cal_action_ds
-- 中文名: 运营日历-动作事件明细（行为流水层）
-- 粒度  : 一次动作一行
-- 更新  : 日增量，ds = 操作日志分区（北京日期），每天只写当天分区
-- 上游  : fenghuo_db.adm_bi_adv_amazon_fenghuo_evalution_ds        广告操作日志
--         open_dw.dwd_mkt_adv_fenghuo_operate_log_v2_ds            烽火操作日志（M1 证据）
--         open_dw.dim_sit_shp_amazon_seller_sites_store_manager_df 店铺站点时区
--         open_dw.adm_amazon_adv_camp_status_df                    活动状态快照（广告类型补全、建活动日）
--         fenghuo_db.adv_eva_amzn_campaign_ds                      活动日报（广告类型补全）
--         ad_ai_sig_ops_cal_agent_log_ds                           Agent 回写日志表（record_type='ACTION'，Agent 追加写入）
-- 下游  : ad_ai_sig_ops_cal_outcome_df / ad_ai_sig_ops_cal_memory_df / ad_ai_sig_ops_cal_timeline_df
-- 临时表: temp_ad_ai_sig_ops_cal_action_ds_xxx，每次先 drop 再 create（按天调度，前一天的临时表被当天任务自动清理）
--         （同名临时表不分区，并行回填多个 bizdate 会互相覆盖，回填请串行）
-- 口径  : 人工/系统/规则配置的分类与 strategy_operation_summary 技能
--         （references/op_classification.md、sql/dev/events.sql）保持一致：
--         证据层 A1/A3/M3/M1 + 推断层 T1/T2/T3/H/U。
-- 与技能版 events.sql 的差异（均为“日增量”所必需）：
--   1) 推断层窗口：技能版按 since 起算的固定 14 天分桶；本表用“截至 ${bizdate} 的滚动 14 天”，
--      每天只落当天分区。阈值相同（周末线 0.6 / 工作日线 0.15 / 稀疏 <20 / 重复 >=10 天）；
--   2) is_create_day：技能版用“活动在日志里第一次出现”（会多标），增量任务拿不到全量历史，
--      改用活动状态快照的创建日；
--   3) 站点时区取店铺站点维表，租户级过滤去掉（全租户跑）；
--   4) 未实现：技能里“没打标签的系统操作”指纹检查（op_classification.md 第 3 节）。
-- Agent 关联: 日志行与 Agent 回写日志（record_type='ACTION'）按
--         (租户, profile, 活动, 对象类型, 对象ID, 归一动作类型, 日期) 等值关联，
--         再要求日志操作时间在 Agent 提交时间之后 -60 ~ +1800 秒，取时间差最小的一对（日志行、回写各只配一次）。
--         命中后 action_source='AGENT'，并带出 diagnosis_code/flow_id/process_id/step_no/agent_log_id。
-- ============================================================================

create table if not exists ad_ai_sig_ops_cal_action_ds
(
 action_id          string comment '动作唯一ID（md5）'
,tenant_id          string comment '租户ID'
,tenant_name        string comment '租户名称'
,marketplace_id     string comment '站点ID'
,shop_id            string comment '店铺ID'
,seller_id          string comment '卖家ID'
,profile_id         string comment '广告配置ID（站点级）'
,ad_type            string comment '广告类型 SP/SB/SD（日志为空时用活动日报、活动状态快照补）'
,campaign_id        string comment '广告活动ID'
,campaign_name      string comment '广告活动名称'
,ad_group_id        string comment '广告组ID'
,ad_group_name      string comment '广告组名称'
,entity_type        string comment '日志对象类型 CAMPAIGN/AD_GROUP/AD/KEYWORD/PRODUCT_TARGETING/NEGATIVE_KEYWORD'
,entity_id          string comment '日志对象ID'
,obj_type           string comment '效果评估对象层级 TARGET/CAMPAIGN：调价、暂停/开启投放词(品)取TARGET，其余取CAMPAIGN'
,obj_id             string comment '效果评估对象ID（TARGET取entity_id，CAMPAIGN取campaign_id）'
,obj_key            string comment '效果评估对象键 tenant|profile|obj_type|obj_id'
,action_name        string comment '日志原始动作名，如 提高竞价/降低预算/暂停广告活动'
,act_grp            string comment '动作大类（同技能）：调价/预算/Bid+/否词/加词/建活动/开停/其他'
,action_type        string comment '归一动作 BID_UP/BID_DOWN/BUDGET_UP/BUDGET_DOWN/SET_PLACEMENT_BID/ADD_NEGATIVE/ADD_TARGET/CREATE/PAUSE/ENABLE/OTHER'
,action_direction   string comment '方向 UP/DOWN/NA：仅名称含提高/降低的动作有值'
,action_term        string comment '日志原始执行对象（词/定向表达式等）'
,change_type        string comment '日志原始修改类型'
,before_value       string comment '修改前值（原始）'
,after_value        string comment '修改后值（原始）'
,before_num         double comment '修改前值（可解析为数值）'
,after_num          double comment '修改后值（可解析为数值）'
,delta_num          double comment '数值差 after-before'
,delta_pct          double comment '变化比例 (after-before)/before'
,if_action          int    comment '日志原始：是否策略中心匹配到的操作（证据层来源）'
,if_trusteeship     int    comment '日志原始：是否托管（证据层 A3 来源）'
,if_ai_trusteeship  int    comment '日志原始：是否AI托管（仅留痕，不参与分类）'
,ev_class           string comment '证据层 A1系统·预算策略/A3系统·托管/M3人工·应用策略推荐/M1人工·烽火内确认(±10秒)；无证据为空'
,slot_kind          string comment '推断层槽位类型 周末/工作日/混合/稀疏（profile×动作大类×当地小时，滚动14天）'
,slot_ratio         double comment '槽位周末日均÷工作日日均操作数'
,rep_days           int    comment '同活动×动作大类×当地小时在滚动14天内出现的天数（>=10视为重复）'
,op_class           string comment '最终分类 A1/A3/M1/M3/T1自动·强/T2自动·槽/T3自动·重复/H人工(推断)/U未判定'
,is_human           int    comment '1=人工(M1/M3/H) 0=系统或规则配置(A1/A3/T1-T3) 空=未判定U；统计占比时U单独报告'
,action_source      string comment 'AGENT=命中Agent回写日志 MANUAL=逐条判断型(M1/M3/H) SYSTEM=烽火系统(A1/A3) AUTO_RULE=规则配置型(T1-T3) UNKNOWN=U'
,is_revoke         int    comment '是否撤回（短时间内反悔）：同一对象同一动作大类，上一条方向相反，且这一条把值改回上一条修改前的值（6小时内）'
,is_rhythm         int    comment '是否节律摆动：同上判定条件但间隔 6 小时~3 天且跨不超过 1 天，属于每日固定调回基准值的重复动作，不视为撤回'
,batch_size         int    comment '同一配置、同一分钟、同一动作名的操作条数，>=20视为批量操作'
,is_create_day      int    comment '1=活动创建日当天做的加词/建活动/否词（按活动状态快照创建日，近似口径）'
,action_time_bj     string comment '操作时间（北京 yyyy-mm-dd hh24:mi:ss）'
,action_date_bj     string comment '操作日期（北京 yyyy-mm-dd）'
,action_time_site   string comment '操作时间（站点当地 yyyy-mm-dd hh24:mi:ss）'
,action_date_site   string comment '操作日期（站点当地 yyyy-mm-dd）'
,top_asin           string comment '活动花费最大子ASIN'
,top_parent_asin    string comment '活动花费最大父ASIN'
,agent_log_id       string comment 'Agent回写日志关联键（命中时有值）'
,diagnosis_code     string comment '触发诊断编号（来自Agent回写日志）'
,process_id         string comment '处置流程实例ID（来自Agent回写日志）'
,step_no            int    comment '处置流程步骤（来自Agent回写日志）'
,raw_row_id         string comment '日志原始策略行标识 row_id'
,flow_id            string comment '处置流程模板编号，如 BF_TRGT_04（来自Agent回写日志）。物理表由早期脚本创建、后用 alter 追加，所以列在末尾；写入顺序必须与建表顺序一致'
)
comment '运营日历-动作事件明细表（日增量）'
partitioned by (ds string comment '日期分区，等于操作日志分区（北京日期 yyyymmdd）')
lifecycle 730
;

-- ---------------------------------------------------------------------------
-- 1. 站点时区
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_action_ds_prof;
create table if not exists temp_ad_ai_sig_ops_cal_action_ds_prof as
select profile_id, max(timezone) as tz
from open_dw.dim_sit_shp_amazon_seller_sites_store_manager_df
where ds = max_pt('open_dw.dim_sit_shp_amazon_seller_sites_store_manager_df')
group by profile_id
;

-- ---------------------------------------------------------------------------
-- 2. M1 证据：烽火里“人点出来”的操作键（活动 × 秒级时间戳，展开 ±10 秒）
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_action_ds_fh;
create table if not exists temp_ad_ai_sig_ops_cal_action_ds_fh as
select distinct campaign_id, ts + off as k
from (
    select cast(campaign_id as string) as campaign_id, unix_timestamp(create_log_time) as ts
    from open_dw.dwd_mkt_adv_fenghuo_operate_log_v2_ds
    where ds between to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -14, 'dd'), 'yyyymmdd')
                 and to_char(dateadd(to_date('${bizdate}','yyyymmdd'),   1, 'dd'), 'yyyymmdd')
      and campaign_id is not null
      and operator_feature <> 'fh.basead.strategy.budgetStrategyAdjust'
      and (log_trigger_type = 'MANUAL' or operator_feature = 'fh.basead.domain.campaignCopy')
) t
lateral view explode(array(-10,-9,-8,-7,-6,-5,-4,-3,-2,-1,0,1,2,3,4,5,6,7,8,9,10)) e as off
;

-- ---------------------------------------------------------------------------
-- 3. 广告类型补全：活动日报、活动状态快照（同时带出建活动日）
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_action_ds_ctype;
create table if not exists temp_ad_ai_sig_ops_cal_action_ds_ctype as
select cast(campaign_id as string) as campaign_id, max(sponsored_type) as st
from fenghuo_db.adv_eva_amzn_campaign_ds
where ds between to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -13, 'dd'), 'yyyymmdd') and '${bizdate}'
group by cast(campaign_id as string)
;

drop table if exists temp_ad_ai_sig_ops_cal_action_ds_cst;
create table if not exists temp_ad_ai_sig_ops_cal_action_ds_cst as
select cast(campaign_id as string) as campaign_id
      ,max(ad_type)                as st
      ,min(create_datetime)        as create_dt
from open_dw.adm_amazon_adv_camp_status_df
where ds = max_pt('open_dw.adm_amazon_adv_camp_status_df')
group by cast(campaign_id as string)
;

-- ---------------------------------------------------------------------------
-- 4. 滚动 14 天日志 + 动作大类 + 证据层分类
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_action_ds_lg;
create table if not exists temp_ad_ai_sig_ops_cal_action_ds_lg as
select a.tenant_id, a.tenant_name, a.marketplace_id, a.shop_id, a.seller_id, a.profile_id
      ,coalesce(
           case a.ad_type when 'SPONSORED_PRODUCTS' then 'SP' when 'SPONSORED_BRANDS' then 'SB' when 'SPONSORED_DISPLAY' then 'SD'
                          when 'SP' then 'SP' when 'SB' then 'SB' when 'SD' then 'SD'
                          when '商品推广' then 'SP' when '品牌推广' then 'SB' when '展示推广' then 'SD' end
          ,case c.st when 'SPONSORED_PRODUCTS' then 'SP' when 'SPONSORED_BRANDS' then 'SB' when 'SPONSORED_DISPLAY' then 'SD'
                     when 'SP' then 'SP' when 'SB' then 'SB' when 'SD' then 'SD'
                     when '商品推广' then 'SP' when '品牌推广' then 'SB' when '展示推广' then 'SD' end
          ,case c2.st when 'SPONSORED_PRODUCTS' then 'SP' when 'SPONSORED_BRANDS' then 'SB' when 'SPONSORED_DISPLAY' then 'SD'
                      when 'SP' then 'SP' when 'SB' then 'SB' when 'SD' then 'SD'
                      when '商品推广' then 'SP' when '品牌推广' then 'SB' when '展示推广' then 'SD' end) as ad_type
      ,cast(a.campaign_id as string) as campaign_id
      ,a.campaign_name, a.ad_group_id, a.ad_group_name
      ,a.entity_type, a.entity_id
      ,a.action_name, a.action_term, a.change_type, a.before_value, a.after_value
      ,a.operation_time, a.ds
      ,a.top_parent_asin, a.top_asin, a.row_id
      ,cast(a.if_action as int)          as if_action
      ,cast(a.if_trusteeship as int)     as if_trusteeship
      ,cast(a.if_ai_trusteeship as int)  as if_ai_trusteeship
      ,from_utc_timestamp(to_utc_timestamp(cast(a.operation_time as datetime), 'Asia/Shanghai'), p.tz) as local_time
      ,c2.create_dt
      -- 动作大类：与技能 events.sql 完全一致
      ,case when a.action_name in ('提高竞价','降低竞价','定向组提高竞价','定向组降低竞价','投放品提高竞价','投放品降低竞价') then '调价'
            when a.action_name in ('提高预算','降低预算')                                                                      then '预算'
            when a.action_name like '%Bid+%'                                                                                  then 'Bid+'
            when a.action_name like '否%'                                                                                     then '否词'
            when a.action_name in ('新增投放词','新增定向组','新增投放品')                                                     then '加词'
            when a.action_name in ('新建广告活动','新增广告组','新增推广品')                                                   then '建活动'
            when a.action_name like '暂停%' or a.action_name like '开启%'                                                      then '开停'
            else '其他' end as act_grp
      -- 证据层：与技能 events.sql 完全一致
      ,case when coalesce(cast(a.if_action as double),0) = 1 and a.action_name in ('提高预算','降低预算') then 'A1'
            when coalesce(cast(a.if_action as double),0) = 1 and coalesce(cast(a.if_trusteeship as double),0) = 1 then 'A3'
            when coalesce(cast(a.if_action as double),0) = 1 then 'M3'
            when f.campaign_id is not null then 'M1'
            else null end as ev_class
      ,if(weekday(to_date(a.ds,'yyyymmdd')) >= 5, 1, 0) as is_wkend
from fenghuo_db.adm_bi_adv_amazon_fenghuo_evalution_ds a
left join temp_ad_ai_sig_ops_cal_action_ds_prof  p  on a.profile_id = p.profile_id
left join temp_ad_ai_sig_ops_cal_action_ds_ctype c  on cast(a.campaign_id as string) = c.campaign_id
left join temp_ad_ai_sig_ops_cal_action_ds_cst   c2 on cast(a.campaign_id as string) = c2.campaign_id
left join temp_ad_ai_sig_ops_cal_action_ds_fh    f  on cast(a.campaign_id as string) = f.campaign_id
                                                   and unix_timestamp(to_date(a.operation_time,'yyyy-mm-dd hh:mi:ss')) = f.k
where a.ds between to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -13, 'dd'), 'yyyymmdd') and '${bizdate}'
;

-- ---------------------------------------------------------------------------
-- 5. 回改（is_revoke）、批量大小：需要同一对象的上一条动作
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_action_ds_lg2;
create table if not exists temp_ad_ai_sig_ops_cal_action_ds_lg2 as
select x.tenant_id, x.tenant_name, x.marketplace_id, x.shop_id, x.seller_id, x.profile_id, x.ad_type
      ,x.campaign_id, x.campaign_name, x.ad_group_id, x.ad_group_name, x.entity_type, x.entity_id
      ,x.action_name, x.action_term, x.change_type, x.before_value, x.after_value
      ,x.operation_time, x.ds, x.top_parent_asin, x.top_asin, x.row_id
      ,x.if_action, x.if_trusteeship, x.if_ai_trusteeship, x.local_time, x.create_dt, x.act_grp, x.ev_class, x.is_wkend
      ,x.hr, x.dir, x.av, x.p_dir, x.p_bv, x.p_ts
      ,case when x.dir <> 0 and x.p_dir = -x.dir and x.av is not null and x.p_bv is not null
             and abs(x.av - x.p_bv) < 0.011
             and (unix_timestamp(to_date(x.operation_time,'yyyy-mm-dd hh:mi:ss')) - x.p_ts) between 0 and 6 * 3600
            then 1 else 0 end as is_revoke
      ,case when x.dir <> 0 and x.p_dir = -x.dir and x.av is not null and x.p_bv is not null
             and abs(x.av - x.p_bv) < 0.011
             and (unix_timestamp(to_date(x.operation_time,'yyyy-mm-dd hh:mi:ss')) - x.p_ts) between 6 * 3600 and 3 * 86400
             and datediff(to_date(substr(x.operation_time,1,10),'yyyy-mm-dd')
                         ,to_date(substr(from_unixtime(x.p_ts),1,10),'yyyy-mm-dd'),'dd') <= 1
            then 1 else 0 end as is_rhythm
      ,cast(count(*) over (partition by x.profile_id, substr(x.operation_time,1,16), x.action_name) as int) as batch_size
from (
    select l.tenant_id, l.tenant_name, l.marketplace_id, l.shop_id, l.seller_id, l.profile_id, l.ad_type
          ,l.campaign_id, l.campaign_name, l.ad_group_id, l.ad_group_name, l.entity_type, l.entity_id
          ,l.action_name, l.action_term, l.change_type, l.before_value, l.after_value
          ,l.operation_time, l.ds, l.top_parent_asin, l.top_asin, l.row_id
          ,l.if_action, l.if_trusteeship, l.if_ai_trusteeship, l.local_time, l.create_dt, l.act_grp, l.ev_class, l.is_wkend
          ,hour(l.local_time) as hr
          ,case when l.action_name like '%提高%' then 1 when l.action_name like '%降低%' then -1 else 0 end as dir
          ,cast(l.after_value as double) as av
          ,lag(case when l.action_name like '%提高%' then 1 when l.action_name like '%降低%' then -1 else 0 end)
               over (partition by l.profile_id, l.campaign_id, l.ad_group_id, l.entity_id, l.act_grp order by l.operation_time) as p_dir
          ,lag(cast(l.before_value as double))
               over (partition by l.profile_id, l.campaign_id, l.ad_group_id, l.entity_id, l.act_grp order by l.operation_time) as p_bv
          ,lag(unix_timestamp(to_date(l.operation_time,'yyyy-mm-dd hh:mi:ss')))
               over (partition by l.profile_id, l.campaign_id, l.ad_group_id, l.entity_id, l.act_grp order by l.operation_time) as p_ts
    from temp_ad_ai_sig_ops_cal_action_ds_lg l
) x
;

-- ---------------------------------------------------------------------------
-- 6. 推断层：槽位（周末/工作日比）与活动重复度，只统计无证据的操作
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_action_ds_slot;
create table if not exists temp_ad_ai_sig_ops_cal_action_ds_slot as
select s.profile_id, s.act_grp, s.hr
      ,(s.n_we_ops / greatest(w.n_we,1)) / greatest(s.n_wd_ops / greatest(w.n_wd,1), 0.001) as ratio
      ,case when s.n_all < 20 then '稀疏'
            when (s.n_we_ops / greatest(w.n_we,1)) / greatest(s.n_wd_ops / greatest(w.n_wd,1), 0.001) >= 0.6  then '周末'
            when (s.n_we_ops / greatest(w.n_we,1)) / greatest(s.n_wd_ops / greatest(w.n_wd,1), 0.001) <= 0.15 then '工作日'
            else '混合' end as slot_kind
from (
    select profile_id, act_grp, hr
          ,count(*) as n_all
          ,sum(is_wkend) as n_we_ops
          ,count(*) - sum(is_wkend) as n_wd_ops
    from temp_ad_ai_sig_ops_cal_action_ds_lg2
    where ev_class is null
    group by profile_id, act_grp, hr
) s
cross join (
    select sum(if(wk = 1, 1, 0)) as n_we, sum(if(wk = 0, 1, 0)) as n_wd
    from (select distinct ds, is_wkend as wk from temp_ad_ai_sig_ops_cal_action_ds_lg2) d
) w
;

drop table if exists temp_ad_ai_sig_ops_cal_action_ds_rep;
create table if not exists temp_ad_ai_sig_ops_cal_action_ds_rep as
select campaign_id, act_grp, hr, cast(count(distinct ds) as int) as rep_days
from temp_ad_ai_sig_ops_cal_action_ds_lg2
where ev_class is null
group by campaign_id, act_grp, hr
;

-- ---------------------------------------------------------------------------
-- 7. 当天日志：最终分类 + 归一动作 + 评估对象
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_action_ds_res;
create table if not exists temp_ad_ai_sig_ops_cal_action_ds_res as
select r.tenant_id, r.tenant_name, r.marketplace_id, r.shop_id, r.seller_id, r.profile_id, r.ad_type
      ,r.campaign_id, r.campaign_name, r.ad_group_id, r.ad_group_name, r.entity_type, r.entity_id
      ,r.action_name, r.action_term, r.change_type, r.before_value, r.after_value
      ,r.operation_time, r.ds, r.top_parent_asin, r.top_asin, r.row_id
      ,r.if_action, r.if_trusteeship, r.if_ai_trusteeship, r.local_time, r.create_dt, r.act_grp, r.ev_class, r.is_wkend
      ,r.hr, r.dir, r.av, r.p_dir, r.p_bv, r.p_ts, r.is_revoke, r.is_rhythm, r.batch_size
      ,r.slot_kind, r.slot_ratio, r.rep_days, r.op_class, r.is_human
      ,r.action_type, r.action_direction, r.before_num
      ,md5(concat_ws('|', nvl(r.tenant_id,''), nvl(r.profile_id,''), nvl(r.campaign_id,''), nvl(r.entity_type,''), nvl(r.entity_id,'')
                        , nvl(r.action_name,''), nvl(r.action_term,''), nvl(r.operation_time,'')
                        , nvl(r.before_value,''), nvl(r.after_value,''), nvl(r.row_id,''))) as action_id
      ,case when r.entity_type in ('KEYWORD','PRODUCT_TARGETING')
             and r.action_type in ('BID_UP','BID_DOWN','PAUSE','ENABLE') then 'TARGET' else 'CAMPAIGN' end as obj_type
      ,case when r.entity_type in ('KEYWORD','PRODUCT_TARGETING')
             and r.action_type in ('BID_UP','BID_DOWN','PAUSE','ENABLE') then r.entity_id else r.campaign_id end as obj_id
from (
    select l.tenant_id, l.tenant_name, l.marketplace_id, l.shop_id, l.seller_id, l.profile_id, l.ad_type
          ,l.campaign_id, l.campaign_name, l.ad_group_id, l.ad_group_name, l.entity_type, l.entity_id
          ,l.action_name, l.action_term, l.change_type, l.before_value, l.after_value
          ,l.operation_time, l.ds, l.top_parent_asin, l.top_asin, l.row_id
          ,l.if_action, l.if_trusteeship, l.if_ai_trusteeship, l.local_time, l.create_dt, l.act_grp, l.ev_class, l.is_wkend
          ,l.hr, l.dir, l.av, l.p_dir, l.p_bv, l.p_ts, l.is_revoke, l.is_rhythm, l.batch_size
          ,s.slot_kind, s.ratio as slot_ratio, p.rep_days
          ,case when l.ev_class is not null then l.ev_class
                when s.slot_kind = '周末' and coalesce(p.rep_days,0) >= 10 then 'T1'
                when s.slot_kind = '周末'                                  then 'T2'
                when coalesce(p.rep_days,0) >= 10                          then 'T3'
                when s.slot_kind = '工作日'                                then 'H'
                else 'U' end as op_class
          ,case when l.ev_class in ('M1','M3') then 1
                when l.ev_class in ('A1','A3') then 0
                when s.slot_kind = '周末' or coalesce(p.rep_days,0) >= 10 then 0
                when s.slot_kind = '工作日' then 1
                else null end as is_human
          ,case when l.action_name in ('提高竞价','定向组提高竞价','投放品提高竞价') then 'BID_UP'
                when l.action_name in ('降低竞价','定向组降低竞价','投放品降低竞价') then 'BID_DOWN'
                when l.action_name = '提高预算' then 'BUDGET_UP'
                when l.action_name = '降低预算' then 'BUDGET_DOWN'
                when l.action_name like '%Bid+%' then 'SET_PLACEMENT_BID'
                when l.action_name like '否%'    then 'ADD_NEGATIVE'
                when l.action_name in ('新增投放词','新增定向组','新增投放品') then 'ADD_TARGET'
                when l.action_name in ('新建广告活动','新增广告组','新增推广品') then 'CREATE'
                when l.action_name like '暂停%' then 'PAUSE'
                when l.action_name like '开启%' then 'ENABLE'
                else 'OTHER' end as action_type
          ,case when l.dir = 1 then 'UP' when l.dir = -1 then 'DOWN' else 'NA' end as action_direction
          ,case when l.before_value rlike '^-?[0-9]+([.][0-9]+)?$' then cast(l.before_value as double) end as before_num
    from temp_ad_ai_sig_ops_cal_action_ds_lg2 l
    left join temp_ad_ai_sig_ops_cal_action_ds_slot s on l.profile_id = s.profile_id and l.act_grp = s.act_grp and l.hr = s.hr
    left join temp_ad_ai_sig_ops_cal_action_ds_rep  p on l.campaign_id = p.campaign_id and l.act_grp = p.act_grp and l.hr = p.hr
    where l.ds = '${bizdate}'
) r
;

-- ---------------------------------------------------------------------------
-- 8. Agent 回写匹配：等值键 + 时间窗，日志行与回写各自只配一次
--    回写日期展开 0/+1 天，覆盖跨零点的情况
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_action_ds_agent_key;
create table if not exists temp_ad_ai_sig_ops_cal_action_ds_agent_key as
select g.agent_log_id, g.tenant_id, g.profile_id, g.campaign_id, g.entity_type, g.entity_id, g.action_type
      ,g.diagnosis_code, g.flow_id, g.process_id, g.step_no
      ,g.event_time_bj
      ,to_char(dateadd(to_date(g.event_date_bj,'yyyy-mm-dd'), d.off, 'dd'), 'yyyy-mm-dd') as join_date_bj
from fenghuo_db.ad_ai_sig_ops_cal_agent_log_ds g
lateral view explode(array(0,1)) d as off
where g.ds between to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -1, 'dd'), 'yyyymmdd') and '${bizdate}'
  and g.record_type = 'ACTION'
  and g.exec_status in ('SUBMITTED','SUCCESS')
;

drop table if exists temp_ad_ai_sig_ops_cal_action_ds_agent_hit;
create table if not exists temp_ad_ai_sig_ops_cal_action_ds_agent_hit as
select action_id, agent_log_id, diagnosis_code, flow_id, process_id, step_no
from (
    select m.action_id, m.agent_log_id, m.diagnosis_code, m.flow_id, m.process_id, m.step_no, m.diff_sec, m.rn_log
          ,row_number() over (partition by m.agent_log_id order by m.diff_sec) as rn_agent
    from (
        select a.action_id, k.agent_log_id, k.diagnosis_code, k.flow_id, k.process_id, k.step_no
              ,abs(unix_timestamp(to_date(a.operation_time,'yyyy-mm-dd hh:mi:ss'))
                 - unix_timestamp(to_date(k.event_time_bj,'yyyy-mm-dd hh:mi:ss'))) as diff_sec
              ,row_number() over (partition by a.action_id
                                  order by abs(unix_timestamp(to_date(a.operation_time,'yyyy-mm-dd hh:mi:ss'))
                                             - unix_timestamp(to_date(k.event_time_bj,'yyyy-mm-dd hh:mi:ss')))) as rn_log
        from temp_ad_ai_sig_ops_cal_action_ds_res a
        join temp_ad_ai_sig_ops_cal_action_ds_agent_key k
          on  a.tenant_id   = k.tenant_id
         and  a.profile_id  = k.profile_id
         and  a.campaign_id = k.campaign_id
         and  a.entity_type = k.entity_type
         and  nvl(a.entity_id,'') = nvl(k.entity_id,'')
         and  a.action_type = k.action_type
         and  substr(a.operation_time,1,10) = k.join_date_bj
        where unix_timestamp(to_date(a.operation_time,'yyyy-mm-dd hh:mi:ss'))
            - unix_timestamp(to_date(k.event_time_bj,'yyyy-mm-dd hh:mi:ss')) between -60 and 1800
    ) m
    where m.rn_log = 1
) z
where rn_agent = 1
;

-- ---------------------------------------------------------------------------
-- 9. 写入当天分区
-- ---------------------------------------------------------------------------
insert overwrite table ad_ai_sig_ops_cal_action_ds partition (ds = '${bizdate}')
select
    r.action_id
   ,r.tenant_id, r.tenant_name, r.marketplace_id, r.shop_id, r.seller_id, r.profile_id
   ,r.ad_type, r.campaign_id, r.campaign_name, r.ad_group_id, r.ad_group_name
   ,r.entity_type, r.entity_id
   ,r.obj_type, r.obj_id
   ,concat_ws('|', r.tenant_id, r.profile_id, r.obj_type, r.obj_id) as obj_key
   ,r.action_name, r.act_grp, r.action_type, r.action_direction, r.action_term, r.change_type
   ,r.before_value, r.after_value, r.before_num, r.av as after_num
   ,r.av - r.before_num as delta_num
   ,case when r.before_num is not null and r.before_num <> 0 then (r.av - r.before_num) / r.before_num end as delta_pct
   ,r.if_action, r.if_trusteeship, r.if_ai_trusteeship
   ,r.ev_class, r.slot_kind, r.slot_ratio, r.rep_days, r.op_class, r.is_human
   ,case when h.agent_log_id is not null      then 'AGENT'
         when r.op_class in ('M1','M3','H')      then 'MANUAL'
         when r.op_class in ('A1','A3')          then 'SYSTEM'
         when r.op_class in ('T1','T2','T3')     then 'AUTO_RULE'
         else 'UNKNOWN' end as action_source
   ,r.is_revoke, r.is_rhythm, r.batch_size
   ,if(r.act_grp in ('加词','建活动','否词') and r.create_dt is not null
       and (to_char(r.create_dt,'yyyy-mm-dd') = substr(r.operation_time,1,10)
            or to_char(r.create_dt,'yyyy-mm-dd') = to_char(r.local_time,'yyyy-mm-dd')), 1, 0) as is_create_day
   ,r.operation_time                          as action_time_bj
   ,substr(r.operation_time,1,10)             as action_date_bj
   ,to_char(r.local_time,'yyyy-mm-dd hh24:mi:ss') as action_time_site
   ,to_char(r.local_time,'yyyy-mm-dd')        as action_date_site
   ,r.top_asin, r.top_parent_asin
   ,h.agent_log_id
   ,h.diagnosis_code
   ,h.process_id
   ,h.step_no
   ,r.row_id as raw_row_id
   ,h.flow_id
from temp_ad_ai_sig_ops_cal_action_ds_res r
left join temp_ad_ai_sig_ops_cal_action_ds_agent_hit h
  on r.action_id = h.action_id
;
