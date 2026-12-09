-- ============================================================================
-- 表名  : asin_goal
-- 中文名: 运营目标-运营输入（ASIN 级）
-- 粒度  : 一个 (tenant_id, asin) 的一组设定占一行（模式 + 各项目标数值，不是展开后的天）
-- 定位  : 运营目标的唯一运营输入表。诊断层、处置层不直接读本表，只读每日解析产出的
--         ads_goal_eff（见 ads_goal_eff.sql）；本表只是 S2-4 的输入之一。
--         设计见 [[广告策略引擎方案]] §4.1.2、[[运营目标数据模型设计]] §3.1。
-- 上游  : 运营后台（人工设定）。系统的模式建议运营确认后也写入本表，
--         但建议本身不落在本表的任何字段上——建议是独立机制，规则待设计（方案 §8）。
-- 下游  : ads_goal_eff（S2-4 解析，唯一消费方）
-- 维护  : 运营随时改，不分区、不由日任务生成。
-- 变更  : 新增一行并把旧行的 valid_to 改成新行生效前一天；不覆盖旧行，历史可回溯。
--         valid_from/valid_to 对整行生效，mode、全部目标数值、agent_note 一起到期/生效——
--         这是 S2-4 解析任务里 g_eff 必须保持的约束（运营目标数据模型设计 §3.5）。
--         valid_from/valid_to 即版本，不单设 version 字段（与运营日历 stage_conf/event_conf 同范式）。
--
-- 目标数值分三类（方案 §4.1.2.2），全部可空，运营填了就是最终值、不乘任何系数:
--   约束类（硬，任何路径都不得突破）: acos_cap、daily_budget_cap
--   效率类（软，"做到什么水平"）    : target_acos（进入对象级诊断）、target_tacos、target_cvr（只做 ASIN 级进度）
--   规模类（软，"做到多少量"，日均）: target_ad_spend、target_ad_orders、target_total_orders（只做 ASIN 级进度）
--   冲突时优先级：约束类 > 效率类 > 规模类。规模类目标不能以突破上限或效率目标为代价。
--
-- 字段含义（其余字段名即含义，不重复）:
--   mode            运营指定的模式 冲量/平衡/控本/清仓，可空；空值按默认平衡处理，不做生命周期/定位推断。
--                   模式只决定处置倾向（放量/中性/收缩），不再对运营填写的目标数值做任何系数调整
--   target_acos     运营设定的目标 ACOS，**最终值，直接使用，不再乘模式系数**；可空，
--                   不填则用系统默认（类目平均 ACOS × kb_mode.target_acos_mult）。
--                   改模式不会改变已填写的 target_acos
--   acos_cap        运营设定的 ACOS 上限（红线），可空，不填则不设上限。
--                   诊断层用它截断高 ACOS 线（高线 = min(目标 ACOS × 生命周期系数, acos_cap)），
--                   Agent 路径把它当硬约束；不是目标 ACOS 的替代，两者可以同时填
--   target_tacos    目标 TACOS = 广告花费 ÷ 总销售额（含自然单），ASIN 级，可空。
--                   不进入对象级诊断，只产出进度（ads_goal_progress），供展示、Agent 上下文、模式建议
--   target_cvr      目标广告转化率 = 广告订单 ÷ 广告点击，ASIN 级，可空。
--                   不改变对象级 CVR 事实阈值（方案 §4.1.2.3），只产出进度
--   target_ad_spend       日均广告花费目标（站点币种，与广告报表本币一致），可空，只产出进度
--   target_ad_orders      日均广告订单量目标（7 天归因口径，同 dwd_ad_obj_perf_di.orders），可空，只产出进度
--   target_total_orders   日均总订单量目标（含自然单），可空，只产出进度。
--                         口径待确认：dws_asin_sales_di 目前只有 units（销量件数）没有订单数，
--                         暂按 units 计算进度，见运营目标数据模型设计 §5
--   daily_budget_cap 预算上限，可空；和风控层取最严
--   source          目前只有 OPERATOR 一种来源
--   agent_note      运营写给 Agent 的 ASIN 级补充说明（自由文本），用于说明结构化字段表达不了的
--                   经营背景，如"这批货下周到期，优先出清，配合降价"。只传给走 Agent 路径的对象，
--                   不参与 ads_goal_eff 的计算；Agent 只能在允许范围内参考，不能突破
--                   约束类目标/风控/动作门槛。随整行有效期生效/过期。
--                   入口、影响边界见 [[运营目标数据模型设计]] §3.1.2
-- 配置约束（写入前自检，违反会被 S2-4 静默按"取 valid_from 更晚的那行"处理，不会报错）:
--   1) 同一 (tenant_id, asin) 不允许两条 valid_from/valid_to 区间重叠的有效行
--   2) mode 只能是 冲量/平衡/控本/清仓 其中之一，或空
--   3) 事件（大促等）不通过本表覆盖目标：全部目标数值只接受运营主动设置的值，
--      系统不得按事件自动写入本表任何目标字段（方案 §4.1.2.2、§4.1.2.3）
--   4) 范围：target_acos、acos_cap、target_tacos、target_cvr 都在 (0, 1] 内；
--      target_ad_spend、target_ad_orders、target_total_orders > 0
--   5) 互相矛盾（同时填写时）：acos_cap >= target_acos（违反时生效目标被压到上限，不报错）；
--      target_tacos <= target_acos（TACOS = ACOS × 广告销售占比，不可能高于 ACOS）；
--      target_total_orders >= target_ad_orders（总订单含广告订单）；
--      target_ad_spend <= daily_budget_cap（花费目标超过预算上限必然达不成）
--   6) 近似关系提示（不是错误）：广告花费 ≈ 广告订单 × 客单价 × ACOS，三者同时填且偏差 > 30% 时提示运营确认
--   违反 4)、5) 的请在写入入口拦截；本文件末尾自检 SQL 4、5、6 用于存量巡检
-- ============================================================================

create table if not exists asin_goal
(
 tenant_id             string comment '租户ID'
,asin                  string comment 'ASIN'
,mode                  string comment '运营指定的模式 冲量/平衡/控本/清仓，可空；空值按默认平衡处理，不做生命周期/定位推断；只决定处置倾向，不调整目标数值'
,target_acos           double comment '运营设定的目标 ACOS，最终值，直接使用，不乘模式系数；可空，不填则用系统默认（类目平均 ACOS × 模式默认系数）'
,acos_cap              double comment '运营设定的 ACOS 上限（红线），可空，不填不设上限；诊断层用它截断高 ACOS 线，Agent 当硬约束；须 >= target_acos'
,target_tacos          double comment '目标 TACOS = 广告花费/总销售额，ASIN 级，可空；只产出进度，不进入诊断；须 <= target_acos'
,target_cvr            double comment '目标广告转化率 = 广告订单/广告点击，ASIN 级，可空；只产出进度，不改变 CVR 事实阈值'
,target_ad_spend       double comment '日均广告花费目标（站点币种），可空；只产出进度；须 <= daily_budget_cap'
,target_ad_orders      double comment '日均广告订单量目标，可空；只产出进度'
,target_total_orders   double comment '日均总订单量目标（含自然单，口径待确认按 units），可空；只产出进度；须 >= target_ad_orders'
,daily_budget_cap      double comment '预算上限，可空；和风控层取最严'
,source                string comment '设定来源，目前固定 OPERATOR'
,agent_note            string comment '运营写给 Agent 的 ASIN 级补充说明（自由文本），只传给走 Agent 路径的对象，不参与 ads_goal_eff 计算，不能突破约束类目标'
,valid_from            string comment '本行生效日期 yyyy-mm-dd，对整行（模式、全部目标数值、补充说明）生效，不填则长期有效'
,valid_to              string comment '本行失效日期 yyyy-mm-dd，不填则长期有效（被新行取代时填新行生效前一天）'
,updated_by            string comment '维护人/系统标识（含 Agent 建议被确认后写入时的标识）'
,updated_at            string comment '更新时间 yyyy-mm-dd hh24:mi:ss'
)
comment '运营目标-运营输入（ASIN 级，运营维护）'
lifecycle 3650
;

-- 示例（不执行）：列顺序 tenant_id, asin, mode, target_acos, acos_cap, target_tacos, target_cvr,
--                      target_ad_spend, target_ad_orders, target_total_orders, daily_budget_cap,
--                      source, agent_note, valid_from, valid_to, updated_by, updated_at
-- insert into table asin_goal values
-- -- 控本，长期有效：目标 ACOS 24%（最终值），上限 30%，其余目标不填
-- ('<tenant_id>','B0XXXXXXX','控本',0.24,0.30,null,null,null,null,null,300,'OPERATOR',null,'2026-07-01',null,'xxx','2026-07-01 10:00:00')
-- ,
-- -- 清仓，带有效期：目标 ACOS 45%，上限 55%；日均广告花费 450、广告订单 30、总订单 45；预算上限 500；补充说明给 Agent
-- -- 两周后整行失效，恢复默认（平衡 + 系统默认目标 ACOS，无上限，不再跟踪进度目标）
-- ('<tenant_id>','B0YYYYYYY','清仓',0.45,0.55,null,null,450,30,45,500,'OPERATOR','这批货下周到期，优先出清','2026-07-01','2026-07-14','xxx','2026-07-01 10:05:00')
-- ,
-- -- 新品冲量：目标 ACOS 40%、上限 50%，目标 TACOS 30%、目标 CVR 12%，日均广告订单 20、总订单 28
-- ('<tenant_id>','B0WWWWWWW','冲量',0.40,0.50,0.30,0.12,null,20,28,null,'OPERATOR',null,'2026-07-01','2026-09-30','xxx','2026-07-01 10:08:00')
-- ,
-- -- 只改模式，不填任何目标：目标 ACOS 用系统默认（类目平均 ACOS × 冲量系数），不跟踪进度目标
-- ('<tenant_id>','B0ZZZZZZZ','冲量',null,null,null,null,null,null,null,null,'OPERATOR',null,'2026-07-01',null,'xxx','2026-07-01 10:10:00')
-- ;

-- ============================================================================
-- 上线前自检 SQL（只读，可单独执行）
-- ============================================================================
-- -- 1) 配置约束 1：同一 (tenant_id, asin) 有重叠的有效期区间
-- select a.tenant_id, a.asin, a.valid_from, a.valid_to, b.valid_from, b.valid_to
-- from asin_goal a
-- join asin_goal b
--   on  a.tenant_id = b.tenant_id and a.asin = b.asin
--  and  a.updated_at < b.updated_at
--  and  to_date(nvl(a.valid_from,'1970-01-01'),'yyyy-mm-dd') <= to_date(nvl(b.valid_to  ,'9999-12-31'),'yyyy-mm-dd')
--  and  to_date(nvl(b.valid_from,'1970-01-01'),'yyyy-mm-dd') <= to_date(nvl(a.valid_to  ,'9999-12-31'),'yyyy-mm-dd')
-- ;
--
-- -- 2) mode 取值越界
-- select tenant_id, asin, mode from asin_goal
-- where mode is not null and mode not in ('冲量','平衡','控本','清仓')
-- ;
--
-- -- 3) 即将到期（7 天内 valid_to 到期）但没有后续覆盖行的 ASIN，提醒运营续期或确认回落默认
-- select a.tenant_id, a.asin, a.mode, a.valid_to
-- from asin_goal a
-- left join asin_goal b
--   on  b.tenant_id = a.tenant_id and b.asin = a.asin
--  and  to_date(nvl(b.valid_from,'1970-01-01'),'yyyy-mm-dd') > to_date(a.valid_to,'yyyy-mm-dd')
-- where a.valid_to is not null
--   and to_date(a.valid_to,'yyyy-mm-dd') between to_date('${bizdate}','yyyymmdd')
--                                            and dateadd(to_date('${bizdate}','yyyymmdd'), 7, 'dd')
--   and b.asin is null
-- ;
--
-- -- 4) 配置约束 4：范围越界；期望 0 行
-- select tenant_id, asin, target_acos, acos_cap, target_tacos, target_cvr,
--        target_ad_spend, target_ad_orders, target_total_orders
-- from asin_goal
-- where (target_acos   is not null and (target_acos   <= 0 or target_acos   > 1))
--    or (acos_cap      is not null and (acos_cap      <= 0 or acos_cap      > 1))
--    or (target_tacos  is not null and (target_tacos  <= 0 or target_tacos  > 1))
--    or (target_cvr    is not null and (target_cvr    <= 0 or target_cvr    > 1))
--    or (target_ad_spend     is not null and target_ad_spend     <= 0)
--    or (target_ad_orders    is not null and target_ad_orders    <= 0)
--    or (target_total_orders is not null and target_total_orders <= 0)
-- ;
--
-- -- 5) 配置约束 5：同时填写的目标互相矛盾；期望 0 行
-- select tenant_id, asin, target_acos, acos_cap, target_tacos, target_ad_orders, target_total_orders,
--        target_ad_spend, daily_budget_cap,
--        case when acos_cap < target_acos                   then 'ACOS上限低于目标ACOS'
--             when target_tacos > target_acos               then '目标TACOS高于目标ACOS'
--             when target_total_orders < target_ad_orders   then '总订单目标低于广告订单目标'
--             when target_ad_spend > daily_budget_cap       then '花费目标超过预算上限'
--        end as conflict
-- from asin_goal
-- where (acos_cap < target_acos)
--    or (target_tacos > target_acos)
--    or (target_total_orders < target_ad_orders)
--    or (target_ad_spend > daily_budget_cap)
-- ;
--
-- -- 6) 配置约束 6：广告花费 ≈ 广告订单 × 客单价 × ACOS 偏差超过 30%（仅提示运营确认，不是错误）
-- --    只检查三项都由运营填写的行；客单价取信号层 S2-2 的 aov
-- select g.tenant_id, g.asin, g.target_ad_spend, g.target_ad_orders, g.target_acos, p.aov,
--        g.target_ad_orders * p.aov * g.target_acos as implied_spend
-- from asin_goal g
-- join ads_sig_asin_prior p
--   on  p.dt = '${bizdate}' and p.tenant_id = g.tenant_id and p.asin = g.asin
-- where g.target_ad_spend is not null and g.target_ad_orders is not null and g.target_acos is not null
--   and abs(g.target_ad_spend / (g.target_ad_orders * p.aov * g.target_acos) - 1) > 0.3
-- ;
-- ============================================================================
