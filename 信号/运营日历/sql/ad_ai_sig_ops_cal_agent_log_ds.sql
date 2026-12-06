-- ============================================================================
-- 表名  : ad_ai_sig_ops_cal_agent_log_ds
-- 中文名: 运营日历-Agent 回写日志表
-- 粒度  : Agent 每产生一次“动作”或“处置流程状态变化”，追加一行
-- 写入  : 由 Agent 服务追加写入（insert into），数仓日任务只读，不覆盖、不更新
-- 分区  : ds = 事件日期（北京时间 yyyymmdd）
-- 两类记录（record_type）:
--   ACTION      Agent 对广告对象执行了一次动作。动作表 ad_ai_sig_ops_cal_action_ds 按关联键匹配，
--               补 action_source='AGENT' 与诊断/流程信息。
--   FLOW_EVENT  处置流程实例的状态变化（开始、推进、观察期结束、恢复/无效/变差、移交），
--               没有对应的广告动作也要写。日历表 ad_ai_sig_ops_cal_timeline_df 用它还原每天的流程状态。
-- 为什么单独建表、且动作与流程状态共用一张:
--   1) 动作表、日历表每天 insert overwrite 当天分区，Agent 直接回填会在重跑时丢失；
--      MaxCompute 普通表没有行级 UPDATE；
--   2) 流程状态里的 process_id / step_no 与动作回执是同一份数据（同一个动作带着它所在的流程和步骤）；
--      但“实例结束、移交”不是动作，所以需要 FLOW_EVENT 这类无动作记录。一次写入、一个权限、一套时间线；
--   3) Agent 只需要追加写入权限。
-- 动作关联键（ACTION 行，与动作表匹配用）:
--   等值：tenant_id + profile_id + campaign_id + entity_type + entity_id + action_type + 日期(event_date_bj 或次日)
--   时间：日志 operation_time 在 event_time_bj 之后 -60 ~ +1800 秒
--   Agent 必须在“调用接口并拿到返回结果之后”写入，保证 entity_id 已知（新增类动作的 entity_id 是接口返回的新对象ID）。
--   action_type 取值与动作表一致：BID_UP/BID_DOWN/BUDGET_UP/BUDGET_DOWN/SET_PLACEMENT_BID/
--   ADD_NEGATIVE/ADD_TARGET/CREATE/PAUSE/ENABLE。
-- 流程状态键（日历表用）:
--   tenant_id + profile_id + obj_type + obj_id（= 处置流程所属对象，规则同动作表 obj_type/obj_id：
--   CAMPAIGN 或 TARGET），取截至当天的最近一条带 process_id 的记录。
--   obj_type/obj_id 是流程对象，可能不同于动作的 entity（例如活动层流程对其下的投放词调价）。
--   逐字段的必填规则、校验 schema、写入时机见知识库文档《Agent写入契约_agent_log_ds》。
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
)
comment '运营日历-Agent回写日志表（Agent追加写入）'
partitioned by (ds string comment '事件日期（北京 yyyymmdd）')
lifecycle 730
;
