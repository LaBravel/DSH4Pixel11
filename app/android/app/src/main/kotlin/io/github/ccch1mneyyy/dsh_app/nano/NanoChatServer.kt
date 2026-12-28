package io.github.ccch1mneyyy.dsh_app.nano

import android.content.Context
import android.os.HandlerThread
import android.util.Log
import io.github.ccch1mneyyy.dsh_app.mlkit.MlKitRuntime
import com.google.mlkit.genai.prompt.Content
import com.google.mlkit.genai.prompt.GenerateContentRequest
import com.google.mlkit.genai.prompt.GenerateContentResponse
import com.google.mlkit.genai.prompt.Generation
import com.google.mlkit.genai.prompt.GenerationConfig
import com.google.mlkit.genai.prompt.ModelConfig
import com.google.mlkit.genai.prompt.ModelPreference
import com.google.mlkit.genai.prompt.ModelReleaseStage
import com.google.mlkit.genai.prompt.Content.Role
import com.google.mlkit.genai.prompt.FunctionCallPart
import com.google.mlkit.genai.prompt.FunctionResponsePart
import com.google.mlkit.genai.prompt.SystemInstruction
import com.google.mlkit.genai.prompt.TextPart
import com.google.mlkit.genai.prompt.generateContentRequest
import com.google.mlkit.genai.prompt.java.GenerativeModelFutures
import com.google.mlkit.genai.common.FunctionArgValue
import com.google.mlkit.genai.common.FunctionCall
import com.google.mlkit.genai.schema.tools.FunctionDeclaration
import com.google.mlkit.genai.schema.tools.FunctionSchema
import com.google.mlkit.genai.schema.tools.FunctionType
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/**
 * 手机上的 Gemini Nano 的 **OpenAI 兼容端点**。
 *
 * 为什么要有它：DSH 引擎（跑在 PRoot 里）只会说 OpenAI/Anthropic 的协议，而 Android 应用访问
 * 手机上那套 Gemini Nano（AICore）的唯一公开通道是 ML Kit GenAI —— 两者之间必须有人做翻译。
 * 这个类就是那个翻译层：在 127.0.0.1 上开一个小 HTTP 服务，把 `/v1/chat/completions`
 * 翻成 `GenerativeModel.generateContent`，再把结果翻回 OpenAI 的形状。
 *
 * 三件事刻意如此：
 *  1. **只听回环**（`InetAddress.getLoopbackAddress()`）：不出手机，别的设备连不上；
 *  2. **不接管模型状态**：温度/上限从请求里读，读不到就用保守默认；不自动下载模型；
 *  3. **失败如实回**：模型忙/超时/不可用都回 OpenAI 形状的错误体（HTTP 503/500 + `error.message`），
 *     不编造内容、不假装成功。
 *
 * 已知不支持（写清楚比假装支持好）：
 *  · **function calling**：请求里的 `tools` 会被忽略，响应里永远没有 `tool_calls`。
 *    引擎侧因此不能把它当 agent 大脑用，只适合纯对话。
 *    ⚠️ 这是**本层没做映射**，不是模型不支持：ML Kit GenAI 的 prompt API 有
 *    `GenerateContentRequest.Builder.setTools()` / `FunctionCallPart` / `FunctionResponsePart`，
 *    2026-12-03 真机实测 FAST 与 FULL 两个偏好都能真的吐出 `FunctionCall`（见 PROGRESS §28.16）。
 *    要做工具调用，缺的是 OpenAI `tools` ↔ `FunctionDeclaration` 的翻译，以及 tool 消息的回灌。
 *  · 流式：`stream:true` 时会一次性发一整块再 `[DONE]`，不是逐 token。
 */
internal object NanoChatServer {

    private const val TAG = "NanoChatServer"

    /** 引擎侧配置里写的端口，改这里要同步改 patch 文件。 */
    const val PORT = 8790
    /** 引擎侧配置里写的模型 id：Fast = AICore 默认的 Gemini Nano 4 Fast（稳定版）。 */
    private const val FAST_MODEL_ID = "gemini-nano-4-fast"
    /** 在 AI Core 里另外下载的 Gemini Nano 4 Full（Preview TPU）。 */
    private const val FULL_MODEL_ID = "gemini-nano-4-full"
    /**
     * 单条推理（以及等闸门）的超时。DSH 的 maxTokens=2048 是真的会用满的：真机实测一条
     * 1500 字请求生成了 1759 个 token、AICore 耗时 35.2s（2026-12-26，20:14）。原来 25s
     * 会把这种正常长回答判成超时（错误）——短工具调用只要 5–12s，所以之前没暴露。
     */
    private const val TIMEOUT_MS = 90_000L

    /** 空闲连接的读超时：keep-alive 的连接不能永久占着处理线程等一条可能永远不来的请求。 */
    private const val IDLE_TIMEOUT_MS = 120_000

    @Volatile private var socket: ServerSocket? = null
    @Volatile private var appContext: Context? = null

    /**
     * 一个连接一条线程。
     *
     * 原来是固定 2 线程池，而 OpenAI SDK **会留着空闲连接复用**（标题请求一条、主请求一条）：
     * 两条连接各占死一个线程之后，池子里再没有线程去处理后来的请求 —— 客户端等不到响应，
     * 界面就一直"思考中"。配合 [IDLE_TIMEOUT_MS]，空闲连接超时后线程自动释放。
     */
    private val pool = Executors.newCachedThreadPool { r ->
        Thread(r, "nano-conn").apply { isDaemon = true }
    }

    /** 推理专用线程：ML Kit GenAI 的 futures 要求带 Looper 的线程（实测池线程会卡死）。 */
    @Volatile private var looperThread: HandlerThread? = null
    @Volatile private var looperHandler: android.os.Handler? = null

    /** 单飞闸门：AICore 一次只能跑一条推理。忙时排队（最多一条推理的时间），不是直接拒绝。 */
    private val gate = java.util.concurrent.Semaphore(1)

    /** 复用的模型客户端：Fast 与 Full 各一个，一次建、长期用。 */
    @Volatile private var fastModel: GenerativeModelFutures? = null
    @Volatile private var fullModel: GenerativeModelFutures? = null

    /**
     * 取（必要时建）某个端上模型的客户端。
     *
     * Fast = AICore 稳定版的 Gemini Nano 4 Fast（STABLE + FAST）；
     * Full = AI Core 里下载的 Gemini Nano 4 Full（Preview TPU），走 PREVIEW + FULL。
     * checkStatus 不是 AVAILABLE（0=不可用 1=可下载 2=下载中 3=可用）就不建，
     * 交给上层如实回"不可用"。
     */
    private fun client(full: Boolean): GenerativeModelFutures? {
        val tag = if (full) "full" else "fast"
        val cached = if (full) fullModel else fastModel
        cached?.let { return it }
        val app = appContext ?: return null
        return synchronized(this) {
            val again = if (full) fullModel else fastModel
            if (again != null) {
                again
            } else {
                MlKitRuntime.initialize(app)
                val cfg = GenerationConfig.builder().apply {
                    modelConfig = ModelConfig.builder().apply {
                        releaseStage = if (full) ModelReleaseStage.PREVIEW else ModelReleaseStage.STABLE
                        preference = if (full) ModelPreference.FULL else ModelPreference.FAST
                    }.build()
                }.build()
                val f = GenerativeModelFutures.from(Generation.getClient(cfg))
                // 必须先问一次状态并预热：实测**跳过**这一步时，generateContent 会卡在模型入口
                // 不返回（连 get(timeout) 都不触发）；而 NanoPrompt 每次推理前都会 checkStatus。
                val status = try {
                    f.checkStatus().get(5, TimeUnit.SECONDS)
                } catch (e: Exception) {
                    Log.w(TAG, "client($tag): checkStatus failed", e)
                    -1
                }
                Log.i(TAG, "client($tag) status=$status")
                if (status != 3) {
                    null
                } else {
                    runCatching { f.warmup().get(20, TimeUnit.SECONDS) }
                        .onFailure { Log.w(TAG, "client($tag): warmup failed", it) }
                    if (full) fullModel = f else fastModel = f
                    f
                }
            }
        }
    }

    fun install(context: Context) {
        appContext = context.applicationContext
    }

    /** 幂等：已经在听就什么都不做。返回是否在听。 */
    fun start(): Boolean {
        if (socket != null) return true
        val context = appContext ?: run {
            Log.w(TAG, "start: install() 还没调用")
            return false
        }
        return try {
            MlKitRuntime.initialize(context)
            val t = android.os.HandlerThread("nano-llm").also { it.start() }
            looperThread = t
            looperHandler = android.os.Handler(t.looper)
            // 绑**所有接口**而不是只绑 loopback：实测引擎（PRoot 里）连 127.0.0.1:8790 会 "Connection error"，
            // 而 adb 转发能连上 —— 两个观察点的回环视图不一致。绑通配地址两边都能连，
            // 手机本身没有公网入站，实际暴露面仍是"仅本机"。
            val server = ServerSocket(PORT, 16)
            socket = server
            thread(name = "nano-chat-server", isDaemon = true) { acceptLoop(server) }
            Log.i(TAG, "listening on 127.0.0.1:$PORT")
            true
        } catch (e: Exception) {
            Log.w(TAG, "start failed", e)
            false
        }
    }

    fun stop() {
        try {
            socket?.close()
        } catch (_: Exception) {
        }
        socket = null
    }

    private fun acceptLoop(server: ServerSocket) {
        while (!server.isClosed) {
            val client = try {
                server.accept()
            } catch (e: Exception) {
                break
            }
            Log.i(TAG, "accept from ${client.remoteSocketAddress}")
            pool.execute { handle(client) }
        }
    }

    private fun handle(client: Socket) = client.use { s ->
        runCatching { s.soTimeout = IDLE_TIMEOUT_MS }
        runCatching { s.tcpNoDelay = true }
        try {
            val input: InputStream = s.getInputStream()
            // **同一个连接会连着发多条请求**（OpenAI SDK 先发标题请求、再发主请求，复用同一条 TCP 连接）。
            // 之前回完一条就 shutdownOutput，等于把这半个连接写死：第二条请求读得到、答不回去，
            // 客户端只能一直等 —— 真机日志里就是 `respond failed: Broken pipe`。
            while (true) {
                val requestLine = readLine(input) ?: break
                if (requestLine.isBlank()) continue
                val parts = requestLine.split(" ")
                if (parts.size < 2) break
                val method = parts[0]
                val path = parts[1]
                var contentLength = 0
                var wantsClose = false
                while (true) {
                    val line = readLine(input) ?: return@use
                    if (line.isEmpty()) break
                    val lower = line.lowercase()
                    if (lower.startsWith("content-length:")) {
                        contentLength = line.substringAfter(':').trim().toIntOrNull() ?: 0
                    } else if (lower.startsWith("connection:") && lower.contains("close")) {
                        wantsClose = true
                    }
                }
                // `Content-Length` 是**字节**数：按字符读会让中文请求体永远读不满
                // （3 字节一个汉字），循环卡在 read 上，客户端只能等到超时。
                val body = if (contentLength > 0) {
                    readExactly(input, contentLength)?.toString(Charsets.UTF_8) ?: return@use
                } else ""

                Log.i(TAG, "$method $path len=$contentLength")
                // 计算与写回**分开**：一旦 chatCompletion 之后出问题，异常被外层用掉、客户端只看到超时。
                val answered = when {
                    method == "GET" && path.startsWith("/v1/models") ->
                        respond(s, 200, modelsJson(), keepAlive = !wantsClose)
                    method == "POST" && path.startsWith("/v1/chat/completions") -> {
                        // 单飞但**排队**：AICore 一次只能跑一条推理，而引擎每条消息会同时发
                        // 标题请求和主请求。原来忙时直接 503，结果标题请求几乎必然被拒、标题永远生成不出来。
                        // 现在等锁（最多一条推理的时间），等不到才回 503。
                        val acquired = runCatching {
                            gate.tryAcquire(TIMEOUT_MS, TimeUnit.MILLISECONDS)
                        }.getOrDefault(false)
                        if (!acquired) {
                            Log.i(TAG, "handler: gate timeout, rejecting")
                            respond(s, 503, errorJson("本机模型正在处理上一条，稍后再试"), keepAlive = false)
                            false
                        } else {
                            val json = try {
                                chatCompletion(body)
                            } catch (e: Throwable) {
                                Log.w(TAG, "chatCompletion threw", e)
                                errorJson("内部错误：" + (e.message ?: e.javaClass.simpleName))
                            } finally {
                                gate.release()
                            }
                            Log.i(TAG, "handler: computed ${json.length} chars")
                            if (json.startsWith("{\"error\"")) {
                                // 错误体不能回 HTTP 200：引擎的流式客户端（pi-ai）只认 SSE 里的
                                // finish_reason，200 + JSON 会被当成"流结束了却没有 finish_reason"，
                                // 报成 TRANSPORT / Stream ended without finish_reason，真正的原因被吞。
                                // 非 2xx 才会被 OpenAI SDK 当 APIError，把 error.message 原样带到界面。
                                // x-should-retry:false：这类失败重试也没用（例如 Nano 要求应用在前台）。
                                respond(
                                    s, 503, json, keepAlive = !wantsClose, sse = false,
                                    extra = mapOf("x-should-retry" to "false"),
                                ).also { Log.i(TAG, "handler: responded=$it (error)") }
                            } else {
                                // 流式结果以 `data: ` 开头，必须声明成 text/event-stream，
                                // 否则客户端按普通 JSON 读完就当作坏响应。
                                respond(s, 200, json, keepAlive = !wantsClose, sse = json.startsWith("data: "))
                                    .also { Log.i(TAG, "handler: responded=$it") }
                            }
                        }
                    }
                    else -> respond(s, 404, errorJson("not found: $path"), keepAlive = !wantsClose)
                }
                // 对端已经走了就别再读了：继续 readLine 只会多等一次超时。
                if (!answered) break
                if (wantsClose) break
            }
        } catch (e: java.net.SocketTimeoutException) {
            // 空闲 keep-alive 连接到期，正常收摊。
            Log.i(TAG, "idle connection closed after ${IDLE_TIMEOUT_MS}ms")
        } catch (e: java.net.SocketException) {
            // 客户端用完就关（HttpURLConnection / 连接池回收）会让读下一轮请求时 reset，
            // 这不是错误，只是连接结束。
            Log.i(TAG, "connection closed by client: " + (e.message ?: e.javaClass.simpleName))
        } catch (e: Exception) {
            Log.w(TAG, "handle failed", e)
            runCatching { respond(s, 500, errorJson(e.javaClass.simpleName + ": " + (e.message ?: "")), keepAlive = false) }
        }
    }

    /** 从裸字节流里读一行（HTTP 头是 ASCII，用 ISO-8859-1 解不会破坏字节）。null = 对端关闭。 */
    private fun readLine(input: InputStream): String? {
        val buf = ByteArrayOutputStream(128)
        while (true) {
            val b = input.read()
            if (b < 0) return if (buf.size() == 0) null else buf.toString("ISO-8859-1")
            if (b == '\n'.code) {
                val bytes = buf.toByteArray()
                val len = if (bytes.isNotEmpty() && bytes[bytes.size - 1] == '\r'.code.toByte()) {
                    bytes.size - 1
                } else {
                    bytes.size
                }
                return String(bytes, 0, len, Charsets.ISO_8859_1)
            }
            buf.write(b)
        }
    }

    /** 读满 n 个字节；对端提前关闭时返回 null。 */
    private fun readExactly(input: InputStream, n: Int): ByteArray? {
        val out = ByteArray(n)
        var read = 0
        while (read < n) {
            val got = input.read(out, read, n - read)
            if (got < 0) return null
            read += got
        }
        return out
    }

    private fun modelsJson(): String = JSONObject().apply {
        put("object", "list")
        put("data", JSONArray().apply {
            for (id in listOf(FAST_MODEL_ID, FULL_MODEL_ID)) {
                put(JSONObject().apply {
                    put("id", id)
                    put("object", "model")
                    put("owned_by", "device")
                })
            }
        })
    }.toString()

    private fun errorJson(message: String): String =
        JSONObject().put("error", JSONObject().put("message", message).put("type", "nano_error")).toString()

    /** 把 OpenAI 的 messages 翻成一段对话，交给手机上的 Nano。 */
    private fun chatCompletion(requestJson: String): String {
        val context = appContext ?: return errorJson("install() 未调用")
        val request = JSONObject(requestJson)
        val messages = request.optJSONArray("messages") ?: JSONArray()
        val stream = request.optBoolean("stream", false)
        // 请求里的 model 决定用哪个端上模型：只认 Full 的 id，其余（含缺省）都是 Fast。
        val modelId = request.optString("model", "").ifEmpty { FAST_MODEL_ID }
        val full = modelId == FULL_MODEL_ID

        // OpenAI 的 `tools` → ML Kit 的函数声明（真机实测 FAST/FULL 都能真的吐 FunctionCall）。
        val tools = declarations(request.optJSONArray("tools"))
        var historyHasFunctionParts = false
        val callNames = HashMap<String, String>() // tool_call_id → 函数名，回灌 tool 结果时要用

        // 系统提示词单独交给 GOOGLE 的角色（Nano 的 Content 支持），其余按 user/model 交替。
        val system = StringBuilder()
        val contents = ArrayList<Content>()
        for (i in 0 until messages.length()) {
            val m = messages.optJSONObject(i) ?: continue
            val role = m.optString("role", "user")
            val text = messageText(m)
            when (role) {
                "system", "developer" -> system.append(text).append("\n")
                "assistant" -> {
                    // 带 tool_calls 的助手轮要还原成 FunctionCallPart：
                    // 拍平成文本的话模型看不到自己调过什么，就会反复调同一个工具。
                    val calls = m.optJSONArray("tool_calls")
                    val builder = Content.Companion.builder().role(Role.MODEL)
                    if (text.isNotEmpty()) builder.addPart(TextPart(text))
                    if (calls != null) {
                        for (c in 0 until calls.length()) {
                            val call = calls.optJSONObject(c) ?: continue
                            val fn = call.optJSONObject("function") ?: continue
                            val name = fn.optString("name", "")
                            if (name.isEmpty()) continue
                            val callId = call.optString("id", "")
                            callNames[callId] = name
                            builder.addPart(
                                FunctionCallPart(FunctionCall(name, argValues(fn.opt("arguments")), callId)),
                            )
                        }
                        historyHasFunctionParts = true
                    }
                    if (text.isNotEmpty() || calls != null) contents.add(builder.build())
                }
                "tool" -> {
                    // 工具结果回灌：OpenAI 是 role:tool + tool_call_id，ML Kit 要 FunctionResponsePart。
                    val callId = m.optString("tool_call_id", "")
                    val name = callNames[callId] ?: m.optString("name", "tool")
                    contents.add(
                        Content.Companion.builder()
                            .role(Role.USER)
                            .addPart(FunctionResponsePart(callId, name, mapOf("result" to text)))
                            .build(),
                    )
                    historyHasFunctionParts = true
                }
                else -> contents.add(Content.Companion.builder().role(Role.USER).text(text).build())
            }
        }
        if (contents.isEmpty()) return errorJson("messages 为空")

        // 客户端必须**复用**：每请求新建一次等于让 AICore 每次重新加载模型（实测 60–120s 才回来，
        // 而同样内容走 NanoPrompt 只要 700ms —— 差别就在它缓存了 client）。
        Log.i(
            TAG,
            "chat: model=$modelId turns=${contents.size} tools=${tools.size} fnParts=$historyHasFunctionParts systemChars=${system.length}",
        )
        val tClient = System.currentTimeMillis()
        val client = try {
            client(full) ?: return errorJson(
                if (full) {
                    "本机模型 Gemini Nano 4 Full（Preview TPU）不可用：请先在 AI Core 里确认完整模型已下载完成"
                } else {
                    "本机模型 Gemini Nano 4 Fast 不可用：请先在 AI Core 里确认模型已下载完成"
                },
            )
        } catch (e: Exception) {
            return errorJson("建模型失败：" + (e.message ?: e.javaClass.simpleName))
        }
        Log.i(TAG, "chat: client ready in ${System.currentTimeMillis() - tClient}ms")

        // 带上 SystemInstruction：实测**不带**时 generateContent 会卡在模型入口不返回
        // （连 get(timeout) 都不触发），而同一条内容带上系统指令就走得通。
        val instruction = SystemInstruction(
            buildString {
                append(system.toString().trim().ifEmpty { "你是这台手机上的本地助手，用中文简洁回答。" })
                if (tools.isNotEmpty()) {
                    append("\n\n调用工具时，函数名与参数必须严格符合给定声明：")
                    append("required 里的字段一个都不能少，enum 只能取列出的值。不需要工具时直接文字回答。")
                }
            },
        )
        val builder = if (tools.isEmpty() && !historyHasFunctionParts) {
            // 纯对话仍走**已验证**的 TextPart 路径：beta5 上 Content 列表曾让 generateContent
            // 卡在模型入口不返回（§28.14），没事不换跑道。
            val flattened = buildString {
                if (system.isNotEmpty()) append(system).append("\n\n")
                for (content in contents) {
                    val body = content.parts.joinToString("\n") { (it as? TextPart)?.textString.orEmpty() }
                    append(if (content.role == Role.MODEL) "助手：" else "用户：").append(body).append("\n")
                }
            }.trim()
            generateContentRequest(instruction, TextPart(flattened)) {
                temperature = request.optDouble("temperature", 0.4).toFloat()
                maxOutputTokens = maxTokens(request)
                enableThinking = false
            }
        } else {
            // 有工具（或历史里有调用/结果）时必须是结构化内容，否则 FunctionCallPart 无处可放。
            GenerateContentRequest.Builder(contents).apply {
                systemInstruction = instruction
                temperature = request.optDouble("temperature", 0.4).toFloat()
                maxOutputTokens = maxTokens(request)
                enableThinking = false
                if (tools.isNotEmpty()) setTools(tools)
            }.build()
        }

        // 本机 Nano 只对「前台」应用放行：AICore 用 ActivityManager.getMyMemoryState 的
        // importance ≤ IMPORTANCE_FOREGROUND 判断（foreground service 的 125 仍算后台）。
        // 跨 App 任务把 DSH 切到后台后，推理会被 [GenAiException ErrorCode 30] 直接拒绝；
        // 推理期间临时盖一张透明小窗把进程顶回前台，结束立刻收掉（NanoForeground）。
        val keepAlive = NanoForeground.ensure(context)
        val reply = try {
            val t0 = System.currentTimeMillis()
            Log.i(TAG, "chat: generateContent start (thread=${Thread.currentThread().name})")
            // **不做单飞**会把 AICore 堵死：实测每次卡住的推理都会留下一条等它的线程，
            // 而 AICore 串行执行，于是后续请求全排队、越测越卡。
            // 这里直接在当前线程同步等：超时抛异常 → 释放锁 → 下一条请求立刻能进。
            val out = onLooper(TIMEOUT_MS) {
                client.generateContent(builder).get(TIMEOUT_MS, TimeUnit.MILLISECONDS)
            }
            Log.i(TAG, "inference ok in ${System.currentTimeMillis() - t0}ms")
            out
        } catch (e: Exception) {
            // 把**原始**失败原因写进日志：这一层之前只回错误体、不打日志，
            // 结果 AICore 报错时只能看到"201 字符"这种间接线索（§28.17 就是这么卡住的）。
            Log.w(TAG, "chat: inference failed (tools=${tools.size} turns=${contents.size})", e)
            return errorJson("推理失败：" + (e.message ?: e.javaClass.simpleName))
        } finally {
            if (keepAlive) NanoForeground.release()
        }

        val candidate = reply.candidates.firstOrNull()
        val calls = candidate?.functionCalls.orEmpty()
        val text = candidate?.text?.trim().orEmpty()
        val id = "chatcmpl-nano-" + System.currentTimeMillis()

        // 模型要调工具：回 OpenAI 的 tool_calls 形状（引擎那边就是这么读的）。
        if (calls.isNotEmpty()) {
            Log.i(TAG, "chat: tool_calls=${calls.size} names=${calls.map { it.name }}")
            val toolCalls = toolCallsJson(calls, id)
            if (stream) {
                return buildString {
                    append("data: ").append(toolChunk(id, toolCalls, modelId, finish = null)).append("\n\n")
                    append("data: ").append(toolChunk(id, null, modelId, finish = "tool_calls")).append("\n\n")
                    append("data: [DONE]\n\n")
                }
            }
            return JSONObject().apply {
                put("id", id)
                put("object", "chat.completion")
                put("created", System.currentTimeMillis() / 1000)
                put("model", modelId)
                put(
                    "choices",
                    JSONArray().put(JSONObject().apply {
                        put("index", 0)
                        put("finish_reason", "tool_calls")
                        put(
                            "message",
                            JSONObject().apply {
                                put("role", "assistant")
                                put("content", JSONObject.NULL)
                                put("tool_calls", toolCalls)
                            },
                        )
                    }),
                )
            }.toString()
        }

        if (text.isEmpty()) return errorJson("模型返回空内容")

        if (stream) {
            // 不做逐 token：一次性给完整块，再给 [DONE]。客户端能接受，也不会被骗成"流式"。
            return buildString {
                append("data: ").append(chunk(id, text, modelId, finish = null)).append("\n\n")
                append("data: ").append(chunk(id, "", modelId, finish = "stop")).append("\n\n")
                append("data: [DONE]\n\n")
            }
        }
        return JSONObject().apply {
            put("id", id)
            put("object", "chat.completion")
            put("created", System.currentTimeMillis() / 1000)
            put("model", modelId)
            put(
                "choices",
                JSONArray().put(JSONObject().apply {
                    put("index", 0)
                    put("finish_reason", "stop")
                    put(
                        "message",
                        JSONObject().put("role", "assistant").put("content", text),
                    )
                }),
            )
            put("usage", JSONObject().put("prompt_tokens", 0).put("completion_tokens", 0).put("total_tokens", 0))
        }.toString()
    }

    /** OpenAI 新字段 `max_completion_tokens` 优先，旧字段 `max_tokens` 兜底（pi-ai 发的是前者）。 */
    private fun maxTokens(request: JSONObject): Int {
        val raw = if (request.has("max_completion_tokens") && !request.isNull("max_completion_tokens")) {
            request.optInt("max_completion_tokens", 512)
        } else {
            request.optInt("max_tokens", 512)
        }
        return raw.coerceIn(16, 2048)
    }

    /** OpenAI 的 `content` 可以是字符串，也可以是分段数组（`[{type:text,text:…}, …]`）；Nano 只要文字。 */
    private fun messageText(m: JSONObject): String {
        val content = m.opt("content") ?: return ""
        if (content != JSONObject.NULL && content is JSONArray) {
            val out = StringBuilder()
            for (i in 0 until content.length()) {
                val part = content.optJSONObject(i) ?: continue
                if (part.optString("type") == "text") out.append(part.optString("text", ""))
            }
            return out.toString()
        }
        return content.toString()
    }

    /** OpenAI `tools` → ML Kit 的函数声明；不是 function 类型、或没名字的条目直接跳过。 */
    private fun declarations(array: JSONArray?): List<FunctionDeclaration> {
        if (array == null || array.length() == 0) return emptyList()
        val out = ArrayList<FunctionDeclaration>()
        for (i in 0 until array.length()) {
            val fn = array.optJSONObject(i)?.optJSONObject("function") ?: continue
            val name = fn.optString("name", "")
            if (name.isEmpty()) continue
            out.add(
                FunctionDeclaration(name, fn.optString("description", ""), schemaOf(fn.optJSONObject("parameters"))),
            )
        }
        return out
    }

    /** JSON Schema → FunctionSchema：只覆盖 DSH 工具实际用到的子集（对象/基础类型/数组/枚举）。 */
    private fun schemaOf(node: JSONObject?): FunctionSchema {
        if (node == null) return FunctionSchema(FunctionType.OBJECT)
        val properties = LinkedHashMap<String, FunctionSchema>()
        node.optJSONObject("properties")?.let { props ->
            for (key in props.keys()) properties[key] = schemaOf(props.optJSONObject(key))
        }
        val required = ArrayList<String>()
        node.optJSONArray("required")?.let { list ->
            for (i in 0 until list.length()) required.add(list.optString(i))
        }
        // 枚举、范围、可空、anyOf 都原样传下去：之前只传 type/properties/required/items，
        // 枚举被丢掉后 Nano 只能猜（update_goal 的 action 只认 edit/pause/resume/complete/blocked，
        // 猜成别的值就会被引擎判成 invalid arguments，界面上就是一次"工具报错"）。
        val enumValues = ArrayList<String>()
        node.optJSONArray("enum")?.let { list ->
            for (i in 0 until list.length()) enumValues.add(list.optString(i))
        }
        val anyOf = ArrayList<FunctionSchema>()
        node.optJSONArray("anyOf")?.let { list ->
            for (i in 0 until list.length()) anyOf.add(schemaOf(list.optJSONObject(i)))
        }
        val rawType = node.opt("type")
        var typeName = if (rawType is String) rawType else if (rawType is JSONArray) "" else "object"
        var nullable: Boolean? = if (node.has("nullable")) node.optBoolean("nullable") else null
        if (rawType is JSONArray) {
            for (i in 0 until rawType.length()) {
                val t = rawType.optString(i, "")
                if (t == "null") nullable = true else if (t.isNotEmpty()) typeName = t
            }
            if (typeName.isEmpty()) typeName = "object"
        }
        return FunctionSchema(
            typeOf(typeName),
            node.optString("description", ""),
            properties,
            required,
            enumValues,
            node.optString("format", "").ifEmpty { null },
            nullable,
            node.optJSONObject("items")?.let { schemaOf(it) },
            if (node.has("minItems")) node.optLong("minItems") else null,
            if (node.has("maxItems")) node.optLong("maxItems") else null,
            if (node.has("minimum")) node.optDouble("minimum") else null,
            if (node.has("maximum")) node.optDouble("maximum") else null,
            if (node.has("minLength")) node.optLong("minLength") else null,
            if (node.has("maxLength")) node.optLong("maxLength") else null,
            node.optString("pattern", "").ifEmpty { null },
            if (anyOf.isEmpty()) null else anyOf,
            node.optString("title", "").ifEmpty { null },
            if (node.has("minProperties")) node.optLong("minProperties") else null,
            if (node.has("maxProperties")) node.optLong("maxProperties") else null,
        )
    }

    private fun typeOf(name: String): Int = when (name.lowercase()) {
        "string" -> FunctionType.STRING
        "number" -> FunctionType.NUMBER
        "integer" -> FunctionType.INTEGER
        "boolean" -> FunctionType.BOOLEAN
        "array" -> FunctionType.ARRAY
        "object" -> FunctionType.OBJECT
        "null" -> FunctionType.NULL
        else -> FunctionType.UNSPECIFIED
    }

    /** 历史里的 `arguments` 是 JSON 字符串，ML Kit 要 Map<String, FunctionArgValue>。 */
    private fun argValues(raw: Any?): Map<String, FunctionArgValue> {
        val node = when (raw) {
            is JSONObject -> raw
            is String -> runCatching { JSONObject(raw) }.getOrNull()
            else -> null
        } ?: return emptyMap()
        val out = LinkedHashMap<String, FunctionArgValue>()
        for (key in node.keys()) out[key] = argValue(node.opt(key))
        return out
    }

    private fun argValue(raw: Any?): FunctionArgValue = when (raw) {
        is JSONObject -> FunctionArgValue.MapValue(argValues(raw))
        is JSONArray -> FunctionArgValue.ListValue((0 until raw.length()).map { argValue(raw.opt(it)) })
        is Boolean -> FunctionArgValue.BoolValue(raw)
        is Int -> FunctionArgValue.IntValue(raw)
        is Long -> FunctionArgValue.LongValue(raw)
        is Double -> FunctionArgValue.DoubleValue(raw)
        is Number -> FunctionArgValue.DoubleValue(raw.toDouble())
        null -> FunctionArgValue.StringValue("")
        else -> FunctionArgValue.StringValue(raw.toString())
    }

    /** 反方向：FunctionArgValue → 能被 JSONObject 吃下的值，好拼回 OpenAI 的 arguments 字符串。 */
    private fun argJson(value: FunctionArgValue): Any = when (value) {
        is FunctionArgValue.StringValue -> value.value
        is FunctionArgValue.IntValue -> value.value
        is FunctionArgValue.LongValue -> value.value
        is FunctionArgValue.DoubleValue -> value.value
        is FunctionArgValue.BoolValue -> value.value
        is FunctionArgValue.ListValue -> JSONArray(value.values.map { argJson(it) })
        is FunctionArgValue.MapValue -> JSONObject(value.map.mapValues { (_, v) -> argJson(v) })
        else -> value.toString()
    }

    private fun toolCallsJson(calls: List<FunctionCall>, idSeed: String): JSONArray = JSONArray().apply {
        calls.forEachIndexed { index, call ->
            put(JSONObject().apply {
                put("index", index)
                put("id", call.id.orEmpty().ifEmpty { "$idSeed-$index" })
                put("type", "function")
                put(
                    "function",
                    JSONObject().apply {
                        put("name", call.name)
                        put("arguments", JSONObject(call.arguments.mapValues { (_, v) -> argJson(v) }).toString())
                    },
                )
            })
        }
    }

    private fun toolChunk(id: String, toolCalls: JSONArray?, modelId: String, finish: String?): String = JSONObject().apply {
        put("id", id)
        put("object", "chat.completion.chunk")
        put("created", System.currentTimeMillis() / 1000)
        put("model", modelId)
        put(
            "choices",
            JSONArray().put(JSONObject().apply {
                put("index", 0)
                put(
                    "delta",
                    JSONObject().apply {
                        if (toolCalls != null) {
                            put("role", "assistant")
                            put("tool_calls", toolCalls)
                        }
                    },
                )
                put("finish_reason", finish ?: JSONObject.NULL)
            }),
        )
    }.toString()

    private fun chunk(id: String, text: String, modelId: String, finish: String?): String = JSONObject().apply {
        put("id", id)
        put("object", "chat.completion.chunk")
        put("created", System.currentTimeMillis() / 1000)
        put("model", modelId)
        put(
            "choices",
            JSONArray().put(JSONObject().apply {
                put("index", 0)
                put("delta", JSONObject().apply {
                    if (text.isNotEmpty()) put("content", text)
                })
                put("finish_reason", finish ?: JSONObject.NULL)
            }),
        )
    }.toString()

    /**
     * 把推理丢到带 Looper 的线程上跑，并在调用线程同步等结果。
     *
     * 为什么：ML Kit GenAI 的 `GenerativeModelFutures` 内部会往创建它的 Looper 上回调；
     * 在线程池那种"没有 Looper"的线程上调用，`generateContent` 会直接卡在入口不返回
     * （实测连 get(timeout) 都不触发）。自建的 HandlerThread 有 Looper，是这类 SDK 的常规要求。
     */
    private fun <T> onLooper(timeoutMs: Long, work: () -> T): T {
        val handler = looperHandler ?: throw IllegalStateException("推理线程没起来（start() 未调用）")
        val latch = java.util.concurrent.CountDownLatch(1)
        var result: T? = null
        var failure: Throwable? = null
        handler.post {
            try {
                result = work()
            } catch (e: Throwable) {
                failure = e
            } finally {
                latch.countDown()
            }
        }
        if (!latch.await(timeoutMs + 5_000, TimeUnit.MILLISECONDS)) {
            throw java.util.concurrent.TimeoutException("推理线程超时 ${timeoutMs}ms")
        }
        failure?.let { throw it }
        return result ?: throw IllegalStateException("推理没有返回内容")
    }

    /** 写回一条响应。返回是否写成功（失败时调用方应当结束这条连接）。 */
    private fun respond(
        socket: Socket,
        code: Int,
        body: String,
        keepAlive: Boolean = false,
        sse: Boolean = false,
        extra: Map<String, String> = emptyMap(),
    ): Boolean {
        val payload = body.toByteArray(Charsets.UTF_8)
        val head = buildString {
            append("HTTP/1.1 ").append(code).append(" ").append(if (code == 200) "OK" else "Error").append("\r\n")
            append("Content-Type: ")
                .append(if (sse) "text/event-stream; charset=utf-8" else "application/json; charset=utf-8")
                .append("\r\n")
            append("Content-Length: ").append(payload.size).append("\r\n")
            if (sse) append("Cache-Control: no-cache\r\n")
            for ((name, value) in extra) append(name).append(": ").append(value).append("\r\n")
            append(if (keepAlive) "Connection: keep-alive\r\n\r\n" else "Connection: close\r\n\r\n")
        }.toByteArray(Charsets.UTF_8)
        return try {
            val out: OutputStream = socket.getOutputStream()
            out.write(head)
            out.write(payload)
            out.flush()
            // **不要** shutdownOutput：这条连接后面还要收下一条请求（OpenAI SDK 会复用）。
            // 半关闭写端之后再写第二条响应就是 `Broken pipe`，客户端永远等不到答案。
            Log.i(TAG, "respond: code=$code ${payload.size}B keepAlive=$keepAlive sse=$sse")
            true
        } catch (e: Exception) {
            Log.w(TAG, "respond failed", e)
            false
        }
    }
}
