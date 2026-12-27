package io.github.ccch1mneyyy.dsh_app.today

import android.app.AlarmManager
import android.app.AlarmManager.AlarmClockInfo
import android.content.Context
import android.content.Intent
import android.provider.AlarmClock
import android.util.Log

/**
 * `alarm.create` / `alarm.nextalarm`。
 *
 * ```json
 * alarm.create { "hour": 7, "minute": 30, "label": "早报", "skipUi": true }
 *   → { "created": true, "nextAtMs": 1796081400000, "uiShown": null }
 * alarm.nextalarm {}
 *   → { "atMs": 1796081400000, "label": null, "packageName": "com.android.deskclock" }
 *   → null（没有已设定的闹钟）
 * ```
 *
 * 权限：
 *   - `com.android.alarm.permission.SET_ALARM`（**normal 级**，安装即授予）
 *     —— `AndroidManifest.xml:45` **已有**，本次未新增。
 *   - `getNextAlarmClock()` 在个别 ROM 上要求同一权限；拿不到就是 null，不报错。
 * 本文件**不申请**任何权限（全局铁律：永不 `requestPermissions`）。
 *
 * 失败一律返回 Map / null，不抛异常。
 */
internal object AlarmReader {

    private const val TAG = "DshTodayAlarm"

    /**
     * 创建一个闹钟。走 `AlarmClock.ACTION_SET_ALARM`（交给系统的时钟 App，不自己排 AlarmManager
     * —— 自己排会和用户的闹钟列表脱节，用户看不见也删不掉）。
     *
     * `skipUi=true` 时系统可能因为缺 `SET_ALARM` 而抛 `SecurityException`（各 ROM 行为不同：
     * 有的忽略 EXTRA_SKIP_UI 直接出界面，有的抛）。**必须降级重试 `skipUi=false`**：
     * 让系统界面出来、用户自己按确定，比"静默失败"好。
     */
    fun create(
        context: Context,
        hour: Int,
        minute: Int,
        label: String?,
        skipUi: Boolean,
    ): Map<String, Any?> {
        if (hour !in 0..23 || minute !in 0..59) {
            return linkedMapOf("created" to false, "nextAtMs" to null, "uiShown" to null)
        }
        val created = start(context, hour, minute, label, skipUi) ||
            // 降级：不带 SKIP_UI（系统会弹自己的闹钟编辑界面）。
            (skipUi && start(context, hour, minute, label, skipUi = false))
        if (!created) return linkedMapOf("created" to false, "nextAtMs" to null, "uiShown" to null)
        // 反查：拿不到就是 null，绝不自己算（会与用户已设的其它闹钟混淆）。
        //
        // uiShown 恒为 null：部分 ROM 会**默默忽略** EXTRA_SKIP_UI 直接出系统界面，而另一些真的静默
        // 创建。我们的代码无法区分这两种结果（startActivity 的返回值不携带这个信息），所以如实给
        // null 而不是猜 true/false —— 上层只能说"created:true 不代表没弹界面"。
        return linkedMapOf(
            "created" to true,
            "nextAtMs" to nextAlarm(context)?.triggerTime,
            "uiShown" to null,
        )
    }

    private fun start(
        context: Context,
        hour: Int,
        minute: Int,
        label: String?,
        skipUi: Boolean,
    ): Boolean = try {
        val intent = Intent(AlarmClock.ACTION_SET_ALARM).apply {
            putExtra(AlarmClock.EXTRA_HOUR, hour)
            putExtra(AlarmClock.EXTRA_MINUTES, minute)
            putExtra(AlarmClock.EXTRA_SKIP_UI, skipUi)
            if (!label.isNullOrBlank()) {
                putExtra(AlarmClock.EXTRA_MESSAGE, label.take(MAX_LABEL_CHARS))
            }
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        context.startActivity(intent)
        true
    } catch (e: SecurityException) {
        // 缺 SET_ALARM 或该 ROM 拒绝 skipUi 的静默设置。
        Log.w(TAG, "set alarm refused: " + e.javaClass.simpleName)
        false
    } catch (_: android.content.ActivityNotFoundException) {
        // 没有能处理 ACTION_SET_ALARM 的时钟 App（极简 ROM / 平板上常见）。
        false
    } catch (e: Exception) {
        Log.w(TAG, "set alarm failed: " + e.javaClass.simpleName)
        false
    }

    /**
     * 下一个闹钟。没有就返回 null。
     * `AlarmClockInfo` 只给 triggerTime + creator，**拿不到闹钟的 label**（系统没暴露），
     * 所以 `label` 恒为 null —— 不要去猜。
     */
    fun nextalarm(context: Context): Map<String, Any?>? {
        val info = nextAlarm(context) ?: return null
        return linkedMapOf(
            "atMs" to info.triggerTime,
            "label" to null,
            "packageName" to info.showIntent?.creatorPackage,
        )
    }

    private fun nextAlarm(context: Context): AlarmClockInfo? = try {
        context.getSystemService(AlarmManager::class.java)?.nextAlarmClock
    } catch (e: Exception) {
        Log.w(TAG, "nextAlarmClock failed: " + e.javaClass.simpleName)
        null
    }

    private const val MAX_LABEL_CHARS = 120
}
