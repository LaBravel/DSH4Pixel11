// app/lib/today/sources/today_values.dart
//
// `dsh/today` 的**共享词汇**：回包类型、错误码、跨子源共用的 DTO。
// 单独一个文件是为了让 7 个 `*_source.dart` 与 `today_source.dart` 之间
// 只走「都依赖词汇层」这一条单向边，而不是互相 import 成环。
//
// 对应文档：design/06-today-channel-protocol.md（形状）、
//   app/android/.../today/README.md（Kotlin 侧实际字段）
//
// 依赖通道方法：无。**不 import flutter**。
// 失败返回：本文件只定义"失败怎么说"，不产生失败。

/// Kotlin 侧 `TodayErr` 的 Dart 镜像。改这里必须同步 mod/kotlin/TodayContract.kt。
///
/// wire 值必须稳定可 grep：它们会进 `today_run.error` 与 `today_channel_health.last_error`。
abstract final class TodayErr {
  static const badArgument = 'TODAY_ERR_BAD_ARGUMENT';
  static const internal = 'TODAY_ERR_INTERNAL';
  static const unsupported = 'TODAY_ERR_UNSUPPORTED';
  static const channelAbsent = 'TODAY_ERR_CHANNEL_ABSENT';

  static const usagePermission = 'TODAY_ERR_USAGE_PERMISSION';
  static const usageUnavailable = 'TODAY_ERR_USAGE_UNAVAILABLE';

  static const noticePermission = 'TODAY_ERR_NOTICE_PERMISSION';

  /// 行程短信：没有 `READ_SMS`。行程那一块会写"缺短信权限"，不是"没行程"。
  static const smsPermission = 'TODAY_ERR_SMS_PERMISSION';
  static const noticeUnbound = 'TODAY_ERR_NOTICE_UNBOUND';

  static const healthPermission = 'TODAY_ERR_HEALTH_PERMISSION';
  static const healthUnavailable = 'TODAY_ERR_HEALTH_UNAVAILABLE';
  static const healthReadFailed = 'TODAY_ERR_HEALTH_READ_FAILED';

  /// 定位拿不到：无权限 / 系统定位关闭 / 5 秒内没 fix。
  static const locationUnavailable = 'TODAY_ERR_LOCATION_UNAVAILABLE';

  /// `device.*` 拿不到：畸形返回值 / 通道异常（这 13 个都免危险权限）。
  static const deviceUnavailable = 'TODAY_ERR_DEVICE_UNAVAILABLE';

  /// `notification.dnd` 没有勿扰访问权限（`ACCESS_NOTIFICATION_POLICY` 未开）。
  ///
  /// Kotlin 侧**不抛异常**：返回 `hasAccess:false` + 当前值。Dart 侧必须把它映射成
  /// degraded（这里这个码），而不是当成功 —— 否则上层会以为"改成功了"。
  static const dndPermission = 'TODAY_ERR_DND_PERMISSION';

  /// `alarm.create` 没建成（没有能处理 ACTION_SET_ALARM 的时钟 App / 两次都失败）。
  static const alarmFailed = 'TODAY_ERR_ALARM_FAILED';

  /// `notification.delete` 被拒（参数闸 / notFound / packageMismatch / listenerUnbound）。
  static const noticeDeleteFailed = 'TODAY_ERR_NOTICE_DELETE_FAILED';

  /// **只在 Dart 侧产生**：该通道还在失败冷却窗口里（`today_channel_health.retire_at_ms`），
  /// 本次采集直接跳过、不去打它（arch §8.4 的退避阶梯要真执行，不能只记账）。
  static const channelCooling = 'TODAY_ERR_CHANNEL_COOLING';
}

/// 通道回包。三种结局各有构造器（06 §通用约定 1）：
///   [TodayReply.ok]       拿到了值
///   [TodayReply.empty]    **拿到了，但确实没有**（`ok && !hasValue`，例如"当前没有闹钟"）
///   [TodayReply.degraded] 拿不到（null / 异常 / 权限缺失）→ 上层记 degraded，不写 0 行
final class TodayReply<T extends Object> {
  const TodayReply.ok(T this.value) : code = null, message = null;

  /// ok 但没有值。与 [TodayReply.degraded] 的区别是"通道正常、事实就是没有"。
  const TodayReply.empty() : value = null, code = null, message = null;

  const TodayReply.degraded(String this.code, [this.message]) : value = null;

  final T? value;
  final String? code;
  final String? message;

  bool get ok => code == null;

  bool get hasValue => value != null;

  Map<String, Object?> toJson() => {'ok': ok, 'code': code, 'message': message};
}

/// `perm.*` 的页面/目标（Kotlin README 的 `perm.open {what}` 表）。
enum TodaySettingsPage { usage, notification, health, contacts, sms, alarm, overlay, dnd }

/// `perm.status` 的结果（Kotlin 侧现在回 **9 个键**）。**永不抛异常**，取不到就是 false / -1。
///
/// ```json
/// { "usage": false, "notification": true, "notificationGranted": true, "notificationBound": true,
///   "health": false, "healthSdk": 31, "dnd": false, "contacts": false, "location": false }
/// ```
///
/// 两个容易误用的点：
///   1. `notification` = **可用**（授权 **且** 绑定），不是"授权了"。历史 bug：以前用
///      `getActiveNotifications()` 试探，而那个调用只证明"有权限"、不证明"服务活着"，
///      于是"已授权但未绑定"报 true，上层以为能读、`notices.since` 却返空 →
///      被当成"今天没通知"。要细分看 `notificationGranted` / `notificationBound`。
///   2. `notices.since` **只要求授权**（`notificationGranted`），不要求绑定 ——
///      它读的是 prefs 里的历史计数，服务没绑上不代表历史没了。
///      **不要**用 `notification` 去 gate `notices.since`。
final class TodayPermissions {
  const TodayPermissions({
    required this.usage,
    required this.notification,
    required this.health,
    required this.healthSdk,
    this.notificationGranted = false,
    this.notificationBound = false,
    this.dnd = false,
    this.contacts = false,
    this.location = false,
    this.sms = false,
  });

  const TodayPermissions.none()
    : usage = false,
      notification = false,
      health = false,
      healthSdk = healthSdkUnknown,
      notificationGranted = false,
      notificationBound = false,
      dnd = false,
      contacts = false,
      location = false,
      sms = false;

  final bool usage;

  /// 通知能力**可用** = [notificationGranted] && [notificationBound]。
  final bool notification;

  /// 通知使用权已授权（设置里勾上了）。
  final bool notificationGranted;

  /// `NotificationListenerService` 已绑定（服务活着，`getActiveNotifications` 可用）。
  final bool notificationBound;

  final bool health;

  /// Health Connect provider 状态：`1` = 没装 HC、`2` = 装了但 provider 太旧需要更新、
  /// `3` = 可用、`-1` = 调用抛异常（未知）。**不是 SDK 版本号**。
  final int healthSdk;

  /// 勿扰访问（`ACCESS_NOTIFICATION_POLICY`）。`notification.dnd` 的写侧靠它。
  final bool dnd;

  /// 联系人读权限（manifest 已声明，能力尚未实现）。
  final bool contacts;

  /// 定位权限（COARSE / FINE 任一）。
  final bool location;

  /// 短信读权限（`READ_SMS`）：行程短信（机票 / 车票 / 酒店确认）靠它。
  ///
  /// 这是**危险权限**，本应用不申请、不弹框；用户在系统设置里自己开。
  /// 没开时 `travel.sms` 返回 null（= 读不到），早报里写"缺短信权限"而不是"没行程"。
  final bool sms;

  /// `healthSdk` 的四个合法取值（`3` 才代表能读）。
  static const healthSdkAvailable = 3;
  static const healthSdkNotInstalled = 1;
  static const healthSdkProviderUpdateRequired = 2;
  static const healthSdkUnknown = -1;

  bool get healthReadable => health && healthSdk == healthSdkAvailable;

  static TodayPermissions fromWire(Object? wire) {
    if (wire is! Map) return const TodayPermissions.none();
    final legacy = wire['notification'] == true;
    final granted = wire.containsKey('notificationGranted') ? wire['notificationGranted'] == true : legacy;
    final bound = wire.containsKey('notificationBound') ? wire['notificationBound'] == true : legacy;
    return TodayPermissions(
      usage: wire['usage'] == true,
      // 新实现优先用两个细分键；老实现只回 notification 时按"授权且绑定"处理。
      notification: wire.containsKey('notificationGranted') ? granted && bound : legacy,
      notificationGranted: granted,
      notificationBound: bound,
      health: wire['health'] == true,
      healthSdk: (wire['healthSdk'] as num?)?.toInt() ?? healthSdkUnknown,
      dnd: wire['dnd'] == true,
      contacts: wire['contacts'] == true,
      location: wire['location'] == true,
      sms: wire['sms'] == true,
    );
  }

  @override
  String toString() =>
      'TodayPermissions(usage=$usage, notification=$notification '
      '(granted=$notificationGranted, bound=$notificationBound), health=$health, '
      'healthSdk=$healthSdk, dnd=$dnd, contacts=$contacts, location=$location)';
}

/// `usage.range` 的一行。
final class TodayUsageRow {
  const TodayUsageRow({required this.pkg, required this.label, required this.ms, required this.launches});

  final String pkg;
  final String label;

  /// 前台时长（毫秒）。
  final int ms;
  final int launches;

  static TodayUsageRow? tryFromWire(Object? wire) {
    if (wire is! Map) return null;
    final pkg = wire['pkg'];
    if (pkg is! String || pkg.isEmpty) return null;
    final label = wire['label'];
    return TodayUsageRow(
      pkg: pkg,
      label: label is String && label.isNotEmpty ? label : pkg,
      ms: (wire['ms'] as num?)?.toInt() ?? 0,
      launches: (wire['launches'] as num?)?.toInt() ?? 0,
    );
  }

  Map<String, Object?> toJson() => {'pkg': pkg, 'label': label, 'ms': ms, 'launches': launches};
}

/// `health.range` 的聚合结果。**每个指标都能是 null**（null = 没有数据，0 = 有数据且为 0）。
final class TodayHealthDay {
  const TodayHealthDay({this.steps, this.sleepMinutes, this.restingHr, this.exerciseMinutes, this.source});

  final int? steps;
  final int? sleepMinutes;
  final double? restingHr;
  final int? exerciseMinutes;
  final String? source;

  bool get isEmpty => steps == null && sleepMinutes == null && restingHr == null && exerciseMinutes == null;

  static TodayHealthDay fromWire(Object? wire) {
    if (wire is! Map) return const TodayHealthDay();
    final hr = wire['restingHr'];
    return TodayHealthDay(
      steps: (wire['steps'] as num?)?.toInt(),
      sleepMinutes: (wire['sleepMinutes'] as num?)?.toInt(),
      restingHr: hr is num ? hr.toDouble() : null,
      exerciseMinutes: (wire['exerciseMinutes'] as num?)?.toInt(),
      source: wire['source'] is String ? wire['source']! as String : null,
    );
  }

  Map<String, Object?> toJson() => {
    'steps': steps,
    'sleepMinutes': sleepMinutes,
    'restingHr': restingHr,
    'exerciseMinutes': exerciseMinutes,
    'source': source,
  };
}

/// `notices.since` 的 `byPackage` 一行。
final class TodayNoticePackageCount {
  const TodayNoticePackageCount({required this.pkg, required this.count});

  final String pkg;
  final int count;

  static TodayNoticePackageCount? tryFromWire(Object? wire) {
    if (wire is! Map) return null;
    final pkg = wire['pkg'];
    if (pkg is! String || pkg.isEmpty) return null;
    return TodayNoticePackageCount(pkg: pkg, count: (wire['count'] as num?)?.toInt() ?? 0);
  }
}

/// `notices.since` 的 `samples` 一行。
///
/// ⚠ 已知偏差（Kotlin README「与协议的三处偏差」第 3 条）：`title` 现在是**应用名**，
/// 不是通知标题 —— 通知正文只存在于内存里的 `NoticeInbox.segments`，`take()` 会消费它。
final class TodayNoticeSample {
  const TodayNoticeSample({required this.pkg, required this.title, required this.atMs});

  final String pkg;
  final String title;
  final int atMs;

  static TodayNoticeSample? tryFromWire(Object? wire) {
    if (wire is! Map) return null;
    final pkg = wire['pkg'];
    if (pkg is! String || pkg.isEmpty) return null;
    final title = wire['title'];
    return TodayNoticeSample(pkg: pkg, title: title is String ? title : '', atMs: (wire['atMs'] as num?)?.toInt() ?? 0);
  }
}

/// `notices.since` 的结果。
final class TodayNoticeBatch {
  const TodayNoticeBatch({required this.count, this.byPackage = const [], this.samples = const []});

  const TodayNoticeBatch.empty() : count = 0, byPackage = const [], samples = const [];

  final int count;
  final List<TodayNoticePackageCount> byPackage;
  final List<TodayNoticeSample> samples;

  bool get isEmpty => count == 0 && samples.isEmpty;

  static TodayNoticeBatch fromWire(Object? wire) {
    if (wire is! Map) return const TodayNoticeBatch.empty();
    List<T> parse<T>(Object? raw, T? Function(Object?) one) => raw is List
        ? [
            for (final item in raw)
              if (one(item) case final value?) value,
          ]
        : const [];
    return TodayNoticeBatch(
      count: (wire['count'] as num?)?.toInt() ?? 0,
      byPackage: parse(wire['byPackage'], TodayNoticePackageCount.tryFromWire),
      samples: parse(wire['samples'], TodayNoticeSample.tryFromWire),
    );
  }
}
