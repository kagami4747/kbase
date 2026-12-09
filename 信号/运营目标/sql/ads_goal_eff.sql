-- ============================================================================
-- 表名  : ads_goal_eff
-- 中文名: 运营目标-每日生效快照（ASIN × 天）
-- 粒度  : tenant_id × asin × 天；**稀疏**：只有当天有生效设定（asin_goal 有一行在有效期内）的 ASIN 才有行
-- 分区  : dt = 生效日期（信号层日快照，不是处理时间）
-- 定位  : asin_goal 在某一天的"生效视图"，诊断层、处置层、目标进度读取运营目标的唯一入口。
--         **只做一件事：按有效期取当天有效的那一行并按天留存**。不做任何计算——
--         不读 kb_mode、不读运营日历事件、不读 ads_sig_asin_prior、不合并风控预算：
--           · 目标 ACOS 没填时的默认值（类目平均 ACOS）、与 ACOS 上限的截断，在诊断层 S3 计算；
--           · 处置倾向 = 运营意图（本表 disposal_tendency）> 事件响应 > 默认，以及三档参数展开，
--             在处置层 ads_disp_tendency 计算（处置流程/sql/ads_disp_tendency.sql）；
--           · 预算上限与风控取最严，在风控层。
--         按天留存的目的：回测用"当时的认知"，不穿越；追溯某天的设定直接查对应分区，不需要配置变更日志。
--         设计见 [[广告策略引擎方案]] §4.1.2、[[运营目标数据模型设计]] §3.3。
--         在信号层每日流水线中是 S2-4，在 S3 之前运行，只依赖 asin_goal。
-- 上游  : asin_goal（产品页面同步的外部表）
-- 下游  : 诊断层 S3（left join 取 target_acos、acos_cap）、
--         处置层 ads_disp_tendency（left join 取 disposal_tendency 等）、
--         S2-6 目标进度 ads_goal_progress、Agent（agent_note + 约束类目标）
-- 消费约定: 本表稀疏，消费方必须 LEFT JOIN；没有行的 ASIN 表示"运营没有设定"，各消费方按各自默认处理：
--           S3 用类目平均 ACOS 且无上限；处置层取事件响应或默认处置倾向；不跟踪进度目标。
-- 回刷禁忌: 本表是日快照，dt=20261101 的分区记录的是 11 月 1 日当时的设定。
--         设定变更后不要回刷历史分区，否则回测会穿越（和运营日历 event_df 同一条纪律）。
--         确实配错了时，只在 asin_goal 新增修正行，并只重刷被影响的那几天。
-- 临时表: 无（单条语句）。
--
-- ODPS 方言约束（同 event_df.sql）: 全程用 to_char/字符串比较日期，不混用 DATE/DATETIME。
-- ============================================================================

create table if not exists ads_goal_eff
(
 tenant_id            string comment '租户ID'
,asin                 string comment 'ASIN'
,mode                 string comment '当天生效的模式 冲量/平衡/控本/清仓/自定义，可空'
,disposal_tendency    string comment '运营意图对应的处置倾向 expand/neutral/shrink，可空（运营没表达意图）；预设模式由映射得到，自定义由 Agent 解析得到'
,tendency_origin      string comment '处置倾向来源 MODE/AGENT，可空'
,target_acos          double comment '运营设定的目标 ACOS，可空；没填时 S3 用类目平均 ACOS'
,acos_cap             double comment '运营设定的 ACOS 上限，可空；S3 用它截断目标和高 ACOS 线，Agent 当硬约束'
,target_tacos         double comment '目标 TACOS，可空；只供 S2-6 算进度'
,target_cvr           double comment '目标广告转化率，可空；只供 S2-6 算进度，不改变 CVR 事实阈值'
,target_ad_spend      double comment '日均广告花费目标，可空；只供 S2-6 算进度'
,target_ad_orders     double comment '日均广告订单量目标，可空；只供 S2-6 算进度'
,target_total_orders  double comment '日均总订单量目标，可空；只供 S2-6 算进度'
,daily_budget_cap     double comment '预算上限，可空；风控层与风控设定取最严'
,agent_note           string comment '目标描述文本，只传给走 Agent 路径的对象，不参与任何计算'
,goal_start_dt        string comment '当天生效的 asin_goal 行的 valid_from（yyyy-mm-dd），可空（长期有效）；S2-6 用它截断进度窗口'
)
comment '运营目标-每日生效快照（信号层 S2-4 产出，asin_goal 在某天的生效视图，稀疏，消费方 LEFT JOIN）'
partitioned by (dt string comment '生效日期')
lifecycle 730
;


-- ---------------------------------------------------------------------------
-- 取当天有效的行：valid_from/valid_to 对整行生效，过期行整行不参与，不会留下残余字段。
-- 同一 (tenant_id, asin) 当天命中多行（违反 asin_goal 配置约束 1）时，取 valid_from 更晚、updated_at 更晚的一行。
-- ---------------------------------------------------------------------------
insert overwrite table ads_goal_eff partition (dt = '${bizdate}')
select  tenant_id, asin, mode, disposal_tendency, tendency_origin,
        target_acos, acos_cap, target_tacos, target_cvr,
        target_ad_spend, target_ad_orders, target_total_orders,
        daily_budget_cap, agent_note, valid_from as goal_start_dt
from (
        select  g.*,
                row_number() over (partition by tenant_id, asin
                                   order by nvl(valid_from,'1970-01-01') desc, updated_at desc) as rn
        from    asin_goal g
        where   '${bizdate}' between to_char(to_date(nvl(valid_from,'1970-01-01'),'yyyy-mm-dd'),'yyyymmdd')
                                 and to_char(to_date(nvl(valid_to  ,'9999-12-31'),'yyyy-mm-dd'),'yyyymmdd')
     ) t
where   rn = 1
;


-- ============================================================================
-- 分区校验（建议做成 DataWorks 数据质量规则，或单独跑一遍）
-- ============================================================================
-- -- 1) 每个 (tenant_id, asin) 当天有且只有一行；期望 0 行
-- select tenant_id, asin, count(1) n
-- from ads_goal_eff where dt = '${bizdate}' group by tenant_id, asin having count(1) <> 1
-- ;
--
-- -- 2) 行数核对：当天有效的 asin_goal 行（按 (tenant_id, asin) 去重）应与分区行数相等；期望两条 n 相等
-- select 'asin_goal_active' as t, count(distinct concat(tenant_id,'|',asin)) n
-- from asin_goal
-- where '${bizdate}' between to_char(to_date(nvl(valid_from,'1970-01-01'),'yyyy-mm-dd'),'yyyymmdd')
--                        and to_char(to_date(nvl(valid_to  ,'9999-12-31'),'yyyy-mm-dd'),'yyyymmdd')
-- union all
-- select 'ads_goal_eff', count(1) from ads_goal_eff where dt = '${bizdate}'
-- ;
--
-- -- 3) 孤儿 ASIN：设定了目标但 ASIN 已不在 ASIN 维表里（下架/迁移/填错），设定不会被任何下游用到；期望 0 行或少量
-- select e.tenant_id, e.asin
-- from ads_goal_eff e
-- left join dim_asin_lifecycle a on a.dt = '${bizdate}' and a.tenant_id = e.tenant_id and a.asin = e.asin
-- where e.dt = '${bizdate}' and a.asin is null
-- ;
--
-- -- 4) 模式 / 处置倾向一致性：mode 非空时处置倾向不得为空；期望 0 行（同 asin_goal 自检 3，这里校验的是分区快照）
-- select tenant_id, asin, mode from ads_goal_eff
-- where dt = '${bizdate}' and mode is not null and disposal_tendency is null
-- ;
--
-- -- 5) 目标范围异常：明显超出常见区间（如 >100% 或 <=0），提醒上游 asin_goal 配置问题；期望 0 行
-- select tenant_id, asin, target_acos, acos_cap from ads_goal_eff
-- where dt = '${bizdate}'
--   and ((target_acos is not null and (target_acos <= 0 or target_acos > 1))
--     or (acos_cap    is not null and (acos_cap    <= 0 or acos_cap    > 1)))
-- ;
-- ============================================================================


-- ============================================================================
-- 消费端读取方式（本文件不含）
-- ============================================================================
-- 诊断层 S3（目标 ACOS 和高/低 ACOS 线，见信号层工程实践方案 S3）:
--   left join ads_goal_eff g on g.dt = '${bizdate}' and g.tenant_id = s.tenant_id and g.asin = s.asin
--   target_acos_eff = least(coalesce(g.target_acos, s.acos_base), coalesce(g.acos_cap, 1e18))
--   只读 target_acos、acos_cap；不读处置倾向相关字段。
--
-- 处置层 ads_disp_tendency（处置倾向 = 运营意图 > 事件响应 > 默认）:
--   left join ads_goal_eff g on g.dt = '${bizdate}' and g.tenant_id = a.tenant_id and g.asin = a.asin
--   读 mode、disposal_tendency、tendency_origin；预算上限 daily_budget_cap 交风控层与风控设定取最严。
--
-- S2-6 目标进度: 读 target_acos、acos_cap、五个进度目标、goal_start_dt。
--
-- Agent 路径: 读 agent_note 与约束类目标（acos_cap、daily_budget_cap），以及目标 ACOS 和 ads_goal_progress。
-- ============================================================================
