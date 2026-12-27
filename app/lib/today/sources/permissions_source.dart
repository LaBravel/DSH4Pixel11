// app/lib/today/sources/permissions_source.dart
//
// 权限面：`perm.status`（只读现状）+ `perm.open`（拉起系统设置页）。
//
// 为什么单独一个源、而不是塞进某个数据源：`perm.*` 不属于任何一类数据 ——
// 它服务于所有通道（usage 要 usage 权限、health 要 HC 权限、dnd 要勿扰权限），
// 塞进任何一个子源都会让其它子源反向依赖它。
//
// 对应文档：Kotlin README §`perm.status` / §`perm.open` / §「权限铁律」
//
// 依赖权限：无（只读现状 + 发 Intent）。**本模块永不主动索取权限**，
//   只把用户送到系统设置页，由用户自己勾。
// 失败返回：[TodayReply]；`perm.status` 永不抛，取不到就是 false / -1。

import 'today_values.dart';

abstract interface class TodayPermissionsSource {
  /// `perm.status` → 9 个键：
  /// `usage / notification / notificationGranted / notificationBound / health / healthSdk /
  ///  dnd / contacts / location`。
  ///
  /// 语义要点（都踩过）：
  ///   · `notification` = **可用**（授权 **且** 绑定）。只关心"授权了吗"时用
  ///     `notificationGranted`；只关心"服务活着吗"时用 `notificationBound`。
  ///     **不要**用 `notification` 去 gate `notices.since` —— 读历史计数只要求授权。
  ///   · `healthSdk`：`1` 没装 HC / `2` provider 太旧 / `3` 可用 / `-1` 调用抛异常。
  ///     不是版本号；`healthReadable`（`health && healthSdk == 3`）才是"能读"。
  ///   · Kotlin 对 `health` 有 60 秒缓存（`getGrantedPermissions()` 是很慢的跨进程调用），
  ///     所以"撤销健康权限"最多 60 秒后才翻转，这是设计不是 bug。
  Future<TodayReply<TodayPermissions>> permStatus();

  /// `perm.open {what}`：返回是否成功拉起 Intent，**不等用户在设置里操作**。
  /// 要刷新状态请再调 [permStatus]。
  Future<bool> openSettings(TodaySettingsPage what);
}

/// 只实现 [TodayPermissionsSource] 的假实现。
class FakePermissionSource implements TodayPermissionsSource {
  FakePermissionSource({
    this.permissions = const TodayPermissions(usage: true, notification: true, health: true, healthSdk: 3),
    this.opened = true,
    this.channelAbsent = false,
  });

  TodayPermissions permissions;

  /// `perm.open` 的返回值（false = Intent 没起来）。
  bool opened;
  bool channelAbsent;

  /// 记录被要求打开过哪些页面。
  final List<TodaySettingsPage> openedPages = <TodaySettingsPage>[];

  @override
  Future<TodayReply<TodayPermissions>> permStatus() async => channelAbsent
      ? const TodayReply.degraded(TodayErr.channelAbsent, 'dsh/today 插件没有注册到这个引擎')
      : TodayReply.ok(permissions);

  @override
  Future<bool> openSettings(TodaySettingsPage what) async {
    openedPages.add(what);
    return opened && !channelAbsent;
  }
}
