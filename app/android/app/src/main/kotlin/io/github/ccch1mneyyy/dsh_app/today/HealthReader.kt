package io.github.ccch1mneyyy.dsh_app.today

import android.content.Context
import android.util.Log
import androidx.health.connect.client.HealthConnectClient
import androidx.health.connect.client.records.ExerciseSessionRecord
import androidx.health.connect.client.records.RestingHeartRateRecord
import androidx.health.connect.client.records.SleepSessionRecord
import androidx.health.connect.client.records.StepsRecord
import androidx.health.connect.client.request.ReadRecordsRequest
import androidx.health.connect.client.time.TimeRangeFilter
import java.time.Instant
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.coroutines.Continuation
import kotlin.coroutines.CoroutineContext
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.coroutines.startCoroutine

/**
 * `health.range { fromMs, toMs }` → `Map?`，对应 design/06-today-channel-protocol.md。
 *
 * 返回：{ steps, sleepMinutes, restingHr, exerciseMinutes, source: "health_connect" }
 *   - 每个指标：有数据给值，**无数据给 null（不是 0）**——0 和"没有数据"必须能区分
 *   - SDK 不可用 / 没授健康读权限 / 客户端建不起来 → 整体返回 null
 *
 * 失败一律 null，不抛异常。
 *
 * ── 这一版是**直连**（不再反射）──
 * 上一版用 `Class.forName("androidx.health.connect.client.HealthConnectClient")` 反射，
 * 审计结论是那条路**永远走不到**：那个类是 **client SDK**，必须编进 APK；Health Connect
 * 本身是另一个 app/平台模块。仓库里没有依赖 → `forName` 必失败 → sdkStatus 恒 -1 →
 * health.range 恒 null → 早报永远说"健康缺数据"。
 *
 * 现在 `app/android/app/build.gradle.kts` 里有：
 *   implementation("androidx.health.connect:connect-client:1.1.0")
 * 所以直接 import。**没装 Health Connect 的机器**：`getSdkStatus` 返回 1（不可用），
 * 各方法返回 null，App 照常启动（不再有 NoClassDefFoundError 风险）。
 *
 * ── suspend 怎么调（不用 kotlinx-coroutines）──
 * HC 的 API 全是 `suspend`。仓库现状是 0 处 coroutines 引用，而引一个 coroutines 版本
 * 还要跟 Kotlin 2.4.0 对齐（写错就整个构建挂掉）。所以这里用 **stdlib 的
 * `startCoroutine` + 自己的 [ContinuationBox]** 桥接：一个 suspend block 里做完 4 次读取，
 * 只等一个 latch。**零额外依赖**。
 * 若将来仓库统一引入 coroutines，把 [readAll] 里的 block 换成 `runBlocking { }` 即可，
 * 其余代码不用动。
 *
 * ── 权限 ──
 * targetSdk=28，Health Connect 认的是 **androidx.health.READ_*** 那套旧权限名
 * （`android.permission.health.*` 是 targetSdk 34+ 才认的）。两种都接受（见 [Metric]）。
 * manifest 里声明的是 `androidx.health.*` 四条。**本文件不申请任何权限**
 * （全局铁律：只引导，`perm.open { what: "health" }`）。
 *
 * 线程：内部阻塞等待（最多 [READ_TIMEOUT_MS]），只能在工作线程调用
 * （TodayPlugin 的 io 执行器）。
 */
internal object HealthReader {

    private const val TAG = "DshTodayHealth"

    /** SDK 不可用 / 异常时的 healthSdk 取值（与 HealthConnectClient 的常量分开，便于上报）。 */
    const val SDK_NO_CLASS = -1

    /**
     * `HealthConnectClient.SDK_UNAVAILABLE` / `SDK_UNAVAILABLE_PROVIDER_UPDATE_REQUIRED` / `SDK_AVAILABLE`。
     * 用 `val` 而不是 `const val`：`const val` 的初始化器必须是编译期常量，而这里引的是
     * AndroidX 库里的常量 —— 它是否为 Kotlin `const` 不由我们决定，写 `const` 有编译失败风险。
     */
    val SDK_UNAVAILABLE = HealthConnectClient.SDK_UNAVAILABLE
    val SDK_UNAVAILABLE_UPDATE_REQUIRED = HealthConnectClient.SDK_UNAVAILABLE_PROVIDER_UPDATE_REQUIRED
    val SDK_AVAILABLE = HealthConnectClient.SDK_AVAILABLE

    private const val READ_TIMEOUT_MS = 6_000L
    private const val CACHE_MS = 60_000L

    /** 指标 → 记录类 → 许可它的两种权限写法。 */
    private class Metric(val legacyPermission: String, val platformPermission: String) {
        val permissions get() = listOf(legacyPermission, platformPermission)
    }

    private val STEPS = Metric("androidx.health.READ_STEPS", "android.permission.health.READ_STEPS")
    private val SLEEP = Metric("androidx.health.READ_SLEEP", "android.permission.health.READ_SLEEP")
    private val RESTING_HR = Metric(
        "androidx.health.READ_RESTING_HEART_RATE",
        "android.permission.health.READ_RESTING_HEART_RATE",
    )
    private val EXERCISE = Metric(
        "androidx.health.READ_EXERCISE",
        "android.permission.health.READ_EXERCISE",
    )

    private val ALL = listOf(STEPS, SLEEP, RESTING_HR, EXERCISE)

    /**
     * granted 的 60 秒缓存：Dart 侧每次开采集都会先问 `perm.status`，而
     * `getGrantedPermissions()` 是一次跨进程调用。缓存只影响"问得快不快"，
     * 撤销权限后最多 60 秒内翻转（协议要求"能正确翻转"，不是"立刻翻转"）。
     */
    @Volatile
    private var cachedGranted: Boolean? = null

    @Volatile
    private var cachedAtMs = 0L

    /** 四种指标权限都齐了才算 health=true。 */
    fun granted(context: Context): Boolean {
        val now = System.currentTimeMillis()
        cachedGranted?.let { cached -> if (now - cachedAtMs < CACHE_MS) return cached }
        val value = computeGranted(context)
        cachedGranted = value
        cachedAtMs = now
        return value
    }

    private fun computeGranted(context: Context): Boolean {
        val client = client(context) ?: return false
        val set = grantedPermissions(client) ?: return false
        return ALL.all { metric -> metric.permissions.any { it in set } }
    }

    /** SDK 状态；拿不到返回 [SDK_NO_CLASS]。 */
    fun sdkStatus(context: Context): Int = try {
        HealthConnectClient.getSdkStatus(context)
    } catch (e: Exception) {
        Log.w(TAG, "getSdkStatus failed: " + e.javaClass.simpleName)
        SDK_NO_CLASS
    }

    /**
     * 读区间内的四类指标。null = SDK 不可用 / 没权限 / 客户端建不起来。
     * 有权限时总返回 Map（拿不到的指标键为 null）。
     */
    fun range(context: Context, fromMs: Long, toMs: Long): Map<String, Any?>? {
        if (toMs <= fromMs) return null
        if (sdkStatus(context) != SDK_AVAILABLE) return null
        val client = client(context) ?: return null
        val grantedSet = grantedPermissions(client) ?: return null
        if (!ALL.any { metric -> metric.permissions.any { it in grantedSet } }) return null

        val filter = TimeRangeFilter.between(
            Instant.ofEpochMilli(fromMs),
            Instant.ofEpochMilli(toMs),
        )
        val snapshot = readAll(client, filter, grantedSet) ?: return null

        val steps = snapshot.steps.takeIf { it.isNotEmpty() }?.sumOf { it.count }
        val sleepMinutes = minutes(snapshot.sleep) { it.startTime to it.endTime }
        val exerciseMinutes = minutes(snapshot.exercise) { it.startTime to it.endTime }
        val restingHr = snapshot.restingHr
            .takeIf { it.isNotEmpty() }
            ?.map { it.beatsPerMinute.toDouble() }
            ?.average()
            ?.let { Math.round(it * 10.0) / 10.0 }

        return linkedMapOf(
            "steps" to steps,
            "sleepMinutes" to sleepMinutes,
            "restingHr" to restingHr,
            "exerciseMinutes" to exerciseMinutes,
            "source" to "health_connect",
        )
    }

    // ── 直连实现 ────────────────────────────────────────────────────────────

    /** 建客户端。SDK 不可用 / provider 缺失 → null（不抛）。 */
    private fun client(context: Context): HealthConnectClient? = try {
        if (HealthConnectClient.getSdkStatus(context) != SDK_AVAILABLE) {
            null
        } else {
            HealthConnectClient.getOrCreate(context)
        }
    } catch (e: Exception) {
        // UnsupportedOperationException：provider 可查但客户端起不来。
        Log.w(TAG, "client unavailable: " + e.javaClass.simpleName)
        null
    }

    private fun grantedPermissions(client: HealthConnectClient): Set<String>? =
        runSuspending(READ_TIMEOUT_MS) { client.permissionController.getGrantedPermissions() }
            .getOrNull()

    /** 一次 suspend block 里做完 4 次读取：一个 latch、一个超时。 */
    private fun readAll(
        client: HealthConnectClient,
        filter: TimeRangeFilter,
        granted: Set<String>,
    ): Snapshot? {
        val want = { metric: Metric -> metric.permissions.any { it in granted } }
        return runSuspending(READ_TIMEOUT_MS) {
            Snapshot(
                steps = if (want(STEPS)) {
                    client.readRecords(
                        ReadRecordsRequest(recordType = StepsRecord::class, timeRangeFilter = filter),
                    ).records
                } else {
                    emptyList()
                },
                sleep = if (want(SLEEP)) {
                    client.readRecords(
                        ReadRecordsRequest(recordType = SleepSessionRecord::class, timeRangeFilter = filter),
                    ).records
                } else {
                    emptyList()
                },
                restingHr = if (want(RESTING_HR)) {
                    client.readRecords(
                        ReadRecordsRequest(recordType = RestingHeartRateRecord::class, timeRangeFilter = filter),
                    ).records
                } else {
                    emptyList()
                },
                exercise = if (want(EXERCISE)) {
                    client.readRecords(
                        ReadRecordsRequest(recordType = ExerciseSessionRecord::class, timeRangeFilter = filter),
                    ).records
                } else {
                    emptyList()
                },
            )
        }.getOrNull()
    }

    private class Snapshot(
        val steps: List<StepsRecord>,
        val sleep: List<SleepSessionRecord>,
        val restingHr: List<RestingHeartRateRecord>,
        val exercise: List<ExerciseSessionRecord>,
    )

    /**
     * 会话类记录的时长求和（分钟）；一条都没有 → null。
     * 用单一定义 + 类型参数：两个 `minutes(records, ...)` 重载在 JVM 擦除后会签名冲突
     * （`minutes(List, Function1)`），Kotlin 会直接报 platform declaration clash。
     */
    private inline fun <T> minutes(records: List<T>, range: (T) -> Pair<Instant, Instant>): Long? =
        sumMinutes(records.map { range(it) })

    private fun sumMinutes(spans: List<Pair<Instant, Instant>>): Long? {
        var total = 0L
        var found = false
        for ((start, end) in spans) {
            val ms = end.toEpochMilli() - start.toEpochMilli()
            if (ms > 0) {
                total += ms
                found = true
            }
        }
        return if (found) total / 60_000L else null
    }

    // ── suspend 桥（stdlib，不需要 kotlinx-coroutines）────────────────────────

    /**
     * 把 suspend block 当"发出去 + 等回调"：`startCoroutine` 在当前线程跑到第一个挂起点，
     * 之后由 Health Connect 的回调 resume，[ContinuationBox] 的 latch 放开。
     *
     * 只用 `kotlin.coroutines`（stdlib），不引 kotlinx-coroutines —— 仓库现状是 0 处引用，
     * 而 coroutines 版本还得跟 Kotlin 2.4.0 对齐，写错就整个构建失败。
     */
    private fun <T> runSuspending(timeoutMs: Long, block: suspend () -> T): Result<T> {
        val box = ContinuationBox<T>()
        return try {
            block.startCoroutine(box)
            box.await(timeoutMs)
        } catch (e: Throwable) {
            Log.w(TAG, "suspend call failed: " + e.javaClass.simpleName)
            Result.failure(e)
        }
    }

    private class ContinuationBox<T> : Continuation<T> {
        private val latch = CountDownLatch(1)

        @Volatile
        private var value: Result<T>? = null

        override val context: CoroutineContext get() = EmptyCoroutineContext

        override fun resumeWith(result: Result<T>) {
            value = result
            latch.countDown()
        }

        fun await(timeoutMs: Long): Result<T> {
            if (!latch.await(timeoutMs, TimeUnit.MILLISECONDS)) {
                throw IllegalStateException("Health Connect timeout ${timeoutMs}ms")
            }
            return value ?: Result.failure(IllegalStateException("Health Connect returned no result"))
        }
    }
}
