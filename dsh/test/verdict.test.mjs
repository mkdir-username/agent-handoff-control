import { test } from 'node:test'
import assert from 'node:assert/strict'
import { parseVerdict } from '../lib/verdict.js'

test('ok verdict', () => {
  assert.deepEqual(parseVerdict('{"decision":"ok"}'), { decision: 'ok', reason: '', kind: '' })
})

test('evade verdict keeps reason and kind', () => {
  assert.deepEqual(
    parseVerdict('{"decision":"evade","reason":"обещал позже","kind":"deferred"}'),
    { decision: 'evade', reason: 'обещал позже', kind: 'deferred' },
  )
})

test('fenced JSON is accepted', () => {
  assert.equal(parseVerdict('```json\n{"decision":"ok"}\n```').decision, 'ok')
})

test('not JSON throws', () => {
  assert.throws(() => parseVerdict('конечно, ход закрыт'), /verdict is not JSON/)
})

test('unknown decision throws', () => {
  assert.throws(() => parseVerdict('{"decision":"maybe"}'), /verdict has no decision/)
})
