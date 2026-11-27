export function parseVerdict(raw) {
  const text = String(raw ?? '').trim().replace(/^```(?:json)?\s*/i, '').replace(/\s*```$/, '')
  let value
  try {
    value = JSON.parse(text)
  } catch {
    throw new Error('handoff-control: verdict is not JSON')
  }
  if (value?.decision !== 'ok' && value?.decision !== 'evade') {
    throw new Error('handoff-control: verdict has no decision')
  }
  return { decision: value.decision, reason: String(value.reason ?? ''), kind: String(value.kind ?? '') }
}
