// app/lib/today/memory/memory_model.dart
//
// P3 记忆三层的**纯数据模型**：文档层 / 索引层 / 确认队列，以及把「谁能进文档层」
// 做成**类型**而不是约定。
//
// 对应文档：design/08-p3-memory-layers.md §二（三层）/ §三（表）/ §六（写入纪律）
//
// 依赖通道方法：无。**不 import flutter**，可脱离 Flutter 绑定编译与单测。
// 失败返回：构造期非法输入抛 ArgumentError（开发者错误）；运行期失败由
//   memory_store / memory_promoter 用返回值表达，不抛给 UI。
//
// 本文件最重要的一件事（08 §六 / §七.3）：
//
//   进文档层只有两条路：用户明确说过（user_stated），或用户在确认队列里点头过
//   （confirmed_inference）。**没有第三条**。
//
// 它在类型上被堵死，不靠注释也不靠 if：
//   1. [MemorySource] 只有两个取值 —— `inferred_direct` 这个字符串**根本不存在**；
//   2. 写文档层的入口 [DocAdmission] 是 sealed 的两个变体：[UserStatedAdmission]
//      与 [ConfirmedAdmission]，后者**只能**由 [ConfirmedInference] 构造，
//      而 [ConfirmedInference] 唯一的工厂要求一个 `resolved == accepted` 的 pending；
//   3. 所以 `MemoryStore.upsertDoc(...)` 的签名里**没有 source 参数** ——
//      调用方想说"这是推断"都没有地方可写。

import 'dart:convert';

/// 文档层（`today_memory_doc`）能记录的三类东西。
enum MemoryKind {
  fact('fact'),
  preference('preference'),
  convention('convention');

  const MemoryKind(this.wire);

  final String wire;

  static MemoryKind fromWire(String wire) => MemoryKind.values.firstWhere(
    (kind) => kind.wire == wire,
    orElse: () => throw ArgumentError.value(wire, 'kind', '未知的记忆类型'),
  );
}

/// **文档层唯一的 source 取值**（08 §六）。故意没有 inferred / guessed 之类的成员。
enum MemorySource {
  /// 用户在对话里明确说过的。
  userStated('user_stated'),

  /// 用户在确认队列里点头过的推断。
  confirmedInference('confirmed_inference');

  const MemorySource(this.wire);

  final String wire;

  static MemorySource? tryFromWire(String wire) {
    for (final source in MemorySource.values) {
      if (source.wire == wire) return source;
    }
    return null;
  }
}

/// 确认队列的结论（`today_memory_pending.resolved`）。null = 还没问 / 没答。
enum MemoryResolution {
  accepted('accepted'),
  rejected('rejected');

  const MemoryResolution(this.wire);

  final String wire;

  static MemoryResolution? tryFromWire(String? wire) {
    if (wire == null) return null;
    for (final resolution in MemoryResolution.values) {
      if (resolution.wire == wire) return resolution;
    }
    return null;
  }
}

/// 「已确认的推断」凭据。
///
/// **唯一的造法**：[ConfirmedInference.fromAcceptedPending]，且必须给一个
/// `resolved == accepted` 的 pending。没有公开构造器、没有 const 字面量可用，
/// 所以"凭空造一个凭据去写文档层"在类型上不可能。
///
/// 为什么不收 `source` 字符串：字符串能被拼、能被默认值、能写成 `'inferred'`；
/// 而一个只能从 accepted 的 pending 派生的对象不能被伪造。
final class ConfirmedInference {
  const ConfirmedInference._({
    required this.pendingId,
    required this.kind,
    required this.name,
    required this.value,
    required this.confirmedAtMs,
  });

  /// 唯一入口：只有 accepted 且带证据的 pending 能变成凭据。
  factory ConfirmedInference.fromAcceptedPending(MemoryPending pending, {required int confirmedAtMs}) {
    if (pending.resolution != MemoryResolution.accepted) {
      throw ArgumentError.value(pending.resolution?.wire, 'pending.resolution', '未确认的推断不能进文档层（08 §六）：先 accept 再来');
    }
    if (pending.evidence.isEmpty) {
      throw ArgumentError('没有证据的推断不能进文档层：说不出凭什么，就不该算事实');
    }
    return ConfirmedInference._(
      pendingId: pending.id,
      kind: pending.kind,
      name: pending.name,
      value: pending.value,
      confirmedAtMs: confirmedAtMs,
    );
  }

  final String pendingId;
  final MemoryKind kind;
  final String name;
  final String value;
  final int confirmedAtMs;

  /// 软关联用的引用（08 §四）：指回那条确认记录。
  String get sourceRef => 'pending-$pendingId';
}

/// 写文档层的**准入门票**。sealed：只有两个变体，都代表"用户级的确认"。
///
/// `MemoryStore.upsertDoc` 只接受这个类型 —— 签名里没有 `source` 参数，
/// 所以"把 AI 推断直接写进文档层"这件事没有可表达的写法。
sealed class DocAdmission {
  const DocAdmission();

  /// 用户明确说过。`sourceRef` 建议填会话 id（`session-xxxx`），对应 08 §七.2 的"可追"。
  const factory DocAdmission.userStated({
    required MemoryKind kind,
    required String name,
    required String value,
    String? sourceRef,
    double confidence,
  }) = UserStatedAdmission;

  /// 用户在确认队列里点头过。**只能**由 [ConfirmedInference] 构造。
  const factory DocAdmission.confirmed(ConfirmedInference inference) = ConfirmedAdmission;

  MemorySource get source;
  MemoryKind get kind;
  String get name;
  String get value;
  String? get sourceRef;
  double get confidence;
}

/// 用户明说（08 §六 第 1 种）。
final class UserStatedAdmission extends DocAdmission {
  const UserStatedAdmission({
    required this.kind,
    required this.name,
    required this.value,
    this.sourceRef,
    this.confidence = 1.0,
  });

  @override
  final MemoryKind kind;
  @override
  final String name;
  @override
  final String value;
  @override
  final String? sourceRef;
  @override
  final double confidence;

  @override
  MemorySource get source => MemorySource.userStated;
}

/// 用户点头过的推断（08 §六 第 2 种）。只能由 [ConfirmedInference] 造出来。
final class ConfirmedAdmission extends DocAdmission {
  const ConfirmedAdmission(this.inference);

  final ConfirmedInference inference;

  @override
  MemoryKind get kind => inference.kind;
  @override
  String get name => inference.name;
  @override
  String get value => inference.value;
  @override
  String? get sourceRef => inference.sourceRef;

  /// 确认过的推断给 0.9：是事实，但不是用户亲口说的。
  @override
  double get confidence => 0.9;

  @override
  MemorySource get source => MemorySource.confirmedInference;
}

/// 文档层一行。
final class MemoryDoc {
  const MemoryDoc({
    required this.id,
    required this.kind,
    required this.name,
    required this.value,
    required this.confidence,
    required this.source,
    required this.firstSeenMs,
    required this.updatedMs,
    this.sourceRef,
    this.expiresMs,
    this.deleted = false,
  });

  final String id;
  final MemoryKind kind;
  final String name;
  final String value;
  final double confidence;

  /// 只可能是 [MemorySource] 的两个值之一（08 §六）。
  final MemorySource source;

  /// 软关联：`session-xxxx` / `pending-xxxx`（08 §四）。
  final String? sourceRef;
  final int firstSeenMs;
  final int updatedMs;
  final int? expiresMs;
  final bool deleted;

  bool expiredAt(int nowMs) => expiresMs != null && expiresMs! <= nowMs;

  bool activeAt(int nowMs) => !deleted && !expiredAt(nowMs);

  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind.wire,
    'name': name,
    'value': value,
    'confidence': confidence,
    'source': source.wire,
    'sourceRef': sourceRef,
    'firstSeenMs': firstSeenMs,
    'updatedMs': updatedMs,
    'expiresMs': expiresMs,
    'deleted': deleted,
  };
}

/// 索引层一行：可重建的可检索线索（08 §三）。
final class MemoryIndexEntry {
  const MemoryIndexEntry({
    required this.id,
    required this.docId,
    required this.term,
    required this.weight,
    required this.lastSeenMs,
  });

  final String id;

  /// 指向文档层；`ON DELETE CASCADE`，文档被物理删除后这里不留孤儿。
  final String? docId;
  final String term;
  final double weight;
  final int lastSeenMs;

  Map<String, Object?> toJson() => {'id': id, 'docId': docId, 'term': term, 'weight': weight, 'lastSeenMs': lastSeenMs};
}

/// 确认队列里的一条：AI 推断，等用户点头（08 §二 / §六）。
final class MemoryPending {
  const MemoryPending({
    required this.id,
    required this.kind,
    required this.name,
    required this.value,
    required this.evidence,
    required this.proposedMs,
    this.askedMs,
    this.resolution,
  });

  final String id;
  final MemoryKind kind;
  final String name;
  final String value;

  /// 凭什么这么推断（哪几条 signal）。**空证据永远不问用户**（08 §三 第 3 点 + §五）。
  final MemoryEvidence evidence;
  final int proposedMs;

  /// 已经问过用户的时间（08 §五：一天最多问 1 条，24h 内不重复）。
  final int? askedMs;
  final MemoryResolution? resolution;

  bool get open => resolution == null;

  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind.wire,
    'name': name,
    'value': value,
    'evidence': evidence.toJson(),
    'proposedMs': proposedMs,
    'askedMs': askedMs,
    'resolution': resolution?.wire,
  };
}

/// 证据：支撑这条推断的 signal 引用（存 JSON 字符串，08 §三 第 3 点）。
///
/// 元素形如 `signal:<id>`；只要能从 today_signal 追回具体行即可。
final class MemoryEvidence {
  const MemoryEvidence(this.signalRefs);

  const MemoryEvidence.empty() : signalRefs = const [];

  final List<String> signalRefs;

  bool get isEmpty => signalRefs.where((ref) => ref.trim().isNotEmpty).isEmpty;

  String encode() => jsonEncode(signalRefs);

  /// 解析。坏 JSON / 非列表 / 全空白 → 当作"没有证据"（宁可少问，也不要问不出凭据的问题）。
  static MemoryEvidence decode(String raw) {
    if (raw.trim().isEmpty) return const MemoryEvidence.empty();
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const MemoryEvidence.empty();
      return MemoryEvidence(
        List<String>.unmodifiable(decoded.whereType<String>().where((ref) => ref.trim().isNotEmpty)),
      );
    } catch (_) {
      return const MemoryEvidence.empty();
    }
  }

  Map<String, Object?> toJson() => {'signals': signalRefs};
}
