// The part of Google Drive that rclone uses, for one application with the
// drive.file scope. Each file is DIR/ID.json with its content in DIR/ID.
import { createHash, randomUUID } from 'node:crypto'
import { mkdirSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'

const folder = 'application/vnd.google-apps.folder'
const words = { and: '&&', or: '||', not: '!', '=': '===', '!=': '!==' }

// Translate a search such as trashed=false and ('ID' in parents) and name='x'.
export function search(query) {
  const quoted = String.raw`'((?:\\.|[^'\\])*)'`
  const text = value => JSON.stringify(value.replace(/\\(.)/g, '$1'))
  let rest = query
  const js = query.replace(new RegExp(`${quoted} in parents|(name|mimeType) ?(=|!=|contains) ?${quoted}|trashed ?= ?(true|false)|\\b(and|or|not)\\b`, 'g'),
    (match, parent, field, operator, value, trashed, word) => {
      rest = rest.replace(match, '')
      if (parent !== undefined) return `f.parents.includes(${text(parent)})`
      if (field) return operator === 'contains' ? `f.${field}.includes(${text(value)})` : `f.${field}${words[operator]}${text(value)}`
      return trashed ? `f.trashed===${trashed}` : words[word]
    })
  if (/[^\s()]/.test(rest)) throw Error('Unsupported Drive search ' + query)
  return new Function('f', 'return ' + js)
}

export class Drive {
  files = new Map()
  sessions = new Map()
  constructor(dir) {
    this.dir = dir
    mkdirSync(dir, { recursive: true })
    for (const name of readdirSync(dir)) if (name.endsWith('.json')) this.files.set(name.slice(0, -5), JSON.parse(readFileSync(join(dir, name), 'utf8')))
  }
  save(file, content) {
    const path = join(this.dir, file.id), now = new Date().toISOString()
    if (content) {
      writeFileSync(path, content)
      Object.assign(file, { size: String(content.length), md5Checksum: createHash('md5').update(content).digest('hex'), modifiedTime: now })
    }
    file.createdTime ??= now
    file.modifiedTime ??= now
    writeFileSync(path + '.new', JSON.stringify(file))
    renameSync(path + '.new', path + '.json')
    this.files.set(file.id, file)
    return file
  }
  create({ name, mimeType = 'application/octet-stream', parents = ['root'], ...more }, content) {
    for (const parent of parents) if (parent !== 'root' && !this.files.has(parent)) return
    const { modifiedTime, createdTime, appProperties, properties, description } = more
    const file = { kind: 'drive#file', id: randomUUID().replaceAll('-', ''), name, mimeType, parents, trashed: false, ...(modifiedTime && { modifiedTime }),
      ...(createdTime && { createdTime }), ...(properties && { properties }), ...(appProperties && { appProperties }), ...(description && { description }) }
    if (content) this.save(file, content)
    if (content && modifiedTime) file.modifiedTime = modifiedTime
    return this.save(file)
  }
  change(file, data, query, content) {
    const { id: _, parents: __, ...fields } = data
    if (query.removeParents) file.parents = file.parents.filter(p => !query.removeParents.split(',').includes(p))
    if (query.addParents) file.parents.push(...query.addParents.split(',').filter(p => !file.parents.includes(p)))
    if (content) this.save(file, content)
    return this.save(Object.assign(file, fields))
  }
  // Return { status, headers, body }. A plain object in body becomes JSON.
  handle(method, path, query, headers, body) {
    const missing = { status: 404, body: { error: { code: 404, message: 'File not found.', errors: [{ domain: 'global', reason: 'notFound', message: 'File not found.' }] } } }
    const done = file => file ? { body: file } : missing
    const upload = /^\/upload\/drive\/v3\/files(?:\/(\w+))?$/.exec(path)
    if (upload) {
      const existing = upload[1] && this.files.get(upload[1])
      if (upload[1] && !existing) return missing
      const store = (data, content) => done(existing ? this.change(existing, data, query, content) : this.create(data, content))
      if (query.upload_id) {
        const session = this.sessions.get(query.upload_id)
        if (!session) return missing
        const [, start, total] = /^bytes (?:(\d+)-\d+|\*)\/(\d+|\*)$/.exec(headers.get('content-range') ?? `bytes 0-0/${body.length}`)
        if (start !== undefined) {
          if (Number(start) !== session.length) return { status: 400, body: { error: { code: 400, message: 'Unexpected range' } } }
          session.parts.push(body)
          session.length += body.length
        }
        if (Number(total) !== session.length) return { status: 308, headers: session.length ? { Range: 'bytes=0-' + (session.length - 1) } : {}, body: '' }
        this.sessions.delete(query.upload_id)
        return session.store(Buffer.concat(session.parts))
      }
      if (query.uploadType === 'resumable') {
        const id = randomUUID(), data = body.length ? JSON.parse(body) : {}
        this.sessions.set(id, { parts: [], length: 0, store: content => store(data, content) })
        return { headers: { Location: `https://www.googleapis.com${path}?uploadType=resumable&upload_id=${id}` }, body: '' }
      }
      if (query.uploadType !== 'multipart') throw Error('Unsupported Drive upload ' + query.uploadType)
      const [data, content] = parts(body, /boundary="?([^";]+)/.exec(headers.get('content-type'))[1])
      return store(JSON.parse(data), content)
    }
    if (path === '/drive/v3/files' && method === 'GET') {
      const match = search(query.q), size = Number(query.pageSize ?? 100), from = Number(query.pageToken ?? 0)
      const rows = [...this.files.values()].filter(match)
      return { body: { incompleteSearch: false, files: rows.slice(from, from + size), ...(rows.length > from + size && { nextPageToken: String(from + size) }) } }
    }
    if (path === '/drive/v3/files' && method === 'POST') return done(this.create(JSON.parse(body)))
    if (path === '/drive/v3/about') return { body: { storageQuota: { limit: '107374182400', usage: '0', usageInDrive: '0', usageInDriveTrash: '0' }, user: { permissionId: 'rehearsal' } } }
    // Only one writer uses this account, so there are never changes to report.
    if (path === '/drive/v3/changes/startPageToken') return { body: { startPageToken: '1' } }
    if (path === '/drive/v3/changes') return { body: { changes: [], newStartPageToken: '1' } }
    const [, id, copy] = /^\/drive\/v3\/files\/(\w+)(\/copy)?$/.exec(path) ?? []
    if (!id) throw Error('No stand-in for Drive ' + method + ' ' + path)
    // This scope cannot read the root folder, and Google reports it as missing.
    const file = this.files.get(id)
    if (!file) return missing
    if (copy) return done(this.create({ ...file, ...JSON.parse(body) }, readFileSync(join(this.dir, id))))
    if (method === 'PATCH') return done(this.change(file, body.length ? JSON.parse(body) : {}, query))
    if (method === 'DELETE') {
      for (const child of [...this.files.values()]) if (child.parents.includes(id)) this.handle('DELETE', '/drive/v3/files/' + child.id)
      this.files.delete(id)
      rmSync(join(this.dir, id + '.json'), { force: true })
      rmSync(join(this.dir, id), { force: true })
      return { status: 204, body: undefined }
    }
    if (query.alt !== 'media') return done(file)
    const content = file.mimeType === folder ? Buffer.alloc(0) : readFileSync(join(this.dir, id))
    const range = /^bytes=(\d*)-(\d*)$/.exec(headers.get('range') ?? '')
    if (!range || !content.length) return { headers: { 'Content-Type': file.mimeType }, body: content }
    const start = range[1] ? Number(range[1]) : Math.max(0, content.length - Number(range[2]))
    const end = Math.min(content.length - 1, range[1] && range[2] ? Number(range[2]) : content.length - 1)
    if (start > end) return { status: 416, headers: { 'Content-Range': 'bytes */' + content.length }, body: '' }
    return { status: 206, headers: { 'Content-Type': file.mimeType, 'Content-Range': `bytes ${start}-${end}/${content.length}` }, body: content.subarray(start, end + 1) }
  }
}

function parts(body, boundary) {
  const mark = Buffer.from('--' + boundary), found = []
  for (let at = body.indexOf(mark); ;) {
    const next = body.indexOf(mark, at + mark.length)
    if (next < 0) return found
    const head = body.indexOf('\r\n\r\n', at) + 4
    found.push(body.subarray(head, next - 2))
    at = next
  }
}
