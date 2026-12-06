-- ============================================================================
-- 表名  : ad_ai_sig_ops_cal_stage_conf
-- 中文名: 运营日历-商品阶段划分配置（租户级）
-- 粒度  : 一个租户一行
-- 定位  : 信号层的租户级配置，和 kb_param 的 TENANT 层同一性质：每个租户写一份，
--         解析规则只有两层——“租户行 > 框架默认”，conf_source 记录命中的是哪层。
--         不设全租户默认行：阶段策略来自各租户自己的打法分析，不存在通用的租户策略；
--         真要统一调整，改本任务里的框架默认值（随代码走版本），或批量给租户写行。
--         阈值、新品期定义、是否细分季节、按父还是按子判断，本来就因租户而异；
--         短历史只是让窗口类参数（min/max weeks）必须可配。
-- 维护  : 人工维护，不分区、不由日任务生成。内容来自该租户的打法分析结论
--         （strategy_operation_summary 产出的《商品广告全生命周期打法》）或租户提供的规范，
--         经业务确认后写入。
-- 变更  : 新增一行并把旧行的 valid_to 改成新行生效前一天；不覆盖旧行，历史可回溯。
--         valid_from/valid_to 即版本，不单设 version 字段。
-- 框架默认值（租户没有配置行时使用）:
--   target_level=PARENT  scale_level=PARENT
--   new_basis=FIRST_AD  new_days=90  new_weekly_flag=0  trend_flag=1  season_flag=0
--   trend_up_th=1.25  trend_down_th=0.8  high_level_ratio=0.6
--   min_trend_days=56  min_level_weeks=8  max_level_weeks=26
--
-- 层级（target_level）怎么定:
--   直接取该租户打法分析里的“投放粒度”结论，不在这里重新推断：
--     子不语   —— 按父ASIN 投放（97% 活动只推一个父ASIN），打法单位是款            → PARENT
--     森帛地毯 —— 按子ASIN 投放（每活动推 1 个子ASIN，上新主要是老款加颜色/尺寸）  → ASIN
--     美卓     —— 铺货型，活动以 1-2 个子ASIN 为主                                   → ASIN
--   选 ASIN 后，新品期、开广周、季节、走势、水平都按子ASIN 计算，父ASIN 只作归属列。
--   原因：子ASIN 投放的租户，父ASIN 往往是“容器”（森帛 4,023 个新子ASIN 中 2,747 个是
--   老款新增颜色/尺寸，真正新款只有 98 个），父层的新品期会把持续加色的老款判成永远成熟。
--   target_level_source 记录依据的文档，便于复核。
-- scale_level: 规模档（HEAD/WAIST/TAIL）的排名层级，默认等于 target_level。
--   需要单独配的情况：森帛的规模口径按“款/父ASIN”（销售额前 20% 的款占 89%），
--   但执行粒度按子ASIN；这时 target_level=ASIN、scale_level=PARENT。
-- 各字段含义:
--   new_basis        新品期起算基准 INSTOCK=首次入库日（缺失回退首次开广日） / FIRST_AD=首次开广日
--   new_days         新品期天数
--   new_weekly_flag  新品期是否按开广周细分 NEW_W1..NEW_W13
--   trend_flag       成熟期是否按走势×水平细分 MATURE_GROWING/STEADY_HIGH/DECLINING/LOW
--   season_flag      是否输出季节叫法 season_label(PRE/PEAK/POST/OFF) 与标题季节推断
--   trend_up_th      近4周/前4周 大于该值判增长
--   trend_down_th    近4周/前4周 小于该值判衰退
--   high_level_ratio 本周销量 ≥ 参照窗口周销量峰值×该值 判高位
--   min_trend_days   算走势所需最短历史天数（近4周+前4周）
--   min_level_weeks  算水平所需最短周数
--   max_level_weeks  峰值参照窗口上限周数；窗口 = min(该值, 可用整周数)
-- 租户全店级的时间段（如某租户的平稳期/大促备战）不在这里，放到事件日历配置
--   fenghuo_db.ad_ai_sig_ops_cal_event_conf，event_type='TENANT_PHASE'。
-- ============================================================================

create table if not exists ad_ai_sig_ops_cal_stage_conf
(
 tenant_id            string comment '租户ID'
,target_level         string comment '阶段判断层级 PARENT=父ASIN / ASIN=子ASIN，取自该租户打法分析的投放粒度'
,target_level_source  string comment '投放粒度结论的依据文档及章节'
,scale_level          string comment '规模档排名层级 PARENT/ASIN，默认等于 target_level'
,new_basis            string comment '新品期起算基准 INSTOCK/FIRST_AD'
,new_days             int    comment '新品期天数'
,new_weekly_flag      int    comment '新品期是否按开广周细分 1/0'
,trend_flag           int    comment '成熟期是否按走势×水平细分 1/0'
,season_flag          int    comment '是否输出季节叫法与季节推断 1/0'
,trend_up_th          double comment '增长阈值：近4周/前4周 大于该值'
,trend_down_th        double comment '衰退阈值：近4周/前4周 小于该值'
,high_level_ratio     double comment '高位比例：本周销量 ≥ 参照窗口周销量峰值×该值'
,min_trend_days       int    comment '算走势所需最短历史天数'
,min_level_weeks      int    comment '算水平所需最短周数'
,max_level_weeks      int    comment '峰值参照窗口上限周数'
,source_doc           string comment '阈值/新品期等取值的依据，或租户提供的规范'
,valid_from           string comment '生效日期 yyyy-mm-dd'
,valid_to             string comment '失效日期，空为长期有效'
,updated_by           string comment '维护人'
,updated_at           string comment '更新日期 yyyy-mm-dd'
)
comment '运营日历-商品阶段划分配置（租户级，人工维护）'
lifecycle 3650
;

-- 示例（不执行）：
-- insert into table fenghuo_db.ad_ai_sig_ops_cal_stage_conf values
-- -- 子不语：按父ASIN 投放，打法单位是款
-- ('<tenant_id>','PARENT','0_商品广告全生命周期打法_子不语 · 投放粒度','PARENT','INSTOCK',105,1,1,1,1.25,0.8,0.6,56,8,26,'0_商品广告全生命周期打法_子不语 v1.7','2026-11-26',null,'xxx','2026-12-03'),
-- -- 森帛地毯：按子ASIN 投放，规模仍按款（父ASIN）看
-- ('<tenant_id>','ASIN','0_商品广告全生命周期打法_森帛地毯 · 投放粒度','PARENT','FIRST_AD',90,0,1,1,1.25,0.8,0.6,56,8,26,'森帛地毯打法分析','2026-12-03',null,'xxx','2026-12-03');
