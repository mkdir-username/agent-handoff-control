import { appendVerdict, DEFAULT_HOME } from './log.js'
import { turnFacts } from './turn.js'

export const name = 'handoff-control'
export const inject = ['llm']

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
    provider: raw.provider ?? '',
    model: raw.model ?? '',
    home: raw.home ?? DEFAULT_HOME,
  }
}

export function apply(ctx, raw = {}) {
  const config = normalizeConfig(raw)
  if (config.mode === 'off') return
  ctx.on('agent/turn-stopping', async ({ agent, turn, signal }) => {
    if (signal.aborted) return
    const facts = turnFacts(agent)
    if (!facts.final || (config.skipSubagents && facts.isSubagent)) return
    await appendVerdict(config.home, {
      event: 'stop',
      mode: config.mode,
      session: facts.sessionId,
      turn,
      final: facts.final.slice(0, 4000),
      provider: facts.route?.provider ?? '',
      model: facts.route?.model ?? '',
    })
  })
}
