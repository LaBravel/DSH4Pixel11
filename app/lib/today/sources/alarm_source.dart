// app/lib/today/sources/alarm_source.dart
//
// 闹钟面：`alarm.create`（交给系统时钟 App）+ `alarm.nextalarm`（反查下一个闹钟）。
//
// 对应文档：Kotlin README §`alarm.create` / §`alarm.nextalarm`
//
// 依赖权限：`SET_ALARM`（normal 级，`ACTION_SET_ALARM` 的目标 App 检查）。
//   不需要 `SCHEDULE_EXACT_ALARM`：本模块**不自己排** AlarmManager，只把请求交给系统时钟
//   —— 自己排的闹钟在用户闹钟列表里看不见也删不掉，那是隐私问题。
// 失败返回：[TodayReply]；建不成就 degraded(`TODAY_ERR_ALARM_FAILED`)，不抛。

import 'today_values.dart';

/// `alarm.create` 的结果。
final class TodayAlarmCreation {
  const TodayAlarmCreation({required this.created, this.nextAtMs, this.uiShown});

  /// 是否已交给系统时钟 App。
  final bool created;

  /// 下一个闹钟的触发时刻（**反查** `getNextAlarmClock()`，拿不到就是 null）。
  /// Kotlin 侧明确"绝不自己算"：自己算会把用户已设的其它闹钟算错。
  final int? nextAtMs;

  /// 是否弹了系统界面让用户确认（`skipUi=true` 被 ROM 拒绝时会退到 false 重试一次）。
  final bool? uiShown;

  static TodayAlarmCreation? tryFromWire(Object? wire) {
    if (wire is! Map) return null;
    return TodayAlarmCreation(
      created: wire['created'] == true,
      nextAtMs: (wire['nextAtMs'] as num?)?.toInt(),
      uiShown: wire['uiShown'] is bool ? wire['uiShown'] as bool : null,
    );
  }

  Map<String, Object?> toJson() => {'created': created, 'nextAtMs': nextAtMs, 'uiShown': uiShown};
}

/// `alarm.nextalarm` 的结果。
///
/// `label` **恒为 null**：`AlarmClockInfo` 只暴露 triggerTime + creator，
/// 系统没有提供闹钟的 label —— 不猜、不编。
final class TodayNextAlarm {
  const TodayNextAlarm({required this.atMs, this.label, this.packageName});

  final int atMs;
  final String? label;

  /// 由哪个 App 设置的（`creator.creatorPackage`）；有些 ROM 的时钟 App 不设 creator。
  final String? packageName;

  static TodayNextAlarm? tryFromWire(Object? wire) {
    if (wire is! Map) return null;
    final atMs = (wire['atMs'] as num?)?.toInt();
    if (atMs == null || atMs <= 0) return null;
    return TodayNextAlarm(atMs: atMs, label: wire['label'] as String?, packageName: wire['packageName'] as String?);
  }

  Map<String, Object?> toJson() => {'atMs': atMs, 'label': label, 'packageName': packageName};
}

abstract interface class AlarmSource {
  /// `alarm.create {hour, minute, label?, skipUi?}`。
  ///
  /// `skipUi` 缺省 true（Kotlin 侧口径）；被 ROM 拒绝时它会自己用 false 重试一次，
  /// 所以 Dart 侧不需要重试逻辑。
  Future<TodayReply<TodayAlarmCreation>> alarmCreate({
    required int hour,
    required int minute,
    String? label,
    bool skipUi,
  });

  /// `alarm.nextalarm {}`：没有任何闹钟时 Kotlin 返回 null → ok(null 语义) 还是 degraded？
  ///
  /// 约定：**返回 ok 且 `value == null` 视为"当前没有闹钟"**（不是错误）。
  /// 所以这里用 `TodayReply<TodayNextAlarm>`，`ok && !hasValue` = 没有闹钟。
  Future<TodayReply<TodayNextAlarm>> alarmNext();
}

/// 只实现 [AlarmSource] 的假实现。
class FakeAlarmSource implements AlarmSource {
  FakeAlarmSource({this.next, this.creation, this.channelAbsent = false});

  /// null = 当前没有闹钟（**不是**降级）。
  TodayNextAlarm? next;
  TodayAlarmCreation? creation;
  bool channelAbsent;

  /// 记录调用参数（断言 hour/minute 传对了）。
  final List<({int hour, int minute, String? label, bool skipUi})> createRequests = [];

  @override
  Future<TodayReply<TodayAlarmCreation>> alarmCreate({
    required int hour,
    required int minute,
    String? label,
    bool skipUi = true,
  }) async {
    createRequests.add((hour: hour, minute: minute, label: label, skipUi: skipUi));
    if (channelAbsent) return const TodayReply.degraded(TodayErr.channelAbsent, '插件没注册');
    if (hour < 0 || hour > 23 || minute < 0 || minute > 59) {
      return const TodayReply.degraded(TodayErr.badArgument, 'hour/minute 越界');
    }
    final value = creation;
    if (value == null || !value.created) {
      return const TodayReply.degraded(TodayErr.alarmFailed, '没有能处理 ACTION_SET_ALARM 的时钟 App');
    }
    return TodayReply.ok(value);
  }

  @override
  Future<TodayReply<TodayNextAlarm>> alarmNext() async {
    if (channelAbsent) return const TodayReply.degraded(TodayErr.channelAbsent, '插件没注册');
    final value = next;
    // ok + 没有值 = 当前没有闹钟（与"拿不到"不同：那才是 degraded）。
    if (value == null) return const TodayReply<TodayNextAlarm>.empty();
    return TodayReply.ok(value);
  }
}
