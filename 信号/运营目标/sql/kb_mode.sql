-- ============================================================================
-- 表名  : kb_mode
-- 中文名: 运营目标-模式配置维表
-- 粒度  : 一个预设模式一行，固定 4 行（冲量/平衡/控本/清仓）；不区分租户
-- 定位  : 产品页面"运营目标"表单的配置维表：模式下拉选项、每个模式对应的处置倾向档位、
--         以及选中模式后自动带出的目标描述文本。
--         **不是任何 ODPS 加工任务的输入**：ads_goal_eff 不读本表。产品后端在保存 asin_goal 时，
--         按所选模式把 disposal_tendency 和 description 的当时取值写入 asin_goal 的
--         disposal_tendency / agent_note，之后各层只读 asin_goal（经 ads_goal_eff），
--         所以本表后续改文案、改档位，只影响新保存的设定，不改变已有设定，也不会让历史回放漂移。
--         "自定义"不是本表的一行：自定义模式没有预设档位和文案，档位由 Agent 解析运营填写的描述得到
--         （见 asin_goal.sql 写入规则）。
--         设计见 [[广告策略引擎方案]] §4.1.2.1、[[运营目标数据模型设计]] §3.2。
-- 上游  : 策略专家维护（人工）。
-- 下游  : 产品页面和后端（读取）；ODPS 侧只在 asin_goal 自检 SQL 里用它核对"预设模式的档位是否一致"。
-- 维护  : 人工维护，不分区，不由日任务生成；改动走产品发布流程，version 递增。
-- 字段含义:
--   mode               冲量/平衡/控本/清仓
--   disposal_tendency  处置倾向档位 expand/neutral/shrink，取值定义见
--                      处置流程/执行规格/_common.yaml 的 disposal_tendency.mode_map：
--                      {冲量: expand, 清仓: expand, 平衡: neutral, 控本: shrink}
--   description        模式的业务描述文本，选中该模式时自动带出到 asin_goal.agent_note，只传给走 Agent 路径的对象；
--                      弥补"冲量和清仓同档"的粗粒度，确定性处置流程不读取
--   sort_no            页面下拉顺序
-- 配置约束:
--   1) 4 个预设模式必须齐全，且 mode 唯一
--   2) disposal_tendency 只能是 expand/neutral/shrink
--   不再有 target_acos_mult：模式不对任何目标数值做系数调整（方案 §4.1.2.2）
-- ============================================================================

create table if not exists kb_mode
(
 mode               string comment '预设模式 冲量/平衡/控本/清仓（"自定义"不在本表）'
,disposal_tendency  string comment '处置倾向档位 expand/neutral/shrink'
,description        string comment '模式的业务描述文本，选中后带出到 asin_goal.agent_note，只传给走 Agent 路径的对象'
,sort_no            int    comment '页面下拉顺序'
,version            int    comment '版本号，变更走产品发布流程'
,updated_by         string comment '维护人'
,updated_at         string comment '更新日期 yyyy-mm-dd'
)
comment '运营目标-模式配置维表（产品页面配置，固定 4 行，不区分租户，不是 ODPS 加工任务的输入）'
lifecycle 3650
;

-- 初始取值（方案 §4.1.2.1、§4.1.2.4）：
-- insert into table kb_mode values
--  ('冲量','expand' ,'优先拓展流量入口，尝试新的投放对象；能接受部分投放对象因试错导致 ACOS 短期走高，看重整体流量和成交规模，不苛求单点效率',1,1,'策略专家','2026-12-09')
-- ,('平衡','neutral','按效果正常进退，不特别偏向放量或收缩',2,1,'策略专家','2026-12-09')
-- ,('控本','shrink' ,'收紧效率要求，优先收缩低效投放，谨慎尝试新投放对象',3,1,'策略专家','2026-12-09')
-- ,('清仓','expand' ,'优先选历史表现好、精准度高的投放对象集中投入，尽快用更多预算清掉库存；通常与主动降价同步配合，不以拓展新流量入口为目的',4,1,'策略专家','2026-12-09')
-- ;

-- ============================================================================
-- 上线前自检 SQL（只读，可单独执行）
-- ============================================================================
-- -- 1) 4 个预设模式必须齐全；期望 0 行
-- select m.mode
-- from (select '冲量' as mode union all select '平衡' union all select '控本' union all select '清仓') m
-- left join kb_mode k on k.mode = m.mode
-- where k.mode is null
-- ;
--
-- -- 2) mode 重复行；期望 0 行
-- select mode, count(1) n from kb_mode group by mode having count(1) > 1
-- ;
--
-- -- 3) disposal_tendency 取值越界；期望 0 行
-- select mode, disposal_tendency from kb_mode
-- where disposal_tendency not in ('expand','neutral','shrink')
-- ;
--
-- -- 4) 与处置层 _common.yaml 的 mode_map 一致：冲量/清仓=expand、平衡=neutral、控本=shrink；期望 0 行
-- select mode, disposal_tendency from kb_mode
-- where (mode in ('冲量','清仓') and disposal_tendency <> 'expand')
--    or (mode = '平衡'          and disposal_tendency <> 'neutral')
--    or (mode = '控本'          and disposal_tendency <> 'shrink')
-- ;
-- ============================================================================
