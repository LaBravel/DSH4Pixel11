// app/lib/today/collectors/travel_collector.dart
//
// 行程采集：把「短信」和「通知留存」两条来源的原文，交给 [parseTravelNotices] 归一化，
// 变成可落库的 signal。
//
// 为什么单开一个 collector（而不塞进 notice_collector）：两件事不同。
// 通知 collector 关心的是"今天收到多少条通知"（数量/打扰度）；
// 行程 collector 关心的是"有没有票"，而且优先信短信（航司/12306/酒店直发，措辞稳定）。
//
// 落库形状：一条 signal 一个行程，`kind='travel'`、`subjectId = TravelItem.dedupeKey`，
// payload 存 [TravelItem.toJson]。这样同一张票被多条通知重复推，靠唯一索引天然幂等
// （signal_store 的 (kind,subject,窗口) 去重）。
//
// 失败形状：与其它 collector 一致 —— 不抛；没权限返回 degraded + `TODAY_ERR_*_PERMISSION`。

import '../signal_store.dart';
import '../sources/today_source.dart';
import '../travel/travel_item.dart';
import '../travel/travel_parser.dart';
import '../travel/travel_places.dart';

/// 行程回溯窗口：14 天。
///
/// 比"今天"长得多，因为出差计划常常提前一两周订；但也不能无限长 ——
/// 半年前的机票出现在今天的早报里就是噪声。
const int travelLookbackMs = 14 * 24 * 60 * 60 * 1000;

class TravelCollector {
  const TravelCollector(this._source, {required this.clock});

  final TodaySource _source;
  final int Function() clock;

  /// 短信里的行程。没有 `READ_SMS` → degraded（早报里会写"缺短信权限"）。
  Future<TodayCollectOutcome> collectSms({required int sinceMs, required int nowMs}) async {
    final notices = await _source.travel.travelSms(sinceMs: sinceMs);
    if (notices == null) {
      return TodayCollectOutcome.degraded(TodayErr.smsPermission, detail: 'READ_SMS 未授权');
    }
    return _write(notices, nowMs);
  }

  /// 通知留存里的行程。没给通知使用权 → degraded。
  Future<TodayCollectOutcome> collectNotices({required int sinceMs, required int nowMs}) async {
    final notices = await _source.travel.travelNotices(sinceMs: sinceMs);
    if (notices == null) {
      return TodayCollectOutcome.degraded(TodayErr.noticePermission, detail: '通知使用权未授权');
    }
    return _write(notices, nowMs);
  }

  TodayCollectOutcome _write(List<TodayTravelNotice> notices, int nowMs) {
    if (notices.isEmpty) return const TodayCollectOutcome.empty();
    final parsed = parseTravelNotices(
      notices.map((n) => (text: n.text, title: n.title, pkg: n.source, atMs: n.atMs)),
    );
    // 只留**还没飞/还没住**的：真实短信里有一条 11-27 的航班提醒（今天 12-02），
    // 已经飞完的行程出现在"今天的行程"里就是噪声。
    final items = parsed.where((item) => isUpcoming(item, nowMs)).toList();
    if (items.isEmpty) return const TodayCollectOutcome.empty();
    final signals = [
      for (final item in items)
        TodaySignal(
          ts: item.capturedAtMs == 0 ? nowMs : item.capturedAtMs,
          capability: 'travel.ticket',
          capabilityVersion: 1,
          channel: item.sourcePackage == 'sms' ? TodaySource.travelSmsChannel : TodaySource.travelNoticeChannel,
          subjectKind: TodaySubjectKind.self,
          subjectId: item.dedupeKey,
          kind: 'travel',
          payload: item.toJson(),
          // 短信/通知的原文：身份字段（航班号/车次/酒店名）是硬信息，日期可能缺，
          // 所以置信度给 0.8 —— 比系统 API 低，比"猜"高。
          confidence: 0.8,
          ttlMs: travelLookbackMs,
          sensitivity: TodaySensitivity.personal,
          srcLocator: item.sourcePackage == 'sms' ? 'sms:inbox' : 'notification:${item.sourcePackage}',
          srcKind: 'uri',
          dedupeBucket: 'travel:${item.dedupeKey}',
        ),
    ];
    return TodayCollectOutcome.ok(signals);
  }
}

/// 把已落库的行程 signal 折成早报那一块的一句话（一行一条，最多 [maxLines] 条）。
///
/// 返回 `(note, error)`：
///   · note != null → 有行程，写得出来；
///   · error != null → 认不出，且能说清为什么（缺短信权限）；
///   · 两个都 null → 有权限但这两周没订票。
(String?, String?) travelNoteOf(
  List<TodaySignal> signals, {
  int maxLines = 5,
  int nowMs = 0,
  KnownPlaces places = const KnownPlaces(),
}) {
  if (signals.isEmpty) return (null, null);
  final items = <TravelItem>[];
  for (final signal in signals) {
    final item = travelItemOf(signal);
    if (item == null) continue;
    // 已经飞过/住完的不进早报。**这里必须再过滤一次**：采集时过滤只挡住"新写入"，
    // 而 signal 有 14 天 TTL —— 上周的机票会一直躺在库里，直到 TTL 到期。
    if (nowMs > 0 && !isUpcoming(item, nowMs)) continue;
    items.add(item);
  }
  if (items.isEmpty) return (null, null);
  // 目的地是家/公司时标出来：往返自己所在的城市不是"出差"。
  final lines = items
      .take(maxLines)
      .map((item) {
        final tag = places.tagOf(item.to);
        final suffix = switch (tag) {
          PlaceTag.home => '（家）',
          PlaceTag.work => '（公司）',
          null => '',
        };
        return '· ${item.line}$suffix';
      })
      .join('\n');
  final more = items.length > maxLines ? '\n（还有 ${items.length - maxLines} 条未列）' : '';
  return ('$lines$more', null);
}

/// 这条行程是不是"还没发生"。
///
/// 只按 月日 判（通知里没有年份）：比今天早 → 已经过去。跨年只有一种情况要放回来：
/// 12 月底看到的 1/2 月行程。别的"比今天早"都算过去，不做无根据的年份猜测。
bool isUpcoming(TravelItem item, int nowMs) {
  final month = item.month;
  final day = item.day;
  if (month == null || day == null) return true; // 没日期：不判过去
  final now = DateTime.fromMillisecondsSinceEpoch(nowMs);
  final today = DateTime(now.year, now.month, now.day);
  final sameYear = DateTime(now.year, month, day);
  if (!sameYear.isBefore(today)) return true;
  // 跨年：12 月底 / 1 月初
  final rollover = now.month >= 11 && month <= 2;
  return rollover;
}

/// signal → [TravelItem]（只恢复早报要用的字段；原文保留）。
TravelItem? travelItemOf(TodaySignal signal) {
  final payload = signal.payload;
  final kind = switch (payload['kind']) {
    'flight' => TravelKind.flight,
    'train' => TravelKind.train,
    'hotel' => TravelKind.hotel,
    _ => TravelKind.other,
  };
  return TravelItem(
    kind: kind,
    sourcePackage: (payload['source'] as String?) ?? signal.channel,
    capturedAtMs: signal.ts,
    rawText: (payload['rawText'] as String?) ?? '',
    code: payload['code'] as String?,
    from: payload['from'] as String?,
    to: payload['to'] as String?,
    place: payload['place'] as String?,
    month: (payload['month'] as num?)?.toInt(),
    day: (payload['day'] as num?)?.toInt(),
    clock: payload['clock'] as String?,
  );
}
