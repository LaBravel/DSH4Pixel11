// app/lib/today/sources/today_source.dart
//
// `TodaySource` = **组合**，不是把 19 个方法平铺一遍。
//
// ```dart
// final source = TodaySource(device: channel, usage: channel, health: channel,
//                            notice: channel, location: channel, alarm: channel,
//                            permissions: channel);
// await source.device.deviceBattery();     // 设备面
// await source.notice.notificationDnd();   // 通知面
// ```
//
// 对应文档：design/06-today-channel-protocol.md + Kotlin 侧 today/README.md
//
// 加新能力时**不要**动这个类：新增一个 `xxx_source.dart`（或复用已有的源），
// 在 `TodaySource` 上加一个字段即可 —— 现有字段与签名一个字都不用改。
//
// 依赖权限：见各子源。
// 失败返回：各子源自己保证"永不抛异常"；本文件只是把它们装在一起。

import 'alarm_source.dart';
import 'device_source.dart';
import 'health_source.dart';
import 'location_source.dart';
import 'notice_source.dart';
import 'permissions_source.dart';
import 'today_values.dart';
import 'travel_source.dart';
import 'usage_source.dart';

export 'alarm_source.dart';
export 'device_model.dart';
export 'device_source.dart';
export 'health_source.dart';
export 'location_source.dart';
export 'notice_source.dart';
export 'permissions_source.dart';
export 'today_values.dart';
export 'travel_source.dart';
export 'usage_source.dart';

/// 平台面的组合根。
///
/// 每个字段都是窄接口；调用方只依赖自己需要的那一面（测试也只需要实现那一面）。
class TodaySource {
  TodaySource({
    DeviceSource? device,
    UsageSource? usage,
    HealthSource? health,
    NoticeSource? notice,
    LocationSource? location,
    AlarmSource? alarm,
    TravelSource? travel,
    TodayPermissionsSource? permissions,
    bool channelAbsent = false,
  }) : device = device ?? FakeDeviceSource(channelAbsent: channelAbsent),
       usage = usage ?? FakeUsageSource(channelAbsent: channelAbsent),
       health = health ?? FakeHealthSource(channelAbsent: channelAbsent),
       notice = notice ?? FakeNoticeSource(channelAbsent: channelAbsent),
       location = location ?? FakeLocationSource(channelAbsent: channelAbsent),
       alarm = alarm ?? FakeAlarmSource(channelAbsent: channelAbsent),
       travel = travel ?? FakeTravelSource(channelAbsent: channelAbsent),
       permissions = permissions ?? FakePermissionSource(channelAbsent: channelAbsent);

  final DeviceSource device;
  final UsageSource usage;
  final HealthSource health;
  final NoticeSource notice;
  final LocationSource location;
  final AlarmSource alarm;

  /// 行程：短信 + 通知两条来源（见 travel_source.dart）。
  final TravelSource travel;
  final TodayPermissionsSource permissions;

  /// 三条固定 channel id（进 `today_signal.channel` 与 `today_channel_health.channel`）。
  static const usageChannel = 'usage.system-api';
  static const noticeChannel = 'notice.listener';
  static const healthChannel = 'health.connect';

  /// 行程的 channel id：`travel.sms`（短信）与 `travel.notice`（通知）分开记，
  /// 这样早报的 provenance 能说清"这条行程是短信认出来的还是通知认出来的"。
  static const travelSmsChannel = 'travel.sms';
  static const travelNoticeChannel = 'travel.notice';
}

/// 假平台：测试与 demo 用，纯 Dart、无插件、无真机。
///
/// 保留 P1/P2 时代的构造参数（`usage` / `health` / `notices` / `location` / `channelAbsent`），
/// 这样已有测试不用改一行；内部把它们装配成对应的子 Fake。
/// 需要更细的控制就直接构造 [TodaySource] 并传子 Fake。
class FakeTodaySource extends TodaySource {
  FakeTodaySource({
    TodayPermissions permissions = const TodayPermissions(usage: true, notification: true, health: true, healthSdk: 3),
    List<TodayUsageRow>? usage,
    TodayHealthDay? health,
    TodayNoticeBatch? notices,
    TodayLocation? location,
    FakeDeviceSource? device,
    this.nowMs,
    bool channelAbsent = false,
  }) : super(
         device: device ?? FakeDeviceSource(channelAbsent: channelAbsent),
         usage: FakeUsageSource(rows: usage, channelAbsent: channelAbsent),
         health: FakeHealthSource(day: health, channelAbsent: channelAbsent),
         notice: FakeNoticeSource(batch: notices, channelAbsent: channelAbsent),
         location: FakeLocationSource(fix: location, channelAbsent: channelAbsent),
         alarm: FakeAlarmSource(channelAbsent: channelAbsent),
         travel: FakeTravelSource(channelAbsent: channelAbsent),
         permissions: FakePermissionSource(permissions: permissions, channelAbsent: channelAbsent),
       );

  /// 固定"现在"，让测试输出可复现；null 用真时钟。
  final int? nowMs;

  int clock() => nowMs ?? DateTime.now().millisecondsSinceEpoch;
}
