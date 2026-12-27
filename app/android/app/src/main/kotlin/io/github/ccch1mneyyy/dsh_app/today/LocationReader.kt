package io.github.ccch1mneyyy.dsh_app.today

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.location.Location
import android.location.LocationManager
import android.os.Build
import android.util.Log

/**
 * `location.last { maxAgeMs }` → `Map?`。
 *
 * ```json
 * { "lat": 39.9042, "lon": 116.4074, "accuracyM": 28.0, "atMs": 1796000000000, "source": "cache" }
 * ```
 *
 * **只读系统缓存，没有 fix 路径。** `source` 恒为 `"cache"`。
 * 拿不到就返回 `null`（无权限 / 系统定位关闭 / 缓存为空 / 缓存太旧 / `maxAgeMs <= 0`）。
 * **绝不返回 `(0,0)`** —— 赤道与本初子午线的交点是真实存在的点。
 *
 * ── 为什么删掉了 fix 路径（这是审计后的决定，不是偷懒）──
 * 1. `AndroidManifest.xml` 只声明了 `ACCESS_COARSE_LOCATION`，**没有** `ACCESS_FINE_LOCATION`。
 *    所以 `GPS_PROVIDER` 在这台机器上**永远不可用** —— 用户连授权入口都没有。
 *    之前的实现把 GPS 排进候选、每次尝试都抛 `SecurityException` 再落到下一个，
 *    白白拖长调用（用户感知是"定位很慢"）。
 * 2. 低版本（< API 30）的 `requestLocationUpdates(0L, 0f, listener, mainLooper)` 会被系统节流，
 *    而且回调挂在**主线程 Looper**（主线程忙就丢 fix）——审计判定"低版本必失败"是预期结果。
 * 3. 我们的场景是"在哪座城市"。`network` 的缓存对城市级判断完全够用，而且零耗电、零等待。
 *
 * 如果将来真的需要精确定位，正确做法是：manifest 加 `ACCESS_FINE_LOCATION`、
 * 把 `gps` 加回候选、并恢复 fix 路径（同时接受用户多授一个权限）。**现在不做。**
 *
 * ── 候选 provider ──
 * `network` → `fused`（仅 API 31+ 有这个 provider）。**不含 `gps`**（理由见上）。
 * 多个缓存命中时取 `time` 最新的那条。
 *
 * 所需权限（manifest 已有，本文件**不申请**）：
 * `android.permission.ACCESS_COARSE_LOCATION`（`ACCESS_FINE_LOCATION` 若被授予也认，
 * 但本构建没声明它，见上）。
 *
 * 线程：`getLastKnownLocation` 是轻量 IPC，仍在 TodayPlugin 的 io 执行器上跑。
 */
internal object LocationReader {

    private const val TAG = "DshTodayLocation"

    /** 默认接受 10 分钟内的缓存位置。 */
    const val DEFAULT_MAX_AGE_MS = 600_000L

    /**
     * 读一次缓存位置。[maxAgeMs] 必须 > 0 —— 本模块没有 fix 路径，所以"只接受现取"
     * 这个诉求无法满足，直接返回 `null`（而不是悄悄放宽成读缓存）。
     */
    fun last(context: Context, maxAgeMs: Long = DEFAULT_MAX_AGE_MS): Map<String, Any?>? {
        if (!hasLocationPermission(context)) return null
        val manager = context.getSystemService(LocationManager::class.java) ?: return null
        if (!locationEnabled(manager)) return null
        if (maxAgeMs <= 0) return null

        val now = System.currentTimeMillis()
        val fresh = candidateProviders(manager)
            .mapNotNull { provider -> lastKnown(manager, provider) }
            .filter { it.time > 0 && now - it.time <= maxAgeMs }
            .maxByOrNull { it.time }
            ?: return null
        return linkedMapOf(
            "lat" to fresh.latitude,
            "lon" to fresh.longitude,
            "accuracyM" to fresh.accuracy.toDouble(),
            "atMs" to fresh.time,
            "source" to "cache",
        )
    }

    // ── 权限与开关 ──────────────────────────────────────────────────────────

    /**
     * COARSE 就够；FINE 若被授予也认（现在 manifest 只声明了 COARSE）。
     * 不检查 FINE 为必要条件 —— 那会让本模块在这台机器上永远返回 null。
     */
    private fun hasLocationPermission(context: Context): Boolean = try {
        context.checkSelfPermission(Manifest.permission.ACCESS_COARSE_LOCATION) ==
            PackageManager.PERMISSION_GRANTED ||
            context.checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) ==
            PackageManager.PERMISSION_GRANTED
    } catch (_: Exception) {
        false
    }

    /** 与 AndroidBackgroundResources.enabledInSystem 同一套判定（API 28+ 用 isLocationEnabled）。 */
    private fun locationEnabled(manager: LocationManager): Boolean = try {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            manager.isLocationEnabled
        } else {
            manager.getProviders(true).any { it != LocationManager.PASSIVE_PROVIDER }
        }
    } catch (_: Exception) {
        false
    }

    /**
     * `network` → `fused`（API 31+）。**不含 gps**：manifest 没有 FINE，GPS 永远拿不到，
     * 放进来只会每次抛 `SecurityException` 白拖时间。
     * 只取当前启用中的 provider（`getProviders(true)`）。
     */
    private fun candidateProviders(manager: LocationManager): List<String> {
        val enabled = try {
            manager.getProviders(true)
        } catch (_: Exception) {
            return emptyList()
        }
        val out = ArrayList<String>(2)
        if (LocationManager.NETWORK_PROVIDER in enabled) out += LocationManager.NETWORK_PROVIDER
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            LocationManager.FUSED_PROVIDER in enabled
        ) {
            out += LocationManager.FUSED_PROVIDER
        }
        return out
    }

    private fun lastKnown(manager: LocationManager, provider: String): Location? = try {
        manager.getLastKnownLocation(provider)
    } catch (_: Exception) {
        // provider 未就绪 / 权限不足：不是崩溃理由。
        Log.d(TAG, "no cached fix for $provider")
        null
    }
}
