import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/shell_tab_state.dart';
import '../settings/settings_screen.dart';
import '../tasks/tasks_page.dart';

/// 私有版的主壳：底部三栏——任务（左）· 对话（中）· 设置（右）。
///
/// 中间的「对话」就是原来的 home（HomeShell / 网页模式），原样放在 [chat] 里。
/// 键盘弹出时收起底栏，让输入框贴着键盘；收起后再回来。
class AppTabs extends ConsumerWidget {
  const AppTabs({super.key, required this.chat});

  final Widget chat;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tab = ref.watch(shellTabProvider);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom > 0;
    return Scaffold(
      body: IndexedStack(
        index: tab.index,
        children: [const TasksPage(), chat, const SettingsScreen()],
      ),
      bottomNavigationBar: keyboard
          ? null
          : NavigationBar(
              selectedIndex: tab.index,
              onDestinationSelected: (i) =>
                  ref.read(shellTabProvider.notifier).select(ShellTab.values[i]),
              destinations: const [
                NavigationDestination(
                  icon: Icon(Icons.checklist_outlined),
                  selectedIcon: Icon(Icons.checklist_rounded),
                  label: '任务',
                ),
                NavigationDestination(
                  icon: Icon(Icons.chat_bubble_outline_rounded),
                  selectedIcon: Icon(Icons.chat_bubble_rounded),
                  label: '对话',
                ),
                NavigationDestination(
                  icon: Icon(Icons.settings_outlined),
                  selectedIcon: Icon(Icons.settings_rounded),
                  label: '设置',
                ),
              ],
            ),
    );
  }
}
