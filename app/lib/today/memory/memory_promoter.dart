// app/lib/today/memory/memory_promoter.dart
//
// 记忆的**流转**：signal 里的线索 → 确认队列（pending）→ 用户点头 → 文档层（doc）。
//
// 对应文档：design/08-p3-memory-layers.md §五（确认队列怎么问）/ §六（写入纪律）
//
// 依赖通道方法：无。只依赖 memory_store（唯一写入口）与 signal 的读口。
// 失败返回：返回值表达，不抛给 UI：写入失败是 [MemoryWriteResult.failure]，
//   "不该问/不该升级"是 null / [MemoryWriteResult.failure] 的稳定 code。
//
// 三条纪律（08 §五 / §六）都在这一个类里收口：
//   1. **推断只能进 pending**：本类没有任何"直接写 doc"的路径。
//      升级到 doc 的唯一方法 [promote] 收的是 [ConfirmedInference] —— 它在类型上
//      只能由 `resolved == accepted` 的 pending 派生（见 memory_model.dart）。
//   2. **一天最多问 1 条**：`nextQuestion` 只看 24h 内没问过的条目。
//   3. **`evidence` 为空的永远不问**：入队时就拒（[MemoryStore.insertPending]），
//      查询时再挡一次（防止历史数据或手工插入）。
//
// 还有一条 08 §五 第 4 点：`resolved` 为空超过 30 天的自动丢弃 —— [sweep] 负责。

import 'memory_model.dart';
import 'memory_store.dart';

/// 一条待问用户的记忆（UI 只读，不含任何"确认"能力）。
final class MemoryQuestion {
  const MemoryQuestion({required this.pending, required this.text});

  final MemoryPending pending;

  /// 给早报 `thread` 板块用的一句话（08 §五 第 2 条：只在早报里问，不弹窗）。
  final String text;

  Map<String, Object?> toJson() => {...pending.toJson(), 'text': text};
}

/// 升级/入队的结果：比 [MemoryWriteResult] 多带"这件事该不该做"的语义。
final class MemoryPromoteResult {
  const MemoryPromoteResult.ok(MemoryDoc doc) : this._(doc: doc, error: null, detail: null);

  const MemoryPromoteResult.rejected(String this.error, {this.detail}) : doc = null;

  const MemoryPromoteResult._({this.doc, this.error, this.detail});

  final MemoryDoc? doc;
  final String? error;
  final String? detail;

  bool get ok => error == null;

  @override
  String toString() => ok ? 'MemoryPromoteResult.ok(${doc!.id})' : 'MemoryPromoteResult.rejected($error): $detail';
}

/// 一天最多问一条：24 小时窗口（08 §五 第 1 条）。
const int kMemoryAskIntervalMs = 24 * 3600 * 1000;

/// 未决条目最多留 30 天（08 §五 第 4 条：沉默即拒绝）。
const int kMemoryPendingMaxAgeMs = 30 * 24 * 3600 * 1000;

/// 推断 → 确认 → 文档的流转器。
final class MemoryPromoter {
  const MemoryPromoter(this._store);

  final MemoryStore _store;

  // ---------------------------------------------------------------------------
  // ① 推断入队
  // ---------------------------------------------------------------------------

  /// 把一条推断放进确认队列。**这就是 AI 推断能到达的最远处。**
  ///
  /// 没有证据 → 直接拒（`TODAY_ERR_MEMORY_EVIDENCE_MISSING`），不写任何行。
  MemoryWriteResult propose({
    required MemoryKind kind,
    required String name,
    required String value,
    required MemoryEvidence evidence,
    required int nowMs,
  }) => _store.insertPending(kind: kind, name: name, value: value, evidence: evidence, nowMs: nowMs);

  // ---------------------------------------------------------------------------
  // ② 该问哪一条
  // ---------------------------------------------------------------------------

  /// 今天该问的那一条；没有就 null。**只读**，不改状态（要标记已问就调 [markAsked]）。
  ///
  /// 过滤链（顺序即优先级）：
  ///   1. **全局节流**：最近 24h 内问过任何一条 → 今天不再问（08 §五 第 1 条"一天最多 1 条"）
  ///   2. 未决、有证据（说不出凭什么就不该问）、没过期（30 天）
  ///   3. **优先问没问过的**；都问过了才重问最早那条（重问也得过它自己的 24h 窗口）
  /// 排序：`proposed_ms` 升序 —— 先提的先问。
  MemoryQuestion? nextQuestion({required int nowMs}) {
    // ① 一天最多问一条：这是全局判断，不是"每条各自 24h"。
    if (_store.anyAskedSince(sinceMs: nowMs - kMemoryAskIntervalMs)) return null;

    final candidates = _store
        .openPending()
        .where((pending) {
          if (pending.evidence.isEmpty) return false;
          if (nowMs - pending.proposedMs > kMemoryPendingMaxAgeMs) return false;
          return true;
        })
        .toList(growable: false);
    if (candidates.isEmpty) return null;

    // ② 先问没问过的（openPending 已按 proposed_ms 升序）。
    for (final pending in candidates) {
      if (pending.askedMs == null) return MemoryQuestion(pending: pending, text: _questionText(pending));
    }
    // ③ 都被问过：重问最早那条，但要求它自己已过 24h 窗口。
    for (final pending in candidates) {
      if (nowMs - pending.askedMs! >= kMemoryAskIntervalMs) {
        return MemoryQuestion(pending: pending, text: _questionText(pending));
      }
    }
    return null;
  }

  /// 标记"已经问过"（写 `asked_ms`）。返回是否真的标记了。
  bool markAsked(MemoryQuestion question, {required int nowMs}) =>
      _store.markAsked(question.pending.id, nowMs: nowMs) > 0;

  // ---------------------------------------------------------------------------
  // ③ 用户答复 → 升级
  // ---------------------------------------------------------------------------

  /// 用户拒绝：只写 `resolved=rejected`，**不产生任何文档层行**。
  MemoryPending? reject(String pendingId, {required int nowMs}) =>
      _store.resolve(pendingId, MemoryResolution.rejected, nowMs: nowMs);

  /// 用户点头：先落 `resolved=accepted`，再用凭据升级成文档层记忆。
  ///
  /// 返回值三态：
  ///   · `ok(doc)` —— 升级成功
  ///   · `rejected(rejected_code)` —— 用户其实选了拒绝
  ///   · `rejected(evidence_missing)` —— 没证据的条目不许升级（即便有人手工 accept 了）
  MemoryPromoteResult accept(String pendingId, {required int nowMs}) {
    final pending = _store.resolve(pendingId, MemoryResolution.accepted, nowMs: nowMs);
    if (pending == null) {
      return const MemoryPromoteResult.rejected(TodayErrMemory.rejected, detail: '没有这条待确认记忆');
    }
    return promote(ConfirmedInference.fromAcceptedPending(pending, confirmedAtMs: nowMs), nowMs: nowMs);
  }

  /// 文档层的**唯一写入口**。
  ///
  /// 参数类型是 [ConfirmedInference]：它只能从 accepted 的 pending 派生，
  /// 所以"把推断直接写进文档层"这件事，在调用点就没有可写的类型。
  MemoryPromoteResult promote(ConfirmedInference confirmed, {required int nowMs, int? expiresMs}) {
    final result = _store.upsertDoc(DocAdmission.confirmed(confirmed), nowMs: nowMs, expiresMs: expiresMs);
    if (!result.ok) return MemoryPromoteResult.rejected(result.error!, detail: result.detail);
    return MemoryPromoteResult.ok(_store.docById(result.id!)!);
  }

  /// 用户明确说过的事实：**不经过确认队列**（08 §六 第 1 种），但要留下可追的引用。
  MemoryPromoteResult recordUserStated({
    required MemoryKind kind,
    required String name,
    required String value,
    required int nowMs,
    String? sourceRef,
    int? expiresMs,
  }) {
    final result = _store.upsertDoc(
      DocAdmission.userStated(kind: kind, name: name, value: value, sourceRef: sourceRef),
      nowMs: nowMs,
      expiresMs: expiresMs,
    );
    if (!result.ok) return MemoryPromoteResult.rejected(result.error!, detail: result.detail);
    return MemoryPromoteResult.ok(_store.docById(result.id!)!);
  }

  // ---------------------------------------------------------------------------
  // ④ 清理
  // ---------------------------------------------------------------------------

  /// 丢弃过期的未决条目（30 天）并清掉已处理的条目。返回丢弃条数。
  ///
  /// 建议在每次 catch-up 之前调一次（幂等、很便宜）。
  int sweep({required int nowMs}) {
    final stale = _store.dropStalePending(nowMs: nowMs, maxAgeMs: kMemoryPendingMaxAgeMs);
    final done = _store.dropResolvedPending();
    return stale + done;
  }

  /// 给早报 `thread` 板块用的一句话。
  String _questionText(MemoryPending pending) {
    final evidence = pending.evidence.signalRefs.length;
    return '我注意到「${pending.name}」可能是${_kindLabel(pending.kind)}「${pending.value}」'
        '（依据 $evidence 条记录）。是这样吗？';
  }

  static String _kindLabel(MemoryKind kind) => switch (kind) {
    MemoryKind.fact => '事实',
    MemoryKind.preference => '偏好',
    MemoryKind.convention => '习惯',
  };
}
