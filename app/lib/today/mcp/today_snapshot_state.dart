// app/lib/today/mcp/today_snapshot_state.dart
//
// 快照的**组装**与刷新时机：采集完 / 记忆变更 / 常在地改过 → 重写 `today.json`。
//
// 内容就是 agent 需要的那几样（与 server.cjs 的 5 个工具一一对应）：
//   places / travel / memoryDocs / memoryPending / brief
//
// 只放**已经确定**的东西：推断中的（pending）单独一栏，并在工具描述里写明"不是事实"。

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../agent/agent_preset.dart';
import '../../agent/agent_memory.dart';
import '../../agent/capability_registry.dart';
import '../collectors/travel_collector.dart';
import '../memory/memory_model.dart';
import '../memory/memory_store.dart';
import '../ui/today_memory_state.dart';
import '../signal_store.dart';
import '../today_controller.dart';
import '../travel/travel_places.dart';
import 'today_snapshot.dart';

final todaySnapshotProvider = NotifierProvider<TodaySnapshotController, int>(TodaySnapshotController.new);

class TodaySnapshotController extends Notifier<int> {
  /// 最近一次写成的时间（ms）；0 = 还没写过。
  @override
  int build() => 0;

  /// 重新组装并写盘。失败静默（返回值表示是否写成）。
  Future<bool> refresh() async {
    try {
      return await _refresh();
    } on Object catch (error) {
      // 快照是"锦上添花"：失败不能影响采集/记忆本身，但也不能完全看不见。
      debugPrint('[today/snapshot] refresh failed: $error');
      return false;
    }
  }

  Future<bool> _refresh() async {
    final TodaySignalStore store;
    try {
      store = await ref.read(todayStoreProvider.future);
    } on Object {
      return false;
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final places = placesOf(store);

    // 行程：只放**还没发生**的（已经飞过的写进快照只会误导 agent）。
    final travelRows = await store.query(kind: 'travel', limit: 60);
    final trips = <Map<String, Object?>>[];
    for (final signal in travelRows) {
      final item = travelItemOf(signal);
      if (item == null) continue;
      if (!isUpcoming(item, nowMs)) continue;
      final tag = places.tagOf(item.to);
      trips.add({...item.toJson(), 'placeTag': tag?.name});
    }

    // 记忆：文档层 + 待确认（分开两栏，语义不同）。
    List<Map<String, Object?>> docs = const [];
    List<Map<String, Object?>> cards = const [];
    List<Map<String, Object?>> pending = const [];
    try {
      // 一份记忆、两层（design/11 §3 + 用户 2026-12-02 拍板）：
      //   事实层从 `agent_memory_doc` 读，叙事层从 `memory_cards` 读，
      //   过滤条件与 companion 自己一致（见 agent/agent_memory.dart）。
      final db = await ref.read(todayMemoryDbProvider.future);
      final memory = MemoryStore.of(db);
      final recall = recallAgentMemory(db, nowMs: nowMs);
      docs = [for (final fact in recall.facts) fact.toJson()];
      cards = [for (final card in recall.cards) card.toJson()];
      pending = [
        for (final row in memory.openPending())
          {
            'kind': row.kind.wire,
            'name': row.name,
            'value': row.value,
            'evidenceCount': row.evidence.signalRefs.length,
          },
      ];
    } on Object catch (error) {
      debugPrint('[today/snapshot] memory read failed: $error');
    }

    // 早报已删除（用户 2026-12-26 决定）：快照只留 places / travel / memory*。
    // preset（人格 + 能力目录）也跟着刷新：它由同一份注册表生成，必须同步。
    await writeAgentPreset();
    final ok = await writeTodaySnapshot({
      'generatedAtMs': nowMs,
      // 能力清单由注册表生成（design/11 §2.2）：server.cjs 的 tools/list 直接读这里，
      // 不再手写工具描述。
      'catalogVersion': capabilityCatalogVersion,
      'capabilities': [for (final capability in allCapabilities) capability.toJson()],
      'places': {'home': places.home, 'work': places.work},
      'travel': trips,
      'memoryDocs': docs,
      'memoryCards': cards,
      'memoryPending': pending,
    });
    if (ok) state = nowMs;
    return ok;
  }

  static String _dateKey(int ms) {
    final at = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${at.year.toString().padLeft(4, '0')}-'
        '${at.month.toString().padLeft(2, '0')}-'
        '${at.day.toString().padLeft(2, '0')}';
  }
}
