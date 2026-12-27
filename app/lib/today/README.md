# `app/lib/today/` —— P1 采集器（Dart 侧）

把「手机自己的使用情况」变成 `today.sqlite` 里的信号，给早报用。
本文件说清四件事：**数据流**、**表清单**、**降级路径**、**验证边界**。

对应设计：
- `design/06-today-channel-protocol.md` —— `dsh/today` 通道方法（Kotlin 侧由 impl-core 实现）
- `design/03-arch.md` §3 Channel / §4 Signal / §4.2 落库 / §4.3 纪律 / §6.3 闲时闸门 / §8 配额与退避
- `mod/schema/signals.sql` —— v1 表结构的权威来源
- `mod/dart/lib/today/` —— 参考实现（已验证过 `dart analyze` 全绿）

---

## 1. 数据流

```
Kotlin (impl-core)                    Dart（本目录）
──────────────────────────────────────────────────────────────────────────
MethodChannel('dsh/today')  ──┐
EventChannel('dsh/today/events') ─┐
  perm.status     ──┐        │  │
  perm.open         │        │  │
  usage.range       │        │  │
  health.range      │        │  │    sources/*.dart（按命名空间拆的窄接口）
  notices.since     │        │  │      ↓ TodayReply<T>（ok / empty / degraded，永不抛）
  notification.*    ├────────┼──┼─→ today_channel.dart   （唯一 MethodChannel/EventChannel 出口）
  location.last     │        │  │      ↓ 组合
  device.*（13）    │        │  │    sources/today_source.dart（组合根：source.device.…）
  alarm.*           │        │  │      ↓
  device.info_update ────────┘  │    collectors/*.dart    （usage / health / notice，纯 Dart）
                                │      ↓ TodayCollectOutcome（ok / empty / degraded + List<TodaySignal>）
                                │    today_controller.dart（编排：闸门 → 采集 → 单事务落库 → run/health）
                                │      ↓
                                └─→  signal_store.dart    （单写入口：today_signal / today_run / today_channel_health）
                                       ↓
                                     today_db.dart        （today.sqlite 的打开与迁移 v1→v2→v3）
                                       ↓
                                     查询：today_controller.recentSignals() / signals 页
```

**位置、设备、闹钟、勿扰都不是采集**：`location.last` 按需单次读一次，`device.*` 是"要用时才问"，
它们不落库、没有常驻订阅（唯一的推送流是 `deviceUpdates`，订阅方必须在 `dispose` 里 cancel，
见 §10.1）。

**位置（`location.last`）不走这条流**：它是按需单次读一次坐标，不落库、没有采集器
（见 §5.2）。

## 2. 表清单（`today.sqlite`，v4 之后 **11 张** `today_*` 表）

v1 来自 `mod/schema/signals.sql`（11 张，逐字复制进 `today_db.dart` 的 `todaySchemaV1Sql`）：

| 表 | 用途 | 谁写 |
| --- | --- | --- |
| `today_signal` | 采集结果（唯一的信号表） | `signal_store.write` |
| `today_channel_health` | 每条通道的 ok/failed/冷却 | `signal_store.recordHealth`（**读取方：`collectNow` 的冷却检查**） |
| `today_run` | 一次采集 / 一次早报的审计行 | `signal_store.startRun/finishRun`、`recordBriefRequested` |
| `today_quota_day` | 日/时配额账本 | **预留**（等 Scenario/仲裁落地，当前无实现者） |
| `today_cooldown` | 冷却键 | **预留**（同上） |
| `today_backoff` | 失败阶梯 | **预留**（同上） |
| `today_template_grant` | shell 模板预授权 | **预留**（同上） |

v2（**只在 Dart 侧，`signals.sql` 文件未改**）新增 1 张表 + 3 个索引：

| 变更 | 为什么 |
| --- | --- |
| `today_signal.window_start_ms` / `window_end_ms` | 幂等需要"窗口"这一维；v1 只有 `dedupe_key` 的普通索引 |
| `CREATE UNIQUE INDEX today_signal_window (kind, subject_id, window_start_ms, window_end_ms) WHERE window_start_ms > 0` | 聚合类信号同一窗口只能有一行（**部分索引**：事件类信号 window=0，否则同毫秒两条通知会互相覆盖） |
| `CREATE INDEX today_signal_by_kind_ts (kind, ts DESC)` | 早报按 kind 取最近 N 条 |
| `today_meta (key, value BLOB)` | 存去重用的 HMAC 密钥（首建库时随机生成 32 字节） |

v3 新增记忆三层（`today_memory_doc` / `today_memory_index` / `today_memory_pending`，见 §9）。

v4 **删掉** v1 里那四张只有 DDL、零代码的记忆表（`today_fact` / `today_fact_event` /
`today_confirm_queue` / `today_doc`）：P3 按 `design/08` 另建了 `today_memory_*` 并验证通过，
两套并存只会让下一个人以为有两套记忆系统（03 §5.1 描述的就是被删的那套）。
删除写成 **`DROP TABLE IF EXISTS` 的 v4 迁移**，不改 v1/v2/v3 的历史 DDL——
真机上已有跑过老版本的库，它们靠迁移路径前进；测试断言了"v3 库升到 v4 后
`today_signal` 的行一行不少"。

**不碰 `memory.sqlite`**：那是 `CompanionMemoryOwner` 的库，第二个写入者会破坏单一所有权。
`today_controller._assertNotMemoryDb` 会在路径写成 `memory.sqlite` 时直接失败。

## 3. 幂等（重复采集不堆行）与 TTL（过期不参与聚合）

### 3.1 幂等

三层一起生效：

1. **唯一索引**（v2）：`(kind, subject_id, window_start_ms, window_end_ms)`，只约束 `window_start_ms > 0` 的聚合行。
2. **`INSERT OR REPLACE`** + **确定性 id**：`id = '<window_end 或 ts>-<HMAC 前 12 位>'`。
   同一窗口 → 同一个 id → 覆盖；不同窗口 → 不同 id → 各自保留（不同窗口本来就是不同数据）。
3. **去重桶**（`dedupeBucket`，不落库）：聚合类用日期（`day:2026-12-02`），
   事件类用内容摘要（`sample:<pkg>|<title>|<atMs>`）。

`dedupe_key` 是 **HMAC-SHA256**（arch §4.1 的口径，与 `CompanionNoticeRate.fingerprint` 同一套做法）；
密钥只存在 `today_meta` 里，跨重开稳定，不落明文标识。测试里断言了"重开库后 dedupe_key 不变"
且"key 里不含日期明文"。

### 3.2 TTL：`query()` 默认只返回未过期的

`query({bool freshOnly = true, int? nowMs})` 会加 `ts + ttl_ms >= now` 过滤（arch §4.3
「过期信号不参与聚合」）。**这不是可选项**：不加的话，1 小时 TTL 的通知、7 天 TTL 的使用统计
都会被早报当成"现在的数据"，属数据错误而非缺功能。

- 早报（`_briefData`）走默认过滤。
- signals 页要看历史时显式 `freshOnly: false`。
- 物理删除仍由 `purge()` 按保留期负责（敏感 7 天 / 普通 30 天）。

## 4. 降级路径（`null` ≠ 空集）

| 通道返回 | 采集器产出 | 落库 | `today_run.state` |
| --- | --- | --- | --- |
| `null`（无权限 / 拿不到） | `TodayCollectOutcome.degraded(TODAY_ERR_…)` | **不写 0 行** | `degraded`，`error` = 第一个降级码 |
| `[]` / 指标全空（确实没有） | `.empty()` | 不写信号 | `ok`（一笔正常完成） |
| 有数据 | `.ok([...])` | 单事务写 | `ok` |
| 写库失败 | — | 回滚 | `failed` |
| **通道还在冷却窗口** | 不调采集器，直接 `TODAY_ERR_CHANNEL_COOLING` | 不写 | `degraded` |
| 闲时闸门说"不"（`collectNow(force:false)`） | — | 不采 | 不写 run 行（`skipped`） |

**通道冷却的读取方**：`collectNow` 在进采集循环前取一次 `healthSnapshot()`，对每条通道先查
`coolingAt(now)`，冷却中**跳过并不调用采集器**（arch §8.4 的退避阶梯要真执行，不能只记账）。
冷却时长是失败后 2 分钟；成功一次即清零。

错误码是 `TODAY_ERR_*` 稳定值（`sources/today_values.dart` 的 `TodayErr`，与
`mod/kotlin/TodayContract.kt` 一一对应；`TODAY_ERR_CHANNEL_COOLING` 只在 Dart 侧产生）。
**每条通道独立降级**：usage 没权限不影响 health / notice，反之亦然。

`location.last` 的 `null` 单独用 `TODAY_ERR_LOCATION_UNAVAILABLE`，**不复用**
`TODAY_ERR_USAGE_PERMISSION` —— 否则日志里"没开使用统计"和"定位关着"分不开。

## 5. 两个刻意的"不做"

### 5.1 不做定时器
`today_controller.collectNow({force})` 是纯命令式入口，**没有 Timer / Ticker / 常驻订阅**。
谁触发由上层决定（P2 用 `CompanionReminderPlugin` 或 Host cron，见
`design/07-p2-schedule-integration.md`）。理由：常驻唤醒与"采集本身不耗电"的验收项
（协议 §验证门槛 3）直接冲突；P2 是双触发（客户端 reminder + Host cron），控制器自己再有
定时器就会变成三重触发。

交付时对 `lib/today/**` 做过 grep，**`Timer | periodic | Ticker | Future.delayed | Isolate` 0 命中**。
重复触发本身是安全的：同一窗口的数据只会覆盖（见 §3 幂等）。

### 5.2 不建 location collector
`location.last` 是"要用时读一次"，不是"每隔 N 分钟攒一批"。
建采集器会引出常驻订阅，与 impl-core 特意做的「按需单次、finally 必 removeUpdates」冲突。
所以：Dart 侧只有 `today_controller.currentLocation()` 一次透传，**不落库、不缓存**，
并且**绝不把"拿不到"变成 `(0,0)`**（几内亚湾是真实坐标）。

## 6. 验证边界（重要，别当成"已通过真机验证"）

本机**没有 Flutter SDK**（只有 Dart 3.14.2），而 `app/lib/today/` 里
`today_channel.dart` / `today_controller.dart` 依赖 `package:flutter` / `flutter_riverpod` /
`path_provider`。所以在 `app/` 内部跑 `dart analyze` 连包都解析不了。

做法：`mod/app_today_check/` 是一个**验证脚手架**（不参与 App 构建）：

```powershell
<python> mod/app_today_check/sync.py          # app/lib/today → 脚手架 lib/today（单向）
cd mod/app_today_check; dart analyze          # 类型检查（含 stub 出来的 3 个 Flutter 侧依赖）
cd mod/app_today_check; dart test --concurrency 1   # 59 个行为测试
```

- 已覆盖：`dart analyze` 全绿；59 个测试覆盖表结构/迁移、幂等（同窗口覆盖、不同窗口并存、
  事件摘要去重）、`null` vs 空集、降级落点、purge 保留期、通道健康冷却、通道回包解析
  （裸返回 / `{ok,data}` 信封 / `PlatformException` / 插件缺失）、`location.last` 的 7 种情形、
  闲时闸门优先级、控制器端到端、早报（七板块/四级证据/prompt 长度上限/catch-up 五分支/
  先写后发/跨天）。
- **未覆盖**：真实 Flutter 引擎下的编译与运行（stubs 只声明了用到的符号）、真机权限流程、
  MethodChannel 的真实往返、Android 上 `package:sqlite3` 的 native 库加载形式。
- `dart test` 需要 `package:sqlite3` 的 native 库（首次会尝试下载 `sqlite3.x64.windows.dll`；
  网络不通时会失败，重试或用缓存即可）。**`--concurrency 1` 建议加上**：两个测试文件并发时
  会在 `hooks_runner` 上互相等，实测会卡住（不是代码问题）。
- 桩的 `FutureProvider` **必须缓存**（真 riverpod 也缓存）。早期桩每次 `ref.read` 都新建
  一个 `TodaySignalStore`，同一文件出现多个 sqlite 连接，测试会假卡死——这是桩的坑，不是
  App 代码的坑，已修。

## 8. P2 早报（catch-up 入口 + 七板块 + prompt）

`design/07-p2-schedule-integration.md` §二 改了一件事：`UsageStatsManager.queryEvents` 是**事后查询**，
所以不需要"闲时实时采集"。于是：

* 采集**随时可做**（`collectNow`）；
* `idle_gate` 降级成"**能不能现在打扰用户**"（决定通知立刻弹还是等下次前台），
  不再是"能不能采集"的开关；
* P2 只加"入口"，不加调度器（调度用 dsh-go 已有的 Host cron / App 前台）。

### 8.1 闸门在哪一步生效（07 §二之后：**采集 ≠ 打扰**）

```
ensureTodayBrief(now)
  │
  ├─ state.busy?  ──────────────────────→ skippedBusy          （不采、不发）
  ├─ 今天已有 mark? ────────────────────→ alreadyRequested     （不采、不发）
  │
  ├─ ① 闸门 _verdictAt(now)             ← todayIdleInputProvider(nowMs)
  │     默认实现：device.battery + device.screen_on → approximateIdleInput
  │     notifyAllowed = verdict.idle && verdict.budget.allowNotify   ← allowNotify 的唯一读取方
  │
  ├─ ② 采集 collectNow(force: true)     ← **一律执行**：queryEvents 是历史查询，不费电
  │     夜间 / 低电 / 正在用 都照采，并落库（供白天补发）
  │
  ├─ ③ 组装后七板块全 missing? ─────────→ skippedNoData         （不发空 prompt、不写 mark）
  │
  └─ ④ notifyAllowed?
        true  → 写 mark(today.brief/requested) → 发 prompt → requested
        false → **deferredQuiet**：不写 mark、不发 prompt
```

**为什么夜间不写 mark**：mark 的语义是"今天已经发过"。夜间写了它，白天补发就会被
`alreadyRequested` 挡掉 —— 于是"夜间静默"变成"今天没早报"。

**判定用的"现在"永远是调用方给的 `now`**（`IdleInputFactory(nowMs)`），不读墙上时钟：
否则 cron 定的 03:00 在白天跑测试/补算时会判成"白天"，夜间静默就又空了。

### 8.2 `ensureTodayBrief` 的六个返回分支

| 分支 | 触发条件 | 副作用 |
| --- | --- | --- |
| `requested` | 今天无 mark；采集落库成功；七板块非全缺；**闸门放行**；prompt 发送成功 | 写 `today_run(today.brief/requested)` 后发 prompt，`notifyAllowed=true` |
| `alreadyRequested` | `today_run` 里本地日 `[00:00, 24:00)` 已有 `today.brief/requested` | 什么都不做（**不重发**） |
| `skippedNoData` | 采集完成但七个板块里除 opener 外全 `missing` | 不发空 prompt、不写 mark（有数据了还能补发） |
| `skippedBusy` | 上一次 `collectNow` 还在跑（`state.busy`） | 不写 mark、不发 prompt |
| `deferredQuiet` | **闸门说现在不该打扰**（夜间静默 / 低电 / 屏幕亮着 / 刚动过） | **采集已做且已落库**；不写 mark、不发 prompt；`notifyAllowed=false`，`detail`=闸门 reason |
| `failed` | 库打不开 / 采集落库失败 / prompt 抛错 | prompt 抛错时 **mark 已写**（宁可不重复也不重发） |

**先写后发**是核心顺序：`recordBriefRequested()` 在 `sender.prompt()` **之前**执行。
如果反过来，App 在两步之间被杀，下次启动会再发一份，用户收到两份早报；
所以 `failed(promptFailed)` 的语义是"这一份可能没发出去，但今天不再补"——
用 `runId` 能追到那条 mark，出错可在 signals 页看到。

**回归保护**：`brief_test.dart` 的「⑥ 夜间 cron 触发不产生任何 prompt」把 `now` 设成 03:00，
断言 `sender.sent` 为空、`status == deferredQuiet`、`notifyAllowed == false`、
`signalCount > 0`（采集照做）、以及白天再调仍是 `requested`（mark 没被夜间占掉）。
这条测试是审计漏洞（闸门在生产路径上完全不执行）的直接回归。

### 8.3 prompt（`brief/brief_prompt.dart`，纯函数）

* 上限 **1200 字**（`kBriefPromptMaxChars`），超了按"整体额度 ×0.7 递减"裁剪，
  终止性可证；规则头（"用 today 能力读、不要假设、**不许编**"）与末尾 provenance **永不裁剪**。
* 七个板块固定顺序，逐条写 `state:`，缺数据带 `（缺：…）`；
* `thread` 只吃四级证据（`awaiting_reply` / `todo_pending` / `turn_abnormal`(errored|cancelled) /
  `tool_error`），每条尽量带一句"下一步"。`running=false` **不是**证据。

### 8.4 `thread` 板块的数据来源

现在是 `todayThreadEvidenceProvider`（默认空 = 板块标 `missing`）。P3 把
`RemoteSessionProbe` 接进来时 override 它；模型里的 `ThreadItem` 与
`mod/.../remote_session_probe.dart` 的 `RemoteSessionProbe.kind*` wire 值一致，
`DanglingKind.category` 负责把 5 个取值归并成 4 类。

### 8.5 一个刻意的收窄

`ensureTodayBrief` 的发送参数是 `BriefPromptSender` 而不是 `DshClient`：
`DshClient` 需要活的连接（carrier/WebSocket），纯 Dart 测试造不出来。
真机侧用 `DshClientBriefSender(client)` 一行适配，`dsh_client` 零改动。
这样"先写后发""不重发"这些**真正会伤到用户**的顺序，才是可测的。

## 9. P3 记忆三层（`memory/`）

`design/08-p3-memory-layers.md`。**建在 `today.sqlite`（v3 迁移），绝不碰 `memory.sqlite`**
（那是 v14、两个 Kotlin ledger 独占 writer、schema owner 在第三处）。

| 层 | 表 | 谁写 |
| --- | --- | --- |
| 文档层（用户确认过的事实） | `today_memory_doc` | `MemoryStore.upsertDoc`（唯一入口） |
| 索引层（可重建的线索） | `today_memory_index` | `MemoryStore.replaceIndexFor` |
| 确认队列（AI 推断等点头） | `today_memory_pending` | `MemoryStore.insertPending` / `MemoryPromoter.propose` |

### 9.1 「推断不许直接进文档层」是怎么在类型层堵死的

这条纪律（08 §六 / §七.3）不靠注释、不靠 if，靠**三个地方同时成立**：

1. **枚举只有两个值**：`MemorySource { userStated, confirmedInference }` ——
   `inferred_direct` 这个字符串在 Dart 侧**不存在**，没法拼、没法当默认值。
2. **写入口收的是"门票"而不是 source 字符串**：`MemoryStore.upsertDoc(DocAdmission admission, …)`
   的签名里**没有 source 参数**。`DocAdmission` 是 `sealed` 的两个变体：
   - `UserStatedAdmission` —— 用户明说；
   - `ConfirmedAdmission(ConfirmedInference)` —— 只能由 `ConfirmedInference` 构造。
   而 `ConfirmedInference` 没有公开构造器，唯一工厂
   `ConfirmedInference.fromAcceptedPending(pending, …)` 会检查
   `pending.resolution == accepted` **且** `evidence` 非空，否则抛 `ArgumentError`。
   所以"把 AI 推断写进文档层"在调用点**没有可写的类型**。
3. **数据库自己也拒绝**：`source TEXT NOT NULL CHECK (source IN ('user_stated','confirmed_inference'))`。
   即便将来有人绕过 store 直接写 SQL，`INSERT ... 'inferred_direct'` 也会被 SQLite 拒掉
   （测试里断言了 `throwsA(isA<SqliteException>())`）。

`MemoryPromoter` 里**没有任何一条直写 doc 的推断路径**：`propose()` 只碰 pending；
`promote()` 只收 `ConfirmedInference`。测试里那条断言
（`countDocsBySource('inferred_direct') == 0`）是三道闸的第四道兜底。

### 9.2 确认队列的节流（08 §五）

* **一天最多问 1 条**：全局节流，不是"每条各自 24h"。24h 内问过任何一条，
  `nextQuestion` 就返回 null（`MemoryStore.anyAskedSince`，边界用严格大于）。
* **先问没问过的**；都问过了才重问最早那条（且要过它自己的 24h）。
* **`evidence` 为空的永不问**：入队时就拒（`TODAY_ERR_MEMORY_EVIDENCE_MISSING`），
  查询时再挡一次（防历史脏数据），`ConfirmedInference` 工厂第三道挡。
* **未决超 30 天丢弃**：`MemoryPromoter.sweep()`（沉默即拒绝），顺带清掉已处理条目。
* 只在早报 `thread` 板块里问（`MemoryQuestion.text` 是给那边的一句话），**不写 UI**。

### 9.3 读 08 文档时发现的三处问题（已在代码里处理，建议回写文档）

1. **`source` 一列两个身份**：§三 的 DDL 说 `source` 是 `user_stated | confirmed_inference`，
   但 §四 又举 `today_memory_doc.source = "session-40508e61"` 说明"可追到具体会话"。
   两者冲突：一旦把 session id 写进 `source`，§七.3 那条
   `WHERE source = 'inferred_direct'` 的纪律断言就被污染。
   **处理**：`source` 只放枚举，另补一列 `source_ref`（`session-xxxx` / `pending-xxxx`）。
2. **`ON DELETE CASCADE` 与"软删除"打架**：DDL 让索引层随 `doc_id` 级联删除，
   但 §三 又说文档层是**软删**（`deleted=1` 留审计）。软删是 UPDATE，**不触发 CASCADE**。
   **处理**：软删时显式清该文档的索引行（删掉的记忆不该还能被检索），
   物理删（`deleteDoc(hard: true)`）才靠 CASCADE 兜底；两条都在测试里断言了。
3. **id 的注释与实际唯一键冲突**：DDL 注释写 `id` = HMAC(name+value)，
   但唯一索引是 `(kind, name)`。id 含 value 的话，同一个"通勤方式"改了值就会变成两行，
   直接撞唯一索引。
   **处理**：`id = HMAC(kind|name)`（`MemoryStore.docIdOf`），改值是**就地更新**。

## 10. 平台面：`sources/`（按命名空间拆窄接口）

`TodaySource` 不再是"19 个方法的大接口"，而是**组合根**：

```
sources/
  today_values.dart      共享词汇：TodayReply / TodayErr / 跨源 DTO（perm.status、usage 行、health、notices）
  permissions_source.dart  TodayPermissionsSource  perm.status / perm.open
  usage_source.dart        UsageSource             usage.range
  health_source.dart       HealthSource            health.range
  notice_source.dart       NoticeSource            notices.since + notification.delete + notification.dnd
  location_source.dart     LocationSource          location.last（按需单次，不订阅）
  device_source.dart       DeviceSource            device.* 12 个拉取 + deviceUpdates 事件流
  device_model.dart        device.* 的 13 个返回形状
  alarm_source.dart        AlarmSource             alarm.create / alarm.nextalarm
  today_source.dart        TodaySource             组合：{permissions, usage, health, notice, location, device, alarm}
```

用法（**子接口的方法不平铺到 `TodaySource` 上**，那就白拆了）：

```dart
final source = MethodChannelTodaySource().toTodaySource();   // 真机
await source.device.deviceBattery();                          // 设备面
await source.notice.notificationDnd(mode: TodayDndMode.none); // 通知面
await source.alarm.alarmCreate(hour: 7, minute: 30);          // 闹钟面
```

**为什么拆**：19 个方法堆在一个接口里，任何新能力都要改 `TodaySource` + 它的 Fake + 所有测试桩。
拆开之后，加 `media.*` 只需新增一个 `MediaSource` 并在组合根加一个字段，
已有字段与签名一个字都不用动；调用方也只依赖自己需要的那一面
（设备面板的测试给 `FakeDeviceSource` 一个 13 行实现就够，不用拖上 usage/health/notice）。

**Fake 也跟着拆**：`FakePermissionSource` / `FakeUsageSource` / `FakeHealthSource` /
`FakeNoticeSource` / `FakeLocationSource` / `FakeDeviceSource` / `FakeAlarmSource`。
`FakeTodaySource` 只负责组合（保留 P1/P2 时代的构造参数，老测试不用改）。

### 10.1 `deviceUpdates`：**订阅必须取消**

Kotlin 侧 `onListen` 才 `registerReceiver` + `registerDefaultNetworkCallback`，`onCancel`
立刻注销。所以 Dart 侧不收尾 = 那个 receiver 永远活着（会真实耗电）：

```dart
StreamSubscription<TodayDeviceUpdate>? _updates;          // State 字段
void initState() => _updates = source.device.deviceUpdates.listen(_apply);
void dispose()   => _updates?.cancel();                    // ← 这就是 native 的 onCancel
```

保证方式：`receiveBroadcastStream()` 的引用计数语义 —— 第一个监听者触发一次 `onListen`，
**最后一个**取消才触发一次 `onCancel`（中间增减不通知原生侧）。测试用桩模拟这条语义，
断言：listen 一次 `listens==1`；两个订阅者取消第一个 `cancels==0`，取消第二个 `cancels==1`；
取消后再推帧收不到。

### 10.2 `perm.status` 的 9 个键与两处语义（收紧 + 放宽）

```
usage / notification / notificationGranted / notificationBound / health / healthSdk / dnd / contacts / location
```

* **`notification` 收紧了**：它现在是**可用**（授权 **且** 绑定），不再只是"有权限"。
  历史 bug：以前用 `getActiveNotifications()` 试探，而那个调用只证明"有权限"、不证明"服务活着"，
  于是"已授权但未绑定"报 `true`，上层以为能读、`notices.since` 却返空 → 被当成"今天没通知"。
  要细分看 `notificationGranted` / `notificationBound`。
  **影响面**：Dart 侧目前没有用 `permissions.notification` 决定任何行为（采集器不做前置 gate，
  失败由通道自己降级）；将来 UI 用它的地方会变得**更保守**，这是预期行为。
* **`notices.since` 反而放宽了**：它只要求**授权**（`notificationGranted`），不要求绑定——
  读的是 prefs 里的历史计数，服务没绑上不代表历史没了。
  **不要**用 `notification` 去 gate 它（回归测试：「`notification:false` + `notificationGranted:true`
  + `notificationBound:false` 时 `notices.since` 仍然要能调」）。
* **`healthSdk`**：`1` 没装 HC / `2` 装了但 provider 太旧 / `3` 可用 / `-1` 调用抛异常。
  **不是版本号**；`healthReadable`（`health && healthSdk == 3`）才是"能读"。
* `contacts` / `location`：前者 manifest 已声明、能力未实现；后者是 `location.last` 的权限。

### 10.3 `alarm.*` / `notification.*` 的四个形状

| 方法 | 返回 | Dart 侧处理 |
| --- | --- | --- |
| `alarm.create {hour,minute,label?,skipUi?}` | `{created, nextAtMs?, uiShown?}` | `created=false` → degraded(`TODAY_ERR_ALARM_FAILED`)；hour/minute 越界本地就拒（不发 IPC） |
| `alarm.nextalarm {}` | `{atMs,label,packageName?}` 或 `null` | `null` → **ok 但没有值**（"当前没有闹钟"是正常事实，不是降级）；`label` 恒 null（系统不提供） |
| `notification.delete {key,packageName}` | `{deleted}` / `{deleted:false, reason}` | 被拒 → degraded(`TODAY_ERR_NOTICE_DELETE_FAILED`)，`reason` 进 message |
| `notification.dnd {mode?}` | `{mode, hasAccess}` | `hasAccess:false` → **degraded(`TODAY_ERR_DND_PERMISSION`)**，不能当成功 |

`notification.dnd` 那一条是本批唯一容易做错的地方：Kotlin 未授权时**不抛异常**，返回当前值 +
`hasAccess:false`。若把它当成功，上层会以为"勿扰改好了"，而实际没生效。
引导路径只有一条：`perm.status.dnd == false` → UI 一行"需要开勿扰访问" → `perm.open {what:"dnd"}`。

`alarm.create` 自己不做重试：Kotlin 侧 `skipUi=true` 被 ROM 拒绝时**已经**用 `skipUi=false`
重试过一次，Dart 侧重试只会弹两次系统界面。

## 11. 已定义但暂无消费者

这些接口/字段是**为将来的接线留的**，不是坏的。列在这里，避免下一个人重复实现或以为坏了。

| 已定义 | 位置 | 等什么接上它 |
| --- | --- | --- |
| `DeviceSource.deviceUpdates`（EventChannel 流） | `sources/device_source.dart` | **UI 层**（P4）：电量角标、亮屏状态栏等需要有页面去 `listen`；订阅方必须在 `dispose` 里 cancel（§10.1） |
| `IdleVerdict.nightUntilMs` | `idle_gate.dart` | **重新排期**：夜间被 `deferredQuiet` 之后，调度器（Host cron / App 前台）读它决定"几点再来" |
| `IdleBudget.maxRows` / `maxReadBytes` / `maxWallMs` | `idle_gate.dart` | **采集器预算**：现在行数上限是硬编码（usage 50、notice 20）；等要按闸门预算动态缩放时接 |
| `TodayBriefData.coverageNote` / `accountLayerNote` | `brief/brief_model.dart` | 日历能力（`calendar.list`）与 Host 侧 token 用量；接上之前 `contrast` / `coverage` 板块诚实标 `missing` |
| `IdleThresholds.maxScreenOnMs` | `idle_gate.dart` | **策略配置**：现在恒为 0（屏幕一亮就判"在用"）；要给"屏幕亮着但没动"留余量时才调 |

## 12. P4 今日页（`ui/`）

照 Today 的真实结构做的**最小可用**入口：主页 = 七板块卡片，设置页 = 权限列表。

| 文件 | 类型 | 作用 |
| --- | --- | --- |
| `ui/today_brief_page.dart` | Flutter | 主页：日期 + 七张圆角卡片（图标 + 小标题 + 正文），主卡带问候/两列元数据/CTA |
| `ui/today_brief_state.dart` | 纯 Dart | 主页的 ViewModel：`previewBrief()` + `device.info` + 计数 → `TodayBriefView` |
| `ui/today_settings_page.dart` | Flutter | 设置页：权限行（名称 + 状态 + 一句说辞）+ 采集自检 |
| `ui/today_panel_model.dart` / `ui/today_panel_state.dart` | 纯 Dart | 设置页的 ViewModel：权限行、通道结果、`总数/过期` 计数 |

**入口**：设置页 → AI 分组第一行「Today」（`SettingsPageId.today`，link id `today`）。
主页右上角 ⚙ → 今日设置页。**没有新建 tab**。

### 12.1 三条渲染纪律

1. **缺数据不装**：`BriefSection.state == missing` 的板块**照样渲染成卡片**，正文位置写
   `缺：<missingWhy>`。七板块永远都在，不会因为没权限而整块消失。
2. **权限只引导、不弹框**：唯一动作是 `perm.open {what}`（`TodayPanelController.openSettings`）。
   没有权限时页面正常打开，每行显示"未授权"+"去开启"。
3. **文案全走 l10n**：`parts/today_zh.arb` / `today_en.arb`（82 parts、9141 keys 通过
   `tool/l10n_merge.py --check`）。页面里没有硬编码中文。

### 12.2 为什么给页面单独一层 ViewModel

`TodayController` 是**领域层**（采集、幂等、brief、记忆），会被 Host cron / 调度器调用；
页面状态（加载中、这次采到了什么、权限读失败的原因）只服务一个页面。混在一起会让
`collectNow` 越来越胖，也会让领域层依赖 UI 关切。所以：

- 领域状态：`TodayController`（不变）
- 主页视图：`TodayBriefController`（`todayBriefProvider`）
- 设置页视图：`TodayPanelController`（`todayPanelProvider`）

三个 ViewModel 都不 import Flutter，**可被纯 Dart 测试覆盖**；widget 只负责画。

### 12.3 已知未做（P4 范围内的诚实清单）

- 底部 5 tab（聊天/Today/任务/记忆/Ted）**没有做**：本轮只做 Today 一页，也不新建 tab。
- `[问问 Today]` 只弹一条 SnackBar（跳聊天需要会话上下文，标了 TODO）。
- 卡片图标是**占位**：`AppIcons` 里没有 sparkle / health，用了
  `summary / link / chart / todo / calendar / important / forward`。
- 权限页只列 `perm.status` 真的暴露了状态的 6 项（usage / notification / health /
  contacts / location / dnd）；日历与精确闹钟能 `perm.open` 但 `perm.status` 没有字段，
  显示成"暂未接入"；**location 没有 `perm.open` 目标**，所以那行只有状态、没有按钮。
- widget 文件不在脚手架 `dart analyze` 范围（`sync.py` 会打印跳过），只经过
  `dart format` 与人工核对；**没有在真机上跑过**。

## 13. 缺口 / 待对齐

1. **协议文档只写了 5 个方法**：`location.last` 是第 6 个（impl-core 已实现，Kotlin 侧就位），
   `design/06-today-channel-protocol.md` 尚未收录。建议由文档 owner 补一节（含
   `null` 不得映射成 `(0,0)` 这条纪律）。
2. **闲时闸门用近似值**（Lead 决策：不加第 7 个通道方法）。`IdleInput` 要的
   `screenOn / charging / batteryPct / lastInteractionMs` 由
   `idle_gate.approximateIdleInput()` 从 app 已有的状态拼出：
   `batteryLow → 哨兵 10 / 80`（`companionResidencyProvider`）、屏幕灭时刻 → `lastInteractionMs`
   （`companion_screen_observer`，拿不到退化成 `now-30min`）、充电状态未知按 `false`。
   映射表与偏差方向写在 `approximateIdleInput` 的注释里；`todayIdleInputProvider`
   **默认仍是 `null`（不做闸门）**，接线时一处 override 即可。
   *精确度只影响"该不该采"在边界上偏保守，不会采错数据*。
   **`10` 不是电量读数，是"系统已判低电"的哨兵值**：系统低电是权威信号，不该被我们的阈值
   二次判断掉，所以任何 `minBatteryPct > 10` 都应判低电（默认 15 会触发，改成 12 也触发）；
   测试对 15/12/11/50 四个阈值都断言了 `battery.low`。
3. **回包形状已按裸返回定案**：`today_channel._call` 里那段信封判断只是给
   `mod/kotlin` 旧实现兜底的**防御分支，不是协议的一部分**（注释里写明了，Host 侧全量升级后
   可整段删除）。
4. **真机首跑**要确认的三件事：`perm.status` 三项能翻转、`usage.range` 同区间重复调用结果一致、
   `dsh/today` 通道在 release 包里没有被 R8 改名（Kotlin 侧用字符串常量，不涉及反射就没有风险）。
