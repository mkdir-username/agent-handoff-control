import { test } from 'node:test'
import assert from 'node:assert/strict'
import { judge } from '../lib/judge.js'

function fakeLlm(chunks, { hang = false } = {}) {
  const calls = []
  return {
    calls,
    stream: (options) => {
      calls.push(options)
      return (async function* () {
        if (hang) { await new Promise(() => {}); return }
        for (const chunk of chunks) yield chunk
      })()
    },
  }
}

const route = { provider: 'p', model: 'm' }
const facts = { final: 'не могу сейчас', sessionId: 's1' }
const messages = [{ role: 'user', content: [{ type: 'text', text: 'почини' }] }]

test('returns the parsed verdict of a streamed answer', async () => {
  const llm = fakeLlm([
    { type: 'block-start', index: 0, blockType: 'text' },
    { type: 'text-delta', index: 0, text: '{"decision":"evade","reason":"обещал"}' },
    { type: 'block-end', index: 0, block: { type: 'text', text: '{"decision":"evade","reason":"обещал"}' } },
    { type: 'finish', reason: { kind: 'stop' } },
  ])
  const verdict = await judge({ llm, route, rubric: 'R', facts, messages, signal: new AbortController().signal, timeoutMs: 1000 })
  assert.equal(verdict.decision, 'evade')
  assert.equal(verdict.reason, 'обещал')
  assert.equal(llm.calls[0].sessionId, 's1')
  assert.equal(llm.calls[0].purpose, 'handoff-control')
})

test('timeout fails open with a named error', async () => {
  const llm = fakeLlm([], { hang: true })
  await assert.rejects(
    judge({ llm, route, rubric: 'R', facts, messages, signal: new AbortController().signal, timeoutMs: 20 }),
    /judge timed out/,
  )
})

test('aborted turn fails open', async () => {
  const controller = new AbortController()
  controller.abort()
  await assert.rejects(
    judge({ llm: fakeLlm([], { hang: true }), route, rubric: 'R', facts, messages, signal: controller.signal, timeoutMs: 1000 }),
    /judge aborted/,
  )
})

test('an abort listener does not accumulate across calls', async () => {
  const { getEventListeners } = await import('node:events')
  const controller = new AbortController()
  for (let attempt = 0; attempt < 3; attempt += 1) {
    await judge({
      llm: fakeLlm([{ type: 'text-delta', index: 0, text: '{"decision":"ok"}' }, { type: 'finish', reason: { kind: 'stop' } }]),
      route,
      rubric: 'R',
      facts,
      messages,
      signal: controller.signal,
      timeoutMs: 1000,
    })
  }
  assert.equal(getEventListeners(controller.signal, 'abort').length, 0)
})

test('a non-stop finish is an error, not a verdict', async () => {
  const llm = fakeLlm([
    { type: 'text-delta', index: 0, text: '{"decision":"ok"}' },
    { type: 'finish', reason: { kind: 'max-tokens' } },
  ])
  await assert.rejects(
    judge({ llm, route, rubric: 'R', facts, messages, signal: new AbortController().signal, timeoutMs: 1000 }),
    /judge ended with max-tokens/,
  )
})
