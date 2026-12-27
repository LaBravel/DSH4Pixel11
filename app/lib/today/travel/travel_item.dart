// app/lib/today/travel/travel_item.dart
//
// 一条**行程**：从通知里认出来的机票 / 车票 / 酒店。
//
// 为什么是通知而不是"读 App 数据"：去哪儿、飞猪、美团、12306 的订单都在各自私有目录里，
// 除非 root 否则读不到；但它们**一定会给自己发通知**（出票、值机、入住提醒），
// 而通知正文是用户把「通知使用权」给它之后就能拿到的 —— 这是唯一不需要新权限、
// 也不需要 root 的正路。
//
// 字段刻意保守：认不出来就留 null，绝不猜。猜错一个酒店名，行程就是错的。

/// 行程类型。
enum TravelKind {
  flight,
  train,
  hotel,

  /// 认得出像行程、但分不清类型（例如只说"行程提醒"没给车次/航班号）。
  other,
}

/// 一条行程。[rawText] 一定保留 —— 结构化字段认不全时，让模型读原文。
final class TravelItem {
  const TravelItem({
    required this.kind,
    required this.sourcePackage,
    required this.capturedAtMs,
    required this.rawText,
    this.code,
    this.from,
    this.to,
    this.place,
    this.month,
    this.day,
    this.clock,
  });

  final TravelKind kind;

  /// 哪条通知给的（`com.taobao.trip` / `com.meituan...`），用来在早报里注明来源。
  final String sourcePackage;

  /// 通知到达时间（不是出发时间）。
  final int capturedAtMs;

  /// 原文。**永远保留**。
  final String rawText;

  /// 航班号 / 车次（`MU5137` / `G1234`）。
  final String? code;

  /// 出发地（城市或车站）。
  final String? from;

  /// 目的地。
  final String? to;

  /// 酒店名（`深圳南山希尔顿`）。
  final String? place;

  /// 行程日（本地，月份 1–12）。年份不存：通知里通常没有，跨年由调用方按"最近的将来"补。
  final int? month;
  final int? day;

  /// 时间点原文（`08:30`）。不解析成时间戳：同一天 + 时分足够表达，且不会因时区算错。
  final String? clock;

  /// 去重键：同一张票会被多条通知重复推（出票 / 值机 / 提醒）。
  ///
  /// 用"类型 + 编号（或酒店名）+ 月日"，而不是原文 —— 原文每条都不同。
  String get dedupeKey {
    final what = code ?? place ?? 'unknown';
    final when = (month != null && day != null) ? '$month-$day' : '';
    return '${kind.name}|$what|$when';  }

  /// 一行人话，给早报直接用。
  String get line {
    final when = switch ((month, day, clock)) {
      (final m?, final d?, final c?) => '$m月$d日 $c',
      (final m?, final d?, null) => '$m月$d日',
      _ => null,
    };
    final what = switch (kind) {
      TravelKind.flight => code == null ? '航班' : '航班 $code',
      TravelKind.train => code == null ? '车次' : '车次 $code',
      TravelKind.hotel => place == null ? '酒店' : place!,
      TravelKind.other => '行程',
    };
    final route = (from != null && to != null) ? ' $from→$to' : (place != null && kind != TravelKind.hotel ? ' $place' : '');
    return [when, what, route.trim()].whereType<String>().where((s) => s.isNotEmpty).join(' · ');
  }

  Map<String, Object?> toJson() => {
    'kind': kind.name,
    'code': code,
    'from': from,
    'to': to,
    'place': place,
    'month': month,
    'day': day,
    'clock': clock,
    'source': sourcePackage,
    'capturedAtMs': capturedAtMs,
    'rawText': rawText,
  };
}
