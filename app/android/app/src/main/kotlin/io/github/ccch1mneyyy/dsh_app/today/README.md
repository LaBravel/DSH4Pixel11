# `today/` — P1 采集器的 Kotlin 侧

协议：`design/06-today-channel-protocol.md`（`dsh/today`，6 个方法）+ Today 的 `device.*`（13 个）。
Dart 侧：`app/lib/today/`（已 `dart analyze` 干净、8/8 测试通过）。

本目录只做**采集**：不落库、不做判断、不弹窗。落库归 Dart 侧 `SignalStore`（单写入口）。

## 改动清单

新建（12 个文件，本目录）：

| 文件 | 职责 |
|---|---|
| `TodayPlugin.kt` | `dsh/today` 注册 + 方法分发 + 工作线程/主线程边界 + `info_update` 事件推送 |
| `UsageStatsReader.kt` | `usage.range`：`queryEvents` 配对聚合前台时长 |
| `HealthReader.kt` | `health.range`：Health Connect **直连**（`connect-client` 依赖） |
| `TodayPermissions.kt` | `perm.status`（11 键）/ `perm.open`（9 个目标页） |
| `LocationReader.kt` | `location.last`：按需单次读一次位置（不订阅） |
| `DeviceReader.kt` | `device.*` 的 12 个只读方法（第 13 个 `info_update` 在 TodayPlugin 里推） |
| `AlarmReader.kt` | `alarm.create` / `alarm.nextalarm` |
| `NotificationControl.kt` | `notification.delete` / `notification.dnd` |
| `ContactsReader.kt` | `contacts.*` 的 5 个方法（只读必要字段，不落盘） |
| `AppsReader.kt` | `apps.*` 的 4 个方法（与 `usage.range` 同源，都是 `UsageStatsManager`） |
| `MediaReader.kt` | `media.*` 的 6 个方法（1 只读 + **5 个有副作用的动作**） |
| `ArtifactWriter.kt` | `artifact.html`：**sanitize 后**落盘到 `filesDir/artifacts/` |

改动（2 处，各 2 行 / 4 条）：

| 文件 | 改动 |
|---|---|
| `DshFlutterEngine.kt` | +1 行 `import ...today.TodayPlugin`，+1 行 `engine.plugins.add(TodayPlugin())`（插在 `CompanionAlwaysOnPlugin()` 之后） |
| `app/build.gradle.kts` | **+1 行** `implementation("androidx.health.connect:connect-client:1.1.0")`（health 直连所需，见下节） |
| `AndroidManifest.xml` | +4 条 `androidx.health.READ_*`（一期）+1 条 `ACCESS_NOTIFICATION_POLICY`（二期）+2 条 `READ_CONTACTS` / `WRITE_CONTACTS`（三期）。（`PACKAGE_USAGE_STATS`、`SET_ALARM`、通知监听的 service 声明**原本就有**） |

改动（1 处，+7 行，**不改任何既有行**）：`companion/NoticeListener.kt` —— 新增
`companion object { @JvmField internal var connectedInstance }`，在 `onListenerConnected` 里赋值、
`onListenerDisconnected` / `onDestroy` 里"仅当仍指向自己时"清空。`CompanionNotices` 一行未改，
其它 `companion/` 文件未改。

**未改**：`runtime/`、`packages/`、`PhoneToolCatalog.kt`、`phone/` 任何文件、`usage/UsagePlugin.kt`、
`notify/` 任何文件、`CompanionNotices.kt`（`notices.since` 只**读**它的 prefs）。

## 每个方法的实现要点

### `perm.status` → 11 个键

```
{ usage, notification, notificationGranted, notificationBound,
  health, healthSdk, dnd, contacts, calendar, location, exactAlarm }
```

（`perm.open` 的 9 个目标见下一张表；两张表都与 `TodayPermissions.status()` / `open()` 逐字对应）

| 字段 | 判定 | 取不到时 |
|---|---|---|
| `usage` | `AppOpsManager.OPSTR_GET_USAGE_STATS` == `MODE_ALLOWED`（API 29+ 用 `unsafeCheckOpNoThrow`） | `false` |
| `notification` | **可用 = 已授权 且 已绑定**（见下面的三态表） | `false` |
| `notificationGranted` | 只看授权：`isNotificationListenerAccessGranted(component)` | `false` |
| `notificationBound` | 只看绑定：`NoticeListener.connectedInstance != null`（`onListenerConnected` 置位/断开时清空） | `false` |
| `contacts` | `READ_CONTACTS` 是否授予（写侧 `WRITE_CONTACTS` 不在此字段） | `false` |
| `location` | `ACCESS_COARSE_LOCATION`（或 FINE）是否授予 —— 用来区分 `location.last` 的 null | `false` |
| `calendar` | `READ_CALENDAR` 是否授予 | `false` |
| `exactAlarm` | **不是普通权限**：API < 31 恒 `true`；API ≥ 31 查 `AlarmManager.canScheduleExactAlarms()` | `false` |
| `health` | HC 的 `getGrantedPermissions()` 含四种指标的读权限（`androidx.health.*` 或 `android.permission.health.*` 任一形式） | `false` |
| `healthSdk` | HC `getSdkStatus()` 的原值，见下面的值表 | `-1` |

**`notification` 的三态（审计修的就是这里）**：

| 状态 | `notification` | `notificationGranted` | `notificationBound` | 上层该做什么 |
|---|---|---|---|---|
| 未授权 | `false` | `false` | `false` | 显示"需要通知使用权" + `perm.open{notification}` |
| 已授权但未绑定 | `false` | `true` | `false` | **不要报"没通知"**：说明服务还没绑上，稍后重试或引导用户重开；`notices.since` 仍能读历史（它只要求授权） |
| 已就绪 | `true` | `true` | `true` | 正常 |

> 修复前：`notification` 用 `getActiveNotifications()` 试探绑定，而那个调用**只证明"有权限"**，
> 不证明"服务活着"。于是"已授权但未绑定"报 `true`，上层以为能读，`notices.since` 却返空 ——
> 被当成"今天没通知"。现在三态可区分。

**`healthSdk` 的取值（直连之后才有意义，一张表说清）**：

| 值 | 常量 | 含义 | 上层该做什么 |
|---|---|---|---|
| `3` | `SDK_AVAILABLE` | 装了 Health Connect 且可用 | 再看 `health`：`true` → 正常采集；`false` → 显示"需要开健康权限" + `perm.open{health}` |
| `1` | `SDK_UNAVAILABLE` | **这台机器没装 Health Connect**（低版本 Android + 无该 app，或厂商未内置） | 提示"安装 Health Connect"，`perm.open{health}` 会自动退到商店页 |
| `2` | `SDK_UNAVAILABLE_PROVIDER_UPDATE_REQUIRED` | 装了，但 provider 版本太旧 | 提示"更新 Health Connect" |
| `-1` | （我们自己的兜底） | `getSdkStatus` 调用抛异常，拿不到 | 当"不可用"处理，记一条日志；不要在 UI 上说"没装" |

> ⚠ **`healthSdk` 的语义在直连改造后变了**：反射版永远是 `-1`（类找不到），所以
> `-1` 曾经表示"整条通道不可用"。现在 `-1` 只剩"调用抛异常"这一种情况，
> **`1` 才是"没装"**。别把 `1` 读成"SDK 版本 1"。Dart 侧
> `today_source.dart` 的 `healthSdk` 注释与 `06` 协议文档需要同步这一处。
| `dnd` | `NotificationManager.isNotificationPolicyAccessGranted`（`ACCESS_NOTIFICATION_POLICY`） | `false` |

`health` 带 60 秒缓存：`getGrantedPermissions()` 是跨进程 suspend 调用（最坏 6 秒），
而 Dart 侧每次开采集都会先问 `perm.status`。缓存的后果是"撤销权限后最多 60 秒内翻转"，
符合协议"能正确翻转"的要求，不是"立刻翻转"。

### `perm.open { what }` → `Bool`

| `what` | Intent | 谁需要它 |
|---|---|---|
| `usage` | `Settings.ACTION_USAGE_ACCESS_SETTINGS` | `usage.range` |
| `notification` | `Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS` | `notice.*` / `notification.delete` |
| `health` | HC 的授权页：**直连** `PermissionController.createRequestPermissionResultContract().createIntent(...)`；不可用 → `android.settings.HEALTH_CONNECT_SETTINGS` → HC 商店页（`market://details?id=com.google.android.apps.healthdata`） | `health.range` |
| `contacts` | `ACTION_APPLICATION_DETAILS_SETTINGS` + `package:<本包名>` | 将来的 `contacts.*` |
| `calendar` | 同上 | 将来的 `calendar.*` |
| `alarm` | `ACTION_REQUEST_SCHEDULE_EXACT_ALARM` + `package:`（API 31+；低版本该 action 不存在 → 退应用详情页） | 将来的精确闹钟能力（`alarm.create` 本身用 `SET_ALARM`，**不需要**这个） |
| `overlay` | `ACTION_MANAGE_OVERLAY_PERMISSION` + `package:` | 将来的悬浮窗能力 |
| `dnd` | `ACTION_NOTIFICATION_POLICY_ACCESS_SETTINGS` | `notification.dnd` 的设置侧 |
| `location` | `ACTION_APPLICATION_DETAILS_SETTINGS` + `package:<本包名>`（**不是** `ACTION_LOCATION_SOURCE_SETTINGS`） | `location.last` |

所有分支：起链接失败一律退到"本应用详情页"，再失败才返回 `false`。
**不等待用户操作**，返回的只是"Intent 是否启动成功"；要刷新状态请再调 `perm.status`。

> `location` 也跳应用详情页：`ACTION_LOCATION_SOURCE_SETTINGS` 是**系统定位总开关**，
> 用户在那里只能看到"位置信息：开/关"，**找不到给本应用的授权入口**。
> （系统定位开关本身由 `LocationReader` 读 `isLocationEnabled`，不需要引导。）
>
> `contacts` / `calendar` 跳到应用详情页是**唯一可行**的落点：危险权限没有"只到某一项"的深链，
> 用户必须在本应用的权限列表里逐项开。所以这两个目标有个前提：**manifest 里已经声明了
> `READ_CONTACTS` / `READ_CALENDAR`**，否则详情页里根本不会出现那一项（当前只声明了
> `READ_CALENDAR`；`READ_CONTACTS` 等真正做联系人能力时再加）。

### 权限铁律：永不主动索取，只引导

**这个 App 不弹任何权限请求框。** 权限只有一条获取路径：用户自己在系统设置里打开。

- `today/` 目录下**没有任何** `requestPermissions()` / `ActivityResultContracts.RequestPermission`
  （健康那条也是"建 Intent 打开 HC 授权页"，不是注册 launcher 收结果）
- **manifest 照常声明** —— 危险/特殊权限不声明，设置页里那一项根本不出现，用户想开都没入口。
  两者并存，不是二选一。
- 缺权限时：`perm.status` 该项 `false` → 相关能力返回 `null`（不是空集）→ Dart 侧记
  `TODAY_ERR_*_PERMISSION` 的 degraded → UI 一行"需要开 XX 权限"+ 按钮 → `perm.open`。
- 早报文案要**区分"没数据"和"没权限"**：写"今天没有使用数据"用户会以为功能坏了；
  写"缺使用情况访问权限，点这里开"他才会去开。

### `usage.range { fromMs, toMs }` → `List<Map>?`

- 数据源 `UsageStatsManager.queryEvents(fromMs, toMs)`，`MOVE_TO_FOREGROUND`(1) / `MOVE_TO_BACKGROUND`(2) 配对
  （API 29 的 `ACTIVITY_RESUMED/PAUSED` 与这两个常量同值，minSdk 26 只能用旧名）
- **不用** `queryUsageStats().totalTimeInForeground`：跨天漏算 + `INTERVAL_DAILY` 桶边界不是我们要的区间
- 区间结束仍未 PAUSED 的按 `toMs` 收尾；同一包重复 RESUMED 无 PAUSED 时按两次 RESUMED 的间隔补计（宁可略多算，不凭空丢时间）
- `launches` = RESUMED 事件数；`label` 取 `getApplicationLabel`，拿不到退回 `pkg`
- 按 `ms` 降序，最多 50 条；排除 `context.packageName` 自身
- 跨度超过 31 天时把 `fromMs` 收到 `toMs - 31d`（防护，不报错）
- **无权限 → `null`**；有权限但真没数据 → `[]`

### `health.range { fromMs, toMs }` → `Map?`

| 键 | 来源 | 无数据时 |
|---|---|---|
| `steps` | `StepsRecord.count` 求和 | `null` |
| `sleepMinutes` | `SleepSessionRecord` 时长求和 / 60000 | `null` |
| `restingHr` | `RestingHeartRateRecord.beatsPerMinute` 均值（1 位小数） | `null` |
| `exerciseMinutes` | `ExerciseSessionRecord` 时长求和 | `null` |
| `source` | 固定 `"health_connect"` | — |

整体 `null` = 没 classpath / `sdkStatus != 3` / 没有权限 / 客户端建不起来 / 时间窗非法。

### `notices.since { sinceMs }` → `Map?`

复用 `NoticeStatistics` 的持久化口径（prefs `companion_notice_counts`，
键 `<epochDay>/pkg/<pkg>` = 当日计数，`<epochDay>/last/<pkg>` = 当日最后一次 post 时间）。**只读**。

- `count` / `byPackage`：按日累加，整天的结束时间 `<= sinceMs` 才排除整天
- `samples`：`last >= sinceMs` 的包，按时间降序最多 20 条，`title` = **应用名**（见下）
- 未授权 → `null`；已授权但确实没有 → `{count:0, byPackage:[], samples:[]}`

### `location.last { maxAgeMs }` → `Map?`

```json
{ "lat": 39.9042, "lon": 116.4074, "accuracyM": 28.0, "atMs": 1796000000000, "source": "cache" }
```

- `maxAgeMs` 缺省 `600000`（10 分钟）；**`<= 0` 直接返回 `null`**（本模块没有 fix 路径，
  满足不了"只接受现取"这个诉求 —— 不会偷偷放宽成读缓存）
- `source` **恒为 `"cache"`**（`getLastKnownLocation` 命中；零耗电、零等待）
- `accuracyM` 是系统给的精度（米），**本模块不做阈值判断** —— 上层自己决定"这个位置能不能用"
- **拿不到就 `null`**，有五种原因：没授 `ACCESS_COARSE_LOCATION` / 系统定位开关关闭 /
  provider 都没启用 / 缓存为空 / 缓存比 `maxAgeMs` 旧。
  **绝不返回 `(0,0)`**：赤道与本初子午线的交点是个真实存在的点，用 0 表示"没有"会酿成事故

**按需单次，不订阅**：本文件没有 fix 请求、没有 `requestLocationUpdates`、
没有 Service / BroadcastReceiver / AlarmManager / 常驻回调。每次调用只是读一次系统缓存。

### 为什么删掉了 fix 路径（审计结论，不是省事）

1. **manifest 只有 `ACCESS_COARSE_LOCATION`，没有 `ACCESS_FINE_LOCATION`** —— 所以
   `GPS_PROVIDER` 在这台机器上**永远拿不到**，用户连授权入口都没有。旧实现把 `gps` 排进候选，
   每次尝试都抛 `SecurityException` 再落到下一个，用户感知是"定位很慢"（而那 5 秒是白等的）。
2. **低版本的 fix 路径本来就不可靠**：`requestLocationUpdates(0L, 0f, listener, mainLooper)`
   会被系统节流，回调还挂在**主线程 Looper**（主线程忙就丢 fix）——"低版本必失败"是预期结果，
   不是偶发。
3. 场景是"在哪座城市"。`network` 的缓存对城市级判断完全够用。

**如果要恢复精确定位**（现在不做）：manifest 加 `ACCESS_FINE_LOCATION` → 把 `gps` 加回候选 →
恢复 fix 路径（API 30+ `getCurrentLocation`，更低版本 `requestLocationUpdates`）。代价是让用户
多授一个权限，收益不值。

候选 provider：`network` → `fused`（仅 API 31+ 有这个 provider），**不含 `gps`**。
多个缓存命中时取 `time` **最新**的那条，不是第一个非空的。

> **与 `ApproximateBackgroundLocation` 的关系**：`runtime/AndroidBackgroundResources.kt:55`
> 那个类只负责让保活前台服务成立（`onLocationChanged = Unit` 是**故意**不读坐标，
> 全仓没有 `lastLocation`/`latitude` 的消费方）。本文件**不碰它**，两者各自持有自己的
> `LocationManager` 与 listener，互不影响；本次没有改 `runtime/` 的任何一行。

## `device.*`（13 个，`DeviceReader.kt` + `TodayPlugin` 推送）

### 为什么是这一批

`PhonePlugin.kt` 的 50 个方法**全是控制类**（adb/shell/overlay/task/screen/selfcheck），
没有一个读设备状态；Today 的 `device.*` 有 16 个能力，dsh-go 一个都没有。
这 13 个的共同点：**只读、免危险权限、实现方式雷同** —— 一个 `DeviceReader.kt` 覆盖 12 个。

### 返回形状（**Dart 侧照这张表实现，字段名不要另起**）

| 方法 | 返回 | 字段 |
|---|---|---|
| `device.battery` | `Map` | `{ pct: int, charging: bool, tempC: double\|null, health: string\|null }` |
| `device.screen_on` | `Map` | `{ on: bool }` |
| `device.locale` | `Map` | `{ language: string, country: string\|null, tzOffsetMin: int, tzId: string }` |
| `device.manufacturer` | `Map` | `{ manufacturer: string, model: string, brand: string, device: string }` |
| `device.font_scale` | `Map` | `{ scale: double }` |
| `device.volume` | `Map` | `{ media: int, ring: int, notify: int, max: int, muted: bool }` |
| `device.ringer_mode` | `Map` | `{ mode: "normal"\|"vibrate"\|"silent" }` |
| `device.network_state` | `Map` | `{ type: "wifi"\|"cellular"\|"ethernet"\|"none"\|"other", metered: bool, connected: bool }` |
| `device.headphones` | `Map` | `{ plugged: bool, type: "wired"\|"bluetooth"\|null }` |
| `device.vibrate` | `Map` | `{ hasVibrator: bool, hasAmplitude: bool }` |
| `device.default_apps` | `Map` | `{ browser, home, sms, dialer, camera }`，每项 `{ pkg: string, label: string }` 或 `null` |
| `device.info` | `Map` | 上述 11 项 + `manufacturer` / `vibrate` / `default_apps` 聚合，**子键名 = 方法名去掉 `device.` 前缀**（`info.battery` === `device.battery` 的返回），另有 `atMs` |
| `device.info_update` | `Map` | `{ supported: bool, channel: string, note: string }` —— 只是能力声明，事件走 EventChannel |

几条容易踩的：

- **`battery.tempC`**：`BatteryManager.EXTRA_TEMPERATURE` 是**摄氏度 ×10 的整数**，这里已除以 10
  （保留一位小数）。拿不到时是 `null`，不是 `0`。
- **`battery.pct`**：拿不到 sticky intent 时是 **`-1`**（int 型，和"0%"区分）；正常是 0..100 的整数。
- **`battery.health`**：`good|overheat|dead|over_voltage|cold|failure|null`（`UNKNOWN` 映射成 `null`）。
- **`volume.max`**：**共用上限**（取 `STREAM_MUSIC` 的 max）。三个流各自 max 在真机上一致，
  存三个可能互相矛盾的数没有意义。
- **`volume.muted`**：媒体流被静音 **或** 铃声处于静音模式。
- **`network_state.metered`**：没连网时也给 `true`（"未知计费"比"免费"安全）。
  `connected` 要求 `NET_CAPABILITY_INTERNET`，所以"连上 WiFi 但没网"是 `connected:false`、`type:"wifi"`。
- **`headphones`**：用 `AudioManager.getDevices(GET_DEVICES_OUTPUTS)` 判断，
  不用已废弃的 `isWiredHeadsetOn`（部分 ROM 恒 false）。
- **`default_apps`**：`resolveActivity(..., MATCH_DEFAULT_ONLY)`，只解默认组件，
  **不需要 `QUERY_ALL_PACKAGES`**，也不枚举已安装应用。API 33+ 用 `ResolveInfoFlags` 重载。

### 权限

**这 13 个都不需要危险权限。** 唯一相关的是 `network_state` 用 `ACCESS_NETWORK_STATE`
（normal 级、安装即授予、**manifest 原本就有**）。所以本次 **`AndroidManifest.xml` 一行没改**。

### `device.info_update`：主动上报（lazy 订阅）

- 通道：`EventChannel('dsh/today/events')`（`TodayPlugin.EVENTS`）
- **lazy**：只有在 Dart 侧 `receiveBroadcastStream()` 之后才 `registerReceiver` / 注册网络回调；
  `onCancel` 立刻 `unregisterReceiver` + `unregisterNetworkCallback`。`onDetachedFromEngine` 也停。
- **引用计数，不是单个 sink**：`sinks` 是列表 + `listenCount`。多个订阅者时推送发给**每一个**；
  某个 sink 失效（`success` 抛异常）就单独摘掉、不影响其它人；**计数归零才 `stopWatch`**。
  修复前的实现是一个 `sink` 变量：第二个 `onListen` 会覆盖第一个（第一个静默断流），
  任一 `onCancel` 又把另一个也停掉 —— 审计在"接线前必修"里点名的就是这个。
  （`EventChannel.StreamHandler.onCancel` 不携带 sink 标识，所以取消时按 LIFO 摘一个。）
- 监听集（全部免权限，动态注册，**不需要 manifest `<receiver>`**）：
  `ACTION_BATTERY_CHANGED`、`ACTION_SCREEN_ON` / `OFF`、`ACTION_CONFIGURATION_CHANGED`、
  `AudioManager.RINGER_MODE_CHANGED_ACTION`、`ACTION_HEADSET_PLUG`，外加
  `ConnectivityManager.registerDefaultNetworkCallback`（网络变化不会发广播）。
- payload = `DeviceReader.info(context, full = false)`，即
  `{ battery, screen_on, locale, font_scale, volume, ringer_mode, network_state, headphones, atMs }`。
  **不推** `manufacturer` / `vibrate` / `default_apps`：它们不会变，推了只是浪费 IPC
  （要它们请调 `device.info` 或对应方法）。
- 合并窗口 **1500ms**：电量变化常连着来，窗口内只推最后一帧；订阅后立刻推一帧当前状态，
  Dart 侧不用再调一次 `device.info`。
- 拉取式（前 12 个）**完全独立**：事件通道坏了/没订阅，不影响任何一个 `device.*` 方法。

### 明确没做的三个

`heartbeat` / `hello` / `resume` 是 Today 与**自家云端**的协议事件，dsh-go 的 Host 连接
自有机制（`packages/dsh_client` 的 mux + 心跳）。硬造这两套只会冲突，所以不实现。

## `alarm.*` / `notification.*`（4 个）

### 返回形状（**Dart 侧照这张表实现**）

| 方法 | 参数 | 返回 |
|---|---|---|
| `alarm.create` | `{ hour: int 0-23, minute: int 0-59, label?: string, skipUi?: bool (缺省 true) }` | `{ created: bool, nextAtMs: int\|null, uiShown: null }` |
| `alarm.nextalarm` | `{}` | `{ atMs: int, label: null, packageName: string\|null }` 或 `null` |
| `notification.delete` | `{ key: string, packageName: string }` | `{ deleted: bool }` 或 `{ deleted: false, reason: string }` |
| `notification.dnd` | `{ mode?: "all"\|"priority"\|"none"\|"alarms" }` | `{ mode: string, hasAccess: bool }` |

### `alarm.create`

走 `AlarmClock.ACTION_SET_ALARM`，交给系统时钟 App（不自己排 `AlarmManager`——
自己排的闹钟在用户的闹钟列表里看不见也删不掉）。

- **降级路径**：`skipUi=true` 时若系统抛 `SecurityException`（缺 `SET_ALARM` 或有 ROM 拒绝静默设置），
  自动用 `skipUi=false` 重试一次 —— 让系统界面出来、用户自己按确定，比静默失败好。
  两次都失败才 `{created:false}`。
- **`nextAtMs` 是反查的**（`AlarmManager.getNextAlarmClock()?.triggerTime`），拿不到就 `null`。
  **绝不自己算** —— 自己算会把用户已设的其它闹钟算错。
- 没有能处理 `ACTION_SET_ALARM` 的时钟 App（极简 ROM）→ `{created:false}`，不抛。

### `alarm.nextalarm`

`AlarmClockInfo` 只暴露 `triggerTime` + `creator`（PendingIntent），**系统没有提供闹钟的 label**。
所以 `label` 恒为 `null` —— 不猜、不编。`packageName` 取 `creator?.creatorPackage`
（有些 ROM 的时钟 App 不设 creator，此时也是 `null`）。

### `notification.delete`：怎么防止误删

四道闸，任何一道不过都返回 `deleted:false` + `reason`，**不做任何尝试**：

1. **参数闸**：`key` 与 `packageName` 都非空、长度 ≤ 512、**不含 `*`** —— 通配符或超长输入
   被视为"想批量删"，直接拒绝。本方法**没有**批量形态，要删多条请调用方循环调。
2. **存在性闸**：先 `activeNotifications` 查这个 key 是否真实存在，不存在 → `notFound`。
   盲目 `cancelNotification` 一个不存在的 key 不会删错东西，但会掩盖"key 过期了"这个事实。
3. **归属闸**：该条通知的 `packageName` 必须与参数**完全相等** → 否则 `packageMismatch`。
   防止"拿到 A 的 key 却指向 B 的通知"。
4. **单条闸**：一次调用只 `cancelNotification(key)` 一个，没有循环、没有"按包名清理"。

拿不到 listener 实例（服务未绑定 / 反射失败）→ `listenerUnbound`，不做任何尝试。

> **实现说明**：`NotificationListenerService.cancelNotification(key)` 是**实例方法**，
> 没有静态入口，所以必须拿到当前绑定实例。`NoticeListener` 在 `onListenerConnected` 里把自己
> 存进一个 `@JvmField internal var connectedInstance`（`onListenerDisconnected` / `onDestroy`
> 里仅当仍指向自己时清空），`NotificationControl.liveListener()` 直接读这个静态引用 ——
> **全程没有反射**，不会被 R8 混淆影响。
>
> ⚠ **这个静态引用是 `NotificationControl` 的唯一入口**：将来谁动 `NoticeListener` 的连接
> 回调或改这个字段名/可见性，都会直接让 `notification.delete` 静默退化成
> `listenerUnbound`（不崩，但永远删不掉）。改之前先搜 `connectedInstance` 的消费方。

### `notification.dnd`：本批唯一需要特殊权限的

| | |
|---|---|
| 权限 | `android.permission.ACCESS_NOTIFICATION_POLICY`（**特殊权限**，只能用户在设置里开） |
| 读取 | `currentInterruptionFilter` → `all` / `priority` / `none` / `alarms` |
| 设置 | `setInterruptionFilter()` —— 需要 `isNotificationPolicyAccessGranted` |
| 没授权时 | `hasAccess:false`，设置请求**不生效**，返回**当前值** + `hasAccess:false`；不抛、不弹框 |

引导路径（**唯一**路径，不弹权限框）：
`perm.status.dnd == false` → UI 一行"需要开勿扰访问"→ `perm.open { what: "dnd" }`
→ `Settings.ACTION_NOTIFICATION_POLICY_ACCESS_SETTINGS` → 用户自己勾 → 回来再 `perm.status` 变 `true`。

`dndAccessGranted` 也用在 `perm.status` 的 `dnd` 字段上。

## `contacts.*`（5 个，`ContactsReader.kt`）

### 返回形状（**Dart 侧照这张表实现**）

| 方法 | 参数 | 返回 |
|---|---|---|
| `contacts.list` | `{ limit?: int (缺省 20, 上限 200), offset?: int (缺省 0) }` | `[{ id: string, name: string\|null, phones: [string], emails: [string] }]` 或 `null` |
| `contacts.get` | `{ id: string }` | `{ id, name, phones, emails }` 或 `null` |
| `contacts.search` | `{ query: string, limit?: int }` | 同 `list` 的数组，或 `null` |
| `contacts.create` | `{ name: string, phones?: [string], emails?: [string] }` | `{ id: string\|null, created: bool }` 或 `null` |
| `contacts.update` | `{ id: string, name?: string, phones?: [string], emails?: [string] }` | `{ updated: bool }` 或 `null` |

`null` 的语义：**无权限**（`list`/`get`/`search` 看 `READ_CONTACTS`，`create`/`update` 看
`WRITE_CONTACTS`）；对 `get`/`search`，`id` 不存在或 `query` 为空也返回 `null`。
要区分"没权限"和"没这人"，先看 `perm.status.contacts`。

**数组长度**（`limit` 管的是联系人条数，不管数组）：

| 方法 | `phones` | `emails` |
|---|---|---|
| `list` / `search` | 最多 **3** 条 | 最多 **2** 条 |
| `get` | 全量 | 全量 |

**为什么是截断而不是"只给主号码"**：国产 ROM 上 `is_primary` 经常不可信（可能全是 0、也可能多条都是 1），
按它过滤会**漏掉用户真正在用的号**。截断是"少给"——用户看到"这人还有别的号"，不会误导；
按 `IS_PRIMARY` 过滤是"给错"。**少给几条比给错好。**

`phones` 的排序：`is_super_primary DESC, last_time_used DESC`（**不按 `IS_PRIMARY`**）。
这两列在个别 ROM 上不存在，取不到就退回 provider 原始顺序（不会因此变空）。

### 只读必要字段：`id` / `name` / `phones` / `emails`

投影里只有 `_ID`、`DISPLAY_NAME_PRIMARY`、`Phone.NUMBER`、`Email.ADDRESS` 四项。

**明确不读，且没有任何代码路径能读到**：

| 字段 | 为什么不读 |
|---|---|
| `note`（备注） | 里常有密码、门禁码、地址、私密备注 —— 它是用户随手记的私密内容，不是联系人元数据 |
| 结构化地址 | 家庭住址属于最高敏感级别，摘一个名字用不到它 |
| 生日 | 与"怎么称呼、怎么联系"无关，且是可推断身份的信息 |
| 单位 / 职位 | 同上；还会把通讯录变成组织情报 |
| IM 账号、网站、事件、关系、昵称 | 用途为零，只是扩大读取面 |
| 头像（`PHOTO_URI`） | 只给 URI 也没用，读像素更不可能 |

> 原始需求里 `contacts.get` 曾写成带 `note?` —— **已删掉**：备注不该出现在返回值里。

### `search` 用什么 API，为什么

`ContactsContract.Contacts.CONTENT_FILTER_URI`（`Uri.withAppendedPath(CONTENT_FILTER_URI, query)`）。
理由：系统级索引，**不需要全表读**，几百条联系人也是毫秒级；自己 `LIKE %query%` 遍历全表
既慢又扩大了读取面。

**限制（必须知道）**：它**只匹配显示名，不匹配号码/邮箱**。按号码搜要走
`Phone.CONTENT_FILTER_URI`（另一条路径），本方法**不做**——如果产品需要"输号码找人"，
那是一个新方法，不是给这个加个参数。

### `update` 的替换语义

`name` / `phones` / `emails` **传 `null` = 不动**；**传数组 = 整体替换**
（该联系人的同类行先删后插）。

代价：整体替换会**丢掉标签与类型**（手机/家庭/工作、工作邮箱/私人邮箱都变成默认类型）。
要保留标签，得等将来有带标签的输入形状（`[{value, type}]`）——现在没有，所以如实替换。

### 权限与引导（按铁律）

| 权限 | 级别 | 说明 |
|---|---|---|
| `android.permission.READ_CONTACTS` | **危险** | `list`/`get`/`search`；manifest 本轮新增声明 |
| `android.permission.WRITE_CONTACTS` | **危险** | `create`/`update`；manifest 本轮新增声明 |

- 两个都**只在 manifest 声明**（不声明的话设置页"权限"里根本没有这一项，用户想开都没入口）
- **绝不** `requestPermissions()` / `ActivityResultContracts`（`today/` 目录 0 处调用，脚本核对）
- `perm.status.contacts` = `READ_CONTACTS` 是否授予
- 无权限：`perm.status.contacts == false` → 方法返回 `null` → UI 一行"需要通讯录权限"
  + 按钮 → `perm.open { what: "contacts" }` → 应用详情页 → 权限 → 手动开
- **不落盘、不缓存**：本文件只在内存里返回 Map/List。没有 SQLite、没有文件、没有静态缓存。
  落库是 Dart 侧的事，且 contacts 信号按 arch 的敏感级规则不进长期存储。

### `create` 在部分 ROM 上的失败：`{created:false, reason:"account_required"}`

个别厂商通讯录 provider **拒绝"无账户"的 RawContact**。我们的实现写的是
`ACCOUNT_TYPE = null, ACCOUNT_NAME = null`（本地联系人）——**刻意不改成 `com.google` 或任何具体账户**，
那会把联系人塞进别人的账户里，用户会看到联系人跑到 Gmail 里去了。

所以 `applyBatch` 抛异常时返回 `{id:null, created:false, reason:"account_required"}`。
**这是 ROM 限制，不是我们能绕的。** 用户碰到时的做法：先在系统通讯录里**手动建一个本地联系人**，
那一步会帮他在系统里建出可用的本地账户，之后 `create` 就能成功。

### `update` 的替换语义（别当 bug 报）

`update` 的 `phones`/`emails` 传数组 = **先删该联系人的同类行、再插入新数组**。因此：

- 标签会丢（手机/家庭/工作 → 全部变默认类型）
- 从 Google 等账户同步过来的行被删后，**下次同步可能又回来**，表现是"改完又变回去"

这是"整体替换"语义的固有代价。要保留标签与增量修改，得等输入形状升级成
`[{value, type}]` 或加 `append: true` 参数 —— 现在没有，如实如此。

### 实现细节

- `list` 的分页是**游标遍历 + offset 跳过**（`Contacts` 表不支持 `LIMIT/OFFSET` 直接查询），
  排序 `DISPLAY_NAME ASC, _ID ASC` —— 只按名字排会让同名联系人顺序抖动。
- `phones` / `emails` 是**批量补齐**：一次 `CONTACT_ID IN (?,?,…)` 查询覆盖整页，
  不是每条一个查询（20 条 × 2 次 IPC 会明显卡）。
- `create` 用 `applyBatch`（RawContact + StructuredName + Phone/Email 行在同一事务里），
  失败不会留下半条联系人。

## `apps.*`（4 个，`AppsReader.kt`）

### 返回形状（**Dart 侧照这张表实现**）

| 方法 | 参数 | 返回 |
|---|---|---|
| `apps.foreground` | `{}` | `{ pkg: string, label: string, sinceMs: int }` 或 `null` |
| `apps.last_used` | `{ pkg: string }` | `{ atMs: int }` 或 `null` |
| `apps.app_timeline` | `{ fromMs: int, toMs: int }` | `[{ pkg, label, sessions: [{ fromMs, toMs }], truncated: bool }]` 或 `null` |
| `apps.screen_time` | `{ fromMs: int, toMs: int }` | `{ screenOnMs: int, sessions: int, supported: bool }` 或 `null` |

`null` 的两种原因（**同一形状里不区分**）：没有 `PACKAGE_USAGE_STATS`；或时间窗非法
（`fromMs >= toMs`，`app_timeline` / `screen_time` 还要求跨度 ≤ 24h）。
要区分"没权限"和"参数错"，调用方自己先校验窗口 + 看 `perm.status.usage`。

### `apps.screen_time` ≠ `usage.range`（最容易搞混的一对）

| | `apps.screen_time.screenOnMs` | `usage.range` 里各 app 的 `ms` |
|---|---|---|
| 含义 | **屏幕亮着的总时长** | 某个 app **在前台**的时长 |
| 含桌面 / 无 app 前台的亮屏时间 | 计入 | 不计入 |
| 锁屏前那一刻 | 计入 | — |
| 与另一个的关系 | `screenOnMs` ≥ 各 app `ms` 之和 | — |

所以早报里"今天看手机 4 小时"用 `screenOnMs`；"微信用了 96 分钟"用 `usage.range`。
**两个数不相等是正常的**，不要拿它互相校验。

### `supported` 怎么判断（真机上要留意）

规则：本次窗口的事件流里出现过任意一个 `SCREEN_INTERACTIVE` / `SCREEN_NON_INTERACTIVE` → `supported: true`。

**局限**：如果整段时间屏幕一直亮着、且亮屏事件落在窗口之前，本次窗口里没有任何 `SCREEN_*` 事件
→ `supported: false` 且 `screenOnMs: 0`。这时它和"这个 ROM 根本不上报这两个事件"看起来完全一样。

要判断 ROM 到底支不支持，用一个**跨过熄屏的长窗口**（例如整天）跑一次：
一夜都没有任何 `SCREEN_*` 事件，才是真的不支持。

### 窗口上限

| 方法 | 上限 | 为什么 |
|---|---|---|
| `apps.app_timeline` | 24h | 返回是嵌套结构，24h 可能几百个 session，MethodChannel 有大小限制 |
| `apps.screen_time` | 24h | 与上面保持一致（虽然它结构简单） |
| `apps.last_used` | 内部固定回看 7 天 | 再长的历史 Android 本身也保留不全 |

### 三个实现要点

- `apps.foreground` **不是** `queryUsageStats(INTERVAL_DAILY)`（那是按天聚合的统计，不是"现在"）。
  用 `queryEvents` 正向扫一遍，记住最后一个 `RESUMED`、且之后没收到它自己的 `PAUSED` 的包；
  过去 60 秒没有切换 → 放宽到 10 分钟再试一次，还没有就 `null`。
  （`UsageStatsManager.getCurrentApp()` 这个 API 不存在，别照记忆写。）
- `apps.app_timeline` 每包最多 50 段，超出截断并在该包上标 `truncated: true`；
  整体按**总前台时长降序**（调用方最想要的就是"哪个用得最多"）。不含 dsh-go 自身。
- `apps.last_used` 在多天桶里取该包的最大 `lastTimeUsed`；从未使用或系统给 0 → `null`（不是 0）。

## `media.*`（6 个，`MediaReader.kt`）

### ⚠ 先分清：1 个只读 + 5 个有副作用

| 方法 | 类型 | 会不会改变外部 app 状态 |
|---|---|---|
| `media.now_playing` | **只读** | 不会 |
| `media.play` / `pause` / `next` / `previous` | **动作** | **会** —— 直接控制别的 app 的播放 |
| `media.seek` | **动作** | **会** —— 跳转播放位置 |

**动作类绝不重试。** 重试会变成"按了两次下一首"、"暂停又播放"。失败就返回 `{ok:false, reason}`，
由上层（人）决定要不要再按一次。这条写在代码注释里，也写在 README 里。

### 返回形状（**Dart 侧照这张表实现**）

| 方法 | 参数 | 返回 |
|---|---|---|
| `media.now_playing` | `{}` | `{ pkg, title, artist, album, durationMs: int\|null, positionMs: int\|null, playing: bool, canSeek: bool, canSkip: bool }` 或 `null` |
| `media.play` | `{}` | `{ ok: true }` 或 `{ ok: false, reason }` |
| `media.pause` | `{}` | 同上 |
| `media.next` | `{}` | 同上 |
| `media.previous` | `{}` | 同上 |
| `media.seek` | `{ positionMs: int }` | 同上 |

`reason` 只有四个取值：

| reason | 含义 | 上层该做什么 |
|---|---|---|
| `no_session` | 现在没有活跃媒体会话 | 提示"先打开音乐 App"，**不要重试** |
| `unsupported` | 会话在，但 `PlaybackState.actions` 不支持这个操作 | 把对应按钮置灰；`seek` 的目标位置越界也归这里 |
| `security` | 没有通知监听权限（`getActiveSessions` 抛 `SecurityException`） | 引导 `perm.open { what: "notification" }` |
| `internal` | 其它异常 | 记日志，不重试 |

`media.now_playing` 在"无权限 / 无会话"两种情况下都返回 `null`（与 `perm.status.notification` 对照可区分）。

### `positionMs` 的估算公式（容易写错）

```
positionMs = position + (elapsedRealtime() - lastPositionUpdateTime) * playbackSpeed     // 仅 STATE_PLAYING
           = position                                                                   // 其它状态
           然后夹到 [0, durationMs]
```

两个坑：

1. `PlaybackState.position` 是**上次状态更新时**的快照，可能几分钟前的 —— 直接返回它，进度条会卡住。
2. `lastPositionUpdateTime` 是 **`SystemClock.elapsedRealtime()` 基数**，不是 `currentTimeMillis()`。
   用 `currentTimeMillis()` 去减会得到负数或天文数字（这是本文件最容易写错的一行）。
3. `paused` / `buffering` 时**不推进** —— 否则暂停后进度条还在走。

`canSeek` / `canSkip` 从 `actions` 位掩码判（`ACTION_SEEK_TO` / `ACTION_SKIP_TO_NEXT`），不猜。
`play` 接受 `ACTION_PLAY` 或 `ACTION_PLAY_PAUSE`，`pause` 同理。

### 多个会话同时活跃时选哪个

规则（顺序固定）：

1. `PlaybackState.STATE_PLAYING` 的**第一个** —— 正在播的最可能是用户在看/在听的那个
2. 否则 `isActive == true` 的**第一个**
3. 都没有 → `no_session` / `null`

分屏/后台栈里两个 app 都可能 `isActive`，此时取系统返回顺序里的第一个。系统不保证这个顺序稳定，
所以**不要假设**第二次调用还是同一个会话。

### 前置条件与权限

`MediaSessionManager.getActiveSessions(component)` **必须**传一个 `ComponentName`，且调用方
要有通知监听权限 —— 所以传的是 `ComponentName(context, NoticeListener::class.java)`
（`BIND_NOTIFICATION_LISTENER_SERVICE` manifest 早已声明，本批**未新增任何权限**）。

取回的 `MediaController` **不 `release()`**：它们是 manager 维护的共享实例，release 会断 binder，
影响后续调用。

## `artifact.html`（1 个，`ArtifactWriter.kt`）

### 为什么它重要

早报现在是**一条纯文本消息**，七个板块挤在一起。有了它，早报可以渲染成卡片。
所以它决定早报最终长什么样 —— 也正因为"接收任意 HTML"，它是**唯一需要安全边界**的入口。

### 返回形状

| 方法 | 参数 | 返回 |
|---|---|---|
| `artifact.html` | `{ html: string, title?: string, maxWidthDp?: int }` | `{ id: string, path: string, bytes: int, atMs: int }` 或 `null` |

`null` = 内容为空 / 超 512 KB / sanitize 后仍不合格 / 写盘失败。**不截断**：截断的 HTML 更危险。

### sanitize 用了什么，为什么

**真正的防线是 CSP，扫描器只是纵深防御。**

落盘时每个 artifact 的最前面都会注入（`ArtifactWriter.CSP_HEAD`）：

```html
<meta charset="utf-8">
<meta http-equiv="Content-Security-Policy"
      content="default-src 'none'; img-src data:; style-src 'unsafe-inline'">
```

`default-src 'none'` 让**任何**未列出的资源类型都禁止；`img-src data:` 只放行内联图；
`style-src 'unsafe-inline'` 放行早报要用的内联样式与 `<style>`。

**这 3 行盖掉了全部外部资源路径** —— 包括扫描器管不到的 CSS `url()` / `@import` / `image-set()`。
黑名单式字符串清洗有固有上限（永远会漏下一个语法），而 CSP 由**浏览器强制**执行，
所以下面这套扫描器的定位是"纵深防御"，不是唯一防线。

扫描器本身用的是**手写标签扫描**（`sanitize()`），**不是**几条 `Regex.replace`：

- 本仓库没有 HTML 解析器依赖（jsoup 不在，也不许加），所以只能自己扫
- 正则在畸形输入上容易漏：`<scr<script>ipt>`、属性里的 `>`、注释里的伪标签
- 扫描器能正确跳过 `<!-- -->` / `<!DOCTYPE>` / `<?xml?>`，按**标签名精确比较**，
  在引号内找 `>`，并对 `script`/`style` 这类 rawtext 元素单独处理**内容**
- 最后还有一道独立复检（见下）—— **不完全信任自己的剥离逻辑**

### 白名单（保留）

**标签**：`html head body title meta style` / `div span p br hr section header footer article main` /
`h1..h6` / `ul ol li` / `table thead tbody tr th td` / `strong em b i u small code pre blockquote` /
`figure figcaption img a`

**属性**：全局 `class` / `style` / `id`；`img` 另加 `src alt width height`；`a` 另加 `href`；
`meta` 另加 `name content charset`；`td`/`th` 另加 `colspan rowspan`。属性值重新转义并加双引号。

### 黑名单（剥掉）

| 对象 | 处理 |
|---|---|
| `<script>` 及其内容 | **整段丢弃**（含内容，不是只丢标签） |
| `<iframe>` `<object>` `<embed>` `<frame>` `<frameset>` `<svg>` `<math>` `<noscript>` `<template>` | 整段丢弃（含内容） |
| `on*` 事件属性（`onclick` 等） | 属性白名单里没有，直接丢 |
| `<link rel=stylesheet>` | 不在白名单，整标签丢 |
| `javascript:` / `vbscript:` | `href` 一律剥（只放行 `http(s)://` 与 `#anchor`） |
| `data:` URI | **只放行 `data:image/(png\|jpeg\|jpg\|webp\|gif);base64,...`**；其它 `data:` 全剥 |
| `<img src>` 的外部 URL | 一律剥 —— 只允许内联 base64 图（这一步由调用方做，我们只放行） |
| `style` 里的 `expression()` | 整个 `style` 属性丢 |
| `style` / `<style>` 里的 `url(...)` | 非 `data:image/*` 的替换成 `url("")` |
| `<style>` 里的 `@import` | 删掉整条规则 |
| 不在白名单的其它标签 | 丢标签、**保留文字**（浏览器按纯文本处理） |

> **为什么连 `url()` 都剥**：`background-image:url(http://evil/x.png)` 和 `<img src>` 一样会发请求。
> 这份 HTML 在 WebView 里加载，一旦它请求外部 URL，用户的 IP、Referer 就可能跟着出去。
> 早报要配图，只能内联成 `data:image/...;base64`。

### 落盘前兜底复检（`assertClean`）

sanitize 之后**再扫一遍**，命中任一条就返回 `null` 并记日志（大小写不敏感）：

- `<script`（允许中间空白）
- `javascript:` / `vbscript:`
- ` on[a-z]{3,}\s*=`（事件属性）
- `<iframe` / `<object` / `<embed` / `<frame` / `<frameset`

这是"sanitizer 自己出错"的兜底 —— 剥离逻辑写漏时，这一步会拦住。

### 落盘与配额

| 项 | 值 | 理由 |
|---|---|---|
| 目录 | `filesDir/artifacts/<id>.html` | **不是 cacheDir**：缓存会被系统清掉，早报卡片不该突然消失 |
| 单文件上限 | **512 KB** | 超了返回 `null`，不截断 |
| 目录上限 | **50 个** | 超出按 `lastModified` 删最旧的（写新文件前先 prune） |
| `id` | `sha256(sanitized + 注入的 title/宽度)[:16]` | 同内容重复调用返回同一 id、**不重复落盘**（幂等） |

`title` 会作为 `<title>` 注入 `<head>`；`maxWidthDp` 注入成
`<style>body{max-width:Npx;margin:0 auto;}</style>`（不依赖 viewport 行为）。

### 权限

**零新增**。`filesDir` 是本应用自己的目录，不需要任何存储权限。

## 权限清单

| 权限 | 类型 | 声明位置 | 怎么授予 |
|---|---|---|---|
| `android.permission.PACKAGE_USAGE_STATS` | AppOps 特殊权限 | manifest 第 10 行（**已有**） | 设置 → 特殊权限 → 使用情况访问（`perm.open{usage}`） |
| `BIND_NOTIFICATION_LISTENER_SERVICE` | 服务绑定 | manifest `.companion.NoticeListener`（**已有**） | 设置 → 通知使用权（`perm.open{notification}`） |
| `androidx.health.READ_STEPS` / `READ_SLEEP` / `READ_RESTING_HEART_RATE` / `READ_EXERCISE` | Health Connect 运行时 | manifest（**本次新增 4 条**） | Health Connect 授权页（`perm.open{health}`） |
| `ACCESS_COARSE_LOCATION`（+ 可选 `ACCESS_FINE_LOCATION`） | 运行时 | manifest（**已有，本次未新增**；`FOREGROUND_SERVICE_LOCATION`/`ACCESS_BACKGROUND_LOCATION` 是既有的保活用，与本模块无关） | 系统权限弹窗授予；本模块**不申请**，只读现状 |
| `android.permission.ACCESS_NOTIFICATION_POLICY` | **特殊权限** | manifest（**本轮新增 1 条**） | 设置 → 勿扰访问（`perm.open{notification}` 之外的 `perm.open{dnd}`） |
| `com.android.alarm.permission.SET_ALARM` | normal（安装即授予） | manifest **第 45 行已有** | 无需引导 |
| `network_state` 用的 `ACCESS_NETWORK_STATE` | normal | manifest 已有 | 无需引导 |
| `android.permission.READ_CONTACTS` | **危险** | manifest（**本轮新增**） | 应用详情页 → 权限（`perm.open{contacts}`） |
| `android.permission.WRITE_CONTACTS` | **危险** | manifest（**本轮新增**） | 同上（同一页两行，一次开完） |

> **targetSdk=28 的坑**：Health Connect 按 targetSdk 决定权限名。targetSdk < 34 认
> `androidx.health.READ_*`，targetSdk ≥ 34 才认 `android.permission.health.READ_*`。
> 所以 manifest 声明的是 `androidx.health.*`。**将来把 targetSdk 提到 34+，这四条要改名**，
> 否则 `getGrantedPermissions()` 永远为空（表现为 `perm.status.health` 恒 false）。

## 与协议的三处偏差（都是环境限制，不是取舍）

1. **`Dispatchers.IO` → `Executors.newSingleThreadExecutor`**。协议写的是协程，但本仓库
   **没有 kotlinx-coroutines 依赖**（全仓 0 处 `kotlinx.coroutines` 引用，32 处用 `ExecutorService`）。
   `TodayPlugin.async` 用单线程执行器 + `Handler(Looper.getMainLooper()).post { result.success(...) }`，
   与 `PhonePlugin` / `UsagePlugin` 的既有写法一致，语义等价（不阻塞主线程、结果回主线程）。
2. **`notices.since` 的 count 是日粒度**。`NoticeStatistics` 只有按日计数，而 `companion/` 本轮禁改。
   所以 `sinceMs` 只能按"整天"筛：`sinceMs` = 今天 14:00 时，今天的计数会全部算进去。
   要做到小时级，需要给 `NoticeStatistics` 加 `countsSince(sinceMs)`（需要动 `companion/`）。
3. **`notices.since` 的 `samples.title` 是应用名，不是通知标题**。通知正文只存在于
   `NoticeInbox` 的内存 `segments` 里，而 `take()` 会**消费**它（破坏 companion 的既有语义），
   prefs 里没有正文（隐私口径）。要真标题，需要给 `NoticeInbox` 加只读快照（同样要动 `companion/`）。

另有两条实现说明：
- **Health Connect 现在是直连**（`import androidx.health.connect.client.*`），依赖在
  `app/build.gradle.kts`：`implementation("androidx.health.connect:connect-client:1.1.0")`。
  早期那版用 `Class.forName(...)` 反射，**永远走不到**：那个类是 **client SDK**，必须编进 APK；
  Health Connect 本身是另一个 app/平台模块。仓库没有依赖 → `forName` 必失败 → `sdkStatus` 恒 -1 →
  `health.range` 恒 `null` → 早报永远说"健康缺数据"。审计把这条揪出来后改成直连，
  反射那 355 行（含 `buildRequest` 的构造器猜测）全部删除。
- **suspend 用 stdlib 桥接，没有引 kotlinx-coroutines**：HC 的 API 全是 `suspend`，
  但仓库是 0 处 coroutines 引用，而引一个版本还要跟 Kotlin 2.4.0 对齐（写错整个构建就挂）。
  `HealthReader.runSuspending` 用 `kotlin.coroutines.startCoroutine` + 一个 `ContinuationBox`
  桥接：一个 suspend block 里做完 4 次读取、只等一个 latch。**零额外依赖**。
  将来若仓库统一引入 coroutines，把那个 block 换成 `runBlocking { }` 即可，其余不用动。

## 真机怎么验

前置：`flutter build apk`（或 `tooling/build-apk.sh --build-name <x.y.z>`），装到机器上。

**① 通道连通性（最先做）**

adb logcat 过滤 `DshToday` 前缀；Dart 侧调 `perm.status`，应返回
`{usage:false, notification:false, health:false, healthSdk:-1 或 1/2/3}` 而不是抛 `MissingPluginException`。
`MissingPluginException` = 插件没注册（回去看 `DshFlutterEngine.kt` 那两行）。

**② 使用统计**

1. `perm.open{usage}` → 系统设置页出现 → 打开 DSH 的使用情况访问
2. 用手机正常玩几个 app（10 分钟以上）后调 `usage.range{今天0点, 现在}`
3. 期望：返回非空列表，前几名与"设置 → 数字健康"里的排行一致；`ms` 量级是分钟级
4. **幂等**：同一区间连续调 3 次，`pkg`/`ms` 完全一致（事件流是只读的，不该抖动）
5. 撤销使用情况访问 → 再调 → 返回 `null`（不是 `[]`）

**③ 通知**

1. `perm.open{notification}` → 打开 DSH 的通知使用权 → 用微信/QQ 发几条消息进通知栏
2. 调 `notices.since{1小时前}` → `count > 0`，`byPackage` 里有对应包名
3. 撤销通知使用权 → 再调 → `null`
4. 验日粒度的边界（已知偏差）：`sinceMs` 设成今天中午，`count` 会包含上午的通知

**④ 健康（只有装了 Health Connect 的机器能验）**

1. 没装 Health Connect 的机器：`perm.status.healthSdk == -1`，`health.range` 返回 `null`，**App 不崩**
2. 装了 HC 且目标机 Android 9+：
   - `perm.status.healthSdk == 3`；未授权时 `health == false`、`health.range == null`
   - `perm.open{health}` → HC 授权页 → 勾选步数/睡眠/静息心率/运动
   - 走上一整天后调 `health.range{昨天0点, 今天0点}`：`steps` 应接近 HC 里显示的值；
     只授权步数时，`sleepMinutes`/`restingHr`/`exerciseMinutes` 必须为 `null`（不是 0）

**⑤ 并发与回调（协议规则 2、3）**

快速连点触发 5 次 `usage.range`：不崩、不出现 `Reply already submitted`（`result` 二次回调），
主线程不卡（列表滑动不顿）。

**⑥ 电量**

`adb shell dumpsys batterystats --charged <pkg>` 看 24h：本模块没有常驻 Service、
没有 `AlarmManager`、没有广播接收器，采集只在被调用时发生。若看到异常唤醒，先怀疑别的模块。

**⑦ 位置**

1. 不授予任何定位权限 → `location.last{}` 返回 `null`（**不是** `{lat:0,lon:0}`）
2. 只授予"大致位置"（COARSE）→ 能返回坐标，`accuracyM` 通常是几百米级；这本来就该由上层判断
3. 关闭系统定位开关 → 返回 `null`
4. 打开地图 App 定位一次 → 立刻调 `location.last{maxAgeMs:60000}` → 应命中
   `source:"cache"` 且 `atMs` 与刚才的时间接近
5. **`maxAgeMs:0` 必须返回 `null`**（本模块没有 fix 路径，不会偷偷读缓存）——
   若这里返回了坐标，说明有人把 fix 逻辑加回来了却没更新文档
6. **确认没有任何订阅**：`adb shell dumpsys location` 里，本应用不应出现
   `requestLocationUpdates` 类型的订阅（`ApproximateBackgroundLocation` 那条保活订阅另算，
   它是 `runtime/` 的既有行为）。本模块**从不订阅**。
7. **GPS 从不被尝试**：在只有 COARSE 的机器上调 `location.last{}`，`logcat | grep DshTodayLocation`
   里不应出现 `gps` 相关的尝试（旧实现每次都会试、每次都白等 5 秒）
7. 飞行模式 + 定位开 → 大概率 `null`（network provider 无数据）；这属于正常降级，不是 bug

**⑧ device.\*（13 个）**

1. `device.battery`：与系统状态栏/设置里的电量百分比一致；插上充电器后 `charging` 变 true；
   `tempC` 在 20–45 之间浮动（拿到 `350` 这种整数说明除法没做，是 bug）
2. `device.screen_on`：亮屏 true / 熄屏 false（按电源键前后各调一次）
3. `device.locale`：语言/地区与系统设置一致；`tzOffsetMin` 在 Asia/Shanghai 是 `480`
4. `device.font_scale`：把系统字体调到最大，`scale` 应变大（1.15 / 1.3 等）
5. `device.volume`：按音量键后 `media` 变化；`max` 与系统音量条格数一致；静音后 `muted: true`
6. `device.ringer_mode`：系统切振动 → `vibrate`；切静音 → `silent`
7. `device.network_state`：关 WiFi 开流量 → `cellular` + `metered:true`；开 WiFi → `wifi`；
   飞行模式 → `none` + `connected:false`
8. `device.headphones`：插拔有线耳机 → `plugged` 翻转、`type` 在 `wired`/`null` 之间切换；
   连蓝牙耳机 → `type:"bluetooth"`
9. `device.vibrate`：有振子的机器 `hasVibrator:true`；`hasAmplitude` 在多数旗舰上是 true
10. `device.default_apps`：`browser` 应是系统默认浏览器；把默认浏览器改掉后再调，`pkg` 要跟着变
11. `device.info`：把上面每一项与 `info` 里的同名子键对比，**必须逐字一致**（同一个 builder）
12. `device.info_update`：
    - 不订阅事件通道时，调它返回 `{supported:true, channel:"dsh/today/events"}`，且**没有任何推送**
    - 订阅后立刻收到一帧；之后改电量/亮熄屏/切铃声模式/插耳机/切网络，各应收到一帧
    - `adb shell dumpsys activity broadcasts | grep <pkg>` 在取消订阅后不该再有本应用的动态 receiver
    - 连点音量键 10 次：由于 1500ms 合并窗口，实际推送应明显少于 10 帧
13. **回归**：这 13 个方法都是新增分支，原 6 个（perm/usage/health/notices/location）行为不应变化

**⑨ alarm.\* / notification.\*（4 个）**

1. `alarm.create {hour:7, minute:30, label:"测试", skipUi:true}` → `created:true`，
   打开系统时钟 App 应能看到 07:30 的闹钟、标签是"测试"
2. **降级路径**：把 `skipUi` 也设 true 但用一台缺 `SET_ALARM` 的 ROM（或临时在 manifest 里
   `tools:node="remove"` 掉它重装）→ 应自动弹出系统闹钟编辑界面（`skipUi` 降级为 false），
   而不是静默失败
3. `alarm.nextalarm{}` → `atMs` 与第 1 步设的时间一致；`label` 为 `null`（系统不给，别以为是 bug）；
   删掉系统里所有闹钟后再调 → `null`
4. **元数据时间冲突**：设 3 个闹钟，`nextalarm` 返回的应是最近那个 —— 我们的实现是反查
   `getNextAlarmClock()`，不会自己算错
5. `notification.delete`：
   - 先发一条通知（微信/任意 App），拿 `activeNotifications` 里的 `key` + `packageName` →
     `deleted:true`，通知栏里那条消失
   - 用**过期 key** 再调 → `deleted:false, reason:"notFound"`（不崩）
   - 用**别人的 key 配错的 packageName** → `reason:"packageMismatch"`
   - 传 `key:"*"` → `reason:"badArgument"`（拒绝批量）
   - 传空 key → `reason:"badArgument"`
6. `notification.dnd` 的**铁律验证**（这条最重要）：
   - 先确认设置页里**没有**勿扰访问授权 → `perm.status.dnd == false`
   - 此时调 `notification.dnd{mode:"none"}`：**屏幕上不应出现任何弹窗/权限框**，
     返回 `{mode:"all", hasAccess:false}`（当前值 + 未授权）
   - 调 `perm.open{what:"dnd"}` → 跳到"勿扰访问"页 → 用户手动开
   - 回到 App 再调 `perm.status.dnd` → `true`；再 `notification.dnd{mode:"none"}` →
     `{mode:"none", hasAccess:true}`，系统真的进入勿扰
   - 用 `adb logcat | grep -i "permission"` 确认全程**没有** `requestPermissions` 的痕迹
7. **回归**：`perm.status` 多了 `dnd` 字段，前 4 个字段行为不变

**⑩ contacts.\*（5 个）**

1. **未授权时的铁律验证（先做这条）**：
   - 新装/撤销通讯录权限 → `perm.status.contacts == false`
   - 依次调 5 个方法：**屏幕上不应出现任何权限弹窗**，全部返回 `null`，
     `create`/`update` 也不应留下任何联系人（它们直接 `null`，没有写路径）
   - `adb logcat | grep -i "permission"` 全程无 `requestPermissions`
2. `perm.open{what:"contacts"}` → 应用详情页 → 权限 → 应能看到**通讯录**这一项
   （看不到 = manifest 没声明，不是跳转坏了）→ 手动允许
3. `perm.status.contacts` 变 `true`，再调 `contacts.list{limit:5}`：
   返回 5 条以内、每条含 `id/name/phones/emails`；与系统通讯录 App 前几条一致
4. **只读字段验证**：找一个有"备注/地址/生日/单位"的联系人，`contacts.get` 它的 id →
   返回值里**只有 `id/name/phones/emails`**，多一个字段都是 bug
5. `contacts.search{query:"张"}` → 只返回名字含"张"的人；`query:""` → `null`（不是全量）；
   `query:"138"`（号码）→ 大概率 `null` —— 这是**已知限制**（只按名字搜），不是 bug
6. `contacts.list{limit:1000}` → 实际最多 200 条（上限）；`offset:5` 与 `limit:5` 的结果
   与第一次的第 6–10 条一致（分页稳定）
7. `contacts.create{name:"DSH 测试", phones:["13900000001"], emails:["t@example.com"]}`
   → `created:true`，系统通讯录里能查到这个人、号码与邮箱都在
8. `contacts.update{id:<上一步 id>, name:"DSH 测试2", phones:["13900000002"]}`
   → `updated:true`；名字变了、号码**被替换**（旧号码消失）——这是"整体替换"语义，已写进 README
9. `contacts.update{id:"999999999"}`（不存在的 id）→ `{updated:false}`，
   **且系统通讯录里没有新增任何联系人**（不许把"改"变成"加"）
10. `contacts.create{name:""}` → `{id:null, created:false}`，无新增
11. **不落盘验证**：调完 list/search 后，`app` 私有目录里**没有**新增含联系人名字的文件；
    检查 `today.sqlite`（如果有）里 `today_signal` 也不该出现联系人明文
12. **截断验证**：找一个有 5 个以上号码的联系人 →
    `contacts.list` 里他的 `phones` **最多 3 条**，但 `contacts.get{id}` 返回**全部**；
    邮箱多的同理（`list` 最多 2 条、`get` 全量）
13. **`create` 降级验证**：在一台"通讯录拒绝无账户联系人"的 ROM 上 →
    `contacts.create` 返回 `{id:null, created:false, reason:"account_required"}`（不崩）；
    按 README 的说明在系统通讯录里手动建一个本地联系人后，再 `create` 应该成功

**⑪ apps.\*（4 个）**

1. `apps.foreground{}`：切到微信 → 立刻调 → `pkg` 应是 `com.tencent.mm`，`sinceMs` 接近切换那一刻；
   回到桌面 → 调 → 应是桌面包名（不是微信）；静置 10 分钟以上再调 → `null`
2. `apps.last_used{pkg:"com.tencent.mm"}`：与"设置 → 数字健康 → 微信 → 最近使用"接近；
   挑一个**从没打开过**的系统应用 → `null`（不是 0）
3. `apps.app_timeline{今天0点, 现在}`：每个包的 `sessions` 段数与"数字健康"里的使用次数接近；
   各包 `ms` 之和与 `usage.range{同窗口}` 的 `totalForegroundMs` 量级一致
4. **窗口上限**：`apps.app_timeline{7天前, 现在}` → `null`（超过 24h）；
   `apps.screen_time{fromMs >= toMs}` → `null`（非法窗口），**且不崩**
5. **`screen_time` 语义验证（关键）**：锁屏放着 10 分钟 → `apps.screen_time` 的 `screenOnMs`
   应**不增加**；亮屏停在桌面 10 分钟（不打开任何 app）→ `screenOnMs` 增加约 10 分钟，
   而同一窗口 `usage.range` 的 `totalForegroundMs` 增加很少 —— 这就是"两者不等价"的实证
6. **`supported` 判断**：正常机 → `supported:true`。
   想验"ROM 不支持"的样子，用一个跨整夜（含熄屏）的窗口跑：全程无 `SCREEN_*` → `supported:false`
7. 无权限（撤销使用情况访问）→ 4 个方法**全部 `null`**、无弹窗

**⑫ media.\*（6 个，动作类重点）**

1. **没有任何媒体 App 在播时（最重要的一条）**：关掉所有音乐/播客，确保通知栏没有媒体控件 →
   依次调 `play` / `pause` / `next` / `previous` / `seek{1000}` →
   全部返回 `{ok:false, reason:"no_session"}`，**不崩、不弹窗、不把任何 App 唤起**
2. **撤销通知使用权后**：`now_playing` → `null`；5 个动作 → `{ok:false, reason:"security"}`
   （与 `perm.status.notification == false` 对得上）
3. 打开音乐 App 播一首 → `now_playing`：`pkg` 是那个 App、`title`/`artist` 与界面一致、
   `durationMs` 与进度条总长一致、`playing:true`、`canSeek` 与"App 内能否拖动进度"一致
4. **`positionMs` 推进验证**：间隔 5 秒调两次 `now_playing` → `positionMs` 增量应约 5000（±500）；
   然后 `pause` 再调两次（间隔 5 秒）→ `positionMs` **完全不变**
   （如果 pause 后还在涨，说明 `STATE_PLAYING` 判断写错了）
5. **`seek` 越界**：`seek{positionMs: durationMs + 60000}` → `unsupported`；
   `seek{positionMs: -1}` → `unsupported`；都不崩
6. **不能 seek 的内容**：播直播/电台（`canSeek:false`）→ `seek` → `unsupported`
7. **不支持的动作**：找只支持 play/pause 的 App → `next` / `previous` → `unsupported`（不崩）
8. **多个会话**：音乐 + 播客同时活跃 → 正在播的那个被选中；暂停音乐 → `now_playing`
   应切到播客（`isActive`）；两个都暂停 → 仍是"isActive 的第一个"，不是 `null`
9. **不重试验证**：`media.next` 只调**一次** → 播放列表只前进**一首**（前进两首就是重试了）
10. **`now_playing` 的 `positionMs` 上限**：进度条拖到结尾播放 → 估算值不应超过 `durationMs`

**⑬ artifact.html（安全相关排在最前）**

1. 传 `<div>hi</div><script>alert(1)</script>` → 返回**不为 `null`**，但落盘文件里
   **搜不到 `script`**（`grep -i script <filesDir>/artifacts/*.html`）
2. 传 `<img src="http://evil.example/x.png">` → 文件里**搜不到 `evil.example`**（src 被剥）
3. 传 `<img src="data:image/png;base64,iVBORw0KGgo=">` → **保留**（内联图放行）
4. 传约 600 KB 的 HTML → 返回 `null`，磁盘上**没有新文件**
5. 同一段 HTML 传两次 → 两次 `id` **相同**，磁盘上只有**一份**（幂等）
6. 传 `<a href="javascript:alert(1)">x</a>` → 文件里搜不到 `javascript:`
7. 传 `<div onclick="alert(1)">x</div>` → 文件里搜不到 `onclick`
8. 传 `<style>@import url(http://evil.example/x.css); body{background:url(http://evil.example/y.png)}</style>`
   → 文件里搜不到 `evil.example`，`@import` 消失
9. 传 `<iframe src="http://evil.example">内容</iframe>` → 连**内容一起**消失
10. 传畸形 `<scr<script>ipt>alert(1)</script>` → **不崩**，文件里搜不到 `script`
11. `maxWidthDp: 480` → 文件里出现 `max-width:480px`
12. **50 个配额**：连续生成 51 个不同内容（改一个字即可）→ 目录里始终 ≤ 50 个，最旧的被删
13. 用 WebView 打开返回的 `path` → 早报样式正常、**不发起任何网络请求**
    （`adb shell dumpsys netstats` 或抓包确认）
14. **CSP 是最后一道**：手工构造一份 `style` 里带 `background:url(http://evil.example/x.png)` 的 HTML
    （扫描器会把它替换成 `url("")`，但这里要验 CSP 本身）→ 打开后
    `logcat | grep -i "Content Security Policy"` 应出现**拦截日志**，且**没有**对外请求。
    若这里能发出请求，说明 CSP 没注入成功（检查 `decorate()` 有没有把 meta 插到 `<head>` 之后）
15. 打开返回的文件，`view-source` / `cat` 出来的**第一行**应是
    `<meta charset="utf-8"><meta http-equiv="Content-Security-Policy" ...>`

## 编译期发现（真实编译错误与修法）

这一节是**真机编译暴露出来的错**，不是推测。`check_kotlin.py` 一开始全绿却没抓到 ——
因为它只查括号平衡，查不了"注释闭没闭合""类型对不对"。每条都写清**为什么会错**，
下一个人别再踩。

| # | 位置 | 报错 | 为什么 | 怎么改 |
|---|---|---|---|---|
| A | `ArtifactWriter.kt:472` | `Syntax error: Unclosed comment` | **Kotlin 的块注释可以嵌套**。我在 KDoc 正文里写了 `data:image/*`，那个 `/*` 被词法器当成"又开了一层注释"，后面的 `*/` 只关内层，一路吃到 EOF | 注释里不写 `/*` 序列，改成 `data:image/…`（3 处）。**连带** `TodayPlugin.kt:322 Unresolved reference 'ArtifactWriter'` 一起消除 —— 整类被注释吃掉了 |
| B | `AlarmReader.kt:3` | `Unresolved reference 'AlarmClockInfo'` | `AlarmClockInfo` 是 **`AlarmManager` 的嵌套类**，不是 `android.app` 顶层类 | `import android.app.AlarmManager.AlarmClockInfo`（并保留 `import android.app.AlarmManager`） |
| C1 | `ContactsReader.kt:67/133` | `Return type mismatch: expected 'List<...>?', actual 'Unit?'` | `try` 块的最后一句是 `decorate(...)`，而它返回 `Unit` | 在 `decorate(...)` 之后补一行 `rows`，让 `try` 块的值是列表 |
| C2 | `ContactsReader.kt:256/267` | `Type argument inferred to intersection ['Comparable<*>' & 'Serializable']` | `arrayOf(rawId, Phone.CONTENT_ITEM_TYPE)` 混了 `Long` 和 `String`，推断出交叉类型；`withSelection` 要 `Array<String>` | `arrayOf(rawId.toString(), ...)` |
| C3 | `ContactsReader.kt:337/338` | `No 'set' operator method providing array access` | `row["phones"] = ...` 对 `Map`（只读接口）赋值；`rowOf` 的返回类型写成了 `Map`，`rows` 是 `ArrayList<Map<...>>` | 三处改成 `MutableMap`：`rowOf` 返回类型、`rows` 的元素类型、`decorate` 的参数类型（`List<MutableMap<...>>`）。`MutableMap` 是 `Map` 的子类型，返回值传给 `List<Map>` 仍然成立（`List` 协变） |
| D | `DeviceReader.kt:316` | `actual type is 'String', but 'Intent' was expected` | `MediaStore.ACTION_IMAGE_CAPTURE` 是 **String 常量**，不是 Intent | `Intent(MediaStore.ACTION_IMAGE_CAPTURE)` |
| E1 | `TodayPermissions.kt:119/121/214` | `Unresolved reference 'PackageManager'` / `'Log'` / `'TAG'` | 少了 `import android.content.pm.PackageManager`、`import android.util.Log`，`TAG` 从未定义 | 补两个 import + `private const val TAG = "DshTodayPerm"` |
| E2 | `TodayPermissions.kt:175/176` | `Syntax error: Expecting a when-condition` + 连带 `:153 Return type mismatch: expected 'Boolean', actual 'Any'` | `when` 的分支之间**不用逗号**。我把 `"overlay" -> launch(...)` 写成了 `launch(...),`，于是 `else` 不再是合法分支 → `when` 解析失败 → 类型推断成 `Any` → 返回类型不匹配（那条 153 是**连带报错**，不是独立 bug） | 删掉分支末尾那个逗号（`),` → `)`） |

> 经验：**一条语法错误会连带出一串 `Unresolved reference` / `Return type mismatch`。**
> 修的时候先找"语法/注释"这类根因，别急着一个个改类型错 —— 很多会自己消失。

### `check_kotlin.py` 为此补了两项（都做过负向测试）

1. **块注释嵌套平衡**（抓 A）：Kotlin 允许嵌套，所以注释正文里的 `/*` 会让注释失衡。
   检查方式：先把字符串字面量替换成占位（**保留注释**），再按 `/*`/`*/` 计数，
   要求最终深度 0 且最大深度 1。
2. **`when` 分支尾逗号**（抓 E2）：`),` 或 `},` 后面紧跟 `else ->` / `"x" ->` 即报警。
   正则特意要求分支带 `->` —— 否则 `"key" to value` 的 map 尾逗号会被误报（实测踩过一次）。

两项都用临时 fixture 验过：
```
BadComment.kt: 块注释未闭合（最终深度 1）—— 注释正文里是不是写了 `/*`？
BadWhen.kt   : 疑似 when 分支尾逗号（位置 213）—— when 分支之间不用逗号
exit=1
```
真实树仍然 `exit=0`。

### 仍然抓不到的（只能靠编译器）

- 类型正确性（C2 的交叉类型、C3 的只读接口赋值、E1 的缺 import）
- 函数最后一句是不是 `return`（C1）
- `String` 常量当 `Intent` 用（D）
- API level 兼容性

## 未验证（如实标注）

- 本机**没有 Android SDK / Gradle**，**没有编译**。做过的是：包名/目录一致、import 目标存在、
  括号平衡、`DshFlutterEngine.kt` 恰好 +2 行、manifest 权限齐全（脚本核对），
  以及逐处人工核对 Kotlin 类型（`clamp`、`Completer`、companion 反射路径、`const val` 引用、
  `Executor`/`Consumer` 的 SAM 拆分）。
- 真机行为全部未测：`queryEvents` 的事件口径、HC 反射是否命中 1.1.x 的构造签名、
  `getActiveNotifications` 探绑定在国产 ROM 上的行为、
  `getCurrentLocation` / `requestLocationUpdates` 在国产 ROM 上的回调时序、
  `DEVICE`/`locale`/`volume` 在定制 ROM 上的字段差异、`connect-client` 在各 ROM 上的 provider 行为。
- `device.*` 的这一批尤其没底的两处：
  - **`Browser` 的解析**：`ACTION_VIEW` + `MATCH_DEFAULT_ONLY` 在部分国产 ROM 上会返回系统 WebView 壳
    而不是默认浏览器（它们不注册为默认 handler）。`home` / `sms` / `dialer` / `camera` 同理，
    返回 `null` 可能只是"没有默认组件"，不代表读取失败。
  - **`info_update` 的 NetworkCallback**：`registerDefaultNetworkCallback` 的回调线程不在主线程，
    `schedulePush` 里已经把它转成主线程 post，但"未注册成功就 unregister" 在某些 ROM 上会抛
    `IllegalArgumentException` —— 已包在 try-catch 里，但没在真机上验证过。
- `alarm.*` / `notification.*` 的三处没底：
  - **`notification.delete` 的实例来源**：现在读 `NoticeListener.connectedInstance`（`@JvmField`
    静态引用，无反射）。残留风险只剩"服务还没绑上就被调用" → `listenerUnbound`，
    这是正确语义，不是缺陷。
  - **`alarm.create` 的 `uiShown`**：恒 `null` —— 部分 ROM 默默忽略 `EXTRA_SKIP_UI` 直接出界面，
    `startActivity` 的返回值不携带这个信息，代码无法区分。上层只能说"`created:true`
    不代表没弹界面"。
  - **`notification.dnd` 的 `setInterruptionFilter`**：部分 ROM 上调用成功但状态要几秒才生效，
    返回值读的是**调用后立刻**的 `currentInterruptionFilter`，可能仍是旧值 —— 这属于
    "命令发出去了、状态未落定"，不是失败。
- `contacts.*` 的两处没底：
  - **`create` 的 `applyBatch`**：`RawContacts` 的 ACCOUNT_TYPE/ACCOUNT_NAME 全部给 `null`
    （本地联系人）。多数 ROM 接受，但个别厂商通讯录 App 会拒绝"无账户"的 RawContact ——
    表现是 `applyBatch` 抛异常 → 返回 `{created:false}`。真机第一步就要试它。
  - **`update` 的替换语义**：删掉 Phone/Email 行再插入会丢标签（手机/工作），也会让
    "某联系人在其它账户（如 Google）同步过来"的行被本机删除 —— 同步回来的可能又出现，
    造成"改完又变回去"。这是整体替换语义的固有代价，已写进 README。
- `apps.*` 的两处没底：
  - **`apps.foreground` 的多窗口行为**：分屏/悬浮窗下可能有两个包都"没收到 PAUSED"，
    我们取**最后一个 RESUMED** 的包。分屏时用户心里的"当前前台"可能是另一个 ——
    这是 `queryEvents` 给不出消歧信息的固有限制。
  - **`apps.screen_time` 的 `supported`**：见 README 那节的局限（窗口内没有任何 `SCREEN_*`
    事件时，"ROM 不支持"与"一直亮着"无法区分）。
- `media.*` 的三处没底：
  - **`positionMs` 的估算**：公式里用的是 `SystemClock.elapsedRealtime()` 基数（`lastPositionUpdateTime`
    就是这个基数）。若某个 App 的 `playbackSpeed` 报了 0（部分播客在 1x 时也报 0），推进量会是 0，
    进度条看起来"不走"——那时只能靠下次状态更新修正。
  - **`getActiveSessions` 的返回顺序**：多个 `isActive` 会话时取第一个，系统不保证顺序稳定。
  - **`actions` 位掩码的可信度**：极少数 App 声明了 `ACTION_SKIP_TO_NEXT` 但内部直接忽略 ——
    我们会返回 `{ok:true}`，但用户看到的是"什么都没发生"。这不是我们能检测的。
- `artifact.html` 的两处没底：
  - **sanitize 只能证明规则集对样例有效，不能证明实现正确**：本机跑不了 Kotlin，
    所以用 Python 复刻了同一套规则在恶意样例上验证（`<script>`/`javascript:`/`on*=`/`iframe`/
    畸形标签都命中；正常早报 HTML 不误伤），并因此**发现并修掉一个真 bug**：
    `\son*/<img src>` 那条负向 lookahead 正则因引号可选而可被绕过（`"data:image/` 不以
    `data:image/` 开头），已改成逐 `<img>` 标签取值比较。但"Kotlin 实现与规则一致"仍需真机。
  - **CSS 的外部 `url()` 不在兜底复检覆盖内**（替代产物本身是 `url("")`，加进复检会自伤）。
    这条缺口只能靠真机验收第 8 条（含外部 url 的 style 用例）兜住。
- **健康通道现在没有"够不着"的风险了**：反射版最没把握的 `buildRequest`（猜构造器参数）已随反射
  一起删除。剩下的真实风险是"权限/数据有没有"——那是真机第 ④ 步要验的，不是代码猜测。
- 最没把握的一处：**`notification.delete` 的实例来源**（`NoticeListener.connectedInstance`）——
  它决定能不能删通知，失败时"不崩但永远删不掉"；真机第 ⑨.5 步第一次就跑它。
- 次没把握：**`LocationReader.requestFix` 的低版本路径**（见上一条）。
- 次没把握：**`LocationReader.requestFix` 的低版本路径** —— `requestLocationUpdates(0L, 0f)`
  在部分 ROM 上可能被节流（尤其熄屏时），表现为总是 `null` 而不是报错。高版本（API 30+）
  走 `getCurrentLocation` 更可靠；若真机上低版本机型总失败，优先怀疑这条。
