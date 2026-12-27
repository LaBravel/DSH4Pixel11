package io.github.ccch1mneyyy.dsh_app.today

import android.content.Context
import org.json.JSONObject
import java.io.File

/**
 * 行程通知的**本机留存**：把"像行程"的通知原文按行追加到
 * `files/today/travel.jsonl`，给 Dart 侧在采集时取走解析。
 *
 * 为什么不是直接读通知：`NoticeListener` 只在通知**到达那一刻**能拿到正文，
 * 进程被杀就没了；而行程通知往往在订票当天到、出行还有几天。所以必须落盘。
 *
 * 为什么只留行程：通知里混着聊天、验证码、支付。这里**在入口就按关键词筛**，
 * 只有命中"航班/酒店/车次"这类词的通知才会写进文件 —— 落盘的永远只是极少数。
 *
 * 存储上限：只留最近 [maxLines] 行、[maxAgeMs] 以内的；写满时整份重写（文件很小）。
 */
object TravelInbox {

    /** 入口筛选词。宁可宽一点（后面 Dart 侧还有一层解析器把关），也别漏掉行程。 */
    private val gate = listOf(
        "航班", "机票", "登机", "值机", "航站楼", "改签",
        "车次", "高铁", "动车", "火车", "列车",
        "酒店", "入住", "离店", "民宿", "客栈",
    )

    private const val maxLines = 300
    private val maxAgeMs = 120L * 24 * 60 * 60 * 1000

    private val lock = Any()

    private fun file(context: Context): File {
        val dir = File(context.filesDir, "today")
        if (!dir.exists()) dir.mkdirs()
        return File(dir, "travel.jsonl")
    }

    /**
     * 通知到达时调用。关键词不命中就直接返回（绝大多数通知走这条快速失败）。
     *
     * 调用点在 `NoticeListener.read()` 里 —— 那一条是**唯一**允许的越界（见 AGENTS/交接文档）：
     * 为守"禁改清单"而牺牲正确性不值得。
     */
    fun consider(context: Context, pkg: String, title: String?, text: String, postedMs: Long) {
        val haystack = if (title.isNullOrBlank()) text else "$title $text"
        if (gate.none { haystack.contains(it) }) return

        val line = JSONObject()
            .put("pkg", pkg)
            .put("ts", postedMs)
            .put("title", title ?: "")
            .put("text", text)
            .toString()
        synchronized(lock) {
            try {
                val f = file(context)
                f.appendText(line + "\n")
                if (f.length() > 256 * 1024) trim(f)
            } catch (_: Exception) {
                // 写不进去（磁盘满 / 权限）就算了：行程是锦上添花，不能因为它崩监听器。
            }
        }
    }

    /** 最近 [sinceMs] 以来的行程通知，按时间正序（Dart 侧解析后自己再排）。 */
    fun recent(context: Context, sinceMs: Long, limit: Int): List<Map<String, Any?>> {
        val f = file(context)
        if (!f.exists()) return emptyList()
        val out = ArrayList<Map<String, Any?>>()
        synchronized(lock) {
            try {
                f.useLines { lines ->
                    lines.forEach { raw ->
                        if (raw.isBlank()) return@forEach
                        val obj = try { JSONObject(raw) } catch (_: Exception) { return@forEach }
                        val ts = obj.optLong("ts", 0)
                        if (ts < sinceMs) return@forEach
                        out.add(
                            mapOf(
                                "pkg" to obj.optString("pkg"),
                                "title" to obj.optString("title"),
                                "text" to obj.optString("text"),
                                "atMs" to ts,
                            ),
                        )
                    }
                }
            } catch (_: Exception) {
                return emptyList()
            }
        }
        val sorted = out.sortedBy { (it["atMs"] as? Long) ?: 0L }
        return if (sorted.size <= limit) sorted else sorted.takeLast(limit)
    }

    /** 超限就整份重写：只留最近的 [maxLines] 行、[maxAgeMs] 以内的。 */
    private fun trim(f: File) {
        val cutoff = System.currentTimeMillis() - maxAgeMs
        val kept = ArrayList<String>(maxLines)
        f.useLines { lines ->
            lines.forEach { raw ->
                if (raw.isBlank()) return@forEach
                val ts = try { JSONObject(raw).optLong("ts", 0) } catch (_: Exception) { 0 }
                if (ts >= cutoff) kept.add(raw)
            }
        }
        val tail = if (kept.size <= maxLines) kept else kept.subList(kept.size - maxLines, kept.size)
        f.writeText(tail.joinToString("\n", postfix = "\n"))
    }
}
