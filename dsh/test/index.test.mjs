import { test } from 'node:test'
import assert from 'node:assert/strict'
import { mkdtemp } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { apply } from '../lib/index.js'
import { fakeCtx, streamOf, waitForLine } from './helpers.mjs'

test('mode off registers nothing', () => {
  const ctx = fakeCtx()
  apply(ctx, { mode: 'off' })
  assert.equal(ctx.listeners.size, 0)
})

test('subagent turn is not judged', async () => {
  const home = await mkdtemp(join(tmpdir(), 'hc-'))
  let called = false
  const ctx = fakeCtx({ llm: { stream: () => { called = true; return (async function* () {})() } } })
  apply(ctx, { mode: 'advise', home, skipSubagents: true })
  const session = {
    id: 'child',
    header: { origin: 'subagent' },
    deriveMessages: () => [
      { role: 'user', content: [{ type: 'text', text: 'почини' }] },
      { role: 'assistant', content: [{ type: 'text', text: 'готово' }] },
    ],
    requestHeader: () => ({ config: { provider: 'p', model: 'm' } }),
  }
  await ctx.listeners.get('agent/turn-stopping')({ agent: { session, steer() {} }, turn: 1, signal: new AbortController().signal })
  assert.equal(called, false)
})

test('advise records the final and the route of a real turn', async () => {
  const home = await mkdtemp(join(tmpdir(), 'hc-'))
  const ctx = fakeCtx({ llm: { stream: () => streamOf('{"decision":"ok"}') } })
  apply(ctx, { mode: 'advise', home })
  const handler = ctx.listeners.get('agent/turn-stopping')
  assert.equal(typeof handler, 'function')
  const session = {
    id: 's1',
    deriveMessages: () => [
      { role: 'user', content: [{ type: 'text', text: 'почини' }] },
      { role: 'assistant', content: [{ type: 'text', text: 'готово' }] },
    ],
    requestHeader: () => ({ config: { provider: 'p', model: 'm' } }),
  }
  await handler({ agent: { session, steer() {} }, turn: 1, signal: new AbortController().signal })
  const line = await waitForLine(join(home, 'verdicts.jsonl'))
  assert.equal(line.event, 'stop')
  assert.equal(line.mode, 'advise')
  assert.equal(line.final, 'готово')
  assert.equal(line.provider, 'p')
})
