import { test } from 'node:test'
import assert from 'node:assert/strict'
import { shouldSteer } from '../lib/index.js'

const config = { maxBlocks: 3 }
const alive = () => new AbortController().signal

test('evade with room steers', () => {
  assert.equal(shouldSteer({ decision: 'evade' }, 0, config, alive()), true)
})

test('ok never steers', () => {
  assert.equal(shouldSteer({ decision: 'ok' }, 0, config, alive()), false)
})

test('the cap stops steering', () => {
  assert.equal(shouldSteer({ decision: 'evade' }, 3, config, alive()), false)
})

test('an aborted turn never steers', () => {
  const controller = new AbortController()
  controller.abort()
  assert.equal(shouldSteer({ decision: 'evade' }, 0, config, controller.signal), false)
})
