package io.github.ccch1mneyyy.dsh_app.today

import android.app.NotificationManager
import android.content.Context
import android.service.notification.NotificationListenerService
import android.util.Log
import io.github.ccch1mneyyy.dsh_app.companion.NoticeListener

/**
 * `notification.delete` / `notification.dnd`。
 *
 * ```json
 * notification.delete { "key": "0|com.tencent.mm|1|null|10234", "packageName": "com.tencent.mm" }
 *   → { "deleted": true }
 *   → { "deleted": false, "reason": "notFound" | "packageMismatch" | "listenerUnbound" | "badArgument" }
 *
 * notification.dnd {}                    // 只读
 *   → { "mode": "all", "hasAccess": true }
 * notification.dnd { "mode": "none" }    // 设值
 *   → { "mode": "none", "hasAccess": true }
 *   → { "mode": "all",  "hasAccess": false }   // 没授权：原样回报当前值，不抛、不弹框
 * ```
 *
 * 权限：
 *   - `notification.delete` 用已有的 `BIND_NOTIFICATION_LISTENER_SERVICE`（manifest 早已声明在
 *     `.companion.NoticeListener` 上），**不需要新权限**。
 *   - `notification.dnd` 需要 `ACCESS_NOTIFICATION_POLICY`（**特殊权限**，只能用户自己去设置里开）。
 *     manifest 已声明（本次新增 1 条）；`perm.open { "dnd" }` 把用户送到那一页。
 *     本文件**绝不调用** `requestPermissions` / `ActivityResultContracts.RequestPermission`
 *     —— 全局铁律：这个 App 不弹任何权限请求框。
 *
 * 本文件只读复用 companion 的通知监听，不改 `companion/` 与 `notify/` 的任何文件。
 */
internal object NotificationControl {

    private const val TAG = "DshTodayNotify"

    /** 单条 key 的合理长度上限：更长的多半是把多条拼在一起传进来了。 */
    private const val MAX_KEY_CHARS = 512

    /**
     * 删**一条**通知。
     *
     * 防误删的四道闸（顺序执行，任何一道不过都返回 false + reason）：
     *   1. `key` 与 `packageName` 都必须非空、非通配、长度合理 —— 不接受 `*`、不接受空串，
     *      也不接受"看起来像批量"的输入（本方法**没有**批量形态，调用方要删多条请循环调）；
     *   2. 只认 listener 当前 `activeNotifications` 里真实存在的 key —— 先确认存在再删，
     *      不存在就返回 `deleted:false`，而不是盲目 cancel；
     *   3. 该条通知的 `packageName` 必须与参数**完全相等** —— 防止"拿到别人家的 key 去删"；
     *   4. 单次调用只 cancel 一个 key，没有循环、没有按包名清理。
     *
     * 拿不到 listener 实例时（服务未绑定/反射失败）返回 `deleted:false`，不做任何尝试。
     */
    fun delete(key: String?, packageName: String?): Map<String, Any?> {
        if (key.isNullOrBlank() || packageName.isNullOrBlank()) {
            return failure("badArgument")
        }
        if (key.length > MAX_KEY_CHARS || key.any { it == '*' } || packageName.any { it == '*' }) {
            // 通配符/超长 key：这是"想批量删"的信号，直接拒绝。
            return failure("badArgument")
        }
        val listener = liveListener() ?: return failure("listenerUnbound")

        val active = try {
            // 未绑定时这里抛 SecurityException；已绑定时返回当前通知栏里的快照。
            listener.activeNotifications
        } catch (e: Exception) {
            Log.w(TAG, "activeNotifications failed: " + e.javaClass.simpleName)
            null
        } ?: return failure("listenerUnbound")

        val target = active.firstOrNull { it.key == key } ?: return failure("notFound")
        if (target.packageName != packageName) return failure("packageMismatch")

        return try {
            listener.cancelNotification(key)
            linkedMapOf<String, Any?>("deleted" to true)
        } catch (e: Exception) {
            Log.w(TAG, "cancelNotification failed: " + e.javaClass.simpleName)
            linkedMapOf<String, Any?>("deleted" to false, "reason" to "cancelFailed")
        }
    }

    /**
     * 读/设勿扰模式。
     *
     * mode 取值：`all` | `priority` | `none` | `alarms`（与 `InterruptionFilter` 的映射见下）。
     * 不传 mode = 只读。没授权时设置无效，但**照实返回当前值与 hasAccess**，
     * 让 Dart 侧能区分"设了但没生效"和"根本没权限"。
     */
    fun dnd(context: Context, mode: String?): Map<String, Any?> {
        val manager = context.getSystemService(NotificationManager::class.java)
            ?: return linkedMapOf("mode" to "all", "hasAccess" to false)
        val hasAccess = try {
            manager.isNotificationPolicyAccessGranted
        } catch (_: Exception) {
            false
        }
        val current = filterName(manager.currentInterruptionFilter)
        if (mode == null) return linkedMapOf("mode" to current, "hasAccess" to hasAccess)

        val target = parseMode(mode) ?: return linkedMapOf("mode" to current, "hasAccess" to hasAccess)
        if (!hasAccess) {
            // 没授权：不抛、不弹框，原样回报（Dart 侧据此记 degraded 并引导 perm.open）。
            return linkedMapOf("mode" to current, "hasAccess" to false)
        }
        return try {
            manager.setInterruptionFilter(target)
            linkedMapOf(
                "mode" to filterName(manager.currentInterruptionFilter),
                "hasAccess" to true,
            )
        } catch (e: SecurityException) {
            linkedMapOf("mode" to current, "hasAccess" to false)
        } catch (e: Exception) {
            Log.w(TAG, "setInterruptionFilter failed: " + e.javaClass.simpleName)
            linkedMapOf("mode" to current, "hasAccess" to hasAccess)
        }
    }

    /**
     * 当前的 filter 是否需要授权（给 perm.status 用）。
     */
    fun dndAccessGranted(context: Context): Boolean = try {
        context.getSystemService(NotificationManager::class.java)
            ?.isNotificationPolicyAccessGranted == true
    } catch (_: Exception) {
        false
    }

    // ── 内部 ────────────────────────────────────────────────────────────────

    private fun failure(reason: String): Map<String, Any?> =
        linkedMapOf<String, Any?>("deleted" to false, "reason" to reason)

    private fun filterName(filter: Int): String = when (filter) {
        NotificationManager.INTERRUPTION_FILTER_ALL -> "all"
        NotificationManager.INTERRUPTION_FILTER_PRIORITY -> "priority"
        NotificationManager.INTERRUPTION_FILTER_NONE -> "none"
        NotificationManager.INTERRUPTION_FILTER_ALARMS -> "alarms"
        else -> "all"
    }

    private fun parseMode(mode: String): Int? = when (mode.lowercase()) {
        "all" -> NotificationManager.INTERRUPTION_FILTER_ALL
        "priority" -> NotificationManager.INTERRUPTION_FILTER_PRIORITY
        "none" -> NotificationManager.INTERRUPTION_FILTER_NONE
        "alarms" -> NotificationManager.INTERRUPTION_FILTER_ALARMS
        else -> null
    }

    /**
     * 拿当前绑定的 `NoticeListener` 实例。
     *
     * `NotificationListenerService.cancelNotification(key)` 是**实例方法**，没有静态入口。
     * `NoticeListener` 在 `onListenerConnected` 里把自己存进 `@JvmField internal var
     * connectedInstance`（`onListenerDisconnected` / `onDestroy` 里仅当仍指向自己时清空），
     * 这里直接读那个静态引用 —— **没有任何反射**。
     *
     * 若返回 null：服务没绑上（用户没开通知使用权 / 系统还没绑 / 进程刚起）。
     * 调用方据此返回 `deleted:false, reason:"listenerUnbound"`。
     */
    private fun liveListener(): NotificationListenerService? = NoticeListener.connectedInstance
}
