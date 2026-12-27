import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../state/composer_insert.dart';
import '../../../state/features_state.dart';
import '../../../state/sessions_state.dart';
import '../../common/app_sheet.dart';

/// 输入框上方的「✦ 技能」按钮：列出当前会话可用技能，点选把 `/name ` 插入输入框。
class SkillPickerButton extends ConsumerWidget {
  const SkillPickerButton({super.key, required this.sessionId});

  /// 当前对话；null = 新对话（技能列表先借用最近一个会话的，插入到新对话输入框）。
  final String? sessionId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: colors.surfaceContainerHighest.withValues(alpha: 0.55),
      borderRadius: BorderRadius.circular(999),
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: () => _open(context, ref),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.auto_awesome, size: 14, color: colors.primary),
              const SizedBox(width: 4),
              Text('技能', style: Theme.of(context).textTheme.labelSmall),
            ],
          ),
        ),
      ),
    );
  }

  void _open(BuildContext context, WidgetRef ref) {
    final sid = sessionId ?? _fallbackSession(ref);
    showAppSheet<void>(
      context,
      isScrollControlled: true,
      builder: (_) => _SkillSheet(listSessionId: sid, insertSessionId: sessionId),
    );
  }

  /// 新对话还没有会话 id：技能大多是全局的，借用最近一个会话的列表兜底。
  static String? _fallbackSession(WidgetRef ref) {
    final sessions = ref.read(sessionsProvider).value ?? const <SessionSummary>[];
    for (final s in sessions) {
      if (s.parentSessionId == null) return s.sessionId;
    }
    return sessions.isEmpty ? null : sessions.first.sessionId;
  }
}

class _SkillSheet extends ConsumerStatefulWidget {
  const _SkillSheet({required this.listSessionId, required this.insertSessionId});

  final String? listSessionId;
  final String? insertSessionId;

  @override
  ConsumerState<_SkillSheet> createState() => _SkillSheetState();
}

class _SkillSheetState extends ConsumerState<_SkillSheet> {
  final _search = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  bool _matches(SkillInfo s) {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return true;
    return s.name.toLowerCase().contains(q) ||
        s.description.toLowerCase().contains(q) ||
        (s.whenToUse ?? '').toLowerCase().contains(q);
  }

  void _pick(SkillInfo skill) {
    ref
        .read(composerInsertProvider.notifier)
        .request(ComposerInsert.skill(skill.name, sessionId: widget.insertSessionId));
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final sid = widget.listSessionId;
    final maxHeight = MediaQuery.sizeOf(context).height * 0.62;
    final theme = Theme.of(context);
    Widget body;
    if (sid == null) {
      body = const Padding(
        padding: EdgeInsets.all(24),
        child: Text('还没有可用的技能（连接上主机后再看看）', textAlign: TextAlign.center),
      );
    } else {
      final skills = ref.watch(skillsProvider(sid));
      final list = skills.value;
      if (list == null && skills.hasError) {
        body = Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('技能列表读取失败', textAlign: TextAlign.center),
              const SizedBox(height: 8),
              TextButton(
                onPressed: () => ref.invalidate(skillsProvider(sid)),
                child: const Text('重试'),
              ),
            ],
          ),
        );
      } else if (list == null) {
        body = const Padding(
          padding: EdgeInsets.all(24),
          child: Center(child: CircularProgressIndicator()),
        );
      } else {
        final shown = [for (final s in list) if (_matches(s)) s];
        if (shown.isEmpty) {
          body = Padding(
            padding: const EdgeInsets.all(24),
            child: Text(_query.trim().isEmpty ? '当前会话没有可用技能' : '没有匹配的技能', textAlign: TextAlign.center),
          );
        } else {
          body = ListView.separated(
            shrinkWrap: true,
            itemCount: shown.length,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (_, i) {
              final s = shown[i];
              return ListTile(
                dense: true,
                leading: Icon(Icons.auto_awesome, size: 20, color: theme.colorScheme.primary),
                title: Text(s.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                subtitle: Text(
                  s.description.isEmpty ? s.whenToUse ?? '' : s.description,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                onTap: () => _pick(s),
              );
            },
          );
        }
      }
    }
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('调用技能', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
              const SizedBox(height: 8),
              TextField(
                controller: _search,
                onChanged: (v) => setState(() => _query = v),
                decoration: InputDecoration(
                  hintText: '搜索技能',
                  prefixIcon: const Icon(Icons.search, size: 20),
                  isDense: true,
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                ),
              ),
              const SizedBox(height: 8),
              Flexible(child: body),
              const SizedBox(height: 6),
              Text(
                '点选一项后，输入框会插入 /技能名，不会自动发送',
                style: theme.textTheme.bodySmall,
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
