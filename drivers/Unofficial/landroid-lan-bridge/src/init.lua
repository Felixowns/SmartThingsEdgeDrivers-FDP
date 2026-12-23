-- Landroid LAN Bridge: Worx Landroid / Kress / LandXcape / Ferrex robot mowers in SmartThings
--
-- The mower cloud is reached by landroid_bridge.py (bridge/ folder) running on the LAN.
-- This driver discovers the bridge's mowers, receives pushed state, polls the bridge
-- as a fallback, and sends commands.

local capabilities = require "st.capabilities"
local Driver = require "st.driver"
local log = require "log"
local cosock = require "cosock"
local socket = cosock.socket
local json = require "st.json"

local bridge = require "bridge_client"
local emit = require "emit"

local FALLBACK_POLL_SECONDS = 60      -- local bridge read; never touches the cloud
local SUBSCRIBE_MIN_INTERVAL = 60
local EVENT_PATH = "/landroid/event"
local MAX_BODY = 64 * 1024
local PROFILE = "landroid-mower"
local STATUS_CAP = "worldinside12377.mowerStatus"

-- Values the mowerStatus capability accepts; anything else is shown as "unknown"
local function set_of(list)
  local s = {}
  for _, v in ipairs(list) do s[v] = true end
  return s
end
local STATUS_VALUES = set_of({ "home", "charging", "mowing", "goingHome", "paused", "idle", "startSequence",
  "leavingHome", "followingWire", "searchingWire", "searchingHome", "borderCut", "zoneSearch", "zoneTraining",
  "lifted", "trapped", "bladeBlocked", "offLimitsEscape", "remoteControl", "debug", "offline", "unknown" })
local ERROR_VALUES = set_of({ "none", "trapped", "lifted", "wireMissing", "outsideWire", "rainDelay",
  "closeDoorToMow", "closeDoorToGoHome", "bladeMotorFault", "wheelMotorFault", "trappedTimeout", "upsideDown",
  "batteryLow", "wireReversed", "chargeError", "homeFindTimeout", "locked", "batteryTempError", "dummyModel",
  "batteryTrunkOpen", "wireSync", "unknown" })

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function mower_id(device)
  return device.device_network_id and device.device_network_id:match("^landroid%-(.+)$")
end

local function set_online(device, online)
  if device:get_field("online") == online then return end
  device:set_field("online", online)
  if online then device:online() else device:offline() end
end

local function on_off(b) if b == nil then return nil end return b and "on" or "off" end

local function clamp(n, low, high) return math.max(low, math.min(high, n)) end

local function find_device(driver, id)
  id = tostring(id)
  for _, d in ipairs(driver:get_devices()) do
    if mower_id(d) == id then return d end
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

local function apply_state(driver, device, s, force)
  if type(s) ~= "table" then return end
  local A = function(comp, cap, attr, value, unit) emit.attr(device, comp, cap, attr, value, unit, force) end

  -- main
  local status = s.status
  if s.online == false then status = "offline" end
  if status ~= nil then
    A("main", STATUS_CAP, "status", STATUS_VALUES[status] and status or "unknown")
  end
  if s.error ~= nil then
    A("main", STATUS_CAP, "error", ERROR_VALUES[s.error] and s.error or "unknown")
  end
  if s.active ~= nil then A("main", "switch", "switch", on_off(s.active)) end

  local b = s.battery or {}
  if tonumber(b.percent) then A("main", "battery", "battery", clamp(math.floor(b.percent + 0.5), 0, 100)) end
  if tonumber(b.temp_c) then A("main", "temperatureMeasurement", "temperature", b.temp_c, "C") end
  if tonumber(s.rssi) then
    A("main", "signalStrength", "rssi", clamp(math.floor(s.rssi + 0.5), -200, 0), "dBm")
    A("main", "signalStrength", "lqi", clamp(math.floor(2 * (s.rssi + 100) + 0.5), 0, 100))
  end

  -- other components
  if s.party_mode ~= nil then A("partyMode", "switch", "switch", on_off(s.party_mode)) end
  if s.locked ~= nil then A("mowerLock", "lock", "lock", s.locked and "locked" or "unlocked") end
  local rain = s.rain or {}
  if rain.wet ~= nil then A("rain", "waterSensor", "water", rain.wet and "wet" or "dry") end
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

local function refresh_group(driver, group, force)
  local k = bridge.key(group.ip, group.port)
  local code, states = bridge.request("GET", group.ip, group.port, "/api/states", nil, group.api_key)
  if code == 200 and type(states) == "table" then
    for _, d in ipairs(group.devices) do
      set_online(d, true)
      local s = states[mower_id(d)]
      if s then apply_state(driver, d, s, force) end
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

-- Re-emit current state even if unchanged (resolves the app's pending spinner)
local function resync(driver, device)
  local id = mower_id(device)
  if not id then return end
  local ip, port, key = bridge.config(device)
  local code, s = bridge.request("GET", ip, port, "/api/mowers/" .. id, nil, key)
  if code == 200 then apply_state(driver, device, s, true) end
end

---------------------------------------------------------------------------
-- Push listener: bridge POSTs {"id", "state"}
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
        apply_state(driver, device, msg.state, false)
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
        cosock.spawn(function() handle_client(driver, client) end, "landroid-event-client")
      else
        log.warn("listener accept error: " .. tostring(accept_err))
        socket.sleep(1)
      end
    end
  end, "landroid-event-listener")
end

---------------------------------------------------------------------------
-- Commands
---------------------------------------------------------------------------

local function send_command(driver, device, command, args)
  local id = mower_id(device)
  if not id then return end
  local ip, port, key = bridge.config(device)
  local code, body = bridge.request("POST", ip, port, "/api/mowers/" .. id .. "/command",
    { command = command, args = args or {} }, key)
  if code == 200 then
    set_online(device, true)
    log.info(string.format("[%s] %s sent", device.label, command))
    -- The mower answers over MQTT within a few seconds and the bridge pushes it;
    -- this covers commands that don't change anything (e.g. "home" while docked).
    device.thread:call_with_delay(10, function() resync(driver, device) end)
  else
    log.warn(string.format("[%s] %s failed: %s %s", device.label, command, tostring(code),
      type(body) == "table" and tostring(body.error) or tostring(body)))
    if not code then set_online(device, false) end
    resync(driver, device)
  end
end

local function handle_switch(on)
  return function(driver, device, cmd)
    if cmd.component == "partyMode" then
      send_command(driver, device, on and "party_on" or "party_off")
    else
      send_command(driver, device, on and "start" or "home")
    end
  end
end

local MOMENTARY = { pause = "pause", edgeCut = "edge_cut", safeHome = "safe_home" }

local function handle_momentary(driver, device, cmd)
  local command = MOMENTARY[cmd.component]
  if command then send_command(driver, device, command) end
end

local function handle_refresh(driver, device)
  local ip, port, key = bridge.config(device)
  -- Asks the mower to report now (the bridge limits this to once a minute per mower)
  bridge.request("POST", ip, port, "/api/refresh", { id = mower_id(device) }, key)
  device.thread:call_with_delay(5, function() resync(driver, device) end)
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
  -- Only when the user really changed it: the first infoChanged has no old value and
  -- must not overwrite the mower's own setting with the default.
  if old.rainDelay ~= nil and p.rainDelay ~= nil and old.rainDelay ~= p.rainDelay then
    send_command(driver, device, "set_rain_delay", { minutes = p.rainDelay })
  end
end

---------------------------------------------------------------------------
-- Discovery
---------------------------------------------------------------------------

local function discovery_handler(driver, opts, cons)
  local ip, port, key = bridge.DEFAULT_IP, bridge.DEFAULT_PORT, nil
  local existing = driver:get_devices()[1]
  if existing then ip, port, key = bridge.config(existing) end

  local code, mowers = bridge.request("GET", ip, port, "/api/devices", nil, key)
  if code ~= 200 or type(mowers) ~= "table" then
    log.warn("discovery: bridge not reachable at " .. bridge.key(ip, port) .. " (" .. tostring(code) .. ")")
    return
  end
  for _, m in ipairs(mowers) do
    if not find_device(driver, m.id) then
      local label = m.name or "Landroid"
      log.info(string.format("discovery: adding %s (%s)", label, tostring(m.model)))
      driver:try_create_device({
        type = "LAN",
        device_network_id = "landroid-" .. tostring(m.id),
        label = label,
        profile = PROFILE,
        manufacturer = "Positec",
        model = tostring(m.model or "Landroid"),
        vendor_provided_label = label,
      })
    end
  end
end

---------------------------------------------------------------------------

local landroid_driver = Driver("landroid-lan-bridge", {
  discovery = discovery_handler,
  lifecycle_handlers = {
    init = device_init,
    added = device_added,
    infoChanged = device_info_changed,
  },
  capability_handlers = {
    [capabilities.switch.ID] = {
      [capabilities.switch.commands.on.NAME] = handle_switch(true),
      [capabilities.switch.commands.off.NAME] = handle_switch(false),
    },
    [capabilities.lock.ID] = {
      [capabilities.lock.commands.lock.NAME] = function(d, dev) send_command(d, dev, "lock") end,
      [capabilities.lock.commands.unlock.NAME] = function(d, dev) send_command(d, dev, "unlock") end,
    },
    [capabilities.momentary.ID] = {
      [capabilities.momentary.commands.push.NAME] = handle_momentary,
    },
    [capabilities.refresh.ID] = {
      [capabilities.refresh.commands.refresh.NAME] = handle_refresh,
    },
  },
})

landroid_driver:call_with_delay(0, function(driver) start_listener(driver) end)
landroid_driver:call_on_schedule(FALLBACK_POLL_SECONDS, poll_all, "landroid-fallback-poll")

landroid_driver:run()
