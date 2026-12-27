// app/lib/agent/capability.dart
//
// **能力**：这个 agent 能做的事，只有这一种描述方式。
//
// 存在的理由（用户 2026-12-02）：不要再按"Today 的功能""dsh-go 的功能"分区，
// 而是把两边都裁成同一种东西，由一个注册表统一描述，再从这一个来源生成：
//   · agent 看到的工具清单（MCP tools/list）
//   · agent 看到的"能力目录"（进 system prompt 的固定段）
//   · 每轮自动注入的上下文（context 面）
//
// 三条硬约定：
//   1. `id` 一旦发布就不改（模型见过它，改了等于换工具）；
//   2. `servedBy` 说明谁执行 —— 一个能力只能有一个执行方，避免两套实现各说各话；
//   3. 权限不足的能力**仍然在清单里**，用调用失败码解释（裁决 2：清单稳定优先）。

/// 能力类型。读 = 不改世界；动作 = 改世界；计算 = 纯函数式变换。
enum CapabilityKind { read, act, compute }

/// 能力暴露给模型的方式。
enum CapabilitySurface {
  /// 每轮自动进上下文，模型不用调。
  context,

  /// 模型主动调用。
  tool,

  /// 两者都要（摘要进上下文，明细可查）。
  both,
}

/// 副作用等级。destructive 必须在描述里写明不可撤销。
enum SideEffect { none, reversible, destructive }

/// 谁执行这个能力。
enum CapabilityServer {
  /// `today_data` MCP（App 侧读 today.sqlite 的能力）。
  todayData,

  /// `phone` MCP（Android 控制）。
  phone,

  /// 引擎自身（会话、调度等）。
  engine,

  /// App 进程内的记忆服务（合并后的唯一记忆）。
  memory,
}

final class Capability {
  const Capability({
    required this.id,
    required this.kind,
    required this.surface,
    required this.server,
    required this.title,
    required this.description,
    this.inputSchema = const {'type': 'object', 'properties': {}},
    this.sideEffect = SideEffect.none,
  });

  /// 稳定 id，形如 `today.travel` / `phone.open`。
  final String id;
  final CapabilityKind kind;
  final CapabilitySurface surface;
  final CapabilityServer server;

  /// 给模型看的一行标题（能力目录里的那一行）。
  final String title;

  /// 给模型看的完整说明：什么时候该用、什么时候不该用、失败意味着什么。
  final String description;

  /// 输入 schema（JSON Schema 子集，MCP tools/list 直接吃）。
  final Map<String, Object?> inputSchema;
  final SideEffect sideEffect;

  bool get isTool => surface != CapabilitySurface.context;
  bool get isContext => surface != CapabilitySurface.tool;

  /// 进快照的样子（`today_data` 的 server.cjs 读它生成 tools/list）。
  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind.name,
    'surface': surface.name,
    'server': server.name,
    'title': title,
    'description': description,
    'inputSchema': inputSchema,
    'sideEffect': sideEffect.name,
  };
}
