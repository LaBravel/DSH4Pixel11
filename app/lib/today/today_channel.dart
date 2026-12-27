// app/lib/today/today_channel.dart
//
// `MethodChannel('dsh/today')` + `EventChannel('dsh/today/events')` 的 Dart 封装：
// 7 个命名空间子接口的**唯一**真实现（`perm.*` / `usage.*` / `health.*` / `notices.*` /
// `location.*` / `device.*` / `alarm.*` / `notification.*`）。
// 这是 today/ 里**唯二** import `package:flutter` 的文件之一（另一个是 today_controller）。
//
// 对应文档：design/06-today-channel-protocol.md + Kotlin 侧 today/README.md（字段逐字对齐）
//
// 依赖权限：无（权限自检在 Kotlin 侧；这里只把"要不要引导用户"递出去）。
// 失败返回：**永不抛给上层**。三种情况都收敛成 degraded：
//   · 插件没注册（MissingPluginException）→ TODAY_ERR_CHANNEL_ABSENT
//   · PlatformException → 原样带出它的 code（TODAY_ERR_*）
//   · 其它异常 → TODAY_ERR_INTERNAL
//
// 一个刻意的宽容：协议文档写裸返回，仓库里 mod/kotlin 旧实现回 `{ok,channel,atMs,data}`
// 信封。`_call` 里那段信封判断**只为旧实现兜底，不是协议的一部分**（注释里也写了）。

import 'package:flutter/services.dart';

import 'sources/today_source.dart';

/// 通道名。与 Kotlin 侧 `TodayChannel.CHANNEL = "dsh/today"` 一致。
const String todayChannelName = 'dsh/today';

/// **事件通道**名。与 Kotlin 侧 `TodayPlugin.EVENTS` 一致。
const String todayEventsChannelName = 'dsh/today/events';

/// 把协议回包拆成 (ok, data, code, message)：既认裸返回，也认 `{ok,data}` 信封。
final class _Raw {
  const _Raw({required this.ok, this.data, this.code, this.message});

  final bool ok;
  final Object? data;
  final String? code;
  final String? message;
}

final class MethodChannelTodaySource
    implements
        TodayPermissionsSource,
        UsageSource,
        HealthSource,
        NoticeSource,
        LocationSource,
        DeviceSource,
        AlarmSource {
  MethodChannelTodaySource({MethodChannel? channel, EventChannel? events})
    : _channel = channel ?? const MethodChannel(todayChannelName),
      _events = events ?? const EventChannel(todayEventsChannelName);

  final MethodChannel _channel;
  final EventChannel _events;

  /// 组装成组合根：调用方用 `source.device.deviceBattery()` 这样按面取用。
  TodaySource toTodaySource() => TodaySource(
    device: this,
    usage: this,
    health: this,
    notice: this,
    location: this,
    alarm: this,
    // 行程：短信 + 通知留存（Kotlin 的 travel.sms / travel.notices）。
    // 不给就会回落成 FakeTravelSource（返回 null），早报里永远显示"缺权限"——
    // 真机踩过一次：两个通道都 degraded(TODAY_ERR_*_PERMISSION)，但权限其实没问题。
    travel: ChannelTravelSource(
      (method, args) async {
        final raw = await _call(method, args);
        return raw.ok ? raw.data : null;
      },
    ),
    permissions: this,
  );

  // ---------------------------------------------------------------------------
  // 调用垫层
  // ---------------------------------------------------------------------------

  /// 与测试共用的调用助手：任何异常都变成 [_Raw]，不往上抛。
  ///
  /// **关于信封分支（下面 `reply['ok'] is bool` 那段）**：协议规定的是**裸返回**，
  /// 信封是 `mod/kotlin` 旧参考实现的遗留形状。这里保留这个判断**只为给旧实现兜底**，
  /// 它不是协议的一部分；等 Host 侧全部升级完，这段可以整段删掉。
  Future<_Raw> _call(String method, [Map<String, Object?>? args]) async {
    try {
      final reply = await _channel.invokeMethod<Object?>(method, args);
      if (reply is Map && reply['ok'] is bool) {
        // 【兼容旧实现，非协议】mod/kotlin 的信封：{ok,channel,atMs,data} / {ok:false,code,…}
        if (reply['ok'] != true) {
          return _Raw(
            ok: false,
            code: reply['code'] is String ? reply['code']! as String : TodayErr.internal,
            message: reply['message'] is String ? reply['message']! as String : null,
          );
        }
        return _Raw(ok: true, data: reply['data']);
      }
      return _Raw(ok: true, data: reply);
    } on MissingPluginException {
      return const _Raw(ok: false, code: TodayErr.channelAbsent, message: 'dsh/today 插件没有注册到这个引擎');
    } on PlatformException catch (error) {
      return _Raw(
        ok: false,
        code: error.code.isEmpty ? TodayErr.internal : error.code,
        message: error.message ?? error.code,
      );
    } catch (error) {
      return _Raw(ok: false, code: TodayErr.internal, message: '$error');
    }
  }

  /// 拉取式方法的通用尾巴：调方法 → 拿 Map → 交给 DTO 的 tryParse。
  /// 解析失败一律 degraded，**不抛、不猜默认值**。
  Future<TodayReply<T>> _fetch<T extends Object>(String method, T? Function(Object? wire) parse) async {
    final raw = await _call(method);
    if (!raw.ok) return TodayReply.degraded(raw.code!, raw.message);
    final data = raw.data;
    if (data == null) return TodayReply.degraded(TodayErr.deviceUnavailable, '$method 返回 null');
    final value = parse(data);
    if (value == null) {
      return TodayReply.degraded(TodayErr.deviceUnavailable, '$method 返回的形状不符合约定');
    }
    return TodayReply.ok(value);
  }

  // ---------------------------------------------------------------------------
  // perm.*
  // ---------------------------------------------------------------------------

  @override
  Future<TodayReply<TodayPermissions>> permStatus() async {
    final raw = await _call('perm.status');
    if (!raw.ok) return TodayReply.degraded(raw.code!, raw.message);
    if (raw.data is! Map) {
      // 协议说这个方法是"永不抛异常"，取不到就全 false；这里也照此办理。
      return const TodayReply.ok(TodayPermissions.none());
    }
    return TodayReply.ok(TodayPermissions.fromWire(raw.data));
  }

  @override
  Future<bool> openSettings(TodaySettingsPage what) async {
    final raw = await _call('perm.open', {'what': what.name});
    if (!raw.ok) return false;
    return raw.data == true;
  }

  // ---------------------------------------------------------------------------
  // usage.range
  // ---------------------------------------------------------------------------

  @override
  Future<TodayReply<List<TodayUsageRow>>> usageRange({required int fromMs, required int toMs}) async {
    final raw = await _call('usage.range', {'fromMs': fromMs, 'toMs': toMs});
    if (!raw.ok) return TodayReply.degraded(raw.code!, raw.message);
    final data = raw.data;
    if (data == null) {
      // 无权限 = null（**不是空列表**）。
      return const TodayReply.degraded(TodayErr.usagePermission, '通道返回 null（无「使用情况访问」权限）');
    }
    final list = data is List ? data : (data is Map && data['apps'] is List ? data['apps']! as List : null);
    if (list == null) {
      return const TodayReply.degraded(TodayErr.usageUnavailable, 'usage.range 返回的形状不是列表');
    }
    return TodayReply.ok([
      for (final item in list)
        if (TodayUsageRow.tryFromWire(item) case final row?) row,
    ]);
  }

  // ---------------------------------------------------------------------------
  // health.range
  // ---------------------------------------------------------------------------

  @override
  Future<TodayReply<TodayHealthDay>> healthRange({required int fromMs, required int toMs}) async {
    final raw = await _call('health.range', {'fromMs': fromMs, 'toMs': toMs});
    if (!raw.ok) return TodayReply.degraded(raw.code!, raw.message);
    final data = raw.data;
    if (data == null) {
      return const TodayReply.degraded(TodayErr.healthPermission, '通道返回 null（无健康权限或 Health Connect 不可用）');
    }
    return TodayReply.ok(TodayHealthDay.fromWire(data));
  }

  // ---------------------------------------------------------------------------
  // notices.since / notification.delete / notification.dnd
  // ---------------------------------------------------------------------------

  @override
  Future<TodayReply<TodayNoticeBatch>> noticesSince({required int sinceMs}) async {
    final raw = await _call('notices.since', {'sinceMs': sinceMs});
    if (!raw.ok) return TodayReply.degraded(raw.code!, raw.message);
    final data = raw.data;
    if (data == null) {
      return const TodayReply.degraded(TodayErr.noticePermission, '通道返回 null（没有通知使用权）');
    }
    return TodayReply.ok(TodayNoticeBatch.fromWire(data));
  }

  @override
  Future<TodayReply<TodayNoticeDeletion>> notificationDelete({required String key, required String packageName}) async {
    final raw = await _call('notification.delete', {'key': key, 'packageName': packageName});
    if (!raw.ok) return TodayReply.degraded(raw.code!, raw.message);
    final data = raw.data;
    if (data == null) {
      return const TodayReply.degraded(TodayErr.noticeDeleteFailed, '通道返回 null');
    }
    final deletion = TodayNoticeDeletion.tryFromWire(data);
    if (deletion == null) {
      return const TodayReply.degraded(TodayErr.noticeDeleteFailed, 'notification.delete 返回的形状不符合约定');
    }
    if (!deletion.deleted) {
      // 被拒（参数闸 / notFound / packageMismatch / listenerUnbound）→ degraded，带上 reason。
      return TodayReply.degraded(TodayErr.noticeDeleteFailed, deletion.reason ?? 'deleted=false');
    }
    return TodayReply.ok(deletion);
  }

  @override
  Future<TodayReply<TodayDndState>> notificationDnd({TodayDndMode? mode}) async {
    final raw = await _call('notification.dnd', {if (mode != null) 'mode': mode.wire});
    if (!raw.ok) return TodayReply.degraded(raw.code!, raw.message);
    final data = raw.data;
    if (data == null) {
      return const TodayReply.degraded(TodayErr.dndPermission, '通道返回 null（无勿扰访问权限）');
    }
    final state = TodayDndState.tryFromWire(data);
    if (state == null) {
      return const TodayReply.degraded(TodayErr.dndPermission, 'notification.dnd 返回的形状不符合约定');
    }
    if (!state.hasAccess) {
      // Kotlin 侧不抛：返回当前值 + hasAccess:false。这里必须降级，
      // 否则上层会以为"改成功了"（实际没生效）。
      return TodayReply.degraded(TodayErr.dndPermission, '没有勿扰访问权限（当前 ${state.mode.wire}）');
    }
    return TodayReply.ok(state);
  }

  // ---------------------------------------------------------------------------
  // location.last
  // ---------------------------------------------------------------------------

  @override
  Future<TodayReply<TodayLocation>> locationLast({int maxAgeMs = kDefaultLocationMaxAgeMs}) async {
    final raw = await _call('location.last', {'maxAgeMs': maxAgeMs});
    if (!raw.ok) return TodayReply.degraded(raw.code!, raw.message);
    final data = raw.data;
    if (data == null) {
      return const TodayReply.degraded(TodayErr.locationUnavailable, '通道返回 null（无权限 / 定位关闭 / 没 fix）');
    }
    final location = TodayLocation.tryFromWire(data);
    if (location == null) {
      return const TodayReply.degraded(TodayErr.locationUnavailable, 'location.last 返回的坐标不合法（缺 lat/lon 或越界）');
    }
    return TodayReply.ok(location);
  }

  // ---------------------------------------------------------------------------
  // device.*（12 个拉取 + 1 条事件流）
  // ---------------------------------------------------------------------------

  @override
  Future<TodayReply<TodayBattery>> deviceBattery() => _fetch('device.battery', TodayBattery.tryParse);

  @override
  Future<TodayReply<TodayScreenState>> deviceScreenOn() => _fetch('device.screen_on', TodayScreenState.tryParse);

  @override
  Future<TodayReply<TodayLocale>> deviceLocale() => _fetch('device.locale', TodayLocale.tryParse);

  @override
  Future<TodayReply<TodayManufacturer>> deviceManufacturer() =>
      _fetch('device.manufacturer', TodayManufacturer.tryParse);

  @override
  Future<TodayReply<TodayFontScale>> deviceFontScale() => _fetch('device.font_scale', TodayFontScale.tryParse);

  @override
  Future<TodayReply<TodayVolume>> deviceVolume() => _fetch('device.volume', TodayVolume.tryParse);

  @override
  Future<TodayReply<TodayRingerMode>> deviceRingerMode() => _fetch('device.ringer_mode', (wire) {
    // Kotlin 返回 `{mode:"normal|vibrate|silent"}`；也容忍裸字符串。
    final raw = wire is Map ? wire['mode'] : wire;
    return TodayRingerMode.tryParse(raw);
  });

  @override
  Future<TodayReply<TodayNetworkState>> deviceNetworkState() =>
      _fetch('device.network_state', TodayNetworkState.tryParse);

  @override
  Future<TodayReply<TodayHeadphones>> deviceHeadphones() => _fetch('device.headphones', TodayHeadphones.tryParse);

  @override
  Future<TodayReply<TodayVibrate>> deviceVibrate() => _fetch('device.vibrate', TodayVibrate.tryParse);

  @override
  Future<TodayReply<TodayDefaultApps>> deviceDefaultApps() => _fetch('device.default_apps', TodayDefaultApps.tryParse);

  @override
  Future<TodayReply<TodayDeviceInfo>> deviceInfo() => _fetch('device.info', TodayDeviceInfo.tryParse);

  @override
  Future<TodayReply<TodayInfoUpdateCapability>> deviceInfoUpdateCapability() =>
      _fetch('device.info_update', TodayInfoUpdateCapability.tryParse);

  /// 主动上报。**取消订阅就是 native 的 `onCancel`** —— 这是唯一正确的收尾方式。
  /// 坏帧（非 Map / 全空）直接跳过：一帧坏掉不该让整条流结束。
  @override
  Stream<TodayDeviceUpdate> get deviceUpdates => _events
      .receiveBroadcastStream()
      .map(TodayDeviceUpdate.tryParse)
      .where((update) => update != null)
      .cast<TodayDeviceUpdate>();

  // ---------------------------------------------------------------------------
  // alarm.*
  // ---------------------------------------------------------------------------

  @override
  Future<TodayReply<TodayAlarmCreation>> alarmCreate({
    required int hour,
    required int minute,
    String? label,
    bool skipUi = true,
  }) async {
    if (hour < 0 || hour > 23 || minute < 0 || minute > 59) {
      return const TodayReply.degraded(TodayErr.badArgument, 'hour 必须在 0..23、minute 必须在 0..59');
    }
    final raw = await _call('alarm.create', {
      'hour': hour,
      'minute': minute,
      if (label != null) 'label': label,
      'skipUi': skipUi,
    });
    if (!raw.ok) return TodayReply.degraded(raw.code!, raw.message);
    final data = raw.data;
    if (data == null) return const TodayReply.degraded(TodayErr.alarmFailed, '通道返回 null');
    final creation = TodayAlarmCreation.tryFromWire(data);
    if (creation == null) {
      return const TodayReply.degraded(TodayErr.alarmFailed, 'alarm.create 返回的形状不符合约定');
    }
    if (!creation.created) {
      // Kotlin 已经自己用 skipUi=false 重试过一次；到这里就是真建不成。
      return const TodayReply.degraded(TodayErr.alarmFailed, 'created=false（没有能处理 ACTION_SET_ALARM 的时钟 App）');
    }
    return TodayReply.ok(creation);
  }

  @override
  Future<TodayReply<TodayNextAlarm>> alarmNext() async {
    final raw = await _call('alarm.nextalarm');
    if (!raw.ok) return TodayReply.degraded(raw.code!, raw.message);
    final data = raw.data;
    if (data == null) {
      // 当前没有闹钟 = 正常事实，不是降级。
      return const TodayReply<TodayNextAlarm>.empty();
    }
    final alarm = TodayNextAlarm.tryFromWire(data);
    if (alarm == null) {
      return const TodayReply.degraded(TodayErr.alarmFailed, 'alarm.nextalarm 返回的形状不符合约定');
    }
    return TodayReply.ok(alarm);
  }
}
