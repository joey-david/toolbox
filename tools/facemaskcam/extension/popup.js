const enabled = document.querySelector('#enabled')
const privacy = document.querySelector('#privacy')
const site = document.querySelector('#site')
const status = document.querySelector('#status')
let key
let match

function scriptIds(origin) {
  let hash = 2166136261
  for (const character of origin) hash = Math.imul(hash ^ character.charCodeAt(0), 16777619)
  const suffix = (hash >>> 0).toString(36)
  return [`facemaskcam-main-${suffix}`, `facemaskcam-bridge-${suffix}`]
}

async function setSiteEnabled(origin, value) {
  const ids = scriptIds(origin)
  if (!value) {
    await chrome.storage.local.set({ [key]: false })
    const registered = await chrome.scripting.getRegisteredContentScripts({ ids })
    if (registered.length) await chrome.scripting.unregisterContentScripts({ ids: registered.map(({ id }) => id) })
    await chrome.permissions.remove({ origins: [match] })
    return
  }
  const granted = await chrome.permissions.request({ origins: [match] })
  if (!granted) { enabled.checked = false; return }
  const registered = await chrome.scripting.getRegisteredContentScripts({ ids })
  if (registered.length) await chrome.scripting.unregisterContentScripts({ ids: registered.map(({ id }) => id) })
  await chrome.scripting.registerContentScripts([
    { id: ids[0], matches: [match], js: ['injector.js'], runAt: 'document_start', allFrames: true, matchOriginAsFallback: true, world: 'MAIN', persistAcrossSessions: true },
    { id: ids[1], matches: [match], js: ['bridge.js'], runAt: 'document_start', allFrames: true, matchOriginAsFallback: true, world: 'ISOLATED', persistAcrossSessions: true }
  ])
  await chrome.storage.local.set({ [key]: true })
}

async function start() {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true })
  const origin = tab?.url ? new URL(tab.url).origin : null
  key = origin && origin.startsWith('http') ? `site:${origin}` : null
  match = key ? `${origin}/*` : null
  site.textContent = key ? origin : 'This page cannot use camera injection'
  enabled.disabled = !key
  const values = await chrome.storage.local.get(key ? [key, 'privacyOnly'] : ['privacyOnly'])
  enabled.checked = key ? values[key] === true : false
  privacy.checked = values.privacyOnly !== false
  try {
    const health = await fetch('http://127.0.0.1:4173/api/health', { cache: 'no-store' }).then((response) => response.json())
    status.textContent = health.hasPrivacyFrame ? 'Studio is live' : 'Open controls and allow the camera'
  } catch { status.textContent = 'FaceMaskCam server is not running' }
}

enabled.addEventListener('change', () => key && setSiteEnabled(new URL(key.slice(5)).origin, enabled.checked).catch((error) => {
  enabled.checked = !enabled.checked
  status.textContent = error.message
}))
privacy.addEventListener('change', () => chrome.storage.local.set({ privacyOnly: privacy.checked }))
document.querySelector('#open').addEventListener('click', async () => {
  const [studio] = await chrome.tabs.query({ url: 'http://127.0.0.1:4173/*' })
  await chrome.windows.create({
    ...(studio ? { tabId: studio.id } : { url: 'http://127.0.0.1:4173' }),
    type: 'popup',
    width: 1120,
    height: 820
  })
})
start()
