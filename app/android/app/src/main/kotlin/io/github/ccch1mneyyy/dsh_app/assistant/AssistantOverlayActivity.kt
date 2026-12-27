package io.github.ccch1mneyyy.dsh_app.assistant

import android.app.Activity
import android.content.Intent
import android.graphics.Color
import android.graphics.drawable.ColorDrawable
import android.graphics.drawable.GradientDrawable
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.TextView
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.plugin.common.MethodChannel
import io.github.ccch1mneyyy.dsh_app.R

/**
 * 助理浮窗：长按电源键时**不打开 App 界面**，只在当前画面上浮「一颗呼吸球 + 一条字幕」。
 *
 * 为什么要等引擎：字幕与识别都在 Dart 里，所以这个窗口先出来、再等 `dsh-main` 的 FlutterEngine
 * 就绪（冷启动时它要几秒），然后把 `start` 推进去。引擎 30 秒都没起来就自己收掉（那时
 * AssistantEntryActivity 已经把 App 打开了，用户不会面对一张死卡片）。
 *
 * 字幕/自关闭都是 Dart 推回来的（`dsh/assistant` 的 `caption` 与 `dismiss`）。
 */
class AssistantOverlayActivity : Activity() {

    private lateinit var caption: TextView
    private val main = Handler(Looper.getMainLooper())
    private var channel: MethodChannel? = null
    private var dismissedByDart = false

    /** `start` 连续没被 Dart 接住的次数（连不上 / 没有监听者 / 处理时报错）。 */
    private var startFailures = 0

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.setBackgroundDrawable(ColorDrawable(Color.TRANSPARENT))
        window.setGravity(Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL)
        window.addFlags(WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL)
        val width = (resources.displayMetrics.widthPixels * 0.9f).toInt()
        window.setLayout(width, WindowManager.LayoutParams.WRAP_CONTENT)
        setContentView(card())
        instance = this
        setCaption(getString(R.string.assistant_overlay_starting))
        waitForEngine(0)
    }

    override fun onDestroy() {
        main.removeCallbacksAndMessages(null)
        if (instance === this) instance = null
        super.onDestroy()
    }

    /** 等 `dsh-main` 的引擎出现、通道能收消息，再把 `start` 推进去；失败就重试。 */
    private fun waitForEngine(attempt: Int) {
        if (isFinishing || isDestroyed) return
        val messenger = FlutterEngineCache.getInstance().get(ENGINE_ID)?.dartExecutor?.binaryMessenger
        if (messenger == null) {
            if (attempt > 150) finish() // 30s：引擎没起来，交给已经打开的 App
            else main.postDelayed({ waitForEngine(attempt + 1) }, 200)
            return
        }
        if (channel == null) {
            val ch = MethodChannel(messenger, CHANNEL)
            ch.setMethodCallHandler { call, result ->
                when (call.method) {
                    "caption" -> {
                        call.argument<String>("text")?.let { setCaption(it) }
                        result.success(null)
                    }
                    "dismiss" -> {
                        dismissedByDart = true
                        result.success(null)
                        finish()
                    }
                    else -> result.notImplemented()
                }
            }
            channel = ch
        }
        try {
            channel?.invokeMethod("start", null, object : MethodChannel.Result {
                override fun success(result: Any?) {
                    startFailures = 0
                }
                override fun error(code: String, message: String?, details: Any?) = retry(attempt)
                override fun notImplemented() = retry(attempt)
            })
        } catch (_: Exception) {
            retry(attempt)
        }
    }

    /** Dart 侧没接住 `start`：等下一拍再推；一直没人接就退回 App 的语音入口。 */
    private fun retry(attempt: Int) {
        if (isFinishing || isDestroyed) return
        if (++startFailures >= MAX_START_FAILURES) {
            // 引擎在、但 Dart 没有监听者（主界面被系统回收，或引擎是后台服务起的）。
            // 不能让用户对着一张永远「正在启动」的卡片等 30 秒：交给 App 自己的语音入口。
            openAppFallback()
            return
        }
        if (attempt > 150) finish() else main.postDelayed({ waitForEngine(attempt + 1) }, 300)
    }

    /** 浮窗这条链路接不上时的退路：App 的语音入口（新对话 + 自动开麦），与冷启动一致。 */
    private fun openAppFallback() {
        try {
            startActivity(
                io.github.ccch1mneyyy.dsh_app.shortcuts.EntryActivity.companionAssistant(this)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP),
            )
        } catch (_: Exception) {
        }
        finish()
    }

    private fun card(): View {
        val density = resources.displayMetrics.density
        fun dp(value: Int) = (value * density).toInt()

        // 球和字幕各自贴底定位，两者分别对齐：球在 dock 上方，字幕条压在 Google 搜索框那一行。
        val root = FrameLayout(this)

        val size = dp(132)
        val orb = AssistantOrbView(this).apply {
            layoutParams = FrameLayout.LayoutParams(size, size, Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL)
                .apply { bottomMargin = dp(ORB_BOTTOM_DP) }
            setOnClickListener { finish() }
        }
        root.addView(orb)

        val bar = FrameLayout(this).apply {
            background = GradientDrawable().apply {
                cornerRadius = dp(18).toFloat()
                setColor(Color.parseColor("#CC101B2B"))
                setStroke(dp(1), Color.parseColor("#26FFFFFF"))
            }
            setPadding(dp(18), dp(10), dp(18), dp(10))
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL,
            ).apply { bottomMargin = dp(BAR_BOTTOM_DP) }
            setOnClickListener { finish() }
        }

        caption = TextView(this).apply {
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
            gravity = Gravity.CENTER
            maxLines = 2
        }
        bar.addView(caption)
        root.addView(bar)
        return root
    }

    fun setCaption(text: String) {
        runOnUiThread { caption.text = text }
    }

    companion object {
        private const val ORB_BOTTOM_DP = 104
        private const val BAR_BOTTOM_DP = 20
        private const val ENGINE_ID = "dsh-main"
        private const val CHANNEL = "dsh/assistant"

        /** Dart 连续这么多次没接住 `start`（每次间隔 300ms）就退回 App 语音入口。 */
        private const val MAX_START_FAILURES = 8

        @Volatile
        var instance: AssistantOverlayActivity? = null
            private set

        fun caption(text: String) {
            instance?.setCaption(text)
        }
    }
}
