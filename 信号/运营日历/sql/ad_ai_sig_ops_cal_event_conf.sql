-- ============================================================================
-- 表名  : ad_ai_sig_ops_cal_event_conf
-- 中文名: 运营日历-销售事件配置（平台大促 / 季节节点 / 租户节点 / 租户阶段）
-- 粒度  : 一个事件在一个作用域内的一行声明（不是展开后的天）
-- 定位  : 事件日历的唯一事实源。把“有哪些事件、什么时候、对谁生效”（数据）
--         和“展开成 租户×站点×事件×天”（代码）分开：
--           event_conf  = 声明（人/Agent 维护，几行~几十行）
--           event_df    = 展开（批任务机械生成，数百万行）
--         改日期只改本表，event_df 的任务代码不动。
-- 上游  : 人工 / 业务确认 / Agent（websearch 后按写入契约追加）
-- 下游  : ad_ai_sig_ops_cal_event_df（唯一消费方）
--         → stage_df / timeline_df / 信号层 PD_INVT_01 大促系数
-- 维护  : 不分区，不由日任务覆盖。
-- 变更  : 新增一行并把旧行的 valid_to 改成新行生效前一天；不覆盖旧行，历史可回溯。
--         valid_from/valid_to 即版本，不单设 version 字段（与 stage_conf 同范式）。
--
-- 事件的分类（两条正交轴，不是“平台/租户”一条）:
--   scope_type      PLATFORM=该站点所有卖家共有 / TENANT=该店铺自有
--   是否作用于全店  全店 → 留在本表；部分商品（季节、断货、清货）→ 不进本表
--
--   event_type              含义                              作用域        进本表
--   PLATFORM_PROMO          平台大促(Prime Day/秋促/黑五网一)  PLATFORM      是
--   PLATFORM_SEASON         平台季节节点(圣诞/新年/情人节…)    PLATFORM      是
--   TENANT_NODE             租户自有节点(自有促销/清仓活动期)  TENANT        是
--   TENANT_PHASE            租户全店打法阶段(平稳期/大促备战)  TENANT        是
--   （无）断货 / 清货       —— 真实粒度是子ASIN状态，不是事件，见下
--
-- 为什么断货/清货不在这里:
--   本表键是 站点 × 事件 × 日期，只能表达“全店断货”这种不存在的东西。
--   一个店 500 个子ASIN，一部分断货一部分清货是同时发生的。
--   正确位置是对象层状态：stage_df 的 stock_status / clearance_flag，
--   或独立的 sku_state_df。取值必须允许 UNKNOWN（库存表常缺数据：
--   美卓在 dws_scm_ivt_amazon_asin_df 9–11 月 0 行）。
--   计划清货（“这批款 2/1–3/31 清仓”）是租户级声明，可用 TENANT_NODE + remark 表达；
--   实际是否在清，走对象层。
--
-- 季节性为什么不在这里:
--   “冬季款当季、夏季款过季”要求同一租户同一天对不同 ASIN 输出不同结论，
--   这是 对象属性 × 日期，而本表键是 站点 × 日期，表达不了。
--   已在 stage_df 的 season_inferred / season_label 中处理；
--   v2 应升级为商品季节属性表 ad_ai_sig_ops_cal_asin_season_conf。
--
-- 配置约束（违反会静默出错，写入前必须自检）:
--   1) 同 (marketplace_id, event_id) 不允许同时存在“精确站点行”和“ALL 兜底行”。
--      否则同一天出两行，is_primary 只压掉其中一个。
--      要么按站点一行行写，要么该事件只写 ALL。
--   2) 同 (marketplace_id, event_id) 不允许两条 DURING 区间重叠
--      （不同年份/不同 valid_from 不算重叠）。
--   3) PLATFORM 事件的日期是“站点当地日期”，websearch 拿到的也是当地日期，
--      写入时不做时区换算。
--   4) coef 只在 PLATFORM_PROMO 上有业务含义，其余写 1.0；
--      PD_INVT_01 的库存系数只读 PLATFORM_PROMO 的 coef。
--   5) 必须先有 scope_type 再填 marketplace_id / tenant_id：
--      PLATFORM → marketplace_id 必填（ALL 仅兜底）、tenant_id='ALL'
--      TENANT   → tenant_id 必填、marketplace_id 可为 ALL（不限站点）
--
-- Agent 写入契约（详见《运营日历_事件日历优化方案.md》第 7 节）:
--   · 只 INSERT 新行，不 UPDATE / 不 DELETE（MaxCompute 普通表无行级 UPDATE）
--   · 幂等：conf_id = md5(event_id|marketplace_id|tenant_id|start_dt|status)
--   · 只在 diff 时写，且只处理 start_dt 落在未来 90 天内的事件
--   · confidence 天花板 MEDIUM（HIGH 只能人工确认后赋予）
--   · source_url / fetched_at 必填，无溯源的日期不入库
-- ============================================================================

create table if not exists ad_ai_sig_ops_cal_event_conf
(
 conf_id        string  comment '配置行唯一键 md5(event_id|marketplace_id|tenant_id|start_dt|status)，Agent 幂等写入用'
,event_id      string  comment '事件ID，建议平台事件加 P_ 前缀、租户事件加 T_ 前缀'
,event_name    string  comment '事件名称'
,event_type    string  comment '事件类型 PLATFORM_PROMO/PLATFORM_SEASON/TENANT_NODE/TENANT_PHASE'
,scope_type    string  comment '作用域 PLATFORM=站点所有卖家共有/TENANT=该店铺自有'
,marketplace_id string comment '站点ID，PLATFORM 必填；ALL=该事件对所有站点生效（仅兜底）'
,marketplace_name string comment '站点名称，冗余便于人工核对'
,tenant_id     string  comment '租户ID，TENANT 必填；PLATFORM 填 ALL'
,start_dt      string  comment '事件开始日期（站点当地）yyyy-mm-dd'
,end_dt        string  comment '事件结束日期（站点当地）yyyy-mm-dd，单日事件=start_dt'
,pre_days      int     comment '预热期天数，事件开始前 N 天起算 phase=PRE，默认 7'
,post_days     int     comment '收尾期天数，事件结束后 N 天仍算 phase=POST，默认 3'
,coef          double  comment '大促系数，库存与预算计算用；仅 PLATFORM_PROMO 有业务含义，其余 1.0'
,priority      int     comment '同日多事件时谁当主事件，越大越优先，默认 100'
,is_planned    int     comment '是否计划事件 1计划/0已确认发生'
,status        string  comment '状态 PLANNED=待确认/CONFIRMED=已确认/CHANGED=日期变更/CANCELLED=取消'
,confidence    string  comment '置信度 HIGH=官方公告或人工确认/MEDIUM=搜索推断/LOW=待核实'
,source        string  comment '来源 AGENT_WEB=Agent搜索/KB=知识库/BUSINESS=业务提供/LEGACY=旧硬编码迁移'
,source_url    string  comment '来源链接，Agent 写入必填'
,fetched_at    string  comment '抓取/录入时间 yyyy-mm-dd hh24:mi:ss'
,remark        string  comment '备注，如“日期未定，暂用上一年代表”'
,valid_from    string  comment '本配置行生效日期 yyyy-mm-dd'
,valid_to      string  comment '失效日期，空为长期有效（被新行取代时填新行生效前一天）'
,updated_by    string  comment '维护人/Agent标识'
,updated_at    string  comment '更新日期 yyyy-mm-dd'
)
comment '运营日历-销售事件配置（事件日历唯一事实源，人工与Agent维护）'
lifecycle 3650
;


-- ============================================================================
-- 种子数据（美国站 2026 年，与旧 event_df.sql 内联的 6 个事件对齐）
--
-- 来源说明：
--   1) Prime Day / 秋季大促 / 黑五网一 / 圣诞 / 新年：迁移自旧 event_df.sql 内联配置，
--      其中 Prime Day 与秋季大促的日期取自子不语打法文档，
--      黑五网一取自美卓分析 → source=LEGACY，confidence=MEDIUM（待官方确认后升 HIGH）
--   2) 情人节 / 母亲节 / 父亲节 / 春季大促 / 开学季：来自
--      fenghuo_db.dim_pub_amazon_sales_calendar（2025 年日期），仅作新增节点的参考，
--      2026 年日期需另行核实 → 本脚本不写入，避免把 2025 日期当 2026 用。
--   3) 该参考表 11 行中有 3 行备注为“日期未定，暂时用2024代表”，
--      说明它本身是预估值，不能作为运行时依赖，只能当种子线索。
--
-- 若要执行的写法（先确认目标库，再用 insert into 追加，不要覆盖重跑）：
-- insert into table fenghuo_db.ad_ai_sig_ops_cal_event_conf values
--  (md5(concat_ws('|','P_PRIME_DAY','ATVPDKIKX0DER','ALL','2026-06-23','PLANNED'))
--  ,'P_PRIME_DAY','Prime Day','PLATFORM_PROMO','PLATFORM','ATVPDKIKX0DER','美国站','ALL'
--  ,'2026-06-23','2026-06-26',7,3,3.0,100,1,'PLANNED','MEDIUM','LEGACY'
--  ,null,null,'旧 event_df.sql 内联，取自子不语打法文档','2026-01-01',null,'migration','2026-12-03')
-- ,(md5(concat_ws('|','P_PRIME_BIG_DEAL_DAYS','ATVPDKIKX0DER','ALL','2026-10-04','PLANNED'))
--  ,'P_PRIME_BIG_DEAL_DAYS','Prime Big Deal Days 秋季大促','PLATFORM_PROMO','PLATFORM','ATVPDKIKX0DER','美国站','ALL'
--  ,'2026-10-04','2026-10-07',7,3,3.0,100,1,'PLANNED','MEDIUM','LEGACY'
--  ,null,null,'旧 event_df.sql 内联，取自子不语打法文档','2026-01-01',null,'migration','2026-12-03')
-- ,(md5(concat_ws('|','P_BLACK_FRIDAY','ATVPDKIKX0DER','ALL','2026-11-27','PLANNED'))
--  ,'P_BLACK_FRIDAY','Black Friday','PLATFORM_PROMO','PLATFORM','ATVPDKIKX0DER','美国站','ALL'
--  ,'2026-11-27','2026-11-27',7,3,3.0,100,1,'PLANNED','MEDIUM','LEGACY'
--  ,null,null,'旧 event_df.sql 内联，取自美卓分析','2026-01-01',null,'migration','2026-12-03')
-- ,(md5(concat_ws('|','P_CYBER_MONDAY','ATVPDKIKX0DER','ALL','2026-11-30','PLANNED'))
--  ,'P_CYBER_MONDAY','Cyber Monday','PLATFORM_PROMO','PLATFORM','ATVPDKIKX0DER','美国站','ALL'
--  ,'2026-11-30','2026-11-30',7,3,3.0,100,1,'PLANNED','MEDIUM','LEGACY'
--  ,null,null,'旧 event_df.sql 内联，取自美卓分析','2026-01-01',null,'migration','2026-12-03')
-- ,(md5(concat_ws('|','P_CHRISTMAS','ATVPDKIKX0DER','ALL','2026-12-20','PLANNED'))
--  ,'P_CHRISTMAS','Christmas','PLATFORM_SEASON','PLATFORM','ATVPDKIKX0DER','美国站','ALL'
--  ,'2026-12-20','2026-12-26',7,3,2.0,80,1,'PLANNED','LOW','LEGACY'
--  ,null,null,'旧 event_df.sql 中为示例值，需业务确认','2026-01-01',null,'migration','2026-12-03')
-- ,(md5(concat_ws('|','P_NEW_YEAR','ATVPDKIKX0DER','ALL','2026-12-31','PLANNED'))
--  ,'P_NEW_YEAR','New Year','PLATFORM_SEASON','PLATFORM','ATVPDKIKX0DER','美国站','ALL'
--  ,'2026-12-31','2027-01-02',7,3,1.5,80,1,'PLANNED','LOW','LEGACY'
--  ,null,null,'旧 event_df.sql 中为示例值，需业务确认','2026-01-01',null,'migration','2026-12-03')
-- ;
-- ============================================================================


-- ============================================================================
-- 上线前自检 SQL（只读，可单独执行）
-- ============================================================================
-- -- 1) 配置约束 1：同一 (marketplace_id, event_id) 同时有站点行和 ALL 兜底行
-- select marketplace_id, event_id, count(1) n
-- from fenghuo_db.ad_ai_sig_ops_cal_event_conf
-- where status <> 'CANCELLED'
-- group by marketplace_id, event_id
-- having count(1) > 1
-- ;
--
-- -- 2) 配置约束 2：同一 (marketplace_id, event_id) 有重叠的 DURING 区间
-- select a.event_id, a.marketplace_id, a.start_dt, a.end_dt, b.start_dt, b.end_dt
-- from fenghuo_db.ad_ai_sig_ops_cal_event_conf a
-- join fenghuo_db.ad_ai_sig_ops_cal_event_conf b
--   on  a.event_id = b.event_id
--  and a.marketplace_id = b.marketplace_id
--  and a.conf_id < b.conf_id
--  and a.status <> 'CANCELLED' and b.status <> 'CANCELLED'
--  and to_date(a.start_dt,'yyyy-mm-dd') <= to_date(b.end_dt,'yyyy-mm-dd')
--  and to_date(b.start_dt,'yyyy-mm-dd') <= to_date(a.end_dt,'yyyy-mm-dd')
-- ;
--
-- -- 3) 作用域完整性：PLATFORM 缺站点、TENANT 缺租户
-- select conf_id, event_id, event_type, scope_type, marketplace_id, tenant_id
-- from fenghuo_db.ad_ai_sig_ops_cal_event_conf
-- where (scope_type = 'PLATFORM' and (marketplace_id is null or marketplace_id = ''))
--    or (scope_type = 'TENANT'   and (tenant_id is null or tenant_id = 'ALL' or tenant_id = ''))
-- ;
--
-- -- 4) Agent 写入的溯源完整性
-- select conf_id, event_id, source, confidence, source_url, fetched_at
-- from fenghuo_db.ad_ai_sig_ops_cal_event_conf
-- where source = 'AGENT_WEB'
--   and (source_url is null or fetched_at is null or confidence = 'HIGH')
-- ;
--
-- -- 5) 陈旧告警：已进入未来 45 天窗口但仍是待确认/低置信
-- select conf_id, event_id, marketplace_id, start_dt, status, confidence
-- from fenghuo_db.ad_ai_sig_ops_cal_event_conf
-- where status in ('PLANNED','CHANGED')
--   and confidence in ('LOW','MEDIUM')
--   and to_date(start_dt,'yyyy-mm-dd') between dateadd(to_date('${bizdate}','yyyymmdd'), 0, 'dd')
--                                         and dateadd(to_date('${bizdate}','yyyymmdd'), 45, 'dd')
-- ;
-- ============================================================================
