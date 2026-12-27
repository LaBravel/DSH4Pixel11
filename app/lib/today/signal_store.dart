// app/lib/today/signal_store.dart
//
// 采集结果的唯一写入者：today_signal 的读写、去重、TTL 清理、通道健康、运行记录。
//
// 对应文档：
//   design/03-arch.md §4.1 Signal（字段与 id 口径）/ §4.2 落库 / §4.3 落库纪律
//                    §3.3 通道健康回写 / §8.4 失败退避
//   mod/schema/signals.sql —— today_signal / today_channel_health / today_run 的列定义
//
// 依赖权限：无。
// 失败返回：**不抛给 UI**。写库失败返回 [WriteReceipt.failure]（带 `TODAY_ERR_*` code），
//   调用方（today_controller）据此把 run 标 degraded。只有 open() 会抛 [TodayDbException]。
//
// 四条纪律（arch §4.3）：
//   1. 单写入口：只有本类的 [write] 能写 today_signal。Kotlin 侧不落库（§9.1）。
//   2. 幂等：`(kind, subject_id, window_start_ms, window_end_ms)` 唯一索引（today_db v2）
//      + `INSERT OR REPLACE` 按 id。同一窗口重复采集 → 行数不变，内容被覆盖。
//   3. 截断在入口做：payload 进库前已按字段上限截断（采集器负责）。
//   4. 可删：按 capability/channel/subject 分组物理删除；审计留在 today_run。
//
// 去重键为什么是 HMAC：arch §4.1 写的是 HMAC(能力 + 主键字段)，且要与
// CompanionNoticeRate.fingerprint 同一套做法。app 已经有 `package:crypto`，所以这里
// **用真 HMAC-SHA256**（mod 参考实现因依赖白名单只有 FNV-1a；两者功能等价，
// 但 app 侧没有理由退让）。密钥是首次建库时随机生成的 32 字节，存在 today_meta，
// 不参与备份导出以外的任何用途。

import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

import 'today_db.dart';

/// 主语类别（03-arch §4.1 的 SubjectKind）。
enum TodaySubjectKind { package, device, person, place, self }

/// 敏感级（03-arch §2.1 Sensitivity）。数值进 `today_signal.sensitivity`，顺序不能改。
enum TodaySensitivity { plain, personal, sensitive, secret }

/// 一条采集结果。**只由采集器构造**，写入由 [TodaySignalStore.write] 完成。
final class TodaySignal {
  const TodaySignal({
    required this.ts,
    required this.capability,
    required this.channel,
    required this.subjectKind,
    required this.subjectId,
    required this.kind,
    required this.payload,
    required this.confidence,
    required this.ttlMs,
    required this.sensitivity,
    required this.srcLocator,
    required this.srcKind,
    required this.dedupeBucket,
    this.capabilityVersion = 1,
    this.tsMono = 0,
    this.srcChannel,
    this.srcFile,
    this.windowStartMs = 0,
    this.windowEndMs = 0,
    this.scenarioId,
    this.runId,
    this.id,
  });

  /// 采集时刻（epoch ms，设备墙钟）。
  final int ts;

  /// 单调时钟 ms；调用方不给就退化成 [ts]（跨改时间去重会更保守）。
  final int tsMono;

  final String capability;
  final int capabilityVersion;

  /// 实际走的通道（'usage.system-api' / 'notice.listener' / 'health.connect'）。
  final String channel;

  final TodaySubjectKind subjectKind;
  final String subjectId;

  /// = 能力 output.kind（'usage.daily' / 'notice.batch' / 'health.daily'）。
  final String kind;

  /// 已截断、可直接 jsonEncode 的结构。
  final Map<String, Object?> payload;

  /// 0..1。
  final double confidence;
  final int ttlMs;
  final TodaySensitivity sensitivity;

  final String srcLocator;
  final String srcKind;
  final String? srcChannel;
  final String? srcFile;

  /// 幂等窗口。聚合类信号填窗口边界；事件类信号留 0（靠 [id] 的摘要去重）。
  final int windowStartMs;
  final int windowEndMs;

  /// 去重桶：能力 + 主键字段（日期/包名/通知摘要…）。**不落库**，只用于算 dedupe_key 与 id。
  final String dedupeBucket;

  final String? scenarioId;
  final String? runId;

  /// 显式 id；为 null 时由 store 按幂等桶派生（同一窗口 → 同一个 id）。
  final String? id;

  int get expiresAtMs => ts + ttlMs;

  bool expiredAt(int nowMs) => nowMs > expiresAtMs;

  TodaySignal copyWith({String? runId, String? scenarioId, String? id}) => TodaySignal(
    ts: ts,
    tsMono: tsMono,
    capability: capability,
    capabilityVersion: capabilityVersion,
    channel: channel,
    subjectKind: subjectKind,
    subjectId: subjectId,
    kind: kind,
    payload: payload,
    confidence: confidence,
    ttlMs: ttlMs,
    sensitivity: sensitivity,
    srcLocator: srcLocator,
    srcKind: srcKind,
    srcChannel: srcChannel,
    srcFile: srcFile,
    windowStartMs: windowStartMs,
    windowEndMs: windowEndMs,
    dedupeBucket: dedupeBucket,
    scenarioId: scenarioId ?? this.scenarioId,
    runId: runId ?? this.runId,
    id: id ?? this.id,
  );
}

/// 一次采集的结局。**降级与"确实没有"必须分开**（协议 §通用约定 1）：
///   · [empty]    通道说拿到了，但这段时间确实没有数据 → 正常完成，0 条信号
///   · [degraded] 通道拿不到（null / 权限缺失 / 插件不在）→ 落一条 degraded 的 run，
///                **不写 0 行**，也不假装成功
///   · [ok]       有信号
enum TodayCollectState { ok, empty, degraded }

/// 采集器返回值：信号 + 结局 + 降级原因。
final class TodayCollectOutcome {
  const TodayCollectOutcome.ok(this.signals, {this.detail}) : state = TodayCollectState.ok, code = null;

  const TodayCollectOutcome.empty({this.detail}) : state = TodayCollectState.empty, signals = const [], code = null;

  const TodayCollectOutcome.degraded(String this.code, {this.detail})
    : state = TodayCollectState.degraded,
      signals = const [];

  final TodayCollectState state;
  final List<TodaySignal> signals;

  /// 降级时的 `TODAY_ERR_*`（进 today_run.error / today_channel_health.last_error）。
  final String? code;
  final String? detail;

  bool get ok => state != TodayCollectState.degraded;
  bool get isEmpty => state == TodayCollectState.empty;

  @override
  String toString() =>
      'TodayCollectOutcome(${state.name}${code == null ? '' : ', $code'}) '
      '${signals.length} signal(s)${detail == null ? '' : ' — $detail'}';
}

final class WriteReceipt {
  const WriteReceipt.ok(this.written) : error = null, detail = null;

  const WriteReceipt.failure(this.error, {this.detail}) : written = 0;

  final int written;
  final String? error;
  final String? detail;

  bool get ok => error == null;

  @override
  String toString() => ok ? 'WriteReceipt.ok($written)' : 'WriteReceipt.failure($error): $detail';
}

/// today_run 的一行（用户能在 signals 页看到"今天跑了什么、为什么失败"）。
final class TodayRunRow {
  const TodayRunRow({
    required this.runId,
    required this.scenarioId,
    required this.trigger,
    required this.startedAt,
    required this.state,
    this.endedAt,
    this.error,
    this.ladderTrace,
  });

  final String runId;
  final String scenarioId;
  final String trigger;
  final int startedAt;
  final int? endedAt;

  /// 'running' | 'ok' | 'degraded' | 'failed' | 'preempted'
  final String state;
  final String? error;
  final String? ladderTrace;

  bool get isDegraded => state == 'degraded';
}

/// 通道健康行（today_channel_health）。
final class TodayChannelHealth {
  const TodayChannelHealth({this.ok = 0, this.failed = 0, this.lastError, this.retireAtMs = 0});

  final int ok;
  final int failed;
  final String? lastError;

  /// > now 时该通道冷却，不参与选路。
  final int retireAtMs;

  bool coolingAt(int nowMs) => retireAtMs > nowMs;
}

/// today_signal / today_run / today_channel_health 的唯一读写口。
final class TodaySignalStore {
  TodaySignalStore._(this._db, this._hmac);

  final Database _db;
  final Hmac _hmac;

  /// 打开（必要时建库 + 迁移 + 生成去重密钥）。
  static TodaySignalStore openAt(String path) => fromDb(TodayDb.openAt(path));

  /// 复用已打开的 [TodayDb]（同一进程只开一次库）。
  static TodaySignalStore fromDb(TodayDb db) {
    final secret = _ensureDedupeSecret(db.db);
    return TodaySignalStore._(db.db, Hmac(sha256, secret));
  }

  /// 测试用内存库。
  static TodaySignalStore openMemory() => openAt(':memory:');

  static const _dedupeSecretKey = 'dedupe_secret';

  static List<int> _ensureDedupeSecret(Database db) {
    final rows = db.select('SELECT value FROM today_meta WHERE key=?', [_dedupeSecretKey]);
    if (rows.isNotEmpty) {
      final value = rows.first['value'];
      if (value is List<int> && value.length >= 16) return value;
      if (value is List) return value.whereType<int>().toList(growable: false);
    }
    final random = Random.secure();
    final secret = List<int>.generate(32, (_) => random.nextInt(256));
    db.execute('INSERT OR REPLACE INTO today_meta(key,value) VALUES (?,?)', [_dedupeSecretKey, secret]);
    return secret;
  }

  // ---------------------------------------------------------------------------
  // 身份：dedupe_key 与 id
  // ---------------------------------------------------------------------------

  /// 去重键 = HMAC-SHA256(secret, capability + '|' + bucket) 的前 32 位十六进制。
  String dedupeKeyOf(String capability, String bucket) =>
      _hmac.convert(utf8.encode('$capability|$bucket')).toString().substring(0, 32);

  /// 行 id = `<窗口末尾或采集时刻>-<去重键前 12 位>`。
  ///
  /// 时间前缀让 id 天然可排序（arch §4.1 的"时间前缀 + 计数器"），摘要后缀让它**幂等**：
  /// 同一窗口重复采集得到同一个 id，`INSERT OR REPLACE` 就不会堆行。
  String idOf(TodaySignal signal) {
    final key = dedupeKeyOf(signal.capability, signal.dedupeBucket);
    final prefix = signal.windowEndMs > 0 ? signal.windowEndMs : signal.ts;
    return '$prefix-${key.substring(0, 12)}';
  }

  // ---------------------------------------------------------------------------
  // 写
  // ---------------------------------------------------------------------------

  static const _insertSql =
      'INSERT OR REPLACE INTO today_signal('
      'id,ts,ts_mono,capability,cap_version,channel,subject_kind,subject_id,kind,payload,'
      'confidence,ttl_ms,sensitivity,src_channel,src_locator,src_kind,src_file,dedupe_key,'
      'scenario_id,run_id,window_start_ms,window_end_ms) '
      'VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)';

  /// 批量写入（单事务）。同一窗口的旧行被覆盖，所以重复采集不会增行。
  Future<WriteReceipt> write(List<TodaySignal> batch) async {
    if (batch.isEmpty) return const WriteReceipt.ok(0);
    // 类型用 sqlite3 的 PreparedStatement（3.x：`Statement` 是不再导出的旧名）。
    PreparedStatement? stmt;
    try {
      _db.execute('BEGIN IMMEDIATE');
      stmt = _db.prepare(_insertSql);
      for (final signal in batch) {
        final id = signal.id ?? idOf(signal);
        stmt.execute([
          id,
          signal.ts,
          signal.tsMono == 0 ? signal.ts : signal.tsMono,
          signal.capability,
          signal.capabilityVersion,
          signal.channel,
          signal.subjectKind.name,
          signal.subjectId,
          signal.kind,
          jsonEncode(signal.payload),
          signal.confidence.clamp(0.0, 1.0),
          signal.ttlMs,
          signal.sensitivity.index,
          signal.srcChannel ?? signal.channel,
          signal.srcLocator,
          signal.srcKind,
          signal.srcFile,
          dedupeKeyOf(signal.capability, signal.dedupeBucket),
          signal.scenarioId,
          signal.runId,
          signal.windowStartMs,
          signal.windowEndMs,
        ]);
      }
      stmt.close();
      stmt = null;
      _db.execute('COMMIT');
      return WriteReceipt.ok(batch.length);
    } catch (error) {
      try {
        _db.execute('ROLLBACK');
      } catch (_) {
        // 事务可能已经因为致命错误回滚过了；这里只保证不掩盖原始错误。
      }
      return WriteReceipt.failure(TodayErrWrite.writeFailed, detail: 'write: $error');
    } finally {
      stmt?.close();
    }
  }

  // ---------------------------------------------------------------------------
  // 查
  // ---------------------------------------------------------------------------

  /// 按 kind / capability / subject / 时间窗查回。null 参数 = 不过滤。
  ///
  /// **TTL 过滤默认开启**（arch §4.3：「过期信号不参与聚合」）：`ts + ttl_ms >= now`。
  /// 不加这一条的话，10 分钟前采集的通知（TTL 1h）和一周前的使用统计都会混进早报，
  /// 那是**数据错误**，不是"少了个开关"。
  ///
  /// 需要看历史（signals 页的"全部记录"、审计）时显式传 `freshOnly: false`；
  /// 物理删除由 [purge] 按保留期负责（7/30 天）。
  Future<List<TodaySignal>> query({
    String? kind,
    String? capability,
    String? subjectId,
    int? fromMs,
    int? toMs,
    int limit = 200,
    bool freshOnly = true,
    int? nowMs,
  }) async {
    final where = <String>[];
    final args = <Object?>[];
    if (freshOnly) {
      where.add('ts + ttl_ms >= ?');
      args.add(nowMs ?? DateTime.now().millisecondsSinceEpoch);
    }
    if (kind != null) {
      where.add('kind=?');
      args.add(kind);
    }
    if (capability != null) {
      where.add('capability=?');
      args.add(capability);
    }
    if (subjectId != null) {
      where.add('subject_id=?');
      args.add(subjectId);
    }
    if (fromMs != null) {
      where.add('ts>=?');
      args.add(fromMs);
    }
    if (toMs != null) {
      where.add('ts<?');
      args.add(toMs);
    }
    args.add(limit.clamp(1, 2000));
    final sql =
        'SELECT * FROM today_signal${where.isEmpty ? '' : ' WHERE ${where.join(' AND ')}'}'
        ' ORDER BY ts DESC LIMIT ?';
    return [for (final row in _db.select(sql, args)) _signalOf(row)];
  }

  /// 行数（测试与 signals 页的"共 N 条"）。可按 kind 过滤。
  ///
  /// `freshOnly: false`（默认）= 库里所有行，含已过 TTL 的；
  /// `freshOnly: true` = 与 [query] 同一口径（`ts + ttl_ms >= now`）。
  /// 今日页的"信号总数 42 条（过期 3 条）"= `count(false) - count(true)`。
  int count({String? kind, bool freshOnly = false, int? nowMs}) {
    final where = <String>[];
    final args = <Object?>[];
    if (freshOnly) {
      where.add('ts + ttl_ms >= ?');
      args.add(nowMs ?? DateTime.now().millisecondsSinceEpoch);
    }
    if (kind != null) {
      where.add('kind=?');
      args.add(kind);
    }
    final sql = 'SELECT COUNT(*) AS n FROM today_signal${where.isEmpty ? '' : ' WHERE ${where.join(' AND ')}'}';
    return _db.select(sql, args).first['n'] as int;
  }

  /// 最近一次采集的 `atMs`（今日页显示"上次采集时间"）；没有采集记录返回 null。
  int? lastRunAtMs() {
    final rows = _db.select("SELECT MAX(started_at) AS t FROM today_run WHERE scenario_id=? AND state<>'requested'", [
      fieldScenarioId,
    ]);
    final value = rows.isEmpty ? null : rows.first['t'];
    return value is int ? value : null;
  }

  /// 最早一条信号的采集时刻（今日页的"记忆起点"）；库空返回 null。
  int? earliestTs() {
    final rows = _db.select('SELECT MIN(ts) AS t FROM today_signal');
    final value = rows.isEmpty ? null : rows.first['t'];
    return value is int ? value : null;
  }

  // ---------------------------------------------------------------------------
  // 清理
  // ---------------------------------------------------------------------------

  /// TTL 清理：sensitive/secret 留 7 天，plain/personal 留 30 天（arch §4.3 纪律 4）。
  Future<int> purge(int nowMs) async {
    const day = 24 * 3600 * 1000;
    _db.execute('DELETE FROM today_signal WHERE sensitivity>=? AND ts<?', [
      TodaySensitivity.sensitive.index,
      nowMs - 7 * day,
    ]);
    final sensitive = _db.updatedRows;
    _db.execute('DELETE FROM today_signal WHERE sensitivity<? AND ts<?', [
      TodaySensitivity.sensitive.index,
      nowMs - 30 * day,
    ]);
    return sensitive + _db.updatedRows;
  }

  /// 按条件物理删除（signals 页的"删掉这类数据"）。不带条件时清空表。
  Future<int> delete({String? kind, String? capability, String? channel, String? subjectId}) async {
    final where = <String>[];
    final args = <Object?>[];
    void add(String column, Object? value) {
      if (value == null) return;
      where.add('$column=?');
      args.add(value);
    }

    add('kind', kind);
    add('capability', capability);
    add('channel', channel);
    add('subject_id', subjectId);
    if (where.isEmpty) {
      _db.execute('DELETE FROM today_signal');
    } else {
      _db.execute('DELETE FROM today_signal WHERE ${where.join(' AND ')}', args);
    }
    return _db.updatedRows;
  }

  // ---------------------------------------------------------------------------
  // 通道健康（§3.3）
  // ---------------------------------------------------------------------------

  /// 记一次通道结果：成功清冷却，失败按 2 分钟退避（§8.4 第一档）。
  Future<void> recordHealth(String channel, {required bool ok, required int nowMs, String? error}) async {
    try {
      _db.execute(
        'INSERT INTO today_channel_health(channel,ok,failed,last_error,retire_at_ms) VALUES (?,?,?,?,?)'
        ' ON CONFLICT(channel) DO UPDATE SET'
        '   ok=ok+excluded.ok, failed=failed+excluded.failed,'
        '   last_error=excluded.last_error, retire_at_ms=excluded.retire_at_ms',
        [channel, ok ? 1 : 0, ok ? 0 : 1, ok ? null : error, ok ? 0 : nowMs + 2 * 60 * 1000],
      );
    } catch (_) {
      // 健康记账失败不该影响采集本身；下一次 run 会覆盖。
    }
  }

  Map<String, TodayChannelHealth> healthSnapshot() => {
    for (final row in _db.select('SELECT channel,ok,failed,last_error,retire_at_ms FROM today_channel_health'))
      row['channel'] as String: TodayChannelHealth(
        ok: row['ok'] as int,
        failed: row['failed'] as int,
        lastError: row['last_error'] as String?,
        retireAtMs: row['retire_at_ms'] as int,
      ),
  };

  // ---------------------------------------------------------------------------
  // 运行记录（today_run）：degraded 就落在这里，而不是伪造 0 行信号
  // ---------------------------------------------------------------------------

  /// 开一次采集。`scenarioId` 在 P1 阶段固定为 'today.daily'（06 文档的 P1 采集器）。
  String startRun({required int startedAtMs, String scenarioId = fieldScenarioId, String trigger = 'manual'}) {
    final runId = 'run-$startedAtMs-${_runCounter++}';
    _db.execute('INSERT OR REPLACE INTO today_run(run_id,scenario_id,trigger,started_at,state) VALUES (?,?,?,?,?)', [
      runId,
      scenarioId,
      trigger,
      startedAtMs,
      'running',
    ]);
    return runId;
  }

  /// 收尾。`state` ∈ ok | degraded | failed | preempted；`error` 存第一个降级 code。
  void finishRun(String runId, {required int endedAtMs, required String state, String? error, String? trace}) {
    _db.execute('UPDATE today_run SET ended_at=?, state=?, error=?, ladder_trace=? WHERE run_id=?', [
      endedAtMs,
      state,
      error,
      trace,
      runId,
    ]);
  }

  List<TodayRunRow> recentRuns({int limit = 20}) => [
    for (final row in _db.select('SELECT * FROM today_run ORDER BY started_at DESC LIMIT ?', [limit.clamp(1, 200)]))
      TodayRunRow(
        runId: row['run_id'] as String,
        scenarioId: row['scenario_id'] as String,
        trigger: row['trigger'] as String,
        startedAt: row['started_at'] as int,
        endedAt: row['ended_at'] as int?,
        state: row['state'] as String,
        error: row['error'] as String?,
        ladderTrace: row['ladder_trace'] as String?,
      ),
  ];

  void close() => _db.close();

  /// 同一个 `today.sqlite` 的连接，给 `MemoryStore.of(...)` 用。
  ///
  /// 为什么是"借句柄"而不是另开一个连接：这张库的写者纪律是**一个连接、一个写者**
  /// （见 today_controller 顶部）。记忆层要读写的是同一张库里的
  /// `today_memory_*` 三张表，用同一个连接既不会加第二个写者，也不会引入跨连接锁。
  Database get database => _db;

  // ---------------------------------------------------------------------------
  // 早报 mark（07 §四 catch-up 的幂等凭据）
  //
  // 用 today_run 而不是新表：它本来就是"今天跑了什么"的审计表，加一种 state 即可，
  // 不新增表（v2 已在真机跑，改表结构等于改历史）。
  // ---------------------------------------------------------------------------

  /// 早报这一动作用的 scenario_id。
  static const briefScenarioId = 'today.brief';

  /// "今天已经发过早报 prompt"的 state 值。
  static const briefRequestedState = 'requested';

  /// 本地日 [fromMs, toMs) 内是否已有早报记录。
  bool hasBriefRequested({required int fromMs, required int toMs}) {
    final rows = _db.select(
      'SELECT 1 FROM today_run WHERE scenario_id=? AND state=? AND started_at>=? AND started_at<? LIMIT 1',
      [briefScenarioId, briefRequestedState, fromMs, toMs],
    );
    return rows.isNotEmpty;
  }

  /// 记一条"早报已请求"。**必须在发 prompt 之前调用**（07 §四：先写后发，
  /// 否则 App 在两步之间被杀，下次启动会再发一份，用户收到两份早报）。
  String recordBriefRequested({required int atMs, int promptChars = 0, String trigger = 'catch_up'}) {
    final runId = startRun(startedAtMs: atMs, scenarioId: briefScenarioId, trigger: trigger);
    finishRun(runId, endedAtMs: atMs, state: briefRequestedState, trace: 'promptChars=$promptChars');
    return runId;
  }

  /// 撤掉一条"早报已请求"的 mark（**只在 prompt 明确没发出去时用**）。
  ///
  /// `recordBriefRequested` 是"先写后发"：写完 mark 再发 prompt，这样 App 在两步之间被杀
  /// 也不会重复发。代价是"发失败"时 mark 已经存在 —— 今天这一份就永远不补了。
  /// 真机踩到过：prompt 抛错，日志 `TODAY_ERR_BRIEF_PROMPT_FAILED`，之后每次 tick 都
  /// `alreadyToday`，用户当天一条早报都没有。
  ///
  /// 所以"发送明确失败"这一支要把 mark 撤掉（有明确的失败 = 确认没送达）；
  /// 而"进程被杀"那一支撤不了、也不该撤（可能已经送达），宁可少一份不多一份。
  void clearBriefRequested(String runId) {
    _db.execute('DELETE FROM today_run WHERE run_id=? AND scenario_id=?', [runId, briefScenarioId]);
  }

  // ---- 通用 meta ----------------------------------------------------------  //
  // `today_meta` 是这张库自己的 KV 表（去重密钥就存这里）。早报要跨启动记住两件事：
  // 发给哪个会话（避免每次新建）、Host 上有没有那条 cron（有就不要再由 App 兜底触发）。
  // 只加这两个入口，不做通用仓储 —— 谁要别的键再说。

  /// 读一个 meta 值；没有就 null。
  String? meta(String key) {
    final rows = _db.select('SELECT value FROM today_meta WHERE key=? LIMIT 1', [key]);
    if (rows.isEmpty) return null;
    return rows.first['value'] as String?;
  }

  /// 写/删一个 meta 值（`value == null` 即删除）。
  void setMeta(String key, String? value) {
    if (value == null) {
      _db.execute('DELETE FROM today_meta WHERE key=?', [key]);
      return;
    }
    _db.execute('INSERT OR REPLACE INTO today_meta(key,value) VALUES (?,?)', [key, value]);
  }

  // ---------------------------------------------------------------------------

  static int _runCounter = 0;

  /// P1 阶段唯一的场景 id（06 文档：P1 采集器不做场景编排）。
  static const fieldScenarioId = 'today.daily';

  static TodaySignal _signalOf(Row row) {
    final payload = row['payload'] as String;
    final decoded = jsonDecode(payload);
    return TodaySignal(
      id: row['id'] as String,
      ts: row['ts'] as int,
      tsMono: row['ts_mono'] as int,
      capability: row['capability'] as String,
      capabilityVersion: row['cap_version'] as int,
      channel: row['channel'] as String,
      subjectKind: TodaySubjectKind.values.byName(row['subject_kind'] as String),
      subjectId: row['subject_id'] as String,
      kind: row['kind'] as String,
      payload: decoded is Map ? {for (final e in decoded.entries) '${e.key}': e.value} : const {},
      confidence: (row['confidence'] as num).toDouble(),
      ttlMs: row['ttl_ms'] as int,
      sensitivity: TodaySensitivity.values[row['sensitivity'] as int],
      srcChannel: row['src_channel'] as String,
      srcLocator: row['src_locator'] as String,
      srcKind: row['src_kind'] as String,
      srcFile: row['src_file'] as String?,
      dedupeBucket: row['dedupe_key'] as String,
      windowStartMs: row['window_start_ms'] as int? ?? 0,
      windowEndMs: row['window_end_ms'] as int? ?? 0,
      scenarioId: row['scenario_id'] as String?,
      runId: row['run_id'] as String?,
    );
  }
}

/// 写库失败的稳定 code（`TODAY_ERR_*` 口径；不进 Kotlin 常量表，因为只有 Dart 侧产生）。
abstract final class TodayErrWrite {
  /// 磁盘满 / 约束冲突 / WAL 锁：可上报的失败，不是崩溃。
  static const writeFailed = 'TODAY_ERR_WRITE_FAILED';
}
