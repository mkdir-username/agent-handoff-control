import { parseVerdict } from './verdict.js'
import { renderTurn } from './prompt.js'

export async function readText(stream) {
  let text = ''
  for await (const chunk of stream) {
    if (chunk.type === 'text-delta') text += chunk.text
    if (chunk.type === 'finish' && chunk.reason?.kind !== 'stop') {
      const failure = chunk.reason?.failure
      const detail = failure?.message ? `: ${failure.message}` : ''
      throw new Error(`handoff-control: judge ended with ${chunk.reason?.kind}${detail}`)
    }
  }
  return text
}

export async function judge({ llm, route, rubric, facts, messages, signal, timeoutMs }) {
  if (signal.aborted) throw new Error('handoff-control: judge aborted')
  const timeout = AbortSignal.timeout(timeoutMs)
  const composite = AbortSignal.any([signal, timeout])
  // Срок держит свой таймер: адаптер может не уважать signal, а ход ждёт этот слушатель.
  let timer
  let fail
  const onAbort = () => fail(new Error('handoff-control: judge aborted'))
  const deadline = new Promise((_, reject) => {
    fail = reject
    timer = setTimeout(() => fail(new Error('handoff-control: judge timed out')), timeoutMs)
    signal.addEventListener('abort', onAbort, { once: true })
  })
  deadline.catch(() => {})
  try {
    const stream = llm.stream({
      provider: route.provider,
      model: route.model,
      system: rubric,
      messages: [
        { role: 'user', content: [{ type: 'text', text: renderTurn(facts, messages) }] },
      ],
      temperature: 0,
      purpose: 'handoff-control',
      // Адаптеры маршрутизируют вспомогательный вызов по сессии: OpenCode Go без неё отвечает 400 MissingSessionID.
      sessionId: facts.sessionId || undefined,
      signal: composite,
    })
    return parseVerdict(await Promise.race([readText(stream), deadline]))
  } finally {
    clearTimeout(timer)
    signal.removeEventListener('abort', onAbort)
  }
}
