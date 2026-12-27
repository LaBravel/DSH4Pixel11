import 'dart:async';
import 'dart:math';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener, AppLifecycleState, WidgetsBinding;

import '../l10n/l10n.dart';
import '../runtime/runtime_state.dart';
import '../share_code/share_net.dart';
import 'android_features.dart';
import 'connection_state.dart';
import 'read_list_cache.dart';
import 'read_list_identity.dart';
import 'runtime_capabilities_state.dart';
import 'engine_error_text.dart';
import 'hosts_state.dart';

part 'plugins/installed_plugins.dart';
part 'plugins/plugin_failures.dart';
part 'plugins/plugin_install_queue.dart';

/// Plugin management for the active host.
///
/// Writes go through `pluginManager/*` (the only write path DSH has, the same
/// on every host). Installs come from a local `.tgz` archive, a plugin
/// `.dshgo` file, or an npm/git spec; there is no market index.

/// Reads the integrity the npm registry reports for one version (null when no
/// registry answers).
typedef NpmIntegrityReader = Future<String?> Function(String name, String version);

final npmIntegrityProvider = Provider<NpmIntegrityReader>((ref) {
  final net = ref.watch(shareNetProvider);
  return (name, version) async =>
      (await net.npmFacts(name, version).timeout(const Duration(seconds: 10), onTimeout: () => null))?.integrity;
});

/// Profile `dsh web` runs with; the app starts every host it drives that way.
const pluginProfile = 'web';

/// Install command for hosts the app cannot install on (relay).
String pluginInstallCommand(String spec) => 'dsh plugin --profile $pluginProfile add $spec';
