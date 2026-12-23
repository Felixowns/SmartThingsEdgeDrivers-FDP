-- Bluelink LAN Bridge: Hyundai Bluelink / Kia Connect / Genesis vehicles in SmartThings
--
-- The cloud is reached by bluelink_bridge.py (bridge/ folder) running on the LAN.
-- This driver discovers the bridge's vehicles, receives pushed state, polls as a
-- fallback, and sends commands. Profiles are picked per powertrain (ICE/HEV, EV,
-- PHEV); anything a car doesn't report is simply not emitted.

local capabilities = require "st.capabilities"
local Driver = require "st.driver"
local log = require "log"
local cosock = require "cosock"
local socket = cosock.socket
local json = require "st.json"

local bridge = require "bridge_client"
local emit = require "emit"

local FALLBACK_POLL_SECONDS = 60      -- local bridge read; never touches the car
local SUBSCRIBE_MIN_INTERVAL = 60
local EVENT_PATH = "/bluelink/event"
local MAX_BODY = 128 * 1024

local PROFILES = {
  ev = "bluelink-vehicle-ev",
  phev = "bluelink-vehicle-phev",
}
local function profile_for(engine_type)
  return PROFILES[engine_type] or "bluelink-vehicle-ice"   -- ice + hev
end

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function vehicle_id(device)
  return device.device_network_id and device.device_network_id:match("^bluelink%-(.+)$")
end

local function set_online(device, online)
  if device:get_field("online") == online then return end
  device:set_field("online", online)
  if online then device:online() else device:offline() end
end

local function open_closed(b) if b == nil then return nil end return b and "open" or "closed" end
local function on_off(b) if b == nil then return nil end return b and "on" or "off" end

local function any_true(t)
  if type(t) ~= "table" then return nil end
  local seen = false
  for _, v in pairs(t) do
    if v == true or (type(v) == "number" and v ~= 0) then return true end
    if v == false or v == 0 then seen = true end
  end
  if seen then return false end
  return nil
end

local function haversine_m(lat1, lon1, lat2, lon2)
  local r = 6371000
  local rad = math.pi / 180
  local dlat, dlon = (lat2 - lat1) * rad, (lon2 - lon1) * rad
  local a = math.sin(dlat / 2) ^ 2 + math.cos(lat1 * rad) * math.cos(lat2 * rad) * math.sin(dlon / 2) ^ 2
  return 2 * r * math.asin(math.min(1, math.sqrt(a)))
end

local function round(n, places)
  local m = 10 ^ (places or 0)
  return math.floor(n * m + 0.5) / m
end

local function find_device(driver, id)
  id = tostring(id)
  for _, d in ipairs(driver:get_devices()) do
    if vehicle_id(d) == id then return d end
  end
end

local function devices_by_bridge(driver)
  local groups = {}
  for _, d in ipairs(driver:get_devices()) do
    local ip, port, key = bridge.config(d)
    local k = bridge.key(ip, port)
    groups[k] = groups[k] or { ip = ip, port = port, api_key = key, devices = {} }
    table.insert(groups[k].devices, d)
  end
  return groups
end

local function local_ip_toward(ip)
  local s = socket.udp()
  if not s then return nil end
  s:setpeername(ip, 9)
  local addr = s:getsockname()
  s:close()
  if addr and addr ~= "0.0.0.0" then return addr end
end

---------------------------------------------------------------------------
-- State -> capabilities
---------------------------------------------------------------------------

local WINDOW_ATTRS = {
  front_left = "frontLeftWindow", front_right = "frontRightWindow",
  rear_left = "rearLeftWindow", rear_right = "rearRightWindow",
}
local WARNING_ATTRS = {
  tire_front_left = "tirePressureFrontLeft", tire_front_right = "tirePressureFrontRight",
  tire_rear_left = "tirePressureRearLeft", tire_rear_right = "tirePressureRearRight",
  washer_fluid = "washerFluid", brake_fluid = "brakeFluid", smart_key_battery = "smartKeyBattery",
  engine_oil = "engineOil", auxiliary_battery = "auxiliaryBattery", fuel = "fuel", lamp_wire = "lampWire",
}

local function sorted_keys(t)
  local keys = {}
  for k in pairs(t) do keys[#keys + 1] = k end
  table.sort(keys)
  return keys
end

local function apply_state(driver, device, s, force)
  if type(s) ~= "table" then return end
  local A = function(comp, cap, attr, value, unit) emit.attr(device, comp, cap, attr, value, unit, force) end

  -- Switch profile if the car turned out to be a different powertrain
  local want = profile_for(s.engine_type)
  local have = device:get_field("profile_name")
  if have == nil then
    device:set_field("profile_name", want, { persist = true })
  elseif have ~= want then
    log.info(string.format("[%s] switching profile %s -> %s", device.label, have, want))
    device:try_update_metadata({ profile = want })
    device:set_field("profile_name", want, { persist = true })
  end

  -- main
  if s.locked ~= nil then A("main", "lock", "lock", s.locked and "locked" or "unlocked") end
  if s.engine_running ~= nil then A("main", "vehicleEngine", "engineState", s.engine_running and "running" or "off") end
  if s.fuel_level then A("main", "vehicleFuelLevel", "fuelLevel", math.max(0, math.min(100, math.floor(s.fuel_level + 0.5)))) end
  local ev = s.ev or {}
  if ev.battery then A("main", "battery", "battery", math.floor(ev.battery + 0.5)) end
  local range = s.range or s.fuel_range or s.ev_range
  if range then A("main", "vehicleRange", "estimatedRemainingRange", round(range.value, 1), range.unit) end
  if s.odometer then A("main", "vehicleOdometer", "odometerReading", round(s.odometer.value, 1), s.odometer.unit) end
  if s.vin then A("main", "vehicleInformation", "vehicleId", s.vin) end
  if s.brand then A("main", "vehicleInformation", "vehicleMake", s.brand) end
  if s.model then A("main", "vehicleInformation", "vehicleModel", s.model) end
  if tonumber(s.year) then A("main", "vehicleInformation", "vehicleYear", math.floor(tonumber(s.year))) end
  if s.trim then A("main", "vehicleInformation", "vehicleTrim", s.trim) end
  if s.color then A("main", "vehicleInformation", "vehicleColor", s.color) end
  if s.image then A("main", "vehicleInformation", "vehicleImage", s.image) end

  -- climate
  local c = s.climate or {}
  local climate_on = c.on
  if s.engine_running ~= nil and device:supports_capability_by_id("vehicleEngine", "main") then
    climate_on = (c.on == true) or s.engine_running
  end
  if climate_on ~= nil then
    A("climate", "switch", "switch", on_off(climate_on))
    A("climate", "vehicleHvac", "hvacState", on_off(climate_on))
  end
  if c.defrost ~= nil then A("climate", "vehicleHvac", "defogState", on_off(c.defrost)) end
  if c.set_temp then A("climate", "vehicleHvac", "temperature", c.set_temp.value, c.set_temp.unit) end
  if s.outside_temp then A("climate", "temperatureMeasurement", "temperature", s.outside_temp.value, s.outside_temp.unit or "F") end

  -- EV
  if ev.charging ~= nil then A("charging", "switch", "switch", on_off(ev.charging)) end
  if ev.charge_port_open ~= nil then A("chargePort", "doorControl", "door", open_closed(ev.charge_port_open)) end

  -- doors / trunk / hood / windows
  local doors_open = any_true(s.doors)
  if doors_open ~= nil then A("doors", "contactSensor", "contact", open_closed(doors_open)) end
  if s.trunk_open ~= nil then A("trunk", "contactSensor", "contact", open_closed(s.trunk_open)) end
  if s.hood_open ~= nil then A("hood", "contactSensor", "contact", open_closed(s.hood_open)) end

  local windows = s.windows or {}
  local supported = {}
  for _, key in ipairs(sorted_keys(WINDOW_ATTRS)) do
    if windows[key] ~= nil then
      supported[#supported + 1] = WINDOW_ATTRS[key]
      A("windows", "vehicleWindowState", WINDOW_ATTRS[key], open_closed(windows[key]))
    end
  end
  if #supported > 0 then A("windows", "vehicleWindowState", "supportedAttributes", supported) end
  local any_window = any_true(windows)
  if s.sunroof_open == true then any_window = true elseif any_window == nil and s.sunroof_open == false then any_window = false end
  if any_window ~= nil then A("windows", "contactSensor", "contact", open_closed(any_window)) end

  -- warnings
  local w = s.warnings or {}
  local wsupported = {}
  for _, key in ipairs(sorted_keys(WARNING_ATTRS)) do
    if w[key] ~= nil then
      wsupported[#wsupported + 1] = WARNING_ATTRS[key]
      A("warnings", "vehicleWarning", WARNING_ATTRS[key], w[key] and "warning" or "normal")
    end
  end
  if #wsupported > 0 then A("warnings", "vehicleWarning", "supportedAttributes", wsupported) end
  local tire = w.tire_all
  if tire == nil then
    tire = any_true({ w.tire_front_left, w.tire_front_right, w.tire_rear_left, w.tire_rear_right })
  end
  if tire ~= nil then A("warnings", "vehicleTirePressureMonitor", "tirePressureState", tire and "warn" or "normal") end

  -- 12V battery
  if s.aux_battery then A("battery12v", "battery", "battery", math.max(0, math.min(100, math.floor(s.aux_battery + 0.5)))) end

  -- At home (needs home coordinates in preferences)
  local prefs = device.preferences or {}
  local hlat, hlon = tonumber(prefs.homeLatitude), tonumber(prefs.homeLongitude)
  if hlat and hlon and s.location and s.location.lat and s.location.lon then
    local dist = haversine_m(hlat, hlon, s.location.lat, s.location.lon)
    local radius = tonumber(prefs.homeRadius) or 200
    A("location", "presenceSensor", "presence", dist <= radius and "present" or "not present")
  end
end

---------------------------------------------------------------------------
-- Bridge communication
---------------------------------------------------------------------------

local last_subscribe = {}

local function ensure_subscribed(driver, group, force)
  if not driver.listener_port then return end
  local k = bridge.key(group.ip, group.port)
  local now = os.time()
  if not force and last_subscribe[k] and now - last_subscribe[k] < SUBSCRIBE_MIN_INTERVAL then return end
  local hub_ip = local_ip_toward(group.ip) or (driver.environment_info and driver.environment_info.hub_ipv4)
  if not hub_ip then return end
  local callback = string.format("http://%s:%d%s", hub_ip, driver.listener_port, EVENT_PATH)
  local code, err = bridge.request("POST", group.ip, group.port, "/api/subscribe", { url = callback }, group.api_key)
  if code == 200 then
    last_subscribe[k] = now
  else
    log.debug(string.format("subscribe to %s failed: %s", k, tostring(code or err)))
  end
end

local function refresh_group(driver, group)
  local k = bridge.key(group.ip, group.port)
  local code, states = bridge.request("GET", group.ip, group.port, "/api/states", nil, group.api_key)
  if code == 200 and type(states) == "table" then
    for _, d in ipairs(group.devices) do
      set_online(d, true)
      local s = states[vehicle_id(d)]
      if s then apply_state(driver, d, s) end
    end
  elseif code == 401 then
    log.error(string.format("bridge %s rejected the API key; check the Bridge API key preference", k))
  else
    log.warn(string.format("bridge %s unreachable: %s", k, tostring(code or states)))
    for _, d in ipairs(group.devices) do set_online(d, false) end
  end
end

local function group_for(driver, device)
  local ip, port, key = bridge.config(device)
  return devices_by_bridge(driver)[bridge.key(ip, port)] or { ip = ip, port = port, api_key = key, devices = { device } }
end

local function poll_all(driver)
  for _, group in pairs(devices_by_bridge(driver)) do
    ensure_subscribed(driver, group, true)
    refresh_group(driver, group)
  end
end

local function sync_device(driver, device)
  local group = group_for(driver, device)
  ensure_subscribed(driver, group, false)
  refresh_group(driver, group)
end

---------------------------------------------------------------------------
-- Push listener: bridge POSTs {"id", "state", "command"?}
---------------------------------------------------------------------------

local function handle_client(driver, client)
  client:settimeout(3)
  local line = client:receive("*l")
  if not line then client:close() return end
  local method, path = line:match("^(%u+)%s+(%S+)")
  local length = 0
  while true do
    local h = client:receive("*l")
    if not h or h == "" then break end
    local name, value = h:match("^([^:]+):%s*(.*)$")
    if name and name:lower() == "content-length" then length = tonumber(value) or 0 end
  end

  local status = "404 Not Found"
  if method == "POST" and path == EVENT_PATH and length > 0 and length <= MAX_BODY then
    local body = client:receive(length)
    local ok, msg = pcall(json.decode, body or "")
    if ok and type(msg) == "table" and msg.id ~= nil then
      local device = find_device(driver, msg.id)
      if device then
        set_online(device, true)
        local cmd = type(msg.command) == "table" and msg.command or nil
        if cmd then
          log.info(string.format("[%s] %s: %s%s", device.label, tostring(cmd.name), tostring(cmd.result),
            cmd.error and (" (" .. tostring(cmd.error) .. ")") or ""))
        end
        -- After a command, re-emit everything so the app's pending spinner resolves
        apply_state(driver, device, msg.state, cmd ~= nil)
      end
      status = "200 OK"
    else
      status = "400 Bad Request"
    end
  end
  client:send("HTTP/1.1 " .. status .. "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
  client:close()
end

local function start_listener(driver)
  local server = socket.tcp()
  local ok, err = server:bind("0.0.0.0", 0)
  if not ok then
    log.error("push listener bind failed: " .. tostring(err))
    return
  end
  server:listen(8)
  local _, port = server:getsockname()
  driver.listener_port = port
  log.info("push listener on port " .. tostring(port))
  cosock.spawn(function()
    while true do
      local client, accept_err = server:accept()
      if client then
        cosock.spawn(function() handle_client(driver, client) end, "bluelink-event-client")
      else
        log.warn("listener accept error: " .. tostring(accept_err))
        socket.sleep(1)
      end
    end
  end, "bluelink-event-listener")
end

---------------------------------------------------------------------------
-- Commands
---------------------------------------------------------------------------

-- Re-emit current state (resolves the app's pending state when a command can't be sent)
local function resync(driver, device)
  local ip, port, key = bridge.config(device)
  local code, s = bridge.request("GET", ip, port, "/api/vehicles/" .. vehicle_id(device), nil, key)
  if code == 200 then apply_state(driver, device, s, true) end
end

local function send_command(driver, device, command, args)
  local id = vehicle_id(device)
  if not id then return end
  local ip, port, key = bridge.config(device)
  local code, body = bridge.request("POST", ip, port, "/api/vehicles/" .. id .. "/command",
    { command = command, args = args or {} }, key)
  if code == 202 or code == 200 then
    set_online(device, true)
    log.info(string.format("[%s] %s queued", device.label, command))
  else
    log.warn(string.format("[%s] %s failed: %s %s", device.label, command, tostring(code),
      type(body) == "table" and tostring(body.error) or tostring(body)))
    if not code then set_online(device, false) end
    resync(driver, device)
  end
end

local function climate_args(device, overrides)
  local p = device.preferences or {}
  local args = {
    temperature = tonumber(p.climateTemp) or 72,
    unit = p.climateUnit or "F",
    duration = tonumber(p.climateDuration) or 10,
    defrost = p.climateDefrost == true,
    climate = true,
    heating = tonumber(p.climateHeating) or 0,
  }
  local driver_seat, passenger_seat = tonumber(p.seatDriver) or 0, tonumber(p.seatPassenger) or 0
  if driver_seat > 0 then args.front_left_seat = driver_seat end
  if passenger_seat > 0 then args.front_right_seat = passenger_seat end
  -- hvacRemote object (vehicleHvacRemoteSwitch.on) from Rules/API can override anything
  if type(overrides) == "table" then
    local map = { temperature = "temperature", temp = "temperature", setTemperature = "temperature",
      unit = "unit", duration = "duration", defrost = "defrost", defog = "defrost", climate = "climate",
      heating = "heating", frontLeftSeat = "front_left_seat", frontRightSeat = "front_right_seat",
      rearLeftSeat = "rear_left_seat", rearRightSeat = "rear_right_seat", steeringWheel = "steering_wheel" }
    for k, v in pairs(overrides) do
      local target = map[k] or k
      if type(v) == "table" and v.value ~= nil then
        if v.unit then args.unit = v.unit end
        v = v.value
      end
      args[target] = v
    end
  end
  return args
end

local function start_climate(driver, device, overrides)
  send_command(driver, device, "start_climate", climate_args(device, overrides))
end
local function stop_climate(driver, device) send_command(driver, device, "stop_climate") end

local function handle_switch(on)
  return function(driver, device, cmd)
    if cmd.component == "charging" then
      send_command(driver, device, on and "start_charge" or "stop_charge")
    elseif on then
      start_climate(driver, device)
    else
      stop_climate(driver, device)
    end
  end
end

local function handle_momentary(driver, device, cmd)
  if cmd.component == "hazards" then
    send_command(driver, device, "hazard_lights")
  elseif cmd.component == "horn" then
    send_command(driver, device, "hazard_horn")
  elseif cmd.component == "forceRefresh" then
    local ip, port, key = bridge.config(device)
    bridge.request("POST", ip, port, "/api/refresh", { id = vehicle_id(device), force = true }, key)
  end
end

local function handle_refresh(driver, device)
  local ip, port, key = bridge.config(device)
  -- Cached re-read on the bridge (doesn't wake the car), then pull states
  bridge.request("POST", ip, port, "/api/refresh", { id = vehicle_id(device), force = false }, key)
  device.thread:call_with_delay(5, function() sync_device(driver, device) end)
end

---------------------------------------------------------------------------
-- Lifecycle
---------------------------------------------------------------------------

local function device_init(driver, device)
  device:set_field("online", nil)
  sync_device(driver, device)
end

local function device_added(driver, device)
  sync_device(driver, device)
end

local function device_info_changed(driver, device, event, args)
  local old = (args and args.old_st_store and args.old_st_store.preferences) or {}
  local p = device.preferences or {}
  if old.bridgeIp ~= p.bridgeIp or old.bridgePort ~= p.bridgePort or old.bridgeKey ~= p.bridgeKey then
    device:set_field("online", nil)
    ensure_subscribed(driver, group_for(driver, device), true)
    sync_device(driver, device)
  end
  if old.homeLatitude ~= p.homeLatitude or old.homeLongitude ~= p.homeLongitude or old.homeRadius ~= p.homeRadius then
    sync_device(driver, device)
  end
  if p.chargeLimitAc ~= nil and (old.chargeLimitAc ~= p.chargeLimitAc or old.chargeLimitDc ~= p.chargeLimitDc) then
    send_command(driver, device, "set_charge_limits", { ac = p.chargeLimitAc, dc = p.chargeLimitDc })
  end
end

---------------------------------------------------------------------------
-- Discovery
---------------------------------------------------------------------------

local function discovery_handler(driver, opts, cons)
  local ip, port, key = bridge.DEFAULT_IP, bridge.DEFAULT_PORT, nil
  local existing = driver:get_devices()[1]
  if existing then ip, port, key = bridge.config(existing) end

  local code, vehicles = bridge.request("GET", ip, port, "/api/devices", nil, key)
  if code ~= 200 or type(vehicles) ~= "table" then
    log.warn("discovery: bridge not reachable at " .. bridge.key(ip, port) .. " (" .. tostring(code) .. ")")
    return
  end
  for _, v in ipairs(vehicles) do
    if not find_device(driver, v.id) then
      local label = v.name or v.model or "Vehicle"
      log.info(string.format("discovery: adding %s (%s, %s)", label, tostring(v.model), tostring(v.engine_type)))
      driver:try_create_device({
        type = "LAN",
        device_network_id = "bluelink-" .. tostring(v.id),
        label = label,
        profile = profile_for(v.engine_type),
        manufacturer = v.brand or "Hyundai",
        model = (v.year and (tostring(v.year) .. " ") or "") .. tostring(v.model or "Vehicle"),
        vendor_provided_label = label,
      })
    end
  end
end

---------------------------------------------------------------------------

local bluelink_driver = Driver("bluelink-lan-bridge", {
  discovery = discovery_handler,
  lifecycle_handlers = {
    init = device_init,
    added = device_added,
    infoChanged = device_info_changed,
  },
  capability_handlers = {
    [capabilities.lock.ID] = {
      [capabilities.lock.commands.lock.NAME] = function(d, dev) send_command(d, dev, "lock") end,
      [capabilities.lock.commands.unlock.NAME] = function(d, dev) send_command(d, dev, "unlock") end,
    },
    [capabilities.switch.ID] = {
      [capabilities.switch.commands.on.NAME] = handle_switch(true),
      [capabilities.switch.commands.off.NAME] = handle_switch(false),
    },
    [capabilities.doorControl.ID] = {
      [capabilities.doorControl.commands.open.NAME] = function(d, dev) send_command(d, dev, "open_charge_port") end,
      [capabilities.doorControl.commands.close.NAME] = function(d, dev) send_command(d, dev, "close_charge_port") end,
    },
    [capabilities.momentary.ID] = {
      [capabilities.momentary.commands.push.NAME] = handle_momentary,
    },
    [capabilities.refresh.ID] = {
      [capabilities.refresh.commands.refresh.NAME] = handle_refresh,
    },
    -- Proposed capabilities: keyed by string so a missing definition can't break startup
    vehicleEngine = {
      startEngine = function(d, dev) start_climate(d, dev) end,
      stopEngine = function(d, dev) stop_climate(d, dev) end,
    },
    vehicleHvacRemoteSwitch = {
      on = function(d, dev, cmd)
        local remote = cmd.args and cmd.args.hvacRemote
        if type(remote) == "string" then
          local ok, decoded = pcall(json.decode, remote)
          remote = ok and decoded or nil
        end
        start_climate(d, dev, remote)
      end,
      off = function(d, dev) stop_climate(d, dev) end,
    },
  },
})

bluelink_driver:call_with_delay(0, function(driver) start_listener(driver) end)
bluelink_driver:call_on_schedule(FALLBACK_POLL_SECONDS, poll_all, "bluelink-fallback-poll")

bluelink_driver:run()
