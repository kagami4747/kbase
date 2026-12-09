-- ============================================================================
-- 表名  : asin_goal
-- 中文名: 运营目标-运营输入（ASIN 级）
-- 粒度  : 一个 (tenant_id, asin) 的一组设定占一行（模式 + 各项目标数值 + 目标描述，不是展开后的天）
-- 定位  : 产品页面"运营目标"表单的记录表。**数据由产品后端从前端业务库同步到 ODPS，不在 ODPS 内加工**，
--         本文件的 DDL 是同步目标表的结构定义。写入时的取值填充（见下"写入规则"）由产品后端完成。
--         诊断层、处置层不直接读本表，只读每日快照 ads_goal_eff（见 ads_goal_eff.sql）。
--         设计见 [[广告策略引擎方案]] §4.1.2、[[运营目标数据模型设计]] §3.1。
-- 上游  : 产品页面（运营手工设定）。系统的模式建议运营确认后也由页面写入本表，
--         但建议本身不落在本表的任何字段上——建议是独立机制，规则待设计（方案 §8）。
-- 下游  : ads_goal_eff（按有效期取当天有效行，唯一消费方）
-- 变更  : 新增一行并把旧行的 valid_to 改成新行生效前一天（在前端业务库完成，不覆盖旧行，历史可回溯）。
--         valid_from/valid_to 对整行生效，mode、全部目标数值、agent_note 一起到期/生效。
--         valid_from/valid_to 即版本，不单设 version 字段（与运营日历 stage_conf/event_conf 同范式）。
-- 同步  : T+1 同步到 ODPS，当天在页面上改的设定，最早第二天进入 ads_goal_eff；页面应提示"明日生效"，
--         并约束 valid_from 不早于明天（否则会与 ads_goal_eff"不回刷历史分区"冲突）。
--
-- 写入规则（由产品后端在保存时完成，不是 ODPS 任务）:
--   · mode 取预设值（冲量/平衡/控本/清仓）:
--       disposal_tendency = kb_mode 中该模式的 disposal_tendency，tendency_origin = 'MODE'；
--       agent_note 默认带出 kb_mode.description 的**当时文本**（快照复制，之后 kb_mode 改文案不影响已有行），
--       运营可在其后追加补充，追加不改变 disposal_tendency；想改变处置倾向就改选模式或选"自定义"。
--   · mode = '自定义':
--       agent_note 必填，是运营对这一阶段经营意图的自由描述（如"清掉这批旧版库存，优先保 ACOS，不拓展新词"）；
--       保存时由 Agent 解析 agent_note 判断属于 expand/neutral/shrink 哪一档，写入 disposal_tendency，
--       tendency_origin = 'AGENT'；页面把解析结果展示给运营确认（"系统理解为：收缩档"），运营可改选预设模式；
--       Agent 无法判断（置信度不足、描述自相矛盾）时**不落默认值**，返回运营要求改述或改选预设模式。
--       解析发生在保存时而不是每日跑批：同一段描述只解析一次，之后各天的结果一致、可回放。
--   · mode 为空（运营只设了目标数值，没表达模式意图）: disposal_tendency、tendency_origin 为空，
--       表示"运营没有处置倾向意图"，处置倾向由事件响应或默认值决定（处置层框架设计 §3.4②）。
--
-- 目标数值分三类（方案 §4.1.2.2），全部可空，运营填了就是最终值、不乘任何系数:
--   约束类（硬，任何路径都不得突破）: acos_cap、daily_budget_cap
--   效率类（软，"做到什么水平"）    : target_acos（进入对象级诊断）、target_tacos、target_cvr（只做 ASIN 级进度）
--   规模类（软，"做到多少量"，日均）: target_ad_spend、target_ad_orders、target_total_orders（只做 ASIN 级进度）
--   冲突时优先级：约束类 > 效率类 > 规模类。规模类目标不能以突破上限或效率目标为代价。
--
-- 字段含义（其余字段名即含义，不重复）:
--   mode            冲量/平衡/控本/清仓/自定义，可空。模式只决定处置倾向，不对任何目标数值做系数调整
--   disposal_tendency  运营意图对应的处置倾向 expand/neutral/shrink，可空；写入时由后端填充，见上
--   tendency_origin    处置倾向的来源 MODE（预设模式映射）/AGENT（自定义描述经 Agent 解析），可空；用于审计和回放
--   target_acos     运营设定的目标 ACOS，最终值，直接使用；可空，不填则诊断层 S3 用类目平均 ACOS
--                   （租户内类目 × 生命周期基线，ads_sig_asin_prior.acos_base），不再乘模式系数
--   acos_cap        运营设定的 ACOS 上限（红线），可空，不填则不设上限。
--                   诊断层 S3 用它截断目标和高 ACOS 线（高线 = min(目标 ACOS × 生命周期系数, acos_cap)），
--                   Agent 路径把它当硬约束；不是目标 ACOS 的替代，两者可以同时填
--   target_tacos    目标 TACOS = 广告花费 ÷ 总销售额（含自然单），ASIN 级，可空，只产出进度
--   target_cvr      目标广告转化率 = 广告订单 ÷ 广告点击，ASIN 级，可空，只产出进度；
--                   不改变对象级 CVR 事实阈值（方案 §4.1.2.3）
--   target_ad_spend       日均广告花费目标（站点币种，与广告报表本币一致），可空，只产出进度
--   target_ad_orders      日均广告订单量目标（7 天归因口径，同 dwd_ad_obj_perf_di.orders），可空，只产出进度
--   target_total_orders   日均总订单量目标（含自然单），可空，只产出进度。
--                         口径待确认：dws_asin_sales_di 目前只有 units（销量件数）没有订单数，
--                         暂按 units 计算进度，见运营目标数据模型设计 §5
--   daily_budget_cap 预算上限，可空；和风控层取最严
--   source          目前只有 OPERATOR 一种来源
--   agent_note      目标描述文本（自由文本，长度建议 ≤ 500 字）。预设模式时是 kb_mode.description 的快照加运营追加，
--                   自定义时是运营写的全部意图。**只传给走 Agent 路径的对象，不参与任何计算**；
--                   Agent 只能在约束类目标、风控、动作门槛范围内参考，不能突破。随整行有效期生效/过期。
--                   自定义模式下 disposal_tendency 由它解析而来，所以修改 agent_note 等于重新解析，须重新保存。
--                   入口、影响边界见 [[运营目标数据模型设计]] §3.1.2
-- 配置约束（写入入口拦截；存量用文末自检 SQL 巡检。违反会被 ads_goal_eff 静默按"取 valid_from 更晚的那行"处理，不报错）:
--   1) 同一 (tenant_id, asin) 不允许两条 valid_from/valid_to 区间重叠的有效行
--   2) mode 只能是 冲量/平衡/控本/清仓/自定义 其中之一，或空
--   3) 事件（大促等）不通过本表覆盖目标：全部目标数值只接受运营主动设置的值，
--      系统不得按事件自动写入本表任何字段（方案 §4.1.2.2、§4.1.2.3）
--   4) mode 非空时 disposal_tendency、tendency_origin 必须非空；mode = '自定义' 时 agent_note 必须非空且
--      tendency_origin = 'AGENT'；预设模式时 disposal_tendency 必须等于 kb_mode 中该模式的档位
--   5) 范围：target_acos、acos_cap、target_tacos、target_cvr 都在 (0, 1] 内；
--      target_ad_spend、target_ad_orders、target_total_orders > 0
--   6) 互相矛盾（同时填写时）：acos_cap >= target_acos；
--      target_tacos <= target_acos（TACOS = ACOS × 广告销售占比，不可能高于 ACOS）；
--      target_total_orders >= target_ad_orders（总订单含广告订单）；
--      target_ad_spend <= daily_budget_cap（花费目标超过预算上限必然达不成）
--   7) 近似关系提示（不是错误）：广告花费 ≈ 广告订单 × 客单价 × ACOS，三者同时填且偏差 > 30% 时提示运营确认
-- ============================================================================

create table if not exists asin_goal
(
 tenant_id             string comment '租户ID'
,asin                  string comment 'ASIN'
,mode                  string comment '冲量/平衡/控本/清仓/自定义，可空；只决定处置倾向，不调整目标数值'
,disposal_tendency     string comment '运营意图对应的处置倾向 expand/neutral/shrink，可空；预设模式由后端按 kb_mode 填充，自定义由 Agent 解析 agent_note 得到'
,tendency_origin       string comment '处置倾向来源 MODE预设映射/AGENT自定义解析，可空；用于审计和回放'
,target_acos           double comment '运营设定的目标 ACOS，最终值，直接使用；可空，不填则 S3 用类目平均 ACOS（不乘模式系数）'
,acos_cap              double comment '运营设定的 ACOS 上限（红线），可空；S3 用它截断目标和高 ACOS 线，Agent 当硬约束；须 >= target_acos'
,target_tacos          double comment '目标 TACOS = 广告花费/总销售额，ASIN 级，可空；只产出进度；须 <= target_acos'
,target_cvr            double comment '目标广告转化率 = 广告订单/广告点击，ASIN 级，可空；只产出进度，不改变 CVR 事实阈值'
,target_ad_spend       double comment '日均广告花费目标（站点币种），可空；只产出进度；须 <= daily_budget_cap'
,target_ad_orders      double comment '日均广告订单量目标，可空；只产出进度'
,target_total_orders   double comment '日均总订单量目标（含自然单，口径待确认按 units），可空；只产出进度；须 >= target_ad_orders'
,daily_budget_cap      double comment '预算上限，可空；和风控层取最严'
,source                string comment '设定来源，目前固定 OPERATOR'
,agent_note            string comment '目标描述文本：预设模式=kb_mode.description 快照+运营追加，自定义=运营写的全部意图；只传给走 Agent 路径的对象，不参与任何计算，不能突破约束类目标'
,valid_from            string comment '本行生效日期 yyyy-mm-dd，对整行生效，不填则长期有效'
,valid_to              string comment '本行失效日期 yyyy-mm-dd，不填则长期有效（被新行取代时填新行生效前一天）'
,updated_by            string comment '维护人/系统标识（含模式建议被确认后写入时的标识）'
,updated_at            string comment '更新时间 yyyy-mm-dd hh24:mi:ss'
)
comment '运营目标-运营输入（ASIN 级，产品页面输入，由后端同步到 ODPS，不在 ODPS 内加工）'
lifecycle 3650
;

-- 示例（不执行；列顺序同上，依次为 tenant_id, asin, mode, disposal_tendency, tendency_origin, target_acos, acos_cap,
--       target_tacos, target_cvr, target_ad_spend, target_ad_orders, target_total_orders, daily_budget_cap,
--       source, agent_note, valid_from, valid_to, updated_by, updated_at）
-- insert into table asin_goal values
-- -- 预设模式·控本，长期有效：目标 ACOS 24%，上限 30%；agent_note 是 kb_mode.description 的快照
-- ('<tenant_id>','B0XXXXXXX','控本','shrink','MODE',0.24,0.30,null,null,null,null,null,300,'OPERATOR',
--  '收紧效率要求，优先收缩低效投放，谨慎尝试新投放对象','2026-07-01',null,'xxx','2026-07-01 10:00:00')
-- ,
-- -- 预设模式·清仓，带有效期：快照描述后追加了运营补充；两周后整行失效，恢复默认
-- ('<tenant_id>','B0YYYYYYY','清仓','expand','MODE',0.45,0.55,null,null,450,30,45,500,'OPERATOR',
--  '优先选历史表现好、精准度高的投放对象集中投入，尽快用更多预算清掉库存；通常与主动降价同步配合，不以拓展新流量入口为目的。补充：这批货下周到期',
--  '2026-07-01','2026-07-14','xxx','2026-07-01 10:05:00')
-- ,
-- -- 自定义：运营自己描述意图，Agent 解析为收缩档（tendency_origin = AGENT）
-- ('<tenant_id>','B0WWWWWWW','自定义','shrink','AGENT',0.28,0.35,null,null,null,null,null,null,'OPERATOR',
--  '这个款在清老版本库存，不想再拓展新词，保证 ACOS 不要继续恶化，量掉一点可以接受','2026-07-01','2026-09-30','xxx','2026-07-01 10:08:00')
-- ,
-- -- 只填目标，不表达模式意图：mode、disposal_tendency 为空，处置倾向交给事件响应或默认值
-- ('<tenant_id>','B0ZZZZZZZ',null,null,null,0.30,null,null,null,null,20,28,null,'OPERATOR',null,'2026-07-01',null,'xxx','2026-07-01 10:10:00')
-- ;

-- ============================================================================
-- 上线前自检 SQL（只读，可单独执行）
-- ============================================================================
-- -- 1) 配置约束 1：同一 (tenant_id, asin) 有重叠的有效期区间
-- select a.tenant_id, a.asin, a.valid_from, a.valid_to, b.valid_from, b.valid_to
-- from asin_goal a
-- join asin_goal b
--   on  a.tenant_id = b.tenant_id and a.asin = b.asin
--  and  a.updated_at < b.updated_at
--  and  to_date(nvl(a.valid_from,'1970-01-01'),'yyyy-mm-dd') <= to_date(nvl(b.valid_to  ,'9999-12-31'),'yyyy-mm-dd')
--  and  to_date(nvl(b.valid_from,'1970-01-01'),'yyyy-mm-dd') <= to_date(nvl(a.valid_to  ,'9999-12-31'),'yyyy-mm-dd')
-- ;
--
-- -- 2) 配置约束 2：mode 取值越界
-- select tenant_id, asin, mode from asin_goal
-- where mode is not null and mode not in ('冲量','平衡','控本','清仓','自定义')
-- ;
--
-- -- 3) 配置约束 4：模式与处置倾向不一致；期望 0 行
-- select g.tenant_id, g.asin, g.mode, g.disposal_tendency, g.tendency_origin,
--        case when g.disposal_tendency is null or g.tendency_origin is null          then '模式非空但处置倾向/来源为空'
--             when g.mode = '自定义' and (g.agent_note is null or trim(g.agent_note) = '') then '自定义缺少描述'
--             when g.mode = '自定义' and g.tendency_origin <> 'AGENT'                  then '自定义的来源应为 AGENT'
--             when g.mode <> '自定义' and g.tendency_origin <> 'MODE'                  then '预设模式的来源应为 MODE'
--             when g.mode <> '自定义' and g.disposal_tendency <> k.disposal_tendency   then '预设模式的档位与 kb_mode 不一致'
--             when g.disposal_tendency not in ('expand','neutral','shrink')            then '处置倾向取值越界'
--        end as problem
-- from asin_goal g
-- left join kb_mode k on k.mode = g.mode
-- where g.mode is not null
--   and (g.disposal_tendency is null or g.tendency_origin is null
--        or (g.mode = '自定义' and (g.agent_note is null or trim(g.agent_note) = '' or g.tendency_origin <> 'AGENT'))
--        or (g.mode <> '自定义' and (g.tendency_origin <> 'MODE' or g.disposal_tendency <> k.disposal_tendency))
--        or g.disposal_tendency not in ('expand','neutral','shrink'))
-- ;
--
-- -- 4) 即将到期（7 天内 valid_to 到期）但没有后续覆盖行的 ASIN，提醒运营续期或确认回落默认
-- select a.tenant_id, a.asin, a.mode, a.valid_to
-- from asin_goal a
-- left join asin_goal b
--   on  b.tenant_id = a.tenant_id and b.asin = a.asin
--  and  to_date(nvl(b.valid_from,'1970-01-01'),'yyyy-mm-dd') > to_date(a.valid_to,'yyyy-mm-dd')
-- where a.valid_to is not null
--   and to_date(a.valid_to,'yyyy-mm-dd') between to_date('${bizdate}','yyyymmdd')
--                                            and dateadd(to_date('${bizdate}','yyyymmdd'), 7, 'dd')
--   and b.asin is null
-- ;
--
-- -- 5) 配置约束 5：范围越界；期望 0 行
-- select tenant_id, asin, target_acos, acos_cap, target_tacos, target_cvr,
--        target_ad_spend, target_ad_orders, target_total_orders
-- from asin_goal
-- where (target_acos   is not null and (target_acos   <= 0 or target_acos   > 1))
--    or (acos_cap      is not null and (acos_cap      <= 0 or acos_cap      > 1))
--    or (target_tacos  is not null and (target_tacos  <= 0 or target_tacos  > 1))
--    or (target_cvr    is not null and (target_cvr    <= 0 or target_cvr    > 1))
--    or (target_ad_spend     is not null and target_ad_spend     <= 0)
--    or (target_ad_orders    is not null and target_ad_orders    <= 0)
--    or (target_total_orders is not null and target_total_orders <= 0)
-- ;
--
-- -- 6) 配置约束 6：同时填写的目标互相矛盾；期望 0 行
-- select tenant_id, asin, target_acos, acos_cap, target_tacos, target_ad_orders, target_total_orders,
--        target_ad_spend, daily_budget_cap,
--        case when acos_cap < target_acos                   then 'ACOS上限低于目标ACOS'
--             when target_tacos > target_acos               then '目标TACOS高于目标ACOS'
--             when target_total_orders < target_ad_orders   then '总订单目标低于广告订单目标'
--             when target_ad_spend > daily_budget_cap       then '花费目标超过预算上限'
--        end as conflict
-- from asin_goal
-- where (acos_cap < target_acos)
--    or (target_tacos > target_acos)
--    or (target_total_orders < target_ad_orders)
--    or (target_ad_spend > daily_budget_cap)
-- ;
--
-- -- 7) 配置约束 7：广告花费 ≈ 广告订单 × 客单价 × ACOS 偏差超过 30%（仅提示运营确认，不是错误）
-- --    只检查三项都由运营填写的行；客单价取信号层 S2-2 的 aov
-- select g.tenant_id, g.asin, g.target_ad_spend, g.target_ad_orders, g.target_acos, p.aov,
--        g.target_ad_orders * p.aov * g.target_acos as implied_spend
-- from asin_goal g
-- join ads_sig_asin_prior p
--   on  p.dt = '${bizdate}' and p.tenant_id = g.tenant_id and p.asin = g.asin
-- where g.target_ad_spend is not null and g.target_ad_orders is not null and g.target_acos is not null
--   and abs(g.target_ad_spend / (g.target_ad_orders * p.aov * g.target_acos) - 1) > 0.3
-- ;
-- ============================================================================
