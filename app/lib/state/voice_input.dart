// 口述（composer dictation）的那一份 controller：**全 App 只有一个实例**。
//
// 为什么上提到这里：长按电源键的助理浮窗（lib/assistant/assistant_overlay.dart）
// 浮在桌面上时，App 停在首页，ChatScreen 没挂载 —— 之前 `_voice.start()` 只写在
// ChatScreen 里（`_takeCompose()`），浮窗只能往 compose 队列里塞请求，队列没人取，
// 麦克风就不开。现在浮窗直接拿这个 provider 开麦，聊天页也拿同一个实例：
// 麦克风只有一支，谁先按谁说话，不会起两套。
//
// 聊天页把它的输入框借给 controller（`bindComposer`），说话结果照旧写进输入框；
// 浮窗没有输入框，结果走 `start(onDictated:)` 回到聊天那条路。

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../ui/chat/voice/voice_controller.dart';
import '../voice/live_words.dart';
import '../voice/live_words_model.dart';
import '../voice/streaming_pcm.dart';
import 'android_features.dart';
import 'connection_state.dart';
import 'hosts_state.dart';
import 'streaming_asr_state.dart';
import 'streaming_pcm_state.dart';
import 'voice_model_state.dart';
import 'voice_settings.dart';
import 'voice_state.dart';

/// 语音输入用的 controller：聊天页与助理浮窗共用。
final voiceInputControllerProvider = Provider<VoiceInputController>((ref) {
  late final VoiceInputController controller;
  controller = VoiceInputController(
    bridge: ref.read(voiceBridgeProvider),
    mode: () async {
      final mode = await ref.read(voiceSettingsProvider.notifier).ready();
      if (ref.read(harmonyLocalVoiceProvider)) return voiceModeOnHarmonyLocal(mode);
      // The engine's voice model lives on this phone's engine only; on a
      // remote host (DSH Remote) "语音模型" falls back to the phone's own
      // system recognizer, never to a cloud recognizer.
      if (mode == VoiceMode.engine && !ref.read(activeHostProvider).isLocal) return VoiceMode.system;
      return mode;
    },
    harmony: () => ref.read(operatingSystemProvider) == 'ohos',
    liveWords: (onWords) async {
      final pcm = ref.read(streamingPcmCaptureProvider);
      final asr = ref.read(streamingAsrProvider);
      try {
        final chosen = await liveWordsModelOfRef(ref);
        if (chosen == null || !ref.mounted) return null;
        final live = LiveWords(
          pcm,
          asr,
          chosen.model,
          StreamingPcmSource.dictation,
          onWords,
          trial: chosen.trial,
          // End of utterance: dictation stops by itself; the final text
          // still comes from the recognizer chosen in 设置 → 语音.
          onEndpoint: () => unawaited(controller.stop()),
        );
        await live.start();
        return live;
      } on Object catch (_) {
        // Without live words dictation works as before.
        return null;
      }
    },
    // The voice model lives in the on-device engine: it counts for that host only.
    modelReady: () =>
        (ref.read(activeConnectionProvider).value?.isLocal ?? false) &&
        ref.read(voiceModelProvider).status == VoiceModelStatus.ready,
    // The capability probe is async and can finish after a page is gone.
    client: () => ref.read(activeConnectionProvider).value?.client,
    inputOwner: () => ref.read(activeHostProvider),
  );
  // 谁在说话：等安静一刻的东西（朗读、提示音）读这个，浮窗里说话也算。
  controller.addListener(() => ref.read(voiceInputActiveProvider.notifier).set(controller.active));
  ref.onDispose(controller.dispose);
  return controller;
});
