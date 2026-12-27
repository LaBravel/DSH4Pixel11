// app/lib/today/collectors/notice_collector.dart
//
// 采集器 3/3：通知 → `notice.batch`（按包聚合）+ `notice.sample`（逐条样本）信号。
//
// 对应文档：
//   design/06-today-channel-protocol.md §`notices.since`（samples ≤20、title ≤120 字、
//     不含通知正文全文）
//   design/02-channels.md 隐私口径（通知只留包名/标题/时间，不留正文）
//   design/03-arch.md §3.2 Channel `notice.listener`
//                    §4 Signal  可读形态：包名 + 标题 + 时间
//
// 依赖通道方法：`notices.since {sinceMs}`。
// 依赖权限：通知使用权（`NotificationListenerService` 已授权且已绑定）。
//   未授权 → 通道返回 `null` → degraded（TODAY_ERR_NOTICE_PERMISSION），不写 0 行。
//
// 失败返回：全部走 [TodayCollectOutcome]，不抛异常。
//
// 幂等（两类信号口径不同，别混）：
//   · `notice.batch`  聚合：窗口=[sinceMs, now)，去重桶=`batch:<since>-<now>` → 同窗口覆盖
//   · `notice.sample` 事件：**没有窗口**（window=0），去重桶=`pkg|title|atMs` 摘要
//     → 同一条通知被两次 `notices.since` 覆盖上报时不会重复堆行（协议方是"自上次以来"，
//     重叠区间是正常现象，所以这里必须靠摘要去重，不能靠窗口）

import '../signal_store.dart';
import '../sources/today_source.dart';

final class NoticeCollector {
  NoticeCollector(this._source, {int Function()? clock}) : _clock = clock;

  final TodaySource _source;
  final int Function()? _clock;

  static const capability = 'notice.read';
  static const capabilityVersion = 1;
  static const batchKind = 'notice.batch';
  static const sampleKind = 'notice.sample';

  /// 协议 L74：samples 最多 20 条；title 截断到 120 字（Kotlin 侧已截，这里再兜一次）。
  static const maxSamples = 20;
  static const maxTitleChars = 120;
  static const maxPkgChars = 128;

  int _now() => _clock?.call() ?? DateTime.now().millisecondsSinceEpoch;

  /// 采"自 [sinceMs] 以来的通知"。`nowMs` 只影响聚合窗口的右边界与信号 ts。
  Future<TodayCollectOutcome> collectSince({required int sinceMs, int? nowMs}) async {
    final at = nowMs ?? _now();
    if (sinceMs <= 0 || sinceMs > at) {
      return const TodayCollectOutcome.degraded(TodayErr.badArgument, detail: 'notices.since 的 sinceMs 必须 >0 且不晚于现在');
    }
    final reply = await _source.notice.noticesSince(sinceMs: sinceMs);
    if (!reply.ok) {
      return TodayCollectOutcome.degraded(reply.code ?? TodayErr.noticePermission, detail: reply.message);
    }
    final batch = reply.value;
    if (batch == null) {
      return const TodayCollectOutcome.degraded(TodayErr.noticePermission, detail: '通道返回 null 但没有错误码');
    }
    if (batch.isEmpty) {
      return const TodayCollectOutcome.empty(detail: '这段时间没有新通知');
    }

    final signals = <TodaySignal>[
      // ① 聚合：只有计数，没有标题（适合早报直接引用"哪个 app 在吵"）。
      TodaySignal(
        ts: at,
        capability: capability,
        capabilityVersion: capabilityVersion,
        channel: TodaySource.noticeChannel,
        subjectKind: TodaySubjectKind.device,
        subjectId: 'local-device',
        kind: batchKind,
        payload: {
          'count': batch.count,
          'byPackage': [
            for (final entry in batch.byPackage.take(maxSamples))
              {'pkg': _cut(entry.pkg, maxPkgChars), 'count': entry.count},
          ],
          'sinceMs': sinceMs,
          'toMs': at,
        },
        confidence: 0.9,
        ttlMs: _ttlHour,
        sensitivity: TodaySensitivity.personal,
        srcLocator: 'notification-listener:since',
        srcKind: 'uri',
        dedupeBucket: 'batch:$sinceMs-$at',
        windowStartMs: sinceMs,
        windowEndMs: at,
      ),
      // ② 逐条样本：事件型，靠摘要幂等（见文件头）。
      for (final sample in batch.samples.take(maxSamples))
        TodaySignal(
          ts: at,
          capability: capability,
          capabilityVersion: capabilityVersion,
          channel: TodaySource.noticeChannel,
          subjectKind: TodaySubjectKind.package,
          subjectId: _cut(sample.pkg, maxPkgChars),
          kind: sampleKind,
          payload: {
            'pkg': _cut(sample.pkg, maxPkgChars),
            'title': _cut(sample.title, maxTitleChars),
            'atMs': sample.atMs,
          },
          confidence: 0.8,
          ttlMs: _ttlHour,
          // 通知标题是个人信息；正文没有进通道（协议 L75），所以不可能是 secret。
          sensitivity: TodaySensitivity.personal,
          srcLocator: 'notification-listener:sample',
          srcKind: 'uri',
          dedupeBucket:
              'sample:${_cut(sample.pkg, maxPkgChars)}|'
              '${_cut(sample.title, maxTitleChars)}|${sample.atMs}',
          windowStartMs: 0,
          windowEndMs: 0,
        ),
    ];

    return TodayCollectOutcome.ok(signals, detail: 'samples=${batch.samples.length} count=${batch.count}');
  }

  /// 通知的 TTL 取 1 小时：够一次早报消费，过后不该再被当成"现在"（arch §4.1 的 TTL 约定）。
  static const _ttlHour = 3600 * 1000;

  static String _cut(String value, int max) => value.length <= max ? value : value.substring(0, max);
}
