// app/lib/today/memory/memory_candidates.dart
//
// **记忆的写入者**：从已落库的 signal 里提炼"值得记住"的候选，交给确认队列。
//
// 这一层的位置很重要（design/08 §六）：
//   signal → [这里] → pending（确认队列） → 用户点头 → 文档层
// 也就是说，这里产出的东西**永远不会直接进文档层** —— 它只是"我觉得我可能发现了一件事，
// 你确认一下"。类型系统在 `memory_promoter.dart` 里把这条线焊死了。
//
// 写候选的纪律：
//   1. **必须有证据**：每条候选带 `signalRefs`（真实 signal id），说不出凭什么就不提；
//   2. **宁少不多**：同一件事每天重复提会让人烦，也会让记忆变成噪声；
//   3. 只从**我们真的看清楚了的** signal 形状里提炼（现在是行程），不猜。

import '../signal_store.dart';
import '../travel/travel_places.dart';
import 'memory_model.dart';

/// 一条候选：类型 + 名字 + 值 + 证据（signal id 列表）。
final class MemoryCandidate {
  const MemoryCandidate({
    required this.kind,
    required this.name,
    required this.value,
    required this.evidenceRefs,
  });

  final MemoryKind kind;
  final String name;
  final String value;
  final List<String> evidenceRefs;
}

/// 从 signal 里提炼候选。
///
/// 现在只做两条规则，都基于行程（`kind == 'travel'`）：
///
/// | 规则 | 条件 | 产出 |
/// |---|---|---|
/// | 常去城市 | 同一城市在出发/到达里出现 ≥ [cityThreshold] 次 | fact / `出差常去城市` / 城市名 |
/// | 常住酒店品牌 | 同一品牌出现 ≥ [brandThreshold] 次 | preference / `常住酒店` / 品牌名 |
///
/// **常在地（家 / 公司）先扣掉**：用户 2026-12-02 的真机反馈就是这个坑 ——
/// 他家和工作都在北京，人在外地出差，回来的航班让"北京"成了"出差常去城市"。
/// 天天回的地方不是习惯，是生活。
///
/// 阈值定在 2：出现一次的事是"一次出差"，出现两次才像习惯。
List<MemoryCandidate> candidatesFromSignals(
  List<TodaySignal> signals, {
  int cityThreshold = 2,
  int brandThreshold = 2,
  KnownPlaces places = const KnownPlaces(),
}) {
  final cityRefs = <String, List<String>>{};
  final brandRefs = <String, List<String>>{};

  for (final signal in signals) {
    if (signal.kind != 'travel') continue;
    final payload = signal.payload;
    if (payload is! Map) continue;
    final ref = signal.id ?? '';
    if (ref.isEmpty) continue; // 没落库的 signal 不能当证据

    // 只统计**目的地**：出发地通常是你在的地方（家/公司/常驻城市），
    // 把它算进"出差常去城市"会把"我从深圳出发"读成"我常去深圳出差"。
    final destination = cityOf(payload['to'] as String?);
    if (destination != null && !places.isKnownCity(destination)) {
      cityRefs.putIfAbsent(destination, () => []).add(ref);
    }
    final brand = _hotelBrand(payload['place']);
    if (brand != null) brandRefs.putIfAbsent(brand, () => []).add(ref);
  }

  final out = <MemoryCandidate>[];
  for (final entry in cityRefs.entries) {
    if (entry.value.length < cityThreshold) continue;
    out.add(
      MemoryCandidate(
        kind: MemoryKind.fact,
        name: '出差常去城市',
        value: entry.key,
        evidenceRefs: entry.value.toSet().toList(),
      ),
    );
  }
  for (final entry in brandRefs.entries) {
    if (entry.value.length < brandThreshold) continue;
    out.add(
      MemoryCandidate(
        kind: MemoryKind.preference,
        name: '常住酒店',
        value: entry.key,
        evidenceRefs: entry.value.toSet().toList(),
      ),
    );
  }
  return out;
}

/// 常见连锁品牌。**只有命中词典才算品牌**。
///
/// 为什么不做"取末尾几个字"这类几何猜测：真机样本里"北京王府井希尔顿酒店"与
/// "北京国贸希尔顿酒店"会被截成"井希尔顿"和"贸希尔顿" —— 两个一次性品牌，
/// 既凑不到阈值，又会让人以为系统记住了什么奇怪的东西。
/// 记错品牌比记不住更糟，所以宁可不认。
const _hotelBrands = [
  '希尔顿', ' Hampton', '如家', '汉庭', '全季', '亚朵', '桔子', '维也纳',
  '锦江', '万豪', '喜来登', '洲际', '凯悦', '香格里拉', '威斯汀', '雅乐轩',
  '格林豪泰', '速8', '7天', '城市便捷', '丽枫', '喆啡', '美居', '诺富特',
];

/// 酒店品牌：命中词典就返回品牌名，否则 null（例如"南山某某酒店"这种单体店）。
String? _hotelBrand(Object? raw) {
  if (raw is! String) return null;
  final s = raw.trim();
  if (s.isEmpty) return null;
  for (final brand in _hotelBrands) {
    if (s.contains(brand)) return brand.trim();
  }
  return null;
}
