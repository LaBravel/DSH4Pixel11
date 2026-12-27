package io.github.ccch1mneyyy.dsh_app.phone.a11y

/**
 * 本地识别当前屏幕的**结构**：这是哪一类页面、有几个可操作目标、要你注意什么。
 *
 * 为什么需要它：
 *   `screen` 给模型的是**节点树**（谁可点、谁可输入），信息全但没有"这是一屏什么"。
 *   模型拿到 40 行元素仍要自己猜"这是登录页还是支付确认"。这一层把猜测收成本地判断：
 *   纯函数、毫秒级、不联网、不用下载模型，先把"看得懂"这一半做实。
 *
 * 与大模型的分工（design/13）：
 *   · 这里：结构 + 关键词 → 页面类型与要点（确定性，可解释，给 reasons）
 *   · Gemini Nano（AICore，本地）：对截图做一句话描述（下一阶段，需要 GenAI 依赖）
 *   · ML Kit OCR（已有 `MlKitLocalOcr`）：画布/WebView 里节点树看不到的文字
 *
 * 纪律：**只描述，不代替动作**。它不点、不输入、不判断"该不该做"，只告诉模型现在是什么局面。
 */
internal object LocalScreenReader {

    /** 一屏的本地判读结果。`reasons` 是可解释的依据，模型可以据此反驳。 */
    data class Reading(
        val kind: Kind,
        val reasons: List<String>,
        val actions: Int,
        val inputs: Int,
        val lists: Int,
        val texts: Int,
        val packageName: String?,
    ) {
        val confident: Boolean get() = reasons.isNotEmpty()

        /** 给模型看的一行（放在 screen 结果末尾）。 */
        fun line(): String = buildString {
            append("[本地识别] ").append(kind.label)
            append("：").append(actions).append(" 个可操作")
            if (inputs > 0) append("、").append(inputs).append(" 个输入框")
            if (lists > 0) append("、").append(lists).append(" 个列表")
            if (texts > 0) append("、").append(texts).append(" 段文字")
            if (reasons.isNotEmpty()) append("（依据：").append(reasons.joinToString("、")).append("）")
        }
    }

    enum class Kind(val label: String) {
        permission("权限/授权弹窗"),
        dialog("对话框"),
        payment("支付/确认"),
        form("表单/输入页"),
        login("登录/注册"),
        list("列表/信息流"),
        player("播放/媒体"),
        home("桌面"),
        page("普通页面"),
    }

    // 只在**元素文本**里找线索：这些词出现在标签上，通常意味着这一屏想让你做一件事。
    private val PERMISSION = listOf("允许", "拒绝", "授权", "始终允许", "仅在使用时", "不再询问")
    private val PAYMENT = listOf("支付", "付款", "确认支付", "金额", "订单", "结算", "输入密码", "指纹", "面容")
    private val LOGIN = listOf("登录", "注册", "验证码", "密码", "账号", "手机号", "一键登录")
    private val MEDIA = listOf("播放", "暂停", "下一集", "倍速", "弹幕", "全屏")
    private val DIALOG_HINTS = listOf("取消", "确定", "知道了", "稍后", "允许", "拒绝")

    private val LAUNCHER_HINTS = listOf("launcher", "home", "桌面")

    /**
     * 判读一屏。`screen` 是当前格式化结果；调用方保证它来自最近一次抓取。
     *
     * 判定顺序即优先级：权限 > 支付 > 登录 > 对话框 > 表单 > 播放 > 列表 > 桌面 > 普通。
     * 顺序不是随手排的：一个人同时看到"允许"和"取消"，第一件要紧的事是授权，不是取消。
     */
    fun read(text: String, packageName: String?): Reading {
        val lines = text.lines().map { it.trim() }.filter { it.isNotEmpty() }
        // 角色词是 ScreenFormat 渲染出来的固定词，按它数比重新解析节点树更稳。
        val actions = lines.count { it.contains("按钮") || it.contains("开关") || it.contains("标签") }
        val inputs = lines.count { it.contains("输入框") }
        val lists = lines.count { it.contains("列表") }
        val pkg = packageName

        val labels = lines
        fun hits(words: List<String>): List<String> = words.filter { w -> labels.any { it.contains(w) } }

        val permission = hits(PERMISSION)
        val payment = hits(PAYMENT)
        val login = hits(LOGIN)
        val media = hits(MEDIA)
        val dialogish = hits(DIALOG_HINTS)

        val kind: Kind = when {
            permission.isNotEmpty() -> Kind.permission
            payment.isNotEmpty() -> Kind.payment
            login.size >= 2 -> Kind.login
            // 能点的很少、却有"取消/确定"这类词：典型的对话框，而不是整页。
            dialogish.size >= 2 && actions <= 4 && inputs == 0 -> Kind.dialog
            inputs >= 1 -> Kind.form
            media.isNotEmpty() -> Kind.player
            lists >= 1 && actions >= 3 -> Kind.list
            pkg != null && LAUNCHER_HINTS.any { pkg.contains(it, ignoreCase = true) } -> Kind.home
            else -> Kind.page
        }

        val reasons = when (kind) {
            Kind.permission -> permission
            Kind.payment -> payment
            Kind.login -> login
            Kind.dialog -> dialogish
            Kind.form -> listOf("$inputs 个输入框")
            Kind.player -> media
            Kind.list -> listOf("$lists 个列表、$actions 个可操作")
            Kind.home -> listOfNotNull(pkg)
            Kind.page -> emptyList()
        }

        return Reading(
            kind = kind,
            reasons = reasons.take(4),
            actions = actions,
            inputs = inputs,
            lists = lists,
            texts = lines.size,
            packageName = pkg,
        )
    }
}
