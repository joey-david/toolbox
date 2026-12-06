(() => {
  const mediaDevices = navigator.mediaDevices
  if (!mediaDevices?.getUserMedia || mediaDevices.getUserMedia.__faceMaskCam) return
  const nativeGetUserMedia = mediaDevices.getUserMedia.bind(mediaDevices)
  const activeOutputs = []

  function settings() {
    try { return JSON.parse(document.documentElement.dataset.facemaskcam || '{}') }
    catch { return {} }
  }

  async function currentSettings() {
    for (let attempt = 0; attempt < 20 && !document.documentElement.dataset.facemaskcam; attempt += 1) {
      await new Promise((resolve) => setTimeout(resolve, 10))
    }
    return settings()
  }

  async function jpegOutputTrack() {
    const canvas = document.createElement('canvas')
    canvas.width = 1280
    canvas.height = 720
    const context = canvas.getContext('2d', { alpha: false })
    context.fillStyle = '#000'
    context.fillRect(0, 0, canvas.width, canvas.height)
    const stream = canvas.captureStream(30)
    let stopped = false

    stream.getVideoTracks()[0].addEventListener('ended', () => { stopped = true })
    const pump = async () => {
      while (!stopped) {
        try {
          const mode = settings().privacyOnly !== false ? 'privacy' : 'full'
          const endpoint = mode === 'privacy' ? '/api/frame/privacy' : '/api/frame'
          const response = await fetch(`http://127.0.0.1:4173${endpoint}?t=${Date.now()}`, { cache: 'no-store' })
          if (response.ok) {
            const bitmap = await createImageBitmap(await response.blob())
            context.drawImage(bitmap, 0, 0, canvas.width, canvas.height)
            bitmap.close()
          }
        } catch {}
        await new Promise((resolve) => setTimeout(resolve, 50))
      }
    }
    pump()
    activeOutputs.push({ canvas, stream })
    return stream.getVideoTracks()[0]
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

  async function webRTCOutputTrack(mode) {
    const id = crypto.randomUUID()
    const peer = new RTCPeerConnection({ iceServers: [] })
    peer.addTransceiver('video', { direction: 'recvonly' })
    const trackPromise = new Promise((resolve, reject) => {
      const timeout = setTimeout(() => reject(new Error('FaceMaskCam WebRTC timed out')), 8_000)
      peer.addEventListener('track', (event) => { clearTimeout(timeout); resolve(event.track) }, { once: true })
    })
    await peer.setLocalDescription(await peer.createOffer())
    await waitForIce(peer)
    await fetch('http://127.0.0.1:4173/api/webrtc/offers', {
      method: 'POST', headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ id, mode, sdp: peer.localDescription })
    })
    let answer
    for (let attempt = 0; attempt < 100 && !answer; attempt += 1) {
      const response = await fetch(`http://127.0.0.1:4173/api/webrtc/answers/${id}`, { cache: 'no-store' })
      if (response.ok) answer = (await response.json()).answer
      if (!answer) await new Promise((resolve) => setTimeout(resolve, 25))
    }
    if (!answer) throw new Error('FaceMaskCam did not answer')
    await peer.setRemoteDescription(answer)
    const track = await trackPromise
    track.addEventListener('ended', () => peer.close(), { once: true })
    fetch(`http://127.0.0.1:4173/api/webrtc/answers/${id}`, { method: 'DELETE' }).catch(() => {})
    activeOutputs.push({ peer })
    return track
  }

  const replacement = async function getUserMedia(constraints = {}) {
    const current = await currentSettings()
    if (!current.enabled || !constraints.video) return nativeGetUserMedia(constraints)
    const mode = current.privacyOnly !== false ? 'privacy' : 'full'
    const videoTrack = await jpegOutputTrack()
    const tracks = [videoTrack]
    if (constraints.audio) {
      const microphone = await nativeGetUserMedia({ audio: constraints.audio, video: false })
      tracks.push(...microphone.getAudioTracks())
    }
    return new MediaStream(tracks)
  }
  replacement.__faceMaskCam = true
  Object.defineProperty(mediaDevices, 'getUserMedia', { configurable: true, writable: true, value: replacement })
})()
