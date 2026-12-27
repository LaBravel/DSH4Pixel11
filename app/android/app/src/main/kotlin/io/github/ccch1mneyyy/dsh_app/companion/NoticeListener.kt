package io.github.ccch1mneyyy.dsh_app.companion

import android.app.Notification
import android.os.Process
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.util.Log

import io.github.ccch1mneyyy.dsh_app.today.TravelInbox as TodayTravelInbox

/** Android binds this component independently of the cached Flutter engine. */
class NoticeListener : NotificationListenerService() {
    private val statistics = NoticeStatistics(this)

    /** Last post time counted per notification key, so a redelivery is counted once. Main-thread owned. */
    private val lastCounted = linkedMapOf<String, Long>()

    override fun onListenerConnected() {
        super.onListenerConnected()
        connectedInstance = this
    }

    override fun onNotificationPosted(sbn: StatusBarNotification) = read(sbn)

    private fun read(sbn: StatusBarNotification) {
        if (sbn.user != Process.myUserHandle() || sbn.packageName == packageName) return
        val key = sbn.packageName + "\u0000" + sbn.key
        if (lastCounted[key] == sbn.postTime) return
        lastCounted.remove(key)
        lastCounted[key] = sbn.postTime
        if (lastCounted.size > 2048) lastCounted.remove(lastCounted.keys.first())
        statistics.observed(sbn.packageName, sbn.postTime, false)
        val pkg = sbn.packageName
        val notification = sbn.notification
        if (!NoticeFilter.acceptsCategory(notification.category, sbn.isOngoing,
                notification.flags and Notification.FLAG_FOREGROUND_SERVICE != 0)) return
        try {
            val extras = notification.extras ?: return
            if (extras.getInt(Notification.EXTRA_PROGRESS_MAX) > 0 ||
                extras.getBoolean(Notification.EXTRA_PROGRESS_INDETERMINATE) ||
                extras.containsKey(Notification.EXTRA_MEDIA_SESSION) ||
                extras.getBoolean(Notification.EXTRA_CHRONOMETER_COUNT_DOWN) ||
                notification.category == null && extras.getBoolean(Notification.EXTRA_SHOW_CHRONOMETER)) return
            val fields = mutableListOf<CharSequence>()
            for (field in listOf(Notification.EXTRA_TITLE, Notification.EXTRA_TITLE_BIG, Notification.EXTRA_TEXT,
                    Notification.EXTRA_BIG_TEXT, Notification.EXTRA_SUB_TEXT, Notification.EXTRA_SUMMARY_TEXT,
                    Notification.EXTRA_INFO_TEXT)) {
                extras.getCharSequence(field)?.let(fields::add)
            }
            extras.getCharSequenceArray(Notification.EXTRA_TEXT_LINES)?.let { fields.addAll(it) }
            val segment = NoticeFilter.segment(fields) ?: return
            // today 的行程留存：只把"像机票/车票/酒店"的通知落盘（入口按关键词筛）。失败不抛（见 TravelInbox）。
            TodayTravelInbox.consider(
                this, pkg, extras.getCharSequence(Notification.EXTRA_TITLE)?.toString(), segment, sbn.postTime,
            )
        } catch (e: RuntimeException) {
            // Bundle data comes from another package. Never expose a malformed value in diagnostic logs.
            Log.w("NoticeListener", "Skipped malformed notification: " + e.javaClass.simpleName)
        }
    }

    override fun onListenerDisconnected() {
        if (connectedInstance === this) connectedInstance = null
        super.onListenerDisconnected()
    }

    override fun onDestroy() {
        if (connectedInstance === this) connectedInstance = null
        super.onDestroy()
    }

    companion object {
        /**
         * The one live binding, for callers that need [NotificationListenerService.cancelNotification]
         * (that API has no static entry point). `today/NotificationControl.kt` is the single consumer;
         * `DeviceReader`/`TodayPlugin` do not touch it. Set in [onListenerConnected], cleared in
         * [onListenerDisconnected] and [onDestroy] only when it still points at this instance.
         *
         * @JvmField keeps it a real static field so the consumer does not need reflection.
         */
        @JvmField
        internal var connectedInstance: NoticeListener? = null
    }
}
