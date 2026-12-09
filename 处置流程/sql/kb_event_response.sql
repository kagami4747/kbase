-- ============================================================================
-- 表名  : kb_event_response
-- 中文名: 处置层-事件响应
-- 粒度  : (tenant_id, event_type, event_phase)，tenant_id='ALL' 是平台默认，
--         具体租户ID 是该租户的覆盖行。
-- 定位  : 运营日历中的事件对处置倾向的默认响应，属于处置层配置（不属于运营目标）。
--         只有运营没有表达处置倾向意图（asin_goal 当天无有效设定，或 disposal_tendency 为空）时，
--         本表的 disposal_tendency 才生效——即本表只是"默认"这一档的进一步细化，不会覆盖运营的明确意图
--         （[[广告策略引擎-处置层框架设计]] §3.4②）；enable_flows 则独立于处置倾向，命中事件即带出。
--         解析规则两层——"租户行 > ALL 默认行"，与运营日历 stage_conf 同范式。
--         设计见 [[广告策略引擎-处置层框架设计]] §3.4③。
-- 上游  : 策略专家维护 ALL 行（平台默认）；租户覆盖行经业务确认后写入。
-- 下游  : ads_disp_tendency（见 ads_disp_tendency.sql）。
-- 维护  : 人工维护，不分区、不由日任务生成。
-- 变更  : 不做有效期版本化（事件类型 × 阶段的组合数很小），直接改行并记录 updated_at。
-- 字段含义:
--   event_type      事件类型，取值对齐运营日历 event_conf.event_type（PLATFORM_PROMO 等）
--   event_phase     阶段 PRE/DURING/POST，对齐 event_df.phase
--   disposal_tendency  该事件阶段下的处置倾向 expand/neutral/shrink，可空（表示无默认响应，
--                      S2-4 回落到 kb_mode 的默认档）
--   enable_flows       额外启用的组合流程（逗号分隔的流程编号），可空
-- 当前取值（示意，待校准，见 [[广告策略引擎-处置层框架设计]] §3.4③）:
--   PLATFORM_PROMO × PRE     → expand，启用 CF_OPPT_05（大促节奏，暂缓）
--   PLATFORM_PROMO × DURING  → 取值未定（见自检 SQL 2 的空值提醒）
--   PLATFORM_PROMO × POST    → shrink
--   其余事件类型              → 无默认响应，租户按需配置
-- ============================================================================

create table if not exists kb_event_response
(
 tenant_id          string comment '租户ID，ALL=策略专家维护的平台默认，具体租户ID=该租户覆盖'
,event_type         string comment '事件类型，对齐运营日历 event_conf.event_type'
,event_phase        string comment '阶段 PRE/DURING/POST，对齐 event_df.phase'
,disposal_tendency  string comment '该事件阶段下的处置倾向 expand/neutral/shrink，可空表示无默认响应'
,enable_flows       string comment '额外启用的组合流程，逗号分隔，可空'
,updated_by         string comment '维护人'
,updated_at         string comment '更新日期 yyyy-mm-dd'
)
comment '运营目标-事件响应（平台默认 + 租户覆盖，策略专家维护）'
lifecycle 3650
;

-- 平台默认（tenant_id='ALL'，处置层框架设计 §3.4③，待校准）：
-- insert into table kb_event_response values
--  ('ALL','PLATFORM_PROMO','PRE'   ,'expand',null,'策略专家','2026-12-08')     -- POST 暂不启用组合流程，只给处置倾向
-- ,('ALL','PLATFORM_PROMO','DURING',null    ,'CF_OPPT_05','策略专家','2026-12-08')  -- 处置倾向未定，见待确认事项；组合流程照常启用
-- ,('ALL','PLATFORM_PROMO','POST'  ,'shrink',null,'策略专家','2026-12-08')
-- ;

-- ============================================================================
-- 上线前自检 SQL（只读，可单独执行）
-- ============================================================================
-- -- 1) 同一 (tenant_id, event_type, event_phase) 重复行；期望 0 行
-- select tenant_id, event_type, event_phase, count(1) n
-- from kb_event_response group by tenant_id, event_type, event_phase having count(1) > 1
-- ;
--
-- -- 2) disposal_tendency 为空的行（表示该阶段暂无默认响应），提醒是否遗漏配置
-- select tenant_id, event_type, event_phase from kb_event_response where disposal_tendency is null
-- ;
--
-- -- 3) disposal_tendency 取值越界（允许为空，非空时必须是三档之一）；期望 0 行
-- select tenant_id, event_type, event_phase, disposal_tendency from kb_event_response
-- where disposal_tendency is not null and disposal_tendency not in ('expand','neutral','shrink')
-- ;
--
-- -- 4) event_phase 取值越界；期望 0 行
-- select tenant_id, event_type, event_phase from kb_event_response
-- where event_phase not in ('PRE','DURING','POST')
-- ;
-- ============================================================================
