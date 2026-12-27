// app/lib/today/travel/travel_parser.dart
//
// 从**通知正文**里认出机票 / 车票 / 酒店。
//
// 输入形状是真实通知：航旅纵横、携程、飞猪、去哪儿、美团、12306 各自一套措辞，
// 长短不一，还夹着订单号、价格、"点击查看"之类噪声。所以这里只做三件事：
//   1. 判类型（航班 / 车次 / 酒店）；
//   2. 抓**编号**（航班号 / 车次）或**酒店名** —— 这两样是行程的身份；
//   3. 抓月日 + 时分（有就抓，没有就留 null）。
//
// 三条纪律：
//   · **认不准就返回 null**，宁可漏一条也不要编一条行程；
//   · 结构化字段尽量少，原文一定保留（`TravelItem.rawText`），早报里让模型读原文兜底；
//   · 只认"像订单确认"的通知：纯广告（"机票低至 99"）不许进 —— 靠"已有编号/日期"卡住。
//
// 例子（测试里都有）：
//   "您的MU5137航班将于12月3日 08:30从深圳宝安T3起飞…"        → flight MU5137 12-3 08:30
//   "【携程】12月3日 CZ3456 深圳-北京 已出票，起飞08:30"        → flight CZ3456 深圳→北京
//   "您已购12月3日G1234次 深圳北站09:00开"                     → train G1234 09:00
//   "【美团】深圳南山希尔顿酒店 12月3日入住，12月5日离店"        → hotel 深圳南山希尔顿

import 'travel_item.dart';

/// 航班号：**两位字母** + 3–4 位数字（`MU5137` / `CZ3456`），或数字+字母（`3U8888` / `9C8901`）。
///
/// 必须两位字母：`深圳宝安T3` 里的 `T3` 是航站楼，一个字母+数字不是航班号（真机样本撞上过）。
final _flightCode = RegExp(r'(?<![A-Z0-9])([A-Z]{2}\d{3,4}|[0-9][A-Z]\d{3,4})(?![0-9])');

/// 车次：G/D/C/Z/T/K/Y + **2–4 位**数字（高铁/动车/直达/特快/快速/旅游）。
///
/// 同样两条约束：前面不能是字母（`CZ3456` 里的 `Z3456` 是航班号），
/// 并且至少两位数字（`T3` 是航站楼）。`G1` 这种一位数车次认不出来 —— 宁可漏。
final _trainCode = RegExp(r'(?<![A-Z0-9])([GDCZTKY]\d{2,4})(?![0-9])');

/// 月日：`12月3日` / `12-03` / `12/3` / `2026-12-03`。
final _monthDay = RegExp(r'(?:(\d{4})[-/年])?(\d{1,2})\s*[-/月]\s*(\d{1,2})');

/// 时分：`08:30`。
final _clock = RegExp(r'\b([01]?\d|2[0-3]):([0-5]\d)\b');

/// 航线/线路：`深圳-北京` / `深圳→北京` / ``从北京大兴到泉州晋江``。
final _route = RegExp(r'([\u4e00-\u9fa5]{2,12}?)\s*(?:-|—|→|至|到)\s*([\u4e00-\u9fa5]{2,12})');

/// 酒店名：`……酒店`（含 民宿 / 客栈 / 公寓 / 大酒店）。
final _hotelName = RegExp(r'([\u4e00-\u9fa5A-Za-z0-9·]{2,20}(?:大酒店|酒店|民宿|客栈|公寓))');

/// 酒店的"订单语境"：没有这些词就不是订房短信（真机样本里有一张移动权益短信，
/// 正文提到"酒店景区优惠"，被老版本当成了酒店订单）。
const _hotelOrderWords = ['入住', '离店', '退房', '间夜', '订单', '预订成功', '已预订'];

/// 营销词：出现这些且没有明确订单语境时，一律当广告。
const _promoWords = ['权益', '优惠', '礼遇', '盲盒', '抽奖', '大奖', '红包', '券', '积分', '活动', '会员'];

const _flightWords = ['航班', '机票', '登机', '值机', '起飞', '中转', '航站楼'];
const _trainWords = ['车次', '高铁', '动车', '火车', '列车', '铁路', '二等座', '一等座', '候补'];
const _hotelWords = ['酒店', '入住', '离店', '退房', '间夜', '民宿', '客栈'];

/// 一条通知 → 一条行程；不像行程就 null。
TravelItem? parseTravelNotice({
  required String text,
  required String sourcePackage,
  required int capturedAtMs,
  String? title,
}) {
  final body = text.trim();
  if (body.length < 6) return null;
  // 标题也算正文的一部分：有的 App 把关键信息放标题（"MU5137 已出票"）。
  final all = title == null || title.trim().isEmpty ? body : '${title.trim()} $body';

  final kind = _kindOf(all);
  if (kind == null) return null;

  final code = switch (kind) {
    TravelKind.flight => _firstMatch(_flightCode, all),
    TravelKind.train => _firstMatch(_trainCode, all),
    _ => null,
  };
  final hotel = kind == TravelKind.hotel ? _hotelNameOf(all) : null;
  final (:month, :day) = _monthDayOf(all);
  final clock = _clockOf(all);
  final (:from, :to) = _routeOf(all);

  // 身份都没有（既没编号也没酒店名）：不算行程，顶多是广告或"行程提醒"。
  if (code == null && hotel == null) return null;
  // 一个日期/时间都没有：无法安排，也不收（例如"您有一张未使用的机票"）。
  final dated = month != null || clock != null;
  if (!dated) return null;

  return TravelItem(
    kind: kind,
    sourcePackage: sourcePackage,
    capturedAtMs: capturedAtMs,
    rawText: body,
    code: code,
    from: kind == TravelKind.hotel ? null : from,
    to: kind == TravelKind.hotel ? null : to,
    place: hotel,
    month: month,
    day: day,
    clock: clock,
  );
}

TravelKind? _kindOf(String all) {
  bool has(List<String> words) => words.any(all.contains);

  final hotel = has(_hotelWords);
  final flightWord = has(_flightWords);
  final trainWord = has(_trainWords);
  // 编号也是证据：12306 的"您已购12月3日G1234次"里一个"车次"字样都没有。
  // 车次先判：`CZ3456` 这类航班号里含 `Z3456`，反过来不会。
  final trainCode = _trainCode.hasMatch(all);
  final flightCode = _flightCode.hasMatch(all);

  if (hotel) {
    // 酒店必须带"订单语境"：真机样本里中国移动的权益短信提到"酒店景区优惠"，
    // 既没入住也没订单，却被当成了酒店订单。宁可漏一条，也不要把广告写成行程。
    final order = has(_hotelOrderWords);
    final promo = has(_promoWords);
    if (!order) return null;
    if (promo && !has(const ['入住', '离店', '退房'])) return null;
  }

  if (hotel && !trainWord && !trainCode && !flightWord) return TravelKind.hotel;
  if (trainWord || trainCode) return TravelKind.train;
  if (flightWord || flightCode) return TravelKind.flight;
  if (hotel) return TravelKind.hotel;
  return null;
}

/// 酒店名。通知里常带"您预订的""订单"之类前缀，去掉再存。
String? _hotelNameOf(String text) {
  final raw = _firstMatch(_hotelName, text);
  if (raw == null) return null;
  var name = raw.trim();
  for (final lead in const ['您已预订的', '您预订的', '您已预订', '预订的', '已预订', '预订', '订单', '您', '的']) {
    if (name.startsWith(lead) && name.length > lead.length + 3) {
      name = name.substring(lead.length).trim();
      break;
    }
  }
  return name;
}

String? _firstMatch(RegExp pattern, String text) {
  final match = pattern.firstMatch(text);
  if (match == null) return null;
  return match.group(1) ?? match.group(0);
}

({int? month, int? day}) _monthDayOf(String text) {
  for (final match in _monthDay.allMatches(text)) {
    final month = int.tryParse(match.group(2) ?? '');
    final day = int.tryParse(match.group(3) ?? '');
    if (month == null || day == null) continue;
    if (month < 1 || month > 12 || day < 1 || day > 31) continue;
    return (month: month, day: day);
  }
  return (month: null, day: null);
}

String? _clockOf(String text) {
  final match = _clock.firstMatch(text);
  if (match == null) return null;
  final hour = match.group(1)!.padLeft(2, '0');
  return '$hour:${match.group(2)}';
}

/// 航线：只认"两个字以上的中文 - 中文"。`深圳北-北京西` 保留全称。
({String? from, String? to}) _routeOf(String text) {
  for (final match in _route.allMatches(text)) {
    final from = _cleanPlace(match.group(1));
    final to = _cleanPlace(match.group(2));
    if (from == null || to == null) continue;
    return (from: from, to: to);
  }
  return (from: null, to: null);
}

/// 地名清洗。真实短信里长这样：
///   `您2026-11-27泉州到北京的NS1234航班`   → from=泉州, to=北京的（要剥尾「的」）
///   `您预订的从北京大兴到泉州晋江，KN5678`  → from=您预订的从北京大兴（要剥前缀）
const _placePrefixes = ['您预订的从', '您预订的', '预订的从', '预订的', '本次从', '从', '自', '由'];

String? _cleanPlace(String? raw) {
  if (raw == null) return null;
  var s = raw.trim();
  for (final prefix in _placePrefixes) {
    if (s.startsWith(prefix) && s.length > prefix.length + 1) {
      s = s.substring(prefix.length).trim();
      break;
    }
  }
  while (s.endsWith('的') && s.length > 2) {
    s = s.substring(0, s.length - 1).trim();
  }
  if (s.length < 2) return null;
  // 日期形状会被 `-` 误伤（`12-3`），纯数字地名不存在。
  if (RegExp(r'^\d+$').hasMatch(s)) return null;
  // 清洗完还是营销/客套话，说明这条"航线"是误匹配。
  if (_promoWords.any(s.contains) || s.contains('您') || s.contains('预订')) return null;
  return s;
}

/// 一批通知 → 行程列表（按 [TravelItem.dedupeKey] 去重，保留最早抓到的那条）。
List<TravelItem> parseTravelNotices(Iterable<({String text, String? title, String pkg, int atMs})> notices) {
  final seen = <String, TravelItem>{};
  for (final notice in notices) {
    final item = parseTravelNotice(
      text: notice.text,
      title: notice.title,
      sourcePackage: notice.pkg,
      capturedAtMs: notice.atMs,
    );
    if (item == null) continue;
    final key = item.dedupeKey;
    final kept = seen[key];
    if (kept == null || item.capturedAtMs < kept.capturedAtMs) seen[key] = item;
  }
  final items = seen.values.toList()..sort(_byWhen);
  return items;
}

/// 排序：有月日的在前（按 月 日 时分），没月日的按抓到时间。跨年不去猜，月日顺序即可。
int _byWhen(TravelItem a, TravelItem b) {
  final ma = a.month, mb = b.month;
  if (ma != null && mb != null) {
    final byMonth = ma.compareTo(mb);
    if (byMonth != 0) return byMonth;
    final byDay = (a.day ?? 0).compareTo(b.day ?? 0);
    if (byDay != 0) return byDay;
    return (a.clock ?? '').compareTo(b.clock ?? '');
  }
  if (ma != null) return -1;
  if (mb != null) return 1;
  return a.capturedAtMs.compareTo(b.capturedAtMs);
}
