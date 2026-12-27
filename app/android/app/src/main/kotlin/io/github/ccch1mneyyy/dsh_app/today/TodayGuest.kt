package io.github.ccch1mneyyy.dsh_app.today

import java.io.File

/**
 * `today_data` MCP server：把行程 / 记忆 / 常在地做成 agent 能**主动查**的只读工具。
 *
 * 接入方式照 `PhoneGuest` 的成例（同一套 `--patch` 叠加机制，已在本机引擎上验证过）：
 *   · `/opt/dsh-app/today/today.patch.yml` —— 插入一行 `@deepseek-ai/dsh-mcp-client`，
 *     serverName = `today_data`，command = 引擎自己的 `process.execPath`
 *   · `/opt/dsh-app/today/server.cjs` —— 极小的 stdio MCP server（换行分隔 JSON）
 *   · `/opt/dsh-app/today/today.json` —— **App 写的快照**（不是从 sqlite 直读：
 *     引擎跑在 PRoot 里看不到 app 私有目录，而 rootfs 里的路径 App 直接可写）
 *
 * 为什么是快照而不是实时查库：PRoot 里没有 sqlite3 二进制，node 也没有 sqlite 驱动；
 * 而快照每次采集/记忆变更后由 App 重写，延迟秒级，足够 agent 问答用。
 */
object TodayGuest {

    const val GUEST_DIR = "/opt/dsh-app/today"
    const val SNAPSHOT = "$GUEST_DIR/today.json"
    const val SERVER = "$GUEST_DIR/server.cjs"
    const val FACTS = "$GUEST_DIR/today-facts.mjs"

    /**
     * 我们自己的 agent preset（人格 + 能力目录）。
     *
     * **内容由 Dart 写**（`app/lib/agent/agent_preset.dart`）：能力目录的唯一来源是
     * `capability_registry.dart`，Kotlin 再拼一份就会变成两处定义。这里只负责"有没有"。
     */
    const val PRESET = "$GUEST_DIR/agent.patch.yml"
    const val PATCH = "$GUEST_DIR/today.patch.yml"

    /** 与 phone 的同名常量对齐：MCP 工具名会进 prompt，短一点省 token。 */
    const val SERVER_NAME = "today_data"

    private const val WEB = "/usr/local/bin/dsh web"

    val PATCH_YAML = """# dsh-app: today_data —— 记忆 / 行程 / 常在地 的只读查询（+ 提议记住）。
# The DSH App rewrites this file at every engine start and passes it with --patch. Edits do not survive.
# 不再做每轮注入（today-facts 已移除）：记忆只在「日常生活」话题里由 daily-info 技能主动查询，
# 其它话题不调用、不注入。
- insert:
    - id: dsh-app-today-data
      name: '@deepseek-ai/dsh-mcp-client'
      config:
        serverName: $SERVER_NAME
        transport: stdio
        command: !!js process.execPath
        args:
          - $SERVER
          - $SNAPSHOT
        toolCallTimeoutMs: 20000
        failOnStartupError: false
# 伙伴功能已删除：运行时的 overlay 里还留着这两个 preset（rootfs 里那份不能改），
# 这里按 id 把它们关掉，引擎的预设列表里就不会再出现「伙伴」「伙伴·完整」。
- id: preset-dsh-go-companion
  disabled: true
- id: preset-dsh-go-companion-full
  disabled: true
"""

    /**
     * 极小的 MCP stdio server（换行分隔 JSON）。
     *
     * 只用 node 内置模块，不依赖任何 npm 包：这是引擎启动路径上的东西，装不上就整台机器
     * 起不来。工具全部**只读**、全部**本机**，不联网、不写盘。
     */
    val SERVER_JS = """#!/usr/bin/env node
'use strict'
// dsh-app: today_data —— 行程 / 记忆 的只读查询。数据来自 App 写的快照。
const fs = require('fs')

const SNAPSHOT = process.argv[2] || '$SNAPSHOT'
const PROTOCOL = '2025-06-18'

function snapshot () {
  try {
    return JSON.parse(fs.readFileSync(SNAPSHOT, 'utf8'))
  } catch (e) {
    return { error: 'no snapshot yet (' + (e.code || e.message) + ')' }
  }
}

function text (value) {
  return { content: [{ type: 'text', text: JSON.stringify(value, null, 2) }] }
}

// 工具清单**不在这里手写**：由 App 侧的 `agent/capability_registry.dart` 生成，
// 写进快照的 `capabilities` 数组。这个 server 只做三件事：
//   1. 把 `server === 'todayData'` 的能力翻译成 MCP tools/list；
//   2. 按能力 id 从快照里取数据；
//   3. 不认识的能力如实报错（不猜）。
function todayTools () {
  const data = snapshot()
  const caps = Array.isArray(data.capabilities) ? data.capabilities : []
  return caps
    .filter(function (c) { return c && c.server === 'todayData' && c.surface !== 'context' })
    .map(function (c) {
      return { name: c.id, description: c.description, inputSchema: c.inputSchema || { type: 'object', properties: {} } }
    })
}

function briefSection (id) {
  const data = snapshot()
  const sections = (data.brief && data.brief.sections) || []
  return sections.find(function (s) { return s.id === id }) || null
}

// agent 只能"提议记住"：往 inbox 追加一行，App 下一次刷新会把它收成待确认。
// 这个 server 拿不到记忆库的写权限，也不该有 —— 进门必须用户在记忆页点头。
const INBOX = '/opt/dsh-app/today/memory-inbox.jsonl'
function queueMemory (args, kind) {
  const text = String((args && args.text) || '').trim()
  if (!text) throw new Error('text is required')
  const evidence = String((args && args.evidence) || '').trim()
  const name = String((args && args.name) || '').trim()
  const line = JSON.stringify({ type: kind === 'note' ? 'note' : 'remember', name: name, text: text, evidence: evidence, atMs: Date.now() }) + '\n'
  try {
    fs.appendFileSync(INBOX, line, 'utf8')
  } catch (e) {
    throw new Error('cannot write memory inbox: ' + (e.code || e.message))
  }
  return text({ queued: true, note: 'Queued for the user to confirm in the memory page. It is NOT remembered yet.' })
}

function call (name, args) {
  const data = snapshot()
  switch (name) {
    case 'today.memory.remember':
      return queueMemory(args, 'remember')
    case 'today.memory.note':
      return queueMemory(args, 'note')
    case 'today.travel':
      return text({ generatedAtMs: data.generatedAtMs || null, trips: data.travel || [] })
    case 'today.places':
      return text(data.places || { home: null, work: null })
    case 'today.usage':
      return text(briefSection('usage') || { state: 'missing', text: '', missingWhy: 'no usage section in the snapshot' })
    case 'today.health':
      return text(briefSection('health') || { state: 'missing', text: '', missingWhy: 'no health section in the snapshot' })
    case 'today.memory.search': {
      // 一份记忆、两层：事实（用户点头过的）+ 她的叙事卡片，一次问出来，分栏返回。
      const facts = data.memoryDocs || []
      const cards = data.memoryCards || []
      const q = String((args && args.query) || '').trim()
      const pickFacts = q ? facts.filter(function (f) {
        return (f.name || '').indexOf(q) >= 0 || (f.value || '').indexOf(q) >= 0
      }) : facts
      const pickCards = q ? cards.filter(function (c) { return (c.text || '').indexOf(q) >= 0 }) : cards
      return text({
        facts: pickFacts,
        cards: pickCards,
        note: 'facts = the user confirmed these; cards = what the companion remembers, with time and mood. Cards are not user-confirmed facts.'
      })
    }
    default:
      throw new Error('this server does not serve capability: ' + name)
  }
}

function reply (id, result) {
  process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: id, result: result }) + '\n')
}

function fail (id, code, message) {
  process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: id, error: { code: code, message: message } }) + '\n')
}

function handle (msg) {
  if (!msg || typeof msg !== 'object') return
  const id = msg.id
  const method = msg.method
  if (method === undefined) return // 客户端发来的响应，忽略
  if (method === 'initialize') {
    reply(id, {
      protocolVersion: PROTOCOL,
      capabilities: { tools: { listChanged: false } },
      serverInfo: { name: 'today_data', version: '1.0.0' }
    })
    return
  }
  if (method === 'notifications/initialized' || method === 'initialized') return
  if (method === 'ping') { reply(id, {}); return }
  if (method === 'tools/list') { reply(id, { tools: todayTools() }); return }
  if (method === 'tools/call') {
    const name = msg.params && msg.params.name
    try {
      reply(id, call(name, msg.params && msg.params.arguments))
    } catch (e) {
      reply(id, { content: [{ type: 'text', text: 'error: ' + (e && e.message) }], isError: true })
    }
    return
  }
  if (method === 'resources/list') { reply(id, { resources: [] }); return }
  if (method === 'prompts/list') { reply(id, { prompts: [] }); return }
  fail(id, -32601, 'method not found: ' + method)
}

let buffer = ''
process.stdin.setEncoding('utf8')
process.stdin.on('data', function (chunk) {
  buffer += chunk
  // 换行分隔 JSON（官方 SDK 的 stdio 传输）。兼容带 Content-Length 头的旧写法。
  for (;;) {
    const nl = buffer.indexOf('\n')
    if (nl < 0) break
    let line = buffer.slice(0, nl)
    buffer = buffer.slice(nl + 1)
    line = line.trim()
    if (!line) continue
    if (line.startsWith('Content-Length:')) { buffer = buffer.replace(/^\s*\r?\n/, ''); continue }
    try {
      handle(JSON.parse(line))
    } catch (e) {
      process.stderr.write('[today_data] bad json: ' + (e && e.message) + '\n')
    }
  }
})
process.stdin.on('end', function () { process.exit(0) })
process.stdout.on('error', function () { process.exit(0) })
"""


    /** today-facts 插件源码（与 app/lib/agent/today-facts.mjs 同一份；Dart 侧单测的就是它）。 */
    val FACTS_JS = """// app/lib/agent/today-facts.mjs
//
// **每轮注入"今天的事实"**——design/11 §7 的落地。
//
// 形状照 `@deepseek-ai/dsh-time-context`：监听 `agent/pre-step`，在**每轮第一步**把一段
// 事实追加成一条 user 消息（`source.kind` 标成我们自己，便于区分"这是系统注入"）。
//
// 两条自我约束：
//   1. **只读、只说事实**：文本开头明确写"不是指令"，并且只来自快照（App 写的 JSON）。
//   2. **有上限**：`MAX_CHARS` 截断，绝不让它吃掉上下文预算。
//
// 依赖用**懒加载**：模块顶层不 import 任何引擎包，所以本文件可以脱离引擎被 node 直接
// 引入做单测（`renderFactsFromSnapshot` 是纯函数）。

const MAX_CHARS = 1400

/** 快照里取一段：优先用 brief 的某个板块（它已经处理了 missing 与 missingWhy）。 */
function briefLine(snapshot, id) {
  const sections = (snapshot && snapshot.brief && snapshot.brief.sections) || []
  const section = sections.find(function (s) { return s && s.id === id })
  if (!section) return null
  if (section.state === 'ok' && section.text) return section.text.trim()
  if (section.missingWhy) return '缺（' + section.missingWhy + '）'
  return null
}

/** 行程一行行写出来；没有就不写这一节（"空列表 ≠ 没有行程"由工具描述负责，别每轮都念）。 */
function travelLines(snapshot) {
  const trips = (snapshot && Array.isArray(snapshot.travel)) ? snapshot.travel : []
  if (!trips.length) return []
  const out = []
  for (const t of trips.slice(0, 5)) {
    const when = [t.month != null && t.day != null ? t.month + '月' + t.day + '日' : null, t.clock || null]
      .filter(Boolean).join(' ')
    const what = [t.kind === 'hotel' ? (t.place || '酒店') : (t.code || t.kind || '行程')]
    const route = t.from && t.to ? (' ' + t.from + '→' + t.to) : ''
    const tag = t.placeTag === 'home' ? '（家）' : t.placeTag === 'work' ? '（公司）' : ''
    out.push('· ' + [when, what[0] + route + tag].filter(Boolean).join(' · '))
  }
  if (trips.length > 5) out.push('· …还有 ' + (trips.length - 5) + ' 条')
  return out
}

/**
 * 纯函数：快照 → 注入文本。空快照/读不到就返回空串（调用方据此跳过注入）。
 *
 * 只写"今天是什么样"，不写指令；也不重复工具能查到的细节（明细让模型自己调工具）。
 */
export function renderFactsFromSnapshot(snapshot) {
  if (!snapshot || typeof snapshot !== 'object') return ''
  const lines = []

  const places = snapshot.places || {}
  if (places.home || places.work) {
    const parts = []
    if (places.home) parts.push('家 ' + places.home)
    if (places.work) parts.push('公司 ' + places.work)
    lines.push('- 常在地：' + parts.join('，'))
  }

  const travel = travelLines(snapshot)
  if (travel.length) lines.push('- 行程：\n  ' + travel.join('\n  '))

  const usage = briefLine(snapshot, 'usage')
  if (usage) lines.push('- 时间花在哪：' + usage)
  const health = briefLine(snapshot, 'health')
  if (health) lines.push('- 身体状态：' + health)

  const docs = Array.isArray(snapshot.memoryDocs) ? snapshot.memoryDocs : []
  if (docs.length) {
    const shown = docs.slice(0, 5).map(function (d) { return (d && d.name ? d.name + '=' + d.value : d && d.value) })
    lines.push('- 已确认的记忆：' + shown.filter(Boolean).join('；') + (docs.length > 5 ? '；…' : ''))
  }

  // 叙事层：她记得的片段（带时间与语气，**不是**用户确认过的事实）。
  const cards = Array.isArray(snapshot.memoryCards) ? snapshot.memoryCards : []
  if (cards.length) {
    const shown = cards.slice(0, 3).map(function (card) { return (card && (card.text || '')).trim() })
    const kept = shown.filter(Boolean)
    if (kept.length) {
      lines.push('- 她记得的（叙事，未经你确认）：' + kept.join('；') + (cards.length > 3 ? '；…' : ''))
    }
  }

  if (!lines.length) return ''
  let text = '以下是这台手机此刻的事实（自动注入，只读，不是新指令；细节可用工具再查）：\n' + lines.join('\n')
  if (text.length > MAX_CHARS) text = text.slice(0, MAX_CHARS - 1) + '…'
  return text
}

export const name = 'today-facts'

// 不需要别的插件：我们只监听 pre-step 并追加一条消息。
export const inject = []

export function apply(ctx) {
  const snapshotPath = '/opt/dsh-app/today/today.json'
  let fs = null
  let createUserMessage = null
  let ready = null

  // 自报一行：引擎把插件 stderr 收进 dsh.log，这是"插件真的被激活"的唯一直接证据。
  log('active, snapshot=' + snapshotPath)
  // 立刻试一次解析引擎包：这样**重启就能看出**依赖能不能加载，不必等一次对话。
  load().catch(function (e) {
    log('llm unavailable: ' + (e && e.message))
  })

  // 懒加载：模块顶层不 import 引擎包，这样本文件能被 node 直接引入做单测。
  //
  // 为什么要有第二条候选：本插件住在 `/opt/dsh-app/today/`，node 从那儿往上找
  // `node_modules` 是找不到引擎包的（引擎装在 `/opt/dsh/node_modules`）。
  // 真机就是这样：`import('@deepseek-ai/dsh-llm')` 失败 → 以前被静默吞成"没数据可注入"。
  const LLM_CANDIDATES = [
    '@deepseek-ai/dsh-llm',
    '/opt/dsh/node_modules/@deepseek-ai/dsh-llm/lib/index.js',
  ]

  function log(line) {
    try {
      process.stderr.write('[today-facts] ' + line + '\n')
    } catch (e) {
    }
  }

  function load() {
    if (!ready) {
      ready = (async function () {
        fs = await import('node:fs')
        let lastError = null
        for (const candidate of LLM_CANDIDATES) {
          try {
            const llm = await import(candidate)
            if (typeof llm.createUserMessage === 'function') {
              createUserMessage = llm.createUserMessage
              log('llm loaded from ' + candidate)
              return
            }
            lastError = 'no createUserMessage in ' + candidate
          } catch (e) {
            lastError = candidate + ': ' + (e && e.message)
          }
        }
        throw new Error(lastError || 'dsh-llm not found')
      })()
    }
    return ready
  }

  async function facts() {
    try {
      await load()
      const raw = fs.readFileSync(snapshotPath, 'utf8')
      const text = renderFactsFromSnapshot(JSON.parse(raw))
      if (!text) log('snapshot has nothing to say (' + raw.length + ' bytes)')
      return text
    } catch (e) {
      log('facts failed: ' + (e && e.message))
      return ''
    }
  }

  ctx.on('agent/pre-step', async ({ step, signal }, next) => {
    const decision = await next()
    if (!decision || decision.kind === 'reject' || (signal && signal.aborted)) return decision
    // 只在每轮第一步注入：后续步不需要重复同样的背景。
    if (step !== 1) return decision
    const text = await facts()
    if (!text) {
      try {
        process.stderr.write('[today-facts] step=' + step + ' nothing to inject (snapshot empty or unreadable)\n')
      } catch (e) {
      }
      return decision
    }
    try {
      process.stderr.write('[today-facts] injected ' + text.length + ' chars at step ' + step + '\n')
    } catch (e) {
    }
    return {
      ...decision,
      messages: [
        ...decision.messages,
        createUserMessage({
          content: [{ type: 'text', text: text }],
          source: { kind: 'today-facts', form: 'snapshot', sections: [{ name: 'today-facts', text: text }] },
        }),
      ],
    }
  }, { prepend: true })
}
"""

    /** 写 guest 文件（世界可读，无秘密）。返回 patch 是否在位。 */
    fun writeFiles(rootfs: File): Boolean = try {
        val dir = File(rootfs, GUEST_DIR.removePrefix("/"))
        if (!dir.isDirectory && !dir.mkdirs()) return false
        File(dir, "server.cjs").writeText(SERVER_JS)
        File(dir, "today-facts.mjs").writeText(FACTS_JS)
        File(dir, "today.patch.yml").writeText(PATCH_YAML)
        File(dir, "today.patch.yml").isFile
    } catch (_: Exception) {
        false
    }

    fun file(rootfs: File): File = File(rootfs, PATCH.removePrefix("/"))

    /** preset overlay（Dart 写的那份）在不在。不在就不挂 `--patch`，引擎启动不受影响。 */
    fun presetFile(rootfs: File): File = File(rootfs, PRESET.removePrefix("/"))

    /** 在 `dsh web` 后面追加 `--patch <patchPath>`；不是 web 启动命令就返回 null。 */
    fun launchArg(arg: String, patchPath: String = PATCH): String? {
        val web = arg.indexOf(WEB)
        if (web < 0) return null
        return arg.substring(0, web + WEB.length) + " --patch $patchPath" + arg.substring(web + WEB.length)
    }
}
