package io.github.ccch1mneyyy.dsh_app.assistant

import android.app.Activity
import android.content.Context
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * MethodChannel `dsh/assistant_role`: the digital assistant role, for 设置 › 语音.
 *
 * - `status` → `{supported, holder}`: whether this phone has the role to ask for, and whether
 *   this app has it (so a long press of power and the assistant gesture come here).
 * - `requestRole` → `"role" | "settings" | null`: asks Android to make this app the assistant,
 *   falling back to the assistant row in Android Settings; null when neither opened.
 * - `openSettings` → whether that row opened.
 *
 * Requests start from the attached Activity: the system's confirmation reads the requesting
 * package from the caller, and one started from the application context is closed on arrival.
 *
 * Every answer is a value, never an error: a phone without the role or without a resolvable
 * picker reports that, and the page says what to do instead.
 */
class AssistantRolePlugin : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler {
    private var context: Context? = null
    private var activity: Activity? = null
    private var methods: MethodChannel? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        methods = MethodChannel(binding.binaryMessenger, CHANNEL).also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        methods?.setMethodCallHandler(null)
        methods = null
        context = null
    }

    // ActivityAware

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
    }

    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)

    override fun onDetachedFromActivity() {
        activity = null
    }

    // MethodChannel

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val app = context ?: return result.error("detached", "Assistant role channel detached", null)
        // The screen the person is looking at, while there is one.
        val caller = activity ?: app
        when (call.method) {
            "status" -> result.success(AssistantRole.status(app))
            "requestRole" -> result.success(AssistantRole.request(caller))
            "openSettings" -> result.success(AssistantRole.openSettings(caller))
            else -> result.notImplemented()
        }
    }

    companion object {
        const val CHANNEL = "dsh/assistant_role"
    }
}
