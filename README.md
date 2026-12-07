# 推光漆器 · 髹涂工序管理服务（Ruby）

给推光漆器作坊用的髹涂工序排程与窗口管控服务。它不按日历"猜"漆干没干，
而是把**大漆在不同温湿度下的干固速度**、**每道漆的厚度差异**、
**描金/螺钿的操作窗口**和**师傅对复杂变更的裁定**做成一个可计算、
可记录、可回放的领域服务，并自带一个当班工作台页面和 JSON API。

> 运行时**零第三方 gem 依赖**（只用 Ruby 标准库 `json` / `time` / `webrick`），
> 测试用系统自带的 minitest。Ruby 2.6+ 即可运行。

---

## 1. 作坊的痛点，以及服务怎么对应

| 作坊里的真实问题 | 本服务的做法 |
| --- | --- |
| 上一层漆没干透就涂下一层 → 起皱返工 | 每道漆有 `coat_gate` 门槛（默认要求**完全硬**）；排程器把下一道上漆时间顶到前一道门槛之后；若实际已提前上漆，排程立即产出 `wrinkle_risk` 告警 |
| 大漆在不同温湿度下干固时间差好几倍，按日历排不准 | `CureModel` 用**参考等效干固工时累积**：`A = ∫ k(T,RH) dt`，`k` 由温度因子（Arrhenius 式指数）× 湿度因子决定；温湿度实测记录逐段积分，天气变化自动反映到进度 |
| 同一件器物各层厚薄不同，厚的干得慢，整器按最慢层走 | 每层独立厚度倍率 `(th/60μm)^1.15` 与独立气候经历；排程标出 `bottleneck_layer`；终打磨/推光等 `all_layers` 工序等齐所有层的全干时刻 |
| 描金/螺钿必须卡在"不粘手但还没完全硬"的窗口，过窗只能磨漆重补、耽误数天 | 每层算出 `tack_free_at`（窗口起点）与 `hard_at`（窗口终点）；工作台把窗口分「开放 / 临近关闭 / 已错过」三档；错过后一键生成**磨除→补髹→新窗口重做**的返工方案并测算新增工期 |
| 打磨退光做早了蹭花、做晚了错过描金窗口 | 打磨/推光工序带 `requires_stage`（退光默认 `hard`）门槛，排程取相关层最晚干固时刻；描金/螺钿只在窗口内排；两条约束同时成立，时序冲突会显式告警 |
| 客户追加更复杂的螺钿图案，要不要多等一轮干固，交给师傅定 | 变更单自动估算镶嵌工时、比对当前窗口容量，给出「按原窗口赶做」与「追加一轮补髹干固」两个**量化选项**；师傅在页面或 API 上裁定，服务据此增排漆层/工序并重新排程——系统只算账、不替师傅拍板 |

内置演示数据里有两个订单，正好覆盖两种状态：

- `ORD-2026-001` 云锦阁螺钿六扇屏风：前两道在稳定荫房按规矩干透，
  第三道 45μm 面漆正处在开放窗口（剩余约 8.5 小时）；
- `ORD-2026-002` 博物院螺钿笔筒：80μm 厚面漆经历干冷天气，全干耗时 8 天以上，
  螺钿窗口刚关闭约 4 小时，需要返工编排。

---

## 2. 干固模型（核心）

大漆（漆酚）靠漆酶氧化聚合成膜，适宜温区约 20–30℃、相对湿度 70–90%
（传统"荫房"）。模型以 **25℃ / 80%RH / 60μm** 为参考基准：

```
温度因子   ft(T) = exp(0.10 · (T − 25))            # 每 +10℃ 速度约 ×2.7
湿度因子   fh(RH) = clamp(((RH − 45) / (80 − 45))^1.0, 0, 1.35)
气候倍率   k(T,RH) = ft(T) · fh(RH)                 # 相对参考气候的干固速度
厚度倍率   m(th)   = (th / 60)^1.15                 # 厚层更慢
阶段所需等效工时  M(stage, th) = D_stage_ref · m(th) · 校准系数
累积等效工时      A(t) = ∫ k(T,RH) dt
阶段时刻         A 首次达到 M 的时刻
```

参考基准工时（可在 `CureModel` 参数 / `/api/cure-model` 调整）：

- 到**不粘手（表干）** `tack_ref_hours = 4h`
- 到**完全硬（实干）** `hard_ref_hours = 30h`

在演示的气候表里，同一道 60μm 漆：

| 气候 | k | 全干约需 | 相对理想 |
| --- | --- | --- | --- |
| 25℃ / 80%（理想荫房） | 1.00 | 30 小时 | 1× |
| 27℃ / 84%（回暖湿润） | 1.36 | 22 小时 | 0.7× |
| 20℃ / 70%（春秋常见） | 0.43 | 约 2 天 21 小时 | 2.3× 慢 |
| 16℃ / 58%（阴冷潮湿） | 0.15 | 约 8 天 6 小时 | 6.6× 慢 |
| 14℃ / 52%（干冷） | 0.07 | 约 18 天 18 小时 | 15× 慢 |
| 12℃ / 40%（过干） | 0 | 干固近乎停滞 | ∞ |

**实测校准**：师傅记录"指触不粘 / 完全硬"检查后，`CureCalibrator`
会用当时实际累积的等效工时反算该层的 `cure_scale`，后续预测自动贴合本作坊
（实测边界在排程中优先于模型，来源标记为 `master_check`）。

### 排程规则

1. 漆层按 `position` 顺序串接；计划层的最早上漆时间 =
   `max(当前时刻, 前一层 coat_gate 时刻, 该层 after_op_ids 中工序的完成时刻)`。
2. 每层用 `CureEngine` 对"上漆时气候 + 温湿度记录"分段积分；
   最后一条实测之后按最近条件（或传入的气候预报）延续投影。
3. 描金 `gold` / 螺钿 `pearl` 工序的窗口 = 目标层
   `[tack_free_at, hard_at]`；工序时长超出窗口剩余会标 `window_too_short`，
   最早开始已过窗口终点标 `window_missed`。
4. 打磨 `grind` / 推光 `polish` 用 `requires_stage`（默认 `hard`）
   与 `all_layers`（取所有层最晚门槛）约束。
5. 多轮迭代让"层等待工序完成、工序依赖层边界"的环式约束收敛。
6. 排程输出告警：`wrinkle_risk`（起皱风险）、`window_missed`、
   `window_too_short`、`cure_stalled`（气候停滞）、`deadline_risk`（交期风险）。

---

## 3. 快速开始

```bash
# 环境自检
ruby bin/lacquer check

# 跑完整场景演示（不依赖服务，直接打印测算报告并做不变量自检）
ruby bin/lacquer demo

# 运行测试（42 个用例 / 178 断言）
./bin/test            # 或 rake test

# 启动 HTTP 服务 + 工作台（默认 127.0.0.1:8080，首次自动播种演示台账）
ruby bin/lacquer serve
# 端口被占用时可指定：
ruby bin/lacquer serve 18080
PORT=18080 ruby bin/lacquer serve
# 自定义台账路径：
LACQUER_DATA=/path/to/workshop.json ruby bin/lacquer serve
# 只启动空台账（不播种）：
ruby bin/lacquer serve --no-seed

# 单独把演示数据写入指定 JSON 台账
ruby bin/lacquer seed data/workshop.json
```

打开 <http://127.0.0.1:8080/> 即是当班工作台：

- 顶部显示荫房最近温湿度与当前时间，60 秒自动刷新；
- 「当班工作台」聚合：开放/临近关闭的描金螺钿窗口、错过窗口（可一键生成返工方案）、
  可开工工序、待师傅裁定的变更单（两个量化方案 + 裁定按钮 + 师傅署名）、
  进行中返工与质量缺陷；
- 订单卡片可展开：每层漆的厚度/上漆气候/表干/全干时刻/实测或模型来源/
  全干进度条/当前阶段，工序排程与窗口理由，以及温湿度上报、追加螺钿变更、
  缺陷登记表单和裁定/返工历史；
- 所有操作都走 JSON API，操作后自动重新排程刷新。

> 运行期台账默认写在 `data/workshop.json`（已在 `.gitignore` 忽略 `data/`），
> 采用"临时文件 + rename"原子写入，写坏的台账不会被静默覆盖。

---

## 4. HTTP API

所有接口收发 JSON（时间为 ISO8601）。除特别说明，写操作成功后立即落盘。

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| GET | `/api/health` | 健康检查与版本 |
| GET | `/api/cure-model` | 干固模型参数、阶段/工序字典、图案工时估算常量 |
| GET | `/api/readings` | 最近 30 条温湿度记录与最新一条 |
| GET | `/api/workbench?at=<ISO>` | 当班工作台聚合（窗口/待办/裁定/返工/缺陷） |
| GET | `/api/orders` | 全部订单（含嵌套层、工序、裁定、返工） |
| POST | `/api/orders` | 建订单（可带器物/漆层/工序，见下） |
| GET | `/api/orders/:id?at=<ISO>` | 订单详情 + 排程 `plans` |
| POST | `/api/orders/:id/readings` | 上报温湿度 `{temp_c, rh, zone?}` |
| POST | `/api/orders/:id/changes` | 客户追加螺钿变更 → 生成师傅裁定单 |
| POST | `/api/orders/:id/remediations` | 对错过窗口的装饰工序生成返工方案 |
| POST | `/api/orders/:id/defects` | 登记质量缺陷 `{kind, description, cause?}` |
| POST | `/api/layers/:id/apply` | 记录某层实际髹涂 `{at?, temp_c?, rh?}` |
| POST | `/api/layers/:id/checks` | 师傅指触检查 `{stage: tacky/tack_free/hard, checker?}`，里程碑自动校准 |
| POST | `/api/operations/:id/start` | 工序开工（记实际开始时间） |
| POST | `/api/operations/:id/complete` | 工序完工（记实际结束时间） |
| POST | `/api/decisions/:id` | 师傅裁定 `{choice: add_cycle/proceed, decider, note?}` |

` :id` 既可以是内部编号（`ORD-0001`）也可以是订单号（`ORD-2026-001`）。

### 完整流程示例（curl）

```bash
BASE=http://127.0.0.1:8080

# 1) 看此刻工作台
curl -s $BASE/api/workbench | ruby -rjson -e 'j=JSON.parse(STDIN.read); p j["summary"]'

# 2) 上报一次荫房温湿度
curl -s -X POST $BASE/api/orders/ORD-2026-001/readings \
  -H 'Content-Type: application/json' \
  -d '{"temp_c":26.5,"rh":82}'

# 3) 客户追加复杂螺钿（18 片、120cm²、复杂）→ 得到两个量化方案
curl -s -X POST $BASE/api/orders/ORD-2026-001/changes \
  -H 'Content-Type: application/json' \
  -d '{"pattern_desc":"追加九龙戏珠+回纹","pieces":18,"area_cm2":120,"detail":"complex"}'

# 4) 师傅裁定：多等一轮干固期（choice 也可以是 proceed）
curl -s -X POST $BASE/api/decisions/DEC-0001 \
  -H 'Content-Type: application/json' \
  -d '{"choice":"add_cycle","decider":"王师傅","note":"图案太密，稳一点"}'

# 5) 窗口错过的订单：对原螺钿工序生成返工方案
curl -s -X POST $BASE/api/orders/ORD-2026-002/remediations \
  -H 'Content-Type: application/json' \
  -d '{"operation_id":"OP-0004"}'

# 6) 师傅确认"不粘手"，模型自动校准该层
curl -s -X POST $BASE/api/layers/LYR-0003/checks \
  -H 'Content-Type: application/json' \
  -d '{"stage":"tack_free","checker":"李师傅"}'
```

建订单的报文支持用 `window_layer_index` / `stage_layer_index`（漆层数组下标）
和 `after_index`（工序数组下标）解析引用，避免客户端先拿 ID：

```json
{
  "customer": "某茶庄", "title": "螺钿茶盘", "due_at": "2026-12-30T18:00:00+08:00",
  "artifacts": [{
    "name": "茶盘",
    "layers": [
      {"name": "底漆", "thickness_um": 70, "temp_c": 25, "rh": 80,
       "applied_at": "2026-12-01T09:00:00+08:00"},
      {"name": "面漆", "thickness_um": 50, "temp_c": 25, "rh": 80}
    ],
    "operations": [
      {"kind": "pearl", "title": "螺钿茶纹", "window_layer_index": 1, "duration_hours": 5},
      {"kind": "grind", "title": "打磨退光", "all_layers": true, "requires_stage": "hard",
       "duration_hours": 8, "after_index": [0]}
    ]
  }]
}
```

错误码：`400` 参数/校验错误、`404` 不存在、`409` 重复裁定等冲突、`500` 内部错误，
响应体均为 `{"error": "...", "message": "..."}`。

---

## 5. 目录结构

```
bin/lacquer              命令行入口（serve / demo / seed / check）
bin/test                 测试入口
lib/lacquer.rb           总加载入口
lib/lacquer/
  time_util.rb           时间/工时与中文工期格式化
  cure_model.rb          气候剖面、CureModel 干固参数、CureEngine 积分器、
                         Boundaries 窗口、CureCalibrator 实测校准
  models.rb              Order / Artifact / Layer / Operation / Reading /
                         CureCheck / ChangeRequest / Decision / Remediation / Defect
  store.rb               JSON 文件仓储（编号生成、原子写、重载恢复序号）
  planner.rb             Planner 排程器、LayerPlan/OpPlan/Plan（门槛/窗口/依赖/告警/瓶颈）
  workbench.rb           Workbench 当班工作台聚合
  decisions.rb           PatternEstimate 工时估算、DecisionService 变更与师傅裁定
  remediation.rb         RemediationService 错过窗口返工编排
  demo.rb                演示场景与脚本化自检（同时用于服务首启播种）
  api.rb                 Api::Router 与 JSON 路由（与传输无关，可直接测试）
  server.rb              WEBrick 适配器 + 静态工作台
public/index.html        当班工作台页面（原生 HTML/CSS/JS，无外部依赖）
test/                    minitest 用例（模型/排程/工作台/裁定/返工/API/持久化，42 例）
Rakefile / Gemfile       rake test|demo|serve；Gemfile 不锁定第三方 gem
```

---

## 6. 测试

```bash
./bin/test          # 或 ruby -Ilib -Itest test/run_all.rb / rake test
```

覆盖要点：气候倍率与厚度非线性、变温湿度分段积分、低湿停滞、
预报尾部不覆盖历史气候、师傅记录校准；层间全干门槛串联、负索引回归、
瓶颈层、窗口三态与临近关闭、错过窗口、起皱风险、全层打磨等最慢层、
工序依赖、交期风险；工作台分类与返工联动；变更两方案数字与两种裁定的结构效果、
非法/重复裁定；返工三步编排；API 全流程（含 JSON 契约）；JSON 台账往返与损坏保护。

---

## 7. 工艺参数怎么按自己作坊调

模型常量集中在 `Lacquer::CureModel::DEFAULTS`（也可在构造时覆盖或经
`/api/cure-model` 查看）。建议的落地方式：

1. 先按作坊常用漆种与荫房条件跑 1–2 件器物，用 `POST /api/layers/:id/checks`
   记录真实"不粘手/完全硬"时刻，`cure_scale` 会逐层校准；
2. 温湿度用传感器定时 `POST /api/orders/:id/readings`（或后续接采集脚本）；
3. 各层 `coat_gate` 可按工艺改为 `tack_free`（如某些湿叠做法），
   但默认 `hard` 是防起皱的保守规矩；
4. 螺钿工时估算常量在 `PatternEstimate`（每片/每 cm²/复杂度加成），
   用师傅实际工时回归调整；
5. 多荫房/多房间：记录与漆层都带 `zone` 字段，`ClimateProfile.from_readings(zone:)`
   已按区域取最近气候；后续可把 `Store` 换成 SQLite/ActiveRecord 实现
   （领域对象与 `Store` 接口是解耦的，API/排程不依赖 JSON 文件）。

本服务只把工艺经验固化为可计算的约束与建议；**窗口判断与变更是否加轮，
最终由在场师傅按指触和漆面状态裁定**——这也是设计上保留 `master_check`
实测优先、裁定单必须显式署名的原因。
