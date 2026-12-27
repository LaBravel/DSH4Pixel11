// app/lib/today/memory/memory_store.dart
//
// 记忆三层的**唯一读写入口**（08 §二 / §三）：agent_memory_doc / agent_memory_index /
// agent_memory_pending。别的类不许直接 SQL 这两层——与 today_signal 的单写入口同一纪律。
//
// 对应文档：design/08-p3-memory-layers.md §三（DDL）/ §四（软关联）/ §七（可删/可追/不越权）
//
// 依赖通道方法：无。只依赖 `package:sqlite3`（app 已有依赖）。
// 失败返回：**不抛给 UI**。写失败返回 [MemoryWriteResult.failure]（带稳定 code）；
//   只有 open() 会抛 TodayDbException（启动期一次）。
//
// 三条纪律落到代码：
//   1. 文档层写入只接受 [DocAdmission]（sealed，两个变体都代表用户级确认）——
//      签名里没有 source 参数，`inferred_direct` 无处可写（见 memory_model.dart 文件头）。
//   2. `kind + name` 在"未删除"的行里唯一：同键再写是**更新**（id 不变），不是新增；
//      软删（deleted=1）之后同键可以重新插入，不冲突。
//   3. 索引层是纯派生数据：软删文档时同步清掉它的索引行（软删不触发 CASCADE），
//      物理删文档时由 `ON DELETE CASCADE` 兜底。

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

import 'memory_model.dart';

/// 记忆层的写失败（不抛异常，返回它）。
final class MemoryWriteResult {
  const MemoryWriteResult.ok({this.id, this.changed = 0}) : error = null, detail = null;

  const MemoryWriteResult.failure(this.error, {this.detail}) : id = null, changed = 0;

  final String? id;
  final int changed;
  final String? error;
  final String? detail;

  bool get ok => error == null;

  @override
  String toString() =>
      ok ? 'MemoryWriteResult.ok(id=$id, changed=$changed)' : 'MemoryWriteResult.failure($error): $detail';
}

/// 记忆层稳定错误码（只有 Dart 侧产生）。
abstract final class TodayErrMemory {
  static const writeFailed = 'TODAY_ERR_MEMORY_WRITE_FAILED';
  static const rejected = 'TODAY_ERR_MEMORY_REJECTED';
  static const evidenceMissing = 'TODAY_ERR_MEMORY_EVIDENCE_MISSING';
}

/// 三层记忆的读写口。
final class MemoryStore {
  MemoryStore._(this._db);

  final Database _db;

  /// 复用已打开的 today.sqlite（同一进程一个连接）。
  static MemoryStore of(Database db) => MemoryStore._(db);

  static const _docColumns =
      'id,kind,name,value,confidence,source,source_ref,first_seen_ms,updated_ms,expires_ms,deleted';

  // ---------------------------------------------------------------------------
  // 文档层
  // ---------------------------------------------------------------------------

  /// 写一条文档层记忆。
  ///
  /// **签名里没有 source**：来源完全由 [admission] 的类型决定（08 §六）。
  /// id 由 `kind + name` 决定，所以同一件事再写一次是**就地更新**（id 不变），
  /// 软删过的行会被复活成有效行（`deleted=0`），不会与新插入撞主键。
  MemoryWriteResult upsertDoc(DocAdmission admission, {required int nowMs, int? expiresMs}) {
    final name = admission.name.trim();
    final value = admission.value.trim();
    if (name.isEmpty || value.isEmpty) {
      return const MemoryWriteResult.failure(TodayErrMemory.rejected, detail: 'name / value 不能为空');
    }
    final id = docIdOf(admission.kind, name);
    try {
      // **单条 UPSERT，不开显式事务。**
      //
      // 以前是 BEGIN IMMEDIATE → SELECT first_seen → INSERT/UPDATE。这个库同时被 companion
      // 的 Kotlin 侧打开，一旦别人持着事务，`BEGIN IMMEDIATE` 立刻 `database is locked`
      // （真机现象：pending 变成 accepted、文档层却空着，页面还看不出错）。
      // 单条语句本身就原子，而且 `ON CONFLICT` 里能保住 first_seen 与 source_ref，
      // 语义与原来完全一致，只是不再需要抢写锁。
      _db.execute(
        'INSERT INTO agent_memory_doc ($_docColumns) VALUES (?,?,?,?,?,?,?,?,?,?,0) '
        'ON CONFLICT(id) DO UPDATE SET '
        // first_seen 永远是第一次见到的时间：冲突时保留旧值，不跟着 nowMs 走。
        'first_seen_ms=agent_memory_doc.first_seen_ms, '
        'value=excluded.value, confidence=excluded.confidence, source=excluded.source, '
        // 只改 value 的更新不该擦掉"这条记忆从哪来"（08 §七.2 可追）。
        'source_ref=COALESCE(excluded.source_ref, agent_memory_doc.source_ref), '
        'updated_ms=excluded.updated_ms, expires_ms=excluded.expires_ms, deleted=0',
        [
          id,
          admission.kind.wire,
          name,
          value,
          admission.confidence.clamp(0.0, 1.0),
          admission.source.wire,
          admission.sourceRef,
          nowMs, // first_seen：冲突时保留旧值（见下面的 note）
          nowMs,
          expiresMs,
        ],
      );
      return MemoryWriteResult.ok(id: id, changed: 1);
    } catch (error) {
      return MemoryWriteResult.failure(TodayErrMemory.writeFailed, detail: '$error');
    }
  }

  /// 文档层的确定性 id：HMAC-SHA256(kind|name) 前 16 位。
  ///
  /// 为什么用 `kind+name` 而不是 08 注释里写的 `name+value`：id 一旦含 value，
  /// 同一个"通勤方式"改了值就会变成两行，`(kind,name)` 唯一索引直接冲突
  /// （见 README「08 文档的三处问题」）。
  String docIdOf(MemoryKind kind, String name) => _digest('${kind.wire}|${name.trim().toLowerCase()}').substring(0, 16);

  /// 按 id 取（含已软删的，用于审计展示）。
  MemoryDoc? docById(String id) {
    final rows = _db.select('SELECT $_docColumns FROM agent_memory_doc WHERE id=?', [id]);
    return rows.isEmpty ? null : _docOf(rows.first);
  }

  /// 当前有效的记忆（未删、未过期），按更新时间倒序。
  List<MemoryDoc> activeDocs({required int nowMs, MemoryKind? kind}) {
    final rows = kind == null
        ? _db.select(
            'SELECT $_docColumns FROM agent_memory_doc'
            ' WHERE deleted=0 AND (expires_ms IS NULL OR expires_ms>?) ORDER BY updated_ms DESC',
            [nowMs],
          )
        : _db.select(
            'SELECT $_docColumns FROM agent_memory_doc'
            ' WHERE deleted=0 AND kind=? AND (expires_ms IS NULL OR expires_ms>?) ORDER BY updated_ms DESC',
            [kind.wire, nowMs],
          );
    return [for (final row in rows) _docOf(row)];
  }

  /// 按来源统计行数 —— 08 §七.3 那条纪律断言的查询口。
  ///
  /// 传 `'inferred_direct'` 永远是 0：这个值既不在 [MemorySource] 里，
  /// 也被 SQL 的 CHECK 约束挡在表外。
  int countDocsBySource(String sourceWire, {bool includeDeleted = true}) {
    final rows = includeDeleted
        ? _db.select('SELECT COUNT(*) AS n FROM agent_memory_doc WHERE source=?', [sourceWire])
        : _db.select('SELECT COUNT(*) AS n FROM agent_memory_doc WHERE source=? AND deleted=0', [sourceWire]);
    return rows.first['n'] as int;
  }

  int countDocs({bool includeDeleted = false}) {
    final rows = includeDeleted
        ? _db.select('SELECT COUNT(*) AS n FROM agent_memory_doc')
        : _db.select('SELECT COUNT(*) AS n FROM agent_memory_doc WHERE deleted=0');
    return rows.first['n'] as int;
  }

  /// 用户点"删掉这条记忆"。默认软删（留审计），同步清掉它的索引行。
  ///
  /// `hard: true` 是物理删除：`agent_memory_index` 靠 `ON DELETE CASCADE` 跟着走
  /// （需要连接开着 `PRAGMA foreign_keys=ON`，today_db 的 `_configure` 已开）。
  int deleteDoc(String id, {bool hard = false}) {
    try {
      if (hard) {
        _db.execute('DELETE FROM agent_memory_doc WHERE id=?', [id]);
        return _db.updatedRows;
      }
      _db.execute('BEGIN IMMEDIATE');
      try {
        _db.execute('UPDATE agent_memory_doc SET deleted=1, updated_ms=? WHERE id=? AND deleted=0', [
          DateTime.now().millisecondsSinceEpoch,
          id,
        ]);
        final changed = _db.updatedRows;
        // 软删不触发 CASCADE，但"删掉的记忆不该还能被检索"：索引行自己清。
        _db.execute('DELETE FROM agent_memory_index WHERE doc_id=?', [id]);
        _db.execute('COMMIT');
        return changed + _db.updatedRows;
      } catch (_) {
        _db.execute('ROLLBACK');
        rethrow;
      }
    } catch (_) {
      return 0;
    }
  }

  /// 过期清理：`expires_ms` 到了的文档软删掉。返回处理条数。
  int expireDocs({required int nowMs}) {
    _db.execute(
      'UPDATE agent_memory_doc SET deleted=1, updated_ms=? WHERE deleted=0 AND expires_ms IS NOT NULL AND expires_ms<=?',
      [nowMs, nowMs],
    );
    return _db.updatedRows;
  }

  // ---------------------------------------------------------------------------
  // 索引层（纯派生，可重建）
  // ---------------------------------------------------------------------------

  /// 整体替换某条文档的索引行（重建时也走这里）。
  int replaceIndexFor(String docId, List<({String term, double weight})> entries, {required int nowMs}) {
    try {
      _db.execute('BEGIN IMMEDIATE');
      try {
        _db.execute('DELETE FROM agent_memory_index WHERE doc_id=?', [docId]);
        for (final entry in entries) {
          final term = entry.term.trim();
          if (term.isEmpty) continue;
          _db.execute('INSERT INTO agent_memory_index(id,doc_id,term,weight,last_seen_ms) VALUES (?,?,?,?,?)', [
            'idx-${_digest('$docId|$term').substring(0, 16)}',
            docId,
            term,
            entry.weight.clamp(0.0, 1.0),
            nowMs,
          ]);
        }
        _db.execute('COMMIT');
      } catch (_) {
        _db.execute('ROLLBACK');
        rethrow;
      }
      return _db.updatedRows;
    } catch (_) {
      return 0;
    }
  }

  List<MemoryIndexEntry> indexForDoc(String docId) => [
    for (final row in _db.select(
      'SELECT id,doc_id,term,weight,last_seen_ms FROM agent_memory_index WHERE doc_id=? ORDER BY weight DESC',
      [docId],
    ))
      _indexOf(row),
  ];

  List<MemoryIndexEntry> indexByTerm(String term) => [
    for (final row in _db.select(
      'SELECT id,doc_id,term,weight,last_seen_ms FROM agent_memory_index WHERE term=? ORDER BY weight DESC',
      [term],
    ))
      _indexOf(row),
  ];

  int countIndex() => _db.select('SELECT COUNT(*) AS n FROM agent_memory_index').first['n'] as int;

  // ---------------------------------------------------------------------------
  // 确认队列
  // ---------------------------------------------------------------------------

  /// 入队。**没有证据直接拒绝**：说不出凭什么就不该问用户（08 §三 第 3 点）。
  ///
  /// 同 `kind + name` 已有未决条目时，只更新更晚的 proposed_ms（不堆重复问题）。
  MemoryWriteResult insertPending({
    required MemoryKind kind,
    required String name,
    required String value,
    required MemoryEvidence evidence,
    required int nowMs,
  }) {
    final trimmedName = name.trim();
    if (trimmedName.isEmpty || value.trim().isEmpty) {
      return const MemoryWriteResult.failure(TodayErrMemory.rejected, detail: 'name / value 不能为空');
    }
    if (evidence.isEmpty) {
      return const MemoryWriteResult.failure(TodayErrMemory.evidenceMissing, detail: '没有证据的推断不进确认队列（说不出凭什么就不该问）');
    }
    final id = pendingIdOf(kind, trimmedName);
    try {
      final open = _db.select('SELECT id FROM agent_memory_pending WHERE id=? AND resolved IS NULL', [id]);
      if (open.isNotEmpty) {
        _db.execute('UPDATE agent_memory_pending SET value=?, evidence=?, proposed_ms=? WHERE id=?', [
          value.trim(),
          evidence.encode(),
          nowMs,
          id,
        ]);
        return MemoryWriteResult.ok(id: id, changed: 1);
      }
      _db.execute(
        'INSERT INTO agent_memory_pending(id,kind,name,value,evidence,proposed_ms,asked_ms,resolved)'
        ' VALUES (?,?,?,?,?,?,NULL,NULL)'
        ' ON CONFLICT(id) DO UPDATE SET value=excluded.value, evidence=excluded.evidence,'
        '   proposed_ms=excluded.proposed_ms, asked_ms=NULL, resolved=NULL',
        [id, kind.wire, trimmedName, value.trim(), evidence.encode(), nowMs],
      );
      return MemoryWriteResult.ok(id: id, changed: 1);
    } catch (error) {
      return MemoryWriteResult.failure(TodayErrMemory.writeFailed, detail: '$error');
    }
  }

  String pendingIdOf(MemoryKind kind, String name) =>
      'pend-${_digest('${kind.wire}|${name.trim().toLowerCase()}').substring(0, 16)}';

  MemoryPending? pendingById(String id) {
    final rows = _db.select(
      'SELECT id,kind,name,value,evidence,proposed_ms,asked_ms,resolved FROM agent_memory_pending WHERE id=?',
      [id],
    );
    return rows.isEmpty ? null : _pendingOf(rows.first);
  }

  /// 所有未决条目（按提出时间升序 = 先提的先问）。
  List<MemoryPending> openPending() => [
    for (final row in _db.select(
      'SELECT id,kind,name,value,evidence,proposed_ms,asked_ms,resolved FROM agent_memory_pending'
      ' WHERE resolved IS NULL ORDER BY proposed_ms ASC',
    ))
      _pendingOf(row),
  ];

  int countPending({bool openOnly = true}) {
    final rows = openOnly
        ? _db.select('SELECT COUNT(*) AS n FROM agent_memory_pending WHERE resolved IS NULL')
        : _db.select('SELECT COUNT(*) AS n FROM agent_memory_pending');
    return rows.first['n'] as int;
  }

  /// 记一次"已经问过用户了"（08 §五 的 24h 节流靠它）。
  int markAsked(String id, {required int nowMs}) {
    _db.execute('UPDATE agent_memory_pending SET asked_ms=? WHERE id=?', [nowMs, id]);
    return _db.updatedRows;
  }

  /// 最近 [sinceMs] 之后有没有问过**任何一条**（08 §五 第 1 条：一天最多问 1 条）。
  ///
  /// 这是全局节流，不是"每条各自 24h"：一天里问过一条，这一天就不再问第二条。
  /// 边界用严格大于：恰好在 `sinceMs` 那一刻问的，已经满 24h，可以再问。
  bool anyAskedSince({required int sinceMs}) => _db.select(
    'SELECT 1 FROM agent_memory_pending WHERE asked_ms IS NOT NULL AND asked_ms>? LIMIT 1',
    [sinceMs],
  ).isNotEmpty;

  /// 用户答了。返回更新后的条目（供 promoter 造 [ConfirmedInference]）。
  MemoryPending? resolve(String id, MemoryResolution resolution, {required int nowMs}) {
    _db.execute('UPDATE agent_memory_pending SET resolved=?, asked_ms=COALESCE(asked_ms,?) WHERE id=?', [
      resolution.wire,
      nowMs,
      id,
    ]);
    return pendingById(id);
  }

  /// 08 §五 第 4 条：`resolved` 为空超过 [maxAgeMs] 的自动丢弃（沉默即拒绝）。
  /// 返回丢弃条数。
  int dropStalePending({required int nowMs, required int maxAgeMs}) {
    _db.execute('DELETE FROM agent_memory_pending WHERE resolved IS NULL AND proposed_ms<?', [nowMs - maxAgeMs]);
    return _db.updatedRows;
  }

  /// 已处理的条目清掉（确认/拒绝流程结束后调用，保持队列短）。
  int dropResolvedPending() {
    _db.execute('DELETE FROM agent_memory_pending WHERE resolved IS NOT NULL');
    return _db.updatedRows;
  }

  /// 丢掉**还没处理、但已经被判定为无效**的条目（按 id）。
  ///
  /// 用途：候选的判定口径变了（例如"常去城市"改成只算目的地、或者用户新填了家/公司），
  /// 旧口径排进队列的那条就永远挂在"等你确认"里 —— 用户既不知道它从哪来，也没法理解
  /// 为什么点了「不对」还会再来。刷新时把这类条目撤掉，比让用户手工清理诚实。
  int dropPendingByIds(Iterable<String> ids) {
    final list = ids.toList();
    if (list.isEmpty) return 0;
    final marks = List.filled(list.length, '?').join(',');
    _db.execute('DELETE FROM agent_memory_pending WHERE resolved IS NULL AND id IN ($marks)', list);
    return _db.updatedRows;
  }

  // ---------------------------------------------------------------------------

  /// 去重/幂等用的摘要（HMAC-SHA256，密钥来自 today_meta 的 dedupe_secret）。
  ///
  /// 与 signal 层同一个密钥：同一台设备上"同一条记忆"的 id 稳定，跨重开不变。
  String _digest(String input) {
    // 去重密钥存在**记忆库自己的** `agent_memory_meta` 里。
    //
    // 以前读的是 `today_meta`（today.sqlite）——记忆搬到 `companion/memory.sqlite` 之后
    // 那张表不存在，`docIdOf`/`pendingIdOf` 每次都抛 `no such table: today_meta`，
    // 被上层 catch 成"写入失败"：真机现象就是"点了对、pending 变 accepted、文档层却空着"。
    // 密钥跟着记忆库走，才不会有这种跨库依赖。
    final key = _db.select("SELECT value FROM agent_memory_meta WHERE key='dedupe_secret'");
    final secret = key.isEmpty ? const <int>[] : (key.first['value'] as List).cast<int>();
    if (secret.isEmpty) {
      // 密钥还没生成（第一次写、或迁移过来的旧库）：用库路径无关的固定盐。
      // 仍然稳定，只是不抵抗暴力枚举（这个 id 不是安全边界）。
      return sha256.convert(utf8.encode(input)).toString();
    }
    return Hmac(sha256, secret).convert(utf8.encode(input)).toString();
  }

  static MemoryDoc _docOf(Row row) => MemoryDoc(
    id: row['id'] as String,
    kind: MemoryKind.fromWire(row['kind'] as String),
    name: row['name'] as String,
    value: row['value'] as String,
    confidence: (row['confidence'] as num).toDouble(),
    source:
        MemorySource.tryFromWire(row['source'] as String) ??
        (throw ArgumentError.value(row['source'], 'source', '文档层出现了非法 source')),
    sourceRef: row['source_ref'] as String?,
    firstSeenMs: row['first_seen_ms'] as int,
    updatedMs: row['updated_ms'] as int,
    expiresMs: row['expires_ms'] as int?,
    deleted: (row['deleted'] as int) != 0,
  );

  static MemoryIndexEntry _indexOf(Row row) => MemoryIndexEntry(
    id: row['id'] as String,
    docId: row['doc_id'] as String?,
    term: row['term'] as String,
    weight: (row['weight'] as num).toDouble(),
    lastSeenMs: row['last_seen_ms'] as int,
  );

  static MemoryPending _pendingOf(Row row) => MemoryPending(
    id: row['id'] as String,
    kind: MemoryKind.fromWire(row['kind'] as String),
    name: row['name'] as String,
    value: row['value'] as String,
    evidence: MemoryEvidence.decode(row['evidence'] as String),
    proposedMs: row['proposed_ms'] as int,
    askedMs: row['asked_ms'] as int?,
    resolution: MemoryResolution.tryFromWire(row['resolved'] as String?),
  );

  /// 测试/调试用：库里 `agent_memory_*` 的行数一览（README 的"可删可追"自查）。
  Map<String, int> stats() => {
    'doc': countDocs(includeDeleted: true),
    'doc_active': countDocs(),
    'index': countIndex(),
    'pending_open': countPending(),
    'pending_all': countPending(openOnly: false),
  };
}
