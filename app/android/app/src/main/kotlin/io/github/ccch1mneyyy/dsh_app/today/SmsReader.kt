package io.github.ccch1mneyyy.dsh_app.today

import android.content.Context
import android.provider.Telephony
import android.Manifest
import android.content.pm.PackageManager

/**
 * 行程短信：机票 / 车票 / 酒店的**确认短信**。
 *
 * 为什么短信比 App 通知更可信：订票成功的确认短信几乎都由航司/12306/酒店直发，
 * 措辞稳定、带航班号或车次、带日期；而 App 通知里混着大量营销。
 *
 * 权限：`READ_SMS`（危险权限）。**本模块不申请、不弹框** —— 只读；
 * 没授权就返回 `null`（= 读不到），由 `perm.open { what: "sms" }` 把用户送到
 * 本应用的权限页自己开。manifest 必须声明，否则那一页里根本没有这一项。
 *
 * 只读「收件箱 + 含行程关键词 + 时间窗内」的短彩信；不做全量导出、不写回、不删除。
 * 短信原文只在本机内存与 `today.sqlite` 里流转（不落 logcat）。
 */
object SmsReader {

    /** 行程关键词（SQL LIKE，中文按字节匹配，够用）。放在这里而不是 Dart：
     *  查询在 ContentProvider 侧过滤，比把几千条短信捞进内存再筛便宜得多。 */
    private val keywords = listOf(
        "航班", "机票", "登机", "值机", "出票", "改签",
        "车次", "高铁", "动车", "火车", "列车", "铁路",
        "酒店", "入住", "离店", "民宿", "客栈",
        "行程", "出差",
    )

    /**
     * 最近 [sinceMs] 以来的行程短信，最多 [limit] 条，按时间倒序。
     *
     * 返回 `null` = 没有 `READ_SMS`（或provider 读不了）；返回空列表 = 有权限但没命中。
     * **两者必须区分**：前者要在早报里写"缺短信权限"，后者是"这段时间没订票"。
     */
    fun recent(context: Context, sinceMs: Long, limit: Int): List<Map<String, Any?>>? {
        if (context.checkSelfPermission(Manifest.permission.READ_SMS) != PackageManager.PERMISSION_GRANTED) {
            return null
        }
        val like = keywords.joinToString(" OR ") { "body LIKE ?" }
        val selection = "($like) AND date >= ?"
        val args = keywords.map { "%$it%" } + sinceMs.toString()

        return try {
            context.contentResolver.query(
                Telephony.Sms.Inbox.CONTENT_URI,
                arrayOf(Telephony.Sms.ADDRESS, Telephony.Sms.BODY, Telephony.Sms.DATE),
                selection,
                args.toTypedArray(),
                "${Telephony.Sms.DATE} DESC",
            )?.use { cursor ->
                val rows = ArrayList<Map<String, Any?>>(minOf(limit, cursor.count))
                while (cursor.moveToNext() && rows.size < limit) {
                    val body = cursor.getString(1) ?: continue
                    if (body.isBlank()) continue
                    rows.add(
                        mapOf(
                            "address" to cursor.getString(0),
                            "text" to body,
                            "atMs" to cursor.getLong(2),
                        ),
                    )
                }
                rows
            } ?: emptyList()
        } catch (_: Exception) {
            // Provider 被禁 / ROM 改坏 / 权限被中途撤销：都按"读不到"处理，不崩。
            emptyList()
        }
    }
}
