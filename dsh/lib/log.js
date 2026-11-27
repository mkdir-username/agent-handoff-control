import { appendFile, mkdir } from 'node:fs/promises'
import { homedir } from 'node:os'
import { join } from 'node:path'

export const DEFAULT_HOME = join(homedir(), '.dsh', 'state', 'handoff-control')

export async function appendVerdict(home, record) {
  await mkdir(home, { recursive: true })
  await appendFile(join(home, 'verdicts.jsonl'), `${JSON.stringify(record)}\n`, 'utf8')
}
