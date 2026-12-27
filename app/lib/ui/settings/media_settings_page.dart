// 设置 › 能力 › 图像与视频 (docs/design/media-generation.md §5.8): the curated
// page over the media plugin's settings (ui/settings/media/), found under the
// namespace whose schema carries the catalogue (the host may rename the
// instance), else the plugin's own name. The schema form is not drawn here
// any more: services, keys, defaults and the cost guard are curated rows.
// Without the plugin on this host: a prompt pointing at the plugin pages
// (there is no market to install it from).

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/engine_settings_state.dart';
import '../../state/media_generation.dart';
import '../../state/plugins_state.dart';
import '../common/app_sheet.dart';
import '../common/empty_view.dart';
import '../plugins/plugins_screen.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import 'media/media_settings_home.dart';

class MediaSettingsPage extends ConsumerWidget {
  const MediaSettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final namespaces = ref.watch(engineSettingsProvider.select((s) => s.value?.namespaces));
    final ns =
        (namespaces == null ? null : mediaNamespacesOf(namespaces).firstOrNull) ??
        mediaSettingsNamespaces.where((n) => namespaces?.containsKey(n) ?? false).firstOrNull;
    final plugin = ref.watch(mediaPluginProvider);
    if (ns != null) return MediaSettingsHomePage(ns: ns);
    // Still reading what the host has: the scaffold's own loading state.
    if (namespaces == null && plugin == MediaPluginState.ready) {
      return MediaSettingsHomePage(ns: mediaSettingsNamespaces.first);
    }
    return AppPage.list(title: l10n.mediaSettingsTitle, children: const [SizedBox(height: 48), MediaInstallPrompt()]);
  }
}

/// 「图像与视频」 · 「这台主机还没有图像与视频插件」 · the plugin pages, where a
/// local plugin archive can be imported (there is no market in this build).
class MediaInstallPrompt extends ConsumerWidget {
  const MediaInstallPrompt({super.key, this.compact = false, this.onInstalled});

  final bool compact;

  /// Unused without a market install; kept for callers.
  final VoidCallback? onInstalled;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final listed =
        ref
            .watch(installedPluginsProvider)
            .value
            ?.any((b) => isMediaPluginName(b.name) && (b.installed || b.availability == 'profile')) ??
        false;
    final refused = (ref.watch(pluginHostProvider)?.installRefused ?? false) && !listed;
    return EmptyView(
      icon: AppIcons.generateMedia,
      compact: compact,
      title: l10n.mediaInstallTitle,
      message: refused ? l10n.marketInstallRefused : l10n.mediaInstallBody,
      action: OutlinedButton(
        onPressed: () => openMediaPluginMarket(context),
        style: OutlinedButton.styleFrom(
          minimumSize: Size(0, compact ? 38 : 44),
          padding: const EdgeInsets.symmetric(horizontal: 20),
        ),
        child: Text(l10n.mediaInstallAction),
      ),
    );
  }
}

/// The plugin pages (the installed list) — where a local plugin archive is
/// imported; there is no market in this build.
Future<void> openMediaPluginMarket(BuildContext context) =>
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const PluginsScreen()));

/// 生成 where the plugin runs but its catalogue is missing, damaged or of a
/// version this app doesn't know (§4.3): no generation mode, and a word that
/// chat works as usual. The installed plugins are one tap away.
Future<void> showMediaUnavailableSheet(BuildContext context) => showAppSheet<void>(
  context,
  builder: (sheet) => SafeArea(
    top: false,
    child: Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: EmptyView(
        icon: AppIcons.generateMedia,
        compact: true,
        title: context.l10n.mediaUnavailableTitle,
        message: context.l10n.mediaUnavailableBody,
        actionLabel: context.l10n.mediaUnavailableAction,
        onAction: () {
          Navigator.of(sheet).pop();
          openMediaPluginMarket(context);
        },
      ),
    ),
  ),
);

/// 生成 on a host without the plugin (§2.2, M7): the same prompt as a sheet.
Future<void> showMediaInstallSheet(BuildContext context) => showAppSheet<void>(
  context,
  builder: (sheet) => const SafeArea(
    top: false,
    child: Padding(padding: EdgeInsets.only(bottom: 16), child: MediaInstallPrompt(compact: true)),
  ),
);
