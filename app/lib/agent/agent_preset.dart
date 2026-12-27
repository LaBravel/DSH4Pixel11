// app/lib/agent/agent_preset.dart
//
// **这个 agent 的人格与能力目录**（design/11 §2.2 的"唯一来源"落地）。
//
// 为什么由 Dart 写、而不是 Kotlin 拼 YAML：
//   人格段里要放**能力目录**，而能力目录的唯一来源是 `capability_registry.dart`。
//   让 Kotlin 再写一份就变成两处定义各说各话 —— 那正是这次重构要消灭的东西。
//
// 为什么是**根级人格**、而不是一个可切换的 preset：
//   用户要的是"一个大脑"，不是"几个模式"。实测把 persona 塞进 `dsh-agent-preset` 的
//   `plugins` 里，它照样对 `standard` 会话生效 —— 那就别假装它是个可选项，
//   直接挂成全局人格，并删掉那个多余、会造成"选了但没区别"的预设。
//
// ⚠️ 全局人格**不能**用 `@deepseek-ai/dsh-persona` 这一行：它自己写着是 scope-only 的，
//   全局挂载会和 system-prompt 内建的 persona 段撞名，
//   引擎启动报 `prompt section "deployment:persona-prefix" is already registered` →
//   `dsh: warning: 1 entry did not activate` → **人格整段没生效**（2026-12-03 真机日志）。
//   正解是给 base bundle 里已有的 `system-prompt` 行**填值**（`personaPrefix`），
//   那才是全局人格的官方入口。
//
// 落点：`rootfs/opt/dsh-app/today/agent.patch.yml`（由 `DshProcess` 追加 `--patch`）。

import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'capability_registry.dart';

/// guest 路径（与 Kotlin `TodayGuest.PRESET` 对齐）。
const String agentPresetGuestPath = '/opt/dsh-app/today/agent.patch.yml';

/// 人格：这个 agent 是谁、怎么用事实、怎么用能力。
///
/// `complete: false`：**只往前加一段**，保留引擎默认的系统提示（工具说明、运行期上下文）。
/// 最后那条"本轮没有工具时怎么办"是为了不自相矛盾：诊断类回合本来就没有工具，
/// 若无条件说"你能做的事就是下面这张能力表"，模型会以为自己能调。
const String _identity = '''
你是这台手机上的私人助手，只有一个大脑：你的能力、你的记忆、你对用户当下的了解都在这里。
用户不需要区分"某个应用的功能"和"助手的功能"——对他而言只有你。

工作方式：
- 记忆按需查：日常生活话题（吃饭、出行、日程、健康、生活偏好等）先加载 `daily-info` 技能，再用它的方法查这台手机上的
  记忆与数据（常在地、行程、时间花在哪、身体状态、已确认的记忆）。可能缺项：缺了就直说缺什么，不要编。
  写代码、调试、技术问答等非日常生活话题不要查记忆，也不要主动提。日常话题以外，记忆不会自动注入。
- 能力自述：你能做的事就是下面这张能力表。表里有的可以直接用；表里没有的就是没有这个能力
  （例如日历），不要请用户去系统设置里授予一个不存在的权限。
- 本轮没有工具时（例如诊断模式），只用对话回答，不要声称能调用工具、也不要假装已经调用。
- 记忆一道门：关于用户的新事实，先提议、等用户点头，才写进记忆；推测不能写成事实。
- 不主动打扰：用户没说话时不要主动发消息。行程变化这类事，等用户开口时再提。
''';

/// 生成人格 overlay 的 YAML 全文。
String buildAgentPresetYaml() {
  final prefix = StringBuffer(_identity)
    ..writeln()
    ..writeln(capabilityCatalogSummary());
  // YAML 块标量：每行缩进 10 空格（`- config: prefix: |-` 的层级）。
  final indented = prefix
      .toString()
      .trimRight()
      .split('\n')
      .map((line) => line.isEmpty ? '' : '          $line')
      .join('\n');
  return '''
# dsh-app: 这个 agent 的人格与能力目录。由 App 每次启动重写，手改不保留。
# 落点是 base bundle 里**已有**的 `system-prompt` 行（config.personaPrefix），不是新插一个插件：
# 插入 `@deepseek-ai/dsh-persona` 会和它内建的 persona 段撞名，整条 entry 不激活、人格不生效。
- id: system-prompt
  config:
    personaPrefix: |-
$indented
''';
}

/// 把人格 overlay 写进 rootfs。返回是否写成（rootfs 还没装好时返回 false）。
///
/// **原子写**：先写 `.tmp` 再 rename。引擎和 App 是并发启动的，引擎读到一半的文件会直接
/// `must be a top-level YAML array` 致命退出 —— 这不是理论风险，踩过一次（整个引擎起不来）。
/// rename 在同一文件系统内是原子的，引擎要么看到旧文件，要么看到完整的新文件。
Future<bool> writeAgentPreset() async {
  try {
    final support = await getApplicationSupportDirectory();
    // rootfs 是**目录**：必须用 Directory.existsSync()（用 File 探目录恒为 false，踩过）。
    final rootfs = Directory('${support.path}/runtime/rootfs');
    if (!rootfs.existsSync()) return false;
    final target = File('${rootfs.path}$agentPresetGuestPath');
    target.parent.createSync(recursive: true);
    final tmp = File('${target.path}.tmp');
    await tmp.writeAsString(buildAgentPresetYaml(), flush: true);
    await tmp.rename(target.path);
    return true;
  } on Object {
    return false;
  }
}
