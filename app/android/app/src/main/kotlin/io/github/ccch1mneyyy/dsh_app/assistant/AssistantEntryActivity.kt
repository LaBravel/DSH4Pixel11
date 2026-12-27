package io.github.ccch1mneyyy.dsh_app.assistant

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import io.flutter.embedding.engine.FlutterEngineCache

/**
 * Where Android sends `ACTION_ASSIST` (and the older `ACTION_VOICE_COMMAND`) once this app is
 * the device's digital assistant: the assistant gesture, and a long press of power.
 *
 * 两个出口，按"引擎还在不在"选：
 *
 * 1. **引擎在跑**（App 进程活着，FlutterEngine 有缓存）→ 起 [AssistantOverlayActivity] 浮窗
 *    （一张图 + 一行字幕），并让 Dart 在后台开始语音 + 屏幕。**不打开 App 界面**。
 * 2. 引擎不在（进程被杀 / 冷启动）→ 退回旧路径：`dshgo://assistant/talk` 打开 App，
 *    由 Dart 的 `assistant_talk.dart` 开麦并接上屏幕。
 *
 * 浮窗那条路的字幕是 Dart 推回来的（`dsh/assistant` 通道的 `caption`）：识别在引擎侧，
 * 原生层看不到识别过程，只负责画。
 */
class AssistantEntryActivity : Activity() {

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // 前提：App 一直在后台跑（用户 2026-12-03 16:39 定的）。引擎在缓存里 → 只起浮窗，
        // 不碰 App 界面；引擎不在（App 真被杀 / 刚开机）→ 退回旧行为：打开 App 走语音对话。
        val engineAlive = FlutterEngineCache.getInstance().get(ENGINE_ID) != null
        if (engineAlive && startOverlay()) {
            // 浮窗自己会等引擎并推 start，这里不用再做别的。
        } else {
            openApp()
        }
        finish()
        @Suppress("DEPRECATION")
        overridePendingTransition(0, 0)
    }

    private fun startOverlay(): Boolean = try {
        startActivity(
            Intent(this, AssistantOverlayActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_ANIMATION),
        )
        true
    } catch (_: Exception) {
        false
    }

    /** 引擎不在时的退路：交给链接跳板打开 App（Dart 侧 `assistant_talk.dart` 开麦 + 接屏幕）。 */
    private fun openApp() {
        try {
            startActivity(
                Intent(Intent.ACTION_VIEW, Uri.parse(TALK_LINK))
                    .setClassName(packageName, TRAMPOLINE)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP),
            )
        } catch (_: Exception) {
        }
    }

}

/** `dshgo://assistant/talk`：没有浮窗时的退路（lib/assistant/assistant_talk.dart）。 */
internal const val TALK_LINK = "dshgo://assistant/talk"

private const val TRAMPOLINE = "io.github.ccch1mneyyy.dsh_app.links.LinkTrampolineActivity"

/** 与 `DshFlutterEngine` 的缓存 key 一致；浮窗的 onDestroy 也用它找引擎（`AssistantOverlayActivity`）。 */
internal const val ENGINE_ID = "dsh-main"

/** 与 `lib/assistant/assistant_overlay.dart` 同名。 */
internal const val CHANNEL = "dsh/assistant"
