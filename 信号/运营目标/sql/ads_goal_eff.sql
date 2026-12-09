-- ============================================================================
-- 表名  : ads_goal_eff
-- 中文名: 运营目标-生效目标配置（服务宽表）
-- 粒度  : tenant_id × asin × 天
-- 分区  : dt = 生效日期（信号层日快照，不是处理时间）
-- 定位  : 运营目标的唯一物化落点，诊断层和处置层读取运营目标的唯一入口。
--         在信号层每日流水线中紧接 S2-2（ASIN 层先验）之后、S3（后验与派生指标）之前运行，
--         命名和调度位置见 [[广告策略引擎-信号层工程实践方案]] S2-4。
--         设计见 [[广告策略引擎方案]] §4.1.2.4、[[运营目标数据模型设计]] §3.5。
-- 上游  : asin_goal（运营输入）
--         kb_mode / kb_event_response（打法配置，租户行 > ALL 默认行）
--         kb_disposal_tendency_param（处置倾向参数，固定 3 行）
--         ad_ai_sig_ops_cal_event_df（运营日历，取当天主事件 is_primary=1）
--         ads_sig_asin_prior（信号层 S2-2，ASIN 层先验，含 acos_base）
--         dim_asin_lifecycle（取 marketplace_id，用于匹配事件）
-- 下游  : 诊断层 S3（join target_acos_eff、acos_cap_eff）、处置层/在线决策服务（join 全部字段）、
--         S2-6 目标进度 ads_goal_progress（读五个进度目标 + goal_start_dt，见 ads_goal_progress.sql）、
--         Agent（硬约束字段 + kb_mode.description + asin_goal.agent_note + ads_goal_progress）
-- 临时表: temp_ads_goal_eff_xxx，每次先 drop 再 create（按天调度，前一天的临时表被当天任务
--         自动清理）；同名临时表不分区，并行回填多个 bizdate 会互相覆盖，回填请串行。
-- 回刷禁忌: 本表是日快照，dt=20261101 的分区记录的是 11 月 1 日当时的配置认知。
--         配置变更后不要回刷历史分区，否则回测会穿越（和运营日历 event_df 同一条纪律）。
--         确实配错了时，只在 asin_goal / kb_mode / kb_event_response 新增修正行，
--         并只重刷被影响的那几天。
--
-- 解析逻辑分四块（方案 §4.1.2.2、§4.1.2.4）:
--   1) 目标 ACOS：运营填写的 target_acos 是最终值，直接使用，不再乘模式系数；
--      运营没填才用系统默认（类目平均 ACOS × kb_mode.target_acos_mult）；
--      最后被 acos_cap 截断（target_acos_eff = least(目标, 上限)）。
--      target_acos_source 标明这个值是运营填的（OPERATOR）还是系统默认（MODE_DEFAULT），
--      供运营后台和理由文案展示"当前目标从哪来"。
--      进度目标（target_tacos / target_cvr / target_ad_spend / target_ad_orders / target_total_orders）
--      原样透传（行有效期内才有值），不做任何计算、不参与诊断和处置倾向；
--      它们只被 S2-6 目标进度读取（ads_goal_progress），方案 §4.1.2.2。
--   2) 定档：运营指定的模式（且在有效期内）> 事件响应 > 默认模式（平衡）决定 disposal_tendency
--      （[[广告策略引擎-处置层框架设计]] §3.4②）。模式只管这一步，不影响目标 ACOS 的取值（默认值除外）。
--   3) 代入 kb_disposal_tendency_param，展开成处置层直接可用的 6 个执行参数
-- 事件只在运营没有明确指定模式（且在有效期内）时才能覆盖处置倾向；
-- 事件不改目标 ACOS 这个值，只改处置倾向（方案 §4.1.2.2、§4.1.2.3）。
--
-- kb_mode / kb_event_response 的"租户可覆盖"按两行回退解析：
--   先取该租户自己的行，取不到再回退 tenant_id='ALL' 的平台默认行，
--   与运营日历 stage_conf 的"租户行 > 框架默认"同范式（这里默认值也是一行数据，不是写死的常量）。
--
-- ODPS 方言约束（已实测，直接决定下面的写法，同运营日历 event_df.sql）:
--   · JOIN 条件里不支持 OR，"租户行 OR ALL 兜底"一律拆成两次 LEFT JOIN + COALESCE，不用 union all，
--     因为这里是"取字段"而不是"取行"，COALESCE 更直接。
--   · kb_mode（4~数十行）、kb_event_response（几行~几十行）、kb_disposal_tendency_param（3 行）
--     全程 mapjoin。
--   · 全程用 to_char/字符串比较日期，不混用 DATE/DATETIME（同 event_df.sql）。
--   · asin_goal 同一 (tenant_id, asin) 有历史版本多行，必须先按有效期过滤并取一行再 join，
--     否则会按版本数把 ASIN 乘成多行（分区校验 1 会报）。
-- ============================================================================

create table if not exists ads_goal_eff
(
 tenant_id          string comment '租户ID'
,asin               string comment 'ASIN'
,mode               string comment '当天生效的模式（运营指定且在有效期内，否则默认平衡）'
,target_acos_eff    double comment '当天生效的目标 ACOS，诊断层用它算高/低 ACOS 线；运营填写值直接使用，不填用系统默认，再被 acos_cap 截断'
,target_acos_source string comment '目标 ACOS 来源 OPERATOR（运营填写）/MODE_DEFAULT（系统默认：类目平均 ACOS × 模式系数），用于展示和理由文案'
,acos_cap_eff       double comment '当天生效的 ACOS 上限，可空（不设上限）；诊断层用它截断高 ACOS 线，Agent 当硬约束'
,target_tacos_eff   double comment '当天生效的目标 TACOS，可空；只供 S2-6 算进度，不进入诊断'
,target_cvr_eff     double comment '当天生效的目标广告转化率，可空；只供 S2-6 算进度，不改变 CVR 事实阈值'
,target_ad_spend_eff    double comment '当天生效的日均广告花费目标，可空；只供 S2-6 算进度'
,target_ad_orders_eff   double comment '当天生效的日均广告订单量目标，可空；只供 S2-6 算进度'
,target_total_orders_eff double comment '当天生效的日均总订单量目标，可空；只供 S2-6 算进度'
,goal_start_dt      string comment '当天生效的 asin_goal 行的 valid_from（yyyy-mm-dd），可空（长期有效）；S2-6 用它截断进度窗口，避免目标生效前的数据被算进进度'
,budget_cap         double comment '预算上限，已和风控取最严'
,disposal_tendency  string comment '当天的处置倾向 expand/neutral/shrink'
,tendency_source    string comment '处置倾向来源 OPERATOR_MODE/EVENT_RESPONSE/DEFAULT，用于理由文案和回放校准'
,event_id           string comment '命中的事件，可空'
,enable_flows       string comment '事件额外启用的组合流程，可空'
,gate_reversible    double comment '可逆动作门槛，按 disposal_tendency 展开'
,gate_irreversible  double comment '不可逆动作门槛，按 disposal_tendency 展开'
,shrink_step_mult   double comment '收缩步长系数，按 disposal_tendency 展开'
,expand_step_mult   double comment '放量步长系数，按 disposal_tendency 展开'
,observe_mult       double comment '观察期系数，按 disposal_tendency 展开'
,arbitration_pref   string comment '仲裁偏好，按 disposal_tendency 展开'
)
comment '运营目标-生效目标配置（信号层 S2-4 产出，诊断层/处置层读取运营目标的唯一入口）'
partitioned by (dt string comment '生效日期')
lifecycle 730
;


-- ---------------------------------------------------------------------------
-- 1. asin_goal 当天有效设定
--    asin_goal 一行是运营的一组设定（模式 + 全部目标数值），
--    valid_from/valid_to 对整行生效/过期：过期行整行不参与，不会留下残余字段。
--    同一 (tenant_id, asin) 当天命中多行（违反配置约束 1）时，取 valid_from 更晚、updated_at 更晚的一行。
-- ---------------------------------------------------------------------------
drop table if exists temp_ads_goal_eff_g;
create table if not exists temp_ads_goal_eff_g as
select  tenant_id, asin, mode as mode_eff, target_acos, acos_cap, daily_budget_cap,
        target_tacos, target_cvr, target_ad_spend, target_ad_orders, target_total_orders, valid_from as goal_start_dt
from (
        select  tenant_id, asin, mode, target_acos, acos_cap, daily_budget_cap,
                target_tacos, target_cvr, target_ad_spend, target_ad_orders, target_total_orders, valid_from,
                row_number() over (partition by tenant_id, asin
                                   order by nvl(valid_from,'1970-01-01') desc, updated_at desc) as rn
        from    asin_goal
        where   '${bizdate}' between to_char(to_date(nvl(valid_from,'1970-01-01'),'yyyy-mm-dd'),'yyyymmdd')
                                 and to_char(to_date(nvl(valid_to  ,'9999-12-31'),'yyyy-mm-dd'),'yyyymmdd')
     ) t
where   rn = 1
;


-- ---------------------------------------------------------------------------
-- 2. 事件响应：当天主事件（is_primary=1） × kb_event_response（租户行 > ALL 默认行）
--    键是 tenant_id × marketplace_id，事件来自运营日历，声明粒度是租户×站点。
-- ---------------------------------------------------------------------------
drop table if exists temp_ads_goal_eff_ev;
create table if not exists temp_ads_goal_eff_ev as
select  /*+ mapjoin(rt, ra) */
        e.tenant_id, e.marketplace_id, e.event_id,
        coalesce(rt.disposal_tendency, ra.disposal_tendency) as disposal_tendency,
        coalesce(rt.enable_flows,      ra.enable_flows)      as enable_flows
from    ad_ai_sig_ops_cal_event_df e
left join kb_event_response rt
  on    rt.tenant_id = e.tenant_id and rt.event_type = e.event_type and rt.event_phase = e.phase
left join kb_event_response ra
  on    ra.tenant_id = 'ALL'      and ra.event_type = e.event_type and ra.event_phase = e.phase
where   e.ds = '${bizdate}' and e.is_primary = 1
;


-- ---------------------------------------------------------------------------
-- 3. 主体解析：定档 + 目标 ACOS + 预算上限
--    kb_mode 的"租户可覆盖"同样按两行 LEFT JOIN + COALESCE 解析。
-- ---------------------------------------------------------------------------
drop table if exists temp_ads_goal_eff_resolved;
create table if not exists temp_ads_goal_eff_resolved as
select  /*+ mapjoin(km_t, km_a) */
        s.tenant_id, s.asin,
        coalesce(g.mode_eff, '${default_mode}')                                           as mode,
        -- 目标 ACOS：运营填写的是最终值，直接使用，不乘模式系数；
        -- 没填才用系统默认（类目平均 ACOS × 模式默认系数）；最后被 ACOS 上限截断，保证 目标 <= 上限
        least(coalesce(g.target_acos,
                       s.acos_base * coalesce(km_t.target_acos_mult, km_a.target_acos_mult)),
              coalesce(g.acos_cap, 1e18))                                                 as target_acos_eff,
        case when g.target_acos is not null then 'OPERATOR' else 'MODE_DEFAULT' end       as target_acos_source,
        g.acos_cap                                                                        as acos_cap_eff,
        -- 进度目标原样透传（行有效期内才有值），不做计算
        g.target_tacos, g.target_cvr, g.target_ad_spend, g.target_ad_orders, g.target_total_orders,
        g.goal_start_dt,
        least(coalesce(g.daily_budget_cap, 1e18), ${risk_budget_cap})                     as budget_cap,
        -- 处置倾向：运营指定模式（且在有效期内）> 事件响应 > 默认（平衡=中性档）
        -- 方案 §4.1.2.4、处置层框架设计 §3.4②
        case when g.mode_eff is not null then coalesce(km_t.disposal_tendency, km_a.disposal_tendency)
             else coalesce(ev.disposal_tendency, coalesce(km_t.disposal_tendency, km_a.disposal_tendency))
        end                                                                               as disposal_tendency,
        case when g.mode_eff is not null then 'OPERATOR_MODE'
             when ev.disposal_tendency is not null then 'EVENT_RESPONSE'
             else 'DEFAULT'
        end                                                                               as tendency_source,
        ev.event_id, ev.enable_flows
from    ads_sig_asin_prior s
join    dim_asin_lifecycle a
  on    a.dt = '${bizdate}' and a.tenant_id = s.tenant_id and a.asin = s.asin   -- 取 marketplace_id，用于匹配事件
left join temp_ads_goal_eff_g g
  on    g.tenant_id = s.tenant_id and g.asin = s.asin
left join temp_ads_goal_eff_ev ev
  on    ev.tenant_id = s.tenant_id and ev.marketplace_id = a.marketplace_id
left join kb_mode km_t
  on    km_t.tenant_id = s.tenant_id and km_t.mode = coalesce(g.mode_eff, '${default_mode}')
left join kb_mode km_a
  on    km_a.tenant_id = 'ALL'      and km_a.mode = coalesce(g.mode_eff, '${default_mode}')
where   s.dt = '${bizdate}'
;


-- ---------------------------------------------------------------------------
-- 4. 展开三档执行参数并写入分区
--    kb_disposal_tendency_param 固定 3 行，mapjoin。
-- ---------------------------------------------------------------------------
insert overwrite table ads_goal_eff partition (dt = '${bizdate}')
select  /*+ mapjoin(tp) */
        r.tenant_id, r.asin, r.mode, r.target_acos_eff, r.target_acos_source, r.acos_cap_eff,
        r.target_tacos          as target_tacos_eff,
        r.target_cvr            as target_cvr_eff,
        r.target_ad_spend       as target_ad_spend_eff,
        r.target_ad_orders      as target_ad_orders_eff,
        r.target_total_orders   as target_total_orders_eff,
        r.goal_start_dt,
        r.budget_cap,
        r.disposal_tendency, r.tendency_source, r.event_id, r.enable_flows,
        tp.gate_reversible, tp.gate_irreversible, tp.shrink_step_mult,
        tp.expand_step_mult, tp.observe_mult, tp.arbitration_pref
from    temp_ads_goal_eff_resolved r
join    kb_disposal_tendency_param tp
  on    tp.tendency = r.disposal_tendency
;


-- ============================================================================
-- 分区校验（建议做成 DataWorks 数据质量规则，或单独跑一遍）
-- ============================================================================
-- -- 1) 每个 (tenant_id, asin) 当天有且只有一行；期望 0 行
-- select tenant_id, asin, count(1) n
-- from ads_goal_eff where dt = '${bizdate}' group by tenant_id, asin having count(1) <> 1
-- ;
--
-- -- 2) 行数核对：解析结果与写入分区应完全相同；期望两条 n 相等
-- select 'resolved' as t, count(1) n from temp_ads_goal_eff_resolved
-- union all
-- select 'eff', count(1) from ads_goal_eff where dt = '${bizdate}'
-- ;
--
-- -- 3) 三档参数展开丢行：resolved 里有、tp 没匹配上的行（disposal_tendency 取值越界时会发生）；期望 0 行
-- select r.tenant_id, r.asin, r.disposal_tendency
-- from temp_ads_goal_eff_resolved r
-- left join kb_disposal_tendency_param tp on tp.tendency = r.disposal_tendency
-- where tp.tendency is null
-- ;
--
-- -- 4) tendency_source 分布：EVENT_RESPONSE 应只在有大促等事件期间明显出现，
-- --    平时接近 0 说明运营日历没有事件覆盖，不代表任务错误
-- select tendency_source, count(1) n from ads_goal_eff where dt = '${bizdate}' group by tendency_source
-- ;
--
-- -- 5) 目标 ACOS 异常值：明显超出常见区间（如 >100% 或 <=0），提醒上游 asin_goal / acos_base 配置问题
-- select tenant_id, asin, target_acos_eff from ads_goal_eff
-- where dt = '${bizdate}' and (target_acos_eff <= 0 or target_acos_eff > 1)
-- ;
--
-- -- 6) 目标 ACOS 来源分布：MODE_DEFAULT 占比高说明大部分 ASIN 运营没填目标，在用系统默认值，
-- --    可作为推动运营补填目标的依据；不代表任务错误
-- select target_acos_source, count(1) n from ads_goal_eff where dt = '${bizdate}' group by target_acos_source
-- ;
--
-- -- 7) 目标被 ACOS 上限截断：目标 ACOS 等于上限，通常是运营填的上限低于目标（asin_goal 自检 4）
-- --    或系统默认目标高于运营设的上限，提醒运营确认；期望很少
-- select tenant_id, asin, target_acos_eff, acos_cap_eff, target_acos_source from ads_goal_eff
-- where dt = '${bizdate}' and acos_cap_eff is not null and target_acos_eff = acos_cap_eff
-- ;
-- ============================================================================


-- ============================================================================
-- 消费端读取方式（本文件不含，诊断层/处置层按 tenant_id, asin, dt 直接 join）
-- ============================================================================
-- 诊断层 S3：
--   select tenant_id, asin, target_acos_eff, acos_cap_eff
--   from ads_goal_eff where dt = '${bizdate}'
--   ;
--   只读 target_acos_eff、acos_cap_eff：算高/低 ACOS 线（高线 = min(目标 × 系数, 上限)，方案 §4.1.2.3），
--   不读处置倾向相关字段。
--
-- 处置层 / 在线决策服务：
--   select tenant_id, asin, mode, target_acos_eff, target_acos_source, acos_cap_eff, budget_cap,
--          disposal_tendency, tendency_source,
--          event_id, enable_flows, gate_reversible, gate_irreversible,
--          shrink_step_mult, expand_step_mult, observe_mult, arbitration_pref
--   from ads_goal_eff where dt = '${bizdate}'
--   ;
--   不再自己 join kb_mode / kb_event_response / kb_disposal_tendency_param
--   （原处置层框架设计 §3.4 的"处置层参考 SQL"已合并到本任务）。
--   五个进度目标和 goal_start_dt 不是处置层的输入，处置层不读；它们由 S2-6 读取并产出 ads_goal_progress，
--   Agent 路径从 ads_goal_progress 取进度。
-- ============================================================================
