import { readFile } from 'node:fs/promises'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

const BUILTIN = join(dirname(fileURLToPath(import.meta.url)), '..', 'rubrics', 'generic.md')

export async function loadRubric(path) {
  return readFile(path || BUILTIN, 'utf8')
}
