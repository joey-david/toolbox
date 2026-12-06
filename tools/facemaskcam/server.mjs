import { createReadStream, existsSync, mkdirSync, readdirSync, writeFileSync } from 'node:fs'
import { createServer as createHttpServer } from 'node:http'
import { homedir } from 'node:os'
import { basename, extname, join, parse } from 'node:path'
import { createServer as createViteServer } from 'vite'

const host = '127.0.0.1'
const port = Number(process.env.FACEMASKCAM_PORT || 4173)
const folders = {
  backgrounds: join(homedir(), 'Pictures', 'FaceMaskCam Backgrounds'),
  masks: join(homedir(), 'Pictures', 'FaceMaskCam Masks')
}
const extensions = {
  backgrounds: new Set(['.jpg', '.jpeg', '.png', '.webp', '.gif']),
  masks: new Set(['.jpg', '.jpeg', '.png', '.webp'])
}
const latestFrames = { full: null, privacy: null }
const webRTCOffers = new Map()
let activeProducer = null
Object.values(folders).forEach((folder) => mkdirSync(folder, { recursive: true }))

function json(response, status, value) {
  response.writeHead(status, {
    'content-type': 'application/json; charset=utf-8',
    'access-control-allow-origin': '*',
    'access-control-allow-private-network': 'true',
    'cache-control': 'no-store'
  })
  response.end(JSON.stringify(value))
}

function frameHeaders(extra = {}) {
  return {
    'access-control-allow-origin': '*',
    'access-control-allow-private-network': 'true',
    'cache-control': 'no-store',
    ...extra
  }
}

async function requestJson(request, limit = 256 * 1024) {
  const chunks = []
  let size = 0
  for await (const chunk of request) {
    size += chunk.length
    if (size > limit) throw new Error('Request is too large')
    chunks.push(chunk)
  }
  return JSON.parse(Buffer.concat(chunks).toString('utf8'))
}

function pruneWebRTCOffers() {
  const cutoff = Date.now() - 60_000
  for (const [id, item] of webRTCOffers) if (item.createdAt < cutoff) webRTCOffers.delete(id)
}

function asset(kind, encodedName) {
  const name = basename(decodeURIComponent(encodedName || ''))
  if (!folders[kind] || !extensions[kind].has(extname(name).toLowerCase())) return null
  return { kind, name, path: join(folders[kind], name) }
}

function availableName(requested) {
  if (!existsSync(requested.path)) return requested
  const parts = parse(requested.name)
  for (let index = 2; index < 10_000; index += 1) {
    const name = `${parts.name}-${index}${parts.ext}`
    const path = join(folders[requested.kind], name)
    if (!existsSync(path)) return { ...requested, name, path }
  }
  throw new Error('No free file name is available')
}

function mime(name) {
  return ({ '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.png': 'image/png', '.webp': 'image/webp', '.gif': 'image/gif', '.wasm': 'application/wasm' })[extname(name).toLowerCase()] || 'application/octet-stream'
}

async function route(request, response) {
  const url = new URL(request.url, `http://${host}:${port}`)
  if (url.pathname === '/api/producer' && request.method === 'POST') {
    const producer = await requestJson(request)
    if (!producer.id) { json(response, 400, { error: 'Producer id is required' }); return true }
    activeProducer = producer.id
    json(response, 200, { active: true })
    return true
  }
  if (url.pathname.startsWith('/api/webrtc/') && request.method === 'OPTIONS') {
    response.writeHead(204, frameHeaders({
      'access-control-allow-methods': 'GET, POST, DELETE, OPTIONS',
      'access-control-allow-headers': 'content-type'
    })).end()
    return true
  }
  if (url.pathname === '/api/webrtc/offers' && request.method === 'POST') {
    const offer = await requestJson(request)
    if (!offer.id || !offer.sdp || !['full', 'privacy'].includes(offer.mode)) { json(response, 400, { error: 'Invalid WebRTC offer' }); return true }
    pruneWebRTCOffers()
    webRTCOffers.set(offer.id, { ...offer, answer: null, delivered: false, createdAt: Date.now() })
    json(response, 201, { accepted: true })
    return true
  }
  if (url.pathname === '/api/webrtc/offers' && request.method === 'GET') {
    if (!activeProducer || url.searchParams.get('producer') !== activeProducer) { json(response, 200, { offers: [] }); return true }
    pruneWebRTCOffers()
    const offers = []
    for (const item of webRTCOffers.values()) {
      if (!item.delivered) { item.delivered = true; offers.push({ id: item.id, mode: item.mode, sdp: item.sdp }) }
    }
    json(response, 200, { offers })
    return true
  }
  const answerRoute = url.pathname.match(/^\/api\/webrtc\/answers\/([^/]+)$/)
  if (answerRoute && request.method === 'POST') {
    const item = webRTCOffers.get(answerRoute[1])
    if (!item) { json(response, 404, { error: 'Offer expired' }); return true }
    const answer = await requestJson(request)
    item.answer = answer.sdp
    json(response, 200, { accepted: true })
    return true
  }
  if (answerRoute && request.method === 'GET') {
    const item = webRTCOffers.get(answerRoute[1])
    if (!item) { json(response, 404, { error: 'Offer expired' }); return true }
    json(response, 200, { answer: item.answer })
    return true
  }
  if (answerRoute && request.method === 'DELETE') {
    webRTCOffers.delete(answerRoute[1])
    response.writeHead(204, frameHeaders()).end()
    return true
  }
  const frameRoute = url.pathname.match(/^\/api\/frame(?:\/(privacy))?$/)
  if (frameRoute && request.method === 'OPTIONS') {
    response.writeHead(204, frameHeaders({
      'access-control-allow-methods': 'GET, POST, OPTIONS',
      'access-control-allow-headers': 'content-type'
    })).end()
    return true
  }
  if (frameRoute && request.method === 'GET') {
    const frame = latestFrames[frameRoute[1] ? 'privacy' : 'full']
    if (!frame) { response.writeHead(204, frameHeaders()).end(); return true }
    response.writeHead(200, frameHeaders({ 'content-type': 'image/jpeg', 'content-length': frame.length }))
    response.end(frame)
    return true
  }
  if (frameRoute && request.method === 'POST') {
    const chunks = []
    let size = 0
    for await (const chunk of request) {
      size += chunk.length
      if (size > 4 * 1024 * 1024) { json(response, 413, { error: 'Frame exceeds 4 MB' }); return true }
      chunks.push(chunk)
    }
    latestFrames[frameRoute[1] ? 'privacy' : 'full'] = Buffer.concat(chunks)
    response.writeHead(204, frameHeaders()).end()
    return true
  }
  if (url.pathname === '/api/health') {
    json(response, 200, { ready: true, hasFrame: Boolean(latestFrames.full), hasPrivacyFrame: Boolean(latestFrames.privacy) })
    return true
  }
  const api = url.pathname.match(/^\/api\/assets\/(backgrounds|masks)$/)
  if (api && request.method === 'GET') {
    const kind = api[1]
    const files = readdirSync(folders[kind], { withFileTypes: true })
      .filter((entry) => entry.isFile() && extensions[kind].has(extname(entry.name).toLowerCase()))
      .map((entry) => ({ name: entry.name, url: `/assets/${kind}/${encodeURIComponent(entry.name)}` }))
      .sort((a, b) => a.name.localeCompare(b.name, undefined, { numeric: true }))
    json(response, 200, { files, directory: folders[kind] })
    return true
  }
  if (api && request.method === 'POST') {
    const requested = asset(api[1], request.headers['x-file-name'])
    if (!requested) { json(response, 400, { error: 'Unsupported file type' }); return true }
    const chunks = []
    let size = 0
    for await (const chunk of request) {
      size += chunk.length
      if (size > 25 * 1024 * 1024) { json(response, 413, { error: 'Files must be 25 MB or smaller' }); return true }
      chunks.push(chunk)
    }
    const saved = availableName(requested)
    writeFileSync(saved.path, Buffer.concat(chunks), { flag: 'wx' })
    json(response, 201, { name: saved.name, url: `/assets/${saved.kind}/${encodeURIComponent(saved.name)}` })
    return true
  }
  const servedAsset = url.pathname.match(/^\/assets\/(backgrounds|masks)\/([^/]+)$/)
  if (servedAsset) {
    const file = asset(servedAsset[1], servedAsset[2])
    if (!file || !existsSync(file.path)) { response.writeHead(404).end(); return true }
    response.writeHead(200, { 'content-type': mime(file.name), 'cache-control': 'no-cache' })
    createReadStream(file.path).pipe(response)
    return true
  }
  const runtime = url.pathname.match(/^\/runtime\/(face|selfie)\/([^/]+)$/)
  if (runtime) {
    const packageName = runtime[1] === 'face' ? 'face_mesh' : 'selfie_segmentation'
    const fileName = basename(runtime[2])
    const filePath = join(process.cwd(), 'node_modules', '@mediapipe', packageName, fileName)
    if (!existsSync(filePath)) { response.writeHead(404).end(); return true }
    response.writeHead(200, { 'content-type': mime(fileName), 'cross-origin-resource-policy': 'same-origin' })
    createReadStream(filePath).pipe(response)
    return true
  }
  return false
}

const vite = await createViteServer({ server: { middlewareMode: true }, appType: 'spa' })
createHttpServer(async (request, response) => {
  try {
    if (await route(request, response)) return
    vite.middlewares(request, response)
  } catch (error) {
    console.error(error)
    if (!response.headersSent) json(response, 500, { error: error.message })
  }
}).listen(port, host, () => {
  console.log(`FaceMaskCam: http://${host}:${port}`)
  console.log(`Backgrounds: ${folders.backgrounds}`)
  console.log(`Masks: ${folders.masks}`)
})
