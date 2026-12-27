package io.github.ccch1mneyyy.dsh_app.today

import android.app.usage.UsageEvents
import android.app.usage.UsageStatsManager
import android.content.Context
import android.content.pm.PackageManager
import android.util.Log

/**
 * `usage.range { fromMs, toMs }` → `List<Map>?`，对应 design/06-today-channel-protocol.md。
 *
 * 返回：[{ "pkg", "label", "ms", "launches" }]，按 ms 降序，最多 50 条，不含 dsh-go 自身。
 * **无权限返回 null**（不是空列表）：空列表会被 Dart 侧读成"用户真的没用手机"。
 *
 * 为什么不用 `queryUsageStats` 的 `totalTimeInForeground`（协议硬要求，也是 Lead 的修正）：
 *   1. 跨天区间会漏算 —— 桶只覆盖自己的边界内的时间；
 *   2. `INTERVAL_DAILY` 的桶边界是本地日，不是调用方要的 [fromMs, toMs)；
 *   3. 同一 app 在多窗口/分屏下的累计口径与事件流不一致。
 * 所以这里用 `queryEvents` 把 RESUMED / PAUSED 配对累加：
 *   - 配对成功 → 计入差值；
 *   - 区间结束时仍未 PAUSED 的 → 按 toMs 收尾（协议要求）；
 *   - 同一包重复 RESUMED 而未 PAUSED（事件丢失/厂商裁剪）→ 用两次 RESUMED 的间隔补计，
 *     宁可略多算也不凭空丢时间。
 *
 * 所需权限：android.permission.PACKAGE_USAGE_STATS（AppOps，用户手动授予）。
 * 失败：无权限 / 系统异常 → null。**不抛异常**。
 *
 * 线程：本函数是阻塞读取（事件可能是数万条），只能在工作线程调用（TodayPlugin 的 io 执行器）。
 */
internal object UsageStatsReader {

    private const val TAG = "DshTodayUsage"
    private const val MAX_ROWS = 50

    /** 与 UsageStats 的保留期一致；超出部分收不到，不报错（协议未规定上限，这里防 payload 过大）。 */
    private const val MAX_SPAN_MS = 31L * 24 * 60 * 60 * 1000

    fun range(context: Context, fromMs: Long, toMs: Long): List<Map<String, Any?>>? {
        if (!TodayPermissions.usageGranted(context)) return null
        if (toMs <= fromMs) return null
        val start = if (toMs - fromMs > MAX_SPAN_MS) toMs - MAX_SPAN_MS else fromMs

        val manager = context.getSystemService(UsageStatsManager::class.java) ?: return null
        return try {
            val events = manager.queryEvents(start, toMs) ?: return emptyList()
            val totals = HashMap<String, Long>(32)
            val launches = HashMap<String, Int>(32)
            val openSince = HashMap<String, Long>(16)
            val event = UsageEvents.Event()
            while (events.hasNextEvent()) {
                events.getNextEvent(event)
                val pkg = event.packageName ?: continue
                if (pkg == context.packageName) continue
                when (event.eventType) {
                    // API 29 的 ACTIVITY_RESUMED / ACTIVITY_PAUSED 与这两个常量同值（1 / 2），
                    // 而 MOVE_* 在 minSdk 26 就存在，所以只用这一对名字。
                    UsageEvents.Event.MOVE_TO_FOREGROUND -> {
                        launches[pkg] = (launches[pkg] ?: 0) + 1
                        val previous = openSince.put(pkg, event.timeStamp)
                        if (previous != null && event.timeStamp > previous) {
                            totals[pkg] = (totals[pkg] ?: 0L) + (event.timeStamp - previous)
                        }
                    }
                    UsageEvents.Event.MOVE_TO_BACKGROUND -> {
                        val since = openSince.remove(pkg) ?: continue
                        if (event.timeStamp > since) {
                            totals[pkg] = (totals[pkg] ?: 0L) + (event.timeStamp - since)
                        }
                    }
                    else -> Unit
                }
            }
            // 区间结束时仍在用的：按 toMs 收尾。
            for ((pkg, since) in openSince) {
                if (toMs > since) totals[pkg] = (totals[pkg] ?: 0L) + (toMs - since)
            }

            totals.entries
                .filter { it.value > 0 }
                .sortedByDescending { it.value }
                .take(MAX_ROWS)
                .map { (pkg, ms) ->
                    linkedMapOf<String, Any?>(
                        "pkg" to pkg,
                        "label" to label(context, pkg),
                        "ms" to ms,
                        "launches" to (launches[pkg] ?: 0),
                    )
                }
        } catch (e: Exception) {
            Log.w(TAG, "usage.range failed: " + e.javaClass.simpleName)
            null
        }
    }

    /** 拿不到就退回包名（卸载过的包、只有 uid 的记录都会走到这里）。apps.* 也复用它。 */
    internal fun label(context: Context, pkg: String): String = try {
        val pm = context.packageManager
        pm.getApplicationLabel(pm.getApplicationInfo(pkg, 0)).toString().ifBlank { pkg }
    } catch (_: PackageManager.NameNotFoundException) {
        pkg
    } catch (_: Exception) {
        pkg
    }
}
