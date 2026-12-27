// The phone's digital assistant (Android): whether this app holds the role, and
// asking for it.
//
// An app cannot remap the power key. Android decides what a long press of power
// and the assistant gesture do, and both go to the app holding ROLE_ASSISTANT —
// so taking this role over is the only way in. The system shows its own
// confirmation; the person may refuse, and this side just says what it sees.
//
// Native: android/.../assistant/ (MethodChannel `dsh/assistant_role`,
// AssistantEntryActivity for the incoming ASSIST intent). Android only: on
// HarmonyOS and iOS the section is not shown.

import 'package:flutter/services.dart';

/// What the phone says about the role, as one answer.
class AssistantRoleStatus {
  const AssistantRoleStatus({required this.supported, required this.holder});

  /// The phone has the role to ask for at all.
  final bool supported;

  /// This app is the digital assistant now: the gesture and a long press of power come here.
  final bool holder;

  static const unknown = AssistantRoleStatus(supported: true, holder: false);
}

/// Where a request ended: the system's own confirmation, the assistant row in
/// Android Settings, or nothing that could be opened.
enum AssistantRoleRequest { role, settings, failed }

class AssistantRole {
  const AssistantRole([this._channel = const MethodChannel('dsh/assistant_role')]);

  final MethodChannel _channel;

  /// The current state; a build without the native side reads as "not the assistant"
  /// rather than stopping the page.
  Future<AssistantRoleStatus> status() async {
    try {
      final raw = await _channel.invokeMapMethod<String, Object?>('status');
      if (raw == null) return AssistantRoleStatus.unknown;
      return AssistantRoleStatus(supported: raw['supported'] == true, holder: raw['holder'] == true);
    } on MissingPluginException {
      return AssistantRoleStatus.unknown;
    } on PlatformException {
      return AssistantRoleStatus.unknown;
    }
  }

  /// Asks Android to make this app the assistant. The answer arrives on screen, not here:
  /// the person confirms in the system's dialog, so read [status] again after.
  Future<AssistantRoleRequest> request() async {
    try {
      return switch (await _channel.invokeMethod<String>('requestRole')) {
        'role' => AssistantRoleRequest.role,
        'settings' => AssistantRoleRequest.settings,
        _ => AssistantRoleRequest.failed,
      };
    } on MissingPluginException {
      return AssistantRoleRequest.failed;
    } on PlatformException {
      return AssistantRoleRequest.failed;
    }
  }

  /// The assistant row in Android Settings — to switch back, or after a refusal.
  Future<bool> openSettings() async {
    try {
      return await _channel.invokeMethod<bool>('openSettings') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
}
