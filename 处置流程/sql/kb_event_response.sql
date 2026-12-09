-- ============================================================================
-- 表名  : kb_event_response
-- 中文名: 处置层-事件响应
-- 粒度  : (tenant_id, event_type, event_phase)；tenant_id='ALL' 是平台默认，具体租户ID 是该租户的覆盖行（租户行 > ALL 行）
-- 定位  : 运营日历事件对处置倾向的默认响应，属于处置层配置。只有运营没有表达处置倾向意图时 disposal_tendency 才生效，
--         不覆盖运营的明确意图；enable_flows 独立于处置倾向，命中事件即带出（处置层框架设计 §3.4）。
-- 维护  : 人工维护，无分区；组合数很小，直接改行并记录 updated_at。
-- 字段  : event_type 对齐 event_conf.event_type；event_phase = PRE/DURING/POST；
--         disposal_tendency 可空（无默认响应，回落默认档）；enable_flows 逗号分隔的流程编号，可空
-- 取值（示意，待校准）: PLATFORM_PROMO × PRE → expand + CF_OPPT_05；DURING → 档位未定；POST → shrink；其余事件类型无默认响应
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
