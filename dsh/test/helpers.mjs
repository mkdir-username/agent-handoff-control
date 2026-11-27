import { readFile } from 'node:fs/promises'
import { setTimeout as delay } from 'node:timers/promises'

export function fakeCtx(extra = {}) {
  const listeners = new Map()
  return {
    listeners,
    on: (event, handler) => {
      listeners.set(event, handler)
      return () => {}
    },
    logger: { info() {}, warn() {}, error() {} },
    ...extra,
  }
}

export function streamOf(text) {
  return (async function* () {
    yield { type: 'block-start', index: 0, blockType: 'text' }
    yield { type: 'text-delta', index: 0, text }
    yield { type: 'finish', reason: { kind: 'stop' } }
  })()
}

export function agentWithFinal(final, steered = [], header = { config: { provider: 'p', model: 'm' } }) {
  const agent = {
    session: {
      id: 's1',
      deriveMessages: () => [
        { role: 'user', content: [{ type: 'text', text: 'почини' }] },
        { role: 'assistant', content: [{ type: 'text', text: final }] },
      ],
      requestHeader: () => header,
    },
    steer: (message) => steered.push(message),
  }
  return { agent, steered }
}

export async function waitForLine(file, timeoutMs = 2000) {
  const started = Date.now()
  for (;;) {
    try {
      const text = (await readFile(file, 'utf8')).trim()
      if (text) return JSON.parse(text.split('\n').at(-1))
    } catch {}
    if (Date.now() - started > timeoutMs) throw new Error(`no verdict line in ${file}`)
    await delay(10)
  }
}
