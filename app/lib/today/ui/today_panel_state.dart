// app/lib/today/ui/today_panel_state.dart
//
// 今日页的 **ViewModel**（riverpod `Notifier`）：只管"这一页要显示什么"。
//
// 为什么单独一层，而不是继续往 `TodayController` 里堆：
//   · `TodayController` 是**领域层**（采集、幂等、brief、记忆），它的方法会被 P2/P3 的
//     调度器、Host cron 调用；页面状态（加载中 / 这次采到了什么 / 权限读失败的原因）
//     只服务这一个页面，塞进去会让 `collectNow` 越来越胖、也会让领域层依赖 UI 关切。
//   · 反过来，页面要的东西（权限五行、每通道一句话、过期条数）在领域层没有自然归属。
//   所以：**领域状态留在 TodayController，页面状态放这里**。这里不写任何 Flutter 类型，
//   因此可以被纯 Dart 测试覆盖。
//
// 对应文档：design/03-arch.md §7（权限引导）、06 协议（perm.open）
//
// 依赖通道方法：`perm.status` / `perm.open`（经 TodaySource.permissions），
//   以及 today.sqlite 的两个计数查询。
// 失败返回：不抛给 UI；失败写进 [TodayPanelModel.permissionsError] / `lastRunError`。

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../signal_store.dart';
import '../sources/today_source.dart';
import '../today_controller.dart';
import 'today_panel_model.dart';

/// 今日页状态。
final todayPanelProvider = NotifierProvider<TodayPanelController, TodayPanelModel>(TodayPanelController.new);

class TodayPanelController extends Notifier<TodayPanelModel> {
  @override
  TodayPanelModel build() => const TodayPanelModel();

  /// 读权限 + 信号计数 + "今天请求过早报没"。
  ///
  /// 幂等、可重复调用；UI 在 `initState` / 下拉刷新 / 采集完都会调它。
  Future<void> refresh({int? nowMs}) async {
    final at = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    state = state.copyWith(collecting: state.collecting);

    // ---- 权限 ----
    TodayPermissions? permissions;
    String? permissionError;
    try {
      final TodayReply<TodayPermissions> reply = await ref.read(todaySourceProvider).permissions.permStatus();
      if (reply.ok) {
        permissions = reply.value ?? const TodayPermissions.none();
      } else {
        permissionError = reply.code;
      }
    } catch (error) {
      permissionError = TodayErr.internal;
    }

    // ---- 计数 + 早报 mark ----
    var counts = state.counts;
    var briefRequested = state.briefRequestedToday;
    try {
      final TodaySignalStore store = await ref.read(todayStoreProvider.future);
      counts = TodaySignalCounts(
        total: store.count(),
        fresh: store.count(freshOnly: true, nowMs: at),
      );
      final dayStart = DateTime.fromMillisecondsSinceEpoch(at).toLocal();
      final fromMs = DateTime(dayStart.year, dayStart.month, dayStart.day).millisecondsSinceEpoch;
      final toMs = DateTime(dayStart.year, dayStart.month, dayStart.day + 1).millisecondsSinceEpoch;
      briefRequested = store.hasBriefRequested(fromMs: fromMs, toMs: toMs);
    } catch (_) {
      // 库打不开：保留上一次的计数（页面会显示"未打开"之类的旧值，比清空更不容易误导）。
    }

    state = TodayPanelModel(
      permissionsLoaded: permissions != null,
      permissionRows: permissions == null ? const [] : TodayPanelModel.rowsOf(permissions),
      permissionsError: permissionError,
      collecting: state.collecting,
      lastRun: state.lastRun,
      lastRunError: state.lastRunError,
      briefRequestedToday: briefRequested,
      counts: counts,
    );
  }

  /// 记下"正在采集"（由页面在调领域层的 collectNow 之前置位）。
  void markCollecting(bool collecting) => state = state.copyWith(collecting: collecting);

  /// 把领域层的一次采集结果折进页面状态。
  void applyRun(TodayRunSummary summary) {
    state = TodayPanelModel(
      permissionsLoaded: state.permissionsLoaded,
      permissionRows: state.permissionRows,
      permissionsError: state.permissionsError,
      collecting: false,
      lastRun: summary,
      lastRunError: summary.state == 'failed' ? (summary.error ?? TodayErr.internal) : null,
      briefRequestedToday: state.briefRequestedToday,
      counts: state.counts,
    );
  }

  /// 拉起系统设置页（**产品的唯一权限入口**，不弹系统权限框）。
  ///
  /// `location` 这类 Kotlin 没有 `perm.open` 目标的项返回 false（页面也不给它按钮）。
  Future<bool> openSettings(TodayPermissionRowId id) async {
    final page = switch (id) {
      TodayPermissionRowId.usage => TodaySettingsPage.usage,
      TodayPermissionRowId.notification => TodaySettingsPage.notification,
      TodayPermissionRowId.health => TodaySettingsPage.health,
      TodayPermissionRowId.contacts => TodaySettingsPage.contacts,
      TodayPermissionRowId.sms => TodaySettingsPage.sms,
      TodayPermissionRowId.dnd => TodaySettingsPage.dnd,
      TodayPermissionRowId.location => null,
    };
    if (page == null) return false;
    return ref.read(todaySourceProvider).permissions.openSettings(page);
  }
}
