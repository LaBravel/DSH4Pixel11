// A plugin `.dshgo` file opened with or shared to the app lands here: it is
// decoded and its "install plugin" confirmation opens. This is the only share
// code this build reads (plugin import); share links, profiles and
// conversation replays are gone.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../links/app_links.dart';
import '../../share_code/share_codec.dart';
import '../../share_code/share_models.dart';
import '../../state/plugins_state.dart';
import '../common/app_dialog.dart';
import '../plugins/plugin_actions.dart' show runPluginInstall;

/// Short copy for a share code that can't be opened.
String shareOpenError(Object error) => switch (error) {
  ShareFormatException(reason: 'newer format') => appL10n.pluginsShareNeedsUpdate,
  ShareFormatException() => appL10n.pluginsShareUnusable,
  ShareDecodeException() => appL10n.pluginsShareDamaged,
  FileSystemException() => appL10n.pluginsShareFileReadFailed,
  _ => appL10n.pluginsShareOpenFailed,
};

/// Opens a `.dshgo` file's plugin install confirmation.
Future<bool> openShareFile(BuildContext context, File file) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  try {
    if (await file.length() > maxShareBodyBytes * 2) throw const ShareDecodeException('file too large');
    final bytes = await file.readAsBytes();
    if (!context.mounted) return true;
    final plugin = await compute(_decodePlugin, bytes);
    if (!context.mounted) return true;
    await _confirmAndInstall(context, plugin);
  } catch (e) {
    if (context.mounted) messenger?.showSnackBar(SnackBar(content: Text(shareOpenError(e))));
  }
  return true;
}

SharedPlugin _decodePlugin(Uint8List bytes) {
  final String text;
  try {
    text = utf8.decode(bytes);
  } on FormatException {
    throw const FileSystemException('not UTF-8');
  }
  final envelope = readShareEnvelope(text);
  final json = decodeShareJson(envelope.code);
  if (ShareKind.parse(json['kind']) != ShareKind.plugin) throw const ShareFormatException('unsupported');
  return (SharePayload.fromJson(json) as PluginShare).plugin;
}

Future<void> _confirmAndInstall(BuildContext context, SharedPlugin plugin) async {
  final l10n = context.l10n;
  final container = ProviderScope.containerOf(context, listen: false);
  final messenger = ScaffoldMessenger.maybeOf(context);
  final spec = plugin.spec;
  if (spec == null || plugin.source == PluginSourceKind.official) {
    messenger?.showSnackBar(SnackBar(content: Text(l10n.pluginsOfficialUnavailable)));
    return;
  }
  final host = container.read(pluginHostProvider);
  if (host == null) {
    messenger?.showSnackBar(SnackBar(content: Text(l10n.pluginsConnectToManage)));
    return;
  }
  if (!host.canInstall) {
    messenger?.showSnackBar(SnackBar(content: Text(l10n.marketInstallRefused)));
    return;
  }
  final facts = [
    if (plugin.summary != null) plugin.summary!,
    '${l10n.pluginsSource}: ${plugin.repository ?? plugin.source.name}',
    '${l10n.commonVersion}: ${plugin.version ?? plugin.gitRef ?? '—'}',
  ];
  final ok = await showAppDialog<bool>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: Text(l10n.pluginsInstallPlugin),
      scrollable: true,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(plugin.displayTitle, style: Theme.of(dialog).textTheme.titleMedium),
          const SizedBox(height: 8),
          for (final line in facts) Padding(padding: const EdgeInsets.only(bottom: 4), child: Text(line)),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(l10n.commonCancel)),
        FilledButton(onPressed: () => Navigator.pop(dialog, true), child: Text(l10n.commonInstall)),
      ],
    ),
  );
  if (ok != true || !context.mounted) return;
  if (!identical(container.read(pluginHostProvider), host)) return;
  final installed = container.read(installedPluginsProvider).value?.any((b) => b.name == plugin.name) ?? false;
  final integrity = plugin.source == PluginSourceKind.npm && plugin.version != null && plugin.integrity != null
      ? (version: plugin.version!, integrity: plugin.integrity!)
      : null;
  await runPluginInstall(
    context,
    PluginInstallRequest(
      name: plugin.name,
      spec: spec,
      title: plugin.displayTitle,
      replaceInstalled: installed,
      integrity: integrity,
    ),
  );
}

/// Put it once inside the home route, next to [LinkHost]. It draws nothing:
/// it registers `.dshgo` files with the link router.
class ShareCodeHost extends ConsumerStatefulWidget {
  const ShareCodeHost({super.key});

  @override
  ConsumerState<ShareCodeHost> createState() => _ShareCodeHostState();
}

class _ShareCodeHostState extends ConsumerState<ShareCodeHost> {
  VoidCallback? _off;

  @override
  void initState() {
    super.initState();
    final router = ref.read(linkRouterProvider);
    _off = router.registerFileHandler(shareFileExtension, _file);
  }

  BuildContext? get _ui {
    final routed = ref.read(linkRouterProvider).context;
    if (routed != null) return routed;
    return mounted ? context : null;
  }

  Future<bool> _file(Uri uri) async {
    final ui = _ui;
    if (ui == null) return false;
    return openShareFile(ui, File(uri.toFilePath()));
  }

  @override
  void dispose() {
    _off?.call();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
