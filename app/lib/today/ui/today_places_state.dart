// app/lib/today/ui/today_places_state.dart
//
// 「常在地」的读写（家 / 公司）。存在 `today_meta` 里：`home_place` / `work_place`。
//
// 为什么不进记忆层：记忆层只承认"用户说过的"与"用户确认过的推断"，而这两个值是
// **配置**（不是从行为里学到的事实），它要参与"什么算出差"的判断。放在 meta 里，
// 语义最直白：用户填的地址，改一次立刻生效。

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../today_controller.dart';
import '../travel/travel_places.dart';

final todayPlacesProvider = NotifierProvider<TodayPlacesController, KnownPlaces>(TodayPlacesController.new);

class TodayPlacesController extends Notifier<KnownPlaces> {
  @override
  KnownPlaces build() => const KnownPlaces();

  /// 从库里读一次（页面打开、改完之后调）。
  Future<void> load() async {
    final store = await ref.read(todayStoreProvider.future);
    state = placesOf(store);
  }

  /// 写"家"。[value] 为空 = 清空。
  Future<void> setHome(String? value) async {
    final store = await ref.read(todayStoreProvider.future);
    final trimmed = value?.trim();
    store.setMeta(homePlaceMetaKey, (trimmed == null || trimmed.isEmpty) ? null : trimmed);
    state = placesOf(store);
  }

  /// 写"公司"。[value] 为空 = 清空。
  Future<void> setWork(String? value) async {
    final store = await ref.read(todayStoreProvider.future);
    final trimmed = value?.trim();
    store.setMeta(workPlaceMetaKey, (trimmed == null || trimmed.isEmpty) ? null : trimmed);
    state = placesOf(store);
  }
}
