// 助理入口（长按电源键 / 助理手势）落地后要做的事：**语音输入 + 屏幕控制**。
//
// 链路：assistant/AssistantEntryActivity.kt（处理 ACTION_ASSIST / ACTION_VOICE_COMMAND）
//       → links/LinkTrampolineActivity（`dshgo://assistant/talk`）
//       → MainActivity → `dsh/links` → lib/links/app_links.dart 的路由器 → 这里。
//
// 两件事都复用现成能力，没有新造一套：
//   · 语音输入 = 新对话 + composer 自动开麦（`ComposeRequest.newChat(voice: true)`，与
//     「语音输入」快捷方式同一条路）。
//   · 屏幕控制 = 伙伴的「陪你看屏」：`dsh/phone` 的 `companionScreenState`
//     （phone/CompanionScreenBridge.kt 的 resident / configure）。屏幕数据默认走
//     `PhoneA11yService` 的无障碍采样 —— **没有系统授权框，开一次一直有效**；
//     只有无障碍没连上时才退到 MediaProjection（那条系统强制每次会话授权，持久化不了）。
//
// 桌面小组件不再有这个入口：widget 的点击回到「打开 App」，本文件只服务助理入口。

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../l10n/l10n.dart';
import '../links/app_links.dart';
import '../state/compose_inbox.dart';
import '../ui/common/discard_guard.dart';

/// 助理入口落在的链接 host：`dshgo://assistant/talk`。
const assistantTalkHost = 'assistant';

/// 画不出东西：只把这一条链接接到「语音输入 + 屏幕控制」，并给出失败时的一句话。
/// 放进 home shell 的 stack（与 [LinkHost] 并排）。
class AssistantTalkHost extends ConsumerStatefulWidget {
  const AssistantTalkHost({super.key, this.onReveal});

  /// 把会话从抽屉底下带出来（与 system_entry_host.dart 用的是同一个回调）。
  final ValueChanged<bool>? onReveal;

  @override
  ConsumerState<AssistantTalkHost> createState() => _AssistantTalkHostState();
}

class _AssistantTalkHostState extends ConsumerState<AssistantTalkHost> {
  static const _phone = MethodChannel('dsh/phone');

  VoidCallback? _off;

  @override
  void initState() {
    super.initState();
    _off = ref.read(linkRouterProvider).registerLinkHandler(assistantTalkHost, _onTalk);
    // 原生浮窗（长按电源键）的通道桥装在 App 根上（DshApp），不跟着首页的挂载/卸载走。
  }

  @override
  void dispose() {
    _off?.call();
    super.dispose();
  }

  Future<bool> _onTalk(Uri uri) async {
    // 麦克风只对看得见的 App 开：链接到达时 Activity 通常已经 resumed，冷启动则再等一拍。
    await _untilResumed();
    if (!mounted) return true;
    // 有没保存的修改时先问一句（与其它入口共用同一个守卫），不做静默丢弃。
    if (!await DiscardGuard.confirmLeave(context) || !mounted) return true;
    widget.onReveal?.call(false);
    Navigator.of(context, rootNavigator: true).popUntil((route) => route.isFirst);
    ref.read(composeInboxProvider.notifier).push(const ComposeRequest.newChat(voice: true));
    // 投屏授权是系统弹窗：等开麦这一拍过去再问，别让系统框压住刚开始的听写。
    unawaited(Future<void>.delayed(const Duration(milliseconds: 1200), _shareScreen));
    return true;
  }

  /// 打开「陪你看屏」这一次会话：占住 resident 租约、打开开关，**不弹投屏授权**。
  ///
  /// 屏幕数据优先走无障碍采样（`PhoneA11yService`）：那条路没有系统授权框，开一次就一直有效。
  /// 只有无障碍服务没连上时才退到 MediaProjection —— 那条系统强制每次会话点头，没法持久化。
  ///
  /// 已经在投屏/已经在采样就不重复问：会话级授权不该在同一轮里弹两次。
  Future<void> _shareScreen() async {
    try {
      var state = await _phone.invokeMapMethod<String, Object?>('companionScreenState', const {
        'op': 'resident',
        'active': true,
      });
      if (state?['enabled'] != true) {
        state = await _phone.invokeMapMethod<String, Object?>('companionScreenState', const {
          'op': 'configure',
          'enabled': true,
        });
        if (state?['enabled'] != true) {
          _router.toast(appL10n.assistantTalkShareFailed);
          return;
        }
      }
      // 无障碍在跑：屏幕由它采样，不需要系统投屏授权（这就是「持久化」的那条路）。
      if (state?['accessibility'] == true) {
        debugPrint('assistant entry: screen share via accessibility (no consent prompt)');
        return;
      }
      if (state?['projection_active'] == true) return;
      final asked = await _phone.invokeMapMethod<String, Object?>('companionScreenState', const {
        'op': 'request_projection',
      });
      debugPrint('assistant entry: projection asked, projection_active=${asked?['projection_active']}');
    } on MissingPluginException {
      // 没有原生侧（桌面 / 测试）：什么也共享不了，语音那条路照常。
    } on PlatformException catch (error) {
      debugPrint('assistant entry: screen share failed: ${error.code} ${error.message}');
      _router.toast(appL10n.assistantTalkShareFailed);
    }
  }

  LinkRouter get _router => ref.read(linkRouterProvider);

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();

  static Future<void> _untilResumed() async {
    final state = WidgetsBinding.instance.lifecycleState;
    if (state == null || state == AppLifecycleState.resumed) return;
    final resumed = Completer<void>();
    final listener = AppLifecycleListener(
      onResume: () {
        if (!resumed.isCompleted) resumed.complete();
      },
    );
    try {
      await resumed.future.timeout(const Duration(seconds: 3), onTimeout: () {});
    } finally {
      listener.dispose();
    }
  }
}
