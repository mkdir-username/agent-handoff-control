const LIMIT = 20000

export function renderTurn(facts, messages) {
  const lastUser = [...messages]
    .reverse()
    .find((message) => message.role === 'user' && message.source?.kind !== 'handoff-control')
  const request = (lastUser?.content ?? [])
    .filter((block) => block?.type === 'text')
    .map((block) => block.text)
    .join('\n')
  return [
    `REQUEST:\n${request.slice(0, LIMIT / 2)}`,
    `FINAL:\n${facts.final.slice(0, LIMIT / 2)}`,
  ].join('\n\n')
}
