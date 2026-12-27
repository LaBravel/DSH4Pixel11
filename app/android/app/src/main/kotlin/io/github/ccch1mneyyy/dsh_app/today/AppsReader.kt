package io.github.ccch1mneyyy.dsh_app.today

import android.app.usage.UsageEvents
import android.app.usage.UsageStatsManager
import android.content.Context
import android.util.Log

/**
 * `apps.foreground` / `apps.last_used` / `apps.app_timeline` / `apps.screen_time`。
 *
 * ```json
 * apps.foreground   {}                        → { pkg, label, sinceMs }            | null
 * apps.last_used    { pkg }                   → { atMs }                            | null
 * apps.app_timeline { fromMs, toMs }          → [{ pkg, label, sessions:[{fromMs,toMs}], truncated }]
 * apps.screen_time  { fromMs, toMs }          → { screenOnMs, sessions, supported }
 * ```
 *
 * 权限：全部只要 `android.permission.PACKAGE_USAGE_STATS`（AppOps，manifest 已有，
 * 引导入口是 `perm.open { what: "usage" }`）。**不需要**新增任何权限。
 * 无权限 → 全部 `null`，不抛、不弹。
 *
 * `null` 的两种原因（同一份形状里不区分，README 写明）：
 *   - 没有使用情况访问权限
 *   - 时间窗非法（`fromMs >= toMs`，或跨度超过各自上限）
 *
 * 线程：`queryEvents` / `queryUsageStats` 是阻塞 IPC，只能在工作线程调用
 * （TodayPlugin 的 io 执行器）。
 */
internal object AppsReader {

    private const val TAG = "DshTodayApps"

    /** foreground 的第一/第二次探测窗口。 */
    private const val FOREGROUND_FAST_MS = 60_000L
    private const val FOREGROUND_SLOW_MS = 10 * 60_000L

    /** last_used 回看多少天：再长的历史 Android 本身也保留不全。 */
    private const val LAST_USED_WINDOW_MS = 7L * 24 * 3600 * 1000

    /**
     * timeline / screen_time 的窗口上限。两者都可能产出嵌套/大量数据，
     * 24h 已经能装下几百个 session，再大 MethodChannel 会吃力。
     */
    private const val MAX_WINDOW_MS = 24L * 3600 * 1000

    /** 每个包最多带多少个 session。 */
    private const val MAX_SESSIONS_PER_PKG = 50

    // ── apps.foreground ─────────────────────────────────────────────────────

    /**
     * 当前前台的包。**不用 `queryUsageStats(INTERVAL_DAILY)`** —— 那是按天聚合的统计，
     * 不是"现在"。这里用 `queryEvents` 倒推：正向扫一遍，记住最后一个 RESUMED、
     * 并在它之后没收到 PAUSED 的那个包。（`UsageStatsManager.getCurrentApp()` 并不存在。）
     */
    fun foreground(context: Context): Map<String, Any?>? {
        if (!TodayPermissions.usageGranted(context)) return null
        val manager = context.getSystemService(UsageStatsManager::class.java) ?: return null
        val now = System.currentTimeMillis()

        findForeground(manager, context, now - FOREGROUND_FAST_MS, now)?.let { return it }
        // 过去 60 秒没切换过 → 放宽到 10 分钟再试一次。
        return findForeground(manager, context, now - FOREGROUND_SLOW_MS, now)
    }

    private fun findForeground(
        manager: UsageStatsManager,
        context: Context,
        fromMs: Long,
        toMs: Long,
    ): Map<String, Any?>? = try {
        val events = manager.queryEvents(fromMs, toMs) ?: return null
        val event = UsageEvents.Event()
        var currentPkg: String? = null
        var sinceMs = 0L
        while (events.hasNextEvent()) {
            events.getNextEvent(event)
            val pkg = event.packageName ?: continue
            // 不排除自身：前台可能就是本 app，过滤掉会让调用方以为"没有前台 app"。
            // 用返回里的 self 标记让上层自己决定要不要排除。
            when (event.eventType) {
                UsageEvents.Event.MOVE_TO_FOREGROUND -> {
                    currentPkg = pkg
                    sinceMs = event.timeStamp
                }
                UsageEvents.Event.MOVE_TO_BACKGROUND -> {
                    // 只有"当前认定的前台"被 pause 才算真的离开；
                    // 别的 app 的 pause 事件（多窗口/后台栈）不该清掉它。
                    if (pkg == currentPkg) currentPkg = null
                }
                else -> Unit
            }
        }
        val pkg = currentPkg ?: return null
        linkedMapOf(
            "pkg" to pkg,
            "label" to UsageStatsReader.label(context, pkg),
            "sinceMs" to sinceMs,
            "self" to (pkg == context.packageName),
        )
    } catch (e: Exception) {
        Log.w(TAG, "foreground failed: " + e.javaClass.simpleName)
        null
    }

    // ── apps.last_used ──────────────────────────────────────────────────────

    /** 该包最近一次被使用的时间。从未使用 / 系统不给 → `null`（不是 0）。 */
    fun lastUsed(context: Context, pkg: String?): Map<String, Any?>? {
        if (!TodayPermissions.usageGranted(context)) return null
        val name = pkg?.trim().orEmpty()
        if (name.isEmpty()) return null
        val manager = context.getSystemService(UsageStatsManager::class.java) ?: return null
        val now = System.currentTimeMillis()
        return try {
            val stats = manager.queryUsageStats(
                UsageStatsManager.INTERVAL_DAILY,
                now - LAST_USED_WINDOW_MS,
                now,
            ) ?: return null
            // 同一个包在多天的桶里都会出现，取最大的 lastTimeUsed。
            val latest = stats
                .asSequence()
                .filter { it.packageName == name }
                .map { it.lastTimeUsed }
                .filter { it > 0 }
                .maxOrNull()
                ?: return null
            linkedMapOf<String, Any?>("atMs" to latest)
        } catch (e: Exception) {
            Log.w(TAG, "lastUsed failed: " + e.javaClass.simpleName)
            null
        }
    }

    // ── apps.app_timeline ───────────────────────────────────────────────────

    /**
     * 按包聚合的前台区间。窗口 ≤ 24h（超出返回 null，由调用方先自己挡）。
     * 区间结束仍未 PAUSED 的按 `toMs` 收尾（与 `usage.range` 同一口径）。
     * 每包最多 [MAX_SESSIONS_PER_PKG] 段，超出截断并在该包上标 `truncated: true`。
     */
    fun timeline(context: Context, fromMs: Long, toMs: Long): List<Map<String, Any?>>? {
        if (!TodayPermissions.usageGranted(context)) return null
        if (toMs <= fromMs || toMs - fromMs > MAX_WINDOW_MS) return null
        val manager = context.getSystemService(UsageStatsManager::class.java) ?: return null

        val sessions = LinkedHashMap<String, MutableList<LongArray>>()
        val open = HashMap<String, Long>()
        try {
            val events = manager.queryEvents(fromMs, toMs) ?: return null
            val event = UsageEvents.Event()
            while (events.hasNextEvent()) {
                events.getNextEvent(event)
                val pkg = event.packageName ?: continue
                if (pkg == context.packageName) continue
                when (event.eventType) {
                    UsageEvents.Event.MOVE_TO_FOREGROUND -> {
                        // 重复 RESUMED 而没有 PAUSED：用最新一次覆盖，丢掉中间的空隙
                        // （那个空隙里它其实不在前台）。
                        open[pkg] = event.timeStamp
                    }
                    UsageEvents.Event.MOVE_TO_BACKGROUND -> {
                        val from = open.remove(pkg) ?: continue
                        if (event.timeStamp > from) {
                            sessions.getOrPut(pkg) { mutableListOf() }.add(longArrayOf(from, event.timeStamp))
                        }
                    }
                    else -> Unit
                }
            }
            // 区间结束时仍在用的：按 toMs 收尾。
            for ((pkg, from) in open) {
                if (toMs > from) {
                    sessions.getOrPut(pkg) { mutableListOf() }.add(longArrayOf(from, toMs))
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "timeline failed: " + e.javaClass.simpleName)
            return null
        }

        // 按总前台时长降序（调用方最想要的就是"哪个用得最多"）。
        return sessions.entries
            .sortedByDescending { entry -> entry.value.sumOf { it[1] - it[0] } }
            .map { (pkg, list) ->
                val truncated = list.size > MAX_SESSIONS_PER_PKG
                val kept = if (truncated) list.take(MAX_SESSIONS_PER_PKG) else list
                linkedMapOf<String, Any?>(
                    "pkg" to pkg,
                    "label" to UsageStatsReader.label(context, pkg),
                    "sessions" to kept.map { longs ->
                        linkedMapOf<String, Any?>("fromMs" to longs[0], "toMs" to longs[1])
                    },
                    "truncated" to truncated,
                )
            }
    }

    // ── apps.screen_time ────────────────────────────────────────────────────

    /**
     * **屏幕亮着的总时长**（含桌面、锁屏前），不是 app 前台时长 —— 两者不等价：
     * 屏幕亮着但没任何 app 在前台时，`usage.range` 记为 0，这里记为有效时间。
     *
     * 数据源只有 `queryEvents` 的 `SCREEN_INTERACTIVE` / `SCREEN_NON_INTERACTIVE`
     * （`UsageStatsManager` 没有"屏幕时长"接口）。
     *
     * `supported`：本次事件流里是否出现过任何一个 `SCREEN_*` 事件。
     * 某些 ROM 完全不上报这两个事件 —— 那时 `screenOnMs` 会是 0，`supported:false`，
     * 这样上层能区分"真的没亮屏"和"这个 ROM 查不到"。注意它的局限：
     * 如果整段时间屏幕一直亮着（事件都落在窗口之前），这里也会是 `supported:false`。
     */
    fun screenTime(context: Context, fromMs: Long, toMs: Long): Map<String, Any?>? {
        if (!TodayPermissions.usageGranted(context)) return null
        if (toMs <= fromMs || toMs - fromMs > MAX_WINDOW_MS) return null
        val manager = context.getSystemService(UsageStatsManager::class.java) ?: return null
        return try {
            val events = manager.queryEvents(fromMs, toMs) ?: return null
            val event = UsageEvents.Event()
            var onSince = 0L
            var interactive = false
            var sessions = 0
            var total = 0L
            var supported = false
            while (events.hasNextEvent()) {
                events.getNextEvent(event)
                when (event.eventType) {
                    UsageEvents.Event.SCREEN_INTERACTIVE -> {
                        supported = true
                        if (!interactive) {
                            interactive = true
                            onSince = event.timeStamp
                            sessions++
                        }
                    }
                    UsageEvents.Event.SCREEN_NON_INTERACTIVE -> {
                        supported = true
                        if (interactive) {
                            interactive = false
                            if (event.timeStamp > onSince) total += event.timeStamp - onSince
                        }
                    }
                    else -> Unit
                }
            }
            // 区间结束时还亮着：按 toMs 收尾。
            if (interactive && toMs > onSince) total += toMs - onSince
            linkedMapOf<String, Any?>(
                "screenOnMs" to total,
                "sessions" to sessions,
                "supported" to supported,
            )
        } catch (e: Exception) {
            Log.w(TAG, "screenTime failed: " + e.javaClass.simpleName)
            null
        }
    }
}
