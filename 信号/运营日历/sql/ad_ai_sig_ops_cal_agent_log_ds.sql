-- ============================================================================
-- 表名  : ad_ai_sig_ops_cal_agent_log_ds
-- 中文名: 运营日历-Agent 回写日志表
-- 粒度  : Agent 每产生一次“动作”或“处置流程状态变化”，追加一行
-- 分区  : ds = 事件日期（北京时间 yyyymmdd）
-- 定位  : Agent 追加写入，数仓日任务只读、不覆盖不更新。record_type=ACTION 供动作表
--         ad_ai_sig_ops_cal_action_ds 关联，补全 action_source='AGENT' 与诊断/流程信息；
--         record_type=FLOW_EVENT 供日历表 ad_ai_sig_ops_cal_timeline_df 还原每天的流程状态，
--         没有对应广告动作也要写。
-- 口径  : 逐字段必填规则、关联键、obj_type/obj_id 映射、flow_id 取值等
--         详见知识库文档《Agent写入契约_agent_log_ds》，不在此重复。
-- ============================================================================

create table if not exists ad_ai_sig_ops_cal_agent_log_ds
(
 agent_log_id          string comment 'Agent回写ID，全局唯一（关联键）'
,record_type           string comment 'ACTION=动作 FLOW_EVENT=流程状态变化'
,agent_run_id          string comment 'Agent本次运行ID'
,tenant_id             string comment '租户ID'
,profile_id            string comment '广告配置ID'
,obj_type              string comment '流程对象层级 CAMPAIGN/TARGET（所有记录必填）'
,obj_id                string comment '流程对象ID（所有记录必填）'
,campaign_id           string comment '广告活动ID'
,ad_group_id           string comment '广告组ID'
,entity_type           string comment '动作对象类型，同动作表 entity_type（ACTION必填）'
,entity_id             string comment '动作对象ID（ACTION必填；新增类为接口返回的新对象ID）'
,action_type           string comment '归一动作类型，同动作表 action_type（ACTION必填）'
,expected_before_value string comment 'Agent 提交时的当前值（ACTION）'
,expected_after_value  string comment 'Agent 提交的目标值（ACTION）'
,event_time_bj         string comment '事件时间（北京 yyyy-mm-dd hh24:mi:ss）；ACTION 为提交时间'
,event_date_bj         string comment '事件日期（北京 yyyy-mm-dd）'
,diagnosis_code        string comment '触发诊断编号'
,process_id            string comment '处置流程实例ID'
,step_no               int    comment '处置流程步骤'
,process_status        string comment '流程状态 RUNNING/FINISHED/HANDOVER'
,flow_event            string comment '流程事件 ACTION/START/ADVANCE/FINISH_RECOVERED/FINISH_NO_EFFECT/FINISH_WORSENED/HANDOVER'
,observe_until         string comment '观察期截止日（站点当地日期 yyyy-mm-dd）'
,exec_status           string comment 'ACTION 的执行状态 SUBMITTED/SUCCESS/FAILED'
,exec_result           string comment '接口返回或失败原因'
,review_mode           string comment '执行方式 SUGGEST_ONLY/HUMAN_CONFIRMED/AUTO'
,reviewer              string comment '人工确认人（HUMAN_CONFIRMED 时）'
,flow_id               string comment '处置流程模板编号，如 BF_TRGT_04/CF_PROB_01，对应处置流程执行规格 frontmatter 的 flow_id；与 process_id（流程实例ID）是两个概念，不能互相推导。process_id 非空则必填。物理表由早期脚本创建、后用 alter 追加，所以列在末尾'
)
comment '运营日历-Agent回写日志表（Agent追加写入）'
partitioned by (ds string comment '事件日期（北京 yyyymmdd）')
lifecycle 730
;
