import { randomUUID } from 'node:crypto'
import { judge } from './judge.js'
import { appendVerdict, DEFAULT_HOME } from './log.js'
import { loadRubric } from './rubric.js'
import { turnFacts } from './turn.js'

export const name = 'handoff-control'
export const inject = ['llm']

function deepFreeze(value) {
  if (value && typeof value === 'object' && !Object.isFrozen(value)) {
    Object.freeze(value)
    for (const nested of Object.values(value)) deepFreeze(nested)
  }
  return value
}

export function createUserMessage(input) {
  return deepFreeze({ ...structuredClone(input), role: 'user', id: randomUUID() })
}

export function normalizeConfig(raw = {}) {
  const mode = raw.mode === 'advise' || raw.mode === 'enforce' ? raw.mode : 'off'
  const maxBlocks = Number.isInteger(raw.maxBlocks) && raw.maxBlocks > 0 ? raw.maxBlocks : 3
  const timeoutMs = Number.isInteger(raw.timeoutMs) && raw.timeoutMs > 0 ? raw.timeoutMs : 30000
  return {
    mode,
    maxBlocks,
    timeoutMs,
    skipSubagents: raw.skipSubagents !== false,
    rubricPath: raw.rubricPath ?? '',
    rubric: String(raw.rubric ?? ''),
    provider: raw.provider ?? '',
    model: raw.model ?? '',
    home: raw.home ?? DEFAULT_HOME,
  }
}

export async function judgeTurn({ ctx, config, agent, facts, signal }) {
  let rubric
  try {
    rubric = await loadRubric(config.rubricPath)
  } catch (error) {
    ctx.logger.error(`handoff-control: rubric unreadable: ${String(error?.message ?? error)}`)
    config.mode = 'off'
    return undefined
  }
  const route = config.provider && config.model ? { provider: config.provider, model: config.model } : facts.route
  if (config.rubric) rubric = `${rubric}\n\n## Additional rules\n\n${config.rubric}`
  if (!route) throw new Error('handoff-control: no route')
  const messages = agent.session.deriveMessages()
  return judge({ llm: ctx.llm, route, rubric, facts, messages, signal, timeoutMs: config.timeoutMs })
}

export function apply(ctx, raw = {}) {
  const config = normalizeConfig(raw)
  if (config.mode === 'off') return
  const blocks = new Map()
  const record = async (entry) => {
    try {
      await appendVerdict(config.home, entry)
    } catch (error) {
      ctx.logger.warn(`handoff-control: verdict not written: ${String(error?.message ?? error)}`)
    }
  }
  ctx.on('agent/turn-stopping', async ({ agent, turn, signal }) => {
    if (config.mode === 'off' || signal.aborted) return
    const facts = turnFacts(agent)
    if (!facts.final || (config.skipSubagents && facts.isSubagent)) return
    const base = {
      event: 'stop',
      session: facts.sessionId,
      turn,
      final: facts.final.slice(0, 4000),
      provider: facts.route?.provider ?? '',
      model: facts.route?.model ?? '',
    }
    if (config.mode === 'advise') {
      // Замер не имеет права задерживать ход: суд идёт detached, вердикт теряется на abort — это цена advise.
      judgeTurn({ ctx, config, agent, facts, signal })
        .then((verdict) => verdict && record({
          ...base,
          mode: 'advise',
          decision: verdict.decision,
          reason: verdict.reason,
          kind: verdict.kind,
        }))
        .catch((error) => record({
          ...base,
          mode: 'advise',
          decision: 'error',
          error: String(error?.message ?? error),
        }))
      return
    }
    try {
      const verdict = await judgeTurn({ ctx, config, agent, facts, signal })
      if (!verdict) return
      await record({
        ...base,
        mode: 'enforce',
        decision: verdict.decision,
        reason: verdict.reason,
        kind: verdict.kind,
      })
      const steered = blocks.get(facts.sessionId)
      if (steered && steered.turn !== turn) blocks.delete(facts.sessionId)
      const used = steered?.turn === turn ? steered.count : 0
      if (shouldSteer(verdict, used, config, signal)) {
        agent.steer(createUserMessage({
          content: [{ type: 'text', text: `Continue the work: ${verdict.reason || 'the requested work is not closed yet'}` }],
          source: { kind: 'handoff-control' },
        }))
        blocks.set(facts.sessionId, { turn, count: used + 1 })
      }
    } catch (error) {
      await record({
        ...base,
        mode: 'enforce',
        decision: 'error',
        error: String(error?.message ?? error),
      })
    }
  })
}

export function shouldSteer(verdict, used, config, signal) {
  return verdict?.decision === 'evade' && used < config.maxBlocks && !signal?.aborted
}
