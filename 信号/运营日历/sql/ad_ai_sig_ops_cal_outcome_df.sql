-- ============================================================================
-- 表名  : ad_ai_sig_ops_cal_outcome_df
-- 中文名: 动作效果评估（运营日历 · 效果配对层）
-- 粒度  : 动作 × 评估窗口（7/14/28 天）
-- 分区  : ds = 快照日期
-- 上游  : fenghuo_db.ad_ai_sig_ops_cal_action_ds（近 45 天分区）
--         fenghuo_db.adv_eva_amzn_target_df（投放对象效果，快照）
--         fenghuo_db.adv_eva_amzn_sku_df（活动效果 + 全店同期基准，快照）
--         fenghuo_db.adv_eva_amzn_term_df（搜索词日表现，快照，含 SP/SB；仅 ADD_NEGATIVE 算“被否词占比”用）
-- 下游  : ad_ai_sig_ops_cal_memory_df / 信号层 S7 校准 / 知识库策略优化
-- 临时表: temp_ad_ai_sig_ops_cal_outcome_df_xxx，每次先 drop 再 create（按天调度，前一天的临时表被当天任务自动清理）；
--         同名临时表不分区，并行回填多个 bizdate 会互相覆盖，回填请串行
-- 说明  : 1) 对象效果配对：obj_type=TARGET（调价、暂停/开启投放词(品)）走 target 表，
--            ADD_NEGATIVE（否词(广告组)/否词(广告活动)/否品）看“词所在的范围”：否词(广告活动) 取活动、
--            否词(广告组)/否品 取广告组，比较范围自身的前后变化（perf_level=AD_GROUP/CAMPAIGN）。
--            不能看词本身：否定后该词没有流量，前后无法比较。词只用来算“被否词占范围点击的比例”，
--            占比太小说明范围的变化不是它带来的，判 INCONCLUSIVE；
--            其余 CAMPAIGN/AD_GROUP 类动作走活动汇总；对象侧无数据时该动作无 pre/post 行；
--         2) 对照基准为“同租户同期全店变化”（base_*），不是 1:1 同状态匹配；
--            lift = 对象变化 - 全店同期变化，用于初步剔除大盘波动，正式 DiD 放在 v2；
--         3) 判定阈值是 v1 设计值，未经回测，需按租户用 S7 校准后再收紧；
--         4) 只评估 is_revoke = 0 且 action_type <> 'OTHER' 的动作；
--
-- 已知问题（2026-12-03 记录，暂不修改，详见设计文档 §8 问题记录表第 6 条）:
--   设计文档 3.2 节称”效果评估剔除大促周及前后各 1 周”，但本任务**没有引用
--   ad_ai_sig_ops_cal_event_df**，verdict 在大促周是照常算的。文档与代码不一致。
--   不现在改的原因：会改变 verdict 取值，进而影响 memory_df 的失败次数/出单率
--   统计与 S7 阈值校准，属语义变更，需先有回测或业务确认。
--   建议改法：新增 promo_overlap_days / promo_confounded 两列做”慎用”标记，
--   先不动 verdict 本身；memory_df 统计时排除 promo_confounded=1 的动作。
-- ============================================================================

-- 步骤索引（按执行顺序，便于人工审核时逐段定位）:
--   1. win       评估窗口常量 7/14/28 天
--   2. act       取近 45 天待评估动作，并对齐到“动作日”
--   2b. purpose  动作目的判定（purpose_code → metric_type）
--   3. perf_obj  对象级日表现（TARGET/CAMPAIGN/AD_GROUP 层 + 被否搜索词），供前后窗口取数
--   4. pre       动作前窗口汇总（不含动作当天）
--   5. post      动作后窗口汇总（不含动作当天）
--   6. base_daily 全店日汇总（租户级，只取 CAMPAIGN 层避免与 TARGET 重复计）
--   7. base      全店同期基线的前后汇总（对照用）
--   7b. neg_share 否词动作：同范围同一天被否的词，在动作前窗口占范围的点击/花费/订单
--   7c. data_cut  各租户活动表现最新日期（否词动作判“观察期走完”用）
--   8. 结果写入  计算比率、lift、verdict 并写当天分区
--
-- 表结构变更（2026-12-07）：末尾新增 neg_click_share / neg_cost / neg_orders 三列。
--   表已存在时 create table if not exists 不会改结构，先执行：
--   alter table ad_ai_sig_ops_cal_outcome_df add columns (
--     neg_click_share double comment '否词类：被否词动作前点击占范围点击的比例'
--    ,neg_cost double comment '否词类：被否词动作前花费'
--    ,neg_orders bigint comment '否词类：被否词动作前订单');
--
-- 数据源变更（2026-12-09）：被否词占比的搜索词数据由 ad_ai_cdm_dwd_sp_adgroup_adproduct_searchterm_ds
--   改为 adv_eva_amzn_term_df。表结构不变，不需要 alter。
--   影响：1) 搜索词订单与 target_df/sku_df 同口径，neg_orders 比旧表偏高（单日核对约 +27%）；
--         2) 点击/花费基本不变（约 0.1%），neg_click_share 变化很小；
--         3) SB 否词现在也能取到词，原先判 INCONCLUSIVE 的 SB 否词可能改判，verdict 分布会变，
--            memory_df / S7 校准用历史分区对比时注意口径切换点。
--   上线前确认：term_df 的 ds=bizdate 分区产出时间早于本任务（只验证过 ds=20261208 有数据）。
--
-- 表结构变更（2026-12-10）：末尾新增 metric_type / metric_label / metric_source 三列，
--   回答"这个动作的目的是什么"（对齐《广告策略引擎-处置层框架设计》§3.1/§3.3 的
--   observe.metric 口径，设计见设计文档 3.4 / 3.7 节）。
--   目的解析改为"两步"：先定 purpose_code（业务目的），再查目的字典得到 metric_type（判定族）。
--     目的字典：ad_ai_sig_ops_cal_metric_type_conf（purpose_code → metric_type + 评估指标 + 目的 + 描述）
--     Agent 动作：ad_ai_sig_ops_cal_flow_step_eval_conf（14 个流程 21 行全量登记，不是只登记例外）
--     非Agent动作：ad_ai_sig_ops_cal_intent_infer_conf（12 条推断规则，带证据等级）
--   判定优先级（命中即停）：
--     ① flow_id 非空且 (flow_id, step_no, action_type) 命中 flow_step_eval_conf → FLOW_STEP
--     ② flow_id 非空且 (flow_id, action_type) 命中 step_no 留空的流程级行 → FLOW_STEP
--     ③ 命中 intent_infer_conf（enabled=1 且 condition_expr 为空的行；方向精确匹配优先于方向不限）
--        → INFERRED
--     ④ 诊断兜底：flow_id 为空但 diagnosis_code='AD_TRAF_01'
--        （该诊断目前只有 BF_TRGT_04 一个处置流程在用，见《Agent写入契约_agent_log_ds》§3.2.1）
--        且 action_type in (BID_UP, ADD_TARGET) → TRAFFIC_NEW，metric_source='DIAGNOSIS_FALLBACK'
--     ⑤ 默认：以上都未命中 → CONV_COST，metric_source='DEFAULT'，等价于本列新增前的 conversion
--   与上一版的差异：
--     · flow_metric_exception_conf 改名 flow_step_eval_conf，语义由"只存偏离默认的例外"改为
--       "全量登记每个流程步骤"——上一版全表 2 行，未命中无法区分"确实默认"和"还没梳理"；
--     · 目的从 3 个枚举值扩成 7 个 purpose_code（TRAFFIC_NEW/CONV_EXPAND/CONV_COST/CONV_STRUCT/
--       CONV_RESTORE/TERMINAL_STOP/INV_PROTECT），metric_type 仍是 4 族，新增 inventory；
--     · 上一版的 TERMINAL_RULE 并入 intent_infer_conf 的 rule_id=100 两行，
--       metric_source 收敛为 FLOW_STEP/INFERRED/DIAGNOSIS_FALLBACK/DEFAULT 四个取值。
--   verdict 本身的判定逻辑本轮不动（阈值未定，不引入新行为），
--   purpose_code/metric_type 只是说明性字段，未参与 verdict 计算。
--   表已存在时 create table if not exists 不会改结构，先执行：
--   alter table ad_ai_sig_ops_cal_outcome_df add columns (
--     metric_type string comment '判定规则族 traffic/conversion/terminal_review/inventory'
--    ,metric_label string comment '动作目的（人类可读），来自 ad_ai_sig_ops_cal_metric_type_conf.purpose'
--    ,metric_source string comment '目的来源 FLOW_STEP/INFERRED/DIAGNOSIS_FALLBACK/DEFAULT');
--   同时需先建好并写入配置数据：ad_ai_sig_ops_cal_metric_type_conf.sql、
--   ad_ai_sig_ops_cal_flow_step_eval_conf.sql、ad_ai_sig_ops_cal_intent_infer_conf.sql
--   （本任务 2b 步、最终 join 都依赖这三张表）。旧表
--   ad_ai_sig_ops_cal_flow_metric_exception_conf 已废弃，不再被引用。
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
,perf_level         string comment '效果取数层级 TARGET/CAMPAIGN/AD_GROUP（ADD_NEGATIVE 取词所在范围：广告组或活动）'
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
,neg_click_share    double comment '否词类：同范围同一天被否的词，动作前窗口点击占范围点击的比例；非否词类为空'
,neg_cost           double comment '否词类：被否词动作前窗口花费'
,neg_orders         bigint comment '否词类：被否词动作前窗口订单'
,metric_type        string comment '判定规则族 traffic/conversion/terminal_review/inventory，见头注释判定优先级'
,metric_label       string comment '动作目的（人类可读），来自 ad_ai_sig_ops_cal_metric_type_conf.purpose'
,metric_source      string comment '目的来源 FLOW_STEP/INFERRED/DIAGNOSIS_FALLBACK/DEFAULT'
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
--    后面所有与本表的 cross join 都带 /*+ mapjoin(w) */：本表只有 3 行，不加提示会被判成笛卡尔积（ODPS-0130252）。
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
--    diagnosis_code/flow_id/step_no：透传自 action_ds（Agent 动作才有值），供 2b 步判定 metric_type 用，
--                     不是效果取数口径，不参与 pre/post 窗口关联。
--    perf_level：取动作表的 obj_type（TARGET/CAMPAIGN），决定该动作的效果从哪一层取数。
--                ADD_NEGATIVE 例外：动作表里它按 CAMPAIGN 层记，这里改为词所在的范围：
--                否词(广告活动) → perf_level=CAMPAIGN，键 tenant|profile|CAMPAIGN|campaign_id；
--                否词(广告组)/否品 → perf_level=AD_GROUP，键 tenant|profile|AD_GROUP|ad_group_id。
--                范围 ID 为空时 perf_key 为空，取不到数，判 INCONCLUSIVE。
--    neg_scope_type/neg_scope_id/neg_term/neg_term_key：否词动作的范围与被否词（小写去空格，
--                否品的 ASIN 在搜索词表里是小写 b0...），neg_term_key 对应第 3 步的搜索词行，
--                只用来算 7b 的“被否词占比”，不是效果对象。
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
          ,a.diagnosis_code
          ,a.flow_id
          ,a.step_no
          ,coalesce(nullif(a.action_date_site,''), a.action_date_bj) as ad_str
          ,to_date(coalesce(nullif(a.action_date_site,''), a.action_date_bj), 'yyyy-mm-dd') as ad
          ,case when a.action_type = 'ADD_NEGATIVE'
                then case when a.action_name = '否词(广告活动)' then 'CAMPAIGN' else 'AD_GROUP' end
                else a.obj_type end as perf_level
          ,case when a.action_type = 'ADD_NEGATIVE'
                then case when (case when a.action_name = '否词(广告活动)' then a.campaign_id else a.ad_group_id end) is not null
                          then concat_ws('|', a.tenant_id, a.profile_id
                                        ,case when a.action_name = '否词(广告活动)' then 'CAMPAIGN' else 'AD_GROUP' end
                                        ,case when a.action_name = '否词(广告活动)' then a.campaign_id else a.ad_group_id end) end
                else a.obj_key end as perf_key
          ,case when a.action_type = 'ADD_NEGATIVE'
                then case when a.action_name = '否词(广告活动)' then 'CAMPAIGN' else 'AD_GROUP' end end as neg_scope_type
          ,case when a.action_type = 'ADD_NEGATIVE'
                then case when a.action_name = '否词(广告活动)' then a.campaign_id else a.ad_group_id end end as neg_scope_id
          ,case when a.action_type = 'ADD_NEGATIVE' then nullif(lower(trim(a.action_term)),'') end as neg_term
          ,case when a.action_type = 'ADD_NEGATIVE' and nullif(trim(a.action_term),'') is not null
                 and (case when a.action_name = '否词(广告活动)' then a.campaign_id else a.ad_group_id end) is not null
                then concat_ws('|', a.tenant_id, a.profile_id, 'SEARCH_TERM'
                              ,case when a.action_name = '否词(广告活动)' then 'CAMPAIGN' else 'AD_GROUP' end
                              ,case when a.action_name = '否词(广告活动)' then a.campaign_id else a.ad_group_id end
                              ,lower(trim(a.action_term))) end as neg_term_key
    from fenghuo_db.ad_ai_sig_ops_cal_action_ds a
    where a.ds >= to_char(dateadd(to_date('${bizdate}','yyyymmdd'), -45, 'dd'), 'yyyymmdd')
      and a.ds <= '${bizdate}'
      and a.is_revoke = 0
      and nvl(a.is_rhythm, 0) = 0
      and a.action_type <> 'OTHER'
      and coalesce(nullif(a.action_date_site,''), a.action_date_bj) is not null
;

-- ---------------------------------------------------------------------------
-- 2b. purpose：动作目的判定（先定 purpose_code，再查字典转 metric_type）
--    判定优先级与 metric_source 取值见头注释"表结构变更（2026-12-10）"。
--    关联拆成 e1/e2 + ir_dir/ir_any 四段，避免同一关联条件里出现 OR（ODPS JOIN 不支持 OR 条件）：
--      e1 按 (flow_id, step_no, action_type) 精确匹配 step_no 非空的流程行；
--      e2 按 (flow_id, action_type) 匹配 step_no 留空的流程级行（BF_TRGT_01/02/03/04 等单原语流程）；
--      ir_dir 匹配 action_direction 明确的推断规则（加价=放量、降价=降本、溢价升降）；
--      ir_any 匹配 action_direction 不限的推断规则（暂停/否定=止损、新建=结构、开启=复投、预算±）。
--    方向精确规则优先于方向不限规则：同一 action_type 若两者都存在，方向明确的更贴合动作本身。
--    两段推断规则都用 row_number 取 rule_id 最大的一行，防止配置表新增重复行后这里 fan-out；
--    enabled=0 的规则（目前是 rule_id=70 的引流 HYPOTHESIS）不参与，落回方向默认规则。
--    condition_expr 非空的规则（需要对象状态判据，如新对象+低曝光+加价）本轮不接入本步：
--    这些判据依赖 stage_df 和动作前窗口指标，等这条 HYPOTHESIS 验证通过后再统一接。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_metric;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_metric as
    select a.action_id
          ,case
               when e1.purpose_code is not null then e1.purpose_code
               when e2.purpose_code is not null then e2.purpose_code
               when ir_dir.purpose_code is not null then ir_dir.purpose_code
               when ir_any.purpose_code is not null then ir_any.purpose_code
               when a.flow_id is null and a.diagnosis_code = 'AD_TRAF_01'
                    and a.action_type in ('BID_UP','ADD_TARGET') then 'TRAFFIC_NEW'
               else 'CONV_COST'
           end as purpose_code
          ,case
               when e1.purpose_code is not null or e2.purpose_code is not null then 'FLOW_STEP'
               when ir_dir.purpose_code is not null or ir_any.purpose_code is not null then 'INFERRED'
               when a.flow_id is null and a.diagnosis_code = 'AD_TRAF_01'
                    and a.action_type in ('BID_UP','ADD_TARGET') then 'DIAGNOSIS_FALLBACK'
               else 'DEFAULT'
           end as metric_source
    from temp_ad_ai_sig_ops_cal_outcome_df_act a
    left join (select flow_id, step_no, action_type, purpose_code
               from fenghuo_db.ad_ai_sig_ops_cal_flow_step_eval_conf
               where step_no is not null) e1
      on  e1.flow_id = a.flow_id and e1.step_no = a.step_no and e1.action_type = a.action_type
    left join (select flow_id, action_type, purpose_code
               from fenghuo_db.ad_ai_sig_ops_cal_flow_step_eval_conf
               where step_no is null) e2
      on  e2.flow_id = a.flow_id and e2.action_type = a.action_type
    left join (select action_type, action_direction, purpose_code
               from (select action_type, action_direction, purpose_code
                           ,row_number() over (partition by action_type, action_direction
                                               order by rule_id desc) as rn
                     from fenghuo_db.ad_ai_sig_ops_cal_intent_infer_conf
                     where enabled = 1 and condition_expr is null
                       and action_direction is not null) x
               where rn = 1) ir_dir
      on  ir_dir.action_type = a.action_type and ir_dir.action_direction = a.action_direction
    left join (select action_type, purpose_code
               from (select action_type, purpose_code
                           ,row_number() over (partition by action_type order by rule_id desc) as rn
                     from fenghuo_db.ad_ai_sig_ops_cal_intent_infer_conf
                     where enabled = 1 and condition_expr is null
                       and action_direction is null) y
               where rn = 1) ir_any
      on  ir_any.action_type = a.action_type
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
--    cost / sales 在这里统一转 double：源表是 decimal(18,6)，汇总后是 decimal(38,6)，
--          下游比率是 decimal(38,18)，而结果表这些列是 double，insert 不会隐式转换（ODPS-0130071）。
--    第三段 AD_GROUP（仅供 ADD_NEGATIVE）：广告组级日表现，取 sku_df 按广告组汇总，
--      只抽取动作里出现过的广告组。键 tenant|profile|AD_GROUP|ad_group_id。
--      否词(广告活动) 的范围是活动，直接用上面的 CAMPAIGN 段。
--      AD_GROUP 不进第 6 步 base_daily（只取 CAMPAIGN 层），不会重复计全店。
--    第四、五段 SEARCH_TERM（仅供 ADD_NEGATIVE 算被否词占比，不是效果对象）：取 adv_eva_amzn_term_df
--      搜索词日表现。它是快照表：取 ds='${bizdate}' 这一个分区，分区内含全量历史（report_date 从 2024-01 起），
--      按 report_date 过滤取近 80 天，与上面 TARGET/CAMPAIGN 段的取法一致。
--      粒度是“广告组×投放词(target_id)×搜索词×日”，没有广告产品这一维，不会像旧表那样按广告产品数重复，
--      所以不需要先 max 去重，直接汇总到 (范围, 词, 日)。
--      （2026-12-09 由 ad_ai_cdm_dwd_sp_adgroup_adproduct_searchterm_ds 切换而来。2026-11-20 单日核对：
--        SP 花费/点击与旧表去重后相差约 0.1%，订单与 sku_df 同口径、比旧表高约 27%（旧表按报表日落分区，归因未成熟，
--        该解释未验证）；曝光比旧表高约 9%，原因未查。）
--      只抽取第 2 步动作里出现过的 (范围, 词)，范围分广告组/活动两种，取数窗口 80 天
--      （动作最早 45 天前 + 前窗 28 天 = 73 天，留余量）。
--      该表含 SP 和 SB（advertising_type 为 商品推广/品牌推广），这里不按广告类型过滤，SB 的否词也能算占比；
--      SD 在表里没有，SD 的否词在此取不到数，会判 INCONCLUSIVE。
--      SB 否词的占比口径未单独验证（只核对过 SP 的数值）。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_perf_obj;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_perf_obj as
    select tenant_id, profile_id
          ,concat_ws('|', tenant_id, profile_id, 'TARGET', target_id) as obj_key
          ,'TARGET' as perf_level
          ,to_date(to_char(report_date,'yyyy-mm-dd'), 'yyyy-mm-dd') as d
          ,sum(impressions) as impr
          ,sum(clicks)      as clk
          ,cast(sum(cost) as double)     as cost
          ,sum(order_cnt)   as ord
          ,cast(sum(sale_amt) as double) as sales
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
          ,cast(sum(cost) as double)     as cost
          ,sum(order_cnt)   as ord
          ,cast(sum(sale_amt) as double) as sales
    from fenghuo_db.adv_eva_amzn_sku_df
    where ds = '${bizdate}'
      and report_date >= dateadd(to_date('${bizdate}','yyyymmdd'), -180, 'dd')
      and campaign_id is not null and campaign_id <> ''
    group by tenant_id, profile_id, campaign_id, to_date(to_char(report_date,'yyyy-mm-dd'), 'yyyy-mm-dd')
    union all
    select s.tenant_id, s.profile_id
          ,concat_ws('|', s.tenant_id, s.profile_id, 'AD_GROUP', s.ad_group_id) as obj_key
          ,'AD_GROUP' as perf_level
          ,to_date(to_char(s.report_date,'yyyy-mm-dd'), 'yyyy-mm-dd') as d
          ,sum(s.impressions) as impr
          ,sum(s.clicks)      as clk
          ,cast(sum(s.cost) as double)     as cost
          ,sum(s.order_cnt)   as ord
          ,cast(sum(s.sale_amt) as double) as sales
    from fenghuo_db.adv_eva_amzn_sku_df s
    join (select distinct tenant_id, profile_id, neg_scope_id
          from temp_ad_ai_sig_ops_cal_outcome_df_act
          where neg_scope_type = 'AD_GROUP' and neg_scope_id is not null) k
      on  s.tenant_id = k.tenant_id and s.profile_id = k.profile_id and s.ad_group_id = k.neg_scope_id
    where s.ds = '${bizdate}'
      and s.report_date >= dateadd(to_date('${bizdate}','yyyymmdd'), -180, 'dd')
    group by s.tenant_id, s.profile_id, s.ad_group_id, to_date(to_char(s.report_date,'yyyy-mm-dd'), 'yyyy-mm-dd')
    union all
    select s.tenant_id, s.profile_id
          ,concat_ws('|', s.tenant_id, s.profile_id, 'SEARCH_TERM', 'AD_GROUP', s.ad_group_id, lower(trim(s.search_term))) as obj_key
          ,'SEARCH_TERM' as perf_level
          ,to_date(to_char(s.report_date,'yyyy-mm-dd'), 'yyyy-mm-dd') as d
          ,sum(s.impressions) as impr
          ,sum(s.clicks)      as clk
          ,cast(sum(s.cost) as double)     as cost
          ,sum(s.order_cnt)   as ord
          ,cast(sum(s.sale_amt) as double) as sales
    from fenghuo_db.adv_eva_amzn_term_df s
    inner join (select distinct tenant_id, profile_id, neg_scope_id, neg_term
                from temp_ad_ai_sig_ops_cal_outcome_df_act
                where neg_scope_type = 'AD_GROUP' and neg_scope_id is not null and neg_term is not null) k
      on  s.tenant_id = k.tenant_id and s.profile_id = k.profile_id
     and  s.ad_group_id = k.neg_scope_id and lower(trim(s.search_term)) = k.neg_term
    where s.ds = '${bizdate}'
      and s.report_date >= dateadd(to_date('${bizdate}','yyyymmdd'), -80, 'dd')
    group by s.tenant_id, s.profile_id, s.ad_group_id, lower(trim(s.search_term)), to_date(to_char(s.report_date,'yyyy-mm-dd'), 'yyyy-mm-dd')
    union all
    select s.tenant_id, s.profile_id
          ,concat_ws('|', s.tenant_id, s.profile_id, 'SEARCH_TERM', 'CAMPAIGN', s.campaign_id, lower(trim(s.search_term))) as obj_key
          ,'SEARCH_TERM' as perf_level
          ,to_date(to_char(s.report_date,'yyyy-mm-dd'), 'yyyy-mm-dd') as d
          ,sum(s.impressions) as impr
          ,sum(s.clicks)      as clk
          ,cast(sum(s.cost) as double)     as cost
          ,sum(s.order_cnt)   as ord
          ,cast(sum(s.sale_amt) as double) as sales
    from fenghuo_db.adv_eva_amzn_term_df s
    inner join (select distinct tenant_id, profile_id, neg_scope_id, neg_term
                from temp_ad_ai_sig_ops_cal_outcome_df_act
                where neg_scope_type = 'CAMPAIGN' and neg_scope_id is not null and neg_term is not null) k
      on  s.tenant_id = k.tenant_id and s.profile_id = k.profile_id
     and  s.campaign_id = k.neg_scope_id and lower(trim(s.search_term)) = k.neg_term
    where s.ds = '${bizdate}'
      and s.report_date >= dateadd(to_date('${bizdate}','yyyymmdd'), -80, 'dd')
    group by s.tenant_id, s.profile_id, s.campaign_id, lower(trim(s.search_term)), to_date(to_char(s.report_date,'yyyy-mm-dd'), 'yyyy-mm-dd')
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
    select /*+ mapjoin(w) */ a.action_id, w.win_days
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
drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_post;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_post as
    select /*+ mapjoin(w) */ a.action_id, w.win_days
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
    select /*+ mapjoin(w) */ a.action_id, w.win_days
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
-- 7b. neg_share：否词动作的“被否词占范围的比例”（仅 ADD_NEGATIVE）
--    为什么要这一步：否词的效果看范围（广告组/活动）前后变化，但范围的变化是不是被否的词带来的，
--          取决于这些词占范围多大。占比太小（如 2%），范围的涨跌基本是别的原因，不能算在否词头上。
--    口径：同一范围、同一动作日，被否的所有不同词，在动作前窗口 [ad - win_days, ad - 1]
--          的点击/花费/订单合计（词按小写去重，同一个词重复否定不会重复计）。
--          占比 = neg_clk / 范围动作前点击（pre_clicks），在第 8 步算。
--    为什么按“同一范围同一天”合并：批量否词很常见（单租户 6 天 4420 条否词(广告组)），
--          单个词占比都很小，合起来才是这次动作真正动到的流量，逐词算会把整批误判成“占比太小”。
--          副作用：同一范围同一天的多条否词动作，范围前后表现与占比完全相同，verdict 也相同，
--          下游按动作条数统计时会被重复计（memory_df 统计时注意）。
--    取不到的词（搜索词表只有 SP/SB 没有 SD、词没出现过）不贡献点击，占比偏低，偏向判 INCONCLUSIVE，不会误判有效。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_neg_share;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_neg_share as
    select /*+ mapjoin(w) */ a.tenant_id, a.profile_id, a.neg_scope_type, a.neg_scope_id, a.ad_str, w.win_days
          ,sum(p.clk)  as neg_clk
          ,sum(p.cost) as neg_cost
          ,sum(p.ord)  as neg_ord
    from (select distinct tenant_id, profile_id, neg_scope_type, neg_scope_id, ad, ad_str, neg_term_key
          from temp_ad_ai_sig_ops_cal_outcome_df_act
          where neg_term_key is not null) a
    cross join temp_ad_ai_sig_ops_cal_outcome_df_win w
    join temp_ad_ai_sig_ops_cal_outcome_df_perf_obj p
      on  p.obj_key = a.neg_term_key
     and p.d >= dateadd(a.ad, -w.win_days, 'dd')
     and p.d <= dateadd(a.ad, -1, 'dd')
    group by a.tenant_id, a.profile_id, a.neg_scope_type, a.neg_scope_id, a.ad_str, w.win_days
;

-- ---------------------------------------------------------------------------
-- 7c. data_cut：各租户活动日表现的最新日期（仅 ADD_NEGATIVE 判“观察期走完”用）
--    为什么：动作后窗口没走完时，post 只累计到有数据的那天，订单天然偏少，
--          会把“窗口短”误判成“订单下降”（HARMED）。否词的 HARMED 靠订单下降判定，必须避免这种误判。
--    口径：窗口走完 = 动作日 + win_days <= 该租户 CAMPAIGN 层最新有表现的日期。
--    其他动作类型也有同样的问题（见第 5 步注释），这里不改，只对 ADD_NEGATIVE 加这一条。
-- ---------------------------------------------------------------------------
drop table if exists temp_ad_ai_sig_ops_cal_outcome_df_data_cut;
create table if not exists temp_ad_ai_sig_ops_cal_outcome_df_data_cut as
    select tenant_id, max(d) as max_d
    from temp_ad_ai_sig_ops_cal_outcome_df_perf_obj
    where perf_level = 'CAMPAIGN'
    group by tenant_id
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
--      ADD_NEGATIVE 在 ①② 之后单独走一套（见下方 8.3b），不用 ③~⑨
--      注意：⑤ 必须排在 ⑥ 前面——降价后 ACOS 好看但订单被打掉 30% 以上，是“伤害”而不是“有效”。
--            ③④⑤⑥⑦⑧ 的阈值（10%/30%/30%/5%/5%·10%/30%）都是 v1 设计值，未经回测，
--            需按租户用 S7 校准（设计文档待确认第 5 条）。
--            CREATE/ENABLE 暂无规则，落入 ⑨ 的 INEFFECTIVE 不代表“真的无效”，下游统计时需区分。
--
--    8.3b ADD_NEGATIVE 判定（对象 = 词所在的范围，pre/post 是范围自身的前后表现）
--      动作：否词(广告组)、否词(广告活动)、否品（日志里 entity_type 都是 NEGATIVE_KEYWORD，
--            change_type=CREATED；否品的 action_term 是 ASIN；日志不含匹配类型，看不出精确/词组否定）
--      为什么看范围而不是词：否定后该词没有流量，前后无法比较，必须看它所在的广告组/活动。
--            否词(广告活动) 取活动，否词(广告组)/否品 取广告组。
--      业务逻辑：否词是想省下被否词的无效花费，同时不丢订单。范围的订单没掉、花费降下来，才算有效；
--            但范围的涨跌只有在被否词占比足够大时，才能算在否词头上。
--      先走通用的 ①②（范围前后无数据、前后曝光都 < 100 → INCONCLUSIVE），再：
--      ⓪ 观察期没走完（动作日 + 窗口天数晚于租户活动表现的最新日期） → INCONCLUSIVE（见 7c）
--      ⓐ 被否词点击占范围点击 < 10%（含范围动作前无点击） → INCONCLUSIVE（占比太小，无法归因）
--      ⓑ0 订单掉得多、被否词也有订单，但范围点击降幅 > 被否词点击占比 + 30 个百分点 → INCONCLUSIVE
--           被否的词只占范围 19% 的点击，范围点击却掉了 98%，说明范围整体停投/被暂停/归档等别的原因，
--           不能算在否词头上（单租户试算：28 天窗口里这类占了 HARMED 的大头，曝光掉到 0.3%）
--      ⓑ 范围动作前订单 ≥ 5，动作后订单 < 动作前 70%，且被否词动作前有订单 → HARMED
--           三个条件缺一不可：订单样本太少时波动很大；被否词自己没订单就不可能是它带走了订单
--      ⓒ 范围动作后订单 ≥ 动作前 90%，且范围花费降幅 ≥ 被否词动作前花费的一半 → EFFECTIVE
--           即：订单守住了，并且省下的钱至少兑现了被否词烧掉的一半
--      ⓓ 其余 → INEFFECTIVE
--      为什么 HARMED 要加限制：单租户实测，随机取没做否词的广告组，7 天订单相对大盘降 ≥ 30% 的也有约 50%，
--            单看订单下降区分不出否词的影响（试算时否词广告组与随机广告组的“HARMED 比例”几乎没差别）。
--      限制：同一范围同一天的多条否词动作共用同一组结果（见 7b）；
--            范围里同期的其他动作（调价、加词、别的否词）无法剥离，范围变化是它们的合力；
--            占比用搜索词表（adv_eva_amzn_term_df）算，含 SP/SB，没有 SD，SD 的否词取不到词，占比为 0，判 INCONCLUSIVE；
--            SB 否词的占比未单独核对；
--            否词(广告活动) 实测样本很少（单租户 6 天仅 12 条），规则对它未经验证；
--            10% / 5 单 / 70% / 90% / 一半 / 30 个百分点 都是 v1 设计值，未回测。
--
--    8.4 evaluated_at
--      写分区日期 bizdate，不是动作的实际评估时间。
-- ---------------------------------------------------------------------------
insert overwrite table ad_ai_sig_ops_cal_outcome_df partition (ds = '${bizdate}')
select /*+ mapjoin(w) */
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
        when pr.action_id is null or po.action_id is null                                     then 'INCONCLUSIVE'
        when nvl(po.post_impr,0) < 100 and nvl(pr.pre_impr,0) < 100                          then 'INCONCLUSIVE'
        when a.action_type = 'ADD_NEGATIVE'
             and (dc.max_d is null or dateadd(a.ad, w.win_days, 'dd') > dc.max_d)            then 'INCONCLUSIVE'
        when a.action_type = 'ADD_NEGATIVE'
             and (nvl(pr.pre_clicks,0) = 0 or nvl(ns.neg_clk,0) < 0.10 * pr.pre_clicks)      then 'INCONCLUSIVE'
        when a.action_type = 'ADD_NEGATIVE'
             and pr.pre_orders >= 5
             and nvl(po.post_orders,0) < pr.pre_orders * 0.70
             and nvl(ns.neg_ord,0) > 0
             and (1 - nvl(po.post_clicks,0) * 1.0 / pr.pre_clicks) > nvl(ns.neg_clk,0) * 1.0 / pr.pre_clicks + 0.30
                                                                                             then 'INCONCLUSIVE'
        when a.action_type = 'ADD_NEGATIVE'
             and pr.pre_orders >= 5
             and nvl(po.post_orders,0) < pr.pre_orders * 0.70
             and nvl(ns.neg_ord,0) > 0                                                       then 'HARMED'
        when a.action_type = 'ADD_NEGATIVE'
             and nvl(po.post_orders,0) >= nvl(pr.pre_orders,0) * 0.90
             and nvl(pr.pre_cost,0) - nvl(po.post_cost,0) >= 0.5 * nvl(ns.neg_cost,0)        then 'EFFECTIVE'
        when a.action_type = 'ADD_NEGATIVE'                                                  then 'INEFFECTIVE'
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
   ,case when a.action_type = 'ADD_NEGATIVE' and pr.pre_clicks > 0
         then nvl(ns.neg_clk,0) * 1.0 / pr.pre_clicks end                                 as neg_click_share
   ,case when a.action_type = 'ADD_NEGATIVE' then nvl(ns.neg_cost,0) end                  as neg_cost
   ,case when a.action_type = 'ADD_NEGATIVE' then nvl(ns.neg_ord,0) end                   as neg_orders
   ,mc.metric_type
   ,mc.purpose                                                                    as metric_label
   ,mt.metric_source
from temp_ad_ai_sig_ops_cal_outcome_df_act a
cross join temp_ad_ai_sig_ops_cal_outcome_df_win w
left join temp_ad_ai_sig_ops_cal_outcome_df_pre  pr on pr.action_id = a.action_id and pr.win_days = w.win_days
left join temp_ad_ai_sig_ops_cal_outcome_df_post po on po.action_id = a.action_id and po.win_days = w.win_days
left join temp_ad_ai_sig_ops_cal_outcome_df_base b  on b.action_id  = a.action_id and b.win_days  = w.win_days
left join temp_ad_ai_sig_ops_cal_outcome_df_data_cut dc on dc.tenant_id = a.tenant_id
left join temp_ad_ai_sig_ops_cal_outcome_df_neg_share ns
       on  ns.tenant_id = a.tenant_id and ns.profile_id = a.profile_id
       and ns.neg_scope_type = a.neg_scope_type and ns.neg_scope_id = a.neg_scope_id
       and ns.ad_str = a.ad_str and ns.win_days = w.win_days
left join temp_ad_ai_sig_ops_cal_outcome_df_metric mt on mt.action_id = a.action_id
left join fenghuo_db.ad_ai_sig_ops_cal_metric_type_conf mc on mc.purpose_code = mt.purpose_code
;
