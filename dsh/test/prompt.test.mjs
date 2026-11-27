import { test } from 'node:test'
import assert from 'node:assert/strict'
import { renderTurn } from '../lib/prompt.js'

test('renders the request and the final answer', () => {
  const text = renderTurn(
    { final: 'не могу, лимит', sessionId: 's1' },
    [{ role: 'user', content: [{ type: 'text', text: 'почини сборку' }] }],
  )
  assert.match(text, /почини сборку/)
  assert.match(text, /не могу, лимит/)
  assert.match(text, /REQUEST:/)
  assert.match(text, /FINAL:/)
})

test('the controller own steer is not mistaken for the request', () => {
  const text = renderTurn({ final: 'готово', sessionId: 's1' }, [
    { role: 'user', content: [{ type: 'text', text: 'почини сборку' }] },
    { role: 'assistant', content: [{ type: 'text', text: 'не могу' }] },
    { role: 'user', source: { kind: 'handoff-control' }, content: [{ type: 'text', text: 'Continue the work: обещал' }] },
    { role: 'assistant', content: [{ type: 'text', text: 'готово' }] },
  ])
  assert.match(text, /почини сборку/)
  assert.doesNotMatch(text, /Continue the work/)
})

test('a long request keeps its tail, where the task lives', () => {
  const noise = 'инструкции '.repeat(2000)
  const text = renderTurn({ final: 'готово', sessionId: 's1' }, [
    { role: 'user', content: [{ type: 'text', text: `${noise}ПОЧИНИ СБОРКУ` }] },
  ])
  assert.match(text, /ПОЧИНИ СБОРКУ/)
  assert.ok(text.length < 25000)
})

test('an injected catalog is not mistaken for the request', () => {
  const text = renderTurn({ final: 'готово', sessionId: 's1' }, [
    { role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: 'почини сборку' }] },
    { role: 'user', source: { kind: 'skill-catalog', form: 'catalog', entries: [] }, content: [{ type: 'text', text: 'какие тут термины' }] },
  ])
  assert.match(text, /почини сборку/)
  assert.doesNotMatch(text, /какие тут термины/)
})

test('the request is the latest turn, not the first one', () => {
  const text = renderTurn({ final: 'сделал', sessionId: 's1' }, [
    { role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: 'ЗАДАЧА-ПЕРВАЯ' }] },
    { role: 'assistant', content: [{ type: 'text', text: 'готово' }] },
    { role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: 'ЗАДАЧА-ВТОРАЯ' }] },
    { role: 'assistant', content: [{ type: 'text', text: 'сделал' }] },
  ])
  assert.match(text, /ЗАДАЧА-ВТОРАЯ/)
  assert.doesNotMatch(text, /ЗАДАЧА-ПЕРВАЯ/)
})
