// `dsh/nano` 的 Dart 封装：端上模型（Gemini Nano / AICore）四个能力的
// **状态** 与 **显式下载**。
//
// 协议与 Kotlin 侧逐字对齐（design/15-nano-settings.md）：
//   `status()`        → {"imageDescription": int, "summary": int, "proofread": int, "rewrite": int}
//   `download(task)`  → bool（是否认得这个任务名；**不代表下完了**）
//
// 原生侧不改状态、不编结果：码值就是 ML Kit 的 FeatureStatus
// （0 UNAVAILABLE / 1 DOWNLOADABLE / 2 DOWNLOADING / 3 AVAILABLE）。
// 通道整条没有答复（鸿蒙、iOS、桌面、旧安装包）时给 [NanoSnapshot.empty]，
// 由设置页如实说"读不到"，而不是把"读不到"说成"这台设备不支持"。

import 'package:flutter/services.dart';

/// 四个端上能力。`key` 是通道里的名字，也是 `status()` 的字段名。
enum NanoCapability {
  imageDescription('imageDescription'),
  summary('summary'),
  proofread('proofread'),
  rewrite('rewrite'),

  /// 自由提示词（直接模型访问）：结构化屏幕理解走它，输出 JSON。
  prompt('prompt');

  const NanoCapability(this.key);

  final String key;
}

/// 一个能力的状态。前四个与 ML Kit 的 `FeatureStatus` 一一对应。
enum NanoStatus {
  /// 这台设备/系统没有这个能力（没 AICore、机型不支持）。
  unavailable(0),

  /// 模型或该任务的 LoRA 在这台设备上，但还没下载：**只有用户点「下载」才会下**。
  downloadable(1),

  /// 正在下载（别重复触发）。
  downloading(2),

  /// 下载好了，可以用。
  available(3),

  /// 读不到（通道没答复、或者回了个不认识的码）。这和"不可用"是两回事。
  unknown(-1);

  const NanoStatus(this.code);

  /// 线上的码值；[unknown] 不在协议里，只在本端出现。
  final int code;

  static NanoStatus parse(Object? code) => switch (code) {
    0 => NanoStatus.unavailable,
    1 => NanoStatus.downloadable,
    2 => NanoStatus.downloading,
    3 => NanoStatus.available,
    _ => NanoStatus.unknown,
  };
}

/// 一次 `status()` 的结果。
class NanoSnapshot {
  const NanoSnapshot(this.statuses);

  final Map<NanoCapability, NanoStatus> statuses;

  /// 通道没有答复：不是"四个都不可用"。
  bool get unreadable => statuses.isEmpty;

  NanoStatus operator [](NanoCapability capability) => statuses[capability] ?? NanoStatus.unknown;

  /// 这台设备上至少有能跑（或能下载）的一个能力。
  bool get anySupported => statuses.values.any((s) => s != NanoStatus.unavailable && s != NanoStatus.unknown);

  static const empty = NanoSnapshot({});
}

/// `dsh/nano` 通道。
class NanoChannel {
  const NanoChannel([this.channel = const MethodChannel('dsh/nano')]);

  final MethodChannel channel;

  /// 下载后多久问一次 `status()`（协议就是"立即返回 + 轮询"）。
  static const pollInterval = Duration(seconds: 2);

  /// 最多问这么多次：一分钟还没下完就当"稍后再看"，按钮回到可重试。
  static const pollAttempts = 30;

  Future<NanoSnapshot> status() async {
    try {
      final raw = await channel.invokeMapMethod<String, Object?>('status');
      if (raw == null) return NanoSnapshot.empty;
      return NanoSnapshot({for (final capability in NanoCapability.values) capability: NanoStatus.parse(raw[capability.key])});
    } on PlatformException {
      return NanoSnapshot.empty;
    } on MissingPluginException {
      return NanoSnapshot.empty;
    }
  }

  /// 触发下载，立即返回；true 只表示原生认了这个任务名。
  /// 「屏幕像素不出设备」当前是否开着（默认开）。
  ///
  /// 读不到就返回 true：宁可少传一张图，也不要因为通道异常把像素放出去。
  Future<bool> pixelsLocal() async {
    try {
      return await channel.invokeMethod<bool>('pixelsLocal') ?? true;
    } catch (_) {
      return true;
    }
  }

  /// 切换「屏幕像素不出设备」。返回 false 表示没写进去（原生侧拒绝了），UI 要如实回滚。
  Future<bool> setPixelsLocal(bool on) async {
    try {
      return await channel.invokeMethod<bool>('setPixelsLocal', {'on': on}) ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> download(NanoCapability capability) async {
    try {
      return await channel.invokeMethod<bool>('download', {'task': capability.key}) ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }
}
