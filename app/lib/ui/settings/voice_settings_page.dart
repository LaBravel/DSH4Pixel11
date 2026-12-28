import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../assistant/assistant_role.dart';
import '../../companion/companion_voice_source.dart';
import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../speech/speech_audio.dart';
import '../../speech/speech_settings.dart';
import '../../state/android_features.dart';
import '../../state/streaming_asr_model_state.dart';
import '../../state/streaming_asr_state.dart' show SystemAsrReadiness, ohosStreamingAsrReadyProvider;
import '../../state/voice_settings.dart';
import '../../state/voice_state.dart';
import '../common/app_dialog.dart';
import '../companion/companion_voice_page.dart';
import '../providers/provider_widgets.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'settings_widgets.dart';

String voiceModeLabel(L10n l10n, VoiceMode mode) => switch (mode) {
  VoiceMode.auto => l10n.voiceModeAuto,
  VoiceMode.system => l10n.voiceModeSystem,
  VoiceMode.engine => l10n.voiceModeEngine,
};

/// The 朗读 voice in a few words, for its row.
String speechVoiceLabel(L10n l10n, CompanionVoiceSettings? voice) => switch (voice) {
  null => '',
  CompanionVoiceSettings(source: CompanionVoiceSource.deepseek, deepseekVoice: 'tide') =>
    '${l10n.speechVoiceDeepseek} · ${l10n.speechVoiceTideShort}',
  CompanionVoiceSettings(source: CompanionVoiceSource.deepseek) =>
    '${l10n.speechVoiceDeepseek} · ${l10n.speechVoiceStellaShort}',
  CompanionVoiceSettings(source: CompanionVoiceSource.system) => l10n.companionVoiceSystem,
  CompanionVoiceSettings(source: CompanionVoiceSource.preset) => voice.presetInfo.name,
  CompanionVoiceSettings(source: CompanionVoiceSource.openai) => l10n.companionVoiceOpenai,
  CompanionVoiceSettings(source: CompanionVoiceSource.custom) => l10n.companionVoiceCustom,
};

/// Card edge → content, on all four sides.
const _cardPadding = EdgeInsets.fromLTRB(SettingsMetrics.inset, 14, SettingsMetrics.inset, SettingsMetrics.inset);

/// Between two buttons in a row.
const _buttonGap = 12.0;

class VoiceSettingsTile extends ConsumerWidget {
  const VoiceSettingsTile({super.key, this.tint = 0});
  final int tint;

  @override
  Widget build(BuildContext context, WidgetRef ref) => SettingsTile(
    key: const ValueKey('settings-voice'),
    icon: AppIcons.voice,
    tint: tint,
    spot: SettingsIndex.entry(SettingsPageId.voice),
    value: Text(voiceModeLabel(context.l10n, wordsForIos ? VoiceMode.system : ref.watch(voiceSettingsProvider))),
    onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const VoiceSettingsPage())),
  );
}

class VoiceSettingsPage extends ConsumerStatefulWidget {
  const VoiceSettingsPage({super.key});

  @override
  ConsumerState<VoiceSettingsPage> createState() => _VoiceSettingsPageState();
}

class _VoiceSettingsPageState extends ConsumerState<VoiceSettingsPage> {
  @override
  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final harmonyLocal = ref.watch(harmonyLocalVoiceProvider);
    final stored = ref.watch(voiceSettingsProvider);
    final selected = harmonyLocal ? voiceModeOnHarmonyLocal(stored) : stored;
    final ohos = ref.watch(operatingSystemProvider) == 'ohos';
    final languages = ohos ? ref.watch(voiceCapabilitiesProvider).value?.languages : null;
    final chineseOnly = languages != null && languages.isNotEmpty && languages.every((l) => l.startsWith('zh'));
    final call = ref.watch(callSettingsProvider);
    final calls = ref.read(callSettingsProvider.notifier);
    return AppPage.list(
      title: l10n.voiceSettingsTitle,
      children: [
        SettingsSection(
          title: l10n.speechReadSection,
          footer: Text(l10n.speechReadFooter),
          children: [
            SettingsTile(
              key: const ValueKey('speech-voice'),
              icon: AppIcons.readAloud,
              tinted: false,
              spot: SettingsIndex.entry(SettingsPageId.voiceReading),
              value: Text(speechVoiceLabel(l10n, ref.watch(speechVoiceSettingsProvider))),
              onTap: () =>
                  Navigator.of(context)
                      .push(MaterialPageRoute<void>(builder: (_) => const CompanionVoicePage(shared: true))),
            ),
          ],
        ),
        SettingsSection(
          title: l10n.voiceModeSection,
          footer: harmonyLocal ? Text(l10n.harmonyVoiceLocalLine, key: const ValueKey('voice-local-line')) : null,
          children: [
            if (wordsForIos)
              SettingsTile(title: voiceModeLabel(l10n, VoiceMode.system), subtitle: l10n.iosVoiceSystemHint),
            if (!wordsForIos)
              for (final mode in VoiceMode.values)
                if (!harmonyLocal || mode != VoiceMode.engine)
                  Semantics(
                    checked: selected == mode,
                    inMutuallyExclusiveGroup: true,
                    child: SettingsTile(
                      key: ValueKey('voice-mode-${mode.name}'),
                      title: voiceModeLabel(l10n, mode),
                      subtitle: switch (mode) {
                        VoiceMode.auto => harmonyLocal ? l10n.harmonyVoiceAutoHint : l10n.voiceModeAutoHint,
                        VoiceMode.system =>
                          !ohos
                              ? l10n.voiceModeSystemHint
                              : chineseOnly
                              ? l10n.harmonyVoiceSystemHintChinese
                              : l10n.harmonyVoiceSystemHint,
                        VoiceMode.engine => l10n.voiceModeEngineHint,
                      },
                      trailing: SizedBox.square(
                        dimension: 32,
                        child: Icon(selected == mode ? AppIcons.radioOn : AppIcons.radioOff, size: 24),
                      ),
                      onTap: () => unawaited(ref.read(voiceSettingsProvider.notifier).setMode(mode)),
                    ),
                  ),
          ],
        ),
        if (!wordsForIos && !ohos)
          SettingsSection(
            title: l10n.assistantRoleSection,
            footer: Text(l10n.assistantRoleFooter),
            children: const [AssistantRoleCard()],
          ),
        if (!wordsForIos)
          SettingsSection(
            title: l10n.speechLiveSection,
            footer: Text(ohos ? l10n.speechLiveSystemFooter : l10n.speechLiveFooter),
            // HarmonyOS captions use its own recognizer: nothing to download.
            children: [ohos ? const SystemAsrCard() : const StreamingAsrModelCard()],
          ),
      ],
    );
  }
}

/// 数字助理: a long press of power and the assistant gesture belong to Android, which sends
/// them to whichever app holds the assistant role — an app cannot remap the key itself. Shows
/// whether that is this app, and asks the system for it in one tap
/// (设置 › 默认应用 › 数字助理, the system's own confirmation).
class AssistantRoleCard extends ConsumerStatefulWidget {
  const AssistantRoleCard({super.key});

  @override
  ConsumerState<AssistantRoleCard> createState() => _AssistantRoleCardState();
}

class _AssistantRoleCardState extends ConsumerState<AssistantRoleCard> {
  static const _role = AssistantRole();

  /// Null until the phone has answered: nothing is claimed before then.
  AssistantRoleStatus? _status;

  bool _asking = false;
  AppLifecycleListener? _lifecycle;

  @override
  void initState() {
    super.initState();
    unawaited(_read());
    // The confirmation is the system's own dialog: coming back is when its answer is known.
    _lifecycle = AppLifecycleListener(onResume: () => unawaited(_read()));
  }

  @override
  void dispose() {
    _lifecycle?.dispose();
    super.dispose();
  }

  Future<void> _read() async {
    final status = await _role.status();
    if (mounted) setState(() => _status = status);
  }

  Future<void> _ask() async {
    final l10n = context.l10n;
    setState(() => _asking = true);
    final outcome = await _role.request();
    if (!mounted) return;
    setState(() => _asking = false);
    // Nothing opened: say where to go, rather than leaving the tap without an answer.
    if (outcome == AssistantRoleRequest.failed) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(l10n.assistantRoleMissing)));
      return;
    }
    await _read();
  }

  Future<void> _openSettings() async {
    final l10n = context.l10n;
    final opened = await _role.openSettings();
    if (!opened && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(l10n.assistantRoleMissing)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final status = _status;
    final (label, labelColor) = switch (status) {
      null => ('', colors.textTertiary),
      AssistantRoleStatus(supported: false) => (l10n.assistantRoleUnsupported, colors.textTertiary),
      AssistantRoleStatus(holder: true) => (l10n.assistantRoleCurrent, colors.success),
      AssistantRoleStatus() => (l10n.assistantRoleNotCurrent, theme.colorScheme.onSurfaceVariant),
    };
    final note = switch (status) {
      null || AssistantRoleStatus(supported: false) => null,
      AssistantRoleStatus() => l10n.assistantRoleListeningHint,
    };
    final action = switch (status) {
      null || AssistantRoleStatus(supported: false) => null,
      AssistantRoleStatus(holder: true) => OutlinedButton(
        key: const ValueKey('assistant-role-settings'),
        onPressed: () => unawaited(_openSettings()),
        child: Text(l10n.assistantRoleSwitch),
      ),
      AssistantRoleStatus() => FilledButton(
        key: const ValueKey('assistant-role-request'),
        onPressed: _asking ? null : () => unawaited(_ask()),
        child: Text(l10n.assistantRoleSet),
      ),
    };
    return Padding(
      key: const ValueKey('assistant-role-card'),
      padding: _cardPadding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Flexible(child: Text(l10n.assistantRoleSection, style: settingsTitleStyle(context))),
              const SizedBox(width: 12),
              Flexible(
                child: Text(
                  label,
                  key: const ValueKey('assistant-role-status'),
                  textAlign: TextAlign.end,
                  style: theme.textTheme.bodyMedium?.copyWith(color: labelColor),
                ),
              ),
            ],
          ),
          if (note != null) ...[
            const SizedBox(height: 6),
            Text(note, style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary)),
          ],
          if (action != null) ...[const SizedBox(height: 14), action],
        ],
      ),
    );
  }
}

/// The person's own cloud recognizer (OpenAI-compatible): saved as typed.
class SystemAsrCard extends ConsumerWidget {
  const SystemAsrCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final probe = ref.watch(ohosStreamingAsrReadyProvider);
    final (status, statusColor, note) = switch (probe) {
      AsyncData(value: SystemAsrReadiness.ready) => (
        l10n.voiceModelReady,
        colors.success,
        l10n.speechLiveSystemReadyNote,
      ),
      AsyncData(value: SystemAsrReadiness.busy) => (
        l10n.speechLiveSystemBusy,
        theme.colorScheme.onSurfaceVariant,
        l10n.speechLiveSystemBusyNote,
      ),
      AsyncError(:final error) => (l10n.voiceModelFailed, colors.danger, l10n.speechLiveSystemFailedNote('$error')),
      _ => ('', colors.textTertiary, null),
    };
    final retry = probe is AsyncError || probe.value == SystemAsrReadiness.busy;
    return Padding(
      key: const ValueKey('live-system-card'),
      padding: _cardPadding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Flexible(child: Text(l10n.speechLiveSystemName, style: settingsTitleStyle(context))),
              const SizedBox(width: 12),
              Flexible(
                child: Text(
                  status,
                  textAlign: TextAlign.end,
                  style: theme.textTheme.bodyMedium?.copyWith(color: statusColor),
                ),
              ),
            ],
          ),
          if (note != null) ...[
            const SizedBox(height: 6),
            Text(note, style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary)),
          ],
          if (retry) ...[
            const SizedBox(height: 14),
            OutlinedButton(
              key: const ValueKey('live-system-retry'),
              onPressed: () => ref.invalidate(ohosStreamingAsrReadyProvider),
              child: Text(l10n.commonRetry),
            ),
          ],
        ],
      ),
    );
  }
}

class StreamingAsrModelCard extends ConsumerWidget {
  const StreamingAsrModelCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final model = ref.watch(streamingAsrModelProvider);
    final controller = ref.read(streamingAsrModelProvider.notifier);
    final total = voiceModelMegabytes(model.totalBytes);
    final partial = model.doneBytes > 0 && model.doneBytes < model.totalBytes;
    final (status, statusColor) = switch (model.status) {
      StreamingAsrModelStatus.checking ||
      StreamingAsrModelStatus.cancelling ||
      StreamingAsrModelStatus.deleting => ('', colors.textTertiary),
      StreamingAsrModelStatus.absent => (l10n.voiceModelAbsent, theme.colorScheme.onSurfaceVariant),
      StreamingAsrModelStatus.downloading => ('${(model.fraction * 100).floor()}%', theme.colorScheme.onSurfaceVariant),
      StreamingAsrModelStatus.verifying => (l10n.voiceModelPreparing, theme.colorScheme.onSurfaceVariant),
      StreamingAsrModelStatus.ready when model.blocked => (l10n.speechLiveBlocked, colors.danger),
      StreamingAsrModelStatus.ready => (l10n.voiceModelReady, colors.success),
      StreamingAsrModelStatus.failed => (l10n.voiceModelFailed, colors.danger),
    };
    final note = switch (model.status) {
      StreamingAsrModelStatus.ready when model.blocked => l10n.speechLiveBlockedNote,
      StreamingAsrModelStatus.ready => l10n.speechLiveReadyNote(total),
      StreamingAsrModelStatus.downloading ||
      StreamingAsrModelStatus.absent when partial => l10n.voiceModelBytes(voiceModelMegabytes(model.doneBytes), total),
      StreamingAsrModelStatus.absent || StreamingAsrModelStatus.failed => l10n.speechLiveAbsentNote(total),
      _ => null,
    };
    final Widget? action = switch (model.status) {
      StreamingAsrModelStatus.absent || StreamingAsrModelStatus.failed => FilledButton(
        key: const ValueKey('live-model-download'),
        onPressed: () => unawaited(controller.download()),
        child: Text(partial ? l10n.voiceModelResume : l10n.voiceModelDownload),
      ),
      StreamingAsrModelStatus.downloading || StreamingAsrModelStatus.verifying => OutlinedButton(
        key: const ValueKey('live-model-cancel'),
        onPressed: () => unawaited(controller.cancel()),
        child: Text(l10n.commonCancel),
      ),
      StreamingAsrModelStatus.ready => OutlinedButton(
        key: const ValueKey('live-model-delete'),
        style: OutlinedButton.styleFrom(foregroundColor: colors.danger),
        onPressed: () => unawaited(_delete(context, controller)),
        child: Text(l10n.commonDelete),
      ),
      _ => null,
    };
    return Padding(
      key: const ValueKey('live-model-card'),
      padding: _cardPadding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Flexible(child: Text(l10n.speechLiveName, style: settingsTitleStyle(context))),
              const SizedBox(width: 12),
              Flexible(
                child: Text(
                  status,
                  textAlign: TextAlign.end,
                  style: theme.textTheme.bodyMedium?.copyWith(color: statusColor),
                ),
              ),
            ],
          ),
          if (model.status == StreamingAsrModelStatus.downloading ||
              model.status == StreamingAsrModelStatus.verifying) ...[
            const SizedBox(height: 10),
            ClipRRect(
              borderRadius: AppShape.radiusXs,
              child: LinearProgressIndicator(
                value: model.status == StreamingAsrModelStatus.downloading ? model.fraction : null,
                minHeight: 4,
              ),
            ),
          ],
          if (note != null) ...[
            const SizedBox(height: 6),
            Text(note, style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary)),
          ],
          if (action != null) ...[const SizedBox(height: 14), action],
        ],
      ),
    );
  }

  static Future<void> _delete(BuildContext context, StreamingAsrModelController controller) async {
    final l10n = context.l10n;
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(l10n.speechLiveDeleteTitle),
        content: Text(l10n.speechLiveDeleteBody),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(l10n.commonCancel)),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: DshColors.of(dialog).danger,
              foregroundColor: DshColors.of(dialog).onDanger,
            ),
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(l10n.commonDelete),
          ),
        ],
      ),
    );
    if (ok != true) return;
    Feel.thud();
    await controller.delete();
  }
}

/// One or two equal-width buttons: side by side when every label fits its
/// half, otherwise stacked full width (narrow screens, large text).
class _Actions extends StatelessWidget {
  const _Actions({super.key, required this.labels, required this.children});

  final List<String> labels;
  final List<Widget> children;

  /// A Material 3 button's own side padding, both sides.
  static const _buttonPadding = 48.0;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final style = Theme.of(context).textTheme.labelLarge;
      final scaler = MediaQuery.textScalerOf(context);
      final half = (constraints.maxWidth - _buttonGap) / 2;
      final fits =
          children.length < 2 ||
          labels.every((label) {
            final painter = TextPainter(
              text: TextSpan(text: label, style: style),
              textDirection: Directionality.of(context),
              textScaler: scaler,
              maxLines: 1,
            )..layout();
            final width = painter.width;
            painter.dispose();
            return width + _buttonPadding <= half;
          });
      if (fits) {
        return Row(
          children: [
            for (final (i, button) in children.indexed) ...[
              if (i > 0) const SizedBox(width: _buttonGap),
              Expanded(child: button),
            ],
          ],
        );
      }
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 8, children: children);
    },
  );
}
