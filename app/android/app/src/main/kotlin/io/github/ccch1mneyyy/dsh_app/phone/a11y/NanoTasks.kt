package io.github.ccch1mneyyy.dsh_app.phone.a11y

import android.content.Context
import android.util.Log
import com.google.mlkit.genai.common.FeatureStatus
import com.google.mlkit.genai.proofreading.Proofreader
import com.google.mlkit.genai.proofreading.Proofreading
import com.google.mlkit.genai.proofreading.ProofreadingRequest
import com.google.mlkit.genai.proofreading.ProofreaderOptions
import com.google.mlkit.genai.rewriting.Rewriter
import com.google.mlkit.genai.rewriting.RewriterOptions
import com.google.mlkit.genai.rewriting.Rewriting
import com.google.mlkit.genai.rewriting.RewritingRequest
import com.google.mlkit.genai.summarization.Summarization
import com.google.mlkit.genai.summarization.SummarizationRequest
import com.google.mlkit.genai.summarization.Summarizer
import com.google.mlkit.genai.summarization.SummarizerOptions
import io.github.ccch1mneyyy.dsh_app.mlkit.MlKitRuntime
import java.util.concurrent.TimeUnit

/**
 * Gemini Nano 的**任务 API 合集**（除图片描述外）：摘要、校对、改写。
 *
 * 这三个是"预配置任务"：底层同一个 Gemini Nano，各自带一个小的 LoRA 适配器，
 * 输出形态固定（摘要 1–3 条、改写只能选预定义风格），但**不用自己写提示词**，
 * 也不吃 token、不出设备。图片描述在 [GeminiNanoScreen]。
 *
 * 共同纪律（和 GeminiNanoScreen 一致）：
 *   · 不下载就不跑：DOWNLOADABLE 只回报，不在业务路径上偷偷下模型
 *   · 有超时：这些调用都在主路径旁边，卡住就是功能坏掉
 *   · 失败说原因，不编造结果
 */
internal object NanoTasks {

    private const val TAG = "NanoTasks"

    /** 摘要的 ARTICLE 输入类型下限（实测：低于它 AICore 直接拒）。 */
    const val MIN_SUMMARY_CHARS = 400

    enum class Task(val label: String) { summary("摘要"), proofread("校对"), rewrite("改写") }

    @Volatile private var summarizer: Summarizer? = null
    @Volatile private var proofreader: Proofreader? = null
    @Volatile private var rewriter: Rewriter? = null

    private fun summarizer(context: Context): Summarizer {
        summarizer?.let { return it }
        return synchronized(this) {
            summarizer ?: run {
                MlKitRuntime.initialize(context.applicationContext)
                Summarization.getClient(
                    SummarizerOptions.builder(context.applicationContext).build(),
                ).also { summarizer = it }
            }
        }
    }

    private fun proofreader(context: Context): Proofreader {
        proofreader?.let { return it }
        return synchronized(this) {
            proofreader ?: run {
                MlKitRuntime.initialize(context.applicationContext)
                Proofreading.getClient(
                    ProofreaderOptions.builder(context.applicationContext).build(),
                ).also { proofreader = it }
            }
        }
    }

    private fun rewriter(context: Context): Rewriter {
        rewriter?.let { return it }
        return synchronized(this) {
            rewriter ?: run {
                MlKitRuntime.initialize(context.applicationContext)
                Rewriting.getClient(
                    RewriterOptions.builder(context.applicationContext).build(),
                ).also { rewriter = it }
            }
        }
    }

    /** 各任务在这台机器上的状态（不触发下载）。启动时打一行，便于排障。 */
    fun status(context: Context): Map<Task, Int> = buildMap {
        put(Task.summary, probe { summarizer(context).checkFeatureStatus().get(3, TimeUnit.SECONDS) })
        put(Task.proofread, probe { proofreader(context).checkFeatureStatus().get(3, TimeUnit.SECONDS) })
        put(Task.rewrite, probe { rewriter(context).checkFeatureStatus().get(3, TimeUnit.SECONDS) })
    }

    private fun probe(block: () -> Int): Int = try {
        block()
    } catch (e: Exception) {
        Log.w(TAG, "status probe failed", e)
        FeatureStatus.UNAVAILABLE
    }

    /**
     * 显式下载某个任务的适配器（Gemini Nano 本体在，缺的只是这个任务的 LoRA）。
     * 只由用户动作触发，业务路径永不自动下载。
     */
    fun download(context: Context, task: Task, onDone: (Boolean) -> Unit) {
        val callback = object : com.google.mlkit.genai.common.DownloadCallback {
            override fun onDownloadStarted(bytesToDownload: Long) {
                Log.i(TAG, "download ${task.label} started, bytes=$bytesToDownload")
            }
            override fun onDownloadProgress(totalBytesDownloaded: Long) {
                Log.i(TAG, "download ${task.label} progress=$totalBytesDownloaded")
            }
            override fun onDownloadFailed(e: com.google.mlkit.genai.common.GenAiException) {
                Log.w(TAG, "download ${task.label} failed", e)
                onDone(false)
            }
            override fun onDownloadCompleted() {
                Log.i(TAG, "download ${task.label} completed")
                onDone(true)
            }
        }
        try {
            when (task) {
                Task.summary -> summarizer(context).downloadFeature(callback)
                Task.proofread -> proofreader(context).downloadFeature(callback)
                Task.rewrite -> rewriter(context).downloadFeature(callback)
            }
        } catch (e: Exception) {
            Log.w(TAG, "download ${task.label} threw", e)
            onDone(false)
        }
    }

    /** 摘要：把长文压到 1–3 条要点。不可用时返回 null（调用方回退到原文截断）。 */
    fun summarize(context: Context, text: String, timeoutMs: Long = 8000): String? {
        val input = text.trim()
        // 实测约束：ARTICLE 输入类型要求 ≥400 字，短了 AICore 直接拒（GenAiException）。
        // 与其让它抛出来变一个含糊的 null，不如在这里就说清楚。
        if (input.length < MIN_SUMMARY_CHARS) {
            Log.i(TAG, "summarize skipped: ${input.length} < $MIN_SUMMARY_CHARS chars")
            return null
        }
        if (probe { summarizer(context).checkFeatureStatus().get(3, TimeUnit.SECONDS) } != FeatureStatus.AVAILABLE) return null
        return try {
            val request = SummarizationRequest.builder(input).build()
            summarizer(context).runInference(request).get(timeoutMs, TimeUnit.MILLISECONDS).summary.trim().ifEmpty { null }
        } catch (e: Exception) {
            Log.w(TAG, "summarize failed", e)
            null
        }
    }

    /** 校对：返回第一条建议文本（通常是唯一一条）。不可用/无建议时返回 null。 */
    fun proofread(context: Context, text: String, timeoutMs: Long = 8000): String? {
        val input = text.trim()
        if (input.isEmpty()) return null
        if (probe { proofreader(context).checkFeatureStatus().get(3, TimeUnit.SECONDS) } != FeatureStatus.AVAILABLE) return null
        return try {
            val request = ProofreadingRequest.builder(input).build()
            val result = proofreader(context).runInference(request).get(timeoutMs, TimeUnit.MILLISECONDS)
            result.results.singleOrNull()?.text?.trim()?.ifEmpty { null }
        } catch (e: Exception) {
            Log.w(TAG, "proofread failed", e)
            null
        }
    }

    /** 改写：`outputType` 用 RewritingRequest 里的常量；不可用时返回 null。 */
    fun rewrite(context: Context, text: String, timeoutMs: Long = 8000): String? {
        val input = text.trim()
        if (input.isEmpty()) return null
        if (probe { rewriter(context).checkFeatureStatus().get(3, TimeUnit.SECONDS) } != FeatureStatus.AVAILABLE) return null
        return try {
            val request = RewritingRequest.builder(input).build()
            val result = rewriter(context).runInference(request).get(timeoutMs, TimeUnit.MILLISECONDS)
            result.results.firstOrNull()?.text?.trim()?.ifEmpty { null }
        } catch (e: Exception) {
            Log.w(TAG, "rewrite failed", e)
            null
        }
    }

    /** 一句话报告，写进日志/设置页。 */
    fun statusLine(context: Context): String {
        val names = mapOf(0 to "UNAVAILABLE", 1 to "DOWNLOADABLE", 2 to "DOWNLOADING", 3 to "AVAILABLE")
        return status(context).entries.joinToString(", ") { "${it.key.label}=${names[it.value] ?: it.value}" }
    }
}
