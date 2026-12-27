// app/lib/today/travel/travel_places.dart
//
// 「常在地」：家在哪儿、公司在哪儿。
//
// 为什么需要它（用户 2026-12-02 的真机反馈）：
//   他家和工作都在北京，人在外地出差。回来的航班是「深圳→北京」，于是"出差常去城市"
//   推断出了 **北京** —— 完全错的：那是家，不是出差地。
//   凡是从"出现频次"推出来的结论，都必须先扣掉**常在地**，否则天天回的地方会被当成习惯。
//
// 数据从哪来：**用户自己设置**。
//   百度地图 / 滴滴 里的家和公司是各自私有目录里的数据，没有 root 读不到，也没有
//   跨应用接口；它们只在导航时偶尔把地址写进通知。所以这里以手填为准 ——
//   这是唯一不会猜错的来源。将来若要"从地图通知里提候选"，也只能是**提议**，不能自动写。
//
// 城市级比较：`北京` / `北京市` / `北京大兴` / `北京南` 都算同一个城市。
// 不这么做，"公司在北京"就挡不住"北京大兴"这种到达地写法。

import '../signal_store.dart';

/// 常在地的两种标记。
enum PlaceTag { home, work }

/// 用户在设置里填的常在地（可能只有一个，也可能都没填）。
final class KnownPlaces {
  const KnownPlaces({this.home, this.work});

  /// 家的地址/城市（用户填什么就是什么，比较时按城市比）。
  final String? home;
  final String? work;

  bool get isEmpty => (home == null || home!.trim().isEmpty) && (work == null || work!.trim().isEmpty);

  /// 这个地方是不是"家"。
  bool isHome(String? place) => _samePlace(place, home);

  /// 是不是"公司"。
  bool isWork(String? place) => _samePlace(place, work);

  /// 命中常在地就给出标记；都不是就 null（= 真正的行程目的地）。
  PlaceTag? tagOf(String? place) {
    if (isHome(place)) return PlaceTag.home;
    if (isWork(place)) return PlaceTag.work;
    return null;
  }

  /// 这座城市是不是常在地（家或公司）。
  bool isKnownCity(String? place) => isHome(place) || isWork(place);
}

/// 从一个地名里取"城市"。
///
/// 三种输入都要认（用户真机填的就是第一种）：
///   `北京市朝阳区幸福路1号` → `北京`（地址形：取到第一个「省/市/自治区」为止）
///   `深圳北` → `深圳`（站点形：去掉 站/机场/航站楼/方位/「市」）
///   `北京大兴` → `北京大兴`（保留，比较时用前缀包含处理）
String? cityOf(String? raw) {
  if (raw == null) return null;
  var s = raw.trim();
  if (s.isEmpty) return null;
  // ① 地址形：`北京市…` / `广东省深圳市…` / `内蒙古自治区…`
  final address = RegExp(r'^([\u4e00-\u9fa5]{2,6}?)(?:省|市|自治区|特别行政区)').firstMatch(s);
  if (address != null) return address.group(1);
  // ② 站点/机场形：`首都机场T3` 先去掉航站楼号，再去掉 机场/站/方位
  s = s.replaceFirst(RegExp(r'[Tt]\d$'), '');
  for (final suffix in const ['航站楼', '机场', '站', '市', '北', '南', '东', '西']) {
    if (s.endsWith(suffix) && s.length > suffix.length + 1) {
      s = s.substring(0, s.length - suffix.length);
      break;
    }
  }
  return s.isEmpty ? null : s;
}

bool _samePlace(String? a, String? b) {
  final cityA = cityOf(a);
  final cityB = cityOf(b);
  if (cityA == null || cityB == null) return false;
  if (cityA == cityB) return true;
  // 前缀包含：`北京` 与 `北京大兴` 是同一个城市；`深圳` 与 `深圳宝安` 也是。
  // 至少要两个字才认，避免 `北` 这种单字把什么都匹配上。
  if (cityA.length < 2 || cityB.length < 2) return false;
  return cityA.startsWith(cityB) || cityB.startsWith(cityA);
}

// ---- meta 键（存 today.sqlite 的 today_meta，与早报会话 id 同一张表）--------

const String homePlaceMetaKey = 'home_place';
const String workPlaceMetaKey = 'work_place';

/// 从 store 读常在地。
KnownPlaces placesOf(TodaySignalStore? store) {
  if (store == null) return const KnownPlaces();
  return KnownPlaces(home: store.meta(homePlaceMetaKey), work: store.meta(workPlaceMetaKey));
}
