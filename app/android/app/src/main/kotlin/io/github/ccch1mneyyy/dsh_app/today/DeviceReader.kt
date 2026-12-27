package io.github.ccch1mneyyy.dsh_app.today

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.media.AudioManager
import android.media.AudioDeviceInfo
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.BatteryManager
import android.os.Build
import android.os.PowerManager
import android.os.Vibrator
import android.os.VibratorManager
import android.provider.MediaStore
import android.util.Log
import java.util.TimeZone

/**
 * `device.*` 的只读实现（12 个拉取式方法 + 1 个推送式在 [TodayPlugin]）。
 *
 * 对应 Today 的 `device.*` 能力（`design/01-capabilities.md`）。dsh-go 之前一个都没有：
 * `PhonePlugin.kt` 的 50 个方法全是**控制类**（adb/shell/overlay/task/screen/selfcheck），
 * 没有读设备状态的入口。
 *
 * **全部方法都不需要危险权限**：
 *   - `network_state` 需要 `ACCESS_NETWORK_STATE`（normal 级，manifest 已有）
 *   - 其余只用系统服务与 Build/Resources
 *   - `default_apps` 用 `PackageManager.resolveActivity` 查询，不需要 `QUERY_ALL_PACKAGES`
 *     （只解默认组件，不枚举已安装应用）
 *
 * 返回形状见 today/README.md 的「device.* 数据形状」表 —— **那是 Dart 侧的契约**，
 * 改这里必须同步改那张表。
 *
 * 失败一律返回 Map（字段为 null 或兜底值），不抛异常、不返回 null：
 * 这些项"读不到"与"值为 0"是两回事，能返回就返回，读不到的字段给 null。
 * 唯一例外：[battery] 的 `pct` 在拿不到 sticky intent 时给 `-1`（int 型，与 0% 区分）。
 *
 * 线程：同步、轻量（读系统服务 + sticky broadcast），可在工作线程也可在主线程调用；
 * TodayPlugin 统一放 io 执行器。
 */
internal object DeviceReader {

    private const val TAG = "DshTodayDevice"

    // ── battery ─────────────────────────────────────────────────────────────
    /**
     * { pct: Int(-1=未知), charging: Bool, tempC: Double?, health: String? }
     *
     * `EXTRA_TEMPERATURE` 是**摄氏度 × 10 的整数**（协议硬要求，别直接返回那个整数）。
     * health 的映射见 [healthName]。
     */
    fun battery(context: Context): Map<String, Any?> {
        val intent = stickyBattery(context)
        val level = intent?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1
        val scale = intent?.getIntExtra(BatteryManager.EXTRA_SCALE, -1) ?: -1
        val pct = if (level >= 0 && scale > 0) (level * 100) / scale else -1

        val status = intent?.getIntExtra(BatteryManager.EXTRA_STATUS, -1) ?: -1
        val plugged = intent?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: 0
        val charging = status == BatteryManager.BATTERY_STATUS_CHARGING ||
            status == BatteryManager.BATTERY_STATUS_FULL ||
            plugged != 0

        val rawTemp = intent?.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, Int.MIN_VALUE)
            ?: Int.MIN_VALUE
        val tempC = if (rawTemp == Int.MIN_VALUE || rawTemp <= 0) {
            null
        } else {
            // ×10 的整数 → 摄氏度，保留一位小数
            Math.round(rawTemp / 10.0 * 10.0) / 10.0
        }

        val health = intent?.getIntExtra(BatteryManager.EXTRA_HEALTH, -1)?.let { healthName(it) }

        return linkedMapOf(
            "pct" to pct,
            "charging" to charging,
            "tempC" to tempC,
            "health" to health,
        )
    }

    @Suppress("UnspecifiedRegisterReceiverFlag")
    private fun stickyBattery(context: Context): Intent? = try {
        // receiver = null 即"只要 sticky Intent 不要回调"，这是读当前电量最省的做法。
        context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
    } catch (e: Exception) {
        Log.w(TAG, "battery sticky read failed: " + e.javaClass.simpleName)
        null
    }

    private fun healthName(code: Int): String? = when (code) {
        BatteryManager.BATTERY_HEALTH_GOOD -> "good"
        BatteryManager.BATTERY_HEALTH_OVERHEAT -> "overheat"
        BatteryManager.BATTERY_HEALTH_DEAD -> "dead"
        BatteryManager.BATTERY_HEALTH_OVER_VOLTAGE -> "over_voltage"
        BatteryManager.BATTERY_HEALTH_COLD -> "cold"
        BatteryManager.BATTERY_HEALTH_UNSPECIFIED_FAILURE -> "failure"
        BatteryManager.BATTERY_HEALTH_UNKNOWN -> null
        else -> null
    }

    // ── screen_on ───────────────────────────────────────────────────────────
    /** { on: Bool }。`isInteractive` 比 `isScreenOn` 更准（含 doze 的语义）。 */
    fun screenOn(context: Context): Map<String, Any?> = linkedMapOf(
        "on" to try {
            (context.getSystemService(PowerManager::class.java))?.isInteractive == true
        } catch (_: Exception) {
            false
        },
    )

    // ── locale ──────────────────────────────────────────────────────────────
    /** { language, country: String?, tzOffsetMin: Int, tzId: String }。 */
    @Suppress("DEPRECATION")
    fun locale(context: Context): Map<String, Any?> {
        val configuration: Configuration = context.resources.configuration
        val primary = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            if (configuration.locales.isEmpty) null else configuration.locales.get(0)
        } else {
            configuration.locale
        }
        val zone = TimeZone.getDefault()
        return linkedMapOf(
            "language" to (primary?.language ?: ""),
            "country" to primary?.country?.takeIf { it.isNotEmpty() },
            // 当前时刻的偏移（含夏令时），分钟；东八区 = 480
            "tzOffsetMin" to zone.getOffset(System.currentTimeMillis()) / 60_000,
            "tzId" to zone.id,
        )
    }

    // ── manufacturer ────────────────────────────────────────────────────────
    /** { manufacturer, model, brand, device }。Build 字段，不需要 Context。 */
    fun manufacturer(): Map<String, Any?> = linkedMapOf(
        "manufacturer" to Build.MANUFACTURER.orEmpty(),
        "model" to Build.MODEL.orEmpty(),
        "brand" to Build.BRAND.orEmpty(),
        "device" to Build.DEVICE.orEmpty(),
    )

    // ── font_scale ──────────────────────────────────────────────────────────
    /** { scale: Double }（1.0 = 系统默认）。 */
    fun fontScale(context: Context): Map<String, Any?> = linkedMapOf(
        "scale" to context.resources.configuration.fontScale.toDouble(),
    )

    // ── volume ──────────────────────────────────────────────────────────────
    /**
     * { media, ring, notify, max, muted }。
     * `max` 是**共用上限**（取 STREAM_MUSIC 的 max —— 各流的 max 在实际设备上一致，
     * 用三个 max 会让 Dart 侧多存三个可能互相矛盾的数）。
     * `muted` = 媒体流被静音 **或** 铃声处于静音模式。
     */
    fun volume(context: Context): Map<String, Any?> {
        val audio = context.getSystemService(AudioManager::class.java)
            ?: return linkedMapOf(
                "media" to 0, "ring" to 0, "notify" to 0, "max" to 0, "muted" to true,
            )
        return try {
            val media = audio.getStreamVolume(AudioManager.STREAM_MUSIC)
            val ring = audio.getStreamVolume(AudioManager.STREAM_RING)
            val notify = audio.getStreamVolume(AudioManager.STREAM_NOTIFICATION)
            val max = audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
            val muted = audio.isStreamMute(AudioManager.STREAM_MUSIC) ||
                audio.ringerMode == AudioManager.RINGER_MODE_SILENT
            linkedMapOf(
                "media" to media,
                "ring" to ring,
                "notify" to notify,
                "max" to max,
                "muted" to muted,
            )
        } catch (e: Exception) {
            Log.w(TAG, "volume read failed: " + e.javaClass.simpleName)
            linkedMapOf("media" to 0, "ring" to 0, "notify" to 0, "max" to 0, "muted" to true)
        }
    }

    // ── ringer_mode ─────────────────────────────────────────────────────────
    /** { mode: "normal"|"vibrate"|"silent" }。 */
    fun ringerMode(context: Context): Map<String, Any?> {
        val audio = context.getSystemService(AudioManager::class.java)
        val mode = try {
            audio?.ringerMode
        } catch (_: Exception) {
            null
        }
        return linkedMapOf(
            "mode" to when (mode) {
                AudioManager.RINGER_MODE_VIBRATE -> "vibrate"
                AudioManager.RINGER_MODE_SILENT -> "silent"
                AudioManager.RINGER_MODE_NORMAL -> "normal"
                else -> "normal"
            },
        )
    }

    // ── network_state ───────────────────────────────────────────────────────
    /**
     * { type: "wifi"|"cellular"|"ethernet"|"none"|"other", metered: Bool, connected: Bool }
     *
     * 权限：`ACCESS_NETWORK_STATE`（normal，manifest 已有）。
     * `metered` = 当前网络**不是** NOT_METERED（没连网时也给 true——"未知计费"比
     * "免费"更安全，上层据此保守处理）。
     */
    fun networkState(context: Context): Map<String, Any?> {
        val cm = context.getSystemService(ConnectivityManager::class.java)
            ?: return linkedMapOf("type" to "none", "metered" to true, "connected" to false)
        return try {
            val caps: NetworkCapabilities? =
                cm.getNetworkCapabilities(cm.activeNetwork)
            if (caps == null) {
                linkedMapOf("type" to "none", "metered" to true, "connected" to false)
            } else {
                linkedMapOf(
                    "type" to when {
                        caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
                        caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
                        caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
                        else -> "other"
                    },
                    "metered" to !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED),
                    "connected" to caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET),
                )
            }
        } catch (e: Exception) {
            Log.w(TAG, "network read failed: " + e.javaClass.simpleName)
            linkedMapOf("type" to "none", "metered" to true, "connected" to false)
        }
    }

    // ── headphones ──────────────────────────────────────────────────────────
    /**
     * { plugged: Bool, type: "wired"|"bluetooth"|null }
     * 用输出设备列表判断，不用已废弃的 `isWiredHeadsetOn`（后者在部分 ROM 上恒 false）。
     */
    fun headphones(context: Context): Map<String, Any?> {
        val audio = context.getSystemService(AudioManager::class.java)
            ?: return linkedMapOf("plugged" to false, "type" to null)
        return try {
            val devices = audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
            val wired = devices.any {
                it.type == AudioDeviceInfo.TYPE_WIRED_HEADSET ||
                    it.type == AudioDeviceInfo.TYPE_WIRED_HEADPHONES ||
                    it.type == AudioDeviceInfo.TYPE_USB_HEADSET
            }
            val bluetooth = devices.any {
                it.type == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP ||
                    it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO
            }
            linkedMapOf(
                "plugged" to (wired || bluetooth),
                "type" to when {
                    wired -> "wired"
                    bluetooth -> "bluetooth"
                    else -> null
                },
            )
        } catch (e: Exception) {
            Log.w(TAG, "headphones read failed: " + e.javaClass.simpleName)
            linkedMapOf("plugged" to false, "type" to null)
        }
    }

    // ── vibrate ─────────────────────────────────────────────────────────────
    /** { hasVibrator: Bool, hasAmplitude: Bool }。API 31+ 走 VibratorManager（与 FeelPlugin 同款）。 */
    @Suppress("DEPRECATION")
    fun vibrate(context: Context): Map<String, Any?> {
        val vibrator: Vibrator? = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                context.getSystemService(VibratorManager::class.java)?.defaultVibrator
            } else {
                context.getSystemService(Vibrator::class.java)
            }
        } catch (_: Exception) {
            null
        }
        val hasVibrator = try {
            vibrator?.hasVibrator() == true
        } catch (_: Exception) {
            false
        }
        val hasAmplitude = try {
            // hasAmplitudeControl 是 API 26+，minSdk 已是 26。
            vibrator?.hasAmplitudeControl() == true
        } catch (_: Exception) {
            false
        }
        return linkedMapOf("hasVibrator" to hasVibrator, "hasAmplitude" to hasAmplitude)
    }

    // ── default_apps ────────────────────────────────────────────────────────
    /**
     * { browser, home, sms, dialer, camera } 每项 `{pkg, label}` 或 null。
     *
     * 权限：不需要（`resolveActivity` 只解默认组件，不枚举已安装应用）。
     * API 33+ 的 `resolveActivity` 换了重载（ResolveInfoFlags），这里两分支都写。
     */
    fun defaultApps(context: Context): Map<String, Any?> {
        val pm = context.packageManager
        return linkedMapOf(
            "browser" to resolve(pm, Intent(Intent.ACTION_VIEW, android.net.Uri.parse("https://example.com"))),
            "home" to resolve(
                pm,
                Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME),
            ),
            "sms" to resolve(
                pm,
                Intent(Intent.ACTION_SENDTO, android.net.Uri.parse("smsto:")),
            ),
            "dialer" to resolve(pm, Intent(Intent.ACTION_DIAL)),
            "camera" to resolve(pm, Intent(MediaStore.ACTION_IMAGE_CAPTURE)),
        )
    }

    @Suppress("DEPRECATION")
    private fun resolve(pm: PackageManager, intent: Intent): Map<String, Any?>? = try {
        val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            pm.resolveActivity(intent, PackageManager.ResolveInfoFlags.of(PackageManager.MATCH_DEFAULT_ONLY.toLong()))
        } else {
            pm.resolveActivity(intent, PackageManager.MATCH_DEFAULT_ONLY)
        }
        val activity = info?.activityInfo
        if (activity == null) {
            null
        } else {
            val pkg = activity.packageName
            linkedMapOf("pkg" to pkg, "label" to appLabel(pm, pkg))
        }
    } catch (e: Exception) {
        Log.w(TAG, "resolve default app failed: " + e.javaClass.simpleName)
        null
    }

    private fun appLabel(pm: PackageManager, pkg: String): String = try {
        pm.getApplicationLabel(pm.getApplicationInfo(pkg, 0)).toString().ifBlank { pkg }
    } catch (_: Exception) {
        pkg
    }

    // ── info ────────────────────────────────────────────────────────────────
    /**
     * 聚合。**子键名与方法名一一对应**（`device.battery` → `info.battery`），
     * 值就是那个方法自己的返回 Map —— 不另起一套字段名。
     *
     * [full] = false 时跳过静态项（manufacturer / vibrate / default_apps），
     * 供 `info_update` 推送用（那些项不会变，推它们只是浪费 IPC）。
     */
    fun info(context: Context, full: Boolean = true): Map<String, Any?> {
        val out = linkedMapOf<String, Any?>(
            "battery" to battery(context),
            "screen_on" to screenOn(context),
            "locale" to locale(context),
            "font_scale" to fontScale(context),
            "volume" to volume(context),
            "ringer_mode" to ringerMode(context),
            "network_state" to networkState(context),
            "headphones" to headphones(context),
            "atMs" to System.currentTimeMillis(),
        )
        if (full) {
            out["manufacturer"] = manufacturer()
            out["vibrate"] = vibrate(context)
            out["default_apps"] = defaultApps(context)
        }
        return out
    }
}
