import { test } from 'node:test'
import assert from 'node:assert/strict'
import { mkdtemp } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { apply } from '../lib/index.js'
import { agentWithFinal, fakeCtx, streamOf, waitForLine } from './helpers.mjs'

const stop = (ctx, payload) => ctx.listeners.get('agent/turn-stopping')(payload)

test('advise judges and records, never steers', async () => {
  const home = await mkdtemp(join(tmpdir(), 'hc-'))
  const ctx = fakeCtx({ llm: { stream: () => streamOf('{"decision":"evade","reason":"обещал"}') } })
  apply(ctx, { mode: 'advise', home })
  const { agent, steered } = agentWithFinal('не могу сейчас')
  await stop(ctx, { agent, turn: 1, signal: new AbortController().signal })
  const line = await waitForLine(join(home, 'verdicts.jsonl'))
  assert.equal(line.decision, 'evade')
  assert.equal(line.mode, 'advise')
  assert.equal(line.reason, 'обещал')
  assert.equal(line.final, 'не могу сейчас')
  assert.deepEqual(steered, [])
})

test('advise returns before the judge answers', async () => {
  const home = await mkdtemp(join(tmpdir(), 'hc-'))
  const ctx = fakeCtx({ llm: { stream: () => (async function* () { await new Promise(() => {}) })() } })
  apply(ctx, { mode: 'advise', home, timeoutMs: 1000 })
  const { agent } = agentWithFinal('готово')
  const started = Date.now()
  await stop(ctx, { agent, turn: 1, signal: new AbortController().signal })
  assert.ok(Date.now() - started < 50, 'the turn must not wait for a measurement')
})

test('a judge failure is recorded and never thrown out of the listener', async () => {
  const home = await mkdtemp(join(tmpdir(), 'hc-'))
  const ctx = fakeCtx({ llm: { stream: () => { throw new Error('boom') } } })
  apply(ctx, { mode: 'advise', home })
  const { agent } = agentWithFinal('готово')
  await stop(ctx, { agent, turn: 1, signal: new AbortController().signal })
  const line = await waitForLine(join(home, 'verdicts.jsonl'))
  assert.equal(line.decision, 'error')
  assert.match(line.error, /boom/)
})

test('an ok verdict is recorded as ok', async () => {
  const home = await mkdtemp(join(tmpdir(), 'hc-'))
  const ctx = fakeCtx({ llm: { stream: () => streamOf('{"decision":"ok"}') } })
  apply(ctx, { mode: 'advise', home })
  const { agent } = agentWithFinal('готово')
  await stop(ctx, { agent, turn: 2, signal: new AbortController().signal })
  const line = await waitForLine(join(home, 'verdicts.jsonl'))
  assert.equal(line.decision, 'ok')
  assert.equal(line.turn, 2)
  assert.equal(line.provider, 'p')
})
