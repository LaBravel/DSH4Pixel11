package io.github.ccch1mneyyy.dsh_app.today

import android.content.ComponentName
import android.content.Context
import android.media.MediaMetadata
import android.media.session.MediaController
import android.media.session.MediaSessionManager
import android.media.session.PlaybackState
import android.os.SystemClock
import android.util.Log
import io.github.ccch1mneyyy.dsh_app.companion.NoticeListener

/**
 * `media.*` —— 6 个方法，其中 **5 个是有副作用的动作**。
 *
 * ```json
 * media.now_playing {}                      → { pkg, title, artist, album, durationMs, positionMs,
 *                                               playing, canSeek, canSkip } | null
 * media.play        {}                      → { ok: true } | { ok: false, reason }
 * media.pause       {}                      → { ok: true } | { ok: false, reason }
 * media.next        {}                      → { ok: true } | { ok: false, reason }
 * media.previous    {}                      → { ok: true } | { ok: false, reason }
 * media.seek        { positionMs }          → { ok: true } | { ok: false, reason }
 * ```
 *
 * ⚠ **有副作用，绝不重试**：`play`/`pause`/`next`/`previous`/`seek` 是对**别的 app** 的操作。
 * 重试会变成"按了两次下一首"。失败就返回 `{ok:false, reason}` 交上层决定（由人决定再按一次）。
 *
 * `reason` 只有四个取值：
 *   - `no_session`  —— 现在没有活跃媒体会话
 *   - `unsupported` —— 会话存在，但 `PlaybackState.actions` 不支持这个操作（**盲调会让部分 app 崩**）
 *   - `security`    —— 没有通知监听权限，`getActiveSessions` 抛了 SecurityException
 *   - `internal`    —— 其它异常
 *
 * 权限：`getActiveSessions` 要求调用方持有通知监听权限
 * （我们已经有 `BIND_NOTIFICATION_LISTENER_SERVICE`，manifest 早已声明），
 * 所以这里传 `NoticeListener` 的 `ComponentName`。**不申请任何权限**。
 *
 * 线程：`getActiveSessions` 与 transport controls 都是轻量 binder 调用，但仍在
 * TodayPlugin 的 io 执行器上跑（不占主线程）。
 */
internal object MediaReader {

    private const val TAG = "DshTodayMedia"

    // ── media.now_playing ───────────────────────────────────────────────────

    /**
     * 当前媒体状态。多个会话同时活跃时的选择规则（Lead 定的，见 README）：
     *   1. `PlaybackState.STATE_PLAYING` 的第一个（正在播的最可能是用户想看的）
     *   2. 否则 `isActive == true` 的第一个
     *   3. 都没有 → `null`
     * 无通知监听权限（SecurityException）→ `null`。
     */
    fun nowPlaying(context: Context): Map<String, Any?>? {
        val controller = pickSession(context) ?: return null
        val state = controller.playbackState
        val metadata = controller.metadata
        val durationMs = metadata?.getLong(MediaMetadata.METADATA_KEY_DURATION)?.takeIf { it > 0 }
        val playing = state?.state == PlaybackState.STATE_PLAYING
        return linkedMapOf<String, Any?>(
            "pkg" to controller.packageName,
            "title" to metadata?.getString(MediaMetadata.METADATA_KEY_TITLE),
            "artist" to metadata?.getString(MediaMetadata.METADATA_KEY_ARTIST),
            "album" to metadata?.getString(MediaMetadata.METADATA_KEY_ALBUM),
            "durationMs" to durationMs,
            "positionMs" to estimatePosition(state, durationMs),
            "playing" to playing,
            "canSeek" to supports(state, PlaybackState.ACTION_SEEK_TO),
            "canSkip" to supports(state, PlaybackState.ACTION_SKIP_TO_NEXT),
        )
    }

    /**
     * 估算当前播放位置。
     *
     * `PlaybackState.position` 是**上次状态更新时**的快照，可能几分钟前的 —— 直接返回它会让
     * 进度条卡住。所以：只有在 **正在播放** 时才按 `speed` 推进：
     *
     *     position + (elapsedRealtime() - lastPositionUpdateTime) * playbackSpeed
     *
     * 两个容易写错的地方：
     *   1. `lastPositionUpdateTime` 是 **`SystemClock.elapsedRealtime()` 基数**，
     *      不是 `currentTimeMillis()` —— 用后者的差会是负数或巨大值。
     *   2. paused / buffering 时**不能推进**（否则暂停后进度条还在走）。
     *   推进后再夹到 `[0, duration]`。
     */
    private fun estimatePosition(state: PlaybackState?, durationMs: Long?): Long? {
        val base = state?.position ?: return null
        if (base < 0) return null
        val advance = if (state.state == PlaybackState.STATE_PLAYING) {
            val elapsed = (SystemClock.elapsedRealtime() - state.lastPositionUpdateTime).coerceAtLeast(0L)
            (elapsed * state.playbackSpeed).toLong()
        } else {
            0L
        }
        val raw = base + advance
        val capped = if (durationMs != null && durationMs > 0) raw.coerceAtMost(durationMs) else raw
        return capped.coerceAtLeast(0L)
    }

    // ── 动作类（5 个） ───────────────────────────────────────────────────────

    fun play(context: Context): Map<String, Any?> = runAction(
        context,
        supported = { actions ->
            actions and PlaybackState.ACTION_PLAY != 0L ||
                actions and PlaybackState.ACTION_PLAY_PAUSE != 0L
        },
        invoke = { it.transportControls.play() },
    )

    fun pause(context: Context): Map<String, Any?> = runAction(
        context,
        supported = { actions ->
            actions and PlaybackState.ACTION_PAUSE != 0L ||
                actions and PlaybackState.ACTION_PLAY_PAUSE != 0L
        },
        invoke = { it.transportControls.pause() },
    )

    fun next(context: Context): Map<String, Any?> = runAction(
        context,
        supported = { actions -> actions and PlaybackState.ACTION_SKIP_TO_NEXT != 0L },
        invoke = { it.transportControls.skipToNext() },
    )

    fun previous(context: Context): Map<String, Any?> = runAction(
        context,
        supported = { actions -> actions and PlaybackState.ACTION_SKIP_TO_PREVIOUS != 0L },
        invoke = { it.transportControls.skipToPrevious() },
    )

    /**
     * 跳到指定位置。校验：`positionMs >= 0`，且拿到 duration 时不得超出。
     * 不满足 → `{ok:false, reason:"unsupported"}`（"这个位置不可 seek"就是 unsupported 的含义）。
     */
    fun seek(context: Context, positionMs: Long?): Map<String, Any?> {
        val target = positionMs ?: return failure("unsupported")
        if (target < 0) return failure("unsupported")
        val sessions = activeSessions(context) ?: return failure("security")
        val controller = pickFrom(sessions) ?: return failure("no_session")
        val state = controller.playbackState
        val duration = controller.metadata
            ?.getLong(MediaMetadata.METADATA_KEY_DURATION)
            ?.takeIf { it > 0 }
        if (duration != null && target > duration) return failure("unsupported")
        if (!supports(state, PlaybackState.ACTION_SEEK_TO)) return failure("unsupported")
        return try {
            controller.transportControls.seekTo(target)
            linkedMapOf<String, Any?>("ok" to true)
        } catch (e: Exception) {
            Log.w(TAG, "seek failed: " + e.javaClass.simpleName)
            failure("internal")
        }
    }

    // ── 共用 ────────────────────────────────────────────────────────────────

    /**
     * 动作的统一执行体。**先检查再调用**，绝不盲调；
     * 调用后**不读状态确认**（媒体控制是异步的，立刻读只会拿到旧值，让上层延迟查 now_playing）。
     *
     * 一次 `getActiveSessions` 同时决定 reason：拿不到 = security，拿到但没活跃 = no_session。
     */
    private fun runAction(
        context: Context,
        supported: (Long) -> Boolean,
        invoke: (MediaController) -> Unit,
    ): Map<String, Any?> {
        val sessions = activeSessions(context) ?: return failure("security")
        val controller = pickFrom(sessions) ?: return failure("no_session")
        val state = controller.playbackState
        val actions = state?.actions ?: 0L
        if (state == null || !supported(actions)) return failure("unsupported")
        return try {
            invoke(controller)
            // 不读状态、不重试：异步控制，结果由上层稍后查 now_playing。
            linkedMapOf<String, Any?>("ok" to true)
        } catch (e: Exception) {
            Log.w(TAG, "media action failed: " + e.javaClass.simpleName)
            failure("internal")
        }
    }

    /**
     * 取当前活跃会话并选一个。
     * `MediaSessionManager.getActiveSessions` 需要通知监听权限；没有就抛 SecurityException。
     *
     * 返回的 `MediaController` **不 release**：它们是 manager 维护并共享的实例，
     * release 会断开 binder，影响后续调用（每次 getActiveSessions 会重建，但没必要制造抖动）。
     */
    private fun pickSession(context: Context): MediaController? {
        val sessions = activeSessions(context) ?: return null
        return pickFrom(sessions)
    }

    /** 选择规则：正在播的第一个 → 否则 isActive 的第一个 → 否则 null。 */
    private fun pickFrom(sessions: List<MediaController>): MediaController? {
        if (sessions.isEmpty()) return null
        sessions.firstOrNull { it.playbackState?.state == PlaybackState.STATE_PLAYING }
            ?.let { return it }
        return sessions.firstOrNull { it.playbackState?.isActive == true }
    }

    /** null = 无权限 / 异常（调用方据此把 reason 说成 security，而不是 no_session）。 */
    private fun activeSessions(context: Context): List<MediaController>? = try {
        val manager = context.getSystemService(MediaSessionManager::class.java)
            ?: return null
        val component = ComponentName(context.packageName, NoticeListener::class.java.name)
        manager.getActiveSessions(component)
    } catch (e: SecurityException) {
        // 没有通知监听权限：与 perm.status.notification == false 对得上。
        null
    } catch (e: Exception) {
        Log.w(TAG, "getActiveSessions failed: " + e.javaClass.simpleName)
        null
    }

    private fun supports(state: PlaybackState?, action: Long): Boolean =
        state != null && (state.actions and action) != 0L

    private fun failure(reason: String): Map<String, Any?> =
        linkedMapOf<String, Any?>("ok" to false, "reason" to reason)
}
