// 设置 › AI › 本地模型：Gemini Nano（AICore）四个端上能力的**三态**与**下载入口**。
//
// 四个能力其实共用同一个端上引擎，缺的往往是各自那一小块 LoRA 适配器，所以
// 状态要按能力逐个看（真机实测：摘要=可用，校对/改写=需下载），下载也只能
// 一个一个来。这一页是"下载"的唯一入口：读屏、摘要这些业务路径只回报状态，
// 永不自己下模型（几十 MB，不该被一次读屏花掉用户的流量和电）。
//
// 协议：`status()` 一次问全四个、`download(task)` 只触发不等待，下没下完靠
// 2 秒一次轮询 `status()`（见 lib/nano/nano_channel.dart 与
// design/15-nano-settings.md）。

import 'dart:async';

import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../nano/nano_channel.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import 'settings_widgets.dart';

class NanoSettingsPage extends StatefulWidget {
  const NanoSettingsPage({super.key});

  @override
  State<NanoSettingsPage> createState() => _NanoSettingsPageState();
}

class _NanoSettingsPageState extends State<NanoSettingsPage> {
  static const _channel = NanoChannel();

  NanoSnapshot _snapshot = NanoSnapshot.empty;

  /// 第一次 `status()` 有没有回来过：没回来之前是"正在检查"，不是"不可用"。
  bool _loaded = false;

  /// 本页发起的下载（原生也是 DOWNLOADING，但那一刻 snapshot 还没刷新）。
  final Set<NanoCapability> _busy = {};

  /// 一次下载的结果，挂在那一行的副标题上：失败就说失败，超时就说还没下完。
  final Map<NanoCapability, String> _notes = {};

  /// 「屏幕像素不出设备」：开着时读屏只给模型本地识别出来的文字，截图不出设备。
  bool _pixelsLocal = true;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    final snapshot = await _channel.status();
    final pixels = await _channel.pixelsLocal();
    if (!mounted) return;
    setState(() {
      _snapshot = snapshot;
      _pixelsLocal = pixels;
      _loaded = true;
    });
  }

  /// 切换「屏幕像素不出设备」。写不进去就回滚，并如实说没写进去。
  Future<void> _setPixelsLocal(bool on) async {
    final l10n = context.l10n;
    final previous = _pixelsLocal;
    setState(() => _pixelsLocal = on);
    if (await _channel.setPixelsLocal(on)) return;
    if (!mounted) return;
    setState(() => _pixelsLocal = previous);
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(l10n.nanoPixelsLocalFailed)),
    );
  }

  /// 触发下载并轮询到有结果：可用、失败，或者一分钟还没下完（那就如实说还没下完，
  /// 按钮还给用户 —— 不假装成功，也不把功能锁死）。
  Future<void> _download(NanoCapability capability) async {
    final l10n = context.l10n;
    setState(() {
      _busy.add(capability);
      _notes.remove(capability);
    });
    if (!await _channel.download(capability)) {
      if (!mounted) return;
      setState(() {
        _busy.remove(capability);
        _notes[capability] = l10n.nanoDownloadFailed;
      });
      return;
    }
    var outcome = l10n.nanoDownloadPending;
    for (var attempt = 0; attempt < NanoChannel.pollAttempts; attempt++) {
      await Future<void>.delayed(NanoChannel.pollInterval);
      if (!mounted) return;
      final snapshot = await _channel.status();
      if (!mounted) return;
      setState(() => _snapshot = snapshot);
      final status = snapshot[capability];
      if (status == NanoStatus.available) {
        setState(() => _busy.remove(capability));
        return;
      }
      // 下着下着变成不可用，是这个能力在这台机器上根本跑不起来。
      if (status == NanoStatus.unavailable) {
        outcome = l10n.nanoDownloadFailed;
        break;
      }
    }
    if (!mounted) return;
    setState(() {
      _busy.remove(capability);
      _notes[capability] = outcome;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return AppPage.list(
      title: l10n.nanoSettingsTitle,
      children: [
        // 隐私开关放在能力列表**前面**：它是这一页最要紧的一条，不是附注。
        SettingsSection(
          title: l10n.nanoSectionPrivacy,
          footer: Text(l10n.nanoPixelsLocalFooter),
          children: [
            SettingsTile(
              key: const ValueKey('nano-pixels-local'),
              icon: AppIcons.shieldCheck,
              title: l10n.nanoPixelsLocalTitle,
              subtitle: l10n.nanoPixelsLocalBody,
              chevron: false,
              trailing: Switch(
                value: _pixelsLocal,
                onChanged: (on) => unawaited(_setPixelsLocal(on)),
              ),
            ),
          ],
        ),
        SettingsSection(
          title: l10n.nanoSectionCapabilities,
          footer: Text(_footer(l10n)),
          children: [
            if (!_loaded)
              SettingsTile(
                key: const ValueKey('nano-loading'),
                icon: AppIcons.model,
                tinted: false,
                title: l10n.nanoLoading,
                chevron: false,
              )
            else if (_snapshot.unreadable)
              SettingsTile(
                key: const ValueKey('nano-unreadable'),
                icon: AppIcons.model,
                tinted: false,
                title: l10n.nanoChannelUnavailable,
                chevron: false,
              )
            else
              for (final capability in NanoCapability.values) _capabilityTile(l10n, capability),
          ],
        ),
        SettingsSection(
          children: [
            SettingsTile(
              key: const ValueKey('nano-refresh'),
              icon: AppIcons.regenerate,
              tinted: false,
              chevron: false,
              title: l10n.nanoRefresh,
              onTap: _loaded ? () => unawaited(_refresh()) : null,
            ),
          ],
        ),
        const SizedBox(height: 72),
      ],
    );
  }

  Widget _capabilityTile(L10n l10n, NanoCapability capability) {
    final status = _snapshot[capability];
    final busy = _busy.contains(capability) || status == NanoStatus.downloading;
    final note = _notes[capability];
    final pitch = _pitch(l10n, capability);
    // 本页刚点完「下载」、原生那边还没翻成 DOWNLOADING 的那一下，也算下载中。
    final label = Text(
      _label(l10n, busy ? NanoStatus.downloading : status),
      style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
    );
    // 只有「需下载」才给按钮：下载中不给（防重复触发），可用/不可用只报状态。
    final Widget trailing = status == NanoStatus.downloadable && !busy
        ? Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              label,
              const SizedBox(width: 8),
              TextButton(onPressed: () => unawaited(_download(capability)), child: Text(l10n.nanoDownload)),
            ],
          )
        : label;
    return SettingsTile(
      key: ValueKey('nano-${capability.key}'),
      icon: _icon(capability),
      tinted: false,
      chevron: false,
      title: _name(l10n, capability),
      subtitle: note == null ? pitch : '$pitch $note',
      trailing: trailing,
    );
  }

  String _footer(L10n l10n) =>
      _loaded && !_snapshot.unreadable && !_snapshot.anySupported ? l10n.nanoUnsupported : l10n.nanoFooter;

  IconData _icon(NanoCapability capability) => switch (capability) {
    NanoCapability.imageDescription => AppIcons.addImage,
    NanoCapability.summary => AppIcons.summary,
    NanoCapability.proofread => AppIcons.readText,
    NanoCapability.rewrite => AppIcons.edit,
    NanoCapability.prompt => AppIcons.forward,
  };

  String _name(L10n l10n, NanoCapability capability) => switch (capability) {
    NanoCapability.imageDescription => l10n.nanoFeatureImageDescription,
    NanoCapability.summary => l10n.nanoFeatureSummary,
    NanoCapability.proofread => l10n.nanoFeatureProofread,
    NanoCapability.rewrite => l10n.nanoFeatureRewrite,
    NanoCapability.prompt => l10n.nanoFeaturePrompt,
  };

  String _pitch(L10n l10n, NanoCapability capability) => switch (capability) {
    NanoCapability.imageDescription => l10n.nanoPitchImageDescription,
    NanoCapability.summary => l10n.nanoPitchSummary,
    NanoCapability.proofread => l10n.nanoPitchProofread,
    NanoCapability.rewrite => l10n.nanoPitchRewrite,
    NanoCapability.prompt => l10n.nanoPitchPrompt,
  };

  String _label(L10n l10n, NanoStatus status) => switch (status) {
    NanoStatus.available => l10n.nanoStatusAvailable,
    NanoStatus.downloadable => l10n.nanoStatusDownloadable,
    NanoStatus.downloading => l10n.nanoStatusDownloading,
    NanoStatus.unavailable => l10n.nanoStatusUnavailable,
    NanoStatus.unknown => l10n.nanoStatusUnknown,
  };
}
