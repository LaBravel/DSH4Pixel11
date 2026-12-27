package io.github.ccch1mneyyy.dsh_app.assistant

import android.app.Activity
import android.app.role.RoleManager
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.os.Build
import android.provider.Settings

/**
 * The device's digital assistant (ROLE_ASSISTANT).
 *
 * An app cannot remap the power key: Android decides what a long press of power (and the
 * assistant gesture) does, and it goes to whichever app holds this role. Asking for the role
 * here is the only way an app can take that over; the system shows its own confirmation and
 * the person may refuse.
 *
 * Nothing here throws at the caller: a phone without the role, or one where the picker is not
 * resolvable, reports that instead.
 */
internal object AssistantRole {
    /** Settings.Secure.ASSISTANT holds the default assistant's component, on every version. */
    private const val ASSISTANT_SETTING = "assistant"

    /** Whether this install can ask, and whether it already has it. */
    fun status(context: Context): Map<String, Any> {
        val manager = manager(context)
        return mapOf(
            "supported" to (manager?.isRoleAvailable(RoleManager.ROLE_ASSISTANT) == true),
            "holder" to isDefault(context),
        )
    }

    /**
     * True when Android routes the assistant here. The role answers on Android 10+; before
     * that (and when an OEM's role answer disagrees) the stored assistant component does.
     */
    fun isDefault(context: Context): Boolean {
        val manager = manager(context)
        if (manager != null && manager.isRoleHeld(RoleManager.ROLE_ASSISTANT)) return true
        return Settings.Secure.getString(context.contentResolver, ASSISTANT_SETTING)
            ?.startsWith(context.packageName + "/") == true
    }

    /**
     * Asks for the role: `"role"` when the system's own confirmation opened, `"settings"` when it
     * could not and the assistant row in Android Settings did, null when neither could.
     *
     * [context] should be the current Activity: the confirmation takes the requesting package from
     * the caller, and a start from an application context arrives without one (the system then
     * closes the dialog at once).
     */
    fun request(context: Context): String? {
        requestIntent(context)?.let { if (start(context, it)) return "role" }
        settingsIntent(context)?.let { if (start(context, it)) return "settings" }
        return null
    }

    /** The assistant row in Android Settings, for switching back or after a refusal. */
    fun openSettings(context: Context): Boolean =
        settingsIntent(context)?.let { start(context, it) } == true

    private fun manager(context: Context): RoleManager? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q)
            context.getSystemService(RoleManager::class.java)
        else null

    /** The system's confirmation dialog for this role; null where there is none to show. */
    private fun requestIntent(context: Context): Intent? {
        val manager = manager(context) ?: return null
        if (!manager.isRoleAvailable(RoleManager.ROLE_ASSISTANT)) return null
        return manager.createRequestRoleIntent(RoleManager.ROLE_ASSISTANT).forCaller(context)
    }

    /**
     * Android 9 and older pick the assistant on the voice-input page; 10+ keeps it under
     * default apps, which some OEMs rename. Both are tried, most specific first.
     */
    private fun settingsIntent(context: Context): Intent? {
        val candidates = buildList {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) add(Intent(Settings.ACTION_MANAGE_DEFAULT_APPS_SETTINGS))
            add(Intent(Settings.ACTION_VOICE_INPUT_SETTINGS))
            add(Intent(Settings.ACTION_SETTINGS))
        }
        return candidates.firstOrNull {
            context.packageManager.resolveActivity(it, 0) != null
        }?.forCaller(context)
    }

    /** A screen started from an Activity joins its task; from anywhere else it needs its own. */
    private fun Intent.forCaller(context: Context): Intent =
        if (context is Activity) this else addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)

    private fun start(context: Context, intent: Intent): Boolean = try {
        context.startActivity(intent)
        true
    } catch (_: ActivityNotFoundException) {
        false
    } catch (_: SecurityException) {
        false
    }
}
