// app/lib/today/device/device_model.dart
//
// `device.*` 的 13 个返回形状（**字段名逐字对齐 Kotlin 侧**）。
//
// 权威来源：`app/android/app/src/main/kotlin/.../today/README.md` 的
// 「`device.*`（13 个）→ 返回形状」那张表。改字段名 = 改协议，两边一起改。
//
// 依赖通道方法：无。**不 import flutter**，可脱离 Flutter 绑定编译与单测。
// 失败返回：解析失败一律返回 null（由 channel 层转成 degraded），**不抛异常**。
//
// 三条来自 Kotlin 实现的坑，这里都落实到类型上：
//   1. `battery.pct == -1` 表示"拿不到 sticky intent"，**不是 0%** → [TodayBattery.pct] 是
//      `int?`，-1 映射成 null。直接把 -1 透传上去，UI 会显示"电量 -1%"。
//   2. 推送帧是 `full=false` 形态：只有 8 项 + `atMs`，**不含** manufacturer / vibrate /
//      default_apps。所以 [TodayDeviceUpdate] 里那三项是 null，**null ≠ 这三项没了**，
//      要它们请调 `device.info` 或对应方法。
//   3. `network_state.metered` 在"没连网"时也是 true（"未知计费"比"免费"安全），
//      所以别用 `metered == false` 推断"有网"；判断联网看 `connected`。

/// 电量（`device.battery`）。
final class TodayBattery {
  const TodayBattery({this.pct, this.charging = false, this.tempC, this.health});

  /// 0..100；**null = 拿不到**（Kotlin 侧回的是 -1，这里已转换）。
  final int? pct;
  final bool charging;

  /// 摄氏度（Kotlin 已把 ×10 的整数除以 10）。
  final double? tempC;

  /// `good|overheat|dead|over_voltage|cold|failure`；`UNKNOWN` 已映射成 null。
  final String? health;

  static TodayBattery? tryParse(Object? wire) {
    final map = _map(wire);
    if (map == null) return null;
    final rawPct = _int(map['pct']);
    // -1 = 拿不到；0..100 才是真读数；其它越界值同样当拿不到（防止 -1 透传成 "-1%"）
    final pct = rawPct == null || rawPct < 0 || rawPct > 100 ? null : rawPct;
    return TodayBattery(
      pct: pct,
      charging: _bool(map['charging']),
      tempC: _double(map['tempC']),
      health: _str(map['health']),
    );
  }

  Map<String, Object?> toJson() => {'pct': pct, 'charging': charging, 'tempC': tempC, 'health': health};
}

/// 屏幕状态（`device.screen_on`）。
final class TodayScreenState {
  const TodayScreenState({required this.on});

  final bool on;

  static TodayScreenState? tryParse(Object? wire) {
    final map = _map(wire);
    if (map == null) return null;
    return TodayScreenState(on: _bool(map['on']));
  }

  Map<String, Object?> toJson() => {'on': on};
}

/// 语言/时区（`device.locale`）。
final class TodayLocale {
  const TodayLocale({required this.language, required this.tzOffsetMin, required this.tzId, this.country});

  final String language;
  final String? country;

  /// 设备时区偏移（分钟）。Asia/Shanghai = 480。
  final int tzOffsetMin;

  /// IANA id，如 `Asia/Shanghai`。
  final String tzId;

  static TodayLocale? tryParse(Object? wire) {
    final map = _map(wire);
    if (map == null) return null;
    return TodayLocale(
      language: _str(map['language']) ?? '',
      country: _str(map['country']),
      tzOffsetMin: _int(map['tzOffsetMin']) ?? 0,
      tzId: _str(map['tzId']) ?? '',
    );
  }

  Map<String, Object?> toJson() => {'language': language, 'country': country, 'tzOffsetMin': tzOffsetMin, 'tzId': tzId};
}

/// 厂商/型号（`device.manufacturer`）。
final class TodayManufacturer {
  const TodayManufacturer({required this.manufacturer, required this.model, required this.brand, required this.device});

  final String manufacturer;
  final String model;
  final String brand;
  final String device;

  static TodayManufacturer? tryParse(Object? wire) {
    final map = _map(wire);
    if (map == null) return null;
    return TodayManufacturer(
      manufacturer: _str(map['manufacturer']) ?? '',
      model: _str(map['model']) ?? '',
      brand: _str(map['brand']) ?? '',
      device: _str(map['device']) ?? '',
    );
  }

  Map<String, Object?> toJson() => {'manufacturer': manufacturer, 'model': model, 'brand': brand, 'device': device};
}

/// 字体缩放（`device.font_scale`）。1.0 = 系统默认。
final class TodayFontScale {
  const TodayFontScale({required this.scale});

  final double scale;

  static TodayFontScale? tryParse(Object? wire) {
    final map = _map(wire);
    if (map == null) return null;
    return TodayFontScale(scale: _double(map['scale']) ?? 1.0);
  }

  Map<String, Object?> toJson() => {'scale': scale};
}

/// 音量（`device.volume`）。
///
/// `max` 是**共用上限**（取 STREAM_MUSIC 的 max）：三个流各自的 max 在真机上一致，
/// 存三个互相矛盾的数没有意义。
final class TodayVolume {
  const TodayVolume({
    required this.media,
    required this.ring,
    required this.notify,
    required this.max,
    required this.muted,
  });

  final int media;
  final int ring;
  final int notify;
  final int max;

  /// 媒体流被静音 **或** 铃声处于静音模式。
  final bool muted;

  static TodayVolume? tryParse(Object? wire) {
    final map = _map(wire);
    if (map == null) return null;
    return TodayVolume(
      media: _int(map['media']) ?? 0,
      ring: _int(map['ring']) ?? 0,
      notify: _int(map['notify']) ?? 0,
      max: _int(map['max']) ?? 0,
      muted: _bool(map['muted']),
    );
  }

  Map<String, Object?> toJson() => {'media': media, 'ring': ring, 'notify': notify, 'max': max, 'muted': muted};
}

/// 铃声模式（`device.ringer_mode`）。
enum TodayRingerMode {
  normal('normal'),
  vibrate('vibrate'),
  silent('silent');

  const TodayRingerMode(this.wire);

  final String wire;

  /// 未知取值返回 null（不猜成 normal：猜错会让"静音时段"的判断全反）。
  static TodayRingerMode? tryParse(Object? wire) {
    for (final mode in TodayRingerMode.values) {
      if (mode.wire == wire) return mode;
    }
    return null;
  }
}

/// 网络状态（`device.network_state`）。
final class TodayNetworkState {
  const TodayNetworkState({required this.type, required this.metered, required this.connected});

  /// `wifi|cellular|ethernet|none|other`。
  final String type;

  /// 未知计费按 true（Kotlin 侧口径）。**没连网时也是 true**，别用它判断联网。
  final bool metered;

  /// 要求 NET_CAPABILITY_INTERNET：连上 WiFi 但没网 → `connected=false`、`type=wifi`。
  final bool connected;

  static TodayNetworkState? tryParse(Object? wire) {
    final map = _map(wire);
    if (map == null) return null;
    return TodayNetworkState(
      type: _str(map['type']) ?? 'other',
      metered: _bool(map['metered'], fallback: true),
      connected: _bool(map['connected']),
    );
  }

  Map<String, Object?> toJson() => {'type': type, 'metered': metered, 'connected': connected};
}

/// 耳机（`device.headphones`）。
final class TodayHeadphones {
  const TodayHeadphones({required this.plugged, this.type});

  final bool plugged;

  /// `wired|bluetooth`；没插就是 null。
  final String? type;

  static TodayHeadphones? tryParse(Object? wire) {
    final map = _map(wire);
    if (map == null) return null;
    return TodayHeadphones(plugged: _bool(map['plugged']), type: _str(map['type']));
  }

  Map<String, Object?> toJson() => {'plugged': plugged, 'type': type};
}

/// 振动能力（`device.vibrate`）。
final class TodayVibrate {
  const TodayVibrate({required this.hasVibrator, required this.hasAmplitude});

  final bool hasVibrator;
  final bool hasAmplitude;

  static TodayVibrate? tryParse(Object? wire) {
    final map = _map(wire);
    if (map == null) return null;
    return TodayVibrate(hasVibrator: _bool(map['hasVibrator']), hasAmplitude: _bool(map['hasAmplitude']));
  }

  Map<String, Object?> toJson() => {'hasVibrator': hasVibrator, 'hasAmplitude': hasAmplitude};
}

/// 一个"默认应用"条目。
final class TodayDefaultApp {
  const TodayDefaultApp({required this.pkg, required this.label});

  final String pkg;
  final String label;

  static TodayDefaultApp? tryParse(Object? wire) {
    final map = _map(wire);
    if (map == null) return null;
    final pkg = _str(map['pkg']);
    if (pkg == null || pkg.isEmpty) return null;
    return TodayDefaultApp(pkg: pkg, label: _str(map['label']) ?? pkg);
  }

  Map<String, Object?> toJson() => {'pkg': pkg, 'label': label};
}

/// 默认应用（`device.default_apps`）。
///
/// **null 可能只是"没有默认组件"**，不代表读取失败（国产 ROM 上 browser 很常见）。
final class TodayDefaultApps {
  const TodayDefaultApps({this.browser, this.home, this.sms, this.dialer, this.camera});

  final TodayDefaultApp? browser;
  final TodayDefaultApp? home;
  final TodayDefaultApp? sms;
  final TodayDefaultApp? dialer;
  final TodayDefaultApp? camera;

  static TodayDefaultApps? tryParse(Object? wire) {
    final map = _map(wire);
    if (map == null) return null;
    return TodayDefaultApps(
      browser: TodayDefaultApp.tryParse(map['browser']),
      home: TodayDefaultApp.tryParse(map['home']),
      sms: TodayDefaultApp.tryParse(map['sms']),
      dialer: TodayDefaultApp.tryParse(map['dialer']),
      camera: TodayDefaultApp.tryParse(map['camera']),
    );
  }

  Map<String, Object?> toJson() => {
    'browser': browser?.toJson(),
    'home': home?.toJson(),
    'sms': sms?.toJson(),
    'dialer': dialer?.toJson(),
    'camera': camera?.toJson(),
  };
}

/// `device.info` 的聚合结果：11 项 + `atMs`。子键名 = 方法名去掉 `device.` 前缀。
final class TodayDeviceInfo {
  const TodayDeviceInfo({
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
    this.atMs = 0,
  });

  final TodayBattery? battery;
  final TodayScreenState? screenOn;
  final TodayLocale? locale;
  final TodayManufacturer? manufacturer;
  final TodayFontScale? fontScale;
  final TodayVolume? volume;
  final TodayRingerMode? ringerMode;
  final TodayNetworkState? network;
  final TodayHeadphones? headphones;
  final TodayVibrate? vibrate;
  final TodayDefaultApps? defaultApps;
  final int atMs;

  static TodayDeviceInfo? tryParse(Object? wire) {
    final map = _map(wire);
    if (map == null) return null;
    return TodayDeviceInfo(
      battery: TodayBattery.tryParse(map['battery']),
      screenOn: TodayScreenState.tryParse(map['screen_on']),
      locale: TodayLocale.tryParse(map['locale']),
      manufacturer: TodayManufacturer.tryParse(map['manufacturer']),
      fontScale: TodayFontScale.tryParse(map['font_scale']),
      volume: TodayVolume.tryParse(map['volume']),
      ringerMode: TodayRingerMode.tryParse(map['ringer_mode']),
      network: TodayNetworkState.tryParse(map['network_state']),
      headphones: TodayHeadphones.tryParse(map['headphones']),
      vibrate: TodayVibrate.tryParse(map['vibrate']),
      defaultApps: TodayDefaultApps.tryParse(map['default_apps']),
      atMs: _int(map['atMs']) ?? 0,
    );
  }

  Map<String, Object?> toJson() => {
    'battery': battery?.toJson(),
    'screen_on': screenOn?.toJson(),
    'locale': locale?.toJson(),
    'manufacturer': manufacturer?.toJson(),
    'font_scale': fontScale?.toJson(),
    'volume': volume?.toJson(),
    'ringer_mode': ringerMode?.wire,
    'network_state': network?.toJson(),
    'headphones': headphones?.toJson(),
    'vibrate': vibrate?.toJson(),
    'default_apps': defaultApps?.toJson(),
    'atMs': atMs,
  };
}

/// `device.info_update` 的**能力声明**（不是事件本身，事件走 EventChannel）。
final class TodayInfoUpdateCapability {
  const TodayInfoUpdateCapability({required this.supported, required this.channel, this.note});

  final bool supported;

  /// 事件通道名，正常是 `dsh/today/events`。
  final String channel;
  final String? note;

  static TodayInfoUpdateCapability? tryParse(Object? wire) {
    final map = _map(wire);
    if (map == null) return null;
    return TodayInfoUpdateCapability(
      supported: _bool(map['supported']),
      channel: _str(map['channel']) ?? '',
      note: _str(map['note']),
    );
  }

  Map<String, Object?> toJson() => {'supported': supported, 'channel': channel, 'note': note};
}

/// 事件通道的推送帧：`device.info(full=false)` + `atMs`。
///
/// **只有 8 项**。`manufacturer` / `vibrate` / `defaultApps` 在推送里永远是 null，
/// 但那只代表"推送不带"，不代表设备没有这些属性 —— 要它们请调 `device.info`。
final class TodayDeviceUpdate {
  const TodayDeviceUpdate({
    this.battery,
    this.screenOn,
    this.locale,
    this.fontScale,
    this.volume,
    this.ringerMode,
    this.network,
    this.headphones,
    this.atMs = 0,
  });

  final TodayBattery? battery;
  final TodayScreenState? screenOn;
  final TodayLocale? locale;
  final TodayFontScale? fontScale;
  final TodayVolume? volume;
  final TodayRingerMode? ringerMode;
  final TodayNetworkState? network;
  final TodayHeadphones? headphones;
  final int atMs;

  /// 坏帧返回 null（调用方据此跳过一帧，不要因为一帧坏掉整条流）。
  static TodayDeviceUpdate? tryParse(Object? wire) {
    final map = _map(wire);
    if (map == null) return null;
    // 至少要有 atMs 或任意一项，否则当坏帧扔掉
    final update = TodayDeviceUpdate(
      battery: TodayBattery.tryParse(map['battery']),
      screenOn: TodayScreenState.tryParse(map['screen_on']),
      locale: TodayLocale.tryParse(map['locale']),
      fontScale: TodayFontScale.tryParse(map['font_scale']),
      volume: TodayVolume.tryParse(map['volume']),
      ringerMode: TodayRingerMode.tryParse(map['ringer_mode']),
      network: TodayNetworkState.tryParse(map['network_state']),
      headphones: TodayHeadphones.tryParse(map['headphones']),
      atMs: _int(map['atMs']) ?? 0,
    );
    final empty =
        update.battery == null &&
        update.screenOn == null &&
        update.locale == null &&
        update.fontScale == null &&
        update.volume == null &&
        update.ringerMode == null &&
        update.network == null &&
        update.headphones == null;
    return empty && update.atMs == 0 ? null : update;
  }

  Map<String, Object?> toJson() => {
    'battery': battery?.toJson(),
    'screen_on': screenOn?.toJson(),
    'locale': locale?.toJson(),
    'font_scale': fontScale?.toJson(),
    'volume': volume?.toJson(),
    'ringer_mode': ringerMode?.wire,
    'network_state': network?.toJson(),
    'headphones': headphones?.toJson(),
    'atMs': atMs,
  };
}

// ---------------------------------------------------------------------------
// 宽容读取（Kotlin 侧理论上按表返回，但通道是跨语言边界，畸形值不能崩）
// ---------------------------------------------------------------------------

Map<String, Object?>? _map(Object? value) {
  if (value is! Map) return null;
  return {for (final entry in value.entries) '${entry.key}': entry.value};
}

int? _int(Object? value) => switch (value) {
  final int v => v,
  final num v => v.toInt(),
  final String v => int.tryParse(v),
  _ => null,
};

double? _double(Object? value) => switch (value) {
  final double v => v,
  final num v => v.toDouble(),
  final String v => double.tryParse(v),
  _ => null,
};

bool _bool(Object? value, {bool fallback = false}) => switch (value) {
  final bool v => v,
  final num v => v != 0,
  final String v => v == 'true' || v == '1',
  _ => fallback,
};

String? _str(Object? value) => switch (value) {
  final String v => v.isEmpty ? null : v,
  final num v => '$v',
  _ => null,
};
