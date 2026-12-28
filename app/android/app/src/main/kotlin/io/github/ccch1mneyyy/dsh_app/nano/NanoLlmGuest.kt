package io.github.ccch1mneyyy.dsh_app.nano

import android.content.Context
import android.util.Log
import java.io.File

/**
 * 把**手机本地的 Gemini Nano** 注册成 DSH 的一个模型提供方。
 *
 * 链路：引擎（PRoot 里的 `dsh web`）→ `http://127.0.0.1:8790/v1`（[NanoChatServer]，App 进程内）
 * → ML Kit GenAI → AICore（手机上的 Gemini Nano）。全程不出手机、不联网。
 *
 * 为什么用 `llm-pi-ai`：那正是 DSH 里"接任意 OpenAI 兼容端点"的插件，桌面端已经用它接 DGX 上的
 * Qwen。这里只是换成本机回环地址，引擎并不知道对面是手机上跑的模型。
 *
 * 两点自律：
 * 1. **写文件必须原子**（临时文件 + rename）。引擎启动时读 patch，读到半截会直接致命退出 —— 踩过。
 * 2. patch 写坏会让整个引擎起不来，所以内容保持最小：只插一条 provider，不碰别的插件。
 *    真出问题，删掉这个文件即可恢复（`DshProcess` 只在文件存在时才挂 `--patch`）。
 */
object NanoLlmGuest {

    private const val TAG = "NanoLlmGuest"
    const val PATCH = "/opt/dsh-app/nano/nano.patch.yml"
    private const val WEB = "dsh web"

    fun file(rootfs: File): File = File(rootfs, PATCH.removePrefix("/"))

    /** 在 `dsh web` 后面追加 `--patch <patchPath>`；不是 web 启动命令就返回 null。 */
    fun launchArg(arg: String): String? {
        val web = arg.indexOf(WEB)
        if (web < 0) return null
        return arg.substring(0, web + WEB.length) + " --patch $PATCH" + arg.substring(web + WEB.length)
    }

    /** 写 patch（幂等；内容只依赖端口）。失败只记日志，不让 App 起不来。 */
    fun write(context: Context, rootfs: File) {
        try {
            val target = file(rootfs)
            target.parentFile?.mkdirs()
            val tmp = File(target.absolutePath + ".tmp")
            tmp.writeText(yaml())
            if (!tmp.renameTo(target)) {
                target.writeText(tmp.readText())
                tmp.delete()
            }
        } catch (e: Exception) {
            Log.w(TAG, "write failed", e)
        }
    }

    private fun yaml(): String = """
        # dsh-app: 把手机本地的 Gemini Nano 注册成一个 OpenAI 兼容模型（127.0.0.1:${NanoChatServer.PORT}）。
        # 由 App 生成；删掉这个文件并重启即恢复成只用云端模型。
        #
        # 这里是**按 id 覆盖既有插件**，不是 insert 一个新实例：
        # pi-ai 在本 profile 里已经加载过（自带 amazon-bedrock 等 provider），
        # 再 insert 一个同名插件会 `configurable provider "amazon-bedrock" is already declared` 直接失败。
        # 两个端上模型：gemini-nano-4-fast（Fast/STABLE，默认）和 gemini-nano-4-full（Full/PREVIEW，
        # 需在 AI Core 里下载「Gemini Nano 4 Full [Preview TPU]」）；工具调用走 FunctionDeclaration。
        - id: llm-pi-ai
          config:
            providers:
              gemini-nano:
                displayName: 本机 Gemini Nano
                api: openai-completions
                # 不写 apiKeyEnv：那个字段被 pi-ai 当成**凭据引用**解析，写环境变量名会得到
                # `No API key for provider`。本机端点不需要 key，直接给一个 Authorization 头即可。
                headers:
                  Authorization: Bearer local-device
                baseURL: http://127.0.0.1:${NanoChatServer.PORT}/v1
                models:
                  # AICore 稳定版的 Fast（STABLE + FAST）
                  - id: gemini-nano-4-fast
                    name: Gemini Nano 4 Fast（本机）
                    # 必须大于 compaction-basic 的 maxTokens(2048) + 默认 headroom(65536)：
                    # 之前写 32000，在已有会话里切到本机模型时引擎直接报
                    # MODEL_SWITCH_COMPACTION_FAILED（"leaving no pressure budget"）。
                    # 131072 让阈值落在 pressure 上限 63488 上，压缩策略才算得出来。
                    contextWindow: 131072
                    maxTokens: 2048
                  # 用户在 AI Core 里另外下载的 Gemini Nano 4 Full（Preview TPU）：
                  # PREVIEW + FULL，模型不存在时 NanoChatServer 如实回 503 错误体。
                  - id: gemini-nano-4-full
                    name: Gemini Nano 4 Full（本机 · Preview TPU）
                    contextWindow: 131072
                    maxTokens: 2048
    """.trimIndent() + "\n"
}
