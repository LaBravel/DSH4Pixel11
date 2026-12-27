// app/lib/today/mcp/today_snapshot.dart
//
// 给 `today_data` MCP server 用的**快照文件**。
//
// 为什么是快照而不是让 server 直接查库：
//   · 引擎（node）跑在 PRoot 里，`/` 是 `filesDir/runtime/rootfs`，**看不到 App 的私有目录**
//     （`files/today/today.sqlite` 在 PRoot 眼里不存在）；
//   · PRoot 里没有 sqlite3 二进制，node 也没有内置 sqlite 驱动（Node 22 的实验 API 不可靠）。
//   所以由 App 把当前视图写成 JSON，放进 rootfs 里 server 能读到的地方：
//     `rootfs/opt/dsh-app/today/today.json`
//
// 什么时候写：采集完、记忆接受/拒绝/忘掉、常在地改过。**延迟秒级**，问答够用。
//
// 写失败不抛：这是"锦上添花"的能力，坏了不该影响采集本身。

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;

import 'package:path_provider/path_provider.dart';

/// rootfs 里 server 读的那个路径（guest 路径），与 `TodayGuest.SNAPSHOT` 对齐。
const String todaySnapshotGuestPath = '/opt/dsh-app/today/today.json';

/// 把快照写进 rootfs。返回是否写成（rootfs 还没装/路径不可写时返回 false）。
Future<bool> writeTodaySnapshot(Map<String, Object?> snapshot) async {
  try {
    final dir = await getApplicationSupportDirectory();
    // path_provider 的 support 目录与 filesDir 同根：<files>/files? 实测就是 filesDir。
    // 注意：rootfs 是**目录**。这里必须用 Directory.existsSync() —— 用 File 探目录
    // 永远返回 false（真机踩到：日志说"没有 rootfs"，shell 里 stat 却好端端的）。
    final rootfs = Directory('${dir.path}/runtime/rootfs');
    if (!rootfs.existsSync()) {
      debugPrint('[today/snapshot] no rootfs at ${rootfs.path}');
      return false;
    }
    final target = File('${rootfs.path}$todaySnapshotGuestPath');
    target.parent.createSync(recursive: true);
    await target.writeAsString(const JsonEncoder.withIndent('  ').convert(snapshot));
    debugPrint('[today/snapshot] wrote ${target.path}');
    return true;
  } on Object catch (error) {
    debugPrint('[today/snapshot] write failed: $error');
    return false;
  }
}
