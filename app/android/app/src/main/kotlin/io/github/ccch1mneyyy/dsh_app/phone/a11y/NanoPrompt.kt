package io.github.ccch1mneyyy.dsh_app.phone.a11y

import android.content.Context
import android.graphics.Bitmap
import android.util.Log
import com.google.mlkit.common.sdkinternal.MlKitContext
import com.google.mlkit.genai.common.FeatureStatus
import com.google.mlkit.genai.prompt.Feature
import com.google.mlkit.genai.prompt.GenerateContentRequest
import com.google.mlkit.genai.prompt.Generation
import com.google.mlkit.genai.prompt.GenerationConfig
import com.google.mlkit.genai.prompt.ModelConfig
import com.google.mlkit.genai.prompt.ModelPreference
import com.google.mlkit.genai.prompt.ModelReleaseStage
import com.google.mlkit.genai.prompt.ImagePart
import com.google.mlkit.genai.prompt.SystemInstruction
import com.google.mlkit.genai.prompt.TextPart
import com.google.mlkit.genai.prompt.generateContentRequest
import com.google.mlkit.genai.prompt.java.GenerativeModelFutures
import io.github.ccch1mneyyy.dsh_app.mlkit.MlKitRuntime
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.TimeUnit

/**
 * 本地**结构化**屏幕理解：用 `com.google.mlkit:genai-prompt`（Gemini Nano / AICore 的自由提示词接口）
 * 把一屏的界面文本（可带截图）压成一个固定形状的 JSON：
 *
 * ```
 * {"kind":"permission|payment|login|dialog|form|list|player|home|page",
 *  "title":"…","actions":["…"],"risk":"none|sensitive|irreversible"}
 * ```
 *
 * 与 [GeminiNanoScreen]（一句话描述）的分工：那个回答「这一屏看起来是什么」，
 * 这个回答「**这是什么类型的界面、能点哪些、危险到什么程度**」—— 形状固定，机器可判。
 *
 * 客户端怎么来的（`GenerativeModel` 没有公开构造器，工厂是 Kotlin `object`）：
 * `Generation.getClient()` → `GenerativeModelFutures.from(model)`，于是全套 suspend API
 * 都能用 `.get(timeout)` 同步等 —— 与同目录其它 Nano 封装一样，业务路径是阻塞的。
 *
 * 四条纪律（和 [GeminiNanoScreen]、[NanoTasks] 一致）：
 *  1. **不下载就不跑**：`DOWNLOADABLE` 只回报，不在读屏热路径上偷偷下模型。
 *  2. **有超时**：7 秒；超时返回原因，绝不让一次读屏卡住整条动作链。
 *  3. **不编造**：不可用、报错、超时都只说原因；读不到就返回 null，不糊一句假的 JSON。
 *  4. **JSON 宁可不用也不硬编**：模型给的形状不对就退回原始文本，并把原因记进日志。
 */
internal object NanoPrompt {

    private const val TAG = "NanoPrompt"

    /** 生成超时：6–8 秒是读屏热路径能忍的上限。 */
    private const val TIMEOUT_MS = 7000L

    /** 状态/特性探测超时：探测比生成便宜得多，别让探测本身拖慢。 */
    private const val PROBE_TIMEOUT_MS = 3000L

    /** 输入上限：一屏节点树的文本远小于此，超出的尾巴不要，省 token 也省时间。 */
    private const val MAX_INPUT_CHARS = 4000

    /** 输出上限：本 schema 大约 60–120 token，256 足够，超了就是模型跑偏。 */
    private const val MAX_OUTPUT_TOKENS = 256

    private const val MAX_TITLE_CHARS = 60
    private const val MAX_ACTIONS = 5
    private const val MAX_ACTION_CHARS = 40

    private val KINDS = setOf("permission", "payment", "login", "dialog", "form", "list", "player", "home", "page")
    private val RISKS = setOf("none", "sensitive", "irreversible")

    /** 角色与输出契约。系统提示词不可用时这段会并入用户提示词（见 [buildRequest]）。 */
    private val RULES = """
        你是「手机屏幕阅读器」：只判断这一屏是什么、能点什么、有多危险，然后输出一个 JSON 对象。

        只输出 JSON，不要解释、不要 Markdown 代码块、不要任何前后缀。键固定这四个：
        {"kind":"...","title":"...","actions":["..."],"risk":"..."}

        kind 只能取其中一个：permission、payment、login、dialog、form、list、player、home、page
        risk 只能取其中一个：
          none          看一眼、浏览、普通点按
          sensitive     涉及个人信息、权限授予、编辑或发送内容、付款确认之前的环节
          irreversible  立刻花钱、转账、删除、卸载、发布、授予长期权限、提交后无法撤回
        title：不超过 20 字，优先用界面自己的措辞；没有标题就概括这一屏的作用。
        actions：0 到 5 条，每条不超过 12 字，优先用按钮原文；看不出可点的动作就留空数组。
        看不到的信息不要猜；文本和截图冲突时以截图为准。
    """.trimIndent()

    /** 一次尝试的结果。对外两个入口（[readScreen]/[line]）共用，形状只有一份。 */
    private sealed class Outcome {
        /** 通过校验的规范化 JSON。 */
        data class Json(val json: String) : Outcome()

        /** 模型答了，但不是合法 JSON：保留原始文本，不丢信息。 */
        data class Raw(val text: String) : Outcome()

        data object Downloadable : Outcome()
        data object Downloading : Outcome()
        data object Unsupported : Outcome()
        data class Failed(val reason: String) : Outcome()
    }

    @Volatile private var model: GenerativeModelFutures? = null

    /** 应用级 Context：`readScreen` 没有 Context 参数，这里存一份只用于建客户端。 */
    @Volatile private var appContext: Context? = null

    /** `getAvailableFeatures()` 只探一次；-1 表示还没探到。 */
    @Volatile private var features: Set<Int>? = null

    /** 由启动路径调用一次；不调用也能用，只要 ML Kit 已被别的 Nano 封装初始化过。 */
    fun install(context: Context) {
        appContext = context.applicationContext
    }

    /**
     * 建客户端用的 Context。
     *
     * ML Kit 的自动初始化 provider 在本应用的清单里被**故意移除**了（启动路径不收第三方的
     * ContentProvider），所以 `Generation` 内部拿 Context 只能走 `MlKitContext` ——
     * 它得先被 `MlKitRuntime.initialize()` 初始化过：本应用启动时 [GeminiNanoScreen.status]
     * 就会把它带起来，所以这里通常拿得到；拿不到就如实返回 null，不猜。
     */
    private fun context(): Context? =
        appContext ?: runCatching { MlKitContext.getInstance().applicationContext }.getOrNull()

    /**
     * 建客户端。**默认请求预览模型**（`ModelReleaseStage.PREVIEW`）。
     *
     * 先试稳定版：预览权重在这台机器上没下发（连 Google 自己的 AICore App 都报 code 8），\n     * 稳定版才是能真跑的那条；下面的注释保留当初为什么试过 preview。\n     *\n     * 原因（实测）：稳定版提示词适配器在侧载安装的 App 上拿不到 —— `checkStatus` 永远是
     * DOWNLOADABLE，`downloadFeature` 调进去零回调。而设备开启「AICore Developer Preview」
     * 之后，预览模型对设备上的应用是放开的（官方文档原话：unlocks preview models both inside
     * the AICore app and for apps on your device that request preview models）。
     *
     * 预览不可用时不影响兜底：拿不到状态就如实返回，上层已有降级路径。
     */
    private fun client(context: Context): GenerativeModelFutures {
        model?.let { return it }
        return synchronized(this) {
            model ?: run {
                MlKitRuntime.initialize(context.applicationContext)
                val cfg = GenerationConfig.builder().apply {
                    modelConfig = ModelConfig.builder().apply {
                        releaseStage = ModelReleaseStage.STABLE
                        preference = ModelPreference.FAST
                    }.build()
                }.build()
                GenerativeModelFutures.from(Generation.getClient(cfg)).also { model = it }
            }
        }
    }

    /** 当前状态（`FeatureStatus` 的 0/1/2/3，不触发下载）。 */
    fun checkStatus(): Int {
        val ctx = context() ?: run {
            Log.w(TAG, "checkStatus: 没有 Context（ML Kit 未初始化，也没人调用 NanoPrompt.install()）")
            return FeatureStatus.UNAVAILABLE
        }
        return try {
            client(ctx).checkStatus().get(PROBE_TIMEOUT_MS, TimeUnit.MILLISECONDS)
        } catch (e: Exception) {
            Log.w(TAG, "checkStatus failed", e)
            FeatureStatus.UNAVAILABLE
        }
    }

    /** 一行状态，写进启动日志/设置页。 */
    fun statusLine(): String {
        val names = mapOf(
            FeatureStatus.UNAVAILABLE to "UNAVAILABLE",
            FeatureStatus.DOWNLOADABLE to "DOWNLOADABLE",
            FeatureStatus.DOWNLOADING to "DOWNLOADING",
            FeatureStatus.AVAILABLE to "AVAILABLE",
        )
        val status = checkStatus()
        val available = features?.joinToString(",") { name(it) } ?: "未探测"
        return "prompt=${names[status] ?: status}, features=[$available]"
    }

    private fun name(feature: Int): String = when (feature) {
        Feature.SYSTEM_PROMPT -> "SYSTEM_PROMPT"
        Feature.THINKING_MODE -> "THINKING_MODE"
        Feature.PREFIX_CACHING -> "PREFIX_CACHING"
        Feature.STRUCTURED_OUTPUT -> "STRUCTURED_OUTPUT"
        Feature.FUNCTION_CALLING -> "FUNCTION_CALLING"
        else -> feature.toString()
    }

    /**
     * 读一屏，返回**规范化后的 JSON 字符串**。
     *
     * `null` 表示这次没有可用结果：模型不可用/没下载/超时/答不出东西。
     * 想知道原因用 [line]（它会把原因写进返回值）。
     *
     * 阻塞调用，有 7 秒超时；调用方在后台线程用，别放主线程。
     */
    fun readScreen(text: String, bitmap: Bitmap? = null): String? = when (val outcome = attempt(text, bitmap)) {
        is Outcome.Json -> outcome.json
        is Outcome.Raw -> outcome.text
        else -> null
    }

    /** 给模型/日志看的一行：成功给 JSON，失败给原因。 */
    fun line(text: String, bitmap: Bitmap? = null): String? = when (val outcome = attempt(text, bitmap)) {
        is Outcome.Json -> "[屏幕结构] ${outcome.json}"
        is Outcome.Raw -> "[屏幕结构·未通过 JSON 校验] ${outcome.text}"
        Outcome.Downloadable -> "[屏幕结构] 端上提示词模型还没下载（设置里显式下载后才能用）"
        Outcome.Downloading -> "[屏幕结构] 端上提示词模型正在下载，稍后再看"
        Outcome.Unsupported -> null
        is Outcome.Failed -> "[屏幕结构] 这次没跑成：${outcome.reason}"
    }

    /** 显式下载（设置页按钮用它；读屏路径不调）。 */
    fun download(onDone: (Boolean) -> Unit) {
        val ctx = context()
        if (ctx == null) {
            Log.w(TAG, "download: 没有 Context（install 未调用）")
            onDone(false)
            return
        }
        // 逐步打日志：这条链之前"一声不响"地卡住过 —— 建模型和 downloadFeature 都可能长时间阻塞，
        // 不埋点就只能靠猜是哪一步。
        Log.i(TAG, "download: begin (task=prompt)")
        val futures = try {
            val t0 = System.currentTimeMillis()
            val f = client(ctx)
            Log.i(TAG, "download: client ready in ${System.currentTimeMillis() - t0}ms")
            f
        } catch (e: Throwable) {
            Log.w(TAG, "download: 建客户端失败", e)
            onDone(false)
            return
        }
        try {
            Log.i(TAG, "download: 调 downloadFeature")
            futures.download(object : com.google.mlkit.genai.common.DownloadCallback {
                override fun onDownloadStarted(bytesToDownload: Long) {
                    Log.i(TAG, "download started, bytes=$bytesToDownload")
                }
                override fun onDownloadProgress(totalBytesDownloaded: Long) {
                    Log.i(TAG, "download progress=$totalBytesDownloaded")
                }
                override fun onDownloadFailed(e: com.google.mlkit.genai.common.GenAiException) {
                    Log.w(TAG, "download failed", e)
                    onDone(false)
                }
                override fun onDownloadCompleted() {
                    Log.i(TAG, "download completed")
                    features = null // 下载后能力集可能变了，重新探
                    onDone(true)
                }
            })
        } catch (e: Exception) {
            Log.w(TAG, "download threw", e)
            onDone(false)
        }
    }

    private fun attempt(text: String, bitmap: Bitmap?): Outcome {
        val body = text.trim().take(MAX_INPUT_CHARS)
        if (body.isEmpty() && bitmap == null) return Outcome.Failed("没有输入（既没界面文本也没截图）")
        val ctx = context() ?: return Outcome.Failed("没有 Context：ML Kit 未初始化，NanoPrompt.install() 也没调用")

        val status = try {
            client(ctx).checkStatus().get(PROBE_TIMEOUT_MS, TimeUnit.MILLISECONDS)
        } catch (e: Exception) {
            return Outcome.Failed("checkStatus: " + (e.message ?: e.javaClass.simpleName))
        }
        when (status) {
            FeatureStatus.DOWNLOADABLE -> {
                Log.i(TAG, "checkStatus=DOWNLOADABLE：不自动下载")
                return Outcome.Downloadable
            }
            FeatureStatus.DOWNLOADING -> {
                Log.i(TAG, "checkStatus=DOWNLOADING：等在跑，别重复触发")
                return Outcome.Downloading
            }
            FeatureStatus.AVAILABLE -> Unit
            else -> {
                Log.i(TAG, "checkStatus=UNAVAILABLE：这台机器没有这个能力")
                return Outcome.Unsupported
            }
        }

        val available = capabilities(ctx)
        val systemPrompt = Feature.SYSTEM_PROMPT in available
        // STRUCTURED_OUTPUT 的形状是 `generateContent(GenerateTypedContentRequest<T>)`，靠 KClass 反射
        // 建 schema —— 那要求目标类是 @Serializable 且工程上了 kotlinx-serialization 编译器插件。
        // 本工程没有，所以这里只用能力探测做日志，JSON 由提示词约束 + 本地校验兜住。
        if (Feature.STRUCTURED_OUTPUT in available) {
            Log.i(TAG, "STRUCTURED_OUTPUT 可用，但 typed API 需要 @Serializable 目标类；本工程按提示词约束走")
        }

        val request = buildRequest(body, bitmap, systemPrompt)
        val raw = try {
            client(ctx).generateContent(request).get(TIMEOUT_MS, TimeUnit.MILLISECONDS)
        } catch (e: Exception) {
            // 超时也走这里：不重试、不降级成编造。
            return Outcome.Failed(e.javaClass.simpleName + ": " + (e.message ?: "no message"))
        }

        val answer = raw.candidates.firstOrNull()?.text?.trim().orEmpty()
        if (answer.isEmpty()) return Outcome.Failed("模型返回了空候选（finishReason 之外没有内容）")
        val normalized = normalize(answer)
        if (normalized == null) {
            Log.w(TAG, "输出不是约定形状，保留原始文本：${answer.take(200)}")
            return Outcome.Raw(answer)
        }
        Log.i(TAG, "ok: kind/risk=${kindRisk(normalized)}")
        return Outcome.Json(normalized)
    }

    /** 能力集合只探一次（每次读屏都探会白白多一次 IPC）。 */
    private fun capabilities(context: Context): Set<Int> {
        features?.let { return it }
        return try {
            val list = client(context).getAvailableFeatures().get(PROBE_TIMEOUT_MS, TimeUnit.MILLISECONDS)
            (list?.toSet() ?: emptySet()).also { features = it }
        } catch (e: Exception) {
            Log.w(TAG, "getAvailableFeatures failed", e)
            emptySet()
        }
    }

    private fun buildRequest(body: String, bitmap: Bitmap?, systemPrompt: Boolean): GenerateContentRequest {
        val screen = "当前这一屏的界面文本：\n<<<\n" + body.ifEmpty { "(没有文本节点，只有截图)" } + "\n>>>"
        val instruction = SystemInstruction(RULES)
        val user = if (systemPrompt) screen else RULES + "\n\n" + screen
        return when {
            systemPrompt && bitmap != null -> generateContentRequest(instruction, ImagePart(bitmap), TextPart(user)) { tune(this) }
            systemPrompt -> generateContentRequest(instruction, TextPart(user)) { tune(this) }
            bitmap != null -> generateContentRequest(ImagePart(bitmap), TextPart(user)) { tune(this) }
            else -> generateContentRequest(TextPart(user)) { tune(this) }
        }
    }

    /**
     * 低温度 + 关思考：这一屏要的是照着 schema 抄，不是创作。
     * （注意：`GenerationConfig` 只装 executor 和 `ModelConfig`，温度/上限是**请求级**参数。）
     */
    private fun tune(builder: GenerateContentRequest.Builder) {
        builder.temperature = 0.1f
        builder.maxOutputTokens = MAX_OUTPUT_TOKENS
        builder.enableThinking = false
    }

    /**
     * 校验 + 规范化：`kind`/`risk` 必须在枚举内，`title`/`actions` 归一化后重新拼一份
     * 固定键序的 JSON。形状不对返回 null（调用方保留原始文本）。
     */
    private fun normalize(raw: String): String? {
        val start = raw.indexOf('{')
        val end = raw.lastIndexOf('}')
        if (start < 0 || end <= start) return null
        return try {
            val json = JSONObject(raw.substring(start, end + 1))
            val kind = json.optString("kind").trim().lowercase()
            val risk = json.optString("risk").trim().lowercase()
            if (kind !in KINDS || risk !in RISKS) return null
            val title = json.optString("title").trim().take(MAX_TITLE_CHARS)
            val actions = JSONArray()
            val rawActions = json.optJSONArray("actions")
            if (rawActions != null) {
                for (i in 0 until minOf(rawActions.length(), MAX_ACTIONS)) {
                    val action = rawActions.optString(i).trim().take(MAX_ACTION_CHARS)
                    if (action.isNotEmpty()) actions.put(action)
                }
            }
            JSONObject()
                .put("kind", kind)
                .put("title", title)
                .put("actions", actions)
                .put("risk", risk)
                .toString()
        } catch (e: Exception) {
            null
        }
    }

    private fun kindRisk(json: String): String = try {
        val parsed = JSONObject(json)
        parsed.optString("kind") + "/" + parsed.optString("risk")
    } catch (e: Exception) {
        "?"
    }
}
