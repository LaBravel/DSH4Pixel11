/// Private build of dsh4pixel11: this app talks to nothing owned by the
/// upstream dsh-go project — no update checks or installs, no anonymous usage
/// upload, no official plugin market, forum, workshop or hosted sharing.
///
/// A compile-time constant, never a runtime or remote switch: with it true the
/// official endpoints are not read, requested or written to. Kept next to the
/// code that would otherwise reach them so the cut is easy to audit.
library;

import 'package:shared_preferences/shared_preferences.dart';

const bool kPrivateBuild = true;

/// SharedPreferences entries a public dsh-go build may have left behind: the
/// cached update offer and its check/install bookkeeping, the official market
/// copy, anonymous usage statistics (daily counts, install id, ledgers) and
/// the star prompt's counters. User data (sessions, hosts, credentials,
/// `hosted_links`) is not in this list and is never touched.
const privateStalePreferenceKeys = <String>[
  'update_auto_check',
  'update_skipped_version',
  'update_last_checked',
  'update_last_attempt',
  'update_endpoint',
  'update_mirror',
  'update_latest',
  'update_installed_sha256',
  'update_patch_failed',
  'market.official',
  'usage_stats_enabled',
  'usage_stats_noticed',
  'usage_stats_days',
  'usage_stats_iid',
  'usage_stats_iid_since',
  'usage_stats_failed_at',
  'usage_stats_closed_day',
  'usage_stats_v4_noticed',
  'usage_stats_v4_ledger',
  'star_prompt',
  'community.feed',
  'community.fetchedAt',
  'community.source',
];

/// Drops [privateStalePreferenceKeys] once; safe to call on every launch.
Future<void> purgePrivateStalePreferences(SharedPreferences prefs) async {
  for (final key in privateStalePreferenceKeys) {
    if (prefs.containsKey(key)) await prefs.remove(key);
  }
}
