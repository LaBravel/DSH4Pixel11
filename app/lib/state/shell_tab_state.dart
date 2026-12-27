import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 私有版底部三栏：任务（左）/ 对话（中）/ 设置（右）。
///
/// 默认落在中间的「对话」。任务页要跳会话 / 新建专用会话时切到 [chat]；
/// 设置页面是第三栏（不是 overlay）。
enum ShellTab { tasks, chat, settings }

class ShellTabController extends Notifier<ShellTab> {
  @override
  ShellTab build() => ShellTab.chat;

  void select(ShellTab tab) {
    if (state != tab) state = tab;
  }
}

final shellTabProvider = NotifierProvider<ShellTabController, ShellTab>(ShellTabController.new);
