// app/lib/today/sources/health_source.dart
//
// 健康面（`health.range`）。窄接口 + 独立 Fake。
//
// 对应文档：Kotlin README §`health.range`（反射读 Health Connect；整体 null = 不可用）
//   design/06-today-channel-protocol.md §`health.range`
//
// 依赖权限：`androidx.health.READ_*`（Health Connect 授权页里勾）。
// 失败返回：[TodayReply]；**永不抛异常**。整体 null → degraded。
//
// 注意：`steps/sleepMinutes/restingHr/exerciseMinutes` 每个都能是 null（无该指标数据），
// 与"0"必须能区分（06 §L63）。

import 'today_values.dart';

abstract interface class HealthSource {
  /// `health.range {fromMs,toMs}`；`null`（没权限 / SDK 不可用）→ degraded。
  Future<TodayReply<TodayHealthDay>> healthRange({required int fromMs, required int toMs});
}

/// 只实现 [HealthSource] 的假实现。
class FakeHealthSource implements HealthSource {
  FakeHealthSource({this.day, this.channelAbsent = false, this.code = TodayErr.healthPermission});

  /// null = 拿不到（degraded）；对象（可能 isEmpty）= 拿到了。
  TodayHealthDay? day;
  bool channelAbsent;

  /// 降级时用的错误码（默认"没权限"；模拟 SDK 不可用时传 healthUnavailable）。
  String code;

  /// 被真正调用了几次（冷却测试用）。
  int calls = 0;

  @override
  Future<TodayReply<TodayHealthDay>> healthRange({required int fromMs, required int toMs}) async {
    calls++;
    if (channelAbsent) return const TodayReply.degraded(TodayErr.channelAbsent, '插件没注册');
    final value = day;
    if (value == null) return TodayReply.degraded(code, '健康数据拿不到');
    return TodayReply.ok(value);
  }
}
