-- ============================================================================
-- 表名  : ad_ai_sig_ops_cal_metric_type_conf
-- 中文名: 评估指标枚举配置（运营日历 · metric_type 维表）
-- 粒度  : 一个 metric_type 取值一行（目前 3 行）
-- 定位  : outcome_df.metric_type 的机器枚举值 → 人类可读目的描述的唯一映射表；
--         outcome_df 写入时 join 一次物化成 metric_label，下游不再各自翻译。
-- 维护  : 不分区，不由日任务覆盖；新增枚举值（目前没有迹象）时人工追加一行并重跑本脚本。
-- ============================================================================

create table if not exists ad_ai_sig_ops_cal_metric_type_conf
(
 metric_type   string comment '枚举值 traffic/conversion/terminal_review'
,metric_label  string comment '人类可读目的描述（简短，供列表/卡片展示）'
,metric_desc   string comment '更详细说明，含典型场景（供排查、Agent 上下文使用）'
)
comment '评估指标枚举配置（运营日历-metric_type 维表）'
;

insert overwrite table ad_ai_sig_ops_cal_metric_type_conf
select metric_type, metric_label, metric_desc
from (
    select 'traffic' as metric_type, '引流' as metric_label
          ,'对象尚未获得足够曝光/点击，本次动作的目的是让流量先起来，暂不要求出单或控制 ACOS，典型场景：BF_TRGT_04 冷启动提价' as metric_desc
    union all
    select 'conversion', '控转化'
          ,'对象已有一定流量，本次动作的目的是提升订单、控制 ACOS，是最常见的默认目的'
    union all
    select 'terminal_review', '终止复查'
          ,'暂停或否定类不可逆动作，没有常规观察期，动作后第 14 天做一次事后复查'
) t
;
