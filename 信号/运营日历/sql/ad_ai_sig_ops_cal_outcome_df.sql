-- ============================================================================
-- 表名  : ad_ai_sig_ops_cal_outcome_df
-- 中文名: 动作效果评估（运营日历 · 效果配对层）
-- 粒度  : 动作 × 评估窗口（7/14/28 天）
-- 分区  : ds = 快照日期
-- 上游  : fenghuo_db.ad_ai_sig_ops_cal_action_ds（近 45 天分区）
--         fenghuo_db.adv_eva_amzn_target_df（投放对象效果，快照）
--         fenghuo_db.adv_eva_amzn_sku_df（活动效果 + 全店同期基准，快照）
--         fenghuo_db.ad_ai_cdm_dwd_sp_adgroup_adproduct_searchterm_ds（SP 搜索词日表现，仅 ADD_NEGATIVE 用）
-- 下游  : ad_ai_sig_ops_cal_memory_df / 信号层 S7 校准 / 知识库策略优化
-- 临时表: temp_ad_ai_sig_ops_cal_outcome_df_xxx，每次先 drop 再 create（按天调度，前一天的临时表被当天任务自动清理）；
--         同名临时表不分区，并行回填多个 bizdate 会互相覆盖，回填请串行
-- 说明  : 1) 对象效果配对：obj_type=TARGET（调价、暂停/开启投放词(品)）走 target 表，
--            ADD_NEGATIVE（否词(广告组)/否词(广告活动)/否品）走搜索词表，对象为“范围(广告组或活动)×词”，
--            perf_level=SEARCH_TERM；其余 CAMPAIGN/AD_GROUP 类走活动汇总；
--            对象侧无数据时该动作无 pre/post 行（ADD_NEGATIVE 例外：观察期走完后 post 无数据补 0，见第 5 步）；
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

-- 步骤索引（按执行顺序，便于人工审核时逐段定位）:
--   1. win       评估窗口常量 7/14/28 天
--   2. act       取近 45 天待评估动作，并对齐到“动作日”
--   3. perf_obj  对象级日表现（TARGET 层 + CAMPAIGN 层），供前后窗口取数
--   4. pre       动作前窗口汇总（不含动作当天）
--   5. post      动作后窗口汇总（不含动作当天）；5b 为 ADD_NEGATIVE 在观察期走完后 post 无数据补 0
--   6. base_daily 全店日汇总（租户级，只取 CAMPAIGN 层避免与 TARGET 重复计）
--   7. base      全店同期基线的前后汇总（对照用）
--   8. 结果写入  计算比率、lift、verdict 并写当天分区
--
-- 补充说明（上半部分“说明”未覆盖的两条）:
--   5) 除 is_revoke=0、action_type<>'OTHER' 外，还排除 is_rhythm=1 的动作：
--      节律摆动是“每日调回基准值”的重复动作（见 action_ds 同名字段），
--      它不是一次独立判断，纳入会把同一套节奏重复计成多次效果。
--   6) 未引用 event_df，大促周的动作照常评估，见上方“已知问题”。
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
,perf_level         string comment '效果取数层级 TARGET/CAMPAIGN/SEARCH_TERM（ADD_NEGATIVE 为搜索词级）'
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

-- ---------------------------------------------------------------------------
-- 1. win：评估窗口常量
--    作用：把 7/14/28 三个窗口展开成 3 行，后续与动作 cross join 得到
--          “每个动作 × 每个窗口”的评估行。
--    口径：窗口天数同时用于 pre 与 post，两侧等长，便于比较前后变化。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_win;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_win as
    select 7 as win_days union all select 14 union all select 28
;

-- ---------------------------------------------------------------------------
-- 2. act：待评估动作清单
--    作用：从动作表取近 45 天动作，只保留可评估的，并算出“动作日” ad。
--    取数范围：action_ds 的 ds 在 [bizdate-45, bizdate]。
--              取 45 天是因为最长窗口 28 天，动作后还要留出完整观察期，
--              再短会让近期的动作没有 post 数据。
--    过滤条件：
--      is_revoke = 0        还原类动作不是新判断（改回上一次的值），不评估
--      is_rhythm = 0        节律摆动（每日固定调回基准值）同理，不评估
--      action_type <> 'OTHER'  未映射的动作没有判定规则，无法评估
--      action_date 非空     没有日期就无法定位前后窗口
--    动作日 ad：优先取站点当地日期，为空时回退北京日期。
--    对象键 perf_key：即 action_ds 的 obj_key，格式 tenant|profile|obj_type|obj_id，
--                     与第 3 步 perf_obj 产出的键格式一致，第 4/5 步按它关联。
--    perf_level：取动作表的 obj_type（TARGET/CAMPAIGN），决定该动作的效果从哪一层取数。
--                ADD_NEGATIVE 例外：动作表里它按 CAMPAIGN 层记，这里改为 SEARCH_TERM，
--                对象键 = tenant|profile|SEARCH_TERM|范围类型|范围ID|小写词。
--                范围：否词(广告活动) 取 campaign_id，否词(广告组)/否品 取 ad_group_id；
--                词：action_term 转小写去空格（否品的 ASIN 在搜索词表里是小写 b0...）。
--                action_term 或范围 ID 为空时 perf_key 为空，取不到数，判 INCONCLUSIVE。
--                neg_scope_type/neg_scope_id/neg_term 供第 3 步只抽取这些词的表现，避免扫全量搜索词。
-- ---------------------------------------------------------------------------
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
          ,case when a.action_type = 'ADD_NEGATIVE' then 'SEARCH_TERM' else a.obj_type end as perf_level
          ,case when a.action_type = 'ADD_NEGATIVE'
                then case when nullif(trim(a.action_term),'') is not null
                           and (case when a.action_name = '否词(广告活动)' then a.campaign_id else a.ad_group_id end) is not null
                          then concat_ws('|', a.tenant_id, a.profile_id, 'SEARCH_TERM'
                                        ,case when a.action_name = '否词(广告活动)' then 'CAMPAIGN' else 'AD_GROUP' end
                                        ,case when a.action_name = '否词(广告活动)' then a.campaign_id else a.ad_group_id end
                                        ,lower(trim(a.action_term))) end
                else a.obj_key end as perf_key
          ,case when a.action_type = 'ADD_NEGATIVE' and nullif(trim(a.action_term),'') is not null
                then case when a.action_name = '否词(广告活动)' then 'CAMPAIGN' else 'AD_GROUP' end end as neg_scope_type
          ,case when a.action_type = 'ADD_NEGATIVE' and nullif(trim(a.action_term),'') is not null
                then case when a.action_name = '否词(广告活动)' then a.campaign_id else a.ad_group_id end end as neg_scope_id
          ,case when a.action_type = 'ADD_NEGATIVE' then lower(trim(a.action_term)) end as neg_term
    from fenghuo_db.ad_ai_sig_ops_cal_action_ds a
    where a.ds >= to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -45, 'dd'), 'yyyymmdd')
      and a.ds <= '${bizdate}'
      and a.is_revoke = 0
      and nvl(a.is_rhythm, 0) = 0
      and a.action_type <> 'OTHER'
      and coalesce(nullif(a.action_date_site,''), a.action_date_bj) is not null
;

-- ---------------------------------------------------------------------------
-- 3. perf_obj：对象级日表现
--    作用：把两种粒度的日表现统一成同一套列，供第 4/5 步按对象键取数。
--    两段 union all：
--      TARGET   层取 adv_eva_amzn_target_df，键 tenant|profile|TARGET|target_id
--               —— 用于调价、暂停/开启投放词(品)等对象级动作
--      CAMPAIGN 层取 adv_eva_amzn_sku_df，键 tenant|profile|CAMPAIGN|campaign_id
--               —— 用于预算、建活动、否词等活动级动作
--    取数范围：ds=当天分区，report_date 近 180 天。
--              180 天是为了让早期动作也有前后窗口，同时控制扫描量。
--    注意：同一 (租户, 站点, 对象) 每天只出一行（已 group by 到天），
--          所以第 4/5 步的区间 join 不会因重复行把指标放大。
--    obj_key 里带 perf_level，TARGET 与 CAMPAIGN 的 ID 即使字符串相同也不会串。
--    第三、四段 SEARCH_TERM（仅供 ADD_NEGATIVE）：取 SP 搜索词日表现，ds 即报表日期
--      （已用 target_df 同日花费核对：去重后相差约 2%，两者对得上）。
--      ⚠ 搜索词表粒度是“广告组×广告产品×关键词×搜索词”，同一搜索词的花费/点击/订单
--        会按广告产品数重复出现（实测 13571 组重复，值完全相同），直接 sum 会放大数倍到数十倍。
--        所以先按 (广告组, 关键词ID, 搜索词, 日) 取 max 去重，再汇总到 (范围, 词, 日)。
--      只抽取第 2 步动作里出现过的 (范围, 词)，范围分广告组/活动两种，取数窗口 80 天
--      （表生命周期 90 天；动作最早 45 天前 + 前窗 28 天 = 73 天）。
--      该表只有 SP，SB/SD 的否词在此取不到数，会判 INCONCLUSIVE。
-- ---------------------------------------------------------------------------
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
    union all
    select tenant_id, profile_id
          ,concat_ws('|', tenant_id, profile_id, 'SEARCH_TERM', 'AD_GROUP', ad_group_id, term) as obj_key
          ,'SEARCH_TERM' as perf_level
          ,d
          ,sum(impr) as impr, sum(clk) as clk, sum(cost) as cost, sum(ord) as ord, sum(sales) as sales
    from (
        select s.tenant_id, s.profile_id, s.ad_group_id, lower(trim(s.search_term)) as term, s.keyword_id
              ,to_date(s.ds, 'yyyymmdd') as d
              ,max(s.impressions) as impr, max(s.clicks) as clk, max(s.cost) as cost
              ,max(s.purchases) as ord, max(s.sale_amt) as sales
        from fenghuo_db.ad_ai_cdm_dwd_sp_adgroup_adproduct_searchterm_ds s
        join (select distinct tenant_id, profile_id, neg_scope_id, neg_term
              from temp_ad_ai_sig_ops_cal_outcome_df_act
              where neg_scope_type = 'AD_GROUP' and neg_scope_id is not null and neg_term is not null) k
          on  s.tenant_id = k.tenant_id and s.profile_id = k.profile_id
         and  s.ad_group_id = k.neg_scope_id and lower(trim(s.search_term)) = k.neg_term
        where s.ds >= to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -80, 'dd'), 'yyyymmdd')
          and s.ds <= '${bizdate}'
        group by s.tenant_id, s.profile_id, s.ad_group_id, lower(trim(s.search_term)), s.keyword_id, to_date(s.ds, 'yyyymmdd')
    ) x
    group by tenant_id, profile_id, ad_group_id, term, d
    union all
    select tenant_id, profile_id
          ,concat_ws('|', tenant_id, profile_id, 'SEARCH_TERM', 'CAMPAIGN', campaign_id, term) as obj_key
          ,'SEARCH_TERM' as perf_level
          ,d
          ,sum(impr) as impr, sum(clk) as clk, sum(cost) as cost, sum(ord) as ord, sum(sales) as sales
    from (
        select s.tenant_id, s.profile_id, s.campaign_id, s.ad_group_id, lower(trim(s.search_term)) as term, s.keyword_id
              ,to_date(s.ds, 'yyyymmdd') as d
              ,max(s.impressions) as impr, max(s.clicks) as clk, max(s.cost) as cost
              ,max(s.purchases) as ord, max(s.sale_amt) as sales
        from fenghuo_db.ad_ai_cdm_dwd_sp_adgroup_adproduct_searchterm_ds s
        join (select distinct tenant_id, profile_id, neg_scope_id, neg_term
              from temp_ad_ai_sig_ops_cal_outcome_df_act
              where neg_scope_type = 'CAMPAIGN' and neg_scope_id is not null and neg_term is not null) k
          on  s.tenant_id = k.tenant_id and s.profile_id = k.profile_id
         and  s.campaign_id = k.neg_scope_id and lower(trim(s.search_term)) = k.neg_term
        where s.ds >= to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -80, 'dd'), 'yyyymmdd')
          and s.ds <= '${bizdate}'
        group by s.tenant_id, s.profile_id, s.campaign_id, s.ad_group_id, lower(trim(s.search_term)), s.keyword_id, to_date(s.ds, 'yyyymmdd')
    ) y
    group by tenant_id, profile_id, campaign_id, term, d
;

-- ---------------------------------------------------------------------------
-- 4. pre：动作前窗口汇总
--    作用：每个动作在每个窗口下，汇总对象自身在动作前的曝光/点击/花费/订单/销售额。
--    窗口：[ad - win_days, ad - 1]，即动作前一天往前数 win_days 天，**不含动作当天**。
--    关联：动作 × 窗口 cross join 后，按 (租户, 站点, 对象键) 等值 + 日期区间取值。
--          这里的区间条件是 join 条件的一部分，MaxCompute 允许，
--          但整段依赖 perf_obj 已按天聚合，成本才可控。
--    注意：对象在窗口内没有表现时不会出行（不是 0），
--          这种情况在第 8 步会被判为 INCONCLUSIVE，而不是当成“前后都是 0”。
-- ---------------------------------------------------------------------------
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

-- ---------------------------------------------------------------------------
-- 5. post：动作后窗口汇总
--    作用与第 4 步对称，窗口为 [ad + 1, ad + win_days]，同样**不含动作当天**。
--    为什么前后都不含动作当天：动作当天往往是半程生效（例如上午改价），
--          把它计入哪一侧都会污染该侧，所以两侧都排除。
--    注意：动作发生在近期、观察期还没走完时，post 只汇总到有数据的那天为止，
--          数据不会被补 0，但 post 的实际天数会短于 win_days。
--          这种行仍会参与判定，审核时需结合 action_date_site 与 evaluated_at 判断观察期是否走完。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_post_raw;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_post_raw as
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

-- 5b. 搜索词数据截止日 + post 补零（仅 ADD_NEGATIVE）
--    为什么要补零：否词生效后，该词在范围内不再产生花费，搜索词表里就没有 post 行；
--          “没有 post 行”恰恰是拦截成功，不能像其他类型那样判 INCONCLUSIVE。
--    什么时候才能补零：post 窗口 [ad+1, ad+win_days] 的最后一天必须已有搜索词分区
--          （ad + win_days <= 分区最新日期）。窗口没走完时，没行可能只是数据还没到，
--          补零会把“数据延迟”误判成“拦截成功”，此时第 8 步判 INCONCLUSIVE。
--    注意：搜索词分区通常比 bizdate 晚 1~2 天，近期的否词动作会因此暂时判 INCONCLUSIVE。
drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_st_cut;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_st_cut as
    select to_date(max_pt('fenghuo_db.ad_ai_cdm_dwd_sp_adgroup_adproduct_searchterm_ds'), 'yyyymmdd') as max_d
;

drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_post;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_post as
    select action_id, win_days
          ,cast(post_impr as bigint) as post_impr, cast(post_clicks as bigint) as post_clicks
          ,cast(post_cost as double) as post_cost
          ,cast(post_orders as bigint) as post_orders, cast(post_sales as double) as post_sales
    from temp_ad_ai_sig_ops_cal_outcome_df_post_raw
    union all
    select a.action_id, w.win_days
          ,cast(0 as bigint) as post_impr, cast(0 as bigint) as post_clicks
          ,cast(0 as double) as post_cost
          ,cast(0 as bigint) as post_orders, cast(0 as double) as post_sales
    from temp_ad_ai_sig_ops_cal_outcome_df_act a
    cross join temp_ad_ai_sig_ops_cal_outcome_df_win w
    cross join temp_ad_ai_sig_ops_cal_outcome_df_st_cut c
    join temp_ad_ai_sig_ops_cal_outcome_df_pre pr
      on pr.action_id = a.action_id and pr.win_days = w.win_days
    left join temp_ad_ai_sig_ops_cal_outcome_df_post_raw r
      on r.action_id = a.action_id and r.win_days = w.win_days
    where a.perf_level = 'SEARCH_TERM'
      and r.action_id is null
      and dateadd(a.ad, w.win_days, 'dd') <= c.max_d
;

-- ---------------------------------------------------------------------------
-- 6. base_daily：全店日汇总（对照基线）
--    作用：按 (租户, 日期) 汇总全店花费与订单，作为“同期大盘”。
--    为什么只取 perf_level='CAMPAIGN'：perf_obj 里 TARGET 行是活动内投放词的表现，
--          与 CAMPAIGN 行是同一批花费的不同切分，两层相加会重复计数。
--          只取 CAMPAIGN 层即“全店一次”。
--    注意：这里不区分站点 profile，基线的口径是“同租户全店”，
--          不是“同租户同站点”，与设计文档 3.4 的 v1 口径一致。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_base_daily;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_base_daily as
    select tenant_id, d, sum(cost) as cost, sum(ord) as ord
    from temp_ad_ai_sig_ops_cal_outcome_df_perf_obj
    where perf_level = 'CAMPAIGN'
    group by tenant_id, d
;

-- ---------------------------------------------------------------------------
-- 7. base：全店同期基线的前后汇总
--    作用：每个动作在每个窗口下，汇总全店在动作前后两段的花费与订单。
--    ⚠ 口径差异（已知，未修）：本步 post 用 b.d >= a.ad，**包含动作当天**；
--          而第 5 步对象 post 用 ad+1 起，不含动作当天。
--          即基线窗口比对象窗口多 1 天（win=7 时是 8 天对 7 天）。
--          影响：base_*_pct 与 delta_*_pct 不是严格同窗口，lift 会有小幅偏差。
--          未现在改的原因：改动会平移所有 lift 与 verdict 的取值，需要和 S7 校准一起做。
--          若后续修正，改 b.d > a.ad 即可与第 5 步对齐。
--    窗口上界：两端都到 ad + win_days，即 [ad - win, ad + win]。
-- ---------------------------------------------------------------------------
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

-- ---------------------------------------------------------------------------
-- 8. 结果写入：计算比率、lift、verdict
--    输入：动作 × 窗口（第 2、1 步）左关联 pre / post / base（第 4/5/7 步）。
--          用 left join 是刻意的：没有对象的行也要保留，判 INCONCLUSIVE，
--          否则“动作后完全没数据”会被静默丢掉，而这恰恰是最需要看的情况。
--
--    8.1 比率列
--      pre_acos / post_acos     花费 / 广告销售额；销售额为 0 时留空
--      delta_*_pct              对象自身前后变化率；pre 为 0 时留空（不做除零、不补 0）
--
--    8.2 对照列（base_* / lift_*）
--      base_cost_pct / base_orders_pct  全店同期变化率，即“大盘涨跌”
--      lift_orders_pct = 对象订单变化率 - 全店订单变化率
--      lift_cost_pct   = 对象花费变化率 - 全店花费变化率
--      说明：扣掉大盘是为了不让促销季/整体流量波动被算成动作效果；
--            这是 v1 的粗对照，不是 1:1 同状态匹配（设计文档 3.4 口径限制 1）。
--
--    8.3 verdict 判定顺序（自上而下，命中即停，顺序不可随意调换）
--      ① 动作前或动作后完全没有表现数据            → INCONCLUSIVE
--      ② 前后曝光都 < 100                          → INCONCLUSIVE（样本太小，不下结论）
--      ③ 加价类（BID_UP/BUDGET_UP/ADD_TARGET/SET_PLACEMENT_BID）
--           订单变多 且 有销售额 且 ACOS 上浮 ≤ 10% → EFFECTIVE
--      ④ 加价类，订单不涨 且 动作前有花费 且 花费上涨 ≥ 30% → HARMED（钱多花了没带来订单）
--           用花费而非 ACOS 判断：post 销售额为 0 时 ACOS 无定义，花费口径不丢这种最差情况
--      ⑤ 降价类（BID_DOWN），订单下降 ≥ 30%         → HARMED（先于 ⑥ 判定）
--      ⑥ 降价类，ACOS 下降 ≥ 5%                     → EFFECTIVE
--      ⑦ 暂停/降预算类（PAUSE/BUDGET_DOWN）
--           花费下降 ≥ 5% 且 订单下降 < 10%          → EFFECTIVE
--      ⑧ 暂停/降预算类，订单下降 ≥ 30%              → HARMED
--      ⑨ 其余（含 CREATE/ENABLE 这些尚无规则的类型）→ INEFFECTIVE
--      ADD_NEGATIVE 单独走一套，写在 CASE 最前面，不经过上面的 ①②（见下方 8.3b）
--      注意：⑤ 必须排在 ⑥ 前面——降价后 ACOS 好看但订单被打掉 30% 以上，是“伤害”而不是“有效”。
--            ③④⑤⑥⑦⑧ 的阈值（10%/30%/30%/5%/5%·10%/30%）都是 v1 设计值，未经回测，
--            需按租户用 S7 校准（设计文档待确认第 5 条）。
--            CREATE/ENABLE 暂无规则，落入 ⑨ 的 INEFFECTIVE 不代表“真的无效”，下游统计时需区分。
--
--    8.3b ADD_NEGATIVE 判定（对象 = 范围×搜索词，pre/post 是该词在该范围内的表现）
--      动作：否词(广告组)、否词(广告活动)、否品（日志里 entity_type 都是 NEGATIVE_KEYWORD，
--            change_type=CREATED；否品的 action_term 是 ASIN；日志不含匹配类型，看不出精确/词组否定）
--      业务逻辑：否词的目的是止住“没产出的花费”，同时不误伤出单词。所以先看有没有拦住，
--                再看被拦的词值不值得拦。
--      ① 动作前没有该词表现，或点击 < 5         → INCONCLUSIVE（预防性否词/样本不足，无从评价；
--                                                  单租户试算约 97% 的否词动作落在这里，其中 92% 是动作前完全没有该词）
--      ② 观察期没走完（ad+win_days 晚于搜索词表最新分区）→ INCONCLUSIVE（防止把数据延迟当成拦截成功）
--      ③ 动作后花费 > 动作前花费 × 20%          → INEFFECTIVE（没拦住：花费没降够 80%）
--      ④ 拦住了，且动作前无订单                  → EFFECTIVE（止住无产出花费）
--      ⑤ 拦住了，有订单，动作前 ACOS ≥ 100%      → EFFECTIVE（拦的是亏钱词）
--      ⑥ 拦住了，有订单，动作前 ACOS ≤ 30%       → HARMED（拦掉了一个表现很好的出单词）
--      ⑦ 其余（有订单，ACOS 在 30%~100% 之间）   → INEFFECTIVE（拦了，但不能判定对错）
--      “动作后无数据”在这里不是 INCONCLUSIVE：观察期走完后第 5b 步补 0，视为拦住。
--      限制：只衡量“这个词本身”，花费可能转移到相近词上，不等于整体花费下降；
--            否品只看 ASIN 作为搜索词的花费，商品详情页展位的花费在 target 表里，这里没有；
--            搜索词表只有 SP；campaign 级否词实测样本很少（单租户 6 天仅 12 条），规则未经验证；
--            20% / 5 次点击 / 30% / 100% 是 v1 设计值，用单租户试算过分布（拦住的占绝大多数），未回测。
--
--    8.4 evaluated_at
--      写分区日期 bizdate，不是动作的实际评估时间。
-- ---------------------------------------------------------------------------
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
        when a.action_type = 'ADD_NEGATIVE' then
             case when pr.action_id is null or nvl(pr.pre_clicks,0) < 5                       then 'INCONCLUSIVE'
                  when dateadd(a.ad, w.win_days, 'dd') > c.max_d                              then 'INCONCLUSIVE'
                  when po.action_id is null                                                   then 'INCONCLUSIVE'
                  when nvl(po.post_cost,0) > nvl(pr.pre_cost,0) * 0.20                        then 'INEFFECTIVE'
                  when nvl(pr.pre_orders,0) = 0                                               then 'EFFECTIVE'
                  when pr.pre_sales > 0 and pr.pre_cost / pr.pre_sales >= 1.0                 then 'EFFECTIVE'
                  when pr.pre_sales > 0 and pr.pre_cost / pr.pre_sales <= 0.30                then 'HARMED'
                  else 'INEFFECTIVE' end
        when pr.action_id is null or po.action_id is null                                     then 'INCONCLUSIVE'
        when nvl(po.post_impr,0) < 100 and nvl(pr.pre_impr,0) < 100                          then 'INCONCLUSIVE'
        when a.action_type in ('BID_UP','BUDGET_UP','ADD_TARGET','SET_PLACEMENT_BID')
             and nvl(po.post_orders,0) > nvl(pr.pre_orders,0)
             and nvl(po.post_sales,0) > 0
             and (case when pr.pre_sales > 0 then (po.post_cost / po.post_sales) / (pr.pre_cost / pr.pre_sales) - 1 else 0 end) <= 0.10
                                                                                             then 'EFFECTIVE'
        when a.action_type in ('BID_UP','BUDGET_UP','ADD_TARGET','SET_PLACEMENT_BID')
             and nvl(po.post_orders,0) <= nvl(pr.pre_orders,0)
             and nvl(pr.pre_cost,0) > 0
             and nvl(po.post_cost,0) >= pr.pre_cost * 1.30                                   then 'HARMED'
        when a.action_type = 'BID_DOWN'
             and nvl(po.post_orders,0) < nvl(pr.pre_orders,0) * 0.70                         then 'HARMED'
        when a.action_type = 'BID_DOWN'
             and pr.pre_sales > 0 and po.post_sales > 0
             and (po.post_cost / po.post_sales) < (pr.pre_cost / pr.pre_sales) * 0.95        then 'EFFECTIVE'
        when a.action_type in ('PAUSE','BUDGET_DOWN')
             and nvl(po.post_cost,0) < nvl(pr.pre_cost,0) * 0.95
             and nvl(po.post_orders,0) >= nvl(pr.pre_orders,0) * 0.90                        then 'EFFECTIVE'
        when a.action_type in ('PAUSE','BUDGET_DOWN')
             and nvl(po.post_orders,0) < nvl(pr.pre_orders,0) * 0.70                         then 'HARMED'
        else 'INEFFECTIVE'
      end                                                                        as verdict
   ,'${bizdate}'                                                                 as evaluated_at
from temp_ad_ai_sig_ops_cal_outcome_df_act a
cross join temp_ad_ai_sig_ops_cal_outcome_df_win w
cross join temp_ad_ai_sig_ops_cal_outcome_df_st_cut c
left join temp_ad_ai_sig_ops_cal_outcome_df_pre  pr on pr.action_id = a.action_id and pr.win_days = w.win_days
left join temp_ad_ai_sig_ops_cal_outcome_df_post po on po.action_id = a.action_id and po.win_days = w.win_days
left join temp_ad_ai_sig_ops_cal_outcome_df_base b  on b.action_id  = a.action_id and b.win_days  = w.win_days
;
