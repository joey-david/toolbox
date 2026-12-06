const stateKey = `site:${location.origin}`

function expose(settings) {
  document.documentElement.dataset.facemaskcam = JSON.stringify({
    enabled: settings[stateKey] === true,
    privacyOnly: settings.privacyOnly !== false
  })
}

chrome.storage.local.get([stateKey, 'privacyOnly']).then(expose)
chrome.storage.onChanged.addListener(() => chrome.storage.local.get([stateKey, 'privacyOnly']).then(expose))
