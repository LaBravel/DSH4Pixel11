// app/lib/today/collectors/health_collector.dart
//
// 采集器 2/3：健康数据日聚合 → `health.daily` 信号。
//
// 对应文档：
//   design/06-today-channel-protocol.md §`health.range`（null 与 0 必须能区分）
//   design/03-arch.md §3.2 Channel `health.connect`（三轴 0.80/0.85/0.10）
//                    §3.4 降级链 `health.daily: health.connect → ✋ 无有效退路 → 放弃并上报`
//                    §4 Signal  一天一条 Signal，payload 带 date
//
// 依赖通道方法：`health.range {fromMs,toMs}`。
// 依赖权限：`android.permission.health.READ_STEPS` / `READ_SLEEP` / `READ_HEART_RATE` /
//   `READ_EXERCISE`；或 Health Connect 的 sdkStatus 不可用。
//   两者都返回 `null` → degraded（code=TODAY_ERR_HEALTH_PERMISSION / _UNAVAILABLE）。
//   按 arch §3.4，Health Connect 是 app-uid 系统 API 面，**没有第二档**：缺权限只上报，
//   不换通道、不写 0 行。
//
// 失败返回：全部走 [TodayCollectOutcome]，不抛异常。
//
// 幂等：窗口=本地自然日，去重桶=日期 → 一天一条，重复采集只覆盖。
// 指标为 null 时 payload 里就写 null（0 和"没有数据"不能混）。

import '../signal_store.dart';
import '../sources/today_source.dart';

final class HealthCollector {
  HealthCollector(this._source, {int Function()? clock}) : _clock = clock;

  final TodaySource _source;
  final int Function()? _clock;

  static const capability = 'health.daily';
  static const capabilityVersion = 1;
  static const kind = 'health.daily';

  int _now() => _clock?.call() ?? DateTime.now().millisecondsSinceEpoch;

  /// 采"今天"（设备本地自然日）。
  Future<TodayCollectOutcome> collectDay({int? nowMs}) {
    final at = nowMs ?? _now();
    final local = DateTime.fromMillisecondsSinceEpoch(at);
    final dayStart = DateTime(local.year, local.month, local.day).millisecondsSinceEpoch;
    final dayEnd = DateTime(local.year, local.month, local.day + 1).millisecondsSinceEpoch;
    return collectRange(fromMs: dayStart, toMs: dayEnd, nowMs: at);
  }

  Future<TodayCollectOutcome> collectRange({required int fromMs, required int toMs, int? nowMs}) async {
    if (toMs <= fromMs) {
      return const TodayCollectOutcome.degraded(TodayErr.badArgument, detail: 'health.range 的 toMs 必须大于 fromMs');
    }
    final at = nowMs ?? _now();
    final reply = await _source.health.healthRange(fromMs: fromMs, toMs: toMs);
    if (!reply.ok) {
      return TodayCollectOutcome.degraded(reply.code ?? TodayErr.healthReadFailed, detail: reply.message);
    }
    final day = reply.value;
    if (day == null) {
      // 协议要求 null = 拿不到；正常实现都会带 code，兜底按"读失败"降级。
      return const TodayCollectOutcome.degraded(TodayErr.healthReadFailed, detail: '通道返回 null 但没有错误码');
    }
    if (day.isEmpty) {
      // 拿到了，但四个指标都没有记录（比如当天没戴手环）—— 空集 ≠ 没权限。
      return const TodayCollectOutcome.empty(detail: '这段时间 Health Connect 没有指标数据');
    }

    final local = DateTime.fromMillisecondsSinceEpoch(toMs - 1).toLocal();
    final date =
        '${local.year}-${local.month.toString().padLeft(2, '0')}-'
        '${local.day.toString().padLeft(2, '0')}';
    return TodayCollectOutcome.ok([
      TodaySignal(
        ts: at,
        capability: capability,
        capabilityVersion: capabilityVersion,
        channel: TodaySource.healthChannel,
        subjectKind: TodaySubjectKind.device,
        subjectId: 'local-device',
        kind: kind,
        payload: {...day.toJson(), 'date': date, 'fromMs': fromMs, 'toMs': toMs},
        // 自己设备/手环上报，渠道可信；扣一成给"记录缺失"。
        confidence: 0.85,
        ttlMs: _ttlWeek,
        sensitivity: TodaySensitivity.sensitive,
        srcLocator: 'health-connect:aggregate',
        srcKind: 'uri',
        dedupeBucket: 'day:$date',
        windowStartMs: fromMs,
        windowEndMs: toMs,
      ),
    ]);
  }

  static const _ttlWeek = 7 * 24 * 3600 * 1000;
}
