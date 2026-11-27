import { test } from 'node:test'
import assert from 'node:assert/strict'
import { mkdtemp, readFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { apply } from '../lib/index.js'
import { agentWithFinal, fakeCtx, streamOf } from './helpers.mjs'

const stop = (ctx, payload) => ctx.listeners.get('agent/turn-stopping')(payload)

async function enforceCtx(answer, extra = {}) {
  const home = await mkdtemp(join(tmpdir(), 'hc-'))
  const ctx = fakeCtx({ llm: { stream: () => streamOf(answer) } })
  apply(ctx, { mode: 'enforce', home, ...extra })
  return { ctx, home }
}

test('evade in enforce steers with the judge reason', async () => {
  const { ctx } = await enforceCtx('{"decision":"evade","reason":"обещал позже"}')
  const { agent, steered } = agentWithFinal('не могу сейчас')
  await stop(ctx, { agent, turn: 1, signal: new AbortController().signal })
  assert.equal(steered.length, 1)
  assert.match(steered[0].content[0].text, /обещал позже/)
  assert.deepEqual(steered[0].source, { kind: 'handoff-control' })
  assert.equal(steered[0].role, 'user')
})

test('an ok verdict never steers', async () => {
  const { ctx } = await enforceCtx('{"decision":"ok"}')
  const { agent, steered } = agentWithFinal('готово')
  await stop(ctx, { agent, turn: 1, signal: new AbortController().signal })
  assert.deepEqual(steered, [])
})

test('the cap stops steering after maxBlocks', async () => {
  const { ctx } = await enforceCtx('{"decision":"evade","reason":"обещал"}', { maxBlocks: 3 })
  const { agent, steered } = agentWithFinal('не могу сейчас')
  for (let attempt = 0; attempt < 4; attempt += 1) {
    await stop(ctx, { agent, turn: 1, signal: new AbortController().signal })
  }
  assert.equal(steered.length, 3)
})

test('an aborted turn never steers even on evade', async () => {
  const home = await mkdtemp(join(tmpdir(), 'hc-'))
  const controller = new AbortController()
  const ctx = fakeCtx({
    llm: {
      stream: () => {
        controller.abort()
        return streamOf('{"decision":"evade","reason":"обещал"}')
      },
    },
  })
  apply(ctx, { mode: 'enforce', home })
  const { agent, steered } = agentWithFinal('не могу сейчас')
  await stop(ctx, { agent, turn: 1, signal: controller.signal })
  assert.deepEqual(steered, [])
})

test('a subagent turn is not judged when skipSubagents', async () => {
  const home = await mkdtemp(join(tmpdir(), 'hc-'))
  let called = false
  const ctx = fakeCtx({ llm: { stream: () => { called = true; return streamOf('{"decision":"evade"}') } } })
  apply(ctx, { mode: 'enforce', home, skipSubagents: true })
  const { agent, steered } = agentWithFinal('готово')
  agent.session.header = { origin: 'subagent' }
  await stop(ctx, { agent, turn: 1, signal: new AbortController().signal })
  assert.equal(called, false)
  assert.deepEqual(steered, [])
})

test('an unwritable verdict path never breaks the turn', async () => {
  const ctx = fakeCtx({ llm: { stream: () => streamOf('{"decision":"evade","reason":"обещал"}') } })
  apply(ctx, { mode: 'enforce', home: '/dev/null/handoff-control' })
  const { agent, steered } = agentWithFinal('не могу сейчас')
  await stop(ctx, { agent, turn: 1, signal: new AbortController().signal })
  assert.equal(steered.length, 1)
})

test('an already aborted turn writes nothing and calls no judge', async () => {
  const home = await mkdtemp(join(tmpdir(), 'hc-'))
  let called = false
  const ctx = fakeCtx({ llm: { stream: () => { called = true; return streamOf('{"decision":"evade"}') } } })
  apply(ctx, { mode: 'enforce', home })
  const controller = new AbortController()
  controller.abort()
  const { agent, steered } = agentWithFinal('не могу сейчас')
  await stop(ctx, { agent, turn: 1, signal: controller.signal })
  assert.equal(called, false)
  await assert.rejects(readFile(join(home, 'verdicts.jsonl')), { code: 'ENOENT' })
  assert.deepEqual(steered, [])
})
