// app/lib/today/ui/today_panel_model.dart
//
// 今日页的**纯 Dart 视图模型**：把权限 / 采集结果 / 信号计数折成"这一页要显示的行"。
// 不含任何 Flutter 类型（widget、Color、TextStyle 都在 today_page.dart），
// 所以它能在没有 Flutter SDK 的机器上被 `dart analyze` + `dart test` 覆盖。
//
// 对应文档：design/03-arch.md §7（按需接入的权限引导）、06 协议（perm.open 的目标）
//
// 依赖通道方法：无。只吃 [TodayPermissions] / [TodayRunSummary] / [TodaySignalCounts]。
// 失败返回：不抛异常；缺数据就是 `null` 字段 + `permissionsError`。

import '../sources/today_values.dart';
import '../today_controller.dart';

/// 权限行（今日设置页那几行的固定顺序）。
///
/// 只列 `perm.status` **真的暴露了状态**的项：日历 / 精确闹钟虽然能 `perm.open` 过去，
/// 但 `perm.status` 没有对应字段，硬渲染成"未授权"就是编（设置页把它们标成"暂未接入"）。
enum TodayPermissionRowId { usage, notification, health, contacts, sms, location, dnd }

/// 一行权限：显示名由 UI 走 l10n，这里只给"要哪一项 + 通没通 + 引导去哪个设置页"。
final class TodayPermissionRow {
  const TodayPermissionRow({required this.id, required this.granted, this.settingsPage});

  final TodayPermissionRowId id;
  final bool granted;

  /// `perm.open {what}` 的目标（产品的唯一权限入口，**不弹系统权限框**）。
  ///
  /// null = Kotlin 的 `perm.open` 表里没有这一项（当前只有 `location`）：
  /// 这一行只显示状态，不显示"去开启"按钮 —— 比给一个点了没反应的目标诚实。
  final TodaySettingsPage? settingsPage;

  bool get needsAction => !granted;

  Map<String, Object?> toJson() => {'id': id.name, 'granted': granted, 'settingsPage': settingsPage?.name};
}

/// 信号计数：总数与**已过期**（TTL 到了）的条数。
///
/// 显示"过期 N 条"是为了让人直观看到 TTL 过滤在工作（arch §4.3）。
final class TodaySignalCounts {
  const TodaySignalCounts({this.total = 0, this.fresh = 0});

  final int total;

  /// `ts + ttl_ms >= now` 的条数（早报只看这些）。
  final int fresh;

  int get expired => total - fresh;

  bool get isEmpty => total == 0;

  Map<String, Object?> toJson() => {'total': total, 'fresh': fresh, 'expired': expired};
}

/// 一条通道在最近一次采集里的结局（`ok` / `empty` / `TODAY_ERR_*`）。
final class TodayChannelResult {
  const TodayChannelResult({required this.channel, required this.outcome});

  /// 'usage.system-api' / 'health.connect' / 'notice.listener'。
  final String channel;

  /// 采集器状态名（ok/empty）或稳定错误码（TODAY_ERR_*）。
  final String outcome;

  bool get ok => outcome == 'ok';
  bool get empty => outcome == 'empty';
  bool get degraded => !ok && !empty;

  /// 显示名由 UI 走 l10n（三条通道各有一个名字）。
  Map<String, Object?> toJson() => {'channel': channel, 'outcome': outcome};
}

/// 今日页的全部显示数据。
final class TodayPanelModel {
  const TodayPanelModel({
    this.permissionsLoaded = false,
    this.permissionRows = const [],
    this.permissionsError,
    this.collecting = false,
    this.lastRun,
    this.lastRunError,
    this.briefRequestedToday = false,
    this.counts = const TodaySignalCounts(),
  });

  /// 权限是否已经读到（没读到就别渲染成"全部未授权"，那是误导）。
  final bool permissionsLoaded;
  final List<TodayPermissionRow> permissionRows;

  /// 权限读失败的原因（`TODAY_ERR_*` 或异常文本）；null = 正常。
  final String? permissionsError;

  /// 正在采集（按钮置灰）。
  final bool collecting;

  /// 最近一次采集摘要（含每通道结局）。
  final TodayRunSummary? lastRun;

  /// 最近一次采集的整体失败原因（`failed` 时的 code）。
  final String? lastRunError;

  /// 今天是否已经请求过早报（`today_run(today.brief/requested)`）。
  final bool briefRequestedToday;

  final TodaySignalCounts counts;

  bool get running => collecting;

  /// 每通道一行；没采过就是空列表（UI 显示"还没采过"）。
  List<TodayChannelResult> get channels => [
    for (final entry in (lastRun?.channels ?? const <String, String>{}).entries)
      TodayChannelResult(channel: entry.key, outcome: entry.value),
  ];

  /// 有效的权限行（读失败时 UI 应该显示错误而不是五条"未授权"）。
  bool get hasPermissionData => permissionsLoaded && permissionsError == null;

  TodayPanelModel copyWith({
    bool? permissionsLoaded,
    List<TodayPermissionRow>? permissionRows,
    String? permissionsError,
    bool? collecting,
    TodayRunSummary? lastRun,
    String? lastRunError,
    bool? briefRequestedToday,
    TodaySignalCounts? counts,
  }) => TodayPanelModel(
    permissionsLoaded: permissionsLoaded ?? this.permissionsLoaded,
    permissionRows: permissionRows ?? this.permissionRows,
    // 这两个是"清空"语义：传 null 也要能覆盖掉旧错误，所以显式走 bool 开关。
    permissionsError: permissionsError ?? (permissionsLoaded == true ? null : this.permissionsError),
    collecting: collecting ?? this.collecting,
    lastRun: lastRun ?? this.lastRun,
    lastRunError: lastRunError ?? this.lastRunError,
    briefRequestedToday: briefRequestedToday ?? this.briefRequestedToday,
    counts: counts ?? this.counts,
  );

  /// 从权限结果折出五行。顺序固定（usage → notification → health → contacts → location）。
  static List<TodayPermissionRow> rowsOf(TodayPermissions permissions) => [
    TodayPermissionRow(
      id: TodayPermissionRowId.usage,
      granted: permissions.usage,
      settingsPage: TodaySettingsPage.usage,
    ),
    // 这行显示的是"可用"（授权 + 绑定）：未绑定也显示未开，因为现在读不到通知。
    TodayPermissionRow(
      id: TodayPermissionRowId.notification,
      granted: permissions.notification,
      settingsPage: TodaySettingsPage.notification,
    ),
    TodayPermissionRow(
      id: TodayPermissionRowId.health,
      granted: permissions.healthReadable,
      settingsPage: TodaySettingsPage.health,
    ),
    TodayPermissionRow(
      id: TodayPermissionRowId.contacts,
      granted: permissions.contacts,
      settingsPage: TodaySettingsPage.contacts,
    ),
    // 短信：行程（机票/车票/酒店确认）的唯一稳定来源。危险权限，用户自己去权限页开。
    TodayPermissionRow(
      id: TodayPermissionRowId.sms,
      granted: permissions.sms,
      settingsPage: TodaySettingsPage.sms,
    ),
    // Kotlin 的 perm.open 表里没有 location（只有 usage/notification/health/contacts/
    // calendar/alarm/overlay/dnd），所以这一行只显示状态、不给按钮。
    TodayPermissionRow(id: TodayPermissionRowId.location, granted: permissions.location),
    TodayPermissionRow(id: TodayPermissionRowId.dnd, granted: permissions.dnd, settingsPage: TodaySettingsPage.dnd),
  ];
}
