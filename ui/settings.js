import { byId, notify } from './bridge.js'

const { invoke } = window.__TAURI__.core
const check = byId('check')
const update = byId('update')
let checking = false
let latest = null
let timer
let automatic = false
let retryAt = 0

async function checkRelease() {
  if (checking) return
  checking = true
  check.disabled = true
  byId('releaseNote').textContent = '正在查询 GitHub…'
  try {
    latest = await invoke('check_update')
    retryAt = 0
    localStorage.setItem('lastCheck', Date.now())
    byId('releaseNote').textContent = latest ? '可下载新版本 v' + latest : '没有可用的正式版更新'
    update.hidden = !latest
    update.textContent = latest ? '新版本 v' + latest : ''
    check.textContent = latest ? '打开发行页' : '检查更新'
  } catch {
    retryAt = Date.now() + 15 * 60 * 1000
    byId('releaseNote').textContent = '无法检查更新，请稍后重试。'
  } finally {
    checking = false
    check.disabled = false
    scheduleCheck(automatic)
  }
}

export function scheduleCheck(enabled) {
  clearTimeout(timer)
  automatic = enabled
  if (!enabled || checking || latest) return
  const elapsed = Math.max(0, Date.now() - Number(localStorage.getItem('lastCheck')))
  timer = setTimeout(checkRelease, Math.max(0, retryAt ? retryAt - Date.now() : 86400000 - elapsed))
}

function download() {
  invoke('open_release').catch(error => notify(String(error)))
}
check.onclick = () => latest ? download() : checkRelease()
update.onclick = download
byId('quit').onclick = () => invoke('quit')
function open(id, save) {
  const dialog = byId(id)
  dialog.returnValue = ''
  dialog.onclose = () => {
    if (dialog.returnValue === 'ok') save()
  }
  dialog.showModal()
}

export function configure(session, address, label, options) {
  byId('deviceName').textContent = label
  byId('address').textContent = address.toUpperCase()
  byId('alias').value = options?.alias || ''
  const mode = byId('wake')
  mode.value = options?.wake || 'off'
  mode.onchange = () => { byId('interval').hidden = mode.value === 'off' }
  mode.onchange()
  byId('seconds').value = String(options?.seconds || 60)
  const dialog = byId('device')
  const error = byId('deviceError')
  const form = dialog.querySelector('form')
  error.hidden = true
  form.querySelector('[value="ok"]').disabled = false
  const save = async event => {
    if (event.submitter?.value !== 'ok') return
    event.preventDefault()
    const submit = event.submitter
    if (submit.disabled) return
    submit.disabled = true
    const options = {
      alias: byId('alias').value.trim(),
      wake: mode.value,
      seconds: Number(byId('seconds').value)
    }
    try {
      await invoke('dispatch', { action: { type: 'configure', session, address, options } })
      if (form.onsubmit === save) dialog.close()
    } catch (reason) {
      if (form.onsubmit !== save) return
      error.textContent = String(reason)
      error.hidden = false
    } finally {
      if (form.onsubmit === save) submit.disabled = false
    }
  }
  form.onsubmit = save
  dialog.showModal()
}

export function confirmAction(title, text, button, action) {
  byId('question').textContent = title
  byId('description').textContent = text
  byId('proceed').textContent = button
  open('confirm', action)
}
