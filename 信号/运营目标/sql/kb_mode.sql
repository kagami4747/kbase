-- ============================================================================
-- 表名  : kb_mode
-- 中文名: 运营目标-模式定义
-- 粒度  : (tenant_id, mode)，tenant_id='ALL' 是策略专家维护的平台默认，
--         具体租户ID 是该租户的覆盖行；固定 4 个模式 × (1 + 覆盖租户数) 行。
-- 定位  : 知识库"打法"形态，和 kb_param 同一性质。解析规则两层——
--         "租户行 > ALL 默认行"，与运营日历 stage_conf 的"租户行 > 框架默认"同范式，
--         区别是这里的默认值也是一行数据（tenant_id='ALL'），不是写死在任务代码里。
--         设计见 [[广告策略引擎方案]] §4.1.2.1、[[运营目标数据模型设计]] §3.2。
-- 上游  : 策略专家维护 ALL 行；租户覆盖行经业务确认后写入。
-- 下游  : ads_goal_eff（S2-4 解析，决定 disposal_tendency；target_acos_eff 只在运营没填目标 ACOS 时才用到本表系数）
--         description 字段额外下发给 Agent 路径（不进入 ads_goal_eff）。
-- 维护  : 人工维护，不分区、不由日任务生成。
--         **不需要按租户进出场跑批**：本表只存"平台默认(ALL) + 少量租户覆盖行"，不是每个租户一份。
--         新租户没有覆盖行，S2-4 自动回落到 ALL 默认行；老租户离开后遗留的覆盖行不会被 join 到
--         （S2-4 以 ads_sig_asin_prior 为驱动表），无副作用，可按自检 4 低频清理。
-- 变更  : 新增一行并把旧行的有效期结束（本表不设 valid_from/valid_to，直接改 version
--         并走打法发布流程；4 个模式 × 租户数的行数规模很小，不需要版本化查询）。
-- 字段含义:
--   target_acos_mult   **仅用于系统默认目标 ACOS**：运营没填 asin_goal.target_acos 时，
--                      默认目标 = 类目平均 ACOS × 本系数（冲量 ×1.3、平衡 ×1、控本 ×0.8、清仓 ×1.5）；
--                      运营填了目标 ACOS 就是最终值，不再乘本系数，改模式也不会改变已填的目标
--   disposal_tendency  处置倾向档位 expand/neutral/shrink，取值定义见
--                      处置流程/执行规格/_common.yaml 的 disposal_tendency.mode_map：
--                      {冲量: expand, 清仓: expand, 平衡: neutral, 控本: shrink}
--   description        模式的业务描述文本（方案 §4.1.2.1），只传给走 Agent 路径的对象，
--                      弥补"冲量和清仓同档"的粗粒度；确定性处置流程不读取这个字段。
-- 配置约束:
--   1) tenant_id='ALL' 的 4 个模式必须齐全，S2-4 的默认兜底 join 依赖这 4 行存在
--   2) 同一 (tenant_id, mode) 只允许 1 行（不像 asin_goal/stage_conf 那样做有效期版本化）
-- ============================================================================

create table if not exists kb_mode
(
 tenant_id          string comment '租户ID，ALL=策略专家维护的平台默认，具体租户ID=该租户覆盖'
,mode               string comment '冲量/平衡/控本/清仓'
,target_acos_mult   double comment '系统默认目标 ACOS 的模式系数（默认目标 = 类目平均 ACOS × 本系数），仅运营没填目标 ACOS 时使用，运营填写值不再相乘'
,disposal_tendency  string comment '处置倾向档位 expand/neutral/shrink'
,description        string comment '模式的业务描述文本，只传给走 Agent 路径的对象，确定性处置流程不读取'
,version            int    comment '版本号，变更走打法发布流程'
,updated_by         string comment '维护人'
,updated_at         string comment '更新日期 yyyy-mm-dd'
)
comment '运营目标-模式定义（平台默认 + 租户覆盖，策略专家维护）'
lifecycle 3650
;

-- 平台默认（tenant_id='ALL'，必须齐全，方案 §4.1.2.1/§4.1.2.2/§4.1.2.4）：
-- insert into table kb_mode values
--  ('ALL','冲量',1.3,'expand','优先拓展流量入口，尝试新的投放对象；能接受部分投放对象因试错导致 ACOS 短期走高，看重整体流量和成交规模，不苛求单点效率',1,'策略专家','2026-12-08')
-- ,('ALL','平衡',1.0,'neutral','按效果正常进退，不特别偏向放量或收缩',1,'策略专家','2026-12-08')
-- ,('ALL','控本',0.8,'shrink','收紧效率要求，优先收缩低效投放，谨慎尝试新投放对象',1,'策略专家','2026-12-08')
-- ,('ALL','清仓',1.5,'expand','优先选历史表现好、精准度高的投放对象集中投入，尽快用更多预算清掉库存；通常与主动降价同步配合，不以拓展新流量入口为目的',1,'策略专家','2026-12-08')
-- ;

-- 租户覆盖示例（不执行）：某租户清仓目标系数单独调高
-- insert into table kb_mode values
--  ('<tenant_id>','清仓',1.8,'expand','（同 ALL 行描述，或该租户定制文案）',1,'xxx','2026-12-08')
-- ;

-- ============================================================================
-- 上线前自检 SQL（只读，可单独执行）
-- ============================================================================
-- -- 1) ALL 默认行必须齐全 4 个模式，缺一个 S2-4 就会漏算该模式的 ASIN；期望 0 行
-- select m.mode
-- from (select '冲量' as mode union all select '平衡' union all select '控本' union all select '清仓') m
-- left join kb_mode k on k.tenant_id = 'ALL' and k.mode = m.mode
-- where k.mode is null
-- ;
--
-- -- 2) 同一 (tenant_id, mode) 重复行；期望 0 行
-- select tenant_id, mode, count(1) n from kb_mode group by tenant_id, mode having count(1) > 1
-- ;
--
-- -- 3) disposal_tendency 取值越界；期望 0 行
-- select tenant_id, mode, disposal_tendency from kb_mode
-- where disposal_tendency not in ('expand','neutral','shrink')
-- ;
--
-- -- 4) 孤儿覆盖行（可选，低频清理，不影响计算）：租户覆盖行对应的租户当前已不在信号层先验表里
-- select k.tenant_id, k.mode
-- from kb_mode k
-- left join (select distinct tenant_id from ads_sig_asin_prior where dt = '${bizdate}') t
--   on t.tenant_id = k.tenant_id
-- where k.tenant_id <> 'ALL' and t.tenant_id is null
-- ;
-- ============================================================================
