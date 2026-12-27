package io.github.ccch1mneyyy.dsh_app.today

import android.content.Context
import android.util.Log
import java.io.File
import java.security.MessageDigest

/**
 * `artifact.html { html, title?, maxWidthDp? }` → `{ id, path, bytes, atMs }` | null
 *
 * 这是**唯一接收任意 HTML 的方法**，所以安全边界全部写死在这里。
 *
 * ── 为什么必须 sanitize（不是"防注入"这种抽象理由）──
 * 这份 HTML 会被 WebView 加载。如果它去请求外部 URL，用户的 IP、Referer、
 * 甚至某些情况下位置/设备指纹就可能随之泄漏出去。所以落盘前：
 *   - 剥脚本与事件属性、剥 iframe/object/embed、只放行 `data:image/…` 图
 *   - 不加载任何外部资源（CSS 的 `url(...)`、`@import` 也剥）
 *
 * ── 用什么 sanitize，为什么 ──
 * 本仓库没有 HTML 解析器依赖（jsoup 不在，也不许加），所以**手写一个最小标签扫描器**，
 * 而不是几条 `Regex.replace`：
 *   - 正则对畸形输入容易漏（`<scr<script>ipt>`、属性里的 `>`、注释里的伪标签）
 *   - 扫描器能正确跳过注释/DOCTYPE、按标签名精确比较、在引号内找 `>`、并对
 *     `script`/`style` 这类 rawtext 元素单独处理内容
 *   - 最后还有一道 [assertClean] 兜底：sanitize 后的 HTML 再扫一遍禁用模式，
 *     命中就拒绝落盘 —— **不完全信任自己的剥离逻辑**
 *
 * ── 落盘与配额 ──
 *   - 目录 `filesDir/artifacts/<id>.html`（**不是 cacheDir**：缓存会被系统清掉，
 *     早报卡片不该突然消失）
 *   - 单文件 ≤ [MAX_BYTES]（512 KB）；**超了返回 null，不截断**（截断的 HTML 更危险）
 *   - 目录内最多 [MAX_FILES]（50）个，超出按 `lastModified` 删最旧的
 *   - `id` = `sha256(sanitized)[:16]`：同内容重复调用返回同一个 id、不重复落盘（幂等）
 *
 * 权限：**零新增**。`filesDir` 是本应用自己的目录，不需要任何存储权限。
 *
 * 线程：哈希 + 写文件，必须放在工作线程（TodayPlugin 的 io 执行器）。
 */
internal object ArtifactWriter {

    private const val TAG = "DshTodayArtifact"

    /** 512 KB。 */
    const val MAX_BYTES = 512 * 1024

    /** 目录内最多保留多少个 artifact。 */
    const val MAX_FILES = 50

    private const val MAX_TITLE_CHARS = 120
    private const val DIR_NAME = "artifacts"

    /**
     * 落盘。`html` 为空 / 超限 / sanitize 后仍不合格 / 写失败 → `null`（调用方记 degraded）。
     */
    fun save(
        context: Context,
        html: String?,
        title: String?,
        maxWidthDp: Int?,
    ): Map<String, Any?>? {
        val source = html?.takeIf { it.isNotBlank() } ?: return null

        val sanitized = try {
            sanitize(source)
        } catch (e: Throwable) {
            Log.w(TAG, "sanitize failed: " + e.javaClass.simpleName)
            return null
        }
        if (!assertClean(sanitized)) return null

        val finalHtml = decorate(sanitized, title, maxWidthDp)
        val bytes = finalHtml.toByteArray(Charsets.UTF_8)
        if (bytes.size > MAX_BYTES) {
            Log.w(TAG, "artifact too large: ${bytes.size} bytes")
            return null
        }

        return try {
            val dir = File(context.filesDir, DIR_NAME)
            if (!dir.exists() && !dir.mkdirs()) return null
            val id = sha256Hex(bytes).take(16)
            val file = File(dir, "$id.html")
            if (!file.exists()) {
                prune(dir)
                file.writeBytes(bytes)
            }
            linkedMapOf<String, Any?>(
                "id" to id,
                "path" to file.absolutePath,
                "bytes" to file.length().toInt(),
                "atMs" to file.lastModified(),
            )
        } catch (e: Throwable) {
            Log.w(TAG, "artifact write failed: " + e.javaClass.simpleName)
            null
        }
    }

    // ── sanitize ────────────────────────────────────────────────────────────

    /** 允许保留的标签（早报排版够用即可；白名单是有意的小）。 */
    private val ALLOWED_TAGS = setOf(
        "html", "head", "body", "title", "meta", "style",
        "div", "span", "p", "br", "hr", "section", "header", "footer", "article", "main",
        "h1", "h2", "h3", "h4", "h5", "h6",
        "ul", "ol", "li", "table", "thead", "tbody", "tr", "th", "td",
        "strong", "em", "b", "i", "u", "small", "code", "pre", "blockquote",
        "figure", "figcaption", "img", "a",
    )

    /** 这些标签连同其**内容**一起丢弃（内容是代码/外部文档，剥标签留下内容是错的）。 */
    private val DROP_WITH_CONTENT = setOf(
        "script", "iframe", "object", "embed", "noscript", "template", "svg", "math", "frameset",
    )

    /** 每个标签额外允许的属性（class/style/id 是全局的）。 */
    private val TAG_ATTRS: Map<String, Set<String>> = mapOf(
        "img" to setOf("src", "alt", "width", "height"),
        "a" to setOf("href"),
        "meta" to setOf("name", "content", "charset"),
        "td" to setOf("colspan", "rowspan"),
        "th" to setOf("colspan", "rowspan"),
    )

    private val GLOBAL_ATTRS = setOf("class", "style", "id")

    /** `data:image/png;base64,` 这类内联图放行；其它 `data:` 一律不留。 */
    private val DATA_IMAGE = Regex(
        "^data:image/(png|jpeg|jpg|webp|gif);base64,[A-Za-z0-9+/=\\s]+$",
        RegexOption.IGNORE_CASE,
    )

    private fun sanitize(input: String): String {
        val out = StringBuilder(input.length)
        var i = 0
        while (i < input.length) {
            val c = input[i]
            if (c != '<') {
                out.append(c)
                i++
                continue
            }
            // 注释：整段丢弃
            if (input.startsWith("<!--", i)) {
                val end = input.indexOf("-->", i + 4)
                i = if (end < 0) input.length else end + 3
                continue
            }
            // <!DOCTYPE ...> / <![CDATA[ ... ]]> / <?xml ... ?>
            if (input.startsWith("<!", i) || input.startsWith("<?", i)) {
                val end = input.indexOf('>', i)
                i = if (end < 0) input.length else end + 1
                continue
            }
            val tagEnd = findTagEnd(input, i)
            if (tagEnd < 0) {
                // 没有闭合的 `<`：当文本处理
                out.append(c)
                i++
                continue
            }
            val raw = input.substring(i, tagEnd + 1)
            val closing = raw.length > 2 && raw[1] == '/'
            val name = tagName(raw) ?: run {
                i = tagEnd + 1
                continue
            }

            if (name in DROP_WITH_CONTENT) {
                i = skipElement(input, tagEnd + 1, name)
                continue
            }
            if (name == "style") {
                val close = indexOfClosing(input, tagEnd + 1, "style")
                val css = if (close < 0) input.substring(tagEnd + 1) else input.substring(tagEnd + 1, close)
                out.append("<style>").append(stripCss(css)).append("</style>")
                i = if (close < 0) input.length else indexOfTagEnd(input, close)
                continue
            }
            if (name !in ALLOWED_TAGS) {
                // 不认识的标签：只丢标签，保留里面的文字（文字由浏览器当纯文本处理）。
                i = tagEnd + 1
                continue
            }
            out.append(rebuildTag(raw, name, closing))
            i = tagEnd + 1
        }
        return out.toString()
    }

    /** 找标签结束的 `>`，跳过引号内的内容。 */
    private fun findTagEnd(input: String, start: Int): Int {
        var quote: Char? = null
        var i = start + 1
        while (i < input.length) {
            val c = input[i]
            when {
                quote != null -> if (c == quote) quote = null
                c == '"' || c == '\'' -> quote = c
                c == '>' -> return i
            }
            i++
        }
        return -1
    }

    private fun tagName(raw: String): String? {
        var i = 1
        if (i < raw.length && raw[i] == '/') i++
        val start = i
        while (i < raw.length && (raw[i].isLetterOrDigit())) i++
        if (i == start) return null
        return raw.substring(start, i).lowercase()
    }

    /** 跳过 `<name ...>` 之后的所有内容，直到对应的 `</name>`（含）。 */
    private fun skipElement(input: String, from: Int, name: String): Int {
        val close = indexOfClosing(input, from, name)
        if (close < 0) return input.length
        return indexOfTagEnd(input, close)
    }

    /** 返回 `</name` 的起始下标（找不到 -1）。 */
    private fun indexOfClosing(input: String, from: Int, name: String): Int {
        val needle = "</$name"
        var i = from
        while (true) {
            val found = input.indexOf(needle, i, ignoreCase = true)
            if (found < 0) return -1
            // 确保后面是 '>' 或空白（避免 </scriptx>）
            val after = found + needle.length
            if (after >= input.length) return found
            val c = input[after]
            if (c == '>' || c.isWhitespace()) return found
            i = after
        }
    }

    private fun indexOfTagEnd(input: String, from: Int): Int {
        val end = input.indexOf('>', from)
        return if (end < 0) input.length else end + 1
    }

    /**
     * 重建一个允许的标签：只留白名单属性，值重新转义并加双引号。
     * `img.src` 只放行 `data:image/…`；`a.href` 放行 http/https（点击才跳转，不加载资源）。
     */
    private fun rebuildTag(raw: String, name: String, closing: Boolean): String {
        if (closing) return "</$name>"
        val allowed = GLOBAL_ATTRS + TAG_ATTRS.getOrDefault(name, emptySet())
        val attrs = parseAttributes(raw)
        val kept = StringBuilder()
        for ((key, value) in attrs) {
            val lower = key.lowercase()
            if (lower !in allowed) continue
            val cleaned = when (lower) {
                "src" -> if (name == "img") safeImageSrc(value) else null
                "href" -> if (name == "a") safeHref(value) else null
                "style" -> safeStyle(value)
                else -> value.take(MAX_ATTR_CHARS)
            } ?: continue
            kept.append(' ').append(lower).append("=\"").append(escapeAttr(cleaned)).append('"')
        }
        return "<$name$kept>"
    }

    private fun parseAttributes(raw: String): List<Pair<String, String>> {
        val attrs = ArrayList<Pair<String, String>>()
        var i = 1
        // 跳过标签名
        while (i < raw.length && (raw[i].isLetterOrDigit())) i++
        while (i < raw.length) {
            while (i < raw.length && raw[i].isWhitespace()) i++
            if (i >= raw.length) break
            if (raw[i] == '/' || raw[i] == '>') break
            val nameStart = i
            while (i < raw.length && !raw[i].isWhitespace() && raw[i] != '=' && raw[i] != '>' && raw[i] != '/') i++
            val name = raw.substring(nameStart, i)
            while (i < raw.length && raw[i].isWhitespace()) i++
            var value = ""
            if (i < raw.length && raw[i] == '=') {
                i++
                while (i < raw.length && raw[i].isWhitespace()) i++
                if (i < raw.length && (raw[i] == '"' || raw[i] == '\'')) {
                    val quote = raw[i]
                    i++
                    val valueStart = i
                    while (i < raw.length && raw[i] != quote) i++
                    value = raw.substring(valueStart, i)
                    if (i < raw.length) i++
                } else {
                    val valueStart = i
                    while (i < raw.length && !raw[i].isWhitespace() && raw[i] != '>') i++
                    value = raw.substring(valueStart, i)
                }
            }
            if (name.isNotEmpty()) attrs.add(name to value)
        }
        return attrs
    }

    /** 只放行内联图。外部 URL 一律剥 —— 加载它会泄漏 referrer/IP。 */
    private fun safeImageSrc(value: String): String? {
        val v = value.trim()
        return if (DATA_IMAGE.matches(v)) v else null
    }

    /** 链接点击才跳转，允许 http/https；`javascript:`/`data:` 一律剥。 */
    private fun safeHref(value: String): String? {
        val v = value.trim()
        if (v.isEmpty()) return null
        val lower = v.lowercase()
        return when {
            lower.startsWith("http://") || lower.startsWith("https://") -> v
            lower.startsWith("#") -> v
            else -> null
        }
    }

    /** 内联 style 保留（早报要用），但剥 `expression()` 与外部 `url()`。 */
    private fun safeStyle(value: String): String? {
        var v = value.trim().take(MAX_STYLE_CHARS)
        if (v.contains("expression", ignoreCase = true)) return null
        v = URL_IN_CSS.replace(v) { match ->
            val url = match.groupValues[1].trim()
            if (url.lowercase().startsWith("data:image/")) match.value else """url("")"""
        }
        return v
    }

    /** `<style>` 内容：剥 `@import`，剥非 data:image 的 `url()`。 */
    private fun stripCss(css: String): String {
        var out = CSS_IMPORT.replace(css, "")
        out = URL_IN_CSS.replace(out) { match ->
            val url = match.groupValues[1].trim()
            if (url.lowercase().startsWith("data:image/")) match.value else """url("")"""
        }
        return out
    }

    // ── 落盘前兜底 ──────────────────────────────────────────────────────────

    /**
     * sanitize 之后的**独立复检**：不完全信任剥离逻辑，命中任一条就拒绝落盘。
     * 大小写不敏感：`<SCRIPT`、`JaVaScRiPt:`、` onClick =` 都算。
     *
     * 覆盖面（知道缺口很重要）：
     *   - 标签与协议类：script / iframe / object / embed / javascript: / vbscript: / on*
     *   - 图片：`<img src>` 只要不是 `data:image/…` 就命中（我们生成的 img 不会这样）
     *   - **不覆盖** CSS 里的外部 `url(...)`：那条由 [stripCss]/[safeStyle] 剥离，
     *     而它们的替代产物本身就是 `url("")`，加进复检会自伤。
     *     **这条缺口由 CSP 兜住**（`default-src 'none'` 让外部请求在浏览器层直接失败），
     *     复检只是第二道。
     */
    private fun assertClean(html: String): Boolean {
        val hits = BANNED_IN_OUTPUT.filter { it.containsMatchIn(html) }
        if (hits.isNotEmpty()) {
            Log.w(TAG, "artifact rejected by post-check: " + hits.map { it.pattern })
            return false
        }
        if (!imageSourcesClean(html)) {
            Log.w(TAG, "artifact rejected by post-check: non-inline image src")
            return false
        }
        return true
    }

    /**
     * 逐条检查 `<img>` 的 `src` 是否都是内联图。
     *
     * 为什么不用一条负向 lookahead 正则：`<img[^>]*\ssrc\s*=\s*["']?(?!data:image/)`
     * 会因为引号是可选的而失效 —— 正则回溯到"不吃引号"的分支，剩余内容以 `"` 开头，
     * `(?!data:image/)` 就成立了，于是 `<img src="data:image/…">` 也会被误判。
     * 逐标签取值再比较是这里唯一可靠的写法。
     */
    private fun imageSourcesClean(html: String): Boolean {
        for (tag in IMG_TAG.findAll(html)) {
            val src = SRC_ATTR.find(tag.value)?.groupValues?.getOrNull(1) ?: continue
            if (!src.startsWith("data:image/", ignoreCase = true)) return false
        }
        return true
    }

    private val IMG_TAG = Regex("<img\\b[^>]*>", RegexOption.IGNORE_CASE)
    private val SRC_ATTR = Regex("\\bsrc\\s*=\\s*[\"']?([^\"'\\s>]+)", RegexOption.IGNORE_CASE)

    private val BANNED_IN_OUTPUT = listOf(
        Regex("<\\s*script", RegexOption.IGNORE_CASE),
        Regex("javascript\\s*:", RegexOption.IGNORE_CASE),
        Regex("vbscript\\s*:", RegexOption.IGNORE_CASE),
        Regex("\\son[a-z]{3,}\\s*=", RegexOption.IGNORE_CASE),
        Regex("<\\s*(iframe|object|embed|frame|frameset)", RegexOption.IGNORE_CASE),
    )

    // ── 装饰与工具 ──────────────────────────────────────────────────────────

    /**
     * 注入 charset + **CSP** + 可选 title / 宽度。
     *
     * CSP 是这份文件真正的安全边界：
     * ```
     * default-src 'none'; img-src data:; style-src 'unsafe-inline'
     * ```
     * 3 行盖掉**全部**外部资源路径 —— 包括扫描器管不了的 CSS `url()` / `@import` / `image-set()`。
     * 黑名单式字符串清洗有固有上限（永远会漏下一个语法），CSP 由**浏览器强制**执行，
     * 所以扫描器在这里降级为"纵深防御"，而不是唯一防线。
     *
     * 注入位置：`<head>` 之后立刻插（meta CSP 只对其后的内容生效，必须早）。
     * 顺带把 `<meta charset="utf-8">` 放在 CSP 前面 —— 规范要求 charset 出现在前 1024 字节内。
     */
    private fun decorate(html: String, title: String?, maxWidthDp: Int?): String {
        val extras = StringBuilder(CSP_HEAD)
        val cleanTitle = title?.trim()?.take(MAX_TITLE_CHARS)
        if (!cleanTitle.isNullOrEmpty()) {
            extras.append("<title>").append(escapeAttr(cleanTitle)).append("</title>")
        }
        if (maxWidthDp != null && maxWidthDp > 0) {
            extras.append("<style>body{max-width:").append(maxWidthDp).append("px;margin:0 auto;}</style>")
        }
        val headIndex = html.indexOf("<head", ignoreCase = true)
        if (headIndex < 0) {
            // 没有 head（片段）：拼在最前。meta CSP 在最前面仍然对其后全部内容生效。
            return extras.toString() + html
        }
        val headClose = html.indexOf('>', headIndex)
        if (headClose < 0) return extras.toString() + html
        return html.substring(0, headClose + 1) + extras + html.substring(headClose + 1)
    }

    private fun prune(dir: File) {
        val files = dir.listFiles { f -> f.isFile && f.name.endsWith(".html") } ?: return
        if (files.size < MAX_FILES) return
        // 写完后最多 MAX_FILES 个 → 先删掉 (size - MAX_FILES + 1) 个最旧的。
        files.sortedBy { it.lastModified() }
            .take(files.size - MAX_FILES + 1)
            .forEach { stale -> if (stale.delete()) Log.i(TAG, "pruned ${stale.name}") }
    }

    private fun sha256Hex(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        val builder = StringBuilder(digest.size * 2)
        for (byte in digest) {
            val value = byte.toInt() and 0xff
            builder.append(HEX[value ushr 4]).append(HEX[value and 0x0f])
        }
        return builder.toString()
    }

    /**
     * 落在每个 artifact 最前面的两个 meta：charset 在前（规范要求），CSP 紧随。
     * `default-src 'none'` 表示**任何**未列出的资源类型都禁止；`img-src data:` 只放行内联图；
     * `style-src 'unsafe-inline'` 放行早报需要的内联样式与 `<style>`。
     */
    private const val CSP_HEAD =
        "<meta charset=\"utf-8\">" +
            "<meta http-equiv=\"Content-Security-Policy\" " +
            "content=\"default-src 'none'; img-src data:; style-src 'unsafe-inline'\">"

    private const val HEX = "0123456789abcdef"
    private const val MAX_ATTR_CHARS = 2000
    private const val MAX_STYLE_CHARS = 4000

    private fun escapeAttr(value: String): String = value
        .replace("&", "&amp;")
        .replace("\"", "&quot;")
        .replace("<", "&lt;")
        .replace(">", "&gt;")

    private val URL_IN_CSS = Regex("""url\(\s*['"]?([^)'"]*)['"]?\s*\)""", RegexOption.IGNORE_CASE)
    private val CSS_IMPORT = Regex("""@import[^;]*;""", RegexOption.IGNORE_CASE)
}
