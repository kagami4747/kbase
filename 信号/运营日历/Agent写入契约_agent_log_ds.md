---
publish: true
---

# Agent 写入契约：`ad_ai_sig_ops_cal_agent_log_ds`

> 读者：负责 Agent 写入逻辑（写入工具/服务）的开发，以及执行层的 Agent。
> 背景和设计理由见 [[运营日历数据模型设计]] 5.3。本文只说**写什么、什么时候写、怎么校验**。
> 状态：草案。写入工具的实际形态、写入权限尚未确认（见末尾“待确认”）。

## 1. 这张表是干什么的

Agent 每做一件事，追加一行；数仓不会改它。两张表会读它：

| 读它的表 | 用来干什么 |
|---|---|
| `ad_ai_sig_ops_cal_action_ds`（动作表） | 把操作日志里的某一行认出来是 Agent 做的，补上诊断编号、流程实例、步骤 |
| `ad_ai_sig_ops_cal_timeline_df`（日历表） | 还原每个对象每天处于哪个流程、第几步、观察期到哪天 |

**写错的后果是静默的**：关联不上只会得到 NULL，不会报错。日历表里“没有流程记录”会被 Agent 读成“不在观察期”，导致该等的对象被重复处置。所以第 5 节的校验必须做，不能只靠约定。

## 2. 两类记录

| record_type | 什么时候写 | 必填的核心字段 |
|---|---|---|
| `ACTION` | 调用广告接口**并拿到返回结果之后**，每执行一次动作写一行 | 见 3.1 |
| `FLOW_EVENT` | 处置流程的状态发生变化时，**即使没有广告动作也要写** | 见 3.2 |

一个流程实例通常是：`START` → 若干 `ACTION`（带 `process_id/step_no`）→ 观察期结束时写 `ADVANCE` 或 `FINISH_*` / `HANDOVER`。

## 3. 字段说明

### 3.1 所有记录都必填

| 字段 | 说明 |
|---|---|
| `agent_log_id` | 全局唯一。同一事件**重试时必须用同一个值**，见第 6 节 |
| `record_type` | `ACTION` 或 `FLOW_EVENT` |
| `tenant_id`、`profile_id` | 租户、广告配置（站点级） |
| `obj_type`、`obj_id` | **流程对象**，规则见第 4 节；`ASIN_TERM` 仅用于组合流程，日历表暂不展示 |
| `event_time_bj` | 事件时间，北京时间 `yyyy-mm-dd hh24:mi:ss` |
| `event_date_bj` | 事件日期，北京时间 `yyyy-mm-dd`，必须等于 `event_time_bj` 的日期部分 |
| `ds` | 分区，`event_date_bj` 去掉横线，如 `20261203` |

### 3.2 按记录类型

| 字段 | ACTION | FLOW_EVENT | 说明 |
|---|---|---|---|
| `campaign_id` | 必填 | 建议填 | 动作表关联键之一 |
| `ad_group_id` | 有则填 | 有则填 | |
| `entity_type` | **必填** | 可空 | 取值同动作表：`CAMPAIGN/AD_GROUP/AD/KEYWORD/PRODUCT_TARGETING/NEGATIVE_KEYWORD` |
| `entity_id` | **必填** | 可空 | 被操作对象ID；新增类动作是接口**返回的新对象ID** |
| `action_type` | **必填** | 可空 | 取值同动作表：`BID_UP/BID_DOWN/BUDGET_UP/BUDGET_DOWN/SET_PLACEMENT_BID/ADD_NEGATIVE/ADD_TARGET/CREATE/PAUSE/ENABLE` |
| `expected_before_value`、`expected_after_value` | 建议填 | 空 | 提交时的当前值、目标值 |
| `exec_status` | **必填** | 空 | `SUBMITTED/SUCCESS/FAILED`。**只有 SUBMITTED 和 SUCCESS 会被动作表关联** |
| `exec_result` | 失败时填原因 | 空 | |
| `review_mode` | 必填 | 空 | `SUGGEST_ONLY/HUMAN_CONFIRMED/AUTO` |
| `reviewer` | `HUMAN_CONFIRMED` 时必填 | 空 | |
| `diagnosis_code` | 触发了诊断则填 | 建议填 | 如 `AD_TRAF_01` |
| `flow_id` | 属于某流程则填 | **必填** | 处置流程**模板**编号，如 `BF_TRGT_04`、`CF_PROB_01`；与 `process_id`（流程**实例**ID）是两个概念，不能互相推导，见 3.2.1 |
| `process_id` | 属于某流程则填 | **必填** | 处置流程实例ID |
| `step_no` | 属于某流程则填 | **必填** | 当前步骤，从 1 开始 |
| `process_status` | 属于某流程则填 | **必填** | `RUNNING/FINISHED/HANDOVER` |
| `flow_event` | 固定 `ACTION` | **必填** | 见 3.3 |
| `observe_until` | 进入观察期时填 | 进入观察期时填 | 观察期截止日，**站点当地日期** `yyyy-mm-dd` |
| `agent_run_id` | 必填 | 必填 | Agent 本次运行ID，用于追踪 |

不属于任何流程的单次动作（例如运营让 Agent 直接改一个出价），`flow_id/process_id/step_no/process_status/diagnosis_code` 留空；这类记录**不会出现在日历表的流程状态里**，只会让动作表标出 `AGENT`。

### 3.2.1 `flow_id` 为什么不能从别的字段推出来

`diagnosis_code` 回答"为什么触发"，`flow_id` 回答"走的是哪个处置流程"，两者不是一一对应：

- 同一诊断可能喂给不同流程，或被流程内部移交：`AD_PERF_01`/`AD_PERF_02` 既可能走 `BF_TRGT_01`，也可能按"例外"移交进 `CF_PROB_01`（见《广告策略引擎-处置层框架设计》§4.1 的 `exceptions.handover`）；
- 同一动作原语在不同流程、不同步骤里的评估方式不同：`BID_UP` 在 `BF_TRGT_02`（放量提价）按转化评估，在 `BF_TRGT_04`（冷启动提价）按流量评估；`CF_PROB_01` 走到状态 S5 时同样是 `BID_UP` + 按流量评估，但它的入口诊断是收缩类的 `AD_PERF_01/02`——如果试图从 `diagnosis_code` 反推评估方式，这一步会被反推错。

所以 `flow_id` 必须由 Agent 直接提供（它知道自己当前在执行哪个流程），不能由数仓下游从 `diagnosis_code` 或 `action_type` 反推。取值就是处置流程编号本身（`BF_XXXX_NN` / `CF_XXXX_NN`），与业务说明、执行规格 frontmatter 里的 `flow_id` 同一套编号，见《广告策略引擎-处置层框架设计》§5 流程目录。

### 3.3 `flow_event` 与 `process_status` 的对应

| flow_event | 含义 | process_status |
|---|---|---|
| `START` | 流程实例开始 | `RUNNING` |
| `ACTION` | 流程内执行了动作（ACTION 记录） | `RUNNING` |
| `ADVANCE` | 观察期结束、无效，进入下一步（没有动作也要写） | `RUNNING` |
| `FINISH_RECOVERED` | 观察期结束，已恢复，实例结束 | `FINISHED` |
| `FINISH_NO_EFFECT` | 所有步骤用完仍无效，实例结束 | `FINISHED` |
| `FINISH_WORSENED` | 变差，撤回并结束 | `FINISHED` |
| `HANDOVER` | 移交人工或其他流程 | `HANDOVER` |

**日历表据此判断“是否在观察期”**：`process_status='RUNNING'` 且 `observe_until >= 今天`。所以结束和移交一定要写，否则最后一条永远是 `RUNNING`，对象会被认为一直在观察期。

## 4. `obj_type` / `obj_id`：流程对象怎么定

这两个字段决定日历表里状态挂到哪一行，**与动作操作的 `entity` 可以不同**。

处置流程的执行规格里没有“日历对象层级”这个字段，只有触发对象类型：基础流程是 `trigger.object_types`，组合流程是 `scope`。日历表目前只有 `CAMPAIGN` 和 `TARGET` 两层，所以需要一张固定的映射，由写入工具维护（不需要改 yaml）：

| 流程 | 流程定义里的对象类型 | obj_type | obj_id |
|---|---|---|---|
| BF_CAMP_01/02/03 | `CAMPAIGN` | `CAMPAIGN` | 活动ID |
| BF_TRGT_01/02/03/04 | `KEYWORD`、`TARGET`、`AUTO_TARGET` | `TARGET` | 投放词/定向的 `entity_id` |
| BF_PLMT_01/02 | `PLACEMENT`（广告位） | `CAMPAIGN`（暂挂活动） | 活动ID |
| BF_PRAD_01 | `PRODUCT_AD`（推广品） | `CAMPAIGN`（暂挂活动） | 活动ID |
| BF_TERM_01 | `SEARCH_TERM`、`SEARCH_ASIN` | `CAMPAIGN`（暂挂活动） | 活动ID |
| CF_PROB_01、CF_OPPT_01、CF_OPPT_02 | 组合流程 `scope: ASIN_TERM`（推广ASIN × 词，跨活动） | **暂无对应层级** | — |
| 不属于任何流程的单次动作 | — | 同动作表规则：`entity_type` 为 `KEYWORD/PRODUCT_TARGETING` 且动作为竞价或暂停/开启 → `TARGET`，其余 → `CAMPAIGN` | 对应ID |

`flow_id` 不需要这张映射表：它直接取上表最左列的流程编号本身（如 `BF_TRGT_04`），由 Agent 在写入时原样带上。

要点：

1. **由流程定义决定，不由模型临场判断。** 写入工具按上表从流程编号查出 `obj_type`，再从流程实例的对象取 `obj_id`。
2. **与动作表保持同一份规则。** 动作表里的推导在 SQL 里，写入工具里的映射在代码里，两处需要一起维护，建议把映射表本身放在知识库里并标注版本。
3. **三个组合流程目前挂不上。** 它们的实例是“推广ASIN × 词”，没有对应的活动或投放对象，日历表看不到它们的流程状态。要支持需要新增一个 `ASIN_TERM` 层级（`obj_id` 为 `推广ASIN|词`）并让日历表按该层级出行，此事待定，见第 9 节。在此之前，这三个流程的 `FLOW_EVENT` 仍应写入，只是日历表暂不展示。

## 5. 写入工具的校验（草案）

校验放在写入层，不通过就拒绝写入并返回原因，不要写进去再靠下游发现。

```json
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "title": "agent_log_ds record",
  "type": "object",
  "required": ["agent_log_id","record_type","agent_run_id","tenant_id","profile_id",
               "obj_type","obj_id","event_time_bj","event_date_bj"],
  "properties": {
    "record_type":  {"enum": ["ACTION","FLOW_EVENT"]},
    "obj_type":     {"enum": ["CAMPAIGN","TARGET","ASIN_TERM"]},
    "obj_id":       {"type": "string", "minLength": 1},
    "event_time_bj":{"type": "string", "pattern": "^\\d{4}-\\d{2}-\\d{2} \\d{2}:\\d{2}:\\d{2}$"},
    "event_date_bj":{"type": "string", "pattern": "^\\d{4}-\\d{2}-\\d{2}$"},
    "entity_type":  {"enum": ["CAMPAIGN","AD_GROUP","AD","KEYWORD","PRODUCT_TARGETING","NEGATIVE_KEYWORD"]},
    "action_type":  {"enum": ["BID_UP","BID_DOWN","BUDGET_UP","BUDGET_DOWN","SET_PLACEMENT_BID",
                              "ADD_NEGATIVE","ADD_TARGET","CREATE","PAUSE","ENABLE"]},
    "exec_status":  {"enum": ["SUBMITTED","SUCCESS","FAILED"]},
    "review_mode":  {"enum": ["SUGGEST_ONLY","HUMAN_CONFIRMED","AUTO"]},
    "process_status":{"enum": ["RUNNING","FINISHED","HANDOVER"]},
    "flow_event":   {"enum": ["ACTION","START","ADVANCE","FINISH_RECOVERED","FINISH_NO_EFFECT","FINISH_WORSENED","HANDOVER"]},
    "observe_until":{"type": "string", "pattern": "^\\d{4}-\\d{2}-\\d{2}$"},
    "step_no":      {"type": "integer", "minimum": 1},
    "flow_id":      {"type": "string", "minLength": 1}
  },
  "allOf": [
    {"if":   {"properties": {"record_type": {"const": "ACTION"}}},
     "then": {"required": ["campaign_id","entity_type","entity_id","action_type","exec_status","review_mode"],
              "properties": {"flow_event": {"const": "ACTION"}}}},
    {"if":   {"properties": {"record_type": {"const": "FLOW_EVENT"}}},
     "then": {"required": ["process_id","step_no","process_status","flow_event","flow_id"],
              "properties": {"flow_event": {"not": {"const": "ACTION"}}}}},
    {"if":   {"required": ["process_id"]},
     "then": {"required": ["step_no","process_status","flow_id"]}},
    {"if":   {"properties": {"review_mode": {"const": "HUMAN_CONFIRMED"}}, "required": ["review_mode"]},
     "then": {"required": ["reviewer"]}}
  ]
}
```

除 schema 之外，还要在代码里校验这几条（schema 表达不了）：

| # | 校验 | 失败处理 |
|---|---|---|
| 1 | `event_date_bj` 等于 `event_time_bj` 的日期部分，`ds` 等于 `event_date_bj` 去横线 | 拒绝 |
| 2 | `FINISH_*` / `HANDOVER` 的 `process_status` 必须是 `FINISHED` / `HANDOVER` | 拒绝 |
| 3 | 同一 `process_id` 的 `step_no` 不得小于已写入的最大值 | 拒绝，除非是重试同一条（`agent_log_id` 相同） |
| 4 | `ACTION` 的 `entity_id` 非空；新增类动作必须是接口返回的新ID | 拒绝 |
| 5 | `obj_type/obj_id` 与流程定义的对象层级一致 | 拒绝 |
| 6 | `process_id` 非空但 `flow_id` 为空，或 `flow_id` 不是已发布的处置流程编号（见《广告策略引擎-处置层框架设计》§5 流程目录） | 拒绝 |

## 6. 幂等与重试

MaxCompute 表没有唯一约束，同一条记录写两次就是两行。

- `agent_log_id` 由写入工具**确定性生成**：`md5(agent_run_id | record_type | process_id | step_no | flow_event | entity_id | action_type | 本次运行内的序号)`。重试同一事件必须得到同一个值，不能用随机数。
- 下游对重复有一定容忍：动作表按 `agent_log_id` 只配一次，日历表每个对象每天只取最后一条。但不要依赖这一点，重复仍按数据质量问题处理（第 7 节）。

## 7. 数据质量规则（数仓侧兜底）

在 DataWorks 对该表配置，前面几层漏了才靠它报警：

| # | 规则 | 级别 |
|---|---|---|
| 1 | `obj_type` 不在 `CAMPAIGN/TARGET/ASIN_TERM`，或 `obj_id` 为空 | 强，阻断 |
| 2 | `ACTION` 行缺 `entity_type/entity_id/action_type/exec_status` | 强 |
| 3 | `FLOW_EVENT` 行缺 `process_id/step_no/process_status/flow_event` | 强 |
| 4 | `agent_log_id` 重复 | 弱 |
| 5 | 同一 `process_id` 的 `step_no` 倒退 | 弱 |
| 6 | `process_status='RUNNING'` 且 `observe_until` 已过期超过 7 天、之后再无记录 | 弱（疑似漏写结束事件） |
| 7 | `ACTION` 行在动作表里 3 天内仍未匹配到日志行（`exec_status` 为 SUCCESS） | 弱（疑似关联键写错或接口未真正生效） |
| 8 | `process_id` 非空但 `flow_id` 为空 | 强，阻断 |

## 8. 已知限制

- **日期口径差 1 天**：`event_date_bj` 是北京日期，日历表按站点当地日期（报表日期）对齐，跨天的事件最多相差 1 天。`observe_until` 约定用站点当地日期，以与日历表一致。
- **写得晚会漏**：回写晚于动作表当天任务写入时，需重跑该分区才能补上；`ACTION` 应当在接口返回后立即写，不要攒批。
- **日历表覆盖面**：只含近 90 天内有花费或有动作的对象；无花费且无动作的对象没有日历行，也就看不到流程状态。
- **非 CAMPAIGN/TARGET 层的流程**（搜索词、广告位、商品层）暂时挂到活动上，同一活动下多个这类流程会共用一条状态，粒度粗。

## 9. 待确认

| # | 事项 |
|---|---|
| 1 | 写入工具/服务的实际形态（是否经过 MCP 写入工具、是否已有校验层），决定第 5 节放哪 |
| 2 | Agent 实际运行身份对生产项目是否有建表、追加写入权限（见设计文档 5.3 的验证清单） |
| 3 | 第 4 节的流程→对象层级映射由谁维护、放哪；三个组合流程（`ASIN_TERM`）是否要让日历表支持 |
| 4 | `agent_log_id` 的序号由谁维护（写入工具还是 Agent 运行时） |
| 5 | **流程进度的口径**：处置层框架 2.4 节写“流程进度由对象的实际状态和完整操作日志推导，不使用流程实例自己的步骤计数”，而 2.2 节又写“从运营日历取流程实例状态”。本表的 `step_no`、`process_status` 是 Agent 视角的记录，日历表据此给出 `flow_*`。两者冲突时（如运营手动干预后），建议以操作日志推导为准，`flow_*` 只用于“是否在观察期”和追溯；需要框架设计方确认 |
| 6 | `flow_id` 写入时是否需要校验属于《广告策略引擎-处置层框架设计》§5 流程目录中状态为“启用”的编号，还是任意已定义编号（含“暂缓”状态）均可接受 |
