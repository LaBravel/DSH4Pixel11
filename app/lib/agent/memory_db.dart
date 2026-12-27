// app/lib/agent/memory_db.dart
//
// **记忆的唯一物理归宿**：`files/companion/memory.sqlite`。
//
// 为什么要搬（design/11 §3）：
//   以前记忆分成两套 —— Today 的 `today_memory_doc/_index/_pending`（在 today.sqlite）和
//   companion 的 45 张表（在 companion/memory.sqlite）。两边都能"记住关于用户的事"，
//   但互不可见：记忆页写的和"她"记住的不是同一批。
//
//   现在：**一个库、一个写者进程**（App），agent 的事实表 `agent_memory_*` 落在这里，
//   与 companion 的记忆同库。旧的 `today_memory_*` 不再写入（DDL 保留只为历史库兼容）。
//
// 迁移：`migrateLegacyMemory` 把旧表里的行按主键 `INSERT OR IGNORE` 搬过来，可重复跑。
// 现在两边都是空的（2026-12-02 实测：today_memory_doc/pending 0 行），所以它是空操作，
// 但留着是必要的：任何一台已经用过记忆页的设备都需要它。

import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart';

/// 记忆三表（列定义与旧 `today_memory_*` 完全一致，改名只是为了让"谁的库"一目了然）。
const String agentMemorySchema = '''
CREATE TABLE IF NOT EXISTS agent_memory_doc (
  id            TEXT PRIMARY KEY,
  kind          TEXT NOT NULL,
  name          TEXT NOT NULL,
  value         TEXT NOT NULL,
  confidence    REAL NOT NULL,
  source        TEXT NOT NULL CHECK (source IN ('user_stated','confirmed_inference')),
  source_ref    TEXT,
  first_seen_ms INTEGER NOT NULL,
  updated_ms    INTEGER NOT NULL,
  expires_ms    INTEGER,
  deleted       INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS agent_memory_index (
  id           TEXT PRIMARY KEY,
  doc_id       TEXT REFERENCES agent_memory_doc(id) ON DELETE CASCADE,
  term         TEXT NOT NULL,
  weight       REAL NOT NULL,
  last_seen_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS agent_memory_index_term ON agent_memory_index(term);
CREATE INDEX IF NOT EXISTS agent_memory_index_doc ON agent_memory_index(doc_id);

CREATE TABLE IF NOT EXISTS agent_memory_pending (
  id          TEXT PRIMARY KEY,
  kind        TEXT NOT NULL,
  name        TEXT NOT NULL,
  value       TEXT NOT NULL,
  evidence    TEXT NOT NULL,
  proposed_ms INTEGER NOT NULL,
  asked_ms    INTEGER,
  resolved    TEXT
);
CREATE INDEX IF NOT EXISTS agent_memory_pending_open
  ON agent_memory_pending(resolved, proposed_ms);

-- 叙事层：她记住的片段/印象，带时间。**不再用 companion 的 memory_cards**
-- （那张表绑着 topic/eligible/grant/预算 一整套语义，而 companion 正在被删）。
CREATE TABLE IF NOT EXISTS agent_narrative (
  id         TEXT PRIMARY KEY,
  kind       TEXT NOT NULL,              -- episode / impression / fact（叙事口吻）
  text       TEXT NOT NULL,
  collection TEXT NOT NULL DEFAULT 'about_you',  -- about_you（共享）/ our_story（私有）
  created_ms INTEGER NOT NULL,
  deleted    INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS agent_narrative_recent ON agent_narrative(deleted, created_ms DESC);

-- 记忆库自己的元数据（去重密钥就在这里）。
-- 以前这个密钥在 `today_meta`：记忆搬库后 `_digest()` 读不到它 → docId/pendingId 每次抛错
-- → 文档层写不进去，而错误被上层吞成"写入失败"。
CREATE TABLE IF NOT EXISTS agent_memory_meta (
  key   TEXT PRIMARY KEY,
  value BLOB NOT NULL
);
''';

/// 打开（并按需建表）记忆库。同一个文件由 App 进程独占使用。
///
/// **不要动 journal_mode**：这个文件同时被 companion 的 Kotlin 侧打开，
/// 抢着改模式会打出一条 `database is locked` 的冲突（真机见过）。
Future<Database> openAgentMemoryDb() async {
  final support = await getApplicationSupportDirectory();
  final dir = Directory('${support.path}/companion');
  dir.createSync(recursive: true);
  final path = '${dir.path}/memory.sqlite';
  final db = sqlite3.open(path);
  // 这个文件同时被 companion 的 Kotlin 侧打开。默认的 rollback journal（delete 模式）下，
  // 任何一个读事务都会把写者挡在 `database is locked` 上（真机现象：accept 之后 pending
  // 变 accepted、文档层却空着）。WAL 允许"一写多读"并存。
  //
  // 模式是**持久化在文件里**的：成功切一次就永久生效；切换需要短暂独占，可能被占着，
  // 所以试几次、失败也不致命（下次启动再来）。
  db.execute('PRAGMA busy_timeout = 5000');
  for (var attempt = 0; attempt < 3; attempt++) {
    try {
      final mode = db.select('PRAGMA journal_mode = WAL');
      final value = mode.isEmpty ? '' : '${mode.first.values.first}'.toLowerCase();
      if (value == 'wal') {
        debugPrint('[memory] journal_mode=wal');
        break;
      }
    } on Object catch (error) {
      debugPrint('[memory] journal_mode switch attempt ${attempt + 1} failed: $error');
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }
  db.execute(agentMemorySchema);
  debugPrint('[memory] agent_memory_* ready at $path');
  return db;
}

/// 把旧 `today_memory_*` 的行搬到 `agent_memory_*`（幂等：按主键 INSERT OR IGNORE）。
///
/// 旧库可能不存在、也可能没有这三张表（更早的版本）——都当作"没有要搬的"。
int migrateLegacyMemory(Database from, Database to) {
  var moved = 0;
  bool has(String table) => from
      .select("SELECT name FROM sqlite_master WHERE type='table' AND name=?", [table])
      .isNotEmpty;
  if (!has('today_memory_doc')) return moved;

  final docs = from.select('SELECT * FROM today_memory_doc');
  for (final row in docs) {
    to.execute(
      'INSERT OR IGNORE INTO agent_memory_doc '
      '(id, kind, name, value, confidence, source, source_ref, first_seen_ms, updated_ms, expires_ms, deleted) '
      'VALUES (?,?,?,?,?,?,?,?,?,?,?)',
      [
        row['id'], row['kind'], row['name'], row['value'], row['confidence'],
        row['source'], row['source_ref'], row['first_seen_ms'], row['updated_ms'],
        row['expires_ms'], row['deleted'],
      ],
    );
    moved++;
  }

  if (has('today_memory_index')) {
    for (final row in from.select('SELECT * FROM today_memory_index')) {
      to.execute(
        'INSERT OR IGNORE INTO agent_memory_index (id, doc_id, term, weight, last_seen_ms) VALUES (?,?,?,?,?)',
        [row['id'], row['doc_id'], row['term'], row['weight'], row['last_seen_ms']],
      );
    }
  }

  if (has('today_memory_pending')) {
    for (final row in from.select('SELECT * FROM today_memory_pending')) {
      to.execute(
        'INSERT OR IGNORE INTO agent_memory_pending '
        '(id, kind, name, value, evidence, proposed_ms, asked_ms, resolved) VALUES (?,?,?,?,?,?,?,?)',
        [row['id'], row['kind'], row['name'], row['value'], row['evidence'],
         row['proposed_ms'], row['asked_ms'], row['resolved']],
      );
    }
  }
  return moved;
}
