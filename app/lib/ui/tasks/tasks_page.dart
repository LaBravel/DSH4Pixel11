import 'package:dsh_client/dsh_client.dart' hide SettingsSection;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/compose_inbox.dart';
import '../../state/features_state.dart';
import '../../state/phone_state.dart';
import '../../state/session_attention_state.dart';
import '../../state/sessions_state.dart';
import '../../state/shell_tab_state.dart';
import '../features/schedules_page.dart';
import '../phone/phone_control_screen.dart';
import '../settings/settings_widgets.dart';
import '../shell/page_frame.dart' hide SettingsSection;
import '../shell/sessions_drawer.dart' show sessionTitle;

/// 任务：正在发生的事 + 手机操控 + 待处理 + 进行中 + 工作台 + 已设定。
class TasksPage extends ConsumerWidget {
  const TasksPage({super.key});

  static const _newTimerPrompt = '我要新建一个定时任务。先问我：要做什么、什么时间执行、执行条件；信息齐了再帮我创建。';
  static const _newPlanPrompt = '我要新建一个计划任务。先和我确认目标、步骤与时间节点，再开始。';
  static const _newAutomationPrompt = '我要新建一个自动化任务。先问我：做什么、按什么周期或条件触发、执行时间，再帮我创建。';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final phone = ref.watch(phoneProvider);
    final status = phone.status;
    final task = status.task;
    final enabled = status.enabled;
    final sessions = ref.watch(sessionsProvider).value ?? const <SessionSummary>[];
    final pending = ref.watch(pendingInteractionsProvider);
    final schedules = ref.watch(schedulesProvider).value;
    final byId = {for (final s in sessions) s.sessionId: s};

    final waiting = [
      for (final e in pending.entries)
        if (byId.containsKey(e.key)) (id: e.key, kind: e.value),
    ];
    final running = [for (final s in sessions) if (s.running) s];

    return AppPage.list(
      title: '任务',
      subtitle: const Text('正在发生的事与自动化'),
      children: [
        SettingsSection(
          title: '手机操控',
          children: [
            SettingsTile(
              icon: Icons.touch_app_outlined,
              title: enabled ? (task.active ? '正在操作 ${task.app ?? '手机'}' : '已开启 · 空闲') : '未开启',
              subtitle: task.active ? (task.paused ? '已暂停' : '进行中') : '点这里打开手机操控设置',
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const PhoneControlScreen()),
              ),
            ),
            if (task.active)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                child: Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: task.id == null
                            ? null
                            : () => ref.read(phoneProvider.notifier).pauseTask(task.id!, !task.paused),
                        child: Text(task.paused ? '继续' : '暂停'),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton(
                        onPressed: () => ref.read(phoneProvider.notifier).stopTask(),
                        child: const Text('停止'),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
        if (waiting.isNotEmpty)
          SettingsSection(
            title: '待处理',
            children: [
              for (final w in waiting)
                SettingsTile(
                  icon: Icons.priority_high_rounded,
                  title: '${w.kind.label} · ${sessionTitle(byId[w.id]!)}',
                  subtitle: '点进会话处理',
                  onTap: () => _openSession(ref, w.id),
                ),
            ],
          ),
        if (running.isNotEmpty)
          SettingsSection(
            title: '进行中',
            children: [
              for (final s in running.take(5))
                SettingsTile(
                  icon: Icons.autorenew_rounded,
                  title: sessionTitle(s),
                  subtitle: '正在运行',
                  onTap: () => _openSession(ref, s.sessionId),
                ),
            ],
          ),
        SettingsSection(
          title: '工作台',
          children: [
            SettingsTile(
              icon: Icons.timer_outlined,
              title: '定时任务',
              subtitle: '指定时间做一次；在专用会话里和 agent 定内容与时间',
              onTap: () => _newTask(ref, _newTimerPrompt),
            ),
            SettingsTile(
              icon: Icons.checklist_rounded,
              title: '计划任务',
              subtitle: '分步计划与目标；在专用会话里定内容与节点',
              onTap: () => _newTask(ref, _newPlanPrompt),
            ),
            SettingsTile(
              icon: Icons.loop_rounded,
              title: '自动化任务',
              subtitle: '周期 / 条件触发；在专用会话里定条件与时间',
              onTap: () => _newTask(ref, _newAutomationPrompt),
            ),
          ],
        ),
        SettingsSection(
          title: '已设定',
          children: [
            if (schedules == null)
              const SettingsTile(title: '正在读取…', chevron: false)
            else if (schedules.isEmpty)
              const SettingsTile(title: '还没有已设定的任务', chevron: false)
            else
              for (final t in schedules.take(8))
                SettingsTile(
                  icon: Icons.schedule_rounded,
                  title: t.title,
                  subtitle: t.active ? '已开启' : '已结束',
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(builder: (_) => ScheduleDetailPage(task: t)),
                  ),
                ),
            if (schedules != null && schedules.isNotEmpty)
              SettingsTile(
                icon: Icons.open_in_new_rounded,
                title: '全部自动化任务',
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => const SchedulesPage()),
                ),
              ),
          ],
        ),
        const SizedBox(height: 24),
      ],
    );
  }

  static void _openSession(WidgetRef ref, String id) {
    ref.read(currentSessionProvider.notifier).select(id);
    ref.read(shellTabProvider.notifier).select(ShellTab.chat);
  }

  static void _newTask(WidgetRef ref, String prompt) {
    ref.read(currentSessionProvider.notifier).select(null);
    ref.read(composeInboxProvider.notifier).push(ComposeRequest(text: prompt));
    ref.read(shellTabProvider.notifier).select(ShellTab.chat);
  }
}
