// app/lib/today/collectors/usage_collector.dart
//
// 采集器 1/3：应用使用统计 → `usage.daily` 信号。
//
// 对应文档：
//   design/06-today-channel-protocol.md §`usage.range`（数据源、50 条上限、null≠空集）
//   design/03-arch.md §3.2 Channel `usage.system-api`（三轴 0.92/0.95/0.05）
//                    §4 Signal  subject=device(本地设备)
//
// 依赖通道方法：`usage.range {fromMs,toMs}`。
// 依赖权限：`PACKAGE_USAGE_STATS`（AppOps 特殊权限，用户在设置里手动开）。
//   缺权限时通道返回 `null` → 本采集器返回 [TodayCollectState.degraded]
//   （code=TODAY_ERR_USAGE_PERMISSION），**不写 0 行**；引导入口是
//   `perm.open {what:"usage"}`（today_channel 的 [TodaySource.openSettings]）。
//
// 失败返回：全部走 [TodayCollectOutcome]，不抛异常。
//
// 幂等：窗口取"本地自然日"，去重桶=日期 → 同一天重复采集得到同一个 id/唯一键，
//   只会覆盖不会堆行（signal_store 的 `INSERT OR REPLACE` + 窗口唯一索引）。

import '../signal_store.dart';
import '../sources/today_source.dart';

final class UsageCollector {
  UsageCollector(this._source, {int Function()? clock}) : _clock = clock;

  final TodaySource _source;
  final int Function()? _clock;

  /// 能力 id（03-arch §2.2 的 `usage.aggregate`）。
  static const capability = 'usage.aggregate';
  static const capabilityVersion = 1;

  /// 进 `today_signal.kind`，也是早报模板的选择依据。
  static const kind = 'usage.daily';

  /// 协议 L48：Kotlin 侧最多返回 50 条；这里再兜一次，防止别的实现不守约。
  static const maxRows = 50;

  /// 单字段截断（arch §4.3 纪律 3：截断在入口做）。
  static const maxLabelChars = 64;
  static const maxPkgChars = 128;

  int _now() => _clock?.call() ?? DateTime.now().millisecondsSinceEpoch;

  /// 采"今天"（设备本地自然日）。这是 P1 默认入口。
  Future<TodayCollectOutcome> collectDay({int? nowMs}) {
    final at = nowMs ?? _now();
    final local = DateTime.fromMillisecondsSinceEpoch(at);
    final dayStart = DateTime(local.year, local.month, local.day).millisecondsSinceEpoch;
    final dayEnd = DateTime(local.year, local.month, local.day + 1).millisecondsSinceEpoch;
    return collectRange(fromMs: dayStart, toMs: dayEnd, nowMs: at);
  }

  /// 采任意区间（P1 之后做"这小时在干嘛"时复用）。
  Future<TodayCollectOutcome> collectRange({required int fromMs, required int toMs, int? nowMs}) async {
    if (toMs <= fromMs) {
      return const TodayCollectOutcome.degraded(TodayErr.badArgument, detail: 'usage.range 的 toMs 必须大于 fromMs');
    }
    final at = nowMs ?? _now();
    final reply = await _source.usage.usageRange(fromMs: fromMs, toMs: toMs);
    if (!reply.ok) {
      // null / 异常 / 无权限：都不写行，只把原因交上去。
      return TodayCollectOutcome.degraded(reply.code ?? TodayErr.usageUnavailable, detail: reply.message);
    }
    final rows = reply.value ?? const <TodayUsageRow>[];
    if (rows.isEmpty) {
      // 拿到了，但这段时间确实没有任何前台使用 —— 空集 ≠ 没有权限。
      return const TodayCollectOutcome.empty(detail: '这段时间没有前台使用记录');
    }

    final capped = rows.length > maxRows ? rows.take(maxRows).toList(growable: false) : rows;
    var totalMs = 0;
    final apps = <Map<String, Object?>>[];
    for (final row in capped) {
      totalMs += row.ms;
      apps.add({
        'pkg': _cut(row.pkg, maxPkgChars),
        'label': _cut(row.label, maxLabelChars),
        'ms': row.ms,
        'launches': row.launches,
      });
    }

    final day = _localDateKey(DateTime.fromMillisecondsSinceEpoch(toMs - 1));
    return TodayCollectOutcome.ok([
      TodaySignal(
        ts: at,
        capability: capability,
        capabilityVersion: capabilityVersion,
        channel: TodaySource.usageChannel,
        subjectKind: TodaySubjectKind.device,
        subjectId: 'local-device',
        kind: kind,
        payload: {'apps': apps, 'totalMs': totalMs, 'appCount': apps.length, 'fromMs': fromMs, 'toMs': toMs},
        // 系统 API 档置信度高，但聚合统计本身有上报延迟，扣一成（与 mod 参考实现一致）。
        confidence: 0.9,
        ttlMs: _ttlWeek,
        sensitivity: TodaySensitivity.personal,
        srcLocator: 'usageStatsManager:queryEvents',
        srcKind: 'uri',
        dedupeBucket: 'day:$day',
        windowStartMs: fromMs,
        windowEndMs: toMs,
      ),
    ]);
  }

  static const _ttlWeek = 7 * 24 * 3600 * 1000;

  static String _cut(String value, int max) => value.length <= max ? value : value.substring(0, max);

  static String _localDateKey(DateTime time) {
    final local = time.toLocal();
    final month = local.month.toString().padLeft(2, '0');
    final day = local.day.toString().padLeft(2, '0');
    return '${local.year}-$month-$day';
  }
}
