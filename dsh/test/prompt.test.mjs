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
