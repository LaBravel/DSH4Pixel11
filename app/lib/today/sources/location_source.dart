// app/lib/today/sources/location_source.dart
//
// 定位面（`location.last`）：**按需单次**读一次坐标，不订阅、不落库。
//
// 对应文档：Kotlin README §`location.last`（cache 优先、5 秒 fix 预算、finally 必 removeUpdates）
//   design/06-today-channel-protocol.md
//
// 依赖权限：`ACCESS_COARSE_LOCATION`（可选 FINE）。本模块**不申请**，只读现状。
// 失败返回：[TodayReply]；**绝不把"拿不到"变成 `(0,0)`** —— 那是几内亚湾，是真实坐标。

import 'today_values.dart';

/// `location.last` 的结果。
final class TodayLocation {
  const TodayLocation({
    required this.lat,
    required this.lon,
    required this.accuracyM,
    required this.atMs,
    required this.source,
  });

  final double lat;
  final double lon;

  /// 水平精度（米）。本模块不做阈值判断，上层自己决定够不够用。
  final double accuracyM;
  final int atMs;

  /// `cache` | `fix`；其它值按 `fix` 处理（保守：不当成缓存）。
  final String source;

  bool get fromCache => source == 'cache';

  /// 严格形状校验：**缺 lat/lon 就返回 null**，绝不补 0。
  static TodayLocation? tryFromWire(Object? wire) {
    if (wire is! Map) return null;
    final lat = wire['lat'];
    final lon = wire['lon'];
    if (lat is! num || lon is! num) return null;
    if (lat.isNaN || lon.isNaN || lat.isInfinite || lon.isInfinite) return null;
    if (lat < -90 || lat > 90 || lon < -180 || lon > 180) return null;
    return TodayLocation(
      lat: lat.toDouble(),
      lon: lon.toDouble(),
      accuracyM: (wire['accuracyM'] as num?)?.toDouble() ?? 0,
      atMs: (wire['atMs'] as num?)?.toInt() ?? 0,
      source: wire['source'] == 'cache' ? 'cache' : 'fix',
    );
  }

  Map<String, Object?> toJson() => {'lat': lat, 'lon': lon, 'accuracyM': accuracyM, 'atMs': atMs, 'source': source};

  @override
  String toString() => 'TodayLocation($lat, $lon ±${accuracyM.round()}m, $source, atMs=$atMs)';
}

/// `maxAgeMs` 的缺省值：10 分钟（与 Kotlin 侧一致）。
const int kDefaultLocationMaxAgeMs = 600000;

abstract interface class LocationSource {
  /// `location.last {maxAgeMs}`；`null`（无权限 / 定位关 / 5 秒没 fix）→ degraded。
  ///
  /// `<= 0` = 只接受现取（不走缓存）。
  Future<TodayReply<TodayLocation>> locationLast({int maxAgeMs});
}

/// 只实现 [LocationSource] 的假实现。
class FakeLocationSource implements LocationSource {
  FakeLocationSource({this.fix, this.channelAbsent = false});

  /// null = 定位拿不到（degraded）。想测"必须区分 0 与没有"可以传真 `(0,0)`：
  /// 那是几内亚湾，是**有效**读数，不该被当成降级。
  TodayLocation? fix;
  bool channelAbsent;

  @override
  Future<TodayReply<TodayLocation>> locationLast({int maxAgeMs = kDefaultLocationMaxAgeMs}) async {
    if (channelAbsent) return const TodayReply.degraded(TodayErr.channelAbsent, '插件没注册');
    final value = fix;
    if (value == null) {
      return const TodayReply.degraded(TodayErr.locationUnavailable, '定位拿不到（无权限 / 定位关闭 / 没 fix）');
    }
    if (maxAgeMs <= 0 && value.fromCache) {
      return const TodayReply.degraded(TodayErr.locationUnavailable, '只要现取，但只有缓存');
    }
    return TodayReply.ok(value);
  }
}
