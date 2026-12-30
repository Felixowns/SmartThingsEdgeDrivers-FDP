-- Shows the couch bridge's 26 Matter endpoints as two devices. The paired Matter device is the
-- couch itself, and the recliner is its only child.
local capabilities = require "st.capabilities"
local clusters = require "st.matter.clusters"
local device_lib = require "st.device"
local log = require "log"
local MatterDriver = require "st.matter.driver"

-- Endpoint numbers follow the order in which the firmware creates them.
local STOP_ENDPOINT = 1
local LAST_ENDPOINT = 26
local RECLINER = "recliner"
local CHOSEN = "chosen_seat"

-- SmartThings' bed control has fixed names: "foot" is the recline and "elevation" is the lumbar.
local POSITIONS = { "headUp", "headDown", "footUp", "footDown", "elevationUp", "elevationDown" }

local function seat(first)
  return {
    headDown = first, headUp = first + 1,
    elevationUp = first + 2, elevationDown = first + 3,
    footUp = first + 4, footDown = first + 5,
    home = first + 6,
  }
end

local COUCH_PARTS = {
  seats = { ["Seat 1"] = seat(2), ["Seat 2"] = seat(10) },
  choices = { "Seat 1", "Seat 2" },
  light = 9, timer = 25,
}
local RECLINER_PARTS = {
  seats = { ["Recliner"] = seat(17) },
  choices = { "Recliner" },
  light = 24, timer = 26,
}

local TIMES = { "15 min", "30 min", "45 min", "60 min" }
local HIDDEN = { visibility = { displayed = false } }

local function is_child(device)
  return device.network_type == device_lib.NETWORK_TYPE_CHILD
end

local function bridge_of(device)
  return is_child(device) and device:get_parent_device() or device
end

local function parts_of(device)
  return is_child(device) and RECLINER_PARTS or COUCH_PARTS
end

-- The app only draws the hold buttons in a device's main group, so the couch has one bed control
-- and a list that picks the seat it moves.
local function chosen_seat(device)
  local parts = parts_of(device)
  local choice = device:get_field(CHOSEN)
  if not parts.seats[choice] then choice = parts.choices[1] end
  return choice, parts.seats[choice]
end

local function is_couch_bridge(bridge)
  local found = {}
  for _, endpoint in ipairs(bridge.endpoints) do found[endpoint.endpoint_id] = true end
  return found[LAST_ENDPOINT] and not found[LAST_ENDPOINT + 1]
end

-- Another homemade device can match this driver, so nothing is sent unless it looks like the bridge.
local function send(device, build)
  local bridge = bridge_of(device)
  if not bridge then
    log.warn("The couch is not ready yet. Nothing was sent.")
  elseif is_couch_bridge(bridge) then
    bridge:send(build(bridge))
  else
    log.error("This is not a couch bridge with three seats and firmware 0.4.0 or later. Nothing was sent.")
  end
end

local function send_on(device, endpoint)
  send(device, function(bridge) return clusters.OnOff.server.commands.On(bridge, endpoint) end)
end

local function set_level(device, endpoint, level)
  send(device, function(bridge)
    return clusters.LevelControl.server.commands.MoveToLevelWithOnOff(bridge, endpoint, level, 0, 0, 0)
  end)
end

local function emit(device, component, event)
  device:emit_component_event(device.profile.components[component], event)
end

-- Lifecycle

-- The app draws its lists and hold buttons from these. They are sent at every start and refresh, so
-- a driver update reaches devices that are already paired.
local function emit_lists(device)
  local choices = parts_of(device).choices
  if #choices > 1 then
    emit(device, "main", capabilities.mode.supportedModes(choices, HIDDEN))
    emit(device, "main", capabilities.mode.supportedArguments(choices, HIDDEN))
    emit(device, "main", capabilities.mode.mode((chosen_seat(device))))
  end
  -- "Flat" is the couch's Home. M1 and M2 are not in the firmware.
  emit(device, "main", capabilities.motionBed.supportedModes({ "flat" }))
  emit(device, "main", capabilities.motionBed.supportedMotionPositions(POSITIONS))
  emit(device, "main", capabilities.motionBed.statelessMode(false))
  emit(device, "main", capabilities.motionBed.mode("noMode"))
  emit(device, "light", capabilities.mode.supportedModes(TIMES, HIDDEN))
  emit(device, "light", capabilities.mode.supportedArguments(TIMES, HIDDEN))
end

local function handle_refresh(_, device)
  emit_lists(device)
  local parts = parts_of(device)
  send(device, function(bridge) return clusters.OnOff.attributes.OnOff:read(bridge, parts.light) end)
  send(device, function(bridge) return clusters.LevelControl.attributes.CurrentLevel:read(bridge, parts.light) end)
  send(device, function(bridge) return clusters.LevelControl.attributes.CurrentLevel:read(bridge, parts.timer) end)
end

local function device_init(_, device)
  if is_child(device) then
    -- The couch's first report can arrive before the recliner is ready, so ask again.
    handle_refresh(nil, device)
  else
    device:subscribe()
    emit_lists(device)
  end
end

local function device_added(driver, device)
  handle_refresh(driver, device)
end

local function do_configure(driver, device)
  if is_child(device) then return end
  if not is_couch_bridge(device) then
    log.error("This is not a couch bridge with three seats and firmware 0.4.0 or later. No recliner was added.")
    return
  end
  if not device:get_child_by_parent_assigned_key(RECLINER) then
    driver:try_create_device({
      type = "EDGE_CHILD",
      label = "Recliner",
      profile = "recliner",
      parent_device_id = device.id,
      parent_assigned_child_key = RECLINER,
    })
  end
end

-- Commands from the app

-- Every kind of stop stops all three seats, so it works even if the app is out of step with the bridge.
local function handle_stop(_, device)
  send_on(device, STOP_ENDPOINT)
end

local function handle_start(_, device, command)
  local _, moves = chosen_seat(device)
  local endpoint = moves[command.args.position]
  if endpoint then send_on(device, endpoint) end
end

local function handle_home(_, device, command)
  local _, moves = chosen_seat(device)
  if command.args.mode == "flat" then send_on(device, moves.home) end
end

local function handle_switch_on(_, device)
  send_on(device, parts_of(device).light)
end

local function handle_switch_off(_, device)
  local light = parts_of(device).light
  send(device, function(bridge) return clusters.OnOff.server.commands.Off(bridge, light) end)
end

local function handle_set_level(driver, device, command)
  local percent = math.max(0, math.min(100, math.floor(command.args.level)))
  if percent == 0 then
    handle_switch_off(driver, device)
  else
    set_level(device, parts_of(device).light, math.floor(percent * 254 / 100 + 0.5))
  end
end

local function handle_choose_seat(driver, device, command)
  local choice = command.args.mode
  if not parts_of(device).seats[choice] then
    log.warn("Unknown seat: " .. tostring(choice))
    return
  end
  -- Never leave the previous seat moving once the buttons belong to another one.
  if choice ~= chosen_seat(device) then handle_stop(driver, device) end
  device:set_field(CHOSEN, choice, { persist = true })
  emit(device, "main", capabilities.mode.mode(choice))
end

local function handle_set_mode(driver, device, command)
  if command.component == "main" then return handle_choose_seat(driver, device, command) end
  for _, choice in ipairs(TIMES) do
    if choice == command.args.mode then
      set_level(device, parts_of(device).timer, tonumber(choice:match("%d+")))
      return
    end
  end
  log.warn("Unknown light timer: " .. tostring(command.args.mode))
end

-- Reports from the bridge

local function each_device(bridge, action)
  if not is_couch_bridge(bridge) then return end
  action(bridge, COUCH_PARTS)
  local recliner = bridge:get_child_by_parent_assigned_key(RECLINER)
  if recliner then action(recliner, RECLINER_PARTS) end
end

local function on_off_handler(_, bridge, ib)
  local on = ib.data.value
  if on == nil then return end
  each_device(bridge, function(device, parts)
    if ib.endpoint_id == parts.light then
      emit(device, "light", on and capabilities.switch.switch.on() or capabilities.switch.switch.off())
    end
    for _, moves in pairs(parts.seats) do
      if ib.endpoint_id == moves.home then
        emit(device, "main", capabilities.motionBed.mode(on and "flat" or "noMode"))
      end
    end
  end)
end

local function level_handler(_, bridge, ib)
  local value = ib.data.value
  if type(value) ~= "number" then return end
  each_device(bridge, function(device, parts)
    if ib.endpoint_id == parts.light then
      emit(device, "light", capabilities.switchLevel.level(math.max(1, math.min(100, math.floor(value * 100 / 254 + 0.5)))))
    elseif ib.endpoint_id == parts.timer then
      for _, choice in ipairs(TIMES) do
        if tonumber(choice:match("%d+")) == value then emit(device, "light", capabilities.mode.mode(choice)) end
      end
    end
  end)
end

local driver = MatterDriver("couch-bridge", {
  lifecycle_handlers = {
    init = device_init,
    added = device_added,
    doConfigure = do_configure,
  },
  matter_handlers = {
    attr = {
      [clusters.OnOff.ID] = { [clusters.OnOff.attributes.OnOff.ID] = on_off_handler },
      [clusters.LevelControl.ID] = { [clusters.LevelControl.attributes.CurrentLevel.ID] = level_handler },
    },
  },
  -- Both devices have the Stop button, so all reports are requested through that capability.
  subscribed_attributes = {
    [capabilities.momentary.ID] = {
      clusters.OnOff.attributes.OnOff,
      clusters.LevelControl.attributes.CurrentLevel,
    },
  },
  capability_handlers = {
    [capabilities.momentary.ID] = { [capabilities.momentary.commands.push.NAME] = handle_stop },
    [capabilities.motionBed.ID] = {
      [capabilities.motionBed.commands.start.NAME] = handle_start,
      [capabilities.motionBed.commands.stop.NAME] = handle_stop,
      [capabilities.motionBed.commands.setMode.NAME] = handle_home,
    },
    [capabilities.switch.ID] = {
      [capabilities.switch.commands.on.NAME] = handle_switch_on,
      [capabilities.switch.commands.off.NAME] = handle_switch_off,
    },
    [capabilities.switchLevel.ID] = { [capabilities.switchLevel.commands.setLevel.NAME] = handle_set_level },
    [capabilities.mode.ID] = { [capabilities.mode.commands.setMode.NAME] = handle_set_mode },
    [capabilities.refresh.ID] = { [capabilities.refresh.commands.refresh.NAME] = handle_refresh },
  },
  supported_capabilities = {
    capabilities.momentary, capabilities.motionBed, capabilities.switch, capabilities.switchLevel, capabilities.mode, capabilities.refresh,
  },
})

driver:run()
