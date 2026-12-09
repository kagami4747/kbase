-- ============================================================================
-- 表名  : kb_disposal_tendency_param
-- 中文名: 处置层-处置倾向参数
-- 粒度  : 固定 3 行，一行一档（expand 放量 / neutral 中性 / shrink 收缩），不按租户覆盖
-- 定位  : 处置层动作门槛、步长、观察期、仲裁偏好的唯一来源，物化 处置流程/执行规格/_common.yaml 的
--         gates、size_multipliers、disposal_tendency；由 ads_disp_tendency 按档位展开，取值需用回放校准。
-- 维护  : 策略专家人工维护，无分区，改 version 并走打法发布流程。
-- 字段  : gate_reversible/gate_irreversible 可逆（降价、降预算）/不可逆（暂停、否定）动作门槛；
--         shrink_step_mult/expand_step_mult 收缩/放量步长系数；observe_mult 观察期系数；
--         arbitration_pref 仲裁偏好 EXPAND_FIRST/BY_DIAGNOSIS/SHRINK_FIRST（仲裁 A6）
-- ============================================================================

create table if not exists kb_disposal_tendency_param
(
 tendency           string comment '处置倾向 expand/neutral/shrink'
,gate_reversible    double comment '可逆动作门槛'
,gate_irreversible  double comment '不可逆动作门槛'
,shrink_step_mult   double comment '收缩步长系数'
,expand_step_mult   double comment '放量步长系数'
,observe_mult       double comment '观察期系数'
,arbitration_pref   string comment '仲裁偏好 EXPAND_FIRST/BY_DIAGNOSIS/SHRINK_FIRST'
,version            int    comment '版本号，变更走打法发布流程'
,updated_by         string comment '维护人'
,updated_at         string comment '更新日期 yyyy-mm-dd'
)
comment '运营目标-处置倾向参数（固定 3 行，策略专家维护）'
lifecycle 3650
;

-- 初始值（方案 §4.1.2.4、_common.yaml 的 gates/size_multipliers/disposal_tendency）：
-- insert into table kb_disposal_tendency_param values
--  ('expand' ,0.76,0.93,0.7,1.3,1.3 ,'EXPAND_FIRST'  ,1,'策略专家','2026-12-08')
-- ,('neutral',0.70,0.90,1.0,1.0,1.0 ,'BY_DIAGNOSIS'  ,1,'策略专家','2026-12-08')
-- ,('shrink' ,0.64,0.87,1.3,0.7,0.82,'SHRINK_FIRST'  ,1,'策略专家','2026-12-08')
-- ;

-- ============================================================================
-- 上线前自检 SQL（只读，可单独执行）
-- ============================================================================
-- -- 1) 必须恰好 3 行、三档齐全；期望 0 行
-- select t.tendency
-- from (select 'expand' as tendency union all select 'neutral' union all select 'shrink') t
-- left join kb_disposal_tendency_param k on k.tendency = t.tendency
-- where k.tendency is null
-- ;
--
-- -- 2) 门槛单调性：收缩档门槛应最低、放量档门槛应最高（业务设计如此，不是强约束，仅提醒）
-- select tendency, gate_reversible, gate_irreversible from kb_disposal_tendency_param
-- order by gate_reversible
-- ;
-- ============================================================================
