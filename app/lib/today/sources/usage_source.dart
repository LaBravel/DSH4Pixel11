// app/lib/today/sources/usage_source.dart
//
// 使用统计面（`usage.range`）。窄接口 + 独立 Fake。
//
// 对应文档：design/06-today-channel-protocol.md §`usage.range`；
//   Kotlin README §`usage.range`（queryEvents 配对、50 条上限、null ≠ []）
//
// 依赖权限：`PACKAGE_USAGE_STATS`（AppOps 特殊权限，用户手动开）。
// 失败返回：[TodayReply]；**永不抛异常**。`null` → degraded，`[]` → ok 空集。

import 'today_values.dart';

abstract interface class UsageSource {
  /// `usage.range {fromMs,toMs}`；`null`（没权限）→ degraded，`[]` → ok 空集。
  Future<TodayReply<List<TodayUsageRow>>> usageRange({required int fromMs, required int toMs});
}

/// 只实现 [UsageSource] 的假实现。
class FakeUsageSource implements UsageSource {
  FakeUsageSource({this.rows, this.channelAbsent = false});

  /// null = 没权限（degraded）；[] = 确实没有；有值 = 正常数据。
  List<TodayUsageRow>? rows;
  bool channelAbsent;

  /// 被真正调用了几次（冷却测试用：冷却中应该一次都不调）。
  int calls = 0;

  @override
  Future<TodayReply<List<TodayUsageRow>>> usageRange({required int fromMs, required int toMs}) async {
    calls++;
    if (channelAbsent) return const TodayReply.degraded(TodayErr.channelAbsent, '插件没注册');
    final value = rows;
    if (value == null) {
      return const TodayReply.degraded(TodayErr.usagePermission, '没有「使用情况访问」权限');
    }
    return TodayReply.ok(List<TodayUsageRow>.unmodifiable(value));
  }
}
