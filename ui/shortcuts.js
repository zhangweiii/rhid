import { byId, notify, send } from './bridge.js'
import { refreshDesktopStatus } from './settings.js'

const { invoke, Channel } = window.__TAURI__.core
const preferences = byId('preferences')
const editor = byId('editor')
const mainKey = byId('mainKey')
const record = byId('record')
const grab = byId('grab')
const mods = ['Ctrl', 'Shift', 'Alt', 'Super']
const names = {
  ArrowLeft: '←', ArrowRight: '→', ArrowUp: '↑', ArrowDown: '↓', Space: '空格',
  Escape: 'Esc', Backspace: '退格', Minus: '-', Equal: '=', Semicolon: ';',
  BracketLeft: '[', BracketRight: ']', Comma: ',', Period: '.', Slash: '/',
  Backquote: '`', Quote: "'", Backslash: '\\'
}
let draft
let recording = null
let wayland = false
let keyCodes = []
let platform

export function labelFor(text) {
  return text?.split('+').map(s => names[s] || s.replace(/^(Key|Digit)/, '')).join(' + ') || '未设置'
}

// WebKitGTK can deliver the Super key without setting metaKey on the following keypress.
const superKeys = new Set()
document.addEventListener('keydown', event => {
  if (['Meta', 'Super', 'OS'].includes(event.key) || /^Meta(Left|Right)$/.test(event.code)) {
    superKeys.add(event.code)
  }
})
document.addEventListener('keyup', event => superKeys.delete(event.code))
window.addEventListener('blur', () => superKeys.clear())

export function chordOf(event) {
  const code = event.code
  if (!keyCodes.includes(code)) return null
  const flags = [event.ctrlKey, event.shiftKey, event.altKey,
    event.metaKey || event.getModifierState('Super') || superKeys.size > 0]
  return [...mods.filter((_, i) => flags[i]), code].join('+')
}

function button(text, click) {
  const node = document.createElement('button')
  node.type = 'button'
  node.textContent = text
  node.onclick = click
  return node
}

const listener = new Channel()
listener.onmessage = status => { byId('shortcut').textContent = status }
const ready = invoke('about', { listener }).then(info => {
  platform = info.platform
  wayland = info.wayland
  if (wayland) byId('recordHint').textContent = '等提示后按键，松开即完成。也可直接在下方选键。'

  if (!wayland) {
    byId('recordHint').textContent = '只能录制系统交给窗口的按键。系统保留的组合请直接在下方选择。'
  }
  names.Super = platform === 'macos' ? '⌘' : platform === 'windows' ? 'Win' : 'Super'
  if (platform === 'macos') {
    names.Alt = '⌥'
    grab.disabled = true
    byId('grabRow').hidden = true
    byId('grabRuleHint').hidden = true
    byId('grabHint').textContent = 'RHID 只转发 macOS 交给控制窗口的按键。系统保留的快捷键可改用其他按键发送，例如用 F9 发送 ⌘ + Tab。'
  }
  keyCodes = info.keys.filter(Boolean)
  for (const key of keyCodes) mainKey.add(new Option(labelFor(key), key))
  for (const mod of mods) {
    const node = button(labelFor(mod), () => {
      node.setAttribute('aria-pressed', node.getAttribute('aria-pressed') !== 'true')
    })
    node.dataset.mod = mod
    byId('modifiers').append(node)
  }
  byId('version').textContent = 'RHID ' + info.version
  byId('globalRow').hidden = !info.wayland
  if (info.hyprland) byId('globalLabel').textContent = '在 Hyprland 临时启用全局快捷键'
})
ready.catch(error => notify(String(error)))

function finishRecording(message = '') {
  if (recording) {
    if (wayland) invoke('release_editor').catch(error => notify(String(error)))
    else send('reset_recording')
  }
  recording = null
  record.textContent = '开始录制'
  record.setAttribute('aria-pressed', 'false')
  byId('recordError').textContent = message
}

export function recordingState(result) {
  if (!wayland) updateRecorder(result)
}

function updateRecorder(result) {
  if (!recording || !editor.open) return
  switch (result.state) {
    case 'preparing':
      record.textContent = '正在等待桌面授权…'
      break
    case 'listening':
      recording.ready = true
      record.textContent = '请按快捷键，松开后完成 · 点击取消'
      break
    case 'recorded':
      fill(result.value)
      finishRecording()
      editor.querySelector('.primary').focus()
      break
    case 'failed':
      finishRecording(result.value)
      break
    case 'idle':
      finishRecording()
  }
}

function fill(chord) {
  const parts = chord?.split('+') || []
  mainKey.value = parts.pop() || ''
  for (const node of byId('modifiers').children) {
    node.setAttribute('aria-pressed', parts.includes(node.dataset.mod))
  }
}

function edit(title, value, save, clearable = false) {
  byId('editorTitle').textContent = title
  byId('clearKey').hidden = !clearable
  fill(value)
  finishRecording()
  editor.returnValue = ''
  editor.onclose = () => {
    finishRecording()
    if (editor.returnValue === 'clear') save(null)
    if (editor.returnValue === 'ok') {
      const active = Array.from(byId('modifiers').querySelectorAll('[aria-pressed=true]'), n => n.dataset.mod)
      save([...active, mainKey.value].join('+'))
    }
  }
  editor.showModal()
  record.focus()
  if (wayland) startRecording()
}

async function startRecording() {
  const session = { ready: false, held: new Set(), chord: null }
  recording = session
  record.setAttribute('aria-pressed', 'true')
  record.textContent = '正在等待桌面授权…'
  byId('recordError').textContent = ''
  try {
    if (wayland) {
      const listener = new Channel()
      listener.onmessage = result => {
        if (recording === session) updateRecorder(result)
      }
      await invoke('protect_editor', { listener })
    } else {
      await invoke('dispatch', { action: { type: 'record' } })
    }
  } catch (error) {
    if (recording === session) finishRecording(String(error))
  }
}

record.onclick = () => recording ? finishRecording() : startRecording()
editor.addEventListener('pointerdown', event => {
  if (wayland && recording && event.target !== record) finishRecording()
})
window.addEventListener('blur', () => {
  if (wayland && recording) finishRecording()
})

// On Wayland this editor is the exact surface protected by the compositor.
// Ignore key events until the native inhibitor has reported active.
editor.onkeydown = event => {
  if (!wayland || !recording) return
  event.preventDefault()
  if (!recording.ready || event.repeat) return
  const modifier = /^(Control|Alt|Shift|Meta|OS|Super)(Left|Right)$/.test(event.code)
  const chord = chordOf(event)
  if (!modifier && !chord) {
    byId('recordError').textContent = '不支持这个主键，请换一个键或手动选择。'
    return
  }
  recording.held.add(event.code)
  if (chord && !recording.chord) {
    byId('recordError').textContent = ''
    recording.chord = chord
  }
}
editor.onkeyup = event => {
  if (!wayland || !recording?.ready) return
  event.preventDefault()
  recording.held.delete(event.code)
  if (recording.chord && recording.held.size === 0) {
    updateRecorder({ state: 'recorded', value: recording.chord })
  }
}

editor.querySelector('form').onsubmit = event => {
  if (event.submitter?.value === 'ok' && !mainKey.value) {
    event.preventDefault()
    byId('recordError').textContent = '请选择主键'
  }
}

function renderBindings() {
  function binding(name, value, change, clearable = true) {
    const row = document.createElement('div')
    row.className = 'binding'
    row.append(name, button(labelFor(value), () => edit(name, value, chord => {
      change(chord)
      renderBindings()
    }, clearable)))
    return row
  }
  byId('bindings').replaceChildren(
    binding('返回本机', draft.exit, value => { draft.exit = value }, false),
    binding('打开设备列表', draft.panel, value => { draft.panel = value }),
    binding('切换设备前缀', draft.prefix, value => { draft.prefix = value })
  )
  const prefix = draft.prefix
  const hint = byId('prefixHint')
  hint.classList.remove('warning')
  hint.textContent = prefix
    ? '按 ' + labelFor(draft.prefix) + '，2 秒内按 1–4 选择设备。Esc 取消。'
    : '未设置切换前缀。仍可在设备列表按 1–4 选择设备。'
  if (prefix && wayland) {
    invoke('prefix_warning', { prefix }).then(message => {
      if (message && draft.prefix === prefix) {
        hint.classList.add('warning')
        hint.textContent = message
      }
    }).catch(error => notify(String(error)))
  }
}

function requestGrab(rule) {
  if (!grab.disabled && rule.enabled && rule.input === rule.output) grab.checked = true
}

function addRule(input) {
  const rule = { input, output: input, enabled: true }
  draft.rules.push(rule)
  requestGrab(rule)
  renderRules()
}

function renderRules() {
  const presets = ['Ctrl+ArrowLeft', 'Ctrl+ArrowRight', platform === 'macos' ? 'Super+Tab' : 'Alt+Tab', 'Super+Space']
  byId('presets').replaceChildren(...presets.filter(key => !draft.rules.some(rule => rule.input === key))
    .map(key => button('＋ ' + labelFor(key), () => addRule(key))))
  const container = byId('rules')
  container.replaceChildren()
  for (const rule of draft.rules) {
    const row = document.createElement('div')
    row.className = 'route'
    const enabled = document.createElement('input')
    enabled.type = 'checkbox'
    enabled.checked = rule.enabled
    enabled.setAttribute('aria-label', '转发 ' + labelFor(rule.input))
    enabled.onchange = () => {
      rule.enabled = enabled.checked
      requestGrab(rule)
    }
    function key(name, field) {
      return button(labelFor(rule[field]), () => edit(name, rule[field], value => {
        rule[field] = value
        requestGrab(rule)
        renderRules()
      }))
    }
    const remove = button('×', () => {
      draft.rules.splice(draft.rules.indexOf(rule), 1)
      renderRules()
    })
    remove.setAttribute('aria-label', '删除 ' + labelFor(rule.input))
    row.append(enabled, key('本机按下', 'input'), '→', key('发送到设备', 'output'), remove)
    container.append(row)
  }
}

function showPage(id) {
  for (const tab of byId('tabs').children) {
    const current = tab.dataset.page === id
    tab.setAttribute('aria-pressed', current)
    byId(tab.dataset.page).hidden = !current
  }
}
for (const tab of byId('tabs').children) tab.onclick = () => showPage(tab.dataset.page)
byId('addRule').onclick = () => edit('本机按下', null, addRule)

preferences.querySelector('form').onsubmit = async event => {
  if (event.submitter?.value !== 'ok') return
  event.preventDefault()
  const submit = event.submitter
  if (submit.disabled) return
  submit.disabled = true
  const saving = draft
  draft.global = byId('global').checked
  try {
    await invoke('dispatch', { action: {
      type: 'settings', shortcuts: draft, grab: grab.checked, check_updates: byId('autoCheck').checked
    } })
    if (saving === draft) preferences.close()
  } catch (error) {
    if (saving === draft) byId('settingsError').textContent = String(error)
  } finally {
    if (saving === draft) submit.disabled = false
  }
}
preferences.onclose = () => invoke('editing', { active: false }).catch(error => notify(String(error)))

export async function settings(prefs) {
  await ready
  if (preferences.open) return
  draft = structuredClone(prefs.shortcuts)
  preferences.querySelector('[value="ok"]').disabled = false
  grab.checked = !grab.disabled && prefs.grab
  byId('global').checked = draft.global
  byId('autoCheck').checked = prefs.check_updates
  byId('settingsError').textContent = ''
  byId('linuxActionNote').hidden = true
  refreshDesktopStatus()
  renderBindings()
  renderRules()
  showPage('keys')
  preferences.showModal()
  invoke('editing', { active: true }).catch(error => notify(String(error)))
}

window.__TAURI__.event.listen('panel-hidden', () => {
  finishRecording()
  for (const dialog of [...document.querySelectorAll('dialog[open]')].reverse()) {
    dialog.close('cancel')
  }
}).catch(error => notify(String(error)))
