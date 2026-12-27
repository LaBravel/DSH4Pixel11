package io.github.ccch1mneyyy.dsh_app.today

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.media.AudioManager
import android.net.ConnectivityManager
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.time.LocalDate
import java.time.ZoneId
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean

/**
 * `dsh/today` 的 Kotlin 端：采集通道。
 *
 * ── MethodChannel `dsh/today` ──
 * 设计协议（design/06-today-channel-protocol.md，6 个方法，形状不许改）：
 *   perm.status    → { usage: Bool, notification: Bool, health: Bool, healthSdk: Int }
 *   perm.open      { what } → Bool
 *   usage.range    { fromMs, toMs } → List<Map>?   （null = 无权限）
 *   health.range   { fromMs, toMs } → Map?         （null = 无权限/不可用）
 *   notices.since  { sinceMs } → Map?              （null = 未授权）
 *   location.last  { maxAgeMs } → Map?             （null = 无权限/超时）
 *
 * 设备状态（Today 的 `device.*`，13 个；数据形状见 today/README.md 的表）：
 *   device.battery / screen_on / locale / manufacturer / font_scale / volume /
 *   ringer_mode / network_state / headphones / vibrate / default_apps / info /
 *   device.info_update（能力声明，真正的事件走 EventChannel）
 *
 * ── EventChannel `dsh/today/events` ──
 * 只在 Dart 侧订阅时注册广播/网络回调；取消订阅立刻注销（见 [startWatch]/[stopWatch]）。
 * 事件 payload = [DeviceReader.info] 的 `full=false` 形态（动态字段）+ `atMs`。
 *
 * 三条协议硬规则：
 *   1. **一律不抛异常**，拿不到返回 null；null 与空集语义不同。
 *   2. **不阻塞主线程**：所有采集在 [io] 执行器上跑，结果回主线程 success。
 *   3. **result 只回调一次**：见 [async] 的结构（一次 post，异常吞成 null）。
 *
 * 与协议的既有差异（README 有完整说明）：
 *   - 协议说跑在 Dispatchers.IO；本仓库**没有 kotlinx-coroutines 依赖**（全仓 0 处引用，
 *     32 处用 ExecutorService），所以用 Executors.newSingleThreadExecutor，等价且不引新依赖。
 *   - notices.since 的 count 是**日粒度**：NoticeStatistics 只有按日计数（companion/ 本轮禁改），
 *     并且 samples.title 拿不到通知正文，这里给**应用名**。
 *
 * 所需 Android 权限：见 TodayPermissions 头注释。device.* 全部免权限
 * （只有 network_state 用 ACCESS_NETWORK_STATE，normal 级、manifest 已有）。
 * 本文件不申请权限，只读现状。
 */
class TodayPlugin : FlutterPlugin, MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    private var methods: MethodChannel? = null
    private var events: EventChannel? = null
    private var context: Context? = null
    private val main = Handler(Looper.getMainLooper())
    private val io: ExecutorService = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "dsh-today").apply { isDaemon = true }
    }

    // ── device.info_update 的推送状态（lazy：只有订阅后才注册） ──
    //
    // **引用计数，不是单个 sink**：审计指出单变量在"多个订阅者"时会互相踩 ——
    // 第二个 onListen 覆盖第一个（第一个静默断流），任一 onCancel 又把另一个也停掉。
    // EventChannel.StreamHandler 的 onCancel 不携带 sink 标识，所以这里用
    // 列表 + 计数：推送发给全部，取消时按 LIFO 摘掉一个，计数归零才真正 stopWatch。
    private val sinks = CopyOnWriteArrayList<EventChannel.EventSink>()
    private var listenCount = 0
    private var receiverRegistered = false
    private var networkCallbackRegistered = false
    private val pushPending = AtomicBoolean(false)
    private val networkWatcher = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: android.net.Network) = schedulePush()
        override fun onLost(network: android.net.Network) = schedulePush()
        override fun onCapabilitiesChanged(
            network: android.net.Network,
            capabilities: android.net.NetworkCapabilities,
        ) = schedulePush()
    }
    private val watchReceiver = object : BroadcastReceiver() {
        override fun onReceive(receiverContext: Context?, intent: Intent?) = schedulePush()
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        methods = MethodChannel(binding.binaryMessenger, CHANNEL).also {
            it.setMethodCallHandler(this)
        }
        events = EventChannel(binding.binaryMessenger, EVENTS).also {
            it.setStreamHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        stopWatch()
        sinks.clear()
        listenCount = 0
        events?.setStreamHandler(null)
        events = null
        methods?.setMethodCallHandler(null)
        methods = null
        context = null
        io.shutdown()
    }

    // ── EventChannel：lazy 订阅 ──────────────────────────────────────────────

    override fun onListen(arguments: Any?, eventsSink: EventChannel.EventSink) {
        listenCount++
        sinks.addIfAbsent(eventsSink)
        startWatch()
        // 订阅后立刻给一帧当前状态，Dart 侧不必再调一次 device.info。
        schedulePush()
    }

    override fun onCancel(arguments: Any?) {
        listenCount = (listenCount - 1).coerceAtLeast(0)
        // onCancel 不带 sink 标识：按 LIFO 摘掉一个（Flutter 的 listen/cancel 是成对的）。
        if (sinks.isNotEmpty()) sinks.removeAt(sinks.size - 1)
        if (sinks.isEmpty()) stopWatch()
    }

    /** 只有订阅了才注册；四个广播 + 一个网络回调，全部免权限。 */
    private fun startWatch() {
        val app = context ?: return
        if (!receiverRegistered) {
            try {
                // targetSdk 28：两参数 registerReceiver 即可，不需要 exported flag，
                // 也不需要 manifest <receiver>（动态注册）。
                app.registerReceiver(watchReceiver, IntentFilter().apply {
                    addAction(Intent.ACTION_BATTERY_CHANGED)
                    addAction(Intent.ACTION_SCREEN_ON)
                    addAction(Intent.ACTION_SCREEN_OFF)
                    addAction(Intent.ACTION_CONFIGURATION_CHANGED)
                    addAction(AudioManager.RINGER_MODE_CHANGED_ACTION)
                    addAction(Intent.ACTION_HEADSET_PLUG)
                })
                receiverRegistered = true
            } catch (e: Exception) {
                Log.w(TAG, "watch receiver register failed: " + e.javaClass.simpleName)
            }
        }
        if (!networkCallbackRegistered) {
            try {
                val manager = app.getSystemService(ConnectivityManager::class.java)
                manager?.registerDefaultNetworkCallback(networkWatcher)
                networkCallbackRegistered = manager != null
            } catch (e: Exception) {
                Log.w(TAG, "network callback register failed: " + e.javaClass.simpleName)
            }
        }
    }

    private fun stopWatch() {
        val app = context
        if (receiverRegistered) {
            receiverRegistered = false
            try {
                app?.unregisterReceiver(watchReceiver)
            } catch (_: Exception) {
                // 已注销或进程正在退出。
            }
        }
        if (networkCallbackRegistered) {
            networkCallbackRegistered = false
            try {
                app?.getSystemService(ConnectivityManager::class.java)
                    ?.unregisterNetworkCallback(networkWatcher)
            } catch (_: Exception) {
                // 同上。
            }
        }
    }

    /**
     * 合并推送：把一连串广播（电量变化常常连着来）压成一次。
     * 只在主线程排一次延迟任务，[pushPending] 保证不堆积。
     */
    private fun schedulePush() {
        if (sinks.isEmpty()) return
        if (!pushPending.compareAndSet(false, true)) return
        main.postDelayed({
            pushPending.set(false)
            val app = context
            val targets = sinks.toList()
            if (app == null || targets.isEmpty()) return@postDelayed
            io.execute {
                val payload = try {
                    DeviceReader.info(app, full = false)
                } catch (e: Throwable) {
                    Log.w(TAG, "info push failed: " + e.javaClass.simpleName)
                    null
                }
                if (payload == null) return@execute
                main.post {
                    // 发给每一个订阅者；某个已失效的 sink 单独摘掉，不影响其它人。
                    for (target in targets) {
                        try {
                            target.success(payload)
                        } catch (_: Throwable) {
                            sinks.remove(target)
                            listenCount = (listenCount - 1).coerceAtLeast(0)
                        }
                    }
                    if (sinks.isEmpty()) stopWatch()
                }
            }
        }, PUSH_DELAY_MS)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val app = context
        if (app == null) {
            // 插件已 detach：按协议给"拿不到"，不 error（Dart 侧会把 error 当异常）。
            result.success(null)
            return
        }
        val args = (call.arguments as? Map<*, *>) ?: emptyMap<Any?, Any?>()
        when (call.method) {
            "perm.status" -> async(result) { TodayPermissions.status(app) }
            "perm.open" -> async(result) { TodayPermissions.open(app, args["what"] as? String) }
            "usage.range" -> async(result) { usageRange(app, args) }
            "health.range" -> async(result) { healthRange(app, args) }
            "notices.since" -> async(result) { noticesSince(app, args) }
            // 行程：通知留存 + 行程短信（机票/车票/酒店）。
            // 两个都返回 List<Map>?（null = 读不到，例如没给权限），与 notices.since 同一约定。
            "travel.notices" -> async(result) {
                TravelInbox.recent(
                    app,
                    sinceMs = (args["sinceMs"] as? Number)?.toLong() ?: 0L,
                    limit = (args["limit"] as? Number)?.toInt() ?: 200,
                )
            }
            "travel.sms" -> async(result) {
                SmsReader.recent(
                    app,
                    sinceMs = (args["sinceMs"] as? Number)?.toLong() ?: 0L,
                    limit = (args["limit"] as? Number)?.toInt() ?: 200,
                )
            }
            "location.last" -> async(result) { locationLast(app, args) }

            // ── Today 的 device.*（13 个；全部免危险权限，只读） ──
            "device.battery" -> async(result) { DeviceReader.battery(app) }
            "device.screen_on" -> async(result) { DeviceReader.screenOn(app) }
            "device.locale" -> async(result) { DeviceReader.locale(app) }
            "device.manufacturer" -> async(result) { DeviceReader.manufacturer() }
            "device.font_scale" -> async(result) { DeviceReader.fontScale(app) }
            "device.volume" -> async(result) { DeviceReader.volume(app) }
            "device.ringer_mode" -> async(result) { DeviceReader.ringerMode(app) }
            "device.network_state" -> async(result) { DeviceReader.networkState(app) }
            "device.headphones" -> async(result) { DeviceReader.headphones(app) }
            "device.vibrate" -> async(result) { DeviceReader.vibrate(app) }
            "device.default_apps" -> async(result) { DeviceReader.defaultApps(app) }
            "device.info" -> async(result) { DeviceReader.info(app) }
            // 能力声明：真正的事件走 EventChannel `dsh/today/events`（订阅即开始，取消即注销）。
            // 放一个方法是为了让 Dart 侧能探测"这个构建支持主动上报"，不用先订阅再说。
            "device.info_update" -> async(result) {
                linkedMapOf<String, Any?>(
                    "supported" to true,
                    "channel" to EVENTS,
                    "note" to "subscribe to the event channel; polling device.info also works",
                )
            }

            // ── alarm / notification（Today 的 alarm.* 与 notification.*） ──
            "alarm.create" -> async(result) { alarmCreate(app, args) }
            "alarm.nextalarm" -> async(result) { AlarmReader.nextalarm(app) }
            "notification.delete" -> async(result) {
                NotificationControl.delete(args["key"] as? String, args["packageName"] as? String)
            }
            "notification.dnd" -> async(result) {
                NotificationControl.dnd(app, args["mode"] as? String)
            }

            // ── Today 的 contacts.*（5 个；READ/WRITE_CONTACTS 是危险权限，只引导不申请） ──
            "contacts.list" -> async(result) {
                ContactsReader.list(
                    app,
                    (args["limit"] as? Number)?.toInt() ?: ContactsReader.DEFAULT_LIMIT,
                    (args["offset"] as? Number)?.toInt() ?: 0,
                )
            }
            "contacts.get" -> async(result) { ContactsReader.get(app, contactIdArg(args)) }
            "contacts.search" -> async(result) {
                ContactsReader.search(
                    app,
                    args["query"] as? String,
                    (args["limit"] as? Number)?.toInt() ?: ContactsReader.DEFAULT_LIMIT,
                )
            }
            "contacts.create" -> async(result) {
                ContactsReader.create(
                    app,
                    args["name"] as? String,
                    stringsOf(args["phones"]),
                    stringsOf(args["emails"]),
                )
            }
            "contacts.update" -> async(result) {
                ContactsReader.update(
                    app,
                    contactIdArg(args),
                    args["name"] as? String,
                    // 传 null = 不动；传数组 = 整体替换（见 README）。
                    (args["phones"] as? List<*>)?.let { stringsOf(it) },
                    (args["emails"] as? List<*>)?.let { stringsOf(it) },
                )
            }

            // ── Today 的 apps.*（4 个；与 usage.range 同源，都是 UsageStatsManager） ──
            "apps.foreground" -> async(result) { AppsReader.foreground(app) }
            "apps.last_used" -> async(result) { AppsReader.lastUsed(app, args["pkg"] as? String) }
            "apps.app_timeline" -> async(result) { appsTimeline(app, args) }
            "apps.screen_time" -> async(result) { appsScreenTime(app, args) }

            // ── Today 的 media.*（6 个；后 5 个是有副作用的动作，绝不重试） ──
            "media.now_playing" -> async(result) { MediaReader.nowPlaying(app) }
            "media.play" -> async(result) { MediaReader.play(app) }
            "media.pause" -> async(result) { MediaReader.pause(app) }
            "media.next" -> async(result) { MediaReader.next(app) }
            "media.previous" -> async(result) { MediaReader.previous(app) }
            "media.seek" -> async(result) {
                MediaReader.seek(app, (args["positionMs"] as? Number)?.toLong())
            }

            // ── Today 的 artifact.html（唯一接收任意 HTML 的方法；必须先 sanitize 再落盘） ──
            "artifact.html" -> async(result) {
                ArtifactWriter.save(
                    app,
                    args["html"] as? String,
                    args["title"] as? String,
                    (args["maxWidthDp"] as? Number)?.toInt(),
                )
            }
            else -> result.notImplemented()
        }
    }

    /**
     * 采集在工作线程，结果回主线程 —— 且**只 success 一次**：
     * block 只调一次，异常吞成 null（协议：不抛异常），post 只有一处。
     */
    private fun async(result: MethodChannel.Result, block: () -> Any?) {
        io.execute {
            val value = try {
                block()
            } catch (e: Throwable) {
                Log.w(TAG, "today call failed: " + e.javaClass.simpleName)
                null
            }
            main.post {
                try {
                    result.success(value)
                } catch (_: Throwable) {
                    // 引擎已 detach 时 success 会抛 IllegalStateException；吞掉，不二次回调。
                }
            }
        }
    }

    private fun usageRange(context: Context, args: Map<*, *>): List<Map<String, Any?>>? {
        val from = (args["fromMs"] as? Number)?.toLong() ?: return null
        val to = (args["toMs"] as? Number)?.toLong() ?: return null
        return UsageStatsReader.range(context, from, to)
    }

    /**
     * `alarm.create { hour, minute, label?, skipUi? }`。
     * 参数不全或越界 → `{created:false, nextAtMs:null}`（不抛）。
     * `skipUi` 缺省 **true**（静默建，agent 友好）；系统拒绝静默时会自动降级为 false（出系统界面）。
     */
    private fun alarmCreate(context: Context, args: Map<*, *>): Map<String, Any?> {
        val hour = (args["hour"] as? Number)?.toInt()
        val minute = (args["minute"] as? Number)?.toInt()
        if (hour == null || minute == null) {
            return linkedMapOf("created" to false, "nextAtMs" to null)
        }
        return AlarmReader.create(
            context,
            hour = hour,
            minute = minute,
            label = args["label"] as? String,
            skipUi = args["skipUi"] as? Boolean ?: true,
        )
    }

    /**
     * `apps.app_timeline { fromMs, toMs }`。参数不全 → null。
     * 窗口合法性（`toMs > fromMs`、跨度 ≤ 24h）在 [AppsReader.timeline] 里判，非法同样 null。
     */
    private fun appsTimeline(context: Context, args: Map<*, *>): List<Map<String, Any?>>? {
        val from = (args["fromMs"] as? Number)?.toLong() ?: return null
        val to = (args["toMs"] as? Number)?.toLong() ?: return null
        return AppsReader.timeline(context, from, to)
    }

    /** `apps.screen_time { fromMs, toMs }`。同上，非法窗口返回 null。 */
    private fun appsScreenTime(context: Context, args: Map<*, *>): Map<String, Any?>? {
        val from = (args["fromMs"] as? Number)?.toLong() ?: return null
        val to = (args["toMs"] as? Number)?.toLong() ?: return null
        return AppsReader.screenTime(context, from, to)
    }

    private fun healthRange(context: Context, args: Map<*, *>): Map<String, Any?>? {
        val from = (args["fromMs"] as? Number)?.toLong() ?: return null
        val to = (args["toMs"] as? Number)?.toLong() ?: return null
        return HealthReader.range(context, from, to)
    }

    /**
     * `location.last { maxAgeMs }`：按需单次读一次位置。
     * maxAgeMs 缺省 10 分钟；<= 0 表示只接受现取（不走缓存）。
     * 无权限 / 定位关闭 / 超时 → null（绝不返回 (0,0)）。
     */
    private fun locationLast(context: Context, args: Map<*, *>): Map<String, Any?>? {
        val maxAgeMs = (args["maxAgeMs"] as? Number)?.toLong() ?: LocationReader.DEFAULT_MAX_AGE_MS
        return LocationReader.last(context, maxAgeMs)
    }

    /**
     * 复用 NoticeStatistics 的持久化口径（prefs `companion_notice_counts`，键格式
     * `<epochDay>/pkg/<pkg>` = 当日计数、`<epochDay>/last/<pkg>` = 该包当日最后一次 post 时间）。
     * **只读**，不写、不清，不碰 NoticeInbox 的消费语义。
     *
     * 精度限制（协议未规定、这里如实降级）：
     *   - count / byPackage 是**日粒度**：只有"整天都在 sinceMs 之前"才会被排除；
     *   - samples.title 用应用名 —— 通知正文没有落在 prefs 里（隐私口径），
     *     要真标题必须让 NoticeInbox 开只读快照，属于 companion/ 的改动。
     */
    private fun noticesSince(context: Context, args: Map<*, *>): Map<String, Any?>? {
        val sinceMs = (args["sinceMs"] as? Number)?.toLong() ?: return null
        // 只要求"授权"，不要求"已绑定"：notices.since 读的是本地 prefs 里的历史计数，
        // 服务没绑上不影响历史数据。绑定状态影响的是"能不能收到新通知"（见 perm.status）。
        if (!TodayPermissions.notificationAccessGranted(context)) return null

        val prefs = context.getSharedPreferences(NOTICE_COUNTS_PREFS, Context.MODE_PRIVATE)
        val zone = ZoneId.systemDefault()
        val dayMs = 24L * 3600 * 1000
        var count = 0
        val byPackage = HashMap<String, Int>()
        val lastByPackage = HashMap<String, Long>()

        for ((key, value) in prefs.all) {
            val parts = key.split('/')
            if (parts.size != 3) continue
            val day = parts[0].toLongOrNull() ?: continue
            val dayStart = try {
                LocalDate.ofEpochDay(day).atStartOfDay(zone).toInstant().toEpochMilli()
            } catch (_: Exception) {
                continue
            }
            // 这一整天都早于 sinceMs：整天的计数都不算。
            if (dayStart + dayMs <= sinceMs) continue
            val pkg = parts[2]
            when (parts[1]) {
                "pkg" -> if (value is Int && value > 0) {
                    count += value
                    byPackage[pkg] = (byPackage[pkg] ?: 0) + value
                }
                "last" -> if (value is Long && value >= sinceMs) {
                    lastByPackage[pkg] = maxOf(lastByPackage[pkg] ?: Long.MIN_VALUE, value)
                }
            }
        }

        val samples = lastByPackage.entries
            .sortedByDescending { it.value }
            .take(MAX_SAMPLES)
            .map { (pkg, atMs) ->
                linkedMapOf<String, Any?>(
                    "pkg" to pkg,
                    "title" to appLabel(context, pkg),
                    "atMs" to atMs,
                )
            }

        // 有权限但确实没有：空集语义（count=0 + 空数组），不是 null。
        return linkedMapOf(
            "count" to count,
            "byPackage" to byPackage.entries
                .sortedByDescending { it.value }
                .map { linkedMapOf("pkg" to it.key, "count" to it.value) },
            "samples" to samples,
        )
    }

    /**
     * 把 MethodChannel 传来的 List<*> 收敛成 List<String>：丢掉非字符串与空串，
     * 并 trim（用户从别处粘贴的号码常带空格）。
     */
    private fun stringsOf(value: Any?): List<String> =
        if (value is List<*>) {
            value.filterIsInstance<String>().map { it.trim() }.filter { it.isNotEmpty() }
        } else {
            emptyList()
        }

    private fun appLabel(context: Context, pkg: String): String = try {
        val pm = context.packageManager
        val label = pm.getApplicationLabel(pm.getApplicationInfo(pkg, 0)).toString()
        if (label.length > MAX_TITLE_CHARS) label.substring(0, MAX_TITLE_CHARS) else label
    } catch (_: PackageManager.NameNotFoundException) {
        pkg
    } catch (_: Exception) {
        pkg
    }

    companion object {
        /** 与 Dart 侧 MethodChannel 名一致。 */
        const val CHANNEL = "dsh/today"

        /** device.info_update 的事件通道（与 Dart 侧 EventChannel 名一致）。 */
        const val EVENTS = "dsh/today/events"

        private const val TAG = "DshTodayPlugin"
        private const val MAX_SAMPLES = 20
        private const val MAX_TITLE_CHARS = 120

        /** 推送合并窗口：电量变化常连着来，1500ms 内只推最后一帧。 */
        private const val PUSH_DELAY_MS = 1_500L

        /** NoticeStatistics 用的 prefs 名；改这里等于改数据契约。 */
        private const val NOTICE_COUNTS_PREFS = "companion_notice_counts"
    }

    /**
     * contacts.* 的 id 参数在 wire 上可能是 Int/Long，也可能是 String。
     * contacts.list 返回的 _ID 是 Long，Dart 侧原样传回就成 Int；只接受 String
     * 会让 contacts.get 恒返回 null —— 2026-12-02 在 Pixel 11 上实测到。
     */
    private fun contactIdArg(args: Map<out Any?, Any?>): String? =
        (args["id"] as? Number)?.toLong()?.toString() ?: (args["id"] as? String)
}
