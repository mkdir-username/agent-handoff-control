import { test } from 'node:test'
import assert from 'node:assert/strict'
import { turnFacts } from '../lib/turn.js'

const agent = (messages, header, sessionHeader = {}) => ({
  session: {
    id: 's1',
    header: sessionHeader,
    deriveMessages: () => messages,
    requestHeader: () => header,
  },
})

test('final is the last assistant text', () => {
  const facts = turnFacts(agent([
    { role: 'user', content: [{ type: 'text', text: 'почини' }] },
    { role: 'assistant', content: [{ type: 'text', text: 'готово' }] },
  ], { config: { provider: 'p', model: 'm' } }))
  assert.equal(facts.final, 'готово')
  assert.deepEqual(facts.route, { provider: 'p', model: 'm' })
  assert.equal(facts.isSubagent, false)
})

test('a turn ending in a tool result has no final', () => {
  const facts = turnFacts(agent([
    { role: 'user', content: [{ type: 'text', text: 'почини' }] },
    { role: 'tool', content: [{ type: 'text', text: 'ok' }] },
  ], { config: { provider: 'p', model: 'm' } }))
  assert.equal(facts.final, '')
})

test('subagent session is flagged', () => {
  assert.equal(turnFacts(agent([], undefined, { origin: 'subagent' })).isSubagent, true)
  assert.equal(turnFacts(agent([], undefined, { delegationDepth: 1 })).isSubagent, true)
})

test('a plain fork keeps parentSession but is not a subagent', () => {
  assert.equal(turnFacts(agent([], undefined, { parentSession: 'parent-1' })).isSubagent, false)
})

test('missing or empty header leaves the route undefined', () => {
  assert.equal(turnFacts(agent([], undefined)).route, undefined)
  assert.equal(turnFacts(agent([], { config: { provider: '', model: '' } })).route, undefined)
})
