local owner = "RHID_PID"
-- Installed in memory for this RHID process. Never remove a binding by chord:
-- someone else may have replaced it while the app was running.
local previous = _G[owner]
if previous then previous() end

local handles, timer = {}, nil
local function release()
  if timer then timer:set_enabled(false) end
  for _, handle in ipairs(handles) do
    if tostring(handle) ~= "HL.Keybind(expired)" then handle:remove() end
  end
  _G[owner] = nil
end
_G[owner] = release

local function add(keys, action, description)
  local binding = hl.bind(keys, hl.dsp.event(owner .. "." .. action), { description = description })
  table.insert(handles, binding)
end

-- Also release the keys after an abrupt exit. A normal exit calls release directly.
timer = hl.timer(function()
  local process = io.open("/proc/PID/stat", "r")
  if process then process:close() else release() end
end, { type = "repeat", timeout = 3000 })
