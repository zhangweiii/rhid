import { settings, labelFor, chordOf, recordingState } from './shortcuts.js'
import { byId, notify, send, subscribe } from './bridge.js'
import { configure, confirmAction, refreshDesktopStatus, requestUsbPermission, scheduleCheck } from './settings.js'

const ports = byId('ports')
const devices = byId('devices')
const install = byId('install')
const capabilities = ['正在连接', '键盘', '鼠标', '键盘和鼠标']
let current
let prefixPending = null
let starting = false

async function start(peer) {
  if (!peer?.mask || starting || current.pending || current.installing || current.board?.target ||
      current.choosing || prefixPending) return
  starting = true
  try {
    await send('start', { session: current.board.session, token: peer.token })
  } finally {
    starting = false
  }
}

async function finishPick(slot) {
  if (!current.board?.ready || starting) return
  const { session, peers } = current.board
  const peer = peers.find(p => p.slot === slot && p.mask)
  starting = true
  try {
    await prefixPending
    await send('pick', { session, slot, token: peer?.token ?? null })
  } finally {
    starting = false
  }
}

function row(node, peer, board) {
  const { slot, token, address, mask, name } = peer
  const options = current.preferences.devices[address]
  const active = !!token && board.target === token
  const label = options?.alias || name || (slot ? '蓝牙设备 ' + slot : '已配对设备')
  node.classList.toggle('active', active)
  node.classList.toggle('offline', !slot)
  node.querySelector('.slot').textContent = slot || '–'
  node.querySelector('strong').textContent = label
  const info = [slot ? capabilities[mask] : '未连接', address.toUpperCase()]
  if (options && options.wake !== 'off') {
    const required = options.wake === 'mouse' ? 2 : 1
    info.push(mask & required && !active ? '防休眠' : '防休眠已暂停')
  }
  node.querySelector('small').textContent = info.join(' · ')
  const control = node.querySelector('.control')
  control.hidden = !mask
  control.disabled = (!!board.target || current.pending) && !active
  control.textContent = active ? (board.capturing ? '停止控制' : '取消连接') : '开始控制'
  control.onclick = () => active ? send('stop') : start(peer)
  const menu = node.querySelector('details')
  menu.onclick = event => { if (event.target.closest('button')) menu.open = false }
  node.querySelector('.configure').onclick = () => configure(board.session, address, label, options)
  const disconnect = node.querySelector('.disconnect')
  disconnect.hidden = !slot
  disconnect.onclick = () => send('disconnect', { session: board.session, token })
  const unpair = node.querySelector('.unpair')
  unpair.hidden = !board.bonds.includes(address)
  unpair.onclick = () => confirmAction('删除配对？',
    '将从桥接板删除「' + label + '」的配对记录。如需再次连接，请先在设备上忽略 XIAO RHID。',
    '删除配对', () => {
      send('unpair', { session: board.session, address })
    })
}

function renderDevices(board) {
  const rows = new Map(Array.from(devices.children, node => [node.dataset.address, node]))
  const peers = board ? [...board.peers] : []
  for (const address of board?.bonds || []) {
    if (!peers.some(peer => peer.address === address)) peers.push({ address })
  }
  const focused = document.activeElement
  for (const [index, peer] of peers.entries()) {
    const node = rows.get(peer.address) || byId('peer').content.firstElementChild.cloneNode(true)
    rows.delete(peer.address)
    node.dataset.address = peer.address
    row(node, peer, board)
    if (devices.children[index] !== node) devices.insertBefore(node, devices.children[index] || null)
  }
  for (const unused of rows.values()) unused.remove()
  if (devices.contains(focused) && document.activeElement !== focused) focused.focus({ preventScroll: true })
}

function render(state) {
  recordingState(state.recording)
  if (current?.board?.session !== state.board?.session) {
    devices.replaceChildren()
    for (const id of ['confirm', 'device']) {
      if (byId(id).open) byId(id).close('cancel')
    }
  }
  current = state
  const retry = byId('reconnect')
  const denied = state.permission_denied
  retry.hidden = !state.offline && !state.board?.dormant && !denied
  retry.disabled = state.installing
  retry.textContent = state.offline ? '重新连接' : '重新检测'
  const { board, firmware, installing, preferences, install_note } = state
  const { selected, shortcuts } = preferences
  const ready = board?.ready
  const busy = installing || state.pending || state.choosing || !!board?.target
  byId('exitKey').textContent = labelFor(shortcuts.exit)
  byId('settings').disabled = busy || state.offline
  const conn = byId('connection')
  conn.textContent = installing ? '安装中' : denied ? '需要 USB 权限' : board?.dormant ? '固件未识别' : ready ? 'USB 已连接' : board ? '正在连接' : 'USB 未连接'
  conn.classList.toggle('online', !!ready)
  conn.classList.toggle('warning', !!denied && !installing)
  byId('firmware').textContent = board ? [board.path, board.revision && '固件 v' + board.revision].filter(Boolean).join('  ·  ') : ''
  byId('progress').hidden = !install_note
  byId('progress').textContent = install_note
  install.hidden = !firmware || !board || installing || (!board.ready && !board.dormant) ||
    (board.revision != null && board.revision >= firmware.revision)
  install.disabled = busy || !!state.error
  if (!install.hidden) {
    install.textContent = (board?.revision ? '升级至 v' : '安装固件 v') + firmware.revision
    install.onclick = () => confirmAction('写入 XIAO ESP32S3？',
      '请确认 ' + firmware.path + ' 是 Seeed Studio XIAO ESP32S3。安装固件 v' + firmware.revision +
      ' 会覆盖引导程序、分区表和应用，操作期间请勿拔线。', '确认写入', () => send('install', { session: board.session, target: firmware }))
  }
  ports.replaceChildren(new Option('自动选择', ''))
  for (const path of state.ports) ports.add(new Option(path, path))
  if (selected && !state.ports.includes(selected)) ports.add(new Option(selected + '（离线）', selected))
  ports.value = selected || ''
  ports.disabled = busy || state.offline
  const full = board?.bonds.length === 4 ? '配对已满。添加新设备前，请先删除一个配对。' : ''
  notify(state.choosing ? '按 1–4 选择设备，按 Esc 取消' :
    [state.error, state.settings_error, board?.notice, full].filter(Boolean).join(' · '))
  renderDevices(ready && !installing ? board : null)
  byId('empty').hidden = devices.childElementCount > 0
  const [title, hint] = installing ? ['正在安装固件', '写入后将自动核对板上的版本。']
    : denied ? ['需要 USB 桥接板访问权限', '已检测到桥接板（' + denied + '），但 Linux 默认限制普通用户访问 USB 串口。完成一次性授权后，插拔与重启均永久生效。']
    : ready ? ['等待蓝牙设备', '在目标设备的蓝牙设置里连接 XIAO RHID。']
    : board?.dormant ? ['未识别到 RHID 固件', '检测已停止，请按上方提示检查桥接板。']
    : board ? ['等待固件响应', '请确认桥接板已烧录 RHID 固件。']
    : selected ? ['等待所选串口', '请重新连接桥接板或切换到自动选择。']
    : state.ports.length > 1 ? ['选择桥接板', '请在右上角选择 USB 串口。']
    : ['连接 USB 桥接板', '用数据线连接 XIAO ESP32S3。']
  byId('title').textContent = title
  byId('hint').textContent = hint
  const permissionBox = byId('permissionBox')
  permissionBox.hidden = !denied || installing
  if (!denied) {
    byId('grantStatus').hidden = true
    byId('manualUsb').hidden = true
  }
  scheduleCheck(preferences.check_updates && !busy)
}

byId('grantUsb').onclick = async () => {
  const button = byId('grantUsb')
  const status = byId('grantStatus')
  button.disabled = true
  button.textContent = '正在等待系统认证…'
  status.hidden = true
  try {
    const result = await requestUsbPermission()
    if (!result) return
    status.textContent = result.message
    status.hidden = false
    if (result.needs_manual) {
      await refreshDesktopStatus()
      byId('manualUsb').hidden = false
    }
  } catch (error) {
    status.textContent = '授权失败：' + String(error)
    status.hidden = false
    byId('manualUsb').hidden = false
  } finally {
    button.disabled = false
    button.textContent = '授权访问 USB 桥接板'
  }
}
byId('toggleManualUsb').onclick = async () => {
  const box = byId('manualUsb')
  if (box.hidden) await refreshDesktopStatus()
  box.hidden = !box.hidden
}
byId('copyUsbCmd').onclick = async () => {
  const button = byId('copyUsbCmd')
  const text = byId('manualUsbCmd').textContent
  if (!text) return
  try {
    await navigator.clipboard.writeText(text)
    button.textContent = '已复制'
    setTimeout(() => { button.textContent = '复制命令' }, 1800)
  } catch {
    const status = byId('grantStatus')
    status.textContent = '无法自动复制，请手动选中上方命令复制。'
    status.hidden = false
  }
}

byId('reconnect').onclick = async () => {
  const button = byId('reconnect')
  button.disabled = true
  try {
    if (current.offline) await window.__TAURI__.core.invoke('reconnect')
    else await send('rescan')
  } catch (error) {
    notify(String(error))
  } finally {
    button.disabled = false
  }
}
byId('settings').onclick = () => { if (current) settings(current.preferences) }
ports.onchange = async () => {
  const path = ports.value || null
  // Show only a confirmed selection. A rejected request need not produce a snapshot.
  ports.value = current.preferences.selected || ''
  ports.disabled = true
  await send('select', { path })
  ports.value = current.preferences.selected || ''
  ports.disabled = current.offline || current.installing || current.pending || current.choosing || !!current.board?.target
}
document.addEventListener('click', event => {
  for (const menu of document.querySelectorAll('details[open]')) {
    if (!menu.contains(event.target)) menu.open = false
  }
})
document.addEventListener('keydown', event => {
  if (event.repeat || event.isComposing || document.querySelector('dialog[open]') ||
      !current || current.installing || current.pending || current.board?.target || starting) return
  const { panel, prefix } = current.preferences.shortcuts
  const chord = chordOf(event)
  if (!chord) return
  if (prefixPending || current.choosing) {
    // The WebView may still have focus while the foreground picker opens.
    // Complete only that picker, never initiate an independent control request.
    const parts = chord.split('+')
    const code = parts.pop()
    event.preventDefault()
    const valid = /^(Digit|Numpad)[1-4]$/.test(code) && parts.every(mod => prefix?.split('+').includes(mod))
    finishPick(valid ? Number(code.at(-1)) : null)
    return
  }
  if (chord === panel) {
    event.preventDefault()
    ports.blur()
    return
  }
  if (!current.board?.ready) return
  if (chord === prefix) {
    event.preventDefault()
    prefixPending = send('prefix').finally(() => { prefixPending = null })
  } else if (event.target !== ports && /^(Digit|Numpad)[1-4]$/.test(chord)) {
    event.preventDefault()
    start(current.board.peers.find(p => p.slot === Number(chord.at(-1))))
  }
})
subscribe(render)
