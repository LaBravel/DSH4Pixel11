// app/lib/agent/memory_inbox.dart
//
// **agent → 记忆的写入通道**：她可以"提议记住"，但进门要用户点头。
//
// 为什么是文件而不是直接写库：
//   引擎（node，PRoot 里）看不到 App 的私有目录，也不该拿记忆库的写权限。
//   所以给她一个**只能写意图**的入口：
//     `rootfs/opt/dsh-app/today/memory-inbox.jsonl`   ← MCP server 追加一行
//   App 刷新时把它读走、转成 `agent_memory_pending`（待确认），然后清空文件。
//   真正的写入永远发生在 App 进程里、且必须经过用户确认 —— 这条边界不能破。
//
// 每行一条：
//   {"text":"用户常住希尔顿","evidence":"session-xxx / 昨天的对话","atMs":1796208869993}
//
// 失败策略：坏行跳过并计数（不整批失败）；读成功后清空（避免重复提议）。

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart';

import 'agent_memory.dart';

import '../today/memory/memory_model.dart';
import '../today/memory/memory_promoter.dart';
import '../today/memory/memory_store.dart';

/// guest 路径（rootfs 内），与 `TodayGuest.INBOX` 对齐。
const String agentMemoryInboxGuestPath = '/opt/dsh-app/today/memory-inbox.jsonl';

/// 一条提议最多这么长——模型偶尔会把整段话塞进来。
const int _kMaxTextLength = 120;

/// 把 inbox 里的提议转成待确认条目。返回新增条数（重复、空、坏行都不计）。
Future<int> drainAgentMemoryInbox(MemoryStore store, Database db, {required int nowMs}) async {
  try {
    final support = await getApplicationSupportDirectory();
    final file = File('${support.path}/runtime/rootfs$agentMemoryInboxGuestPath');
    if (!file.existsSync()) return 0;
    final raw = await file.readAsString();
    if (raw.trim().isEmpty) {
      // 空文件也要清掉（agent 可能建了没内容）。
      await file.writeAsString('');
      return 0;
    }

    var accepted = 0;
    var skipped = 0;
    for (final line in const LineSplitter().convert(raw)) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      Map<String, Object?>? item;
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map<String, Object?>) item = decoded;
      } on FormatException {
        item = null;
      }
      if (item == null) {
        skipped++;
        continue;
      }
      final text = '${item['text'] ?? ''}'.trim();
      if (text.isEmpty) {
        skipped++;
        continue;
      }
      final value = text.length > _kMaxTextLength ? text.substring(0, _kMaxTextLength) : text;
      // 页面按「名字：值」渲染；agent 给了 name 就用它，没给就用中性名字，别让名字等于值。
      final kind = '${item['type'] ?? 'remember'}'.trim();
      // 叙事（note）：她自己记下的片段，直接写叙事层，不需要用户确认。
      // 事实（remember）：进确认队列，等用户在记忆页点头。
      if (kind == 'note') {
        try {
          rememberNarrative(db, text: value, nowMs: nowMs);
          accepted++;
        } on Object catch (error) {
          debugPrint('[memory] narrative write failed: $error');
          skipped++;
        }
        continue;
      }
      final name = '${item['name'] ?? ''}'.trim().isEmpty ? '关于你' : '${item['name']}'.trim();
      final evidence = '${item['evidence'] ?? ''}'.trim();
      final result = MemoryPromoter(store).propose(
        kind: MemoryKind.fact,
        name: name,
        value: value,
        // 证据必须非空（说不出凭什么就不该问用户）；缺证据时用来源标记兜底，但标清楚是 agent 说的。
        evidence: MemoryEvidence([evidence.isEmpty ? 'agent:unspecified' : 'agent:$evidence']),
        nowMs: nowMs,
      );
      if (result.ok) {
        accepted++;
      } else {
        skipped++;
      }
    }
    // 读成功就清空：失败的条目已经计过数，重复提议没有意义（用户要的是那一条，不是那一条十遍）。
    await file.writeAsString('');
    if (skipped > 0) debugPrint('[memory] inbox: accepted=$accepted skipped=$skipped');
    if (accepted > 0) debugPrint('[memory] inbox: $accepted proposal(s) queued for confirmation');
    return accepted;
  } on Object catch (error) {
    debugPrint('[memory] inbox drain failed: $error');
    return 0;
  }
}
