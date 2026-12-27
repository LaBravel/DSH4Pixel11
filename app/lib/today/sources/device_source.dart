// app/lib/today/sources/device_source.dart
//
// `device.*`（13 个）：12 个拉取 + 1 条事件流。返回形状在 `device_model.dart`。
//
// 对应文档：`app/android/.../today/README.md` §「`device.*`（13 个）」
//
// 为什么按命名空间拆窄接口（`DeviceSource` / `UsageSource` / …，`TodaySource` 只组合）：
//   19 个方法堆在一个接口里，任何新能力都要改 `TodaySource` + 它的 Fake + 所有测试桩；
//   拆开之后加 `media.*` 只需要新增一个 `MediaSource`，已有签名一个字都不用动。
//
// 依赖权限：这 13 个都免危险权限（`network_state` 的 `ACCESS_NETWORK_STATE` 是 normal 级）。
// 失败返回：[TodayReply]；插件缺失/畸形值都是 degraded，**永不抛异常**。

import 'device_model.dart';
import 'today_values.dart';

abstract interface class DeviceSource {
  /// 事件通道名（`EventChannel('dsh/today/events')`）。
  static const eventsChannel = 'dsh/today/events';

  /// `device.battery`；`pct` 为 null 表示拿不到（**不是** 0%，也不是 -1）。
  Future<TodayReply<TodayBattery>> deviceBattery();

  Future<TodayReply<TodayScreenState>> deviceScreenOn();

  Future<TodayReply<TodayLocale>> deviceLocale();

  Future<TodayReply<TodayManufacturer>> deviceManufacturer();

  Future<TodayReply<TodayFontScale>> deviceFontScale();

  Future<TodayReply<TodayVolume>> deviceVolume();

  Future<TodayReply<TodayRingerMode>> deviceRingerMode();

  Future<TodayReply<TodayNetworkState>> deviceNetworkState();

  Future<TodayReply<TodayHeadphones>> deviceHeadphones();

  Future<TodayReply<TodayVibrate>> deviceVibrate();

  /// 某项为 null 可能只是"没有默认组件"（国产 ROM 上 browser 很常见），不代表读取失败。
  Future<TodayReply<TodayDefaultApps>> deviceDefaultApps();

  /// 11 项聚合。子键名 = 方法名去掉 `device.` 前缀。
  Future<TodayReply<TodayDeviceInfo>> deviceInfo();

  /// 只是**能力声明**（`{supported, channel, note}`）；事件本身走 [deviceUpdates]。
  Future<TodayReply<TodayInfoUpdateCapability>> deviceInfoUpdateCapability();

  /// 主动上报（`EventChannel('dsh/today/events')`）。
  ///
  /// **订阅生命周期归调用方**：Kotlin `onListen` 才注册 receiver，`onCancel` 立刻注销。
  /// 所以必须像这样收尾，否则那个 receiver 会一直活着（会真实耗电）：
  /// ```dart
  /// StreamSubscription<TodayDeviceUpdate>? _sub;          // State 字段
  /// void initState()  { _sub = source.device.deviceUpdates.listen(_apply); }
  /// void dispose()    { _sub?.cancel(); }                // ← 这就是 native 的 onCancel
  /// ```
  Stream<TodayDeviceUpdate> get deviceUpdates;
}

/// 只实现 [DeviceSource] 的假实现（设备相关测试用 13 行搞定）。
class FakeDeviceSource implements DeviceSource {
  FakeDeviceSource({
    this.battery,
    this.screenOn,
    this.locale,
    this.manufacturer,
    this.fontScale,
    this.volume,
    this.ringerMode,
    this.network,
    this.headphones,
    this.vibrate,
    this.defaultApps,
    this.info,
    this.infoUpdate,
    Stream<TodayDeviceUpdate>? updates,
    this.channelAbsent = false,
  }) : _updates = updates;

  TodayBattery? battery;
  TodayScreenState? screenOn;
  TodayLocale? locale;
  TodayManufacturer? manufacturer;
  TodayFontScale? fontScale;
  TodayVolume? volume;
  TodayRingerMode? ringerMode;
  TodayNetworkState? network;
  TodayHeadphones? headphones;
  TodayVibrate? vibrate;
  TodayDefaultApps? defaultApps;
  TodayDeviceInfo? info;
  TodayInfoUpdateCapability? infoUpdate;

  /// true 时所有方法都按"插件没注册"降级。
  bool channelAbsent;

  Stream<TodayDeviceUpdate>? _updates;

  /// 测试注入推送流（订阅/取消由调用方负责）。
  set updates(Stream<TodayDeviceUpdate>? stream) => _updates = stream;

  @override
  Stream<TodayDeviceUpdate> get deviceUpdates => _updates ?? const Stream<TodayDeviceUpdate>.empty();

  TodayReply<T> _reply<T extends Object>(T? value, String why) => channelAbsent
      ? const TodayReply.degraded(TodayErr.channelAbsent, '插件没注册')
      : value == null
      ? TodayReply.degraded(TodayErr.deviceUnavailable, why)
      : TodayReply.ok(value);

  @override
  Future<TodayReply<TodayBattery>> deviceBattery() async => _reply(battery, '拿不到电量');

  @override
  Future<TodayReply<TodayScreenState>> deviceScreenOn() async => _reply(screenOn, '拿不到屏幕状态');

  @override
  Future<TodayReply<TodayLocale>> deviceLocale() async => _reply(locale, '拿不到语言/时区');

  @override
  Future<TodayReply<TodayManufacturer>> deviceManufacturer() async => _reply(manufacturer, '拿不到厂商信息');

  @override
  Future<TodayReply<TodayFontScale>> deviceFontScale() async => _reply(fontScale, '拿不到字体缩放');

  @override
  Future<TodayReply<TodayVolume>> deviceVolume() async => _reply(volume, '拿不到音量');

  @override
  Future<TodayReply<TodayRingerMode>> deviceRingerMode() async => _reply(ringerMode, '拿不到铃声模式');

  @override
  Future<TodayReply<TodayNetworkState>> deviceNetworkState() async => _reply(network, '拿不到网络状态');

  @override
  Future<TodayReply<TodayHeadphones>> deviceHeadphones() async => _reply(headphones, '拿不到耳机状态');

  @override
  Future<TodayReply<TodayVibrate>> deviceVibrate() async => _reply(vibrate, '拿不到振动能力');

  @override
  Future<TodayReply<TodayDefaultApps>> deviceDefaultApps() async => _reply(defaultApps, '拿不到默认应用');

  @override
  Future<TodayReply<TodayDeviceInfo>> deviceInfo() async => _reply(info, '拿不到设备聚合信息');

  @override
  Future<TodayReply<TodayInfoUpdateCapability>> deviceInfoUpdateCapability() async => _reply(infoUpdate, '拿不到事件通道声明');
}
