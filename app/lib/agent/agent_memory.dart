// app/lib/agent/agent_memory.dart
//
// **一份记忆，两层**（用户 2026-12-02 拍板）：
//
//   · 事实层   `agent_memory_doc`  —— 用户点头过的硬事实，可忘掉、无时间线
//   · 叙事层   `memory_cards`      —— 她记住的片段/印象，带时间与语气
//
// 两层语义不同，**不合并表**；但查询入口只有一个：[recall]。
// 「你记得我什么」应该一次问出来，而不是让用户分别去两处找。
//
// 叙事层的过滤条件直接抄 companion 自己的判据（`packages/dsh_client` 第 2060 行）：
//   `scope='real' AND eligible=1 AND status='current'`
// —— 不自己发明，否则会把已撤回/不可用的卡片当成她还记得的事。

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

/// 事实层的一条。
final class AgentFact {
  const AgentFact({
    required this.id,
    required this.kind,
    required this.name,
    required this.value,
    required this.source,
    required this.updatedMs,
  });

  final String id;
  final String kind;
  final String name;
  final String value;

  /// `user_stated`（用户明说）或 `confirmed_inference`（用户点头）。
  final String source;
  final int updatedMs;

  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind,
    'name': name,
    'value': value,
    'source': source,
    'updatedAtMs': updatedMs,
  };
}

/// 叙事层的一条（她的记忆卡片）。
final class AgentCard {
  const AgentCard({
    required this.id,
    required this.kind,
    required this.text,
    required this.collection,
    required this.createdAtMs,
  });

  final String id;
  final String kind;
  final String text;

  /// `about_you`（共享）或 `our_story`（私有）。
  final String collection;
  final int createdAtMs;

  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind,
    'text': text,
    'collection': collection,
    'createdAtMs': createdAtMs,
  };
}

/// 一次召回：两层各一栏。
final class AgentRecall {
  const AgentRecall({required this.facts, required this.cards});

  final List<AgentFact> facts;
  final List<AgentCard> cards;

  bool get isEmpty => facts.isEmpty && cards.isEmpty;

  Map<String, Object?> toJson() => {
    'facts': [for (final fact in facts) fact.toJson()],
    'cards': [for (final card in cards) card.toJson()],
  };
}

/// companion 判定"这张卡还算数"的原话（`packages/dsh_client` §2060）。
const String kLiveCardFilter = "scope='real' AND eligible=1 AND status='current'";

/// 两层一起查。`query` 为空 = 全量（按时间倒序，最多 `limit` 条）。
AgentRecall recallAgentMemory(
  Database db, {
  required int nowMs,
  String? query,
  int limit = 20,
}) {
  final keyword = (query ?? '').trim();
  // 关键字里的 % 与 _ 是 LIKE 的通配符：直接剥掉，比写 ESCAPE 简单，也不会让查询变成"匹配一切"。
  final cleaned = keyword.replaceAll('%', '').replaceAll('_', '');
  final like = cleaned.isEmpty ? null : '%$cleaned%';

  // 事实层：未删、未过期。
  final factRows = db.select(
    'SELECT id, kind, name, value, source, updated_ms FROM agent_memory_doc '
    'WHERE deleted=0 AND (expires_ms IS NULL OR expires_ms > ?) '
    '${like == null ? '' : 'AND (name LIKE ? OR value LIKE ?) '}'
    'ORDER BY updated_ms DESC LIMIT ?',
    [nowMs, if (like != null) ...[like, like], limit],
  );

  // 叙事层：读我们自己的 `agent_narrative`（不再依赖 companion 的卡片管线）。
  //
  // 为什么新建表而不是继续用 `memory_cards`：那张表绑着 topic / eligible / grant / 预算
  // 一整套 companion 专属语义，而 companion 正在被删。叙事层需要的其实只有
  // 「一段带时间的文字 + 属于你还是属于我们的故事」。
  final cardRows = db.select(
    'SELECT id, kind, text, collection, created_ms FROM agent_narrative '
    'WHERE deleted=0 ${like == null ? '' : 'AND text LIKE ? '}'
    'ORDER BY created_ms DESC LIMIT ?',
    [if (like != null) like, limit],
  );

  return AgentRecall(
    facts: [
      for (final row in factRows)
        AgentFact(
          id: row['id'] as String,
          kind: row['kind'] as String,
          name: row['name'] as String,
          value: row['value'] as String,
          source: row['source'] as String,
          updatedMs: row['updated_ms'] as int,
        ),
    ],
    cards: [
      for (final row in cardRows)
        AgentCard(
          id: row['id'] as String,
          kind: '${row['kind']}',
          text: '${row['text'] ?? ''}',
          collection: '${row['collection'] ?? 'about_you'}',
          createdAtMs: (row['created_ms'] as int?) ?? 0,
        ),
    ],
  );
}

/// 写一条叙事记忆（她自己记下的片段）。**不需要用户确认** —— 它不是事实，
/// 只是"她记着这件事"；事实层才必须过用户那道门。
///
/// id 由 `kind|text` 决定：同一句话重复记不会长出两行。
String rememberNarrative(
  Database db, {
  required String text,
  required int nowMs,
  String kind = 'episode',
  String collection = 'about_you',
}) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) throw ArgumentError('narrative text is empty');
  final bounded = trimmed.length > 240 ? trimmed.substring(0, 240) : trimmed;
  final id = 'n-${sha256.convert(utf8.encode('$kind|$bounded')).toString().substring(0, 16)}';
  db.execute(
    'INSERT INTO agent_narrative (id, kind, text, collection, created_ms, deleted) '
    'VALUES (?,?,?,?,?,0) '
    'ON CONFLICT(id) DO UPDATE SET deleted=0, created_ms=excluded.created_ms',
    [id, kind, bounded, collection, nowMs],
  );
  return id;
}

/// 忘掉一条叙事记忆（软删）。
int forgetNarrative(Database db, String id) {
  db.execute('UPDATE agent_narrative SET deleted=1 WHERE id=?', [id]);
  return db.updatedRows;
}