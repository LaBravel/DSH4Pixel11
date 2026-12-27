// app/lib/today/sources/notice_source.dart
//
// 通知面：读取（`notices.since`）+ 两个动作（`notification.delete` / `notification.dnd`）。
//
// 对应文档：Kotlin README §`notices.since` / §`notification.delete` / §`notification.dnd`
//
// 放在同一个接口的理由：它们都吃"通知使用权"这一个授权，且 `dnd` 的可写性直接由
// `perm.status.dnd` 决定 —— 拆成两个接口会让"读通知"和"管通知"重复声明同一个前提。
//
// 依赖权限：`BIND_NOTIFICATION_LISTENER_SERVICE`（读 + 删）；
//   `ACCESS_NOTIFICATION_POLICY`（`notification.dnd` 的写侧，特殊权限）。
// 失败返回：[TodayReply]；**永不抛异常**。
//
// ⚠ `notification.dnd` 的关键约定：未授权时 Kotlin **不抛**，返回
// `{mode:<当前值>, hasAccess:false}`。Dart 侧必须映射成
// `TodayReply.degraded(TODAY_ERR_DND_PERMISSION)` —— 当成功会让上层以为"改成功了"。

import 'today_values.dart';

/// `notification.delete` 的结果。
final class TodayNoticeDeletion {
  const TodayNoticeDeletion({required this.deleted, this.reason});

  final bool deleted;

  /// `notFound` / `packageMismatch` / `listenerUnbound` / `invalidKey` 等（Kotlin 侧稳定值）。
  final String? reason;

  static TodayNoticeDeletion? tryFromWire(Object? wire) {
    if (wire is! Map) return null;
    return TodayNoticeDeletion(deleted: wire['deleted'] == true, reason: wire['reason'] as String?);
  }

  Map<String, Object?> toJson() => {'deleted': deleted, 'reason': reason};
}

/// 勿扰模式（`notification.dnd` 的读/写值）。
enum TodayDndMode {
  all('all'),
  priority('priority'),
  none('none'),
  alarms('alarms');

  const TodayDndMode(this.wire);

  final String wire;

  static TodayDndMode? tryParse(Object? wire) {
    for (final mode in TodayDndMode.values) {
      if (mode.wire == wire) return mode;
    }
    return null;
  }
}

/// `notification.dnd` 的结果：当前模式 + 有没有写权限。
final class TodayDndState {
  const TodayDndState({required this.mode, required this.hasAccess});

  final TodayDndMode mode;

  /// false = 没有 `ACCESS_NOTIFICATION_POLICY`，本次的写入请求**没生效**。
  final bool hasAccess;

  static TodayDndState? tryFromWire(Object? wire) {
    if (wire is! Map) return null;
    final mode = TodayDndMode.tryParse(wire['mode']);
    if (mode == null) return null;
    return TodayDndState(mode: mode, hasAccess: wire['hasAccess'] == true);
  }

  Map<String, Object?> toJson() => {'mode': mode.wire, 'hasAccess': hasAccess};
}

abstract interface class NoticeSource {
  /// `notices.since {sinceMs}`；`null`（未授权）→ degraded。
  ///
  /// **gate 是"授权"而不是"可用"**：Kotlin 侧只要求 `notificationGranted`，
  /// 因为读的是 prefs 里的历史计数，服务没绑上不代表历史没了。
  /// Dart 侧**不要**用 `TodayPermissions.notification`（= 授权且绑定）预先拦这个调用 ——
  /// 那会把"已授权但未绑定"误判成"今天没通知"。
  ///
  /// ⚠ 已知偏差：`count` 是**日粒度**（Kotlin README 偏差 2），`samples.title` 是应用名（偏差 3）。
  Future<TodayReply<TodayNoticeBatch>> noticesSince({required int sinceMs});

  /// `notification.delete {key, packageName}`：**单条**删除，没有批量形态。
  ///
  /// 被拒（参数闸 / 不存在 / 包名不匹配 / listener 未绑定）→ degraded，`reason` 在 message 里。
  Future<TodayReply<TodayNoticeDeletion>> notificationDelete({required String key, required String packageName});

  /// `notification.dnd {mode?}`：不传 `mode` 就是只读当前值。
  ///
  /// 没有勿扰访问权限 → degraded(`TODAY_ERR_DND_PERMISSION`)，**不是**成功。
  Future<TodayReply<TodayDndState>> notificationDnd({TodayDndMode? mode});
}

/// 只实现 [NoticeSource] 的假实现。
class FakeNoticeSource implements NoticeSource {
  FakeNoticeSource({
    this.batch,
    this.deletion,
    TodayDndMode dnd = TodayDndMode.all,
    this.dndHasAccess = true,
    this.channelAbsent = false,
  }) : dnd = dnd;

  /// null = 未授权（degraded）。
  TodayNoticeBatch? batch;
  TodayNoticeDeletion? deletion;
  TodayDndMode dnd;
  bool dndHasAccess;
  bool channelAbsent;

  /// 记录调用过什么（断言"只读调用没写 mode"之类）。
  final List<TodayDndMode?> dndRequests = <TodayDndMode?>[];

  /// `noticesSince` 被真正调用了几次（冷却测试 + "gate 放宽"回归用）。
  int noticeCalls = 0;

  @override
  Future<TodayReply<TodayNoticeBatch>> noticesSince({required int sinceMs}) async {
    noticeCalls++;
    if (channelAbsent) return const TodayReply.degraded(TodayErr.channelAbsent, '插件没注册');
    final value = batch;
    if (value == null) return const TodayReply.degraded(TodayErr.noticePermission, '没有通知使用权');
    return TodayReply.ok(value);
  }

  @override
  Future<TodayReply<TodayNoticeDeletion>> notificationDelete({required String key, required String packageName}) async {
    if (channelAbsent) return const TodayReply.degraded(TodayErr.channelAbsent, '插件没注册');
    final value = deletion;
    if (value == null) {
      return const TodayReply.degraded(TodayErr.noticeDeleteFailed, 'listenerUnbound');
    }
    if (!value.deleted) {
      return TodayReply.degraded(TodayErr.noticeDeleteFailed, value.reason ?? 'notFound');
    }
    return TodayReply.ok(value);
  }

  @override
  Future<TodayReply<TodayDndState>> notificationDnd({TodayDndMode? mode}) async {
    dndRequests.add(mode);
    if (channelAbsent) return const TodayReply.degraded(TodayErr.channelAbsent, '插件没注册');
    if (!dndHasAccess) {
      return const TodayReply.degraded(TodayErr.dndPermission, '没有勿扰访问权限（hasAccess=false）');
    }
    final next = mode ?? dnd;
    dnd = next;
    return TodayReply.ok(TodayDndState(mode: next, hasAccess: true));
  }
}
