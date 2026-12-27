package io.github.ccch1mneyyy.dsh_app.phone.a11y

import android.content.Context
import android.util.Log
import java.util.concurrent.Callable
import java.util.concurrent.Executors
import java.util.concurrent.Future
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ThreadFactory
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException

/**
 * 长文压缩：把**要交给模型**的一屏/一份列表在端上压到可读大小，省的是上下文不是能力。
 *
 * 分工（design/13-nano-summary.md）：
 *   · [LocalScreenReader]：这一屏是什么（结构，毫秒级）
 *   · [GeminiNanoScreen]：这一屏看起来是什么（一句话，走截图）
 *   · 这里：这一大坨文字说了什么（Gemini Nano 摘要，走文本）
 *
 * 三条纪律，和 NanoTasks 一致：
 *  1. **不下载就不跑**：Nano 没就绪就退化为截断，不在读屏路径上偷偷下几十 MB 模型。
 *  2. **有硬上限**：推理在独立线程上跑，等 [DEADLINE_MS] 就收手 —— 调用方（SerialWorker
 *     的串行动作队列）绝不为一次摘要陪跑到超时。
 *  3. **不许静默丢信息**：压缩结果自己说清楚「原文多少字、怎么压的、要原文怎么办」，
 *     调用方不需要猜，模型也不会把摘要当全文用。
 *
 * 返回永远不是 null、不抛异常：压不动就截断，截断也是可用的正文。
 */
internal object LocalSummary {

    private const val TAG = "LocalSummary"

    /**
     * 正文超过这么多 UTF-16 单元才算长文。
     *
     * 6000 的理由（细节见 design/13-nano-summary.md）：
     *   · 单帧正文本来就被 ScreenFormat / BackgroundTree 封在 ~3000 字，6000 是它的两倍，
     *     所以**正常读屏永远不会被压缩** —— 元素树、元素编号、行结构原样留给模型点。
     *   · 6000 中文字符 ≈ 3.5–5k token，一次多页 collect 就能占掉小上下文模型的一大块，
     *     到这儿开始压是有收益的。
     *   · 与 [io.github.ccch1mneyyy.dsh_app.phone.PhoneCore.MAX_COLLECT_CHARS]（16000 硬上限）
     *     之间留了 2.6 倍缓冲，摘要有一条明确的触发带，不是"一到上限就糊成一团"。
     */
    const val LONG_TEXT_CHARS = 6000

    /** 一次推理只喂头尾这么多字：整篇喂进去既可能超模型输入，也一定超时。 */
    private const val NANO_HEAD_CHARS = 3000
    private const val NANO_TAIL_CHARS = 1000

    /** 摘要里保留的首行上限：结构行（屏幕号/表头）就几十字，长到这个数就不是结构行了。 */
    private const val STRUCT_LINE_CAP = 200

    /** 等 Gemini Nano 的硬上限：到点就退化为截断，动作队列继续往下走。 */
    private const val DEADLINE_MS = 4000L

    /** 传给 NanoTasks 的推理超时：比 [DEADLINE_MS] 略小，让"推理自己失败"先于"我们不等了"。 */
    private const val INFERENCE_TIMEOUT_MS = 3000L

    /**
     * 上一次推理没回来时占用这个窗口：后来者不排队，直接走截断（端上模型忙就该说实话）。
     * 到点自愈 —— 一次库内卡死最多让摘要功能停 [INFLIGHT_MS]，不会永久关掉它。
     */
    private const val INFLIGHT_MS = 20_000L

    private val lock = Any()
    private var inflightUntil = 0L

    /** 推理线程：单线程、守护线程、低优先级 —— 它永远不该跟动作队列抢 CPU。 */
    private val worker = Executors.newSingleThreadExecutor(ThreadFactory { r ->
        Thread(r, "local-summary").apply {
            isDaemon = true
            priority = Thread.MIN_PRIORITY
        }
    })

    @Volatile private var installed: Context? = null

    /** 可选：启动路径显式给一份应用 Context。没给也能工作（借用已连接的无障碍服务）。 */
    fun install(context: Context) {
        installed = context.applicationContext
    }

    /**
     * 端上模型要的 Context：install 的那份优先，其次当前已连接的无障碍服务
     * （读屏和 collect 本来就要求它连着）。都没有就返回 null，调用方走截断。
     */
    fun appContext(): Context? = installed ?: PhoneA11yService.instance?.applicationContext

    /**
     * 给模型的正文：[maxChars] 以内原样返回（同一个 String 实例，调用方可比较相等判断没动过）；
     * 超过时用 Gemini Nano 压成要点，Nano 不可用/超时/忙就退化为首尾截断。**永不返回 null**。
     */
    fun summarizeForContext(context: Context?, text: String, maxChars: Int = LONG_TEXT_CHARS): String {
        if (text.length <= maxChars) return text
        val original = text.length
        val attempt = if (context == null) {
            Attempt(null, "这台机器上没拿到应用 Context")
        } else {
            ask(context, text)
        }
        val points = attempt.points
        return if (points != null) summarized(points, original, text.substringBefore('\n').take(STRUCT_LINE_CAP))
        else truncated(text, original, maxChars, attempt.reason)
    }

    /** 一次尝试的结果：拿到要点就是 [points]，否则 [reason] 说清为什么没拿到。 */
    private class Attempt(val points: String?, val reason: String)

    /**
     * 有界地等一次摘要。超时**不 cancel** —— 让它在守护线程上自己跑完并解锁，
     * 这样取消时也不会把"占用"这个状态卡死。
     */
    private fun ask(context: Context, text: String): Attempt {
        if (!claim()) return Attempt(null, "上一次本地摘要还没跑完")
        val task = Callable<String?> { runInference(context, text) }
        val future: Future<String?> = try {
            worker.submit(task)
        } catch (_: RejectedExecutionException) {
            release()
            return Attempt(null, "本地摘要线程已停止")
        }
        return try {
            val points = future.get(DEADLINE_MS, TimeUnit.MILLISECONDS)
            if (points.isNullOrBlank()) {
                Attempt(null, "Gemini Nano 这次没给出要点（未下载、不支持或推理失败）")
            } else {
                Attempt(points, "")
            }
        } catch (_: TimeoutException) {
            Attempt(null, "Gemini Nano 超过 $DEADLINE_MS ms 没回来")
        } catch (e: InterruptedException) {
            // 停止按钮/超预算打断的是"等"这件事：立刻收手，把中断交回调用方。
            Thread.currentThread().interrupt()
            Attempt(null, "等本地摘要时被中断")
        } catch (e: Exception) {
            Log.w(TAG, "waiting for summary failed", e)
            Attempt(null, "本地摘要调用失败（${e.javaClass.simpleName}）")
        }
    }

    private fun runInference(context: Context, text: String): String? = try {
        NanoTasks.summarize(context, sampleOf(text), INFERENCE_TIMEOUT_MS)
    } catch (e: Exception) {
        Log.w(TAG, "NanoTasks.summarize threw", e)
        null
    } finally {
        release()
    }

    private fun claim(): Boolean = synchronized(lock) {
        val now = System.nanoTime() / 1_000_000
        if (now < inflightUntil) return false
        inflightUntil = now + INFLIGHT_MS
        true
    }

    private fun release() {
        synchronized(lock) { inflightUntil = 0L }
    }

    private fun sampleOf(text: String): String =
        if (text.length <= NANO_HEAD_CHARS + NANO_TAIL_CHARS) {
            text
        } else {
            text.take(NANO_HEAD_CHARS) + "\n…\n" + text.takeLast(NANO_TAIL_CHARS)
        }

    /**
     * 摘要正文。首行（"屏幕 s7 · … 共 N 项" 这类结构行）原样留在最前面 —— 那是模型下一步
     * 动作要用的屏幕号/表头，压缩正文没有理由把它也一起吞掉。
     */
    // l10n:keep agent tool result
    private fun summarized(points: String, original: Int, firstLine: String): String = buildString {
        append(firstLine).append('\n')
        append("[本地摘要·Gemini Nano] 原文 ").append(original).append(" 字，下面是要点。")
        append("要点只基于原文前 ").append(NANO_HEAD_CHARS).append(" 字与最后 ")
        append(NANO_TAIL_CHARS).append(" 字，中间那段没有看。")
        append("细节没有全部进上下文：要原文就重新读这一屏，或用更小的 max_pages 分批 collect。\n")
        append(points)
    }

    // l10n:keep agent tool result
    private fun truncated(text: String, original: Int, maxChars: Int, reason: String): String {
        val head = maxChars * 3 / 5
        val tail = maxChars / 5
        val omitted = original - head - tail
        return buildString {
            append("[本地摘要·截断] 原文 ").append(original).append(" 字，").append(reason)
            append("，退化为首尾截断：下面是开头 ").append(head).append(" 字与结尾 ").append(tail)
            append(" 字。要原文就重新读这一屏，或用更小的 max_pages 分批 collect。\n")
            append(text, 0, head)
            append("\n…（中间省略 ").append(omitted).append(" 字）…\n")
            append(text, original - tail, original)
        }
    }
}
