// app/lib/agent/capability_registry.dart
//
// **能力注册表**：这个 app 里"agent 能做什么"的唯一来源。
//
// 规矩（design/11 §5）：
//   1. 按需长，不移植。每条都要能答"我什么时候会用它"；答不上来就不进表。
//   2. 逐个重写：参考 Today 反编译出来的行为，但实现/错误码/数据形状按这里需要重写。
//   3. 清单稳定：`catalogVersion` 只在 App 升级时变；按 id 排序输出；权限不足仍在表里。
//
// 现在只登记**已经实现或已经验证过**的能力。没实现的不许先写进表——
// 那会让模型去调一个不存在的工具，比没有这个工具更糟。

import 'capability.dart';

/// 清单版本：能力的增删改都要 +1（它进快照、进系统提示，是缓存的分界）。
const int capabilityCatalogVersion = 1;

/// 全部能力。顺序无所谓 —— 对外一律按 id 排序（见 [sortedCapabilities]）。
const List<Capability> allCapabilities = [
  // ---- Today 的数据面（执行方：today_data）---------------------------------
  Capability(
    id: 'today.travel',
    kind: CapabilityKind.read,
    surface: CapabilitySurface.both,
    server: CapabilityServer.todayData,
    title: '行程（机票 / 车票 / 酒店）',
    description:
        'Upcoming trips recognised from booking SMS and ticket-app notifications. '
        'An empty list means nothing was recognised — not that the user has no trips. '
        'Destinations tagged "home"/"work" are the user going back to their own city, not a business trip.',
  ),
  Capability(
    id: 'today.usage',
    kind: CapabilityKind.read,
    surface: CapabilitySurface.both,
    server: CapabilityServer.todayData,
    title: '时间花在哪（应用使用时长）',
    description:
        'App usage for the recent window, already aggregated per app and sorted by minutes. '
        'Requires the usage-access permission; without it the capability reports a permission error, '
        'which is not the same as "no usage".',
  ),
  Capability(
    id: 'today.places',
    kind: CapabilityKind.read,
    surface: CapabilitySurface.context,
    server: CapabilityServer.todayData,
    title: '常在地（家 / 公司）',
    description:
        'The user home and work place, used to tell going home from a business trip. '
        'User-filled; never inferred. Empty means the user has not set them.',
  ),
  Capability(
    id: 'today.health',
    kind: CapabilityKind.read,
    surface: CapabilitySurface.both,
    server: CapabilityServer.todayData,
    title: '身体状态（Health Connect）',
    description:
        'Steps / sleep / resting heart rate / exercise for the day. '
        'Requires Health Connect authorisation; without it the capability reports a permission error.',
  ),
  Capability(
    id: 'today.memory.search',
    kind: CapabilityKind.read,
    surface: CapabilitySurface.tool,
    server: CapabilityServer.todayData,
    title: '回忆（查记忆）',
    description:
        'One recall entry, two layers. facts = what the user confirmed (hard, forgettable); '
        'cards = what the companion remembers as narrative (has time and mood, never a confirmed fact). '
        'Returned in two sections; report them separately and never present a card as a fact.',
    inputSchema: {
      'type': 'object',
      'properties': {
        'query': {'type': 'string', 'description': 'Keyword or phrase to look for; empty lists everything.'},
      },
    },
  ),
  // `today.memory.forget` **还没进表**：删除是破坏性操作，要等一条明确的用户确认路径。
  // `today.memory.remember` 已经能用 —— 但它走的是"写 inbox 文件 → App 收成待确认"，
  // 不是直接写记忆库；server 没有写库能力，这条边界不破（见 agent/memory_inbox.dart）。

  Capability(
    id: 'today.memory.remember',
    kind: CapabilityKind.act,
    surface: CapabilitySurface.tool,
    server: CapabilityServer.todayData,
    title: '提议记住（要用户确认）',
    description:
        'Propose one short fact about the user to remember. It goes into the confirmation queue, '
        'NOT the memory store: nothing becomes a fact before the user accepts it in the memory page. '
        'Say what you are proposing; never claim it is remembered yet.',
    inputSchema: {
      'type': 'object',
      'properties': {
        'name': {'type': 'string', 'description': 'A short label for this fact (e.g. "常住酒店"), so the user can read "label: value" in the confirmation list.'},
        'text': {'type': 'string', 'description': 'One short sentence, at most 120 characters.'},
        'evidence': {'type': 'string', 'description': 'Where you saw it (session id, message, trip).'},
      },
      'required': ['text'],
    },
    sideEffect: SideEffect.reversible,
  ),

  Capability(
    id: 'today.memory.note',
    kind: CapabilityKind.act,
    surface: CapabilitySurface.tool,
    server: CapabilityServer.todayData,
    title: '记一笔（叙事，不需要确认）',
    description:
        'Write one short narrative note about what you noticed ("he mentioned a trip to Shenzhen"). '
        'It is HER memory, not a confirmed fact: never present it as something the user confirmed, '
        'and never turn a note into a fact without the user accepting it in the memory page.',
    inputSchema: {
      'type': 'object',
      'properties': {
        'text': {'type': 'string', 'description': 'One short sentence, at most 240 characters.'},
      },
      'required': ['text'],
    },
    sideEffect: SideEffect.reversible,
  ),

  // ---- Android 控制（执行方：phone，已在真机验证）---------------------------
  Capability(
    id: 'phone.open',
    kind: CapabilityKind.act,
    surface: CapabilitySurface.tool,
    server: CapabilityServer.phone,
    title: '打开应用 / 链接',
    description: 'Open an app by package or name, or a URL/deep link.',
    sideEffect: SideEffect.reversible,
  ),
  Capability(
    id: 'phone.intent',
    kind: CapabilityKind.act,
    surface: CapabilitySurface.tool,
    server: CapabilityServer.phone,
    title: '系统动作（闹钟 / 计时 / 导航 / 分享 / 拨号）',
    description:
        'Hand a standard action to the system: set an alarm, start a timer, navigate, share text, dial a number.',
    sideEffect: SideEffect.reversible,
  ),
  Capability(
    id: 'phone.notify',
    kind: CapabilityKind.act,
    surface: CapabilitySurface.tool,
    server: CapabilityServer.phone,
    title: '发通知',
    description: 'Post a local notification to the user.',
    sideEffect: SideEffect.reversible,
  ),
  Capability(
    id: 'phone.screen',
    kind: CapabilityKind.read,
    surface: CapabilitySurface.tool,
    server: CapabilityServer.phone,
    title: '读屏（无障碍）',
    description:
        'Read the current screen through the accessibility service: node tree, text and tappable targets. '
        'Numbers from this call are only valid for the screen that was read.',
  ),
  Capability(
    id: 'phone.tap',
    kind: CapabilityKind.act,
    surface: CapabilitySurface.tool,
    server: CapabilityServer.phone,
    title: '点击 / 输入（无障碍）',
    description: 'Tap or type on the current screen by node id or coordinates.',
    sideEffect: SideEffect.reversible,
  ),

  // ---- 引擎（会话与调度）---------------------------------------------------
  Capability(
    id: 'session.search',
    kind: CapabilityKind.read,
    surface: CapabilitySurface.tool,
    server: CapabilityServer.engine,
    title: '搜会话',
    description: 'Search past conversations on this host by keyword.',
    inputSchema: {
      'type': 'object',
      'properties': {
        'query': {'type': 'string', 'description': 'Keyword to search for.'},
      },
      'required': ['query'],
    },
  ),
  Capability(
    id: 'session.read',
    kind: CapabilityKind.read,
    surface: CapabilitySurface.tool,
    server: CapabilityServer.engine,
    title: '读会话',
    description: 'Read the tail of one conversation, including tool calls and their results.',
    inputSchema: {
      'type': 'object',
      'properties': {
        'sessionId': {'type': 'string'},
        'maxMessages': {'type': 'integer', 'description': 'How many messages back; default 20.'},
      },
      'required': ['sessionId'],
    },
  ),
];

/// 按 id 排序后的清单 —— **对外一律用这个**（顺序稳定，不随注册顺序变）。
List<Capability> get sortedCapabilities =>
    [...allCapabilities]..sort((a, b) => a.id.compareTo(b.id));

/// 需要模型主动调的那些（生成 MCP tools/list）。
List<Capability> get toolCapabilities => [
  for (final capability in sortedCapabilities)
    if (capability.isTool) capability,
];

/// 每轮进上下文的那些（生成"今天的事实"块）。
List<Capability> get contextCapabilities => [
  for (final capability in sortedCapabilities)
    if (capability.isContext) capability,
];

/// 由某个 server 提供的能力（`today_data` 的 server.cjs 只认自己的）。
List<Capability> capabilitiesOf(CapabilityServer server) => [
  for (final capability in sortedCapabilities)
    if (capability.server == server) capability,
];

/// 能力目录摘要：进 system prompt 的固定段。
///
/// 只列 **id + 一行标题**，详细说明留给工具描述（避免把上下文吃光）。
/// 权限不同导致的可用性差异**不在这里体现**（清单必须稳定）。
String capabilityCatalogSummary() {
  final lines = [
    for (final capability in sortedCapabilities)
      '- `${capability.id}` · ${capability.title}${capability.sideEffect == SideEffect.destructive ? '（不可撤销）' : ''}',
  ];
  return 'Capabilities (v$capabilityCatalogVersion):\n${lines.join('\n')}';
}
