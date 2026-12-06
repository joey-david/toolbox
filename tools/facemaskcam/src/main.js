import * as THREE from 'three'
import './style.css'

const MASKS = [
  ['none', 'No mask', '○'], ['chrome', 'Chrome head', '◉'], ['visor', 'Neon visor', '▰'],
  ['robot', 'Robot', '▣'], ['porcelain', 'Porcelain', '◒'], ['cat', 'Cat', '▲']
]
const BACKGROUNDS = [
  ['original', 'Original', 'CAM'], ['blur', 'Blur', 'BLR'], ['black', 'Black', '●'], ['gradient', 'Gradient', '◐']
]
const EFFECTS = {
  natural: ['Natural', 'none'],
  studio: ['Studio', 'contrast(1.08) saturate(1.05) brightness(1.06)'],
  warm: ['Warm', 'sepia(.18) saturate(1.2) brightness(1.04)'],
  cool: ['Cool', 'saturate(.82) brightness(1.06)'],
  mono: ['Mono', 'grayscale(1) contrast(1.08)'],
  noir: ['Noir', 'grayscale(1) contrast(1.48) brightness(.82)'],
  dream: ['Dream', 'saturate(1.38) contrast(.88) brightness(1.1)'],
  vhs: ['VHS', 'contrast(1.2) saturate(1.4) hue-rotate(-8deg)']
}
const DEFAULTS = {
  background: { type: 'blur', name: 'Blur' }, mask: { id: 'chrome', name: 'Chrome head' },
  effect: 'studio', sceneOnly: false, mirror: true, vignette: true, grain: false,
  lowLight: false, maskScale: 1, blur: 18
}
const OUTPUT_WIDTH = 1280
const OUTPUT_HEIGHT = 720

function loadSettings() {
  try { return { ...DEFAULTS, ...JSON.parse(localStorage.getItem('facemaskcam.settings')) } }
  catch { return structuredClone(DEFAULTS) }
}

const state = { settings: loadSettings(), backgrounds: [], masks: [], backgroundImage: null, lastFace: null }
const outputOnly = new URLSearchParams(location.search).get('output') === '1'
const debugOutput = new URLSearchParams(location.search).get('debug') === '1'

document.querySelector('#app').innerHTML = `
  <main class="${outputOnly ? `output-only${debugOutput ? ' debug-output' : ''}` : 'app-shell'}">
    ${outputOnly ? '' : `<header><div><p>LOCAL CAMERA STUDIO</p><h1>FaceMaskCam</h1></div><div class="header-actions"><span>Frames stay on this Mac</span><a href="/?output=1" target="_blank" data-testid="open-output">Open clean output</a></div></header>`}
    <div class="${outputOnly ? '' : 'workspace'}">
      <section class="preview" aria-label="Live camera preview">
        <video id="camera" autoplay playsinline muted></video>
        <canvas id="composite" data-testid="camera-output"></canvas>
        <canvas id="mask3d"></canvas>
        ${outputOnly ? '<video id="remote-output" aria-label="FaceMaskCam output" autoplay playsinline muted></video>' : ''}
        <div class="stage-effects"></div>
        <div class="status" role="status"><i></i><span>Starting camera…</span></div>
      </section>
      ${outputOnly ? '' : `<aside class="controls" aria-label="Camera controls">
        <section class="panel" aria-labelledby="background-title"><div class="panel-title"><div><h2 id="background-title">Background</h2><small id="background-directory"></small></div><label class="upload">Add images<input id="background-upload" type="file" accept="image/*" multiple data-testid="upload-backgrounds"></label></div><div id="background-grid" class="thumb-grid" role="list"></div></section>
        <label class="scene-only"><span><strong>Scene only</strong><small>Hide you and show the selected scene alone</small></span><input id="scene-only" type="checkbox" data-testid="scene-only"><i></i></label>
        <section class="panel" aria-labelledby="mask-title"><div class="panel-title"><div><h2 id="mask-title">Face mask</h2><small id="mask-directory"></small></div><label class="upload">Add masks<input id="mask-upload" type="file" accept="image/png,image/jpeg,image/webp" multiple data-testid="upload-masks"></label></div><div id="mask-grid" class="thumb-grid" role="list"></div></section>
        <section class="panel"><div class="panel-title"><div><h2>Look</h2><small>Applied live</small></div></div><div id="effect-grid" class="effect-grid"></div></section>
        <section class="panel fine-controls">
          <label>Mask size <output id="mask-scale-value"></output><input id="mask-scale" type="range" min="0.7" max="1.5" step="0.05"></label>
          <label>Background blur <output id="blur-value"></output><input id="blur" type="range" min="4" max="40"></label>
          <div class="toggles">
            <label><input id="mirror" type="checkbox"><i></i>Mirror</label><label><input id="low-light" type="checkbox"><i></i>Low-light boost</label>
            <label><input id="vignette" type="checkbox"><i></i>Vignette</label><label><input id="grain" type="checkbox"><i></i>Film grain</label>
          </div>
        </section>
      </aside>`}
    </div>
  </main>`

const video = document.querySelector('#camera')
const canvas = document.querySelector('#composite')
const context = canvas.getContext('2d', { alpha: false })
const matte = document.createElement('canvas')
const matteContext = matte.getContext('2d')
const publishCanvas = document.createElement('canvas')
const publishContext = publishCanvas.getContext('2d')
const privacyCanvas = document.createElement('canvas')
const privacyContext = privacyCanvas.getContext('2d', { alpha: false })
const privacyMatte = document.createElement('canvas')
const privacyMatteContext = privacyMatte.getContext('2d')
const stage = document.querySelector('.preview')
const effectLayer = document.querySelector('.stage-effects')
const status = document.querySelector('.status span')
let framePublishBusy = false
let privacyPublishBusy = false

async function watchPublishedOutput() {
  const output = document.querySelector('#remote-output')
  if (!output) return
  try {
    const track = await receiveWebRTCTrack('full')
    output.srcObject = new MediaStream([track])
    await output.play()
    status.textContent = 'Live output (WebRTC)'
    return
  } catch (error) { console.error('WebRTC output failed; using JPEG fallback', error) }
  output.hidden = true
  while (true) {
    try {
      const response = await fetch(`/api/frame?ts=${Date.now()}`, { cache: 'no-store' })
      if (response.ok) {
        const bitmap = await createImageBitmap(await response.blob())
        context.drawImage(bitmap, 0, 0, canvas.width, canvas.height)
        bitmap.close()
        status.textContent = 'Live output (fallback)'
      }
    } catch { status.textContent = 'Waiting for control tab…' }
    await new Promise((resolve) => setTimeout(resolve, 80))
  }
}

async function receiveWebRTCTrack(mode) {
  const id = crypto.randomUUID()
  const peer = new RTCPeerConnection({ iceServers: [] })
  peer.addTransceiver('video', { direction: 'recvonly' })
  const trackPromise = new Promise((resolve, reject) => {
    const timeout = setTimeout(() => reject(new Error('WebRTC output timed out')), 8_000)
    peer.addEventListener('track', (event) => { clearTimeout(timeout); resolve(event.track) }, { once: true })
  })
  await peer.setLocalDescription(await peer.createOffer())
  await waitForIce(peer)
  await fetch('/api/webrtc/offers', {
    method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ id, mode, sdp: peer.localDescription })
  })
  let answer
  for (let attempt = 0; attempt < 100 && !answer; attempt += 1) {
    const response = await fetch(`/api/webrtc/answers/${id}`, { cache: 'no-store' })
    if (response.ok) answer = (await response.json()).answer
      if (!answer) await new Promise((resolve) => setTimeout(resolve, 25))
  }
  if (!answer) throw new Error('Studio did not answer WebRTC offer')
  await peer.setRemoteDescription(answer)
  const track = await trackPromise
  fetch(`/api/webrtc/answers/${id}`, { method: 'DELETE' }).catch(() => {})
  return track
}

const renderer = new THREE.WebGLRenderer({ canvas: document.querySelector('#mask3d'), alpha: true, antialias: true, preserveDrawingBuffer: true })
renderer.setPixelRatio(Math.min(devicePixelRatio, 2))
renderer.setClearColor(0x000000, 0)
const scene = new THREE.Scene()
const camera3d = new THREE.OrthographicCamera(-640, 640, 360, -360, -1000, 1000)
camera3d.position.z = 10
scene.add(new THREE.HemisphereLight(0xffffff, 0x334455, 3))
const keyLight = new THREE.DirectionalLight(0xffffff, 4)
keyLight.position.set(3, 4, 8)
scene.add(keyLight)
const maskGroup = new THREE.Group()
scene.add(maskGroup)

function resize() {
  const width = OUTPUT_WIDTH
  const height = OUTPUT_HEIGHT
  canvas.width = width; canvas.height = height
  matte.width = width; matte.height = height
  publishCanvas.width = width; publishCanvas.height = height
  privacyCanvas.width = width; privacyCanvas.height = height
  privacyMatte.width = width; privacyMatte.height = height
  renderer.setSize(width, height, false)
  camera3d.left = -width / 2; camera3d.right = width / 2; camera3d.top = height / 2; camera3d.bottom = -height / 2
  camera3d.updateProjectionMatrix()
}

function clearMask() {
  while (maskGroup.children.length) {
    const object = maskGroup.children[0]
    maskGroup.remove(object)
    object.geometry?.dispose()
    object.material?.map?.dispose()
    object.material?.dispose()
  }
}

function material(color, metalness = 0, roughness = .45) {
  return new THREE.MeshStandardMaterial({ color, metalness, roughness })
}

function mesh(geometry, surface, position = [0, 0, 0], scale = [1, 1, 1]) {
  const object = new THREE.Mesh(geometry, surface)
  object.position.set(...position); object.scale.set(...scale); maskGroup.add(object)
  return object
}

function buildMask(mask) {
  clearMask()
  if (mask.url) {
    new THREE.TextureLoader().load(mask.url, (texture) => {
      const image = texture.image
      const ratio = image.width / image.height
      mesh(new THREE.PlaneGeometry(ratio, 1), new THREE.MeshBasicMaterial({ map: texture, transparent: true, side: THREE.DoubleSide }), [0, 0, .5], [1.45, 1.7, 1])
    })
    return
  }
  if (mask.id === 'none') return
  if (mask.id === 'visor') {
    mesh(new THREE.SphereGeometry(.72, 48, 24), material(0x071724, .85, .14), [0, .08, 0], [1.04, .42, .36])
    mesh(new THREE.SphereGeometry(.68, 40, 20), new THREE.MeshBasicMaterial({ color: 0x55eeff, transparent: true, opacity: .75 }), [0, .09, .32], [1, .19, .08]); return
  }
  if (mask.id === 'robot') {
    mesh(new THREE.BoxGeometry(1.22, 1.45, .72), material(0xa8b1ba, .8, .25))
    for (const x of [-.3, .3]) mesh(new THREE.BoxGeometry(.27, .14, .05), new THREE.MeshBasicMaterial({ color: 0xff554d }), [x, .2, .39]); return
  }
  if (mask.id === 'cat') {
    mesh(new THREE.SphereGeometry(1, 40, 32), material(0x292c33, 0, .7), [0, 0, 0], [.73, .84, .5])
    for (const x of [-.48, .48]) { const ear = mesh(new THREE.ConeGeometry(.33, .7, 3), material(0x292c33, 0, .7), [x, .75, 0]); ear.rotation.z = x < 0 ? .2 : -.2 }
    mesh(new THREE.ConeGeometry(.1, .15, 3), new THREE.MeshBasicMaterial({ color: 0xff8ea0 }), [0, -.08, .58]); return
  }
  if (mask.id === 'porcelain') {
    mesh(new THREE.SphereGeometry(1, 48, 48), material(0xeee9df, 0, .5), [0, 0, 0], [.72, .92, .36]); return
  }
  mesh(new THREE.SphereGeometry(1, 56, 42), material(0xaebbc4, .95, .08), [0, 0, 0], [.76, .93, .52])
  mesh(new THREE.SphereGeometry(.58, 40, 18), material(0x111820, .72, .1), [0, .12, .65], [1, .25, .08])
}

function drawCover(target, source, width, height) {
  const sw = source.videoWidth || source.naturalWidth || source.width
  const sh = source.videoHeight || source.naturalHeight || source.height
  if (!sw || !sh) return
  const { x, y, drawnWidth, drawnHeight } = coverGeometry(sw, sh, width, height)
  target.drawImage(source, x, y, drawnWidth, drawnHeight)
}

function coverGeometry(sourceWidth, sourceHeight, width, height) {
  const scale = Math.max(width / sourceWidth, height / sourceHeight)
  const drawnWidth = sourceWidth * scale
  const drawnHeight = sourceHeight * scale
  return { scale, drawnWidth, drawnHeight, x: (width - drawnWidth) / 2, y: (height - drawnHeight) / 2 }
}

function filter() {
  const base = EFFECTS[state.settings.effect]?.[1] || 'none'
  return `${base === 'none' ? '' : base}${state.settings.lowLight ? ' brightness(1.22) contrast(1.06)' : ''}`.trim() || 'none'
}

function paintBackground(source) {
  const { background, blur } = state.settings
  if (background.type === 'image' && state.backgroundImage?.complete) drawCover(context, state.backgroundImage, canvas.width, canvas.height)
  else if (background.type === 'black') { context.fillStyle = '#000'; context.fillRect(0, 0, canvas.width, canvas.height) }
  else if (background.type === 'gradient') {
    const gradient = context.createLinearGradient(0, 0, canvas.width, canvas.height)
    gradient.addColorStop(0, '#17243e'); gradient.addColorStop(.52, '#5d2a66'); gradient.addColorStop(1, '#e36f55')
    context.fillStyle = gradient; context.fillRect(0, 0, canvas.width, canvas.height)
  } else {
    context.filter = `${filter()} blur(${blur}px)`; drawCover(context, source, canvas.width, canvas.height); context.filter = filter()
  }
}

function compose(results) {
  const source = results.image
  context.save(); context.clearRect(0, 0, canvas.width, canvas.height); context.filter = filter()
  if (state.settings.sceneOnly) paintBackground(source)
  else if (state.settings.background.type === 'original') drawCover(context, source, canvas.width, canvas.height)
  else {
    paintBackground(source)
    matteContext.clearRect(0, 0, matte.width, matte.height)
    drawCover(matteContext, results.segmentationMask, matte.width, matte.height)
    matteContext.globalCompositeOperation = 'source-in'; drawCover(matteContext, source, matte.width, matte.height)
    matteContext.globalCompositeOperation = 'source-over'; context.drawImage(matte, 0, 0)
  }
  context.restore()
  renderPrivacyFrame(results)
}

function renderPrivacyFrame(results) {
  const source = results.image
  privacyContext.save()
  if (state.settings.mirror) { privacyContext.translate(privacyCanvas.width, 0); privacyContext.scale(-1, 1) }
  privacyContext.filter = `blur(${Math.max(12, state.settings.blur)}px)`
  drawCover(privacyContext, source, privacyCanvas.width, privacyCanvas.height)
  privacyContext.filter = 'none'
  privacyMatteContext.clearRect(0, 0, privacyMatte.width, privacyMatte.height)
  drawCover(privacyMatteContext, results.segmentationMask, privacyMatte.width, privacyMatte.height)
  privacyMatteContext.globalCompositeOperation = 'source-in'
  drawCover(privacyMatteContext, source, privacyMatte.width, privacyMatte.height)
  privacyMatteContext.globalCompositeOperation = 'source-over'
  privacyContext.drawImage(privacyMatte, 0, 0)
  privacyContext.restore()
  outputStreams.privacy?.getVideoTracks()[0]?.requestFrame?.()
}

function publishPrivacyFrame() {
  if (privacyPublishBusy || !privacyCanvas.width || !privacyCanvas.height) return
  privacyPublishBusy = true
  privacyCanvas.toBlob(async (blob) => {
    try {
      if (blob) await fetch('/api/frame/privacy', { method: 'POST', body: blob, cache: 'no-store' })
    } catch (error) { console.error('Could not publish privacy frame', error) }
    finally { privacyPublishBusy = false }
  }, 'image/jpeg', .86)
}

function refreshPublishedOutput() {
  if (!publishCanvas.width || !publishCanvas.height) return
  publishContext.save()
  publishContext.clearRect(0, 0, publishCanvas.width, publishCanvas.height)
  if (state.settings.mirror) { publishContext.translate(publishCanvas.width, 0); publishContext.scale(-1, 1) }
  publishContext.drawImage(canvas, 0, 0)
  if (!state.settings.sceneOnly) publishContext.drawImage(renderer.domElement, 0, 0)
  publishContext.restore()
  outputStreams.full?.getVideoTracks()[0]?.requestFrame?.()
}

function publishFrame() {
  if (framePublishBusy || !canvas.width || !canvas.height) return
  framePublishBusy = true
  publishCanvas.toBlob(async (blob) => {
    try {
      if (blob) await fetch('/api/frame', { method: 'POST', body: blob, cache: 'no-store' })
    } catch (error) { console.error('Could not publish camera frame', error) }
    finally { framePublishBusy = false }
  }, 'image/jpeg', .86)
}

function waitForIce(peer) {
  if (peer.iceGatheringState === 'complete') return Promise.resolve()
  return new Promise((resolve) => {
    const changed = () => {
      if (peer.iceGatheringState === 'complete') { peer.removeEventListener('icegatheringstatechange', changed); resolve() }
    }
    peer.addEventListener('icegatheringstatechange', changed)
    setTimeout(resolve, 350)
  })
}

const outputStreams = {}
const outputPeers = new Set()

async function answerWebRTCOffer(offer) {
  const peer = new RTCPeerConnection({ iceServers: [] })
  outputPeers.add(peer)
  peer.addEventListener('connectionstatechange', () => {
    if (['closed', 'failed', 'disconnected'].includes(peer.connectionState)) { outputPeers.delete(peer); peer.close() }
  })
  const sourceCanvas = offer.mode === 'privacy' ? privacyCanvas : publishCanvas
  outputStreams[offer.mode] ||= sourceCanvas.captureStream(0)
  for (const track of outputStreams[offer.mode].getVideoTracks()) peer.addTrack(track, outputStreams[offer.mode])
  await peer.setRemoteDescription(offer.sdp)
  await peer.setLocalDescription(await peer.createAnswer())
  await waitForIce(peer)
  await fetch(`/api/webrtc/answers/${encodeURIComponent(offer.id)}`, {
    method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ sdp: peer.localDescription })
  })
}

async function serveWebRTC(producerId) {
  while (true) {
    try {
      const { offers } = await fetch(`/api/webrtc/offers?producer=${encodeURIComponent(producerId)}`, { cache: 'no-store' }).then((response) => response.json())
      await Promise.all(offers.map((offer) => answerWebRTCOffer(offer).catch((error) => console.error('WebRTC answer failed', error))))
    } catch (error) { console.error('WebRTC signaling failed', error) }
    await new Promise((resolve) => setTimeout(resolve, 50))
  }
}

function updateFace(results) {
  state.lastFace = results.multiFaceLandmarks?.[0] || null
}

function renderMask() {
  const points = state.lastFace
  maskGroup.visible = Boolean(points && !state.settings.sceneOnly && state.settings.mask.id !== 'none')
  if (points && maskGroup.visible) {
    const sourceWidth = video.videoWidth || canvas.width
    const sourceHeight = video.videoHeight || canvas.height
    const crop = coverGeometry(sourceWidth, sourceHeight, canvas.width, canvas.height)
    const mapPoint = (point) => ({
      x: crop.x + point.x * sourceWidth * crop.scale,
      y: crop.y + point.y * sourceHeight * crop.scale
    })
    const left = points[234], right = points[454], top = points[10], bottom = points[152]
    const leftEye = points[33], rightEye = points[263], nose = points[1]
    const mappedLeft = mapPoint(left), mappedRight = mapPoint(right)
    const mappedTop = mapPoint(top), mappedBottom = mapPoint(bottom)
    const mappedLeftEye = mapPoint(leftEye), mappedRightEye = mapPoint(rightEye), mappedNose = mapPoint(nose)
    const centerX = (mappedLeft.x + mappedRight.x) / 2
    const centerY = (mappedTop.y + mappedBottom.y) / 2
    const width = Math.hypot(mappedRight.x - mappedLeft.x, mappedRight.y - mappedLeft.y)
    const eyeMiddle = (mappedLeftEye.x + mappedRightEye.x) / 2
    maskGroup.position.set(centerX - canvas.width / 2, canvas.height / 2 - centerY, 0)
    maskGroup.rotation.set(0, ((mappedNose.x - eyeMiddle) / width) * 3.2, -Math.atan2(mappedRightEye.y - mappedLeftEye.y, mappedRightEye.x - mappedLeftEye.x))
    const scale = width * state.settings.maskScale
    maskGroup.scale.set(scale, scale, scale)
  }
  renderer.render(scene, camera3d)
  requestAnimationFrame(renderMask)
}

function save(patch) {
  state.settings = { ...state.settings, ...patch }
  localStorage.setItem('facemaskcam.settings', JSON.stringify(state.settings))
  applySettings()
}

function chooseBackground(item) {
  save({ background: item.url ? { type: 'image', name: item.name, url: item.url } : { type: item.id, name: item.name } })
}

function chooseMask(item) {
  const value = item.url ? { id: 'image', name: item.name, url: item.url } : { id: item.id, name: item.name }
  state.settings.mask = value; buildMask(value); save({ mask: value })
}

function card(item, selected, kind) {
  const button = document.createElement('button')
  button.type = 'button'; button.className = 'asset-card'; button.setAttribute('role', 'listitem'); button.setAttribute('aria-pressed', String(selected)); button.dataset.id = item.url || item.id
  button.innerHTML = item.url ? `<img src="${item.url}" alt=""><span>${item.name}</span>` : `<b class="art ${kind}-${item.id}">${item.art}</b><span>${item.name}</span>`
  button.addEventListener('click', () => kind === 'background' ? chooseBackground(item) : chooseMask(item))
  return button
}

function renderPickers() {
  if (outputOnly) return
  const bgGrid = document.querySelector('#background-grid'); bgGrid.replaceChildren()
  for (const [id, name, art] of BACKGROUNDS) bgGrid.append(card({ id, name, art }, state.settings.background.type === id, 'background'))
  for (const item of state.backgrounds) bgGrid.append(card(item, state.settings.background.url === item.url, 'background'))
  const maskGrid = document.querySelector('#mask-grid'); maskGrid.replaceChildren()
  for (const [id, name, art] of MASKS) maskGrid.append(card({ id, name, art }, state.settings.mask.id === id, 'mask'))
  for (const item of state.masks) maskGrid.append(card(item, state.settings.mask.url === item.url, 'mask'))
}

function applySettings() {
  const settings = state.settings
  stage.classList.toggle('mirror', settings.mirror); stage.classList.toggle('grain', settings.grain); stage.classList.toggle('vignette', settings.vignette)
  if (settings.background.url) { const image = new Image(); image.src = settings.background.url; state.backgroundImage = image } else state.backgroundImage = null
  if (!outputOnly) {
    for (const id of ['scene-only', 'mirror', 'low-light', 'vignette', 'grain']) document.querySelector(`#${id}`).checked = settings[id.replace(/-([a-z])/g, (_, letter) => letter.toUpperCase())]
    document.querySelector('#mask-scale').value = settings.maskScale; document.querySelector('#mask-scale-value').value = `${Math.round(settings.maskScale * 100)}%`
    document.querySelector('#blur').value = settings.blur; document.querySelector('#blur-value').value = `${settings.blur}px`
    document.querySelectorAll('#effect-grid button').forEach((button) => button.setAttribute('aria-pressed', String(button.dataset.effect === settings.effect)))
    renderPickers()
  }
}

async function refreshAssets() {
  const [backgrounds, masks] = await Promise.all(['backgrounds', 'masks'].map((kind) => fetch(`/api/assets/${kind}`).then((response) => response.json())))
  state.backgrounds = backgrounds.files; state.masks = masks.files
  if (!outputOnly) { document.querySelector('#background-directory').textContent = backgrounds.directory; document.querySelector('#mask-directory').textContent = masks.directory }
  renderPickers()
}

async function upload(kind, files) {
  for (const file of files) {
    const response = await fetch(`/api/assets/${kind}`, { method: 'POST', headers: { 'x-file-name': file.name }, body: file })
    if (!response.ok) throw new Error((await response.json()).error)
  }
  await refreshAssets()
}

function bindControls() {
  if (outputOnly) return
  document.querySelector('#effect-grid').replaceChildren(...Object.entries(EFFECTS).map(([id, [name, css]]) => {
    const button = document.createElement('button'); button.type = 'button'; button.textContent = name; button.dataset.effect = id; button.style.filter = css; button.addEventListener('click', () => save({ effect: id })); return button
  }))
  for (const id of ['scene-only', 'mirror', 'low-light', 'vignette', 'grain']) document.querySelector(`#${id}`).addEventListener('change', (event) => save({ [id.replace(/-([a-z])/g, (_, letter) => letter.toUpperCase())]: event.target.checked }))
  document.querySelector('#mask-scale').addEventListener('input', (event) => save({ maskScale: Number(event.target.value) }))
  document.querySelector('#blur').addEventListener('input', (event) => save({ blur: Number(event.target.value) }))
  document.querySelector('#background-upload').addEventListener('change', (event) => upload('backgrounds', event.target.files).catch((error) => alert(error.message)))
  document.querySelector('#mask-upload').addEventListener('change', (event) => upload('masks', event.target.files).catch((error) => alert(error.message)))
}

async function start() {
  bindControls(); await refreshAssets(); buildMask(state.settings.mask); applySettings(); resize(); renderMask()
  if (outputOnly) { watchPublishedOutput(); return }
  const producerId = crypto.randomUUID()
  await fetch('/api/producer', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ id: producerId }) })
  serveWebRTC(producerId)
  try {
    video.srcObject = await navigator.mediaDevices.getUserMedia({ video: { width: { ideal: 640 }, height: { ideal: 360 }, frameRate: { ideal: 30 } }, audio: false })
    await video.play()
    const segmentation = new window.SelfieSegmentation({ locateFile: (file) => `/runtime/selfie/${file}` })
    segmentation.setOptions({ modelSelection: 1, selfieMode: false }); segmentation.onResults(compose)
    const face = new window.FaceMesh({ locateFile: (file) => `/runtime/face/${file}` })
    face.setOptions({ maxNumFaces: 1, refineLandmarks: true, minDetectionConfidence: .55, minTrackingConfidence: .55 }); face.onResults(updateFace)
    let segmentationBusy = false, faceBusy = false, faceFrame = 0
    const analyze = () => {
      if (!segmentationBusy) { segmentationBusy = true; segmentation.send({ image: video }).finally(() => { segmentationBusy = false }) }
      if (!faceBusy && faceFrame++ % 2 === 0) { faceBusy = true; face.send({ image: video }).finally(() => { faceBusy = false }) }
      requestAnimationFrame(analyze)
    }
    status.textContent = 'Live'; analyze()
    setInterval(refreshPublishedOutput, 33)
    setInterval(() => { publishFrame(); publishPrivacyFrame() }, 50)
  } catch (error) {
    console.error(error); status.textContent = `Camera unavailable: ${error.message}`; status.parentElement.classList.add('error')
  }
}

window.addEventListener('storage', (event) => {
  if (event.key !== 'facemaskcam.settings' || !event.newValue) return
  try {
    state.settings = { ...DEFAULTS, ...JSON.parse(event.newValue) }
    buildMask(state.settings.mask)
    applySettings()
  } catch (error) { console.error('Could not sync settings', error) }
})

start()
