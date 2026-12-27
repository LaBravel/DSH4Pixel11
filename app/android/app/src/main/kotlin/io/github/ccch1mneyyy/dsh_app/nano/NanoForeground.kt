package io.github.ccch1mneyyy.dsh_app.nano

import android.app.Activity
import android.app.ActivityManager
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.drawable.ColorDrawable
import android.os.Bundle
import android.os.SystemClock
import android.util.Log
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import java.lang.ref.WeakReference

/**
 * 本机 Gemini Nano 的「前台身份」。
 *
 * AICore 用 `ActivityManager.getMyMemoryState(...).importance <= IMPORTANCE_FOREGROUND(100)`
 * 判断应用是否在前台（foreground service 的 125 仍算后台）。跨 App 任务（如“去美团点外卖”）
 * 把美团切到前台后，DSH 退到后台，之后每次推理都被 AICore 以
 * `GenAiException [ErrorCode 30] Background usage is blocked` 拒绝。
 *
 * 推理期间盖一张 1×1、透明、不可触摸的 Activity 在最上层，让本进程短暂回到 foreground；
 * 推理一结束就 finish，把焦点还给下面的目标 App。应用已经在前台时什么都不做。
 * 窗口不走触摸，所以不影响无障碍在下面 App 上点按；只存在一次推理的时间。
 */
internal object NanoForeground {
    private const val TAG = "NanoForeground"
    private var current: WeakReference<NanoForegroundActivity>? = null

    /** 进程是不是「前台」：必须有 resumed Activity（importance 100）；FGS 不算。 */
    fun isForeground(): Boolean {
        val info = ActivityManager.RunningAppProcessInfo()
        ActivityManager.getMyMemoryState(info)
        return info.importance <= ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND
    }

    /**
     * 推理前调用：已在前台返回 false（没起任何东西）；否则拉起 keep-alive 窗口并等它生效
     * （最多 [timeoutMs]），返回是否由这次调用拉起（调用方结束时负责 [release]）。
     */
    fun ensure(context: Context, timeoutMs: Long = 2500): Boolean {
        if (isForeground()) return false
        val app = context.applicationContext
        val existing = current?.get()
        val started = existing == null || existing.isFinishing || existing.isDestroyed
        if (started) {
            try {
                app.startActivity(
                    Intent(app, NanoForegroundActivity::class.java)
                        .addFlags(
                            Intent.FLAG_ACTIVITY_NEW_TASK or
                                Intent.FLAG_ACTIVITY_NO_ANIMATION or
                                Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS,
                        ),
                )
            } catch (e: Exception) {
                Log.w(TAG, "start keep-alive activity failed", e)
                return false
            }
        }
        val deadline = SystemClock.uptimeMillis() + timeoutMs
        while (SystemClock.uptimeMillis() < deadline) {
            if (isForeground()) return started
            try {
                Thread.sleep(50)
            } catch (_: InterruptedException) {
                break
            }
        }
        Log.w(TAG, "keep-alive did not reach foreground (importance=${importance()})")
        return started
    }

    fun release() {
        current?.get()?.let { a -> if (!a.isFinishing) a.finish() }
    }

    private fun importance(): Int {
        val info = ActivityManager.RunningAppProcessInfo()
        ActivityManager.getMyMemoryState(info)
        return info.importance
    }

    fun onActivity(a: NanoForegroundActivity) {
        current = WeakReference(a)
    }

    fun onDestroy(a: NanoForegroundActivity) {
        if (current?.get() === a) current = null
    }
}

/**
 * 只有一扇 1×1 透明、不可触摸的窗口；唯一作用是让进程 importance 到 100。
 * 由 [NanoForeground] 在后台推理时拉起，推理结束即 finish。
 */
class NanoForegroundActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.setBackgroundDrawable(ColorDrawable(Color.TRANSPARENT))
        window.setGravity(Gravity.TOP or Gravity.START)
        window.addFlags(
            WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
                WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
        )
        window.setLayout(1, 1)
        setContentView(View(this))
        NanoForeground.onActivity(this)
        Log.i(TAG, "shown")
    }

    override fun onDestroy() {
        NanoForeground.onDestroy(this)
        super.onDestroy()
    }

    private companion object {
        private const val TAG = "NanoForeground"
    }
}
