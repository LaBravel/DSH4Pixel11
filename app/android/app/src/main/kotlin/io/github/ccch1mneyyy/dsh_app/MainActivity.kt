package io.github.ccch1mneyyy.dsh_app

import android.Manifest
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.Color
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.plugin.common.MethodChannel
import io.github.ccch1mneyyy.dsh_app.companion.CompanionAssistant
import io.github.ccch1mneyyy.dsh_app.launch.LaunchScreen
import io.github.ccch1mneyyy.dsh_app.launch.LaunchThemeSync
import io.github.ccch1mneyyy.dsh_app.phone.PhoneControl
import io.github.ccch1mneyyy.dsh_app.phone.a11y.GeminiNanoScreen
import io.github.ccch1mneyyy.dsh_app.phone.a11y.NanoPrompt
import io.github.ccch1mneyyy.dsh_app.phone.a11y.NanoTasks
import io.github.ccch1mneyyy.dsh_app.remote.RemoteBackgroundService
import io.github.ccch1mneyyy.dsh_app.runtime.AndroidBackgroundProtection
import io.github.ccch1mneyyy.dsh_app.runtime.LaunchStart
import io.github.ccch1mneyyy.dsh_app.text.CachedTextActions
import java.lang.ref.WeakReference
import java.util.TimeZone

class MainActivity : FlutterActivity() {
    private var appChannel: MethodChannel? = null

    /** 端上模型（Gemini Nano）的状态与下载；设置 › AI › 本地模型。 */
    private var nanoChannel: MethodChannel? = null
    private val nanoMain = Handler(Looper.getMainLooper())
    private val assistantMain = Handler(Looper.getMainLooper())
    private var assistantYield: MethodChannel.Result? = null
    private val assistantYieldTimeout = Runnable { finishAssistantYield(false) }

    /** The selection toolbar's text actions, asked of the engine once (see [CachedTextActions]). */
    private var textActions: CachedTextActions? = null

    /**
     * One engine per process, outliving this activity: swiping the app away from recents keeps
     * Dart running, and with it the event subscriptions behind turn-finished / needs-you
     * notifications. Plugins are registered once, with the engine.
     */
    override fun provideFlutterEngine(context: Context): FlutterEngine = DshFlutterEngine.getOrCreate(context)

    override fun shouldDestroyEngineWithHost(): Boolean = false

    /**
     * This activity's own <meta-data> (normal theme, Flutter deep linking off), whichever launcher
     * alias opened it: Flutter reads it for getComponentName(), which is the alias — that has
     * none of it, and is disabled once the user picks another 桌面图标 (icons/).
     */
    override fun getMetaData(): Bundle? =
        packageManager.getActivityInfo(ComponentName(this, MainActivity::class.java), PackageManager.GET_META_DATA).metaData

    override fun onCreate(savedInstanceState: Bundle?) {
        // 「打开 App 时自动启动」: DSH boots while Flutter starts, not after its first frame.
        LaunchStart.onActivityCreate(this)
        // 本地屏幕理解（Gemini Nano / AICore）在这台机器上的状态：只有 UNAVAILABLE 才说明能力没开，
        // 依赖装了不代表模型在，模型在也不代表这个 APK 能用它。异步打一行日志，别拖慢启动。
        Thread {
            io.github.ccch1mneyyy.dsh_app.phone.a11y.GeminiNanoScreen.install(this)
            io.github.ccch1mneyyy.dsh_app.phone.a11y.LocalSummary.install(this)
            io.github.ccch1mneyyy.dsh_app.phone.a11y.NanoPrompt.install(this)
            // 手机上的 Gemini Nano 的 OpenAI 兼容端点（127.0.0.1:8790）：
            // 引擎（PRoot 里）通过它把手机本地的 Nano 当成一个模型用。
            io.github.ccch1mneyyy.dsh_app.nano.NanoChatServer.install(this)
            android.util.Log.i(
                "NanoChatServer",
                "start=" + io.github.ccch1mneyyy.dsh_app.nano.NanoChatServer.start(),
            )
            // 同一进程里立刻回环探一次：区分"App 自身连不上"和"只有 PRoot 里的引擎连不上"。
            Thread {
                try {
                    val url = java.net.URL("http://127.0.0.1:8790/v1/models")
                    val conn = url.openConnection() as java.net.HttpURLConnection
                    conn.connectTimeout = 3000
                    conn.readTimeout = 3000
                    val code = conn.responseCode
                    android.util.Log.i("NanoProbe", "in-process loopback HTTP $code")
                    conn.disconnect()
                } catch (e: Exception) {
                    android.util.Log.w("NanoProbe", "in-process loopback failed: " + (e.message ?: e.javaClass.simpleName), e)
                }
            }.start()
            val status = io.github.ccch1mneyyy.dsh_app.phone.a11y.GeminiNanoScreen.status(this)
            android.util.Log.i("GeminiNanoScreen", "imageDescription=$status (0=UNAVAILABLE 1=DOWNLOADABLE 2=DOWNLOADING 3=AVAILABLE)")
            android.util.Log.i(
                "NanoTasks",
                "tasks: " + io.github.ccch1mneyyy.dsh_app.phone.a11y.NanoTasks.statusLine(this),
            )
            android.util.Log.i(
                "NanoPrompt",
                io.github.ccch1mneyyy.dsh_app.phone.a11y.NanoPrompt.statusLine(),
            )
            // 断网自测：`am start ... --ez nano_selftest true` 时真跑一遍本地推理。
            // 这是"到底联网没有"的唯一硬证据 —— 关掉网络还能出结果，就是端上跑的。
            if (intent?.getBooleanExtra("nano_selftest", false) == true) {
                selfTest()
            }
        }.start()
        // 启动画面已关闭（用户要求直接进界面）：不再把系统启动窗口交接给 Dart 的启动动画。
        // 之后 Dart 侧 `dsh/launch begin` 拿不到 active，[LaunchController] 直接为空，首帧就是主界面。
        // 系统自己的闪屏（Android 12+ 的图标）仍在，但那是系统画的，不是我们的动画。
        if (false) LaunchScreen.onActivityCreate(this, coldDart = FlutterEngineCache.getInstance().get(ENGINE_ID) == null)
        // Recreated, or reopened from recents: the launch intent is an old notification tap or
        // link that was handled back then. Don't let the plugins route it again.
        if (savedInstanceState != null || intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) {
            intent.action = Intent.ACTION_MAIN
            intent.replaceExtras(Bundle())
        }
        super.onCreate(savedInstanceState)
        // Fully transparent system bars, no OEM scrim behind the gesture handle.
        window.statusBarColor = Color.TRANSPARENT
        window.navigationBarColor = Color.TRANSPARENT
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            window.isNavigationBarContrastEnforced = false
            window.isStatusBarContrastEnforced = false
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) window.setDecorFitsSystemWindows(false)
        current = WeakReference(this)
        // After LaunchScreen read what this launch's splash showed: the next ones show the icon
        // (and launch screen) chosen now (Android 13+).
        LaunchThemeSync.sync(this)
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        // Light / dark: a custom launch screen's plain splash colour (the page's) may change with it.
        LaunchThemeSync.sync(this)
        // The language: other apps' text actions are named in it.
        textActions?.forget()
    }

    override fun onStart() {
        super.onStart()
        RemoteBackgroundService.onHostStarted(applicationContext)
        AndroidBackgroundProtection.get(this).setAppVisible(true)
    }

    override fun onStop() {
        RemoteBackgroundService.onHostStopped()
        AndroidBackgroundProtection.get(this).setAppVisible(false)
        super.onStop()
        finishAssistantYield(true)
    }

    override fun onResume() {
        super.onResume()
        io.github.ccch1mneyyy.dsh_app.phone.background.BackgroundControl.get(applicationContext).restoreKeptChannel()
        inForeground = true
        // Another app may have been changed meanwhile.
        textActions?.forget()
        // Coming back counts as activity: the first frames may not be scheduled yet.
        framesActive = true
        applyRefreshRate()
    }

    /**
     * The window's preferred display mode, from the in-app refresh-rate setting.
     *
     * `preferredDisplayModeId = 0` means "no preference": the system picks, and its own
     * refresh-rate setting and power saving still decide. Apps that never ask stay at 60 or
     * 90 Hz on some 120 Hz phones (OriginOS, HyperOS, ColorOS); once an app does ask, those
     * systems show their per-app switch as an in-app setting – hence the setting in 设置 › 性能.
     *
     * auto: fastest mode while Flutter is producing frames, released after the last one.
     * max: pinned. system: never declared.
     */
    private fun applyRefreshRate() {
        val want = if (refreshMode == "max" || (refreshMode != "system" && framesActive)) {
            @Suppress("DEPRECATION")
            val display = windowManager.defaultDisplay
            val now = display.mode
            display.supportedModes
                .filter { it.physicalWidth == now.physicalWidth && it.physicalHeight == now.physicalHeight }
                .maxByOrNull { it.refreshRate }
        } else null
        val target = want?.modeId ?: 0
        if (window.attributes.preferredDisplayModeId != target) {
            window.attributes = window.attributes.apply { preferredDisplayModeId = target }
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return
        val view = flutterSurfaceView(findViewById<View>(FlutterActivity.FLUTTER_VIEW_ID)) ?: return
        if (view !== votedView) {
            votedView = view
            // Coming back from the background, onResume runs before the surface is made again.
            view.holder.addCallback(object : SurfaceHolder.Callback {
                override fun surfaceCreated(holder: SurfaceHolder) = applyRefreshRate()
                override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {}
                override fun surfaceDestroyed(holder: SurfaceHolder) {}
            })
        }
        val surface = view.holder.surface
        if (surface.isValid) surface.setFrameRate(want?.refreshRate ?: 0f, Surface.FRAME_RATE_COMPATIBILITY_DEFAULT)
    }

    /** Flutter's SurfaceView, which [applyRefreshRate] also votes on. */
    private var votedView: SurfaceView? = null

    private fun flutterSurfaceView(view: View?): SurfaceView? {
        if (view is SurfaceView) return view
        if (view is ViewGroup) {
            for (index in 0 until view.childCount) {
                flutterSurfaceView(view.getChildAt(index))?.let { return it }
            }
        }
        return null
    }

    override fun onPause() {
        inForeground = false
        framesActive = false
        applyRefreshRate()
        super.onPause()
    }

    /**
     * 断网自测：在**不联网**的前提下把端上链路各跑一次，把原始结果打进日志。
     *
     * 存在的理由：要确认"到底是不是本地 Gemini Nano，还是要联网的云模型"。
     * 唯一可信的判据是"飞机模式下还能出结果"，不是念文档。
     * 只由 `--ez nano_selftest true` 触发，正常启动不跑。
     */
    private fun selfTest() {
        val tag = "NanoSelfTest"
        val app = applicationContext
        // 造一张有字的图：白底黑字，避免模型说"这是一张纯色图片"。
        val bmp = android.graphics.Bitmap.createBitmap(900, 500, android.graphics.Bitmap.Config.ARGB_8888)
        val canvas = android.graphics.Canvas(bmp)
        canvas.drawColor(android.graphics.Color.WHITE)
        val paint = android.graphics.Paint().apply {
            color = android.graphics.Color.BLACK
            textSize = 46f
            isAntiAlias = true
        }
        canvas.drawText("允许 拒绝", 60f, 120f, paint)
        canvas.drawText("这是一次权限请求", 60f, 200f, paint)
        canvas.drawText("取消", 60f, 280f, paint)

        val network = isNetworkUp()
        android.util.Log.i(tag, "selftest start, network=$network")

        run {
            val t0 = android.os.SystemClock.elapsedRealtime()
            val r = io.github.ccch1mneyyy.dsh_app.phone.a11y.GeminiNanoScreen.describe(app, bmp, 8000)
            android.util.Log.i(tag, "describe(${android.os.SystemClock.elapsedRealtime() - t0}ms) = $r")
        }
        run {
            val t0 = android.os.SystemClock.elapsedRealtime()
            // 摘要的 ARTICLE 输入类型要求 ≥400 字，太短会直接被拒（这条是实测出来的约束）。
            val text = "今天下午三点和设计组过一遍登录页的交互流程，重点是把第三方登录的回跳链路和验证码倒计时在弱网下的表现对齐；四点去体检，记得带医保卡和上次的化验单，体检完了顺便把报销单交到财务那里。晚上回来把本周的复盘写完：一是这周屏幕识别的接入进度，二是真机上发现的问题清单，三是下周要和后端确认的接口口径。另外明天上午十点跟运营过一遍推送文案，下午两点和测试对一遍回归范围，晚上八点之前把发版说明发出去。还有几件小事别忘了：给设计组的同学回一下昨天那份标注稿的意见，把会议室重新订一下，顺便问一下行政那边的门禁卡什么时候能办下来。"
            val long = text.repeat(3) // 凑到 ≥400 字（ARTICLE 下限）`n            android.util.Log.i(tag, "summarize input length=${long.length}")
            val r = io.github.ccch1mneyyy.dsh_app.phone.a11y.NanoTasks.summarize(app, long, 10000)
            android.util.Log.i(tag, "summarize(${android.os.SystemClock.elapsedRealtime() - t0}ms) = $r")
        }
        run {
            val t0 = android.os.SystemClock.elapsedRealtime()
            val r = io.github.ccch1mneyyy.dsh_app.phone.a11y.NanoPrompt.line("允许 拒绝 这是一次权限请求 取消", bmp)
            android.util.Log.i(tag, "prompt(${android.os.SystemClock.elapsedRealtime() - t0}ms) = $r")
        }
        android.util.Log.i(tag, "selftest end, network=$network")
    }

    /** 只用于自测日志：把网络状态一起打出来对照（这条链本该断网也能跑）。 */
    private fun isNetworkUp(): Boolean = try {
        val cm = getSystemService(android.content.Context.CONNECTIVITY_SERVICE) as android.net.ConnectivityManager
        val caps = cm.activeNetwork?.let { cm.getNetworkCapabilities(it) }
        caps != null && (caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI) ||
            caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_CELLULAR))
    } catch (e: Exception) {
        false
    }

    private fun finishAssistantYield(stopped: Boolean) {
        assistantMain.removeCallbacks(assistantYieldTimeout)
        assistantYield?.success(stopped)
        assistantYield = null
    }

    /** Per activity: the handler acts on this activity, so it goes with it (see [cleanUpFlutterEngine]). */
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        textActions = CachedTextActions.install(flutterEngine)
        appChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dsh/app")
        appChannel!!.setMethodCallHandler { call, result ->
            when (call.method) {
                "getTimeZoneId" -> result.success(TimeZone.getDefault().id)
                "companionAssistantStatus" -> result.success(mapOf(
                    "selected" to CompanionAssistant.selected(this),
                    "sharePage" to CompanionAssistant.sharePage(this),
                    "calendarAllowed" to (checkSelfPermission(Manifest.permission.READ_CALENDAR) == PackageManager.PERMISSION_GRANTED),
                ))
                "requestCompanionCalendar" -> {
                    requestPermissions(arrayOf(Manifest.permission.READ_CALENDAR), CALENDAR_PERMISSION_REQUEST)
                    result.success(null)
                }
                "openCompanionPermissions" -> {
                    startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", packageName, null)))
                    result.success(null)
                }
                "configureCompanionAssistantPage" -> {
                    CompanionAssistant.setSharePage(this, call.arguments as Boolean)
                    result.success(null)
                }
                "openCompanionAssistantSettings" -> result.success(CompanionAssistant.openSettings(this))
                "yieldCompanionAssistant" -> {
                    if (!inForeground) {
                        result.success(true)
                    } else {
                        assistantYield = result
                        if (moveTaskToBack(true)) assistantMain.postDelayed(assistantYieldTimeout, 2_000)
                        else finishAssistantYield(false)
                    }
                }
                "initializePairingScanner" -> {
                    try {
                        io.github.ccch1mneyyy.dsh_app.mlkit.MlKitRuntime.initialize(applicationContext)
                        result.success(null)
                    } catch (_: Exception) {
                        result.error("scanner_initialization_failed", "The barcode scanner could not be initialized", null)
                    }
                }
                // A browser sign-in finished (a Custom Tab on top of this task): clearing down
                // to this activity closes the tab and shows the app again.
                // 设置 → 性能 → 刷新率: auto | max | system, and whether Flutter is drawing.
                "setRefreshRateMode" -> {
                    when (call.argument<String>("mode")) {
                        "auto", "max", "system" -> refreshMode = call.argument<String>("mode")!!
                    }
                    applyRefreshRate()
                    result.success(null)
                }
                "setFrameActive" -> {
                    framesActive = call.argument<Boolean>("active") ?: framesActive
                    applyRefreshRate()
                    result.success(null)
                }
                "bringToFront" -> {
                    startActivity(
                        Intent(this, MainActivity::class.java)
                            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP),
                    )
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        nanoChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dsh/nano")
        nanoChannel!!.setMethodCallHandler { call, result ->
            when (call.method) {
                "status" -> nanoStatus(result)
                "download" -> result.success(nanoDownload(call.argument<String>("task")))
                // 「屏幕像素不出设备」：读屏不把截图交给模型，只给本地识别出来的文字。
                "pixelsLocal" -> result.success(
                    (PhoneControl.get(applicationContext).policiesMap()["pixelsStayLocal"] as? Boolean) ?: true,
                )
                "setPixelsLocal" -> {
                    val on = call.argument<Boolean>("on") ?: true
                    val ok = PhoneControl.get(applicationContext)
                        .setPolicies(mapOf("pixelsStayLocal" to on))
                    result.success(ok)
                }
                else -> result.notImplemented()
            }
        }
    }

    /**
     * `dsh/nano` 的 `status()`：四个端上能力此刻的 ML Kit 状态。
     *
     * 码值就是 `FeatureStatus`：0 UNAVAILABLE / 1 DOWNLOADABLE / 2 DOWNLOADING /
     * 3 AVAILABLE。每项最多等 3 秒、四项串着来，所以放到后台线程算、算完回主线程
     * 答复 —— 在 handler 里直接 `.get()` 会把主线程按住的正是设置页打开的那一刻。
     */
    private fun nanoStatus(result: MethodChannel.Result) {
        val context = applicationContext
        Thread {
            GeminiNanoScreen.install(context)
            val tasks = NanoTasks.status(context)
            val payload = mapOf(
                "imageDescription" to GeminiNanoScreen.status(context),
                "summary" to (tasks[NanoTasks.Task.summary] ?: 0),
                "proofread" to (tasks[NanoTasks.Task.proofread] ?: 0),
                "rewrite" to (tasks[NanoTasks.Task.rewrite] ?: 0),
                "prompt" to NanoPrompt.checkStatus(),
            )
            android.util.Log.i("NanoChannel", "status: $payload")
            nanoMain.post { result.success(payload) }
        }.start()
    }

    /**
     * `dsh/nano` 的 `download(task)`：**只触发**，立刻返回是否认得这个任务名。
     * 下没下完由前端轮询 `status()` 得知（见 design/15-nano-settings.md）；建客户端
     * 与 `downloadFeature` 都可能慢，所以下载本身也在后台线程。不认识的任务名返回
     * false，Dart 侧据此如实说"没能开始下载"，而不是假装在下载。
     */
    private fun nanoDownload(task: String?): Boolean {
        val context = applicationContext
        val done: (Boolean) -> Unit = { ok -> android.util.Log.i("NanoChannel", "download $task completed=$ok") }
        return when (task) {
            "imageDescription" -> {
                GeminiNanoScreen.install(context)
                Thread { GeminiNanoScreen.download(context, done) }.start()
                true
            }
            "summary" -> {
                Thread { NanoTasks.download(context, NanoTasks.Task.summary, done) }.start()
                true
            }
            "proofread" -> {
                Thread { NanoTasks.download(context, NanoTasks.Task.proofread, done) }.start()
                true
            }
            "rewrite" -> {
                Thread { NanoTasks.download(context, NanoTasks.Task.rewrite, done) }.start()
                true
            }
            "prompt" -> {
                Thread { NanoPrompt.download(done) }.start()
                true
            }
            else -> false
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        finishAssistantYield(false)
        appChannel?.setMethodCallHandler(null)
        appChannel = null
        nanoChannel?.setMethodCallHandler(null)
        nanoChannel = null
        textActions = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    // Back on the home screen sends the app to the background instead of finishing the activity
    // (Android 12's default for launcher roots): coming back finds it as it was.
    override fun popSystemNavigator(): Boolean = moveTaskToBack(true)

    /** Flutter produced a frame recently (see RefreshRateService): auto mode follows it. */
    private var framesActive = true

    companion object {
        private const val ENGINE_ID = "dsh-main"
        private const val CALENDAR_PERMISSION_REQUEST = 441

        /** 设置 › 性能 › 刷新率; the Flutter side owns the stored choice. */
        private var refreshMode = "auto"

        /** The app is on screen (resumed). */
        @Volatile var inForeground = false
            private set

        /** The activity now, for what needs one later (the splash theme of the next launches). */
        @Volatile var current: WeakReference<MainActivity>? = null
            private set
    }
}
