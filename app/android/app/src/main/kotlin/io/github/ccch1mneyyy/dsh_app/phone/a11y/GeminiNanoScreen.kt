package io.github.ccch1mneyyy.dsh_app.phone.a11y

import android.content.Context
import android.graphics.Bitmap
import android.util.Log
import com.google.mlkit.genai.common.DownloadCallback
import com.google.mlkit.genai.common.FeatureStatus
import com.google.mlkit.genai.common.GenAiException
import com.google.mlkit.genai.imagedescription.ImageDescriber
import com.google.mlkit.genai.imagedescription.ImageDescriberOptions
import com.google.mlkit.genai.imagedescription.ImageDescription
import com.google.mlkit.genai.imagedescription.ImageDescriptionRequest
import io.github.ccch1mneyyy.dsh_app.mlkit.MlKitRuntime
import java.util.concurrent.TimeUnit

/**
 * 本地屏幕理解：用 **Gemini Nano（AICore）** 给截图生成一句话描述，纯端上推理。
 *
 * 为什么是它：Pixel 上的 Gemini Nano 通过 ML Kit GenAI 的 Image Description 暴露，
 * 由 AICore 在 Tensor 上跑，**不联网、不花 token、不出设备**；这正是"本地识别屏幕"。
 * 它补的是节点树与 OCR 都给不出的东西：这一屏**看起来**是什么、在做什么。
 *
 * 三条纪律：
 *  1. **不下载就不跑**：`FeatureStatus.DOWNLOADABLE` 时只回报状态，不在读屏路径上偷偷下模型
 *     （几十 MB，用户流量/电量都不该被一次读屏消费掉）。下载由设置页显式触发。
 *  2. **有超时**：读屏是热路径，超时就返回原因，绝不让一次读屏卡住整个动作链。
 *  3. **失败只说原因**：模型不可用、隐私校验失败、超时，都原样回给调用方，
 *     不编一句"看起来是……"糊过去。
 */
internal object GeminiNanoScreen {

    private const val TAG = "GeminiNanoScreen"
    private const val DEFAULT_TIMEOUT_MS = 6000L
    /** 读屏路径上最多等这么久，等不到就不说（不阻塞动作队列）。 */
    private const val WAIT_MS = 4000L
    private const val INFER_MS = 3500L
    private const val STATUS_TTL_MS = 30_000L

    sealed class Result {
        /** 描述成功。`text` 是模型输出（一句话左右的屏幕说明）。 */
        data class Described(val text: String) : Result()

        /** 模型在设备上但没有下载；`download` 为 true 表示可以显式下载。 */
        data object Downloadable : Result()

        /** 正在下载（别重复触发）。 */
        data object Downloading : Result()

        /** 这台设备/系统不支持（没 AICore、区域不支持等）。 */
        data object Unsupported : Result()

        /** 这次没成功：超时、模型报错、隐私校验不过 —— 带上原因，调用方决定怎么说。 */
        data class Failed(val reason: String) : Result()
    }

    @Volatile private var client: ImageDescriber? = null

    /** 应用级 Context：`PhoneCore` 拿不到 Activity，这里存一份只用于建客户端。 */
    @Volatile private var appContext: Context? = null

    /** 状态缓存：一次会话里几乎不变，热路径上不必每次都问 AICore。 */
    @Volatile private var cachedStatus: Int = -1
    @Volatile private var cachedAtMs: Long = 0L

    /** 由启动路径调用一次（MainActivity）；不初始化也能用，只是首次会报"未就绪"。 */
    fun install(context: Context) {
        appContext = context.applicationContext
    }

    private fun requireContext(): Context =
        appContext ?: throw IllegalStateException("GeminiNanoScreen.install() 还没调用")

    /**
     * ML Kit 的自动初始化 provider 在本应用的清单里被**故意移除**了（启动路径不收第三方的
     * ContentProvider），所以这里必须在建客户端前显式初始化一次 —— 否则会拿到
     * `IllegalStateException: MlKitContext has not been initialized`。
     */
    private fun client(context: Context): ImageDescriber {
        client?.let { return it }
        return synchronized(this) {
            client ?: run {
                MlKitRuntime.initialize(context.applicationContext)
                ImageDescription.getClient(
                    ImageDescriberOptions.builder(context.applicationContext).build(),
                ).also { client = it }
            }
        }
    }

    /** 当前状态（不触发下载）。读屏路径与设置页共用这一个判断。 */
    fun status(context: Context): Int = try {
        val now = android.os.SystemClock.elapsedRealtime()
        val cached = cachedStatus
        // 状态在一次会话里几乎不变，读屏热路径上没必要每次都问 AICore。
        if (cached >= 0 && now - cachedAtMs < STATUS_TTL_MS) cached else {
            val fresh = client(context).checkFeatureStatus().get(3, TimeUnit.SECONDS)
            cachedStatus = fresh
            cachedAtMs = now
            fresh
        }
    } catch (e: Exception) {
        Log.w(TAG, "checkFeatureStatus failed", e)
        FeatureStatus.UNAVAILABLE
    }

    /** 显式下载（设置页的按钮用它；读屏路径不调）。 */
    fun download(context: Context, onDone: (Boolean) -> Unit) {
        try {
            client(context).downloadFeature(object : DownloadCallback {
                override fun onDownloadStarted(bytesToDownload: Long) {}
                override fun onDownloadFailed(e: GenAiException) {
                    Log.w(TAG, "download failed", e)
                    onDone(false)
                }
                override fun onDownloadProgress(totalBytesDownloaded: Long) {}
                override fun onDownloadCompleted() { onDone(true) }
            })
        } catch (e: Exception) {
            Log.w(TAG, "download threw", e)
            onDone(false)
        }
    }

    /**
     * 描述一张屏幕截图。**阻塞**调用（读屏本来就是同步路径），但有超时。
     * 调用方在后台线程用，别放在主线程。
     */
    fun describe(context: Context, bitmap: Bitmap, timeoutMs: Long = DEFAULT_TIMEOUT_MS): Result {
        val status = status(context)
        when (status) {
            FeatureStatus.UNAVAILABLE -> return Result.Unsupported
            FeatureStatus.DOWNLOADABLE -> return Result.Downloadable
            FeatureStatus.DOWNLOADING -> return Result.Downloading
        }
        return try {
            val request = ImageDescriptionRequest.builder(bitmap).build()
            val result = client(context).runInference(request).get(timeoutMs, TimeUnit.MILLISECONDS)
            val text = result.description.trim()
            if (text.isEmpty()) Result.Failed("empty description") else Result.Described(text)
        } catch (e: Exception) {
            // 超时也走这里：不重试、不降级成编造，交给调用方如实说明。
            Result.Failed(e.javaClass.simpleName + ": " + (e.message ?: "no message"))
        }
    }

    /** 给模型看的一行；不可用时也如实说为什么。 */
    fun line(bitmap: Bitmap?): String? {
        if (bitmap == null) return null
        val context = appContext ?: return null
        // 读屏走 SerialWorker：这里最多等 WAIT_MS，等不到就不说 —— 让结构行如实表达，
        // 而不是让整个动作队列陪一次推理一起卡住。
        var outcome: Result? = null
        val worker = Thread { outcome = describe(context, bitmap, INFER_MS) }
        worker.isDaemon = true
        worker.priority = Thread.MIN_PRIORITY
        worker.start()
        worker.join(WAIT_MS)
        return when (val r = outcome) {
            null -> null
            is Result.Described -> "[本地理解·Gemini Nano] ${r.text}"
            Result.Downloadable -> "[本地理解] 端上模型还没下载（设置 → 本地模型里可下载）"
            Result.Downloading -> "[本地理解] 端上模型正在下载，稍后再看"
            Result.Unsupported -> null // 这台设备没这个能力：不啰嗦，别占模型上下文
            is Result.Failed -> "[本地理解] 这次没跑成：${r.reason}"
        }
    }
}
