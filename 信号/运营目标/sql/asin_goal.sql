-- ============================================================================
-- 表名  : asin_goal
-- 中文名: 运营目标-运营输入（ASIN 级）
-- 粒度  : 一个 (tenant_id, asin) 的一组设定占一行（模式 + 目标 ACOS + ACOS 上限 + 预算上限，不是展开后的天）
-- 定位  : 运营目标的唯一运营输入表。诊断层、处置层不直接读本表，只读每日解析产出的
--         ads_goal_eff（见 ads_goal_eff.sql）；本表只是 S2-4 的输入之一。
--         设计见 [[广告策略引擎方案]] §4.1.2、[[运营目标数据模型设计]] §3.1。
-- 上游  : 运营后台（人工设定）。系统的模式建议运营确认后也写入本表，
--         但建议本身不落在本表的任何字段上——建议是独立机制，规则待设计（方案 §8）。
-- 下游  : ads_goal_eff（S2-4 解析，唯一消费方）
-- 维护  : 运营随时改，不分区、不由日任务生成。
-- 变更  : 新增一行并把旧行的 valid_to 改成新行生效前一天；不覆盖旧行，历史可回溯。
--         valid_from/valid_to 对整行生效，mode、target_acos、acos_cap、daily_budget_cap、
--         agent_note 一起到期/生效——这是 S2-4 解析任务里 g_eff 必须保持的约束
--         （运营目标数据模型设计 §3.5）。
--         valid_from/valid_to 即版本，不单设 version 字段（与运营日历 stage_conf/event_conf 同范式）。
-- 字段含义（其余字段名即含义，不重复）:
--   mode            运营指定的模式 冲量/平衡/控本/清仓，可空；空值按默认平衡处理，不做生命周期/定位推断。
--                   模式只决定处置倾向（放量/中性/收缩），不再对运营填写的目标 ACOS 做任何系数调整
--   target_acos     运营设定的目标 ACOS，**最终值，直接使用，不再乘模式系数**；可空，
--                   不填则用系统默认（类目平均 ACOS × kb_mode.target_acos_mult）。
--                   改模式不会改变已填写的 target_acos
--   acos_cap        运营设定的 ACOS 上限（红线），可空，不填则不设上限。
--                   诊断层用它截断高 ACOS 线（高线 = min(目标 ACOS × 生命周期系数, acos_cap)），
--                   Agent 路径把它当硬约束；不是目标 ACOS 的替代，两者可以同时填
--   daily_budget_cap 预算上限，可空；和风控层取最严
--   source          目前只有 OPERATOR 一种来源
--   agent_note      运营写给 Agent 的 ASIN 级补充说明（自由文本），用于说明结构化字段表达不了的
--                   经营背景，如"这批货下周到期，优先出清，配合降价"。只传给走 Agent 路径的对象，
--                   不参与 ads_goal_eff 的计算；Agent 只能在允许范围内参考，不能突破
--                   target_acos/acos_cap/daily_budget_cap/风控/动作门槛。随整行有效期生效/过期。
--                   入口、影响边界见 [[运营目标数据模型设计]] §3.1
-- 配置约束（写入前自检，违反会被 S2-4 静默按"取 valid_from 更晚的那行"处理，不会报错）:
--   1) 同一 (tenant_id, asin) 不允许两条 valid_from/valid_to 区间重叠的有效行
--   2) mode 只能是 冲量/平衡/控本/清仓 其中之一，或空
--   3) 事件（大促等）不通过本表覆盖目标 ACOS：target_acos 只接受运营主动设置的值，
--      系统不得按事件自动写入本字段（方案 §4.1.2.2、§4.1.2.3）
--   4) target_acos、acos_cap 都在 (0, 1] 内；同时填写时 acos_cap >= target_acos。
--      违反时 S2-4 会把生效目标压到 acos_cap（target_acos_eff = least(目标, 上限)），不报错，请在写入入口拦截
-- ============================================================================

create table if not exists asin_goal
(
 tenant_id             string comment '租户ID'
,asin                  string comment 'ASIN'
,mode                  string comment '运营指定的模式 冲量/平衡/控本/清仓，可空；空值按默认平衡处理，不做生命周期/定位推断；只决定处置倾向，不调整目标 ACOS'
,target_acos           double comment '运营设定的目标 ACOS，最终值，直接使用，不乘模式系数；可空，不填则用系统默认（类目平均 ACOS × 模式默认系数）'
,acos_cap              double comment '运营设定的 ACOS 上限（红线），可空，不填不设上限；诊断层用它截断高 ACOS 线，Agent 当硬约束；须 >= target_acos'
,daily_budget_cap      double comment '预算上限，可空；和风控层取最严'
,source                string comment '设定来源，目前固定 OPERATOR'
,agent_note            string comment '运营写给 Agent 的 ASIN 级补充说明（自由文本），只传给走 Agent 路径的对象，不参与 ads_goal_eff 计算，不能突破硬约束'
,valid_from            string comment '本行生效日期 yyyy-mm-dd，对整行（模式、目标 ACOS、ACOS 上限、预算上限、补充说明）生效，不填则长期有效'
,valid_to              string comment '本行失效日期 yyyy-mm-dd，不填则长期有效（被新行取代时填新行生效前一天）'
,updated_by            string comment '维护人/系统标识（含 Agent 建议被确认后写入时的标识）'
,updated_at            string comment '更新时间 yyyy-mm-dd hh24:mi:ss'
)
comment '运营目标-运营输入（ASIN 级，运营维护）'
lifecycle 3650
;

-- 示例（不执行）：
-- insert into table asin_goal values
-- -- 控本，长期有效：目标 ACOS 24%（最终值），上限 30%
-- ('<tenant_id>','B0XXXXXXX','控本',0.24,0.30,300,'OPERATOR',null,'2026-07-01',null,'xxx','2026-07-01 10:00:00')
-- ,
-- -- 清仓，带有效期：目标 ACOS 45%，上限 55%，补充说明给 Agent；两周后整行失效，恢复默认（平衡 + 系统默认目标 ACOS，无上限）
-- ('<tenant_id>','B0YYYYYYY','清仓',0.45,0.55,500,'OPERATOR','这批货下周到期，优先出清','2026-07-01','2026-07-14','xxx','2026-07-01 10:05:00')
-- ,
-- -- 只改模式，不填目标 ACOS：目标 ACOS 用系统默认（类目平均 ACOS × 冲量系数）
-- ('<tenant_id>','B0ZZZZZZZ','冲量',null,null,null,'OPERATOR',null,'2026-07-01',null,'xxx','2026-07-01 10:10:00')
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
-- -- 4) 配置约束 4：target_acos / acos_cap 越界，或上限低于目标；期望 0 行
-- select tenant_id, asin, target_acos, acos_cap
-- from asin_goal
-- where (target_acos is not null and (target_acos <= 0 or target_acos > 1))
--    or (acos_cap    is not null and (acos_cap    <= 0 or acos_cap    > 1))
--    or (target_acos is not null and acos_cap is not null and acos_cap < target_acos)
-- ;
-- ============================================================================
