package io.github.ccch1mneyyy.dsh_app.companion

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.view.View
import android.widget.RemoteViews
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.github.ccch1mneyyy.dsh_app.MainActivity
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.github.ccch1mneyyy.dsh_app.R
import io.github.ccch1mneyyy.dsh_app.i18n.AppStrings
import java.util.Calendar

/**
 * 伙伴小屋 on the home screen: the little pixel whale, her name, what she's doing, the last thing
 * she said, and how well she knows you (lib/companion/companion_widget.dart).
 *
 * The app sends what the room looks like through MethodChannel `dsh/companion_widget` (`update`);
 * it is kept in this module's own preferences and drawn on every widget. Between visits the
 * provider only moves her between awake and asleep with the hour and lets an activity run out.
 *
 * Tapping her starts 共享屏幕 + 语音对话, through the app's own link trampoline:
 * `dshgo://companion-widget/talk` (lib/companion/companion_widget_talk.dart). A home-screen
 * widget cannot report a long press — `RemoteViews` has no such callback, and the launcher
 * keeps that gesture for its own menu (移除 / 设置) — so this entry is one tap, said plainly
 * in the widget's description.
 */
class CompanionWidgetProvider : AppWidgetProvider() {
    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) {
        draw(context, manager, ids)
        WidgetPetAnimator.start(context)
    }

    override fun onEnabled(context: Context) {
        WidgetPetAnimator.start(context)
    }

    override fun onDisabled(context: Context) {
        WidgetPetAnimator.stop()
    }

    override fun onReceive(context: Context, intent: Intent) {
        super.onReceive(context, intent)
        // 熄屏停、亮屏起：桌面不可见时不该有任何帧在推。
        when (intent.action) {
            Intent.ACTION_SCREEN_OFF -> WidgetPetAnimator.stop()
            Intent.ACTION_SCREEN_ON -> WidgetPetAnimator.start(context)
            else -> Unit
        }
    }

    companion object {
        private const val STORE = "companion_widget"

        /** What she said stays on the widget this long. */
        private const val LINE_MS = 12 * 3600_000L
        private val storeLock = Any()

        fun store(context: Context, values: Map<*, *>): Boolean = synchronized(storeLock) {
            val prefs = context.getSharedPreferences(STORE, Context.MODE_PRIVATE)
            val archive = values["memoryArchiveId"] as? String
            val revision = (values["memoryControlRevision"] as? Number)?.toLong()
            val keptArchive = prefs.getString("memoryArchiveId", null)
            val keptRevision = prefs.getLong("memoryControlRevision", -1)
            if (archive != null) {
                if (revision == null || revision < 0 ||
                    (keptArchive != null && keptArchive != archive) || revision < keptRevision) return@synchronized false
            } else if (keptArchive != null && (values.containsKey("line") || values.containsKey("saidAt"))) {
                return@synchronized false
            }
            val edit = prefs.edit()
            if (archive != null && (keptArchive == null || revision!! > keptRevision)) {
                // A new control fence clears both keys, without guessing which
                // memory an old line may have contained.
                edit.remove("line").remove("saidAt")
            }
            for ((key, value) in values) {
                if (key !is String) continue
                when (value) {
                    is String -> edit.putString(key, value)
                    is Number -> edit.putLong(key, value.toLong())
                    null -> edit.remove(key)
                }
            }
            // The app acknowledges its pending clear only after durable write.
            edit.commit()
        }

        fun refresh(context: Context) {
            val manager = AppWidgetManager.getInstance(context)
            val ids = manager.getAppWidgetIds(ComponentName(context, CompanionWidgetProvider::class.java))
            if (ids.isNotEmpty()) {
                draw(context, manager, ids)
                WidgetPetAnimator.start(context)
            }
        }

        /**
         * 首帧静态绘制：动画循环还没起来时也不能留空白。
         *
         * 现在的 widget 只有一只宠物（透明背景、2×2），文字与关系值不再画在桌面上 ——
         * 那些内容属于 App 里，桌面上只留她本身。
         */
        private fun draw(context: Context, manager: AppWidgetManager, ids: IntArray) {
            val size = (110 * context.resources.displayMetrics.density).toInt()
            val packId = PetWidgetFrames.selectedPack(context)
            val bitmap = packId?.let { PetWidgetFrames.clip(context, it, "idle", size, size) }?.frames?.firstOrNull()?.bitmap
            val open = openAppIntent(context)
            for (id in ids) {
                val views = RemoteViews(context.packageName, R.layout.companion_widget)
                if (bitmap != null) {
                    views.setImageViewBitmap(R.id.companion_widget_pet, bitmap)
                } else {
                    views.setImageViewResource(R.id.companion_widget_pet, R.drawable.companion_widget_idle)
                }
                views.setOnClickPendingIntent(R.id.companion_widget_root, open)
                manager.updateAppWidget(id, views)
            }
        }

        /** 精灵图不可用时由动画器退回静态图（不编造动画）。 */
        internal fun renderStatic(context: Context, manager: AppWidgetManager, ids: IntArray) = draw(context, manager, ids)

        /** 点一下她 → 打开 App（桌面宠物本身不带别的动作）。 */
        internal fun openAppIntent(context: Context): PendingIntent = PendingIntent.getActivity(
            context,
            OPEN_REQUEST,
            Intent(context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }
}

/** 桌面宠物的点击 PendingIntent。 */
private const val OPEN_REQUEST = 1

/** MethodChannel `dsh/companion_widget`: `update` keeps what the app sends and redraws. */
class CompanionWidgetPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private lateinit var methods: MethodChannel
    private lateinit var context: Context

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        methods = MethodChannel(binding.binaryMessenger, "dsh/companion_widget").also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        methods.setMethodCallHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "update" -> {
                val values = call.arguments as? Map<*, *>
                if (values == null) {
                    result.error("invalid-widget-update", "Expected widget fields", null)
                    return
                }
                try {
                    val stored = CompanionWidgetProvider.store(context, values)
                    if (!stored) {
                        result.success(false)
                        return
                    }
                    CompanionWidgetProvider.refresh(context)
                    result.success(true)
                } catch (error: Exception) {
                    result.error("widget-update-failed", error.message, null)
                }
            }
            else -> result.notImplemented()
        }
    }
}
