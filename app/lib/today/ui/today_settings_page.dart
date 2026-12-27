// app/lib/today/ui/today_settings_page.dart
//
// 今日**设置页**：权限列表（名称 + 状态 + 一句话说辞）+ 采集自检。
//
// 权限行的模式照 Today 的实拍：**每项 = 名称 + 状态 + 一句"为什么值得给"**。
// 说辞不是技术说明，是"给了会得到什么"。
//
// 铁律（用户明确要求过）：**本应用不弹任何权限框**。这里唯一的动作是
// `perm.open {what}` 把用户送到系统设置页，回来再刷新状态（`perm.status`）。
//
// 依赖通道方法：`perm.status` / `perm.open`（经 TodaySource.permissions）。
// 状态与数据的折算是 `today_panel_state.dart`（纯 Dart，可测）；这里只画。

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../ui/shell/page_frame.dart';
import '../../ui/settings/settings_widgets.dart';
import '../mcp/today_snapshot_state.dart';
import '../sources/today_source.dart';
import '../today_controller.dart';
import 'today_panel_model.dart';
import 'today_memory_page.dart';
import 'today_panel_state.dart';
import 'today_places_state.dart';

class TodaySettingsPage extends ConsumerStatefulWidget {
  const TodaySettingsPage({super.key});

  @override
  ConsumerState<TodaySettingsPage> createState() => _TodaySettingsPageState();
}

class _TodaySettingsPageState extends ConsumerState<TodaySettingsPage> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ref.read(todayPanelProvider.notifier).refresh();
      // 常在地：页面打开时从库里读一次（改完会自己刷新 state）。
      if (mounted) ref.read(todayPlacesProvider.notifier).load();
      // 顺手把 MCP 快照刷新一遍：这一页是"今天的数据"的家，打开时保证 agent 读到的是新的。
      if (mounted) unawaited(ref.read(todaySnapshotProvider.notifier).refresh());
    });
  }

  /// 编辑「家 / 公司」。输入是**城市或地址都行** —— 比较见 `cityOf` / `KnownPlaces`。
  ///
  /// controller 交给 [_PlaceDialog] 自己持有：这里原来在 `showDialog` 返回后立刻
  /// `controller.dispose()`，而那一刻弹窗的退场动画还在跑、`TextField` 还挂着它，
  /// 于是真机上一点「保存」就红屏（`_dependents.isEmpty` 断言）。对话框的 State
  /// 在退场结束才 dispose，用它才安全。
  Future<void> _editPlace({required bool home}) async {
    final l10n = context.l10n;
    final current = ref.read(todayPlacesProvider);
    final saved = await showDialog<String?>(
      context: context,
      builder: (_) => _PlaceDialog(
        title: home ? l10n.todayPlacesHome : l10n.todayPlacesWork,
        hint: l10n.todayPlacesHint,
        initial: home ? (current.home ?? '') : (current.work ?? ''),
        saveLabel: l10n.todayPlacesSave,
        cancelLabel: l10n.todayPlacesCancel,
      ),
    );
    if (saved == null || !mounted) return;
    final places = ref.read(todayPlacesProvider.notifier);
    await (home ? places.setHome(saved) : places.setWork(saved));
    // 常在地变了 → 快照里的 places 也要跟着变（agent 查得到）。
    await ref.read(todaySnapshotProvider.notifier).refresh();
  }

  Future<void> _collect() async {
    final panel = ref.read(todayPanelProvider.notifier);
    panel.markCollecting(true);
    final summary = await ref.read(todayControllerProvider.notifier).collectNow(force: true);
    panel.applyRun(summary);
    // 早报已删除：采集完只需要刷新面板与快照（agent 查得到刚采到的行程/记忆）。
    await panel.refresh();
    // 快照：让 `today_data` MCP server 能看到刚采到的行程/记忆。
    await ref.read(todaySnapshotProvider.notifier).refresh();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final view = ref.watch(todayPanelProvider);
    final places = ref.watch(todayPlacesProvider);
    return AppPage.list(
      title: l10n.todaySettingsTitle,
      children: [
        SettingsSection(
          title: l10n.todayPermTitle,
          footer: Text(l10n.todayPermSubtitle),
          children: [
            if (view.permissionsError != null)
              SettingsTile(
                key: const ValueKey('today-perm-error'),
                title: l10n.todayPermLoadFailed,
                subtitle: view.permissionsError,
                chevron: false,
              )
            else if (!view.hasPermissionData)
              SettingsTile(key: const ValueKey('today-perm-loading'), title: l10n.todayLoading, chevron: false)
            else
              for (final row in view.permissionRows)
                SettingsTile(
                  key: ValueKey('today-perm-${row.id.name}'),
                  title: _permissionName(l10n, row.id),
                  subtitle: _permissionPitch(l10n, row.id),
                  // 整行可点 = 和右边的「去开启」同一个动作：视觉上这是一行，
                  // 只有一小块文字能点会被当成"点了没反应"（真机上踩过）。
                  // 已授权的行不给动作（避免误触去关权限）；没有 perm.open
                  // 目标的项（location）也不给。
                  onTap: row.granted || row.settingsPage == null
                      ? null
                      : () => ref.read(todayPanelProvider.notifier).openSettings(row.id),
                  trailing: _PermissionTrailing(
                    granted: row.granted,
                    grantedLabel: l10n.todayGranted,
                    deniedLabel: l10n.todayNotGranted,
                    actionLabel: l10n.todayGoSettings,
                    onOpen: () => ref.read(todayPanelProvider.notifier).openSettings(row.id),
                  ),
                ),
            // 精确闹钟：perm.status 有字段但能力未接 —— 老实写"暂未接入"。
            // （日历不在这里了：日历已整体删除，用户不用它，行程改从短信/通知里认。）
            for (final unsupported in const ['exactAlarm'])
              SettingsTile(
                key: ValueKey('today-perm-$unsupported'),
                title: l10n.todayPermExactAlarm,
                subtitle: l10n.todayPermPitchExactAlarm,
                trailing: Text(l10n.todayPermNotWired),
                chevron: false,
              ),
          ],
        ),
        SettingsSection(
          title: l10n.todayCollectTitle,
          footer: Text(
            view.lastRun == null
                ? l10n.todayCollectNever
                : l10n.todaySignalCounts(view.counts.total, view.counts.expired),
          ),          children: [
            SettingsTile(
              key: const ValueKey('today-collect-now'),
              title: view.collecting ? l10n.todayCollecting : l10n.todayCollectNow,
              chevron: false,
              onTap: view.collecting ? null : () => _collect(),
            ),
            for (final channel in view.channels)
              SettingsTile(
                key: ValueKey('today-channel-${channel.channel}'),
                title: _channelName(l10n, channel.channel),
                subtitle: channel.outcome,
                chevron: false,
                trailing: Icon(
                  channel.ok
                      ? Icons.check_circle_outline
                      : channel.empty
                      ? Icons.remove_circle_outline
                      : Icons.error_outline,
                  size: 20,
                ),
              ),
          ],
        ),
        // 常在地：家 / 公司。它们的唯一用途是"别把回家当成出差"。
        // 百度地图 / 滴滴 里的那两个地址读不到（私有目录、无跨应用接口），所以只能手填。
        SettingsSection(
          title: l10n.todayPlacesTitle,
          footer: Text(l10n.todayPlacesFooter),
          children: [
            SettingsTile(
              key: const ValueKey('today-place-home'),
              title: l10n.todayPlacesHome,
              subtitle: places.home ?? l10n.todayPlacesUnset,
              chevron: true,
              onTap: () => _editPlace(home: true),
            ),
            SettingsTile(
              key: const ValueKey('today-place-work'),
              title: l10n.todayPlacesWork,
              subtitle: places.work ?? l10n.todayPlacesUnset,
              chevron: true,
              onTap: () => _editPlace(home: false),
            ),
          ],
        ),
        // 记忆：这一页是"它记住了什么"的唯一入口（08 §七）。
        // 放在采集下面而不是权限里：记忆不是权限，它需要的是可见与可删。
        SettingsSection(
          title: l10n.todayMemoryTitle,
          children: [
            SettingsTile(
              key: const ValueKey('today-memory-open'),
              title: l10n.todayMemoryOpen,
              subtitle: l10n.todayMemoryDocsFooter,
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const TodayMemoryPage()),
              ),
            ),
          ],
        ),
        const SizedBox(height: 72),
      ],
    );
  }

  String _permissionName(L10n l10n, TodayPermissionRowId id) => switch (id) {
    TodayPermissionRowId.usage => l10n.todayPermUsage,
    TodayPermissionRowId.notification => l10n.todayPermNotification,
    TodayPermissionRowId.health => l10n.todayPermHealth,
    TodayPermissionRowId.contacts => l10n.todayPermContacts,
    TodayPermissionRowId.sms => l10n.todayPermSms,
    TodayPermissionRowId.location => l10n.todayPermLocation,
    TodayPermissionRowId.dnd => l10n.todayPermDnd,
  };

  /// 每项一句"为什么值得给"（照 Today 的模式；措辞可改，模式不要改）。
  String _permissionPitch(L10n l10n, TodayPermissionRowId id) => switch (id) {
    TodayPermissionRowId.usage => l10n.todayPermPitchUsage,
    TodayPermissionRowId.notification => l10n.todayPermPitchNotification,
    TodayPermissionRowId.health => l10n.todayPermPitchHealth,
    TodayPermissionRowId.contacts => l10n.todayPermPitchContacts,
    TodayPermissionRowId.sms => l10n.todayPermPitchSms,
    TodayPermissionRowId.location => l10n.todayPermPitchLocation,
    TodayPermissionRowId.dnd => l10n.todayPermPitchDnd,
  };

  String _channelName(L10n l10n, String channel) {
    if (channel == TodaySource.usageChannel) return l10n.todayPermUsage;
    if (channel == TodaySource.healthChannel) return l10n.todayPermHealth;
    if (channel == TodaySource.noticeChannel) return l10n.todayPermNotification;
    return channel;
  }
}

/// 右侧：状态 + `perm.open` 按钮。**没有权限框，只有"去开启"**。
class _PermissionTrailing extends StatelessWidget {
  const _PermissionTrailing({
    required this.granted,
    required this.grantedLabel,
    required this.deniedLabel,
    required this.actionLabel,
    required this.onOpen,
  });

  final bool granted;
  final String grantedLabel;
  final String deniedLabel;
  final String actionLabel;
  final void Function() onOpen;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          granted ? grantedLabel : deniedLabel,
          style: theme.textTheme.labelMedium?.copyWith(
            color: granted ? theme.colorScheme.primary : theme.colorScheme.outline,
          ),
        ),
        if (!granted) ...[const SizedBox(width: 8), TextButton(onPressed: onOpen, child: Text(actionLabel))],
      ],
    );
  }
}

/// 编辑「家 / 公司」的对话框。
///
/// 它自己持有 [TextEditingController]，在 [dispose] 里释放 —— 这是关键：
/// 调用方在 `showDialog` 返回后立刻 dispose 会在退场动画期间把 controller 弄没，
/// 真机上表现为一点「保存」就红屏（`_dependents.isEmpty` 断言）。
class _PlaceDialog extends StatefulWidget {
  const _PlaceDialog({
    required this.title,
    required this.hint,
    required this.initial,
    required this.saveLabel,
    required this.cancelLabel,
  });

  final String title;
  final String hint;
  final String initial;
  final String saveLabel;
  final String cancelLabel;

  @override
  State<_PlaceDialog> createState() => _PlaceDialogState();
}

class _PlaceDialogState extends State<_PlaceDialog> {
  late final TextEditingController _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _save() => Navigator.of(context).pop(_controller.text);

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: TextField(
      key: const ValueKey('today-place-input'),
      controller: _controller,
      autofocus: true,
      decoration: InputDecoration(hintText: widget.hint),
      textInputAction: TextInputAction.done,
      onSubmitted: (_) => _save(),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.of(context).pop(null), child: Text(widget.cancelLabel)),
      TextButton(onPressed: _save, child: Text(widget.saveLabel)),
    ],
  );
}