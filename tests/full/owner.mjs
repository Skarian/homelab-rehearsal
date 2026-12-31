// Run one packaged CLI command in a real terminal and answer its prompts.
// node owner.mjs 'enrollment open' 'Prompt text' y 'Another prompt' '\r'
import { spawn } from 'node:child_process'
import { stripVTControlCharacters } from 'node:util'

const [command, ...rest] = process.argv.slice(2)
const child = spawn('script', ['-qefc', 'stty cols 180 rows 50; exec homelab ' + command, '/dev/null'], { stdio: ['pipe', 'pipe', 'inherit'] })
let pending = '', timer, late = false
// A command can wait for a whole Deploy once every prompt is answered.
const waiting = () => {
  const minutes = Number(process.env.OWNER_MINUTES) || (rest.length ? 15 : 45)
  clearTimeout(timer)
  timer = setTimeout(() => { late = true; console.error(`\nGave up after ${minutes} minutes waiting for: ` + (rest[0] ?? 'the command to finish')); child.kill() }, minutes * 60_000)
}
waiting()
child.stdout.setEncoding('utf8')
child.stdout.on('data', chunk => {
  process.stdout.write(chunk)
  pending += chunk
  if (!rest.length || !stripVTControlCharacters(pending).includes(rest[0])) return
  const [, answer] = rest.splice(0, 2)
  pending = ''
  waiting()
  // Let the prompt enter raw mode, and submit typed text as a separate key.
  const keys = answer.replaceAll('\\r', '\r')
  setTimeout(() => {
    if (keys.length === 1 || !keys.endsWith('\r')) return child.stdin.write(keys)
    child.stdin.write(keys.slice(0, -1))
    setTimeout(() => child.stdin.write('\r'), 50)
  }, 100)
})
child.on('close', code => {
  clearTimeout(timer)
  if (rest.length) console.error('Never asked: ' + rest[0])
  process.exitCode = code ?? 1
  if (rest.length) process.exitCode ||= 1
  // script can report 0 after a kill.
  if (late) process.exitCode = 124
  child.stdin.destroy()
})
