local test = require "integration_test"
local t_utils = require "integration_test.utils"
local capabilities = require "st.capabilities"
local clusters = require "st.matter.clusters"
test.disable_startup_messages()

local LEVEL = { [9] = true, [24] = true, [25] = true, [26] = true }
local function endpoints(last)
  local list = { { endpoint_id = 0, clusters = { { cluster_id = clusters.Basic.ID, cluster_type = "SERVER" } }, device_types = { { device_type_id = 0x0016, device_type_revision = 1 } } } }
  for id = 1, last do
    local c = { { cluster_id = clusters.OnOff.ID, cluster_type = "SERVER" } }
    if LEVEL[id] then table.insert(c, { cluster_id = clusters.LevelControl.ID, cluster_type = "SERVER" }) end
    table.insert(list, { endpoint_id = id, clusters = c, device_types = { { device_type_id = LEVEL[id] and 0x0101 or 0x010A, device_type_revision = 1 } } })
  end
  return list
end
local function bridge(last)
  return test.mock_device.build_test_matter_device({ label = "Couch", profile = t_utils.get_profile_definition("couch.yml"),
    manufacturer_info = { vendor_id = 0xFFF1, product_id = 0x8000 }, endpoints = endpoints(last) })
end
local dev, wrong = bridge(26), bridge(24)
local recliner = test.mock_device.build_test_child_device({ profile = t_utils.get_profile_definition("recliner.yml"), device_network_id = dev.id .. ":recliner", parent_device_id = dev.id, parent_assigned_child_key = "recliner" })
local On, Off = clusters.OnOff.server.commands.On, clusters.OnOff.server.commands.Off
local Move = clusters.LevelControl.server.commands.MoveToLevelWithOnOff
local OnOff, Level = clusters.OnOff.attributes.OnOff, clusters.LevelControl.attributes.CurrentLevel

local function expect_subscribe(d)
  local r = OnOff:subscribe(d)
  r:merge(Level:subscribe(d))
  test.socket.matter:__expect_send({ d.id, r })
end
test.set_test_init_function(function()
  test.mock_device.add_test_device(dev)
  test.mock_device.add_test_device(recliner)
  test.socket.device_lifecycle:__queue_receive({ dev.id, "init" })
  expect_subscribe(dev)
end)
local bed, hidden = capabilities.motionBed, { visibility = { displayed = false } }
local SEATS = { { dev, "seat1", 2 }, { dev, "seat2", 10 }, { recliner, "seat", 17 } }
local LIGHTS = { { dev, 9, 25 }, { recliner, 24, 26 } }
local function cap(d, capability, component, command, args) test.socket.capability:__queue_receive({ d.id, { capability = capability, component = component, command = command, args = args or {} } }) end
local function sent(message) test.socket.matter:__expect_send({ dev.id, message }); test.wait_for_events() end
local function shown(d, component, event) test.socket.capability:__expect_send(d:generate_test_message(component, event)) end

test.register_coroutine_test("each seat group moves its own seat", function()
  -- firmware order: head-a (in), head-b (out), lumbar-a (out), lumbar-b (in), recline-a, recline-b (upright), home
  local order = { "headDown", "headUp", "elevationUp", "elevationDown", "footUp", "footDown" }
  for _, s in ipairs(SEATS) do
    for i, position in ipairs(order) do
      cap(s[1], "motionBed", s[2], "start", { position }); sent(On(dev, s[3] + i - 1))
      cap(s[1], "motionBed", s[2], "stop", { position }); sent(On(dev, 1))
    end
    cap(s[1], "motionBed", s[2], "setMode", { "flat" }); sent(On(dev, s[3] + 6))
  end
end)
test.register_coroutine_test("the Stop button on both devices stops all seats", function()
  for _, d in ipairs({ dev, recliner }) do cap(d, "momentary", "main", "push"); sent(On(dev, 1)) end
end)
test.register_coroutine_test("light, dimmer and timer reach the right light", function()
  for _, l in ipairs(LIGHTS) do
    local d, light, timer = table.unpack(l)
    cap(d, "switch", "light", "on"); sent(On(dev, light))
    cap(d, "switch", "light", "off"); sent(Off(dev, light))
    for percent, level in pairs({ [1] = 3, [4] = 10, [50] = 127, [100] = 254 }) do
      cap(d, "switchLevel", "light", "setLevel", { percent }); sent(Move(dev, light, level, 0, 0, 0))
    end
    cap(d, "switchLevel", "light", "setLevel", { 0 }); sent(Off(dev, light))
    for _, minutes in ipairs({ 15, 30, 45, 60 }) do
      cap(d, "mode", "light", "setMode", { minutes .. " min" }); sent(Move(dev, timer, minutes, 0, 0, 0))
    end
  end
end)
test.register_coroutine_test("reports show in the right group", function()
  local function report(r) test.socket.matter:__queue_receive({ dev.id, r }) end
  for _, l in ipairs(LIGHTS) do
    local d, light, timer = table.unpack(l)
    report(OnOff:build_test_report_data(dev, light, true)); shown(d, "light", capabilities.switch.switch.on()); test.wait_for_events()
    report(Level:build_test_report_data(dev, light, 10)); shown(d, "light", capabilities.switchLevel.level(4)); test.wait_for_events()
    report(Level:build_test_report_data(dev, timer, 45)); shown(d, "light", capabilities.mode.mode("45 min")); test.wait_for_events()
  end
  for _, s in ipairs(SEATS) do
    report(OnOff:build_test_report_data(dev, s[3] + 6, true)); shown(s[1], s[2], bed.mode("flat")); test.wait_for_events()
    report(OnOff:build_test_report_data(dev, s[3] + 6, false)); shown(s[1], s[2], bed.mode("noMode")); test.wait_for_events()
  end
  report(OnOff:build_test_report_data(dev, 3, true)); report(OnOff:build_test_report_data(dev, 25, true)); test.wait_for_events()
end)
test.register_coroutine_test("both devices get their lists when they are added", function()
  local t = { "15 min", "30 min", "45 min", "60 min" }
  for _, c in ipairs({ { dev, { "seat1", "seat2" }, 9, 25 }, { recliner, { "seat" }, 24, 26 } }) do
    local d, seats, light, timer = table.unpack(c)
    test.socket.device_lifecycle:__queue_receive({ d.id, "added" })
    for _, s in ipairs(seats) do
      shown(d, s, bed.supportedMotionPositions({ "headUp", "headDown", "footUp", "footDown", "elevationUp", "elevationDown" }, hidden))
      shown(d, s, bed.supportedModes({ "flat" }, hidden))
      shown(d, s, bed.mode("noMode", hidden))
    end
    shown(d, "light", capabilities.mode.supportedModes(t, hidden))
    shown(d, "light", capabilities.mode.supportedArguments(t, hidden))
    test.socket.matter:__expect_send({ dev.id, OnOff:read(dev, light) })
    test.socket.matter:__expect_send({ dev.id, Level:read(dev, light) })
    test.socket.matter:__expect_send({ dev.id, Level:read(dev, timer) })
    test.wait_for_events()
  end
end)
local function only(d) return { test_init = function() test.mock_device.add_test_device(d); test.socket.device_lifecycle:__queue_receive({ d.id, "init" }); expect_subscribe(d) end } end
test.register_coroutine_test("pairing adds only the recliner", function()
  test.socket.device_lifecycle:__queue_receive({ dev.id, "doConfigure" })
  dev:expect_device_create({ type = "EDGE_CHILD", label = "Recliner", profile = "recliner", parent_device_id = dev.id, parent_assigned_child_key = "recliner" })
  dev:expect_metadata_update({ provisioning_state = "PROVISIONED" })
end, only(dev))
test.register_coroutine_test("a different device adds nothing and is sent nothing", function()
  test.socket.device_lifecycle:__queue_receive({ wrong.id, "doConfigure" })
  wrong:expect_metadata_update({ provisioning_state = "PROVISIONED" })
  test.wait_for_events()
  cap(wrong, "motionBed", "seat1", "start", { "headUp" }); cap(wrong, "switch", "light", "on"); test.wait_for_events()
end, only(wrong))
test.run_registered_tests()
