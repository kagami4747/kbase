-- ============================================================================
-- 表名  : ads_disp_tendency
-- 中文名: 处置层-每日处置倾向（ASIN × 天）
-- 粒度  : tenant_id × asin × 天；以 ASIN 维表为驱动，每个 ASIN 每天恰好一行
-- 分区  : dt = 生效日期（日快照，不回刷历史分区）
-- 定位  : 处置层读取"今天按哪一档处置、用哪组执行参数"的唯一入口。
--         三个来源按优先级取第一个有值的（处置层框架设计 §3.4②）：
--           1) 运营意图：ads_goal_eff.disposal_tendency（预设模式的映射，或自定义描述经 Agent 解析的结果；
--              运营没表达意图时为空）
--           2) 事件响应：运营日历当天的主事件 × kb_event_response
--           3) 默认：${default_tendency}（neutral，即"平衡"）
--         然后代入 kb_disposal_tendency_param，展开成处置层直接可用的 6 个执行参数。
--         **运营目标不再负责事件和三档参数**：它只给出运营意图，事件响应和参数是处置层自己的配置。
--         事件只在运营没有表达处置倾向意图时才能覆盖档位；事件不改任何目标数值（方案 §4.1.2.2、§4.1.2.3）。
--         事件额外启用的组合流程（enable_flows）**独立于处置倾向**：运营设了模式，当天命中的事件仍会
--         带出 event_id 和 enable_flows（如大促预热期启用"大促节奏"），只是不改档位。
--         设计见 [[广告策略引擎-处置层框架设计]] §3.4。
-- 上游  : ads_goal_eff（运营意图，LEFT JOIN）
--         ad_ai_sig_ops_cal_event_df（运营日历，取当天主事件 is_primary=1）
--         kb_event_response（事件响应，租户行 > ALL 默认行）
--         kb_disposal_tendency_param（三档参数，固定 3 行）
--         dim_asin_lifecycle（驱动表，取 marketplace_id 匹配事件）
-- 下游  : 处置层各流程、仲裁、在线决策服务；诊断层不读
-- 临时表: temp_ads_disp_tendency_ev，每次先 drop 再 create；并行回填多个 bizdate 会互相覆盖，请串行
-- 回刷禁忌: 同 ads_goal_eff。配置错了只订正当天及之后的分区，不改写历史
--
-- 为什么以 dim_asin_lifecycle 而不是 ads_sig_asin_prior 为驱动: 先验表是信号层产物，
-- 对窗口内没有广告数据或缺类目基线的 ASIN 会丢行，处置层不应因此拿不到默认处置倾向。
--
-- ODPS 方言约束（同 event_df.sql）:
--   · JOIN 条件里不支持 OR，"租户行 OR ALL 兜底"一律拆成两次 LEFT JOIN + COALESCE；
--   · kb_event_response、kb_disposal_tendency_param 都很小，全程 mapjoin；
--   · 全程用 to_char/字符串比较日期，不混用 DATE/DATETIME。
-- ============================================================================

create table if not exists ads_disp_tendency
(
 tenant_id          string comment '租户ID'
,asin               string comment 'ASIN'
,disposal_tendency  string comment '当天处置倾向 expand/neutral/shrink'
,tendency_source    string comment '处置倾向来源 OPERATOR 运营意图/EVENT_RESPONSE 事件响应/DEFAULT 默认，用于理由文案和回放校准'
,mode               string comment '运营设定的模式（OPERATOR 来源时有值），理由文案引用'
,tendency_origin    string comment '运营意图的来源 MODE/AGENT（自定义经 Agent 解析），可空；理由文案可据此说明"按您的自定义描述按收缩档处置"'
,event_id           string comment '命中的事件，可空；独立于处置倾向的来源'
,enable_flows       string comment '事件额外启用的组合流程，可空；独立于处置倾向的来源'
,gate_reversible    double comment '可逆动作门槛，按 disposal_tendency 展开'
,gate_irreversible  double comment '不可逆动作门槛，按 disposal_tendency 展开'
,shrink_step_mult   double comment '收缩步长系数，按 disposal_tendency 展开'
,expand_step_mult   double comment '放量步长系数，按 disposal_tendency 展开'
,observe_mult       double comment '观察期系数，按 disposal_tendency 展开'
,arbitration_pref   string comment '仲裁偏好，按 disposal_tendency 展开'
)
comment '处置层-每日处置倾向（运营意图 > 事件响应 > 默认，并展开三档执行参数；处置层读取处置倾向的唯一入口）'
partitioned by (dt string comment '生效日期')
lifecycle 730
;


-- ---------------------------------------------------------------------------
-- 1. 事件响应：当天主事件（is_primary=1） × kb_event_response（租户行 > ALL 默认行）
--    事件的声明粒度是租户 × 站点，event_df 的 is_primary 按 (租户, profile, 日) 取一行，
--    这里按 (租户, 站点) 关联，所以同一租户同一站点多个店铺时会命中多行，先按站点去重，
--    避免把 ASIN 乘成多行。去重取 event_id 最小者仅为保证确定性，不代表业务优先级——
--    若同站点多店铺的事件确实不同，需要 ASIN 到 profile 的映射才能精确匹配，去重规则也应改为与 event_df 主事件一致的排序；待在处置层结合运营日历处理（处置层框架设计 §3.4）。
-- ---------------------------------------------------------------------------
drop table if exists temp_ads_disp_tendency_ev;
create table if not exists temp_ads_disp_tendency_ev as
select  tenant_id, marketplace_id, event_id, disposal_tendency, enable_flows
from (
        select  /*+ mapjoin(rt, ra) */
                e.tenant_id, e.marketplace_id, e.event_id,
                coalesce(rt.disposal_tendency, ra.disposal_tendency) as disposal_tendency,
                coalesce(rt.enable_flows,      ra.enable_flows)      as enable_flows,
                row_number() over (partition by e.tenant_id, e.marketplace_id order by e.event_id) as rn
        from    ad_ai_sig_ops_cal_event_df e
        left join kb_event_response rt
          on    rt.tenant_id = e.tenant_id and rt.event_type = e.event_type and rt.event_phase = e.phase
        left join kb_event_response ra
          on    ra.tenant_id = 'ALL'      and ra.event_type = e.event_type and ra.event_phase = e.phase
        where   e.ds = '${bizdate}' and e.is_primary = 1 and e.marketplace_id <> ''
     ) t
where   rn = 1
;


-- ---------------------------------------------------------------------------
-- 2. 定档 + 展开三档执行参数，写入分区
--    运营意图 > 事件响应 > 默认；operator 没表达意图时 g.disposal_tendency 为空（或 ASIN 没有设定行）。
-- ---------------------------------------------------------------------------
insert overwrite table ads_disp_tendency partition (dt = '${bizdate}')
select  /*+ mapjoin(tp) */
        a.tenant_id, a.asin,
        coalesce(g.disposal_tendency, ev.disposal_tendency, '${default_tendency}')      as disposal_tendency,
        case when g.disposal_tendency  is not null then 'OPERATOR'
             when ev.disposal_tendency is not null then 'EVENT_RESPONSE'
             else 'DEFAULT' end                                                          as tendency_source,
        case when g.disposal_tendency is not null then g.mode end                        as mode,
        case when g.disposal_tendency is not null then g.tendency_origin end             as tendency_origin,
        ev.event_id, ev.enable_flows,
        tp.gate_reversible, tp.gate_irreversible, tp.shrink_step_mult,
        tp.expand_step_mult, tp.observe_mult, tp.arbitration_pref
from    dim_asin_lifecycle a
left join ads_goal_eff g
  on    g.dt = '${bizdate}' and g.tenant_id = a.tenant_id and g.asin = a.asin
left join temp_ads_disp_tendency_ev ev
  on    ev.tenant_id = a.tenant_id and ev.marketplace_id = a.marketplace_id
join    kb_disposal_tendency_param tp
  on    tp.tendency = coalesce(g.disposal_tendency, ev.disposal_tendency, '${default_tendency}')
where   a.dt = '${bizdate}'
;


-- ============================================================================
-- 分区校验（建议做成 DataWorks 数据质量规则，或单独跑一遍）
-- ============================================================================
-- -- 1) 每个 (tenant_id, asin) 当天有且只有一行；期望 0 行
-- select tenant_id, asin, count(1) n
-- from ads_disp_tendency where dt = '${bizdate}' group by tenant_id, asin having count(1) <> 1
-- ;
--
-- -- 2) 行数核对：ASIN 维表与分区行数应相等（不相等说明三档参数展开丢行，见自检 3）；期望两条 n 相等
-- select 'dim_asin' as t, count(1) n from dim_asin_lifecycle where dt = '${bizdate}'
-- union all
-- select 'ads_disp_tendency', count(1) from ads_disp_tendency where dt = '${bizdate}'
-- ;
--
-- -- 3) 三档参数展开丢行：处置倾向取值越界（含运营意图写入了非法档位）；期望 0 行
-- select a.tenant_id, a.asin, coalesce(g.disposal_tendency, '?') as tendency
-- from dim_asin_lifecycle a
-- left join ads_goal_eff g on g.dt = '${bizdate}' and g.tenant_id = a.tenant_id and g.asin = a.asin
-- where a.dt = '${bizdate}'
--   and g.disposal_tendency is not null and g.disposal_tendency not in ('expand','neutral','shrink')
-- ;
--
-- -- 4) tendency_source 分布：OPERATOR 占比反映运营填写覆盖面；EVENT_RESPONSE 应只在有大促等事件期间明显出现，
-- --    平时接近 0 说明运营日历没有事件覆盖，不代表任务错误
-- select tendency_source, count(1) n from ads_disp_tendency where dt = '${bizdate}' group by tendency_source
-- ;
--
-- -- 5) 事件匹配率：ASIN 站点为空导致匹配不到事件的数量，提示上游维表质量
-- select count(1) n from dim_asin_lifecycle where dt = '${bizdate}' and (marketplace_id is null or marketplace_id = '')
-- ;
-- ============================================================================
