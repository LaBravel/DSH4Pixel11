// What a plugin `.dshgo` share code carries: one plugin. Readers are strict
// about what may be installed from a file — public npm packages at an exact
// version, GitHub / https git at a ref, or an official bundle to switch on —
// and lenient about display text.

import 'package:dsh_client/dsh_client.dart' show isExactSemver;
import 'package:flutter/foundation.dart';

/// Body format version. A reader refuses bodies newer than it knows.
const shareFormatVersion = 1;

/// Body kinds this build reads: only a plugin.
enum ShareKind {
  plugin;

  static ShareKind? parse(Object? value) => value == 'plugin' ? plugin : null;
}

/// Something in a share body is malformed or not allowed.
class ShareFormatException implements Exception {
  const ShareFormatException(this.reason);
  final String reason;

  @override
  String toString() => 'ShareFormatException: $reason';
}

/// Where a shared plugin comes from.
enum PluginSourceKind {
  npm,
  github,
  git,

  /// An official optional bundle shipped with DSH: only switched on.
  official,
}

final _packageName = RegExp(r'^(?:@[a-z0-9][a-z0-9._~-]*/)?[a-z0-9][a-z0-9._~-]*$');
final _githubShorthand = RegExp(
  r'^github:([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)#([A-Za-z0-9_./-]+)(&path:/[A-Za-z0-9_./@+-]+)?$',
);
final _gitHttps = RegExp(
  r'^git\+https://([A-Za-z0-9.-]+)/([A-Za-z0-9_./-]+?)(?:\.git)?#([A-Za-z0-9_./-]+)(&path:/[A-Za-z0-9_./@+-]+)?$',
);
final _integrity = RegExp(r'^sha(256|384|512)-[A-Za-z0-9+/]+={0,2}$');

bool isPackageName(String name) => name.length <= 214 && _packageName.hasMatch(name);

/// One shared plugin.
@immutable
class SharedPlugin {
  const SharedPlugin({
    required this.name,
    required this.source,
    this.spec,
    this.version,
    this.integrity,
    this.title,
    this.author,
    this.summary,
  });

  /// npm package name (the bundle name DSH lists it under).
  final String name;
  final PluginSourceKind source;

  /// What `pluginManager/installBundle` gets; null for [PluginSourceKind.official].
  final String? spec;

  /// Exact version (npm: required; git: informational).
  final String? version;

  /// npm `dist.integrity` at share time (`sha512-…`).
  final String? integrity;
  final String? title;
  final String? author;

  /// One line.
  final String? summary;

  String get displayTitle => (title?.trim().isNotEmpty ?? false) ? title!.trim() : name;

  /// `owner/repo` of a GitHub source; the host of another git source.
  String? get repository {
    final s = spec;
    if (s == null) return null;
    if (_githubShorthand.firstMatch(s) case final m?) return '${m.group(1)}/${m.group(2)}';
    if (_gitHttps.firstMatch(s) case final m?) {
      return m.group(1) == 'github.com' ? m.group(2)!.split('/').take(2).join('/') : m.group(1);
    }
    return null;
  }

  /// npm for a plain version; the git ref otherwise.
  String? get gitRef {
    final s = spec;
    if (s == null) return null;
    return (_githubShorthand.firstMatch(s) ?? _gitHttps.firstMatch(s))?.group(3);
  }

  /// Validates and builds; throws [ShareFormatException] for anything a file
  /// may not install.
  factory SharedPlugin.fromJson(Object? json) {
    if (json is! Map) throw const ShareFormatException('plugin is not an object');
    final name = _str(json['name']);
    if (name == null || !isPackageName(name)) throw const ShareFormatException('bad plugin name');
    final sourceName = _str(json['source']);
    final source = PluginSourceKind.values.where((k) => k.name == sourceName).firstOrNull;
    if (source == null) throw const ShareFormatException('unknown plugin source');
    final spec = _str(json['spec']);
    final version = _str(json['version']);
    final integrity = _str(json['integrity']);
    switch (source) {
      case PluginSourceKind.npm:
        if (version == null || !isExactSemver(version)) throw const ShareFormatException('npm needs an exact version');
        if (spec != '$name@$version') throw const ShareFormatException('npm spec must be name@version');
        if (integrity != null && !_integrity.hasMatch(integrity)) throw const ShareFormatException('bad integrity');
      case PluginSourceKind.github:
        final ok =
            spec != null && (_githubShorthand.hasMatch(spec) || (_gitHttps.firstMatch(spec)?.group(1) == 'github.com'));
        if (!ok) throw const ShareFormatException('not a GitHub spec');
      case PluginSourceKind.git:
        if (spec == null || !_gitHttps.hasMatch(spec)) throw const ShareFormatException('not an https git spec');
      case PluginSourceKind.official:
        if (spec != null) throw const ShareFormatException('official bundles carry no spec');
    }
    return SharedPlugin(
      name: name,
      source: source,
      spec: spec,
      version: version != null && isExactSemver(version) ? version : null,
      integrity: source == PluginSourceKind.npm ? integrity : null,
      title: _text(json['title'], 80),
      author: _text(json['author'], 80),
      summary: _text(json['summary'], 200),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is SharedPlugin && other.name == name && other.source == source && other.spec == spec;

  @override
  int get hashCode => Object.hash(name, source, spec);
}

/// A shared body.
@immutable
sealed class SharePayload {
  const SharePayload();

  ShareKind get kind;

  /// Validates a decoded body.
  static SharePayload fromJson(Object? json) {
    if (json is! Map) throw const ShareFormatException('body is not an object');
    final v = json['v'];
    if (v is! int || v < 1) throw const ShareFormatException('no format version');
    if (v > shareFormatVersion) throw const ShareFormatException('newer format');
    return switch (ShareKind.parse(json['kind'])) {
      ShareKind.plugin => PluginShare(SharedPlugin.fromJson(json['plugin'])),
      null => throw const ShareFormatException('unknown kind'),
    };
  }
}

final class PluginShare extends SharePayload {
  const PluginShare(this.plugin);

  final SharedPlugin plugin;

  @override
  ShareKind get kind => ShareKind.plugin;
}

String? _str(Object? v) => v is String && v.isNotEmpty ? v : null;

/// Display text: trimmed, one line, at most [max] characters.
String? _text(Object? v, int max) {
  if (v is! String) return null;
  final t = v.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (t.isEmpty) return null;
  return t.length <= max ? t : '${t.substring(0, max - 1)}…';
}
