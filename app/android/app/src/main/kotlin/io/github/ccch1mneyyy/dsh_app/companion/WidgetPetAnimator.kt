package io.github.ccch1mneyyy.dsh_app.companion

import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.content.Context
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.util.Log
import android.widget.RemoteViews
import io.github.ccch1mneyyy.dsh_app.R
import java.util.Calendar

/**
 * 桌面宠物的**帧动画**驱动。
 *
 * 为什么要有它：home screen widget 只会画静态 RemoteViews，没有 View 树可以`invalidate()`。
 * 想要"活着的像素动画"只有一条路——按帧把新的 bitmap 推给 `AppWidgetManager`。
 * 所以这里的循环刻意保守：
 *  · 帧间隔取精灵图自己的 `ms`，但不低于 [MIN_FRAME_MS]（默认 90ms ≈ 11fps），避免 IPC 打爆；
 *  · 熄屏、没有 widget、进程被回收 → 立刻停；亮屏 / 更新 → 再起；
 *  · 帧在 [PetWidgetFrames] 里按 widget 像素尺寸解码一次并缓存，循环里只换图不解码。
 */
internal object WidgetPetAnimator {

    private const val TAG = "WidgetPetAnimator"
    private const val MIN_FRAME_MS = 90L

    @Volatile private var thread: HandlerThread? = null
    @Volatile private var handler: Handler? = null

    /** 现在该播哪一段：深夜 sleeping，其余 idle。 */
    private fun animName(): String {
        val hour = Calendar.getInstance().get(Calendar.HOUR_OF_DAY)
        return if (hour >= 23 || hour < 6) "sleeping" else "idle"
    }

    fun start(context: Context) {
        if (handler != null) return
        val app = context.applicationContext
        synchronized(this) {
            if (handler != null) return
            val t = HandlerThread("dsh-widget-pet").also { it.start() }
            thread = t
            val h = Handler(t.looper)
            handler = h
            h.post { tick(app, h, 0) }
        }
    }

    fun stop() {
        synchronized(this) {
            handler?.removeCallbacksAndMessages(null)
            thread?.quitSafely()
            handler = null
            thread = null
        }
    }

    private fun tick(context: Context, handler: Handler, index: Int) {
        try {
            val manager = AppWidgetManager.getInstance(context)
            val ids = manager.getAppWidgetIds(ComponentName(context, CompanionWidgetProvider::class.java))
            if (ids.isEmpty()) {
                stop()
                return
            }
            val packId = PetWidgetFrames.selectedPack(context)
            val px = sizePx(context, manager, ids[0])
            val clip = packId?.let { PetWidgetFrames.clip(context, it, animName(), px, px) }
            if (clip == null) {
                // 拿不到精灵图：退回静态图，别让桌面上出现空白块。
                CompanionWidgetProvider.renderStatic(context, manager, ids)
                return
            }
            val frame = clip.frames[index % clip.frames.size]
            val open = CompanionWidgetProvider.openAppIntent(context)
            for (id in ids) {
                val views = RemoteViews(context.packageName, R.layout.companion_widget)
                views.setImageViewBitmap(R.id.companion_widget_pet, frame.bitmap)
                views.setOnClickPendingIntent(R.id.companion_widget_root, open)
                manager.updateAppWidget(id, views)
            }
            val next = clip.frames[(index + 1) % clip.frames.size]
            handler.postAtTime(
                { tick(context, handler, index + 1) },
                SystemClock.uptimeMillis() + next.ms.coerceAtLeast(MIN_FRAME_MS),
            )
        } catch (e: Exception) {
            Log.w(TAG, "tick failed", e)
            stop()
        }
    }

    /** widget 的像素尺寸；拿不到就给个 2×2 的合理默认。 */
    private fun sizePx(context: Context, manager: AppWidgetManager, id: Int): Int {
        val options = manager.getAppWidgetOptions(id)
        val minW = options.getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH, 0)
        val minH = options.getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_HEIGHT, 0)
        val dp = if (minW > 0 && minH > 0) minOf(minW, minH) else 110
        val density = context.resources.displayMetrics.density
        return (dp * density).toInt().coerceIn(80, 720)
    }
}
