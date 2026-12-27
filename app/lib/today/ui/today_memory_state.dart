// app/lib/today/memory/memory_state.dart
//
// 记忆页的状态层：文档层有什么、确认队列里等着什么、接受/拒绝/遗忘。
//
// 为什么单独一层（照 `today_panel_state.dart` 的划分）：`MemoryStore`/`MemoryPromoter`
// 是领域层，页面要的是"这一屏显示什么"。这里不写 Flutter 类型，能被纯 Dart 测试覆盖。
//
// 三个动作，语义必须分清：
//   · [refresh]   —— 读一遍 + 从 signal 里提候选（候选只进**确认队列**，不进文档层）
//   · [accept]    —— 用户点头：pending → accepted → 由 promoter 升级成文档层记忆
//   · [reject]    —— 用户摇头：只置 rejected，**不产生任何文档层行**
//   · [forget]    —— 用户忘掉某条记忆：软删（保留可追，不真删）
//
// 失败一律折进 [TodayMemoryState.error]，不抛给页面。

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../agent/memory_db.dart';
import '../../agent/memory_inbox.dart';
import '../memory/memory_candidates.dart';
import '../memory/memory_model.dart';
import '../memory/memory_promoter.dart';
import '../memory/memory_store.dart';
import '../today_controller.dart';
import '../mcp/today_snapshot_state.dart';
import 'today_places_state.dart';

/// 一条"它记住的东西"，给页面直接用。
final class MemoryDocView {
  const MemoryDocView({
    required this.id,
    required this.kind,
    required this.name,
    required this.value,
    required this.source,
    required this.updatedAtMs,
  });

  final String id;
  final MemoryKind kind;
  final String name;
  final String value;

  /// `userStated` / `confirmedInference` —— 页面要能说清"这是你说过的"还是"你点头过的"。
  final MemorySource source;
  final int updatedAtMs;

  bool get fromUser => source == MemorySource.userStated;
}

/// 一条等着用户确认的推断。
final class MemoryPendingView {
  const MemoryPendingView({required this.id, required this.kind, required this.name, required this.value, required this.evidenceCount});

  final String id;
  final MemoryKind kind;
  final String name;
  final String value;

  /// 有几条证据。页面上写"3 条记录"，让人知道不是凭空来的。
  final int evidenceCount;
}

final class TodayMemoryState {
  const TodayMemoryState({
    this.loaded = false,
    this.docs = const [],
    this.pending = const [],
    this.error,
    this.lastAction,
  });

  final bool loaded;
  final List<MemoryDocView> docs;
  final List<MemoryPendingView> pending;
  final String? error;

  /// 最近一次动作的结果，给页面弹一句话用（`accepted` / `rejected` / `forgotten` / `proposed:N`）。
  final String? lastAction;

  TodayMemoryState copyWith({
    bool? loaded,
    List<MemoryDocView>? docs,
    List<MemoryPendingView>? pending,
    String? error,
    String? lastAction,
    bool clearError = false,
    bool clearAction = false,
  }) => TodayMemoryState(
    loaded: loaded ?? this.loaded,
    docs: docs ?? this.docs,
    pending: pending ?? this.pending,
    error: clearError ? null : (error ?? this.error),
    lastAction: clearAction ? null : (lastAction ?? this.lastAction),
  );
}

final todayMemoryProvider = NotifierProvider<TodayMemoryController, TodayMemoryState>(TodayMemoryController.new);

/// 记忆层用的 `MemoryStore`：与信号层**共用同一个 `today.sqlite` 连接**。
///
/// 不另开连接的理由见 `TodaySignalStore.database`：这张库只允许一个写者。
/// 记忆库：`files/companion/memory.sqlite`（与 companion 同库，见 `agent/memory_db.dart`）。
///
/// 这里**不再借用 today.sqlite 的连接**：记忆已经搬到自己的库，写者仍是 App 进程，
/// 但物理上只有一处 —— 这是"一份记忆"的落地。
/// 打开后顺手做一次旧表迁移（幂等；新装设备是空操作）。
final todayMemoryDbProvider = FutureProvider<Database>((ref) async {
  late final Database db;
  try {
    db = await openAgentMemoryDb();
  } on Object catch (error) {
    debugPrint('[memory] open failed: $error');
    rethrow;
  }
  final today = ref.watch(todayStoreProvider).value;
  if (today != null) {
    try {
      migrateLegacyMemory(today.database, db);
    } on Object catch (error) {
      debugPrint('[memory] legacy migration skipped: $error');
    }
  }
  return db;
});

final todayMemoryStoreProvider = Provider<MemoryStore?>((ref) {
  final db = ref.watch(todayMemoryDbProvider).value;
  return db == null ? null : MemoryStore.of(db);
});

class TodayMemoryController extends Notifier<TodayMemoryState> {
  @override
  TodayMemoryState build() => const TodayMemoryState();

  MemoryStore? get _store => ref.read(todayMemoryStoreProvider);

  /// 读一遍 + 提候选。页面打开时调，采集完也可以调。
  Future<void> refresh({int? nowMs}) async {
    final at = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final store = _store;
    if (store == null) {
      state = state.copyWith(error: '记忆库还没打开');
      return;
    }
    var proposed = 0;
    // 先把 agent 写进 inbox 的"提议记住"收进来（她只能提议，进门要用户点头）。
    try {
      final db = ref.read(todayMemoryDbProvider).value;
      if (db != null) {
        final queued = await drainAgentMemoryInbox(store, db, nowMs: at);
        // 新收进来的记忆必须立刻进快照，否则 agent 这边还是旧视图。
        if (queued > 0) await _snapshot();
      }
    } on Object catch (error) {
      debugPrint('[memory] inbox skipped: $error');
    }
    try {
      proposed = await _propose(store, at);
    } on Object catch (error) {
      state = state.copyWith(error: '提候选失败：$error');
    }
    state = TodayMemoryState(
      loaded: true,
      docs: _docsOf(store, at),
      pending: _pendingOf(store),
      lastAction: proposed > 0 ? 'proposed:$proposed' : null,
    );
  }

  /// 从已落库的 signal 里提候选，写进确认队列（**不进文档层**）。
  Future<int> _propose(MemoryStore store, int nowMs) async {
    final signals = await ref.read(todayControllerProvider.notifier).recentSignals(kind: 'travel', limit: 60);
    if (signals.isEmpty) return 0;
    final promoter = MemoryPromoter(store);
    // 家 / 公司不是出差地：先扣掉再统计（用户真机反馈的那个误判）。
    final places = ref.read(todayPlacesProvider);

    String keyOf(MemoryKind kind, String name, String value) => '${kind.wire}|$name|$value';

    // 去重要看**三处**：还开着的待确认项、已经是文档的记忆、以及这一轮产出的候选。
    // 只看待确认项的话，用户点完「对」的那条会被重新提出来（真机踩到）；
    // 而"已经记住、却还挂在待确认里"的那条得主动撤掉，否则队列永远有理不清的残留。
    final docKeys = {for (final doc in store.activeDocs(nowMs: nowMs)) keyOf(doc.kind, doc.name, doc.value)};
    final openByKey = <String, List<String>>{};
    for (final pending in store.openPending()) {
      openByKey.putIfAbsent(keyOf(pending.kind, pending.name, pending.value), () => []).add(pending.id);
    }

    var added = 0;
    final produced = <String>{};
    final toDrop = <String>[];
    for (final candidate in candidatesFromSignals(signals, places: places)) {
      final key = keyOf(candidate.kind, candidate.name, candidate.value);
      produced.add(key);
      if (docKeys.contains(key)) {
        // 已经是记忆了：把同键的待确认撤掉，别再问第二遍。
        toDrop.addAll(openByKey[key] ?? const []);
        continue;
      }
      if (openByKey.containsKey(key)) continue; // 已经排着队了
      final result = promoter.propose(
        kind: candidate.kind,
        name: candidate.name,
        value: candidate.value,
        evidence: MemoryEvidence(candidate.evidenceRefs),
        nowMs: nowMs,
      );
      if (result.ok) added++;
    }
    // 口径变了的旧条目：还开着、但这一轮根本不再产出的，也撤掉。
    // 否则用户会看到一条"我不知道它哪来的、点了不对还会再来"的待确认。
    for (final entry in openByKey.entries) {
      if (ruleNames.any((name) => entry.key.contains('|$name|')) && !produced.contains(entry.key)) {
        toDrop.addAll(entry.value);
      }
    }
    if (toDrop.isNotEmpty) store.dropPendingByIds(toDrop);
    return added;
  }

  /// 本层拥有（可以撤回）的规则名。别的规则排进队列的条目这里不碰。
  static const ruleNames = ['出差常去城市', '常住酒店'];

  /// 用户点头：升级成文档层记忆。
  Future<void> accept(String pendingId) async {
    final store = _store;
    if (store == null) return;
    final result = MemoryPromoter(store).accept(pendingId, nowMs: DateTime.now().millisecondsSinceEpoch);
    // 失败必须可见：以前这里只把错误塞进 lastAction，页面不显示，用户以为"点了但没记住"。
    if (!result.ok) {
      debugPrint('[memory] accept failed: ${result.error} (${result.detail})');
    }
    await refresh();
    state = state.copyWith(lastAction: result.ok ? 'accepted' : result.error, clearError: true);
    await _snapshot();
  }

  /// 用户摇头：只置 rejected，不产生文档层行。
  Future<void> reject(String pendingId) async {
    final store = _store;
    if (store == null) return;
    store.resolve(pendingId, MemoryResolution.rejected, nowMs: DateTime.now().millisecondsSinceEpoch);
    await refresh();
    state = state.copyWith(lastAction: 'rejected', clearError: true);
    await _snapshot();
  }

  /// 忘掉一条记忆：软删（保留可追）。
  Future<void> forget(String docId) async {
    final store = _store;
    if (store == null) return;
    store.deleteDoc(docId);
    await refresh();
    state = state.copyWith(lastAction: 'forgotten', clearError: true);
    await _snapshot();
  }

  /// 记忆变了 → 重写 MCP 快照（agent 查到的必须是最新的事实）。
  Future<void> _snapshot() async {
    await ref.read(todaySnapshotProvider.notifier).refresh();
  }

  List<MemoryDocView> _docsOf(MemoryStore store, int nowMs) => [
    for (final doc in store.activeDocs(nowMs: nowMs))
      MemoryDocView(
        id: doc.id,
        kind: doc.kind,
        name: doc.name,
        value: doc.value,
        source: doc.source,
        updatedAtMs: doc.updatedMs,
      ),
  ];

  List<MemoryPendingView> _pendingOf(MemoryStore store) => [
    for (final pending in store.openPending())
      MemoryPendingView(
        id: pending.id,
        kind: pending.kind,
        name: pending.name,
        value: pending.value,
        evidenceCount: pending.evidence.signalRefs.length,
      ),
  ];
}
