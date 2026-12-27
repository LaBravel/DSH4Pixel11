// app/lib/today/today_db.dart
//
// `today.sqlite` 的打开与迁移：建表语句来自 mod/schema/signals.sql（11 张表），
// 迁移版本记录在 SQLite 自己的 `PRAGMA user_version`。
//
// 对应文档：
//   design/03-arch.md §4.2「落库：新库 today.sqlite」/ §9.1「命名纪律（today_ 前缀、
//     不侵入 companion 的 memory.sqlite）」
//   mod/schema/signals.sql —— v1 的 DDL 权威来源
//
// 依赖权限：无。纯本地文件。唯一的外部依赖是 `package:sqlite3`（app 已有的依赖，
//   与 lib/companion/companion_memory.dart 用的是同一个包，**不引入第二个 sqlite 包**）。
//
// 失败返回：打开/迁移失败抛 [TodayDbException]（带 `TODAY_ERR_*` 风格的 code），
//   只在启动期出现一次；调用方（today_controller）把它降级成"今日模块不可用"，
//   不影响 App 其余部分。
//
// 硬约束：**不碰 memory.sqlite**。那个库的 owner 是 CompanionMemoryOwner，
//   第二个写入者会破坏单一所有权（arch §9.1）。本文件只打开 today.sqlite。

import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

/// 期望的 schema 版本。v1 = signals.sql，v2 = 窗口列 + 幂等唯一索引 + meta 表，
/// v3 = 记忆三层（design/08），v4 = 删掉 v1 那套死表（见 [todaySchemaV4Sql]）。
const int todaySchemaVersion = 4;

/// v1：`mod/schema/signals.sql` 的 11 张表，**逐字复制**。
///
/// 只去掉了原文件开头的两行 `PRAGMA journal_mode = WAL;` 与 `PRAGMA user_version = 1;`：
///   · journal_mode 由 [TodayDb._configure] 统一设置（迁移脚本里设会更难排查）
///   · user_version 由 [TodayDb._migrate] 管，嵌在 DDL 里会把版本写死成 1
/// 其余字符（包括注释）与 signals.sql 一致，便于逐行对照。
const String todaySchemaV1Sql = '''
-- today.sqlite v1 —— 来自 mod/schema/signals.sql（逐字复制，去掉两行 PRAGMA）
CREATE TABLE IF NOT EXISTS today_signal (
  id            TEXT PRIMARY KEY,
  ts            INTEGER NOT NULL,
  ts_mono       INTEGER NOT NULL,
  capability    TEXT NOT NULL,
  cap_version   INTEGER NOT NULL,
  channel       TEXT NOT NULL,
  subject_kind  TEXT NOT NULL,
  subject_id    TEXT NOT NULL,
  kind          TEXT NOT NULL,
  payload       TEXT NOT NULL,
  confidence    REAL NOT NULL,
  ttl_ms        INTEGER NOT NULL,
  sensitivity   INTEGER NOT NULL,
  src_channel   TEXT NOT NULL,
  src_locator   TEXT NOT NULL,
  src_kind      TEXT NOT NULL,
  src_file      TEXT,
  dedupe_key    TEXT NOT NULL,
  scenario_id   TEXT,
  run_id        TEXT
);
CREATE INDEX IF NOT EXISTS today_signal_by_ts   ON today_signal(ts DESC);
CREATE INDEX IF NOT EXISTS today_signal_by_cap  ON today_signal(capability, ts DESC);
CREATE INDEX IF NOT EXISTS today_signal_dedupe  ON today_signal(dedupe_key, ts DESC);
CREATE INDEX IF NOT EXISTS today_signal_subject ON today_signal(subject_kind, subject_id, ts DESC);

-- 预留：等 Scenario/仲裁落地后启用，当前无实现者
CREATE TABLE IF NOT EXISTS today_quota_day (
  day   TEXT NOT NULL,
  scope TEXT NOT NULL,
  used  INTEGER NOT NULL,
  PRIMARY KEY (day, scope)
);

-- 预留：等 Scenario/仲裁落地后启用，当前无实现者
CREATE TABLE IF NOT EXISTS today_cooldown (
  key      TEXT PRIMARY KEY,
  until_ms INTEGER NOT NULL
);

-- 预留：等 Scenario/仲裁落地后启用，当前无实现者
CREATE TABLE IF NOT EXISTS today_backoff (
  key       TEXT PRIMARY KEY,
  failures  INTEGER NOT NULL,
  until_ms  INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS today_channel_health (
  channel       TEXT PRIMARY KEY,
  ok            INTEGER NOT NULL,
  failed        INTEGER NOT NULL,
  last_error    TEXT,
  retire_at_ms  INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS today_run (
  run_id      TEXT PRIMARY KEY,
  scenario_id TEXT NOT NULL,
  trigger     TEXT NOT NULL,
  started_at  INTEGER NOT NULL,
  ended_at    INTEGER,
  state       TEXT NOT NULL,
  ladder_trace TEXT,
  error       TEXT,
  tokens      INTEGER
);
CREATE INDEX IF NOT EXISTS today_run_by_time ON today_run(scenario_id, started_at DESC);

-- 预留：等 Scenario/仲裁落地后启用，当前无实现者
CREATE TABLE IF NOT EXISTS today_template_grant (
  template_id  TEXT PRIMARY KEY,
  granted_at   INTEGER NOT NULL,
  expires_at   INTEGER NOT NULL,
  revision     INTEGER NOT NULL
);

-- 下面四张是 v1 的"记忆三层"（03 §5.1 的口径），**v4 已把它们删掉**：
-- P3 按 design/08 另建了 today_memory_* 并验证通过，两套并存会让读代码的人误以为有两套记忆系统。
-- 这里保留 DDL 只是为了"v1 的建库语句保持历史原样"（已安装的库靠迁移路径走）。
CREATE TABLE IF NOT EXISTS today_fact (
  id            TEXT PRIMARY KEY,
  subject_kind  TEXT NOT NULL,
  subject_id    TEXT NOT NULL,
  predicate     TEXT NOT NULL,
  object        TEXT NOT NULL,
  confidence    REAL NOT NULL,
  origin        TEXT NOT NULL,
  decay         TEXT NOT NULL,
  created_at    INTEGER NOT NULL,
  updated_at    INTEGER NOT NULL,
  hits          INTEGER NOT NULL DEFAULT 0,
  source_signal TEXT,
  doc_slug      TEXT,
  archived      INTEGER NOT NULL DEFAULT 0
);
CREATE UNIQUE INDEX IF NOT EXISTS today_fact_uniq
  ON today_fact(subject_kind, subject_id, predicate, object);
CREATE INDEX IF NOT EXISTS today_fact_by_subject
  ON today_fact(subject_kind, subject_id, archived);

CREATE TABLE IF NOT EXISTS today_fact_event (
  seq              INTEGER PRIMARY KEY AUTOINCREMENT,
  fact_id          TEXT NOT NULL,
  at               INTEGER NOT NULL,
  op               TEXT NOT NULL,
  by_source        TEXT NOT NULL,
  confidence_after REAL
);
CREATE INDEX IF NOT EXISTS today_fact_event_by_fact ON today_fact_event(fact_id, at);

CREATE TABLE IF NOT EXISTS today_confirm_queue (
  id        TEXT PRIMARY KEY,
  fact_id   TEXT NOT NULL,
  at        INTEGER NOT NULL,
  batch_key TEXT,
  state     TEXT NOT NULL,
  decided_at INTEGER
);
CREATE INDEX IF NOT EXISTS today_confirm_pending ON today_confirm_queue(state, at);

CREATE TABLE IF NOT EXISTS today_doc (
  slug       TEXT PRIMARY KEY,
  path       TEXT NOT NULL,
  revision   INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  pinned     INTEGER NOT NULL DEFAULT 0,
  fact_count INTEGER NOT NULL DEFAULT 0
);
''';

/// v2（dsh-go 侧新增，signals.sql 文件本身不改）：幂等所需的两列 + 唯一索引 + 小元数据表。
///
/// 为什么加：Lead 的硬要求是"同一窗口重复采集不能产生重复行"，落点是
/// `(kind, subject_id, window_start_ms, window_end_ms)` 唯一约束 + `INSERT OR REPLACE`。
/// v1 的 today_signal 只有 `dedupe_key` 的普通索引，没有窗口列，所以这里补上。
///
/// 为什么索引是**部分索引**（`WHERE window_start_ms > 0`）：
///   · 聚合类信号（usage/health）有窗口 → 参与唯一约束，重复采集只会覆盖
///   · 事件类信号（notice）没有窗口（0/0）→ 它们的幂等靠 [TodaySignal.id]（事件摘要），
///     若也进唯一索引，同一毫秒的两条不同通知会互相覆盖
const String todaySchemaV2Sql = '''
ALTER TABLE today_signal ADD COLUMN window_start_ms INTEGER NOT NULL DEFAULT 0;
ALTER TABLE today_signal ADD COLUMN window_end_ms   INTEGER NOT NULL DEFAULT 0;
CREATE UNIQUE INDEX IF NOT EXISTS today_signal_window
  ON today_signal(kind, subject_id, window_start_ms, window_end_ms)
  WHERE window_start_ms > 0;
CREATE INDEX IF NOT EXISTS today_signal_by_kind_ts ON today_signal(kind, ts DESC);

CREATE TABLE IF NOT EXISTS today_meta (
  key   TEXT PRIMARY KEY,
  value BLOB NOT NULL
);
''';

/// v3：记忆三层（`design/08-p3-memory-layers.md` §三），DDL 照抄 08 文档。
///
/// **读 08 文档时发现的两处需要落地的缺口**（已在 DDL 里补，不影响照抄的那三张表语义）：
///   1. §四 要求文档层能"软关联回到具体会话/确认记录"，但 §三 的 `source` 列已经被
///      `user_stated | confirmed_inference` 占住（枚举语义）。所以**补一列** `source_ref`
///      存 `session-xxxx` / `pending-xxxx`，而不是把会话 id 塞进 `source` —— 否则
///      `WHERE source = 'inferred_direct'` 这条纪律断言会被污染。
///   2. §七.3 要求"推断直写文档层"永远是 0 行。光靠测试守不住（未来谁写一条 SQL 就破），
///      所以给 `source` 加 `CHECK`：数据库自己也拒绝。删掉这一行即回到 08 原文。
const String todaySchemaV3Sql = '''
CREATE TABLE IF NOT EXISTS today_memory_doc (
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
CREATE UNIQUE INDEX IF NOT EXISTS today_memory_doc_key
  ON today_memory_doc(kind, name) WHERE deleted = 0;

CREATE TABLE IF NOT EXISTS today_memory_index (
  id           TEXT PRIMARY KEY,
  doc_id       TEXT REFERENCES today_memory_doc(id) ON DELETE CASCADE,
  term         TEXT NOT NULL,
  weight       REAL NOT NULL,
  last_seen_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS today_memory_index_term ON today_memory_index(term);
CREATE INDEX IF NOT EXISTS today_memory_index_doc ON today_memory_index(doc_id);

CREATE TABLE IF NOT EXISTS today_memory_pending (
  id          TEXT PRIMARY KEY,
  kind        TEXT NOT NULL,
  name        TEXT NOT NULL,
  value       TEXT NOT NULL,
  evidence    TEXT NOT NULL,
  proposed_ms INTEGER NOT NULL,
  asked_ms    INTEGER,
  resolved    TEXT
);
CREATE INDEX IF NOT EXISTS today_memory_pending_open
  ON today_memory_pending(resolved, proposed_ms);
''';

/// v4：删掉 v1 里那套**只有 DDL、零代码**的记忆表（`today_fact` / `today_fact_event` /
/// `today_confirm_queue` / `today_doc`）。
///
/// 为什么删而不是留着：P3 按 `design/08` 另建了 `today_memory_*` 并验证通过；
/// 两套并存只会让下一个读代码的人以为有两套记忆系统（03 §5.1 描述的是被删的这套）。
///
/// **为什么是 v4 迁移，而不是改 v1 的 DDL**：真机上已经有跑过 v1/v2/v3 的库，
/// 改历史 DDL 等于让已安装的库和代码对不上。迁移只做 `DROP TABLE IF EXISTS`，
/// 不碰 `today_signal` / `today_run` / `today_channel_health` / `today_meta` /
/// `today_memory_*` —— **数据一行不丢**，且重复执行幂等。
const String todaySchemaV4Sql = '''
DROP TABLE IF EXISTS today_fact_event;
DROP TABLE IF EXISTS today_confirm_queue;
DROP TABLE IF EXISTS today_fact;
DROP TABLE IF EXISTS today_doc;
''';

/// 打开/迁移 today.sqlite 的失败。带上稳定 code，便于上层区分"打不开"和"迁移失败"。
final class TodayDbException implements Exception {
  TodayDbException(this.code, this.message);

  /// 'TODAY_ERR_DB_OPEN' | 'TODAY_ERR_DB_MIGRATE' | 'TODAY_ERR_DB_VERSION'
  final String code;
  final String message;

  @override
  String toString() => 'TodayDbException($code): $message';
}

/// today.sqlite 的持有者。**全 App 只有一个**（由 today_controller 的 Provider 持有），
/// 与 `CompanionMemoryOwner` 对 memory.sqlite 的单一所有权是同一个纪律。
final class TodayDb {
  TodayDb._(this.db, this.path);

  final Database db;

  /// 实际打开的文件路径；`':memory:'` 表示测试用内存库。
  final String path;

  /// 默认库文件名。目录由调用方决定（App 侧是 `<applicationSupport>/today/`）。
  static const fileName = 'today.sqlite';

  /// 打开（必要时建库/迁移）。`path` 传 `':memory:'` 得到内存库（测试用）。
  static TodayDb openAt(String path) {
    final Database db;
    try {
      if (path != ':memory:') {
        final parent = File(path).parent;
        if (!parent.existsSync()) parent.createSync(recursive: true);
      }
      db = sqlite3.open(path);
    } catch (error) {
      throw TodayDbException('TODAY_ERR_DB_OPEN', '打不开 $path：$error');
    }
    final handle = TodayDb._(db, path);
    try {
      handle._configure();
      handle._migrate();
    } catch (error) {
      db.close();
      if (error is TodayDbException) rethrow;
      throw TodayDbException('TODAY_ERR_DB_MIGRATE', '初始化 $path 失败：$error');
    }
    return handle;
  }

  /// v1 + v2 + v3 + v4 的建表 + 迁移语句串起来跑（测试里要断言"最终表清单"时用得上）。
  static String get fullSchemaSql => '$todaySchemaV1Sql\n$todaySchemaV2Sql\n$todaySchemaV3Sql\n$todaySchemaV4Sql';

  /// wal + busy_timeout：today.sqlite 只有一个写入者（本进程），但后台采集与 UI 查询会
  /// 交错，WAL 让读不阻塞写；busy_timeout 兜住偶发锁竞争。
  void _configure() {
    db.execute('PRAGMA journal_mode = WAL');
    db.execute('PRAGMA synchronous = NORMAL');
    db.execute('PRAGMA busy_timeout = 3000');
    db.execute('PRAGMA foreign_keys = ON');
  }

  /// 按 `user_version` 迁移。只前进，不后退：库比代码新就明确失败，别把新版库降级写坏。
  void _migrate() {
    final current = db.select('PRAGMA user_version').first.values.first as int;
    if (current > todaySchemaVersion) {
      throw TodayDbException(
        'TODAY_ERR_DB_VERSION',
        'today.sqlite 的 schema 版本是 $current，比本 App 支持的 $todaySchemaVersion 新',
      );
    }
    if (current == todaySchemaVersion) return;

    db.execute('BEGIN IMMEDIATE');
    try {
      if (current < 1) {
        db.execute(todaySchemaV1Sql);
      }
      if (current < 2) {
        db.execute(todaySchemaV2Sql);
      }
      if (current < 3) {
        db.execute(todaySchemaV3Sql);
      }
      if (current < 4) {
        db.execute(todaySchemaV4Sql);
      }
      db.execute('PRAGMA user_version = $todaySchemaVersion');
      db.execute('COMMIT');
    } catch (error) {
      db.execute('ROLLBACK');
      throw TodayDbException('TODAY_ERR_DB_MIGRATE', '从 v$current 迁移到 v$todaySchemaVersion 失败：$error');
    }
  }

  /// 库里的 today_* 表名（README 与测试都用它断言"表清单没漂"）。
  List<String> tableNames() => [
    for (final row in db.select(
      "SELECT name FROM sqlite_master WHERE type='table' AND name LIKE 'today_%' ORDER BY name",
    ))
      row['name'] as String,
  ];

  int get schemaVersion => db.select('PRAGMA user_version').first.values.first as int;

  void close() => db.close();
}
