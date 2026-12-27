package io.github.ccch1mneyyy.dsh_app.today

import android.app.AlarmManager
import android.app.AppOpsManager
import android.app.NotificationManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Process
import android.provider.Settings
import android.util.Log
import androidx.health.connect.client.PermissionController
import io.github.ccch1mneyyy.dsh_app.companion.NoticeListener

/**
 * `perm.status` / `perm.open` 的实现，对应 design/06-today-channel-protocol.md 的权限章节。
 *
 * perm.status → { usage, notification, health, healthSdk, dnd }
 *   - usage        AppOpsManager.OPSTR_GET_USAGE_STATS 是否 allow
 *   - notification listener 已授权**且**已绑定
 *   - health       Health Connect 的读权限是否齐全
 *   - healthSdk    SDK_UNAVAILABLE(1) / SDK_UNAVAILABLE_PROVIDER_UPDATE_REQUIRED(2) /
 *                  SDK_AVAILABLE(3)；类不在 classpath 时 -1
 *   - dnd          `ACCESS_NOTIFICATION_POLICY`（勿扰访问）是否已授予
 *
 * perm.open { what } → Boolean（是否成功启动 Intent，不等待用户操作）
 *   what 取值：usage | notification | health | contacts | sms | alarm | overlay | dnd
 *
 * ── 全局铁律（用户定的原则，写进协议了）──
 * **这个 App 不弹任何权限请求框。** 权限只有一条获取路径：用户自己在系统设置里打开。
 *   - 本文件与整个 today/ 目录**没有任何** `requestPermissions` /
 *     `ActivityResultContracts.RequestPermission`
 *   - manifest **照常声明**（危险/特殊权限不声明，设置页里根本不显示那一项，用户想开都没入口）
 *   - `perm.open` 只负责把人送到对应的系统页
 *
 * 硬规则（协议「通用约定」1）：**永不抛异常**。取不到就是 false / -1，由 Dart 侧决定降级。
 *
 * 所需 Android 权限：
 *   - android.permission.PACKAGE_USAGE_STATS（特殊权限，manifest 第 10 行已有）
 *   - BIND_NOTIFICATION_LISTENER_SERVICE（manifest 已声明在 .companion.NoticeListener 上）
 *   - androidx.health.READ_*（本次前一批新增 4 条）
 *   - android.permission.ACCESS_NOTIFICATION_POLICY（特殊权限，本轮新增 1 条）
 *   - com.android.alarm.permission.SET_ALARM（normal 级，manifest 已有）
 */
internal object TodayPermissions {

    /** Health Connect 不在 classpath 时的 healthSdk 取值（复用 HealthReader 的常量）。 */
    const val HEALTH_SDK_UNAVAILABLE = HealthReader.SDK_NO_CLASS

    private const val TAG = "DshTodayPerm"
    private const val HC_PACKAGE = "com.google.android.apps.healthdata"
    private const val HEALTH_CONNECT_SETTINGS = "android.settings.HEALTH_CONNECT_SETTINGS"

    /**
     * targetSdk=28 用 `androidx.health.*` 旧权限名（`android.permission.health.*` 是 34+ 才认的）。
     * 与 manifest 声明的那 4 条一致；将来 targetSdk 提到 34+ 时两处一起改。
     */
    private val HEALTH_READ_PERMISSIONS = setOf(
        "androidx.health.READ_STEPS",
        "androidx.health.READ_SLEEP",
        "androidx.health.READ_RESTING_HEART_RATE",
        "androidx.health.READ_EXERCISE",
    )

    fun usageGranted(context: Context): Boolean = try {
        val ops = context.getSystemService(AppOpsManager::class.java)
        val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            ops.unsafeCheckOpNoThrow(
                AppOpsManager.OPSTR_GET_USAGE_STATS, Process.myUid(), context.packageName,
            )
        } else {
            @Suppress("DEPRECATION")
            ops.checkOpNoThrow(
                AppOpsManager.OPSTR_GET_USAGE_STATS, Process.myUid(), context.packageName,
            )
        }
        mode == AppOpsManager.MODE_ALLOWED
    } catch (_: Exception) {
        false
    }

    /**
     * **只查"授权"**，不查绑定。
     *
     * 之前这里把授权和绑定混在一起（用 `getActiveNotifications()` 试探绑定），
     * 结果是"已授权但服务没绑上"时报 `true`，上层以为通知能读，`notices.since` 却返空 ——
     * 被当成"今天没通知"。审计把这条揪出来了。
     */
    fun notificationAccessGranted(context: Context): Boolean {
        val component = ComponentName(context.packageName, NoticeListener::class.java.name)
        val nm = context.getSystemService(NotificationManager::class.java) ?: return false
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                nm.isNotificationListenerAccessGranted(component)
            } else {
                @Suppress("DEPRECATION")
                Settings.Secure.getString(
                    context.contentResolver, "enabled_notification_listeners",
                ).orEmpty().split(':').any { ComponentName.unflattenFromString(it) == component }
            }
        } catch (_: Exception) {
            false
        }
    }

    /**
     * **是否已绑定**：直接看 `NoticeListener` 的静态引用（`onListenerConnected` 置位、
     * `onListenerDisconnected`/`onDestroy` 清空）。比 `getActiveNotifications()` 试探更准 ——
     * 那个调用只证明"有权限"，不证明"服务活着"。
     */
    fun notificationBound(): Boolean = NoticeListener.connectedInstance != null

    /** **可用** = 已授权 **且** 已绑定。这是 `perm.status.notification` 的语义。 */
    fun notificationGranted(context: Context): Boolean =
        notificationAccessGranted(context) && notificationBound()

    /** `ACCESS_COARSE_LOCATION`（或 FINE）是否已授予。给 `location.last` 的 null 做区分。 */
    fun locationGranted(context: Context): Boolean = try {
        context.checkSelfPermission(android.Manifest.permission.ACCESS_COARSE_LOCATION) ==
            PackageManager.PERMISSION_GRANTED ||
            context.checkSelfPermission(android.Manifest.permission.ACCESS_FINE_LOCATION) ==
            PackageManager.PERMISSION_GRANTED
    } catch (_: Exception) {
        false
    }

    fun healthSdkStatus(context: Context): Int = HealthReader.sdkStatus(context)

    fun healthGranted(context: Context): Boolean = HealthReader.granted(context)

    /** `ACCESS_NOTIFICATION_POLICY`（勿扰访问）是否已授予。 */
    fun dndGranted(context: Context): Boolean = NotificationControl.dndAccessGranted(context)

    /** `READ_CONTACTS` 是否已授予（`contacts.*` 的读路径；写路径另看 WRITE_CONTACTS）。 */
    fun contactsGranted(context: Context): Boolean = ContactsReader.canRead(context)

    /**
     * `READ_SMS` 是否已授予：行程短信（机票 / 车票 / 酒店确认）的唯一来源。
     *
     * **本应用不申请这个权限**：manifest 声明只是让它在"应用 → 权限"里可见，
     * 用户自己进去开；没开时 `travel.sms` 返回 null，早报里写"缺短信权限"。
     * 日历权限已随日历功能一起删除（用户不用日历）。
     */
    fun smsGranted(context: Context): Boolean = try {
        context.checkSelfPermission(android.Manifest.permission.READ_SMS) == PackageManager.PERMISSION_GRANTED
    } catch (_: Exception) {
        false
    }

    /**
     * 能否排**精确**闹钟。注意它不是普通权限，是 `AlarmManager` 的一个查询：
     *   - API < 31：没有这个限制 → **恒 `true`**
     *   - API >= 31：`canScheduleExactAlarms()`
     *
     * 拿不到 `AlarmManager` 时给 `false` —— 保守方向：宁可显示"需要开"，
     * 不要显示"已就绪"却排不上。
     *
     * 说明：`alarm.create` 走 `AlarmClock.ACTION_SET_ALARM` 交给系统时钟 App，
     * 本身**不需要**这个能力；这个字段是给"将来直接排 AlarmManager"的能力预判。
     */
    fun exactAlarmGranted(context: Context): Boolean = try {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
            true
        } else {
            context.getSystemService(AlarmManager::class.java)?.canScheduleExactAlarms() ?: false
        }
    } catch (_: Exception) {
        false
    }

    fun status(context: Context): Map<String, Any?> = mapOf(
        "usage" to usageGranted(context),
        // notification 是**可用**（授权 + 绑定）；要区分三态请看下面两个字段。
        "notification" to notificationGranted(context),
        "notificationGranted" to notificationAccessGranted(context),
        "notificationBound" to notificationBound(),
        "health" to healthGranted(context),
        "healthSdk" to healthSdkStatus(context),
        "dnd" to dndGranted(context),
        "contacts" to contactsGranted(context),
        "sms" to smsGranted(context),
        "location" to locationGranted(context),
        "exactAlarm" to exactAlarmGranted(context),
    )

    /**
     * 拉起系统设置页。what 未知时返回 false（不猜、不乱跳首页）。
     * 不等待用户操作；Dart 侧要重新查权限就再调 perm.status。
     */
    fun open(context: Context, what: String?): Boolean = when (what) {
        "usage" -> launch(context, Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS))
        "notification" -> launch(context, Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))
        "health" -> openHealth(context)
        // 勿扰访问：系统没有"只到勿扰"的深链，这个 action 就是那一页。
        "dnd" -> launch(context, Intent(Settings.ACTION_NOTIFICATION_POLICY_ACCESS_SETTINGS))
        // 联系人/短信：危险权限只能在本应用的"权限"页里逐项开，所以送到应用详情页。
        // 前置条件已满足：manifest 声明了 READ_CONTACTS + WRITE_CONTACTS 与 READ_SMS。
        // 日历那条已随日历功能删除（用户不用日历，行程改从短信与通知认）。
        // 将来若再删掉其中一条声明，这个跳转会"看起来坏了"（用户进去找不到那一项）。
        // location 也跳"应用详情页"：`ACTION_LOCATION_SOURCE_SETTINGS` 是**系统定位总开关**，
        // 用户在那里只能看到"位置信息：开/关"，**找不到给本应用的授权入口**。
        // 系统定位开关本身由 `LocationReader` 读 `isLocationEnabled`，不需要引导。
        "contacts", "location", "sms" -> launch(context, appDetails(context))
        // 精确闹钟（Android 12+）：这个 action 直达"闹钟和提醒"开关。
        "alarm" -> launch(
            context,
            Intent(Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM)
                .setData(Uri.fromParts("package", context.packageName, null)),
        )
        // 悬浮窗（"显示在其他应用上层"）。
        "overlay" -> launch(
            context,
            Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION)
                .setData(Uri.fromParts("package", context.packageName, null)),
        )
        else -> false
    }

    /**
     * 起一个 Intent。失败退到"本应用详情页"，再失败才 false。
     * 所有分支都带 NEW_TASK（用的是 applicationContext）。
     */
    private fun launch(context: Context, intent: Intent): Boolean {
        if (tryStart(context, intent)) return true
        return tryStart(context, appDetails(context))
    }

    private fun tryStart(context: Context, intent: Intent): Boolean = try {
        context.startActivity(Intent(intent).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        true
    } catch (_: Exception) {
        false
    }

    private fun appDetails(context: Context): Intent =
        Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
            .setData(Uri.fromParts("package", context.packageName, null))

    /**
     * Health Connect：用它自己的**授权页**（`PermissionController` 的 ActivityResultContract），
     * 拿不到再退 `android.settings.HEALTH_CONNECT_SETTINGS`，再退 HC 的商店页，最后退应用详情页。
     *
     * 现在是**直连**（`connect-client` 依赖已在 gradle）—— 早期那版用反射建同一个 Intent，
     * 依赖缺失时它会静默返回 null，用户永远到不了授权页。
     *
     * 注意：这里只**启动那个页面**，不注册 ActivityResultLauncher、不接结果 ——
     * 用户勾完自己回来，我们靠 `perm.status` 重新读。这正符合"只引导、不索取"。
     */
    private fun openHealth(context: Context): Boolean {
        val contractIntent = try {
            PermissionController.createRequestPermissionResultContract()
                .createIntent(context, HEALTH_READ_PERMISSIONS)
        } catch (e: Exception) {
            Log.w(TAG, "health permission contract unavailable: " + e.javaClass.simpleName)
            null
        }
        if (contractIntent != null && launch(context, contractIntent)) return true
        if (launch(context, Intent(HEALTH_CONNECT_SETTINGS))) return true
        if (launch(context, Intent(Intent.ACTION_VIEW, Uri.parse("market://details?id=$HC_PACKAGE")))) {
            return true
        }
        return launch(context, appDetails(context))
    }
}
