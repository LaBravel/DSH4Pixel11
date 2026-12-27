// 助理浮窗的字幕通道：原生 `AssistantOverlayActivity` 只画「一张图 + 一行字」，
// 这个文件负责把它接上 App 里已经存在的语音 + 屏幕链路，并把要显示的话推回去。
//
// 为什么字幕要由 Dart 推：识别在引擎侧（走 Dart 的 RPC），原生层看不到识别过程。
// 何时会有浮窗：长按电源键（ACTION_ASSIST）且 App 进程/引擎还在跑时，原生直接起浮窗、
// 不打开 App 界面；进程被杀时原生退回旧行为（打开 App）。
//
// 开麦：浮窗模式下 App 停在首页，ChatScreen 没挂载 —— 所以这里不等 compose 队列被页面
// 消费，直接调全局的那份 controller（lib/state/voice_input.dart）开麦，和聊天页共用。

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../l10n/l10n.dart';
import '../state/compose_inbox.dart';
import '../state/voice_input.dart';
import '../ui/chat/voice/voice_controller.dart';

/// 与 `assistant/AssistantOverlayActivity.kt` 对齐：原生 → Dart 有 `start`（浮窗出来）与
/// `finish`（浮窗关掉），Dart → 原生只有 `caption`。
const assistantOverlayChannel = MethodChannel('dsh/assistant');
const _phone = MethodChannel('dsh/phone');

/// 把通道挂到 home shell 上（重复调用只保留最后一次的处理函数）。
class AssistantOverlayBridge {
  AssistantOverlayBridge._();

  static void Function()? _off;

  /// 上一次 `start` 用的那份 controller（`finish` 只用来收掉它，不该顺手把它建出来）。
  static VoiceInputController? _voice;

  static void install(WidgetRef ref, {ValueChanged<bool>? onReveal}) {
    _off?.call();
    assistantOverlayChannel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'start':
          await _start(ref, onReveal: onReveal);
          return true;
        case 'finish':
          // 浮窗关掉：这一轮不该再占着麦克风（原来要等录音上限才停）。
          final voice = _voice;
          debugPrint('assistant overlay: finish, phase=${voice?.phase.name}');
          if (voice != null && voice.active) await voice.cancel();
          return true;
      }
      return false;
    });
    _off = () => assistantOverlayChannel.setMethodCallHandler(null);
  }

  /// 原生推进来的字幕。
  static void caption(String text) {
    assistantOverlayChannel.invokeMethod<void>('caption', {'text': text}).catchError((Object _) {});
  }

  static Future<void> _start(WidgetRef ref, {ValueChanged<bool>? onReveal}) async {
    // 先留痕：这一步有没有跑，是"浮窗出来了但不开麦"唯一能分辨的东西。
    debugPrint('assistant overlay: start received');
    _stopWatching?.call();
    onReveal?.call(false);
    // 冷启动时是 App 先把界面顶上来的：让它退回去，用户只看浮窗。
    // （App 本来就在后台时这个调用会直接返回 true，不做任何事。）
    // 这个通道挂在 MainActivity 上：Activity 被系统回收后（进程和引擎还在）
    // 调用会抛 MissingPluginException。界面已经不在了，没有东西要让，继续开麦。
    try {
      final yielded = await const MethodChannel('dsh/app').invokeMethod<bool>('yieldCompanionAssistant');
      debugPrint('assistant overlay: yield app -> $yielded');
    } on MissingPluginException {
      debugPrint('assistant overlay: no app activity to yield');
    } on PlatformException {
      // 原生侧报错：同上，不影响浮窗自己的语音链路。
    }
    // 直接开麦，不经过 compose 队列：浮窗模式下 App 停在首页，ChatScreen 没挂载，
    // 队列没人消费（§28.22 的真因）。用的是和聊天页同一个 controller 实例 ——
    // 麦克风只有一支，谁先按谁说话。
    final voice = ref.read(voiceInputControllerProvider);
    _voice = voice;
    // 浮窗里没有 composer 的 toast：语音自己的错误（没权限、没识别器、没配模型）也上字幕，
    // 并且留痕 —— 这是"浮窗静悄悄不开麦"唯一能查的东西。
    final said = voice.onMessage;
    voice.onMessage = (message) {
      debugPrint('assistant overlay: voice message "${message.text}"');
      caption(message.text);
      said?.call(message);
    };
    unawaited(
      voice.start(
        inOverlay: true,
        // 识别出来的话：有输入框就已经写进那份草稿（聊天页自己会存）；
        // 没有输入框（浮窗停在桌面上）才回到 compose 队列，等聊天页来取。
        onDictated: (text) {
          debugPrint('assistant overlay: dictated "$text"');
          if (!voice.hasComposer && text.isNotEmpty) {
            ref.read(composeInboxProvider.notifier).push(ComposeRequest(text: text));
          }
          caption(text.isEmpty ? appL10n.assistantOverlayHeardNothing : text);
          // 说完就收摊：字幕留一下让用户读完，再自己关掉浮窗。没听清也收，不留一张死卡片。
          unawaited(_dismissAfterReading(quiet: text.isEmpty));
        },
      ).whenComplete(
        () => debugPrint(
          'assistant overlay: start settled, phase=${voice.phase.name} '
          'engine=${voice.engine?.name} available=${voice.available}',
        ),
      ),
    );
    debugPrint('assistant overlay: dictation asked (${voice.phase.name})');
    caption(appL10n.assistantOverlayListening);
    _watchSilence(voice);
    await _shareScreen();
    debugPrint('assistant overlay: screen attached');
  }

  /// 浮窗里没有"停止"按钮，所以用 App 自己已经在报的电平判断说完了：
  /// 电平超过阈值并持续 [speakHold] 才算"开口"，之后连续安静 [silenceGap] 就收口；最多听 [listenCap]。
  ///
  /// 这几个数就是手感旋钮（用户 2026-12-03 17:0x 定的"按 1 来"：先把停顿放宽到 1.8s）：
  ///   · 停顿多、爱分句的人：把 [silenceGap] 调大（2.0–2.5s）；
  ///   · 环境吵、一直不收口：把 [speakLevel] 调高；
  ///   · 说话轻、开不了口：把 [speakLevel] 调到 0.10–0.12。
  static const speakLevel = 0.15;
  static const speakHold = Duration(milliseconds: 250);
  static const silenceGap = Duration(milliseconds: 1800);
  static const listenCap = Duration(seconds: 20);

  static void _watchSilence(VoiceInputController voice) {
    var spoke = false;
    var loudSince = DateTime.now();
    var quietSince = DateTime.now();
    final started = DateTime.now();
    var done = false;
    Timer? timer;

    void stopNow() {
      if (done) return;
      done = true;
      timer?.cancel();
      unawaited(voice.stop());
      // 兜底：这一轮结束时如果没等到 onDictated（例如完全没说话、只出了错误消息），
      // 也要把浮窗收掉，别留一张死在桌面上的卡片。
      unawaited(Future<void>.delayed(const Duration(milliseconds: 2500), _dismissNow));
    }

    // 用定时器轮询电平，而不是只听 ValueNotifier：电平**不变**时它不会通知，
    // 于是"一直很安静"这种最该收口的情况反而永远不触发（17:02 实测踩到）。
    void evaluate() {
      if (done) return;
      final now = DateTime.now();
      final level = voice.level.value;
      if (level >= speakLevel) {
        quietSince = now;
        // 需要连续高于阈值一小会儿才算真的开口：门响、碰一下麦克风不算。
        if (!spoke && now.difference(loudSince) >= speakHold) spoke = true;
      } else {
        loudSince = now;
        if (spoke && now.difference(quietSince) >= silenceGap) {
          debugPrint('assistant overlay: silence ${silenceGap.inMilliseconds}ms -> stop');
          stopNow();
          return;
        }
      }
      if (now.difference(started) >= listenCap) {
        debugPrint('assistant overlay: ${listenCap.inSeconds}s cap -> stop');
        stopNow();
      }
    }

    timer = Timer.periodic(const Duration(milliseconds: 200), (_) => evaluate());
    _stopWatching = () {
      done = true;
      timer?.cancel();
    };
  }

  /// 上一轮的监听（再次触发时要先摘掉，别叠着）。
  static void Function()? _stopWatching;

  /// 直接收起浮窗（没有 onDictated 时的兜底）。
  static Future<void> _dismissNow() async {
    try {
      await assistantOverlayChannel.invokeMethod<void>('dismiss');
    } on MissingPluginException {
      // 已经关了。
    } on PlatformException {
      // 同上。
    }
  }
  /// 识别完成后自动收起浮窗（原生 `dismiss` → finish），字幕先停一会儿让人看清。
  static Future<void> _dismissAfterReading({bool quiet = false}) async {
    await Future<void>.delayed(Duration(milliseconds: quiet ? 1000 : 1400));
    try {
      await assistantOverlayChannel.invokeMethod<void>('dismiss');
    } on MissingPluginException {
      // 浮窗已经关了。
    } on PlatformException {
      // 同上。
    }
  }

  /// 与 `assistant_talk.dart` 同一条路：无障碍采样优先，不弹投屏授权。
  static Future<void> _shareScreen() async {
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
      }
      if (state?['accessibility'] != true && state?['projection_active'] != true) {
        await _phone.invokeMapMethod<String, Object?>('companionScreenState', const {
          'op': 'request_projection',
        });
      }
    } on MissingPluginException {
      // 桌面 / 测试环境：没有原生侧。
    } on PlatformException {
      // 屏幕拿不到不影响语音。
    }
  }
}

/// home shell 里一行安装。
void installAssistantOverlay(WidgetRef ref, {ValueChanged<bool>? onReveal}) =>
    AssistantOverlayBridge.install(ref, onReveal: onReveal);
