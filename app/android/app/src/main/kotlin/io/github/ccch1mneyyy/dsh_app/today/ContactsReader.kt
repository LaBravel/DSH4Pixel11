package io.github.ccch1mneyyy.dsh_app.today

import android.content.ContentProviderOperation
import android.content.Context
import android.content.pm.PackageManager
import android.provider.ContactsContract
import android.provider.ContactsContract.CommonDataKinds.Email
import android.provider.ContactsContract.CommonDataKinds.Phone
import android.provider.ContactsContract.CommonDataKinds.StructuredName
import android.provider.ContactsContract.Data
import android.provider.ContactsContract.RawContacts
import android.util.Log

/**
 * `contacts.list` / `get` / `search` / `create` / `update`。
 *
 * ```json
 * contacts.list   { "limit": 20, "offset": 0 } → [{ id, name, phones: [], emails: [] }]
 * contacts.get    { "id": "42" }               → { id, name, phones: [], emails: [] } | null
 * contacts.search { "query": "李", "limit": 20 } → [{ id, name, phones: [], emails: [] }]
 * contacts.create { "name": "李雷", "phones": ["138..."], "emails": [] } → { id, created: true }
 * contacts.update { "id": "42", "name": "李雷", "phones": ["138..."] }  → { updated: true }
 * ```
 *
 * 权限（manifest 已声明，**本文件绝不申请**）：
 *   - `android.permission.READ_CONTACTS`  —— list / get / search
 *   - `android.permission.WRITE_CONTACTS` —— create / update
 * 无权限 → **返回 null**（不是空列表、不是空对象），不抛、不弹。
 *
 * ── 只读必要字段（写死在投影里）──
 * 只读 `_ID` / `DISPLAY_NAME_PRIMARY` / `Phone.NUMBER` / `Email.ADDRESS`。
 * **不读**：`note`（备注里常有密码、门禁码、地址）、结构化地址、生日、单位/职位、
 * IM 账号、头像（`PHOTO_URI`）、昵称、关系、网站、事件。
 * 理由：这些字段的"最小可用性"为零 —— 摘要与搜索只需要"怎么称呼、怎么联系"。
 * 备注尤其危险：它是用户随手记的私密内容，不是联系人元数据。
 *
 * ── 不落盘 ──
 * 本文件只在内存里返回 Map/List。**没有任何** 写 SQLite / 写文件 / 缓存的代码路径；
 * 落库是 Dart 侧 `SignalStore` 的事，且 contacts 信号按 arch 的敏感级规则不进长期存储。
 *
 * 线程：查询是 IPC，可能几十毫秒，只能在工作线程调用（TodayPlugin 的 io 执行器）。
 */
internal object ContactsReader {

    private const val TAG = "DshTodayContacts"

    /** 一次最多吐多少条：MethodChannel 有大小限制，联系人动辄几百条。 */
    const val DEFAULT_LIMIT = 20
    const val MAX_LIMIT = 200

    /** list/search 每条最多带几个号码 / 邮箱（get 不限；见 [decorate] 的理由）。 */
    private const val MAX_PHONES = 3
    private const val MAX_EMAILS = 2

    private val CONTACT_PROJECTION = arrayOf(
        ContactsContract.Contacts._ID,
        ContactsContract.Contacts.DISPLAY_NAME_PRIMARY,
    )

    // ── 读 ──────────────────────────────────────────────────────────────────

    /** 分页列出。无读权限 → null。 */
    fun list(context: Context, limit: Int, offset: Int): List<Map<String, Any?>>? {
        if (!canRead(context)) return null
        val size = clampLimit(limit)
        val start = offset.coerceAtLeast(0)
        return try {
            val cursor = context.contentResolver.query(
                ContactsContract.Contacts.CONTENT_URI,
                CONTACT_PROJECTION,
                null,
                null,
                // 稳定排序：只按 DISPLAY_NAME 排会让同名联系人顺序抖动，加上 _ID 决胜。
                "${ContactsContract.Contacts.DISPLAY_NAME_PRIMARY} ASC, ${ContactsContract.Contacts._ID} ASC",
            ) ?: return null
            val rows = ArrayList<MutableMap<String, Any?>>(size)
            cursor.use {
                var index = 0
                while (it.moveToNext() && rows.size < size) {
                    if (index++ < start) continue
                    rows.add(rowOf(it))
                }
            }
            decorate(context, rows, full = false)
            // try 块的值必须是 rows：decorate 返回 Unit，漏掉这行整个函数会返回 Unit。
            rows
        } catch (e: SecurityException) {
            // 权限在两次判定之间被收回。
            null
        } catch (e: Exception) {
            Log.w(TAG, "contacts.list failed: " + e.javaClass.simpleName)
            null
        }
    }

    /**
     * 按 id 取一条。返回 null 的两种情况：**无读权限** 或 **这个 id 不存在**
     * （联系人被删了 / id 过期）。调用方要区分就先看 `perm.status.contacts`。
     */
    fun get(context: Context, id: String?): Map<String, Any?>? {
        if (!canRead(context)) return null
        val contactId = id?.toLongOrNull() ?: return null
        return try {
            val cursor = context.contentResolver.query(
                ContactsContract.Contacts.CONTENT_URI,
                CONTACT_PROJECTION,
                "${ContactsContract.Contacts._ID}=?",
                arrayOf(contactId.toString()),
                null,
            ) ?: return null
            val row = cursor.use { if (it.moveToFirst()) rowOf(it) else null } ?: return null
            decorate(context, listOf(row), full = true)
            row
        } catch (e: SecurityException) {
            null
        } catch (e: Exception) {
            Log.w(TAG, "contacts.get failed: " + e.javaClass.simpleName)
            null
        }
    }

    /**
     * 按名字搜索。**空 query 直接返回 null**（= badArgument 语义）：那等于无条件列出全部联系人，
     * 少了一层意图审查。
     *
     * 用 `CONTENT_FILTER_URI`：系统级索引，快且不需要全表读。
     * **限制：它只匹配名字，不匹配号码**（按号码搜要走 `Phone.CONTENT_FILTER_URI`，
     * 是另一条路径 —— 本方法不做，README 里写明了）。
     */
    fun search(context: Context, query: String?, limit: Int): List<Map<String, Any?>>? {
        if (!canRead(context)) return null
        val text = query?.trim().orEmpty()
        if (text.isEmpty()) return null
        val size = clampLimit(limit)
        return try {
            val uri = ContactsContract.Contacts.CONTENT_FILTER_URI.buildUpon()
                .appendPath(text)
                .build()
            val cursor = context.contentResolver.query(
                uri,
                CONTACT_PROJECTION,
                null,
                null,
                null,
            ) ?: return null
            val rows = ArrayList<MutableMap<String, Any?>>(size)
            cursor.use {
                while (it.moveToNext() && rows.size < size) rows.add(rowOf(it))
            }
            decorate(context, rows, full = false)
            // try 块的值必须是 rows：decorate 返回 Unit，漏掉这行整个函数会返回 Unit。
            rows
        } catch (e: SecurityException) {
            null
        } catch (e: Exception) {
            Log.w(TAG, "contacts.search failed: " + e.javaClass.simpleName)
            null
        }
    }

    // ── 写 ──────────────────────────────────────────────────────────────────

    /**
     * 新建。`name` 为空 → `{id:null, created:false}`。
     * 无写权限 → null。
     */
    fun create(
        context: Context,
        name: String?,
        phones: List<String>,
        emails: List<String>,
    ): Map<String, Any?>? {
        if (!canWrite(context)) return null
        val displayName = name?.trim().orEmpty()
        if (displayName.isEmpty()) return linkedMapOf("id" to null, "created" to false)
        return try {
            val ops = ArrayList<ContentProviderOperation>()
            val rawIndex = ops.size
            ops.add(
                ContentProviderOperation.newInsert(RawContacts.CONTENT_URI)
                    .withValue(RawContacts.ACCOUNT_TYPE, null)
                    .withValue(RawContacts.ACCOUNT_NAME, null)
                    .build(),
            )
            ops.add(
                ContentProviderOperation.newInsert(Data.CONTENT_URI)
                    .withValueBackReference(Data.RAW_CONTACT_ID, rawIndex)
                    .withValue(Data.MIMETYPE, StructuredName.CONTENT_ITEM_TYPE)
                    .withValue(StructuredName.DISPLAY_NAME, displayName)
                    .build(),
            )
            appendPhones(ops, rawIndex, phones)
            appendEmails(ops, rawIndex, emails)
            val results = context.contentResolver.applyBatch(ContactsContract.AUTHORITY, ops)
            val rawId = results.firstOrNull()?.uri?.lastPathSegment
            linkedMapOf("id" to contactIdOfRaw(context, rawId), "created" to (rawId != null))
        } catch (e: SecurityException) {
            null
        } catch (e: Exception) {
            // 最常见的失败：个别 ROM 的通讯录 provider 拒绝"无账户"的 RawContact
            // （我们刻意不写 com.google 之类的具体账户 —— 那会把联系人塞进别人的账户里）。
            // 这是 ROM 限制，不是我们能绕的：让用户在系统通讯录里先手动建一个本地联系人，
            // 那会帮他建出可用的本地账户。
            Log.w(TAG, "contacts.create failed: " + e.javaClass.simpleName)
            linkedMapOf<String, Any?>(
                "id" to null,
                "created" to false,
                "reason" to "account_required",
            )
        }
    }

    /**
     * 更新。`id` 找不到 → `{updated:false}`（**不创建新的** —— 那会把用户的"改一条"变成"多一条"）。
     *
     * 语义：`name` / `phones` / `emails` 传 `null` = 不动；传数组 = **整体替换**
     * （phones/emails 会先删掉该联系人的同类行再插入）。这个"替换"语义写进 README ——
     * 整体替换会丢标签与类型（手机/家庭/工作），要保留得等将来有带标签的输入形状。
     */
    fun update(
        context: Context,
        id: String?,
        name: String?,
        phones: List<String>?,
        emails: List<String>?,
    ): Map<String, Any?>? {
        if (!canWrite(context)) return null
        val contactId = id?.toLongOrNull() ?: return linkedMapOf("updated" to false)
        if (name == null && phones == null && emails == null) {
            return linkedMapOf("updated" to false)
        }
        if (name != null && name.isBlank()) return linkedMapOf("updated" to false)
        val rawId = rawContactIdOf(context, contactId) ?: return linkedMapOf("updated" to false)
        return try {
            val ops = ArrayList<ContentProviderOperation>()
            if (name != null) {
                val existing = structuredNameRowId(context, rawId)
                if (existing != null) {
                    ops.add(
                        ContentProviderOperation.newUpdate(Data.CONTENT_URI)
                            .withSelection("${Data._ID}=?", arrayOf(existing))
                            .withValue(StructuredName.DISPLAY_NAME, name.trim())
                            .build(),
                    )
                } else {
                    ops.add(
                        ContentProviderOperation.newInsert(Data.CONTENT_URI)
                            .withValue(Data.RAW_CONTACT_ID, rawId)
                            .withValue(Data.MIMETYPE, StructuredName.CONTENT_ITEM_TYPE)
                            .withValue(StructuredName.DISPLAY_NAME, name.trim())
                            .build(),
                    )
                }
            }
            if (phones != null) {
                ops.add(
                    ContentProviderOperation.newDelete(Data.CONTENT_URI)
                        .withSelection(
                            "${Data.RAW_CONTACT_ID}=? AND ${Data.MIMETYPE}=?",
                            arrayOf(rawId.toString(), Phone.CONTENT_ITEM_TYPE),
                        )
                        .build(),
                )
                appendPhones(ops, -1, phones, rawId)
            }
            if (emails != null) {
                ops.add(
                    ContentProviderOperation.newDelete(Data.CONTENT_URI)
                        .withSelection(
                            "${Data.RAW_CONTACT_ID}=? AND ${Data.MIMETYPE}=?",
                            arrayOf(rawId.toString(), Email.CONTENT_ITEM_TYPE),
                        )
                        .build(),
                )
                appendEmails(ops, -1, emails, rawId)
            }
            context.contentResolver.applyBatch(ContactsContract.AUTHORITY, ops)
            linkedMapOf("updated" to true)
        } catch (e: SecurityException) {
            null
        } catch (e: Exception) {
            Log.w(TAG, "contacts.update failed: " + e.javaClass.simpleName)
            linkedMapOf("updated" to false)
        }
    }

    // ── 权限 ────────────────────────────────────────────────────────────────

    fun canRead(context: Context): Boolean = try {
        context.checkSelfPermission(android.Manifest.permission.READ_CONTACTS) ==
            PackageManager.PERMISSION_GRANTED
    } catch (_: Exception) {
        false
    }

    fun canWrite(context: Context): Boolean = try {
        context.checkSelfPermission(android.Manifest.permission.WRITE_CONTACTS) ==
            PackageManager.PERMISSION_GRANTED
    } catch (_: Exception) {
        false
    }

    // ── 内部 ────────────────────────────────────────────────────────────────

    private fun clampLimit(limit: Int): Int =
        if (limit <= 0) DEFAULT_LIMIT else limit.coerceAtMost(MAX_LIMIT)

    private fun rowOf(cursor: android.database.Cursor): MutableMap<String, Any?> = linkedMapOf(
        "id" to cursor.getString(0),
        "name" to cursor.getString(1),
        "phones" to mutableListOf<String>(),
        "emails" to mutableListOf<String>(),
    )

    /**
     * 给一批联系人补 phones/emails —— **一次查询取全部**，不是每条一个查询
     * （20 条 × 2 次 IPC 会明显卡）。
     *
     * [full] = false（list / search）：phones 只留前 [MAX_PHONES] 条、emails 前 [MAX_EMAILS] 条。
     * [full] = true（get）：全量 —— 用户点进详情就是想看全部。
     *
     * **截断而不是按 `IS_PRIMARY` 过滤**：国产 ROM 上 `is_primary` 经常不可信（全 0 或多条为 1），
     * 按它过滤会**漏掉用户真正在用的号**。"少给几条"用户看到的是"这人还有别的号"，
     * "给错"则是把主号藏了 —— 少给比给错好。
     *
     * 排序用 `is_super_primary DESC, last_time_used DESC`：取不到这两列时退回 provider 顺序，
     * 不会因此变空。
     */
    private fun decorate(context: Context, rows: List<MutableMap<String, Any?>>, full: Boolean) {
        if (rows.isEmpty()) return
        val ids = rows.mapNotNull { it["id"] as? String }
        if (ids.isEmpty()) return
        val placeholders = ids.joinToString(",") { "?" }
        val args = ids.toTypedArray()

        val phones = phonesOf(context, placeholders, args, full)
        val emails = emailsOf(context, placeholders, args, full)

        for (row in rows) {
            val id = row["id"] as? String ?: continue
            row["phones"] = phones[id] ?: mutableListOf<String>()
            row["emails"] = emails[id] ?: mutableListOf<String>()
        }
    }

    /** 一条候选号码：用来排序，不返回给上层。 */
    private class PhoneHit(val number: String, val superPrimary: Int, val lastUsed: Long)

    private fun phonesOf(
        context: Context,
        placeholders: String,
        args: Array<String>,
        full: Boolean,
    ): Map<String, List<String>> {
        val buckets = HashMap<String, MutableList<PhoneHit>>()
        // 先试带排序列的投影；个别 ROM 没有这两列，退回只取号码。
        val withOrder = arrayOf(Phone.CONTACT_ID, Phone.NUMBER, "is_super_primary", "last_time_used")
        val plain = arrayOf(Phone.CONTACT_ID, Phone.NUMBER)
        for (projection in listOf(withOrder, plain)) {
            try {
                val cursor = context.contentResolver.query(
                    Phone.CONTENT_URI,
                    projection,
                    "${Phone.CONTACT_ID} IN ($placeholders)",
                    args,
                    null,
                ) ?: continue
                cursor.use {
                    val hasOrder = projection.size > 2
                    while (it.moveToNext()) {
                        val id = it.getString(0) ?: continue
                        val number = it.getString(1)?.trim().orEmpty()
                        if (number.isEmpty()) continue
                        val hit = if (hasOrder) {
                            PhoneHit(
                                number,
                                superPrimary = if (it.isNull(2)) 0 else it.getInt(2),
                                lastUsed = if (it.isNull(3)) 0L else it.getLong(3),
                            )
                        } else {
                            PhoneHit(number, 0, 0L)
                        }
                        buckets.getOrPut(id) { mutableListOf() }.add(hit)
                    }
                }
                break // 拿到就不必再试退回投影
            } catch (e: Exception) {
                Log.w(TAG, "phones lookup failed (projection=${projection.size}): " + e.javaClass.simpleName)
            }
        }
        return buckets.mapValues { (_, hits) ->
            val sorted = hits.sortedWith(
                compareByDescending<PhoneHit> { it.superPrimary }.thenByDescending { it.lastUsed },
            )
            (if (full) sorted else sorted.take(MAX_PHONES)).map { it.number }
        }
    }

    private fun emailsOf(
        context: Context,
        placeholders: String,
        args: Array<String>,
        full: Boolean,
    ): Map<String, List<String>> {
        val buckets = HashMap<String, MutableList<String>>()
        try {
            context.contentResolver.query(
                Email.CONTENT_URI,
                arrayOf(Email.CONTACT_ID, Email.ADDRESS),
                "${Email.CONTACT_ID} IN ($placeholders)",
                args,
                null,
            )?.use { cursor ->
                while (cursor.moveToNext()) {
                    val id = cursor.getString(0) ?: continue
                    val address = cursor.getString(1)?.trim().orEmpty()
                    if (address.isNotEmpty()) buckets.getOrPut(id) { mutableListOf() }.add(address)
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "emails lookup failed: " + e.javaClass.simpleName)
        }
        return buckets.mapValues { (_, list) -> if (full) list else list.take(MAX_EMAILS) }
    }

    /** rawIndex >= 0 时用 back reference（新建），否则直接用已有 rawId（更新）。 */
    private fun appendPhones(
        ops: MutableList<ContentProviderOperation>,
        rawIndex: Int,
        numbers: List<String>,
        rawId: Long? = null,
    ) {
        for (number in numbers.map { it.trim() }.filter { it.isNotEmpty() }) {
            val op = ContentProviderOperation.newInsert(Data.CONTENT_URI)
            if (rawIndex >= 0) {
                op.withValueBackReference(Data.RAW_CONTACT_ID, rawIndex)
            } else {
                op.withValue(Data.RAW_CONTACT_ID, rawId)
            }
            ops.add(
                op.withValue(Data.MIMETYPE, Phone.CONTENT_ITEM_TYPE)
                    .withValue(Phone.NUMBER, number)
                    .withValue(Phone.TYPE, Phone.TYPE_MOBILE)
                    .build(),
            )
        }
    }

    private fun appendEmails(
        ops: MutableList<ContentProviderOperation>,
        rawIndex: Int,
        addresses: List<String>,
        rawId: Long? = null,
    ) {
        for (address in addresses.map { it.trim() }.filter { it.isNotEmpty() }) {
            val op = ContentProviderOperation.newInsert(Data.CONTENT_URI)
            if (rawIndex >= 0) {
                op.withValueBackReference(Data.RAW_CONTACT_ID, rawIndex)
            } else {
                op.withValue(Data.RAW_CONTACT_ID, rawId)
            }
            ops.add(
                op.withValue(Data.MIMETYPE, Email.CONTENT_ITEM_TYPE)
                    .withValue(Email.ADDRESS, address)
                    .build(),
            )
        }
    }

    private fun contactIdOfRaw(context: Context, rawId: String?): String? {
        val raw = rawId?.toLongOrNull() ?: return null
        return try {
            context.contentResolver.query(
                RawContacts.CONTENT_URI,
                arrayOf(RawContacts.CONTACT_ID),
                "${RawContacts._ID}=?",
                arrayOf(raw.toString()),
                null,
            )?.use { if (it.moveToFirst()) it.getString(0) else null }
        } catch (_: Exception) {
            null
        }
    }

    private fun rawContactIdOf(context: Context, contactId: Long): Long? = try {
        context.contentResolver.query(
            RawContacts.CONTENT_URI,
            arrayOf(RawContacts._ID),
            "${RawContacts.CONTACT_ID}=?",
            arrayOf(contactId.toString()),
            null,
        )?.use { if (it.moveToFirst()) it.getLong(0) else null }
    } catch (_: Exception) {
        null
    }

    private fun structuredNameRowId(context: Context, rawId: Long): String? = try {
        context.contentResolver.query(
            Data.CONTENT_URI,
            arrayOf(Data._ID),
            "${Data.RAW_CONTACT_ID}=? AND ${Data.MIMETYPE}=?",
            arrayOf(rawId.toString(), StructuredName.CONTENT_ITEM_TYPE),
            null,
        )?.use { if (it.moveToFirst()) it.getString(0) else null }
    } catch (_: Exception) {
        null
    }
}
