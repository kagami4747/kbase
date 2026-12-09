-- ============================================================================
-- 表名  : asin_goal
-- 中文名: 运营目标-运营输入（ASIN 级）
-- 粒度  : 一个 (tenant_id, asin) 的一组覆盖占一行（模式 + 目标 ACOS，不是展开后的天）
-- 定位  : 运营目标的唯一运营输入表。诊断层、处置层不直接读本表，只读每日解析产出的
--         ads_goal_eff（见 ads_goal_eff.sql）；本表只是 S2-4 的输入之一。
--         设计见 [[广告策略引擎方案]] §4.1.2、[[运营目标数据模型设计]] §3.1。
-- 上游  : 运营后台（人工设定）。系统的模式建议运营确认后也写入本表，
--         但建议本身不落在本表的任何字段上——建议是独立机制，规则待设计（方案 §8）。
-- 下游  : ads_goal_eff（S2-4 解析，唯一消费方）
-- 维护  : 运营随时改，不分区、不由日任务生成。
-- 变更  : 新增一行并把旧行的 valid_to 改成新行生效前一天；不覆盖旧行，历史可回溯。
--         valid_from/valid_to 对整行生效，mode 和 target_acos_override 一起到期/生效，
--         不是只管 target_acos_override——这是 S2-4 解析任务里 g_eff 必须保持的约束
--         （运营目标数据模型设计 §3.5 的 g_eff CTE）。
--         valid_from/valid_to 即版本，不单设 version 字段（与运营日历 stage_conf/event_conf 同范式）。
-- 字段含义（其余字段名即含义，不重复）:
--   mode                  运营指定的模式 冲量/平衡/控本/清仓，可空；空值按默认平衡处理，不做生命周期/定位推断
--   target_acos_base      运营设定的目标 ACOS 基准，可空；不填则用类目平均 ACOS（ads_sig_asin_prior.acos_base）
--   target_acos_override  带有效期的目标 ACOS 覆盖，可空，优先级高于 target_acos_base × kb_mode.target_acos_mult
--   source                目前只有 OPERATOR 一种来源
--   agent_note            运营针对某一次 Agent 介入的临时补充说明，只传给走 Agent 路径的对象，
--                         不参与 ads_goal_eff 的计算（不出现在 ads_goal_eff 的任何字段里）
-- 配置约束（写入前自检，违反会被 S2-4 静默按"取 valid_from 更晚的那行"处理，不会报错）:
--   1) 同一 (tenant_id, asin) 不允许两条 valid_from/valid_to 区间重叠的有效行
--   2) mode 只能是 冲量/平衡/控本/清仓 其中之一，或空
--   3) 事件（大促等）不通过本表覆盖目标 ACOS：target_acos_override 只接受运营主动设置的值，
--      系统不得按事件自动写入本字段（方案 §4.1.2.2、§4.1.2.3）
-- ============================================================================

create table if not exists asin_goal
(
 tenant_id             string comment '租户ID'
,asin                  string comment 'ASIN'
,mode                  string comment '运营指定的模式 冲量/平衡/控本/清仓，可空；空值按默认平衡处理，不做生命周期/定位推断'
,target_acos_base      double comment '运营设定的目标 ACOS 基准，可空；不填则用类目平均 ACOS'
,target_acos_override  double comment '带有效期的目标 ACOS 覆盖，可空，优先级高于 target_acos_base × kb_mode.target_acos_mult'
,daily_budget_cap      double comment '预算上限，可空；和风控层取最严'
,source                string comment '设定来源，目前固定 OPERATOR'
,agent_note            string comment '运营针对某一次 Agent 介入的临时补充说明，只传给 Agent 路径，不参与 ads_goal_eff 计算'
,valid_from            string comment '本行生效日期 yyyy-mm-dd，对 mode 和 target_acos_override 整体生效，不填则长期有效'
,valid_to              string comment '本行失效日期 yyyy-mm-dd，不填则长期有效（被新行取代时填新行生效前一天）'
,updated_by            string comment '维护人/系统标识（含 Agent 建议被确认后写入时的标识）'
,updated_at            string comment '更新时间 yyyy-mm-dd hh24:mi:ss'
)
comment '运营目标-运营输入（ASIN 级，运营维护）'
lifecycle 3650
;

-- 示例（不执行）：
-- insert into table asin_goal values
-- -- 控本，长期有效，目标 ACOS 用运营填写的基准
-- ('<tenant_id>','B0XXXXXXX','控本',0.30,null,300,'OPERATOR',null,'2026-07-01',null,'xxx','2026-07-01 10:00:00')
-- ,
-- -- 清仓，带有效期，两周后恢复默认（平衡 + 类目基准 ACOS）
-- ('<tenant_id>','B0YYYYYYY','清仓',null,0.45,500,'OPERATOR','这批货下周到期，优先出清','2026-07-01','2026-07-14','xxx','2026-07-01 10:05:00')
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
-- ============================================================================
