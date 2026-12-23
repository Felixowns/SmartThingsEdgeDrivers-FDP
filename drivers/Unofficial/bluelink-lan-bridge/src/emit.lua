-- Safe event emission.
-- Proposed capabilities (vehicleEngine, vehicleHvac, ...) are loaded by ID at
-- runtime; if one is missing or rejects a value we log once and carry on
-- instead of crashing the driver.
local capabilities = require "st.capabilities"
local json = require "st.json"
local log = require "log"

local M = {}
local cap_cache = {}
local warned = {}

local function warn_once(key, msg)
  if warned[key] then return end
  warned[key] = true
  log.warn(msg)
end

function M.cap(id)
  local cached = cap_cache[id]
  if cached ~= nil then return cached or nil end
  local ok, c = pcall(function() return capabilities[id] end)
  if ok and c then
    cap_cache[id] = c
    return c
  end
  cap_cache[id] = false
  warn_once(id, "capability not available on this hub: " .. id)
  return nil
end

local function same(a, b)
  if a == b then return true end
  if type(a) == "table" and type(b) == "table" then
    return json.encode(a) == json.encode(b)
  end
  if type(a) == "number" and type(b) == "number" then
    return math.abs(a - b) < 1e-6
  end
  return false
end

--- Emit capability attribute on a component, only when changed (unless force).
-- value: plain value (string/number/bool/array); unit: optional string
function M.attr(device, component_id, cap_id, attr_name, value, unit, force)
  if value == nil then return end
  local component = device.profile.components[component_id]
  if not component then return end
  if not device:supports_capability_by_id(cap_id, component_id) then return end
  local cap = M.cap(cap_id)
  if not cap then return end
  local attribute = cap[attr_name]
  if not attribute then
    warn_once(cap_id .. "." .. attr_name, "attribute not found: " .. cap_id .. "." .. attr_name)
    return
  end
  if not force and same(device:get_latest_state(component_id, cap_id, attr_name), value) then
    return
  end
  local ok, err = pcall(function()
    device:emit_component_event(component, attribute({ value = value, unit = unit }))
  end)
  if not ok and unit then
    -- Unit not accepted by this capability version: retry without it
    ok, err = pcall(function()
      device:emit_component_event(component, attribute({ value = value }))
    end)
  end
  if not ok then
    warn_once(cap_id .. "." .. attr_name .. tostring(value),
      string.format("[%s] could not emit %s.%s=%s: %s", device.label, cap_id, attr_name, tostring(value), tostring(err)))
  end
end

return M
