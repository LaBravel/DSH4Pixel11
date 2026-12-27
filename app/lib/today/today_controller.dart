// app/lib/today/today_controller.dart
//
// 把「通道 → 采集器 → today.sqlite」串起来的那一层：riverpod Notifier + 一次采集的编排。
//
// 这一层是全局「记忆」的数据来源：采集出的 signal（行程 / 使用 / 健康 / 通知）落 today.sqlite；
// 行程 signal 还会被 memory_candidates 的规则用来提议「出差常去城市 / 常住酒店」。
// 早报（brief）与每轮注入已删除：记忆只在日常生活话题里由 daily-info 技能主动查询（today_data MCP）。
//
// 失败返回：本层**不抛到 UI**。一次采集的结局记在 [TodayState.lastOutcome] 与
//   `today_run`（state=ok|degraded|failed, error=TODAY_ERR_*），单条通道降级不影响其它通道。

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import 'collectors/health_collector.dart';
import 'collectors/notice_collector.dart';
import 'collectors/travel_collector.dart';
import 'collectors/usage_collector.dart';
import 'signal_store.dart';
import 'sources/today_source.dart';
import 'today_channel.dart';
import 'today_db.dart';

// ---------------------------------------------------------------------------
// Provider 接缝（测试与真机只换这几个）
// ---------------------------------------------------------------------------

/// 通道实现。测试里 override 成 `FakeTodaySource` / 自建 `TodaySource`。
final todaySourceProvider = Provider<TodaySource>((ref) => MethodChannelTodaySource().toTodaySource());

/// today.sqlite 的路径：`<applicationSupport>/today/today.sqlite`。
final todayDbPathProvider = FutureProvider<String>((ref) async {
  final support = await getApplicationSupportDirectory();
  return '${support.path}${Platform.pathSeparator}today${Platform.pathSeparator}${TodayDb.fileName}';
});

/// 库（含迁移）。App 生命周期内一个实例。
final todayStoreProvider = FutureProvider<TodaySignalStore>((ref) async {
  final path = await ref.watch(todayDbPathProvider.future);
  _assertNotMemoryDb(path);
  final store = TodaySignalStore.openAt(path);
  ref.onDispose(store.close);
  return store;
});

/// 采集编排。
final todayControllerProvider = NotifierProvider<TodayController, TodayState>(TodayController.new);

/// 把"手滑写成记忆库"变成启动即失败，而不是悄悄变成第二个写入者。
void _assertNotMemoryDb(String path) {
  final name = path.split(Platform.pathSeparator).last;
  if (name == 'memory.sqlite') {
    throw TodayDbException('TODAY_ERR_DB_OPEN', '采集库不允许打开 memory.sqlite（那是记忆库）');
  }
}

// ---------------------------------------------------------------------------
// 状态
// ---------------------------------------------------------------------------

/// 一次采集的摘要（UI 与日志都用它，不含任何采集内容）。
final class TodayRunSummary {
  const TodayRunSummary({
    required this.runId,
    required this.state,
    required this.written,
    required this.channels,
    this.idleReason,
    this.error,
    this.atMs = 0,
  });

  const TodayRunSummary.skipped(this.idleReason, {this.atMs = 0})
    : runId = null,
      state = 'skipped',
      written = 0,
      channels = const {},
      error = null;

  final String? runId;

  /// 'ok' | 'degraded' | 'failed' | 'skipped'
  final String state;
  final int written;

  /// channel → 'ok' | 'empty' | `TODAY_ERR_*`
  final Map<String, String> channels;
  final String? idleReason;
  final String? error;
  final int atMs;

  bool get ok => state == 'ok' || state == 'skipped';

  Map<String, Object?> toJson() => {
    'runId': runId,
    'state': state,
    'written': written,
    'channels': channels,
    'idleReason': idleReason,
    'error': error,
    'atMs': atMs,
  };
}

final class TodayState {
  const TodayState({
    this.ready = false,
    this.busy = false,
    this.busySinceMs,
    this.signalCount = 0,
    this.lastOutcome,
    this.openError,
  });

  final bool ready;
  final bool busy;

  /// `busy` 变 true 的时刻。用来判断这个"忙"是不是已经成了僵尸。
  final int? busySinceMs;

  /// today_signal 当前行数（UI 的"共 N 条"）。
  final int signalCount;
  final TodayRunSummary? lastOutcome;

  /// 库打不开（迁移失败/权限）时的一句话；模块整体降级，不影响 App 其余部分。
  final String? openError;

  TodayState copyWith({
    bool? ready,
    bool? busy,
    int? busySinceMs,
    bool clearBusySince = false,
    int? signalCount,
    TodayRunSummary? lastOutcome,
    String? openError,
  }) => TodayState(
    ready: ready ?? this.ready,
    busy: busy ?? this.busy,
    busySinceMs: clearBusySince ? null : (busySinceMs ?? this.busySinceMs),
    signalCount: signalCount ?? this.signalCount,
    lastOutcome: lastOutcome ?? this.lastOutcome,
    openError: openError ?? this.openError,
  );
}

// ---------------------------------------------------------------------------
// 编排
// ---------------------------------------------------------------------------

class TodayController extends Notifier<TodayState> {
  /// 通知的 `notices.since` 回看窗口：P1 固定 6 小时（通知 TTL 1 小时，留足重叠以防丢）。
  static const noticeLookbackMs = 6 * 3600 * 1000;

  /// `busy` 超过 [_busyStaleMs] 视为僵尸（见 [TodayState.busySinceMs]）。
  static const int _busyStaleMs = 60 * 1000;

  @override
  TodayState build() => const TodayState();

  bool _busyExpired(int nowMs) {
    final since = state.busySinceMs;
    if (since == null) return true; // 老状态没有时间戳：当作已失效，别把用户锁死
    return nowMs - since > _busyStaleMs;
  }

  /// 打开库并读一次行数。可重复调用（幂等）。
  Future<void> ensureReady() async {
    if (state.ready) return;
    try {
      final TodaySignalStore store = await ref.read(todayStoreProvider.future);
      state = state.copyWith(ready: true, signalCount: store.count());
    } on TodayDbException catch (error) {
      state = state.copyWith(openError: error.message, ready: false);
    } catch (error) {
      state = state.copyWith(openError: '$error', ready: false);
    }
  }

  /// 采一轮：采集器 → 单事务落库 → today_run / today_channel_health。
  ///
  /// [force] 由调用方示意（"现在采一次"），[atMs] 让测试注入固定"现在"。
  Future<TodayRunSummary> collectNow({bool force = false, int? atMs}) async {
    final now = atMs ?? DateTime.now().millisecondsSinceEpoch;
    if (state.busy && !_busyExpired(now)) {
      return TodayRunSummary.skipped('busy', atMs: now);
    }

    state = state.copyWith(busy: true, busySinceMs: now);
    try {
      await ensureReady();
      final TodaySignalStore store = await ref.read(todayStoreProvider.future);
      final TodaySource source = ref.read(todaySourceProvider);
      final runId = store.startRun(startedAtMs: now, trigger: force ? 'manual' : 'scheduled');

      final channels = <String, String>{};
      final signals = <TodaySignal>[];
      String? firstError;

      /// 通道健康快照：**在进采集循环之前取一次**，用来判断"这条通道还在冷却吗"。
      final healthBefore = store.healthSnapshot();

      Future<void> runChannel(String channel, Future<TodayCollectOutcome> Function() collect) async {
        final cooling = healthBefore[channel];
        if (cooling != null && cooling.coolingAt(now)) {
          channels[channel] = TodayErr.channelCooling;
          firstError ??= TodayErr.channelCooling;
          return; // 不调采集器，也不再记一次失败（冷却期本身就是"上次失败"的延续）
        }
        TodayCollectOutcome outcome;
        try {
          outcome = await collect();
        } catch (error) {
          // 采集器本身不该抛；真抛了也只降级这一条通道。
          outcome = TodayCollectOutcome.degraded(TodayErr.internal, detail: '$error');
        }
        channels[channel] = outcome.code ?? outcome.state.name;
        if (outcome.code != null) {
          firstError ??= outcome.code;
          await store.recordHealth(channel, ok: false, nowMs: now, error: outcome.code);
        } else {
          await store.recordHealth(channel, ok: true, nowMs: now);
        }
        signals.addAll(outcome.signals);
      }

      // 各条通道互不阻塞彼此的降级：一条 degraded 不影响另外几条。
      await runChannel(TodaySource.usageChannel, () => UsageCollector(source, clock: () => now).collectDay(nowMs: now));
      await runChannel(
        TodaySource.healthChannel,
        () => HealthCollector(source, clock: () => now).collectDay(nowMs: now),
      );
      await runChannel(
        TodaySource.noticeChannel,
        () => NoticeCollector(source, clock: () => now).collectSince(sinceMs: now - noticeLookbackMs, nowMs: now),
      );

      // 行程：短信（最准）+ 通知留存。两条分开记 channel，记忆候选的 provenance 才说得清来源。
      await runChannel(
        TodaySource.travelSmsChannel,
        () => TravelCollector(source, clock: () => now).collectSms(sinceMs: now - travelLookbackMs, nowMs: now),
      );
      await runChannel(
        TodaySource.travelNoticeChannel,
        () => TravelCollector(source, clock: () => now).collectNotices(sinceMs: now - travelLookbackMs, nowMs: now),
      );

      // 单事务落库（幂等：同窗口覆盖）。写失败也只是 degraded，不是崩溃。
      final receipt = await store.write(signals);
      if (!receipt.ok) firstError ??= receipt.error;

      final state0 = receipt.ok ? (firstError == null ? 'ok' : 'degraded') : 'failed';
      store.finishRun(
        runId,
        endedAtMs: now,
        state: state0,
        error: firstError,
        trace: channels.entries.map((e) => '${e.key}=${e.value}').join(','),
      );
      final summary = TodayRunSummary(
        runId: runId,
        state: state0,
        written: receipt.written,
        channels: channels,
        error: firstError,
        atMs: now,
      );
      state = state.copyWith(busy: false, clearBusySince: true, ready: true, signalCount: store.count(), lastOutcome: summary);
      return summary;
    } on TodayDbException catch (error) {
      state = state.copyWith(busy: false, clearBusySince: true, openError: error.message);
      return TodayRunSummary(
        runId: null,
        state: 'failed',
        written: 0,
        channels: const {},
        error: error.code,
        atMs: now,
      );
    } catch (error) {
      state = state.copyWith(busy: false, clearBusySince: true);
      return TodayRunSummary(
        runId: null,
        state: 'failed',
        written: 0,
        channels: const {},
        error: TodayErr.internal,
        atMs: now,
      );
    }
  }

  /// 逐条看回来（signals 页用）。默认最近 200 条。
  Future<List<TodaySignal>> recentSignals({String? kind, int limit = 200}) async {
    final TodaySignalStore store = await ref.read(todayStoreProvider.future);
    return store.query(kind: kind, limit: limit);
  }

  /// 用户点"删掉这类数据"。返回删掉的行数。
  Future<int> deleteSignals({String? kind, String? channel, String? subjectId}) async {
    final TodaySignalStore store = await ref.read(todayStoreProvider.future);
    final removed = await store.delete(kind: kind, channel: channel, subjectId: subjectId);
    state = state.copyWith(signalCount: store.count());
    return removed;
  }

  /// TTL 清理（保留期见 signal_store.purge）。
  Future<int> purge() async {
    final TodaySignalStore store = await ref.read(todayStoreProvider.future);
    final removed = await store.purge(DateTime.now().millisecondsSinceEpoch);
    state = state.copyWith(signalCount: store.count());
    return removed;
  }

  /// 拉起系统权限页（ui 的"去开启"按钮）。
  Future<bool> openSettings(TodaySettingsPage page) => ref.read(todaySourceProvider).permissions.openSettings(page);

  /// **按需**读一次定位（`location.last`）。返回 null = 拿不到（无权限 / 定位关 / 没 fix）。
  Future<TodayLocation?> currentLocation({int maxAgeMs = kDefaultLocationMaxAgeMs}) async {
    final TodayReply<TodayLocation> reply = await ref
        .read(todaySourceProvider)
        .location
        .locationLast(maxAgeMs: maxAgeMs);
    return reply.value;
  }

  /// 最近一次权限状态（"设置"页显示三项开关状态）。
  Future<TodayPermissions> permissions() async {
    final TodayReply<TodayPermissions> reply = await ref.read(todaySourceProvider).permissions.permStatus();
    return reply.value ?? const TodayPermissions.none();
  }
}
