// app/lib/today/sources/travel_source.dart
//
// 行程数据的两条来源，都在 Kotlin 侧：
//   · `travel.sms`     —— 行程短信（`READ_SMS`，危险权限，用户自己在系统设置里开）
//   · `travel.notices` —— 通知留存（`NoticeListener` 命中关键词后落盘，通知使用权）
//
// 为什么需要两条：机票/酒店的**确认短信**最准（航司、12306、酒店直发），但有些订单
// 只发 App 推送（飞猪、去哪儿、美团的站内通知）。两条都收，再用同一个解析器
// （`travel/travel_parser.dart`）归一化。
//
// 失败形状与其它源一致：`List?`，**null = 读不到（没权限）**，空列表 = 有权限但没命中。
// 这个区分很重要：早报里"缺短信权限"和"这段时间没订票"必须写得不一样。

/// 一条原始行程记录（还没解析）。
final class TodayTravelNotice {
  const TodayTravelNotice({
    required this.source,
    required this.text,
    required this.atMs,
    this.title,
  });

  /// `'sms'` 或来源包名（`com.taobao.trip`）。
  final String source;
  final String? title;
  final String text;
  final int atMs;

  static TodayTravelNotice? fromWire(Object? wire, {String fallbackSource = 'unknown'}) {
    if (wire is! Map) return null;
    final text = (wire['text'] as String?)?.trim();
    if (text == null || text.isEmpty) return null;
    return TodayTravelNotice(
      source: (wire['pkg'] as String?) ?? (wire['source'] as String?) ?? fallbackSource,
      title: (wire['title'] as String?)?.trim(),
      text: text,
      atMs: (wire['atMs'] as num?)?.toInt() ?? 0,
    );
  }
}

abstract interface class TravelSource {
  /// 行程短信；null = 没有 `READ_SMS`。
  Future<List<TodayTravelNotice>?> travelSms({required int sinceMs, int limit});

  /// 行程通知留存；null = 通知使用权没给。
  Future<List<TodayTravelNotice>?> travelNotices({required int sinceMs, int limit});
}

/// 走 `dsh/today` 的真实实现。
class ChannelTravelSource implements TravelSource {
  const ChannelTravelSource(this._invoke);

  final Future<Object?> Function(String method, Map<String, Object?> args) _invoke;

  @override
  Future<List<TodayTravelNotice>?> travelSms({required int sinceMs, int limit = 200}) =>
      _read('travel.sms', sinceMs, limit, 'sms');

  @override
  Future<List<TodayTravelNotice>?> travelNotices({required int sinceMs, int limit = 200}) =>
      _read('travel.notices', sinceMs, limit, 'unknown');

  Future<List<TodayTravelNotice>?> _read(String method, int sinceMs, int limit, String fallback) async {
    try {
      final wire = await _invoke(method, {'sinceMs': sinceMs, 'limit': limit});
      if (wire is! List) return null; // null / 非列表 = 读不到
      return [
        for (final row in wire) ?TodayTravelNotice.fromWire(row, fallbackSource: fallback),
      ];
    } on Object {
      return null;
    }
  }
}

/// 测试与 demo 用。
class FakeTravelSource implements TravelSource {
  FakeTravelSource({this.sms, this.notices, this.channelAbsent = false});

  /// null = 模拟"没权限"；给空列表 = 有权限但没命中。
  final List<TodayTravelNotice>? sms;
  final List<TodayTravelNotice>? notices;
  final bool channelAbsent;

  @override
  Future<List<TodayTravelNotice>?> travelSms({required int sinceMs, int limit = 200}) async =>
      channelAbsent ? null : sms;

  @override
  Future<List<TodayTravelNotice>?> travelNotices({required int sinceMs, int limit = 200}) async =>
      channelAbsent ? null : notices;
}
