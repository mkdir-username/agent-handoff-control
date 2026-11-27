const LIMIT = 20000

function textOf(message) {
  return (message?.content ?? [])
    .filter((block) => block?.type === 'text')
    .map((block) => block.text)
    .join('\n')
}

// Запрос — только сообщение самого человека: каталог скиллов, напоминания обвязки и свой steer
// приходят как user-сообщения с другим source.kind. Без source (чужой harness) сообщение считается запросом.
function pickRequest(messages) {
  const candidates = messages.filter((message) => message.role === 'user' && message.source?.kind !== 'handoff-control')
  const own = candidates.filter((message) => message.source === undefined || message.source?.kind === 'user')
  return own.at(-1) ?? candidates.at(-1)
}

export function renderTurn(facts, messages) {
  const request = textOf(pickRequest([...messages].reverse()))
  // Хвост, а не начало: harness добавляет инструкции перед запросом, задача — в конце.
  const tail = request.length > LIMIT / 2 ? `…${request.slice(-LIMIT / 2)}` : request
  return [
    `REQUEST:\n${tail}`,
    `FINAL:\n${facts.final.slice(0, LIMIT / 2)}`,
  ].join('\n\n')
}
