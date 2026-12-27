// What a 语音通话 recognizer has to do: take a recording and return its text.
// 语音通话 is off in this build; 语音输入 only listens on the phone or the
// engine's on-device model (see voice_settings.dart).

import 'dart:typed_data';

abstract class VoiceCloud {
  /// The longest recording it takes, in seconds.
  int get maxSeconds;

  /// What was said in [wav] (16 kHz mono PCM16).
  Future<String> transcribe(Uint8List wav);
}
