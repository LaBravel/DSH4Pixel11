package io.github.ccch1mneyyy.dsh_app.assistant

import android.animation.ValueAnimator
import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.RadialGradient
import android.graphics.Shader
import android.graphics.SweepGradient
import android.view.View
import android.view.animation.LinearInterpolator

/**
 * 助理浮窗里的那颗球：柔和的四色渐变 + 缓慢旋转 + 呼吸，像语音助手那种"在听"的指示。
 *
 * 自己画而不是用图片：不需要资源文件，也不依赖任何第三方动画库；颜色与节奏都在这里调。
 */
class AssistantOrbView(context: Context) : View(context) {

    private val colors = intArrayOf(
        Color.parseColor("#4C8DFF"),
        Color.parseColor("#9B6BFF"),
        Color.parseColor("#FF6FB5"),
        Color.parseColor("#4C8DFF"),
    )

    private val sweep = SweepGradient(0f, 0f, colors, null)
    private val matrix = Matrix()
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val glow = Paint(Paint.ANTI_ALIAS_FLAG)

    private var rotation = 0f
    private var breath = 0f

    private val spin = ValueAnimator.ofFloat(0f, 360f).apply {
        duration = 4200
        repeatCount = ValueAnimator.INFINITE
        interpolator = LinearInterpolator()
        addUpdateListener {
            rotation = it.animatedValue as Float
            invalidate()
        }
    }

    private val pulse = ValueAnimator.ofFloat(0f, 1f).apply {
        duration = 1800
        repeatCount = ValueAnimator.INFINITE
        repeatMode = ValueAnimator.REVERSE
        addUpdateListener {
            breath = it.animatedValue as Float
            invalidate()
        }
    }

    init {
        paint.shader = sweep
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        spin.start()
        pulse.start()
    }

    override fun onDetachedFromWindow() {
        spin.cancel()
        pulse.cancel()
        super.onDetachedFromWindow()
    }

    override fun onDraw(canvas: Canvas) {
        val cx = width / 2f
        val cy = height / 2f
        val base = minOf(cx, cy) * 0.62f
        val radius = base * (0.92f + 0.08f * breath)

        // 外圈柔光：径向渐变铺一层，边缘自然淡出。
        glow.shader = RadialGradient(
            cx, cy, radius * 1.55f,
            intArrayOf(Color.parseColor("#663A6BFF"), Color.TRANSPARENT),
            floatArrayOf(0.55f, 1f),
            Shader.TileMode.CLAMP,
        )
        canvas.drawCircle(cx, cy, radius * 1.55f, glow)

        // 本体：扫掠渐变绕中心慢慢转。
        matrix.setRotate(rotation, cx, cy)
        matrix.postTranslate(cx, cy)
        sweep.setLocalMatrix(matrix)
        canvas.drawCircle(cx, cy, radius, paint)
    }
}
