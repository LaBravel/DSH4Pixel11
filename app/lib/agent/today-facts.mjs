// app/lib/agent/today-facts.mjs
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
