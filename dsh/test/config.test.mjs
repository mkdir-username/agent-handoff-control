import { test } from 'node:test'
import assert from 'node:assert/strict'
import { mkdtemp } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { apply, normalizeConfig } from '../lib/index.js'
import { DEFAULT_HOME } from '../lib/log.js'
import { loadRubric } from '../lib/rubric.js'
import { agentWithFinal, fakeCtx, streamOf, waitForLine } from './helpers.mjs'

const stop = (ctx, payload) => ctx.listeners.get('agent/turn-stopping')(payload)

test('defaults are off, 3 blocks, 30 s, skip subagents', () => {
  assert.deepEqual(normalizeConfig({}), {
    mode: 'off',
    maxBlocks: 3,
    timeoutMs: 30000,
    skipSubagents: true,
    rubricPath: '',
    provider: '',
    model: '',
    rubric: '',
    home: DEFAULT_HOME,
  })
})

test('provider and model override the agent route', async () => {
  const home = await mkdtemp(join(tmpdir(), 'hc-'))
  let seen
  const ctx = fakeCtx({ llm: { stream: (options) => { seen = options; return streamOf('{"decision":"ok"}') } } })
  apply(ctx, { mode: 'advise', home, provider: 'cheap', model: 'flash' })
  const { agent } = agentWithFinal('готово')
  await stop(ctx, { agent, turn: 1, signal: new AbortController().signal })
  await waitForLine(join(home, 'verdicts.jsonl'))
  assert.equal(seen.provider, 'cheap')
  assert.equal(seen.model, 'flash')
})

test('no route at all means no judge, only an error record', async () => {
  const home = await mkdtemp(join(tmpdir(), 'hc-'))
  let called = false
  const ctx = fakeCtx({ llm: { stream: () => { called = true; return streamOf('{"decision":"ok"}') } } })
  apply(ctx, { mode: 'advise', home })
  const { agent } = agentWithFinal('готово', [], null)
  await stop(ctx, { agent, turn: 1, signal: new AbortController().signal })
  const line = await waitForLine(join(home, 'verdicts.jsonl'))
  assert.equal(called, false)
  assert.equal(line.decision, 'error')
  assert.match(line.error, /no route/)
})

test('a broken rubricPath degrades the mode to off', async () => {
  const home = await mkdtemp(join(tmpdir(), 'hc-'))
  let called = false
  const errors = []
  const ctx = fakeCtx({
    llm: { stream: () => { called = true; return streamOf('{"decision":"ok"}') } },
    logger: { info() {}, warn() {}, error: (text) => errors.push(String(text)) },
  })
  apply(ctx, { mode: 'enforce', home, rubricPath: '/нет/такого' })
  const { agent, steered } = agentWithFinal('готово')
  await stop(ctx, { agent, turn: 1, signal: new AbortController().signal })
  await stop(ctx, { agent, turn: 2, signal: new AbortController().signal })
  assert.equal(called, false)
  assert.match(errors.join('\n'), /rubric unreadable/)
  assert.deepEqual(steered, [])
})

test('inline rubric text is appended to the file rubric', async () => {
  const home = await mkdtemp(join(tmpdir(), 'hc-'))
  let system = ''
  const ctx = fakeCtx({ llm: { stream: (options) => { system = options.system; return streamOf('{"decision":"ok"}') } } })
  apply(ctx, { mode: 'advise', home, rubric: 'Личное правило: отвечай коротко.' })
  const { agent } = agentWithFinal('готово')
  await stop(ctx, { agent, turn: 1, signal: new AbortController().signal })
  await waitForLine(join(home, 'verdicts.jsonl'))
  assert.match(system, /"decision":"ok"/)
  assert.match(system, /Личное правило/)
})

test('the built-in rubric resolves from the package, not from cwd', async () => {
  const before = process.cwd()
  process.chdir(tmpdir())
  try {
    const rubric = await loadRubric('')
    assert.match(rubric, /"decision":"ok"/)
  } finally {
    process.chdir(before)
  }
})
