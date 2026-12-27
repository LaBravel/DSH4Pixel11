package io.github.ccch1mneyyy.dsh_app.companion

import io.github.ccch1mneyyy.dsh_app.phone.SensitiveWords
import java.text.Normalizer

/** Which posted notifications may be kept as today 行程 data, and the safe one-line text to keep. */
internal object NoticeFilter {
    private val blocked = setOf("transport", "call", "missed_call", "alarm", "navigation", "stopwatch", "timer", "progress", "service")
    private val invisible = Regex("[\\p{Cc}\\p{Cf}&&[^\\t\\n\\r]]")
    private val whitespace = Regex("[\\s\\p{Z}]+")
    // l10n:keep external notification content, including traditional Chinese.
    private val secretTerms = listOf("驗證碼", "密碼", "校驗碼", "動態碼", "安全碼", "登入碼", "登录码", "認證碼", "认证码")
    private val separators = Regex("[\\t\\n\\r]+")
    // Split format/control characters must not hide credential labels.
    private val credential = Regex("""(?i)\b(?:security|login|sign[ -]?in|authentication|confirmation)\s+code\b|\bone\s+time\b|\bcode\b.{0,24}\b\d{4,8}\b|\b\d{4,8}\b.{0,24}\b(?:code|verify)\b|\bcode\b.{0,24}\b\d{3}[ -]\d{3}\b|\bcode\b.{0,24}\b(?=[a-z0-9]{4,10}\b)(?=[a-z]*\d)[a-z\d]*[a-z][a-z\d]*\b""")

    fun acceptsCategory(category: String?, ongoing: Boolean, foreground: Boolean) =
        !ongoing && !foreground && category !in blocked

    /** Read the full visible fields for secret markers before choosing a preview or truncating it. */
    fun segment(fields: List<CharSequence>): String? {
        val parts = LinkedHashSet<String>()
        for (field in fields) {
            val plain = Normalizer.normalize(field, Normalizer.Form.NFKC)
            val clean = invisible.replace(plain, "")
            val text = whitespace.replace(clean, " ").trim()
            val compact = separators.replace(clean, "")
            if (SensitiveWords.secretHit(text, compact, null) != null ||
                secretTerms.any { compact.contains(it) } || credential.containsMatchIn(text)) return null
            if (text.isNotEmpty()) parts.add(text)
        }
        val text = parts.joinToString(" · ")
        if (text.isEmpty()) return null
        // A code can be split across fields (title 「你的验证码」, text 「123456」): check them together too.
        val joined = separators.replace(text, "")
        if (SensitiveWords.secretHit(text, joined, null) != null ||
            secretTerms.any { joined.contains(it) } || credential.containsMatchIn(text)) return null
        val length = text.codePointCount(0, text.length).coerceAtMost(500)
        return text.substring(0, text.offsetByCodePoints(0, length))
    }
}
