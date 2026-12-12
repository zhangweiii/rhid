import { byId, notify } from './bridge.js'

const { invoke } = window.__TAURI__.core
const check = byId('check')
const update = byId('update')
let checking = false
let latest = null
let timer
let automatic = false
let retryAt = 0
let desktopState = null
let grantingUsb = false

function applyDesktopStatus(status) {
  desktopState = status
  const section = byId('linuxSection')
  if (!status?.supported) {
    section.hidden = true
    return
  }
  section.hidden = false
  byId('manualUsbCmd').textContent = status.manual_usb_command || ''
  byId('desktopNote').textContent = status.installed
    ? '已安装到 ~/.local/bin/rhid 与应用启动器'
    : '将当前单文件安装到应用启动器与 ~/.local/bin'
  byId('toggleDesktop').textContent = status.installed ? '移除启动器' : '添加到启动器'
  byId('usbRuleNote').textContent = status.usb_rule
    ? '已配置 udev 访问规则（插拔与重启永久生效）'
    : '配置一次性 udev 规则以允许访问 XIAO ESP32S3'
  byId('setupUsbRule').textContent = status.usb_rule ? '重新授权' : '授权 USB'
}

export async function refreshDesktopStatus(known) {
  if (known) {
    applyDesktopStatus(known)
    return known
  }
  try {
    const status = await invoke('desktop_status')
    applyDesktopStatus(status)
    return status
  } catch {
    return null
  }
}

export async function requestUsbPermission() {
  if (grantingUsb) return null
  grantingUsb = true
  try {
    const result = await invoke('grant_usb_permission')
    if (result?.status) applyDesktopStatus(result.status)
    return result
  } finally {
    grantingUsb = false
  }
}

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
byId('toggleDesktop').onclick = async () => {
  if (!desktopState?.supported) return
  const button = byId('toggleDesktop')
  const note = byId('linuxActionNote')
  const run = async (command, doneText) => {
    button.disabled = true
    note.hidden = false
    note.textContent = '正在处理…'
    try {
      const status = await invoke(command)
      applyDesktopStatus(status)
      note.textContent = doneText
    } catch (error) {
      note.textContent = '操作失败：' + String(error)
    } finally {
      button.disabled = false
    }
  }
  if (desktopState.installed) {
    confirmAction(
      '移除桌面启动器？',
      '将移除 ~/.local/bin/rhid、应用图标与启动器入口。用户配置文件会保留。',
      '确认移除',
      () => run('uninstall_desktop', '已移除应用启动器与 ~/.local/bin/rhid')
    )
  } else {
    await run('install_desktop', '已添加到应用启动器，可直接搜索 RHID 打开')
  }
}
byId('setupUsbRule').onclick = async () => {
  const button = byId('setupUsbRule')
  const note = byId('linuxActionNote')
  button.disabled = true
  note.hidden = false
  note.textContent = '正在等待系统管理员认证…'
  try {
    const result = await requestUsbPermission()
    if (result) note.textContent = result.message
  } catch (error) {
    note.textContent = '授权失败：' + String(error)
  } finally {
    button.disabled = false
  }
}
refreshDesktopStatus()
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
