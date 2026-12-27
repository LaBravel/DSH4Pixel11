// app/lib/today/ui/today_memory_page.dart
//
// 记忆页：**它记住了什么、凭什么记住的、怎么忘掉**（design/08 §七）。
//
// 这一页存在的唯一理由是把记忆层从"后台悄悄运行"变成"用户看得见、可删可改"：
//   · 「它记住的」—— 文档层；每条都标来源（你说过的 / 你点头过的）与更新时间
//   · 「等你确认」—— 推断只能到这里，点「对」才进文档层，点「不对」只记一次否定
//   · 每条待确认都写明**证据条数**：说不出凭什么的问题不该问
//
// 两件事这里不做：
//   1. 不提供"手动加一条记忆"—— 08 §六 只承认"用户说过"与"用户确认过的推断"两条路，
//      手填会把两条路变成三条；
//   2. 不做批量清空 —— 忘掉是一条一条点的，记忆不是缓存。

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../ui/shell/page_frame.dart';
import '../../ui/settings/settings_widgets.dart';
import '../memory/memory_model.dart';
import 'today_memory_state.dart';

class TodayMemoryPage extends ConsumerStatefulWidget {
  const TodayMemoryPage({super.key});

  @override
  ConsumerState<TodayMemoryPage> createState() => _TodayMemoryPageState();
}

class _TodayMemoryPageState extends ConsumerState<TodayMemoryPage> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ref.read(todayMemoryProvider.notifier).refresh();
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final view = ref.watch(todayMemoryProvider);
    final theme = Theme.of(context);
    return AppPage.list(
      title: l10n.todayMemoryTitle,
      children: [
        if (view.error != null)
          SettingsSection(
            children: [
              SettingsTile(
                key: const ValueKey('today-memory-error'),
                title: l10n.todayMemoryLoadFailed,
                subtitle: view.error,
                chevron: false,
              ),
            ],
          ),
        SettingsSection(
          title: l10n.todayMemoryPendingTitle,
          footer: Text(l10n.todayMemoryPendingFooter),
          children: [
            if (view.pending.isEmpty)
              SettingsTile(
                key: const ValueKey('today-memory-pending-empty'),
                title: view.loaded ? l10n.todayMemoryPendingEmpty : l10n.todayLoading,
                chevron: false,
              )
            else
              for (final pending in view.pending)
                SettingsTile(
                  key: ValueKey('today-memory-pending-${pending.id}'),
                  title: '${pending.name}：${pending.value}',
                  subtitle: l10n.todayMemoryEvidenceCount(pending.evidenceCount),
                  chevron: false,
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      TextButton(
                        key: ValueKey('today-memory-accept-${pending.id}'),
                        onPressed: () => ref.read(todayMemoryProvider.notifier).accept(pending.id),
                        child: Text(l10n.todayMemoryAccept),
                      ),
                      TextButton(
                        key: ValueKey('today-memory-reject-${pending.id}'),
                        onPressed: () => ref.read(todayMemoryProvider.notifier).reject(pending.id),
                        child: Text(l10n.todayMemoryReject),
                      ),
                    ],
                  ),
                ),
          ],
        ),
        SettingsSection(
          title: l10n.todayMemoryDocsTitle,
          footer: Text(l10n.todayMemoryDocsFooter),
          children: [
            if (view.docs.isEmpty)
              SettingsTile(
                key: const ValueKey('today-memory-docs-empty'),
                title: view.loaded ? l10n.todayMemoryDocsEmpty : l10n.todayLoading,
                chevron: false,
              )
            else
              for (final doc in view.docs)
                SettingsTile(
                  key: ValueKey('today-memory-doc-${doc.id}'),
                  title: '${doc.name}：${doc.value}',
                  subtitle:
                      '${_kindLabel(l10n, doc.kind)} · ${doc.fromUser ? l10n.todayMemorySourceUser : l10n.todayMemorySourceConfirmed}'
                      ' · ${_dateLabel(doc.updatedAtMs)}',
                  chevron: false,
                  trailing: TextButton(
                    key: ValueKey('today-memory-forget-${doc.id}'),
                    onPressed: () => ref.read(todayMemoryProvider.notifier).forget(doc.id),
                    child: Text(l10n.todayMemoryForget),
                  ),
                ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 8, 18, 0),
          child: Text(
            l10n.todayMemoryRule,
            style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.outline),
          ),
        ),
        const SizedBox(height: 72),
      ],
    );
  }

  String _kindLabel(L10n l10n, MemoryKind kind) => switch (kind) {
    MemoryKind.fact => l10n.todayMemoryKindFact,
    MemoryKind.preference => l10n.todayMemoryKindPreference,
    MemoryKind.convention => l10n.todayMemoryKindConvention,
  };

  String _dateLabel(int ms) {
    final at = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${at.year}-${at.month.toString().padLeft(2, '0')}-${at.day.toString().padLeft(2, '0')}';
  }
}
