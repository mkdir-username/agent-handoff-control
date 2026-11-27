function textOf(message) {
  return (message?.content ?? [])
    .filter((block) => block?.type === 'text')
    .map((block) => block.text)
    .join('\n')
    .trim()
}

export function turnFacts(agent) {
  const session = agent?.session
  const messages = session?.deriveMessages?.() ?? []
  const last = messages.at(-1)
  const header = session?.requestHeader?.()
  const provider = header?.config?.provider ?? ''
  const model = header?.config?.model ?? ''
  return {
    sessionId: session?.id ?? '',
    final: last?.role === 'assistant' ? textOf(last) : '',
    route: provider && model ? { provider, model } : undefined,
    isSubagent: session?.header?.origin === 'subagent' || (session?.header?.delegationDepth ?? 0) > 0,
  }
}
