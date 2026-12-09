-- ============================================================================
-- 表名  : ad_ai_sig_ops_goal_mode_conf
-- 中文名: 运营目标-模式配置维表
-- 粒度  : 一个预设模式一行，固定 4 行（冲量/平衡/控本/清仓）；不区分租户，"自定义"不在本表
-- 定位  : 产品页面的模式下拉选项、每个模式对应的处置倾向档位、选中后自动带出的目标描述。
--         不是诊断/处置链路的输入：写入 ad_ai_sig_ops_goal_asin_df 时按所选模式把档位和描述的当时取值复制过去，
--         本表之后改文案、改档位不影响已有设定，历史回放不会漂移。
-- 维护  : 策略专家人工维护，无分区；页面下拉顺序由前端固定；不设 version。
--         档位映射：冲量、清仓 = expand，平衡 = neutral，控本 = shrink（处置流程/执行规格/_common.yaml）。
-- ============================================================================

create table if not exists ad_ai_sig_ops_goal_mode_conf
(
 mode               string comment '预设模式 冲量/平衡/控本/清仓（"自定义"不在本表）'
,disposal_tendency  string comment '处置倾向档位 expand/neutral/shrink'
,description        string comment '模式的业务描述文本，选中后带出到 ad_ai_sig_ops_goal_asin_df.agent_note，只传给走 Agent 路径的对象'
,updated_by         string comment '维护人'
,updated_at         string comment '更新日期 yyyy-mm-dd'
)
comment '运营目标-模式配置维表（固定 4 行，不区分租户；产品页面下拉选项和默认文本，现阶段被 asin 目标设定任务读取，不进入诊断/处置链路）'
lifecycle 3650
;

-- 初始取值（方案 §4.1.2.1、§4.1.2.4）：
-- insert into table ad_ai_sig_ops_goal_mode_conf values
--  ('冲量','expand' ,'优先拓展流量入口，尝试新的投放对象；能接受部分投放对象因试错导致 ACOS 短期走高，看重整体流量和成交规模，不苛求单点效率','策略专家','2026-12-09')
-- ,('平衡','neutral','按效果正常进退，不特别偏向放量或收缩','策略专家','2026-12-09')
-- ,('控本','shrink' ,'收紧效率要求，优先收缩低效投放，谨慎尝试新投放对象','策略专家','2026-12-09')
-- ,('清仓','expand' ,'优先选历史表现好、精准度高的投放对象集中投入，尽快用更多预算清掉库存；通常与主动降价同步配合，不以拓展新流量入口为目的','策略专家','2026-12-09')
-- ;

-- ============================================================================
-- 上线前自检 SQL（只读，可单独执行）
-- ============================================================================
-- -- 1) 4 个预设模式必须齐全；期望 0 行
-- select m.mode
-- from (select '冲量' as mode union all select '平衡' union all select '控本' union all select '清仓') m
-- left join ad_ai_sig_ops_goal_mode_conf k on k.mode = m.mode
-- where k.mode is null
-- ;
--
-- -- 2) mode 重复行；期望 0 行
-- select mode, count(1) n from ad_ai_sig_ops_goal_mode_conf group by mode having count(1) > 1
-- ;
--
-- -- 3) disposal_tendency 取值越界；期望 0 行
-- select mode, disposal_tendency from ad_ai_sig_ops_goal_mode_conf
-- where disposal_tendency not in ('expand','neutral','shrink')
-- ;
--
-- -- 4) 与处置层 _common.yaml 的 mode_map 一致：冲量/清仓=expand、平衡=neutral、控本=shrink；期望 0 行
-- select mode, disposal_tendency from ad_ai_sig_ops_goal_mode_conf
-- where (mode in ('冲量','清仓') and disposal_tendency <> 'expand')
--    or (mode = '平衡'          and disposal_tendency <> 'neutral')
--    or (mode = '控本'          and disposal_tendency <> 'shrink')
-- ;
-- ============================================================================
