const { invoke, Channel } = window.__TAURI__.core
export const byId = id => document.getElementById(id)

export function notify(text) {
  byId('notice').hidden = !text
  byId('notice').textContent = text || ''
}

export function send(type, data = {}) {
  return invoke('dispatch', { action: { type, ...data } }).catch(error => notify(String(error)))
}

export function subscribe(render) {
  const panel = new Channel()
  panel.onmessage = render
  invoke('subscribe', { panel }).catch(error => notify(String(error)))
}
