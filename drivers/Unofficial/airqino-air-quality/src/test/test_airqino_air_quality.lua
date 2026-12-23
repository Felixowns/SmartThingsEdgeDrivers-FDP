local test = require "integration_test"
local capabilities = require "st.capabilities"
local clusters = require "st.matter.clusters"
local cluster_test_builders = require "st.matter.cluster_test_builders"
local data_types = require "st.matter.data_types"
local t_utils = require "integration_test.utils"

local AirQuality = clusters.AirQuality
local Identify = clusters.Identify
local TempMeas = clusters.TemperatureMeasurement
local Humidity = clusters.RelativeHumidityMeasurement
local Pm25 = clusters.Pm25ConcentrationMeasurement
local Pm10 = clusters.Pm10ConcentrationMeasurement
local CO = clusters.CarbonMonoxideConcentrationMeasurement
local NO2 = clusters.NitrogenDioxideConcentrationMeasurement
local Ozone = clusters.OzoneConcentrationMeasurement

local ENDPOINT = 1
local UGM3 = "μg/m^3"

-- Same clusters and features as the AirQinoMatter firmware: PM has a value only, gases also have a level
local mock_device = test.mock_device.build_test_matter_device({
  profile = t_utils.get_profile_definition("airqino-air-quality.yml"),
  preferences = { wirelessUpdate = "idle" },
  manufacturer_info = { vendor_id = 0xFFF1, product_id = 0x8000 },
  endpoints = {
    {
      endpoint_id = 0,
      clusters = {
        { cluster_id = clusters.Basic.ID, cluster_type = "SERVER" },
      },
      device_types = {
        { device_type_id = 0x0016, device_type_revision = 1 }, -- RootNode
      },
    },
    {
      endpoint_id = ENDPOINT,
      clusters = {
        { cluster_id = Identify.ID, cluster_type = "SERVER" },
        { cluster_id = AirQuality.ID, cluster_type = "SERVER", feature_map = 15 },
        { cluster_id = TempMeas.ID, cluster_type = "SERVER" },
        { cluster_id = Humidity.ID, cluster_type = "SERVER" },
        { cluster_id = Pm25.ID, cluster_type = "SERVER", feature_map = 1 },
        { cluster_id = Pm10.ID, cluster_type = "SERVER", feature_map = 1 },
        { cluster_id = CO.ID, cluster_type = "SERVER", feature_map = 3 },
        { cluster_id = NO2.ID, cluster_type = "SERVER", feature_map = 3 },
        { cluster_id = Ozone.ID, cluster_type = "SERVER", feature_map = 3 },
      },
      device_types = {
        { device_type_id = 0x002C, device_type_revision = 1 }, -- Air Quality Sensor
      },
    },
  },
})

local ATTRIBUTES = {
  AirQuality.attributes.AirQuality,
  TempMeas.attributes.MeasuredValue,
  Humidity.attributes.MeasuredValue,
  Pm25.attributes.MeasuredValue,
  Pm10.attributes.MeasuredValue,
  CO.attributes.MeasuredValue,
  CO.attributes.LevelValue,
  NO2.attributes.MeasuredValue,
  NO2.attributes.LevelValue,
  Ozone.attributes.MeasuredValue,
  Ozone.attributes.LevelValue,
}

-- One request holding every attribute; kind is "subscribe" or "read"
local function request_for_all(kind)
  local request
  for _, attribute in ipairs(ATTRIBUTES) do
    local part = attribute[kind](attribute, mock_device, ENDPOINT)
    if request == nil then request = part else request:merge(part) end
  end
  return request
end

-- Builds the float the device would send for a positive number
local function float(number)
  local exponent = math.floor(math.log(number, 2))
  return data_types.SinglePrecisionFloat(0, exponent, number / 2.0 ^ exponent - 1)
end

local function receive(attribute, value)
  test.socket.matter:__queue_receive({
    mock_device.id,
    attribute:build_test_report_data(mock_device, ENDPOINT, value),
  })
end

-- The attribute's own builder refuses null, so this uses the generic one
local function receive_null(cluster, attribute)
  test.socket.matter:__queue_receive({
    mock_device.id,
    cluster_test_builders.build_test_report_data(
      mock_device, ENDPOINT, cluster.ID, attribute.ID, data_types.Null()),
  })
end

local function expect(event)
  test.socket.capability:__expect_send(mock_device:generate_test_message("main", event))
end

local function change_preferences(preferences)
  test.socket.device_lifecycle:__queue_receive(mock_device:generate_info_changed({ preferences = preferences }))
end

local function expect_update_command()
  test.socket.matter:__expect_send({
    mock_device.id,
    Identify.server.commands.TriggerEffect(mock_device, ENDPOINT, 0x0B, 0x00),
  })
end

local function test_init()
  test.mock_device.add_test_device(mock_device)
  local hide = { visibility = { displayed = false } }
  local levels = { "unknown", "good", "moderate", "unhealthy", "hazardous" }
  expect(capabilities.airQualityHealthConcern.supportedAirQualityValues(
    { "unknown", "good", "moderate", "slightlyUnhealthy", "unhealthy", "veryUnhealthy", "hazardous" }, hide))
  expect(capabilities.carbonMonoxideHealthConcern.supportedCarbonMonoxideValues(levels, hide))
  expect(capabilities.nitrogenDioxideHealthConcern.supportedNitrogenDioxideValues(levels, hide))
  expect(capabilities.ozoneHealthConcern.supportedOzoneValues(levels, hide))
  test.socket.matter:__expect_send({ mock_device.id, request_for_all("subscribe") })
end
test.set_test_init_function(test_init)

local opts = { min_api_version = 17 }

test.register_coroutine_test("Refresh reads every attribute", function()
  test.socket.capability:__queue_receive({
    mock_device.id, { capability = "refresh", component = "main", command = "refresh", args = {} },
  })
  test.socket.matter:__expect_send({ mock_device.id, request_for_all("read") })
end, opts)

test.register_coroutine_test("Every air quality level is reported", function()
  local concern = capabilities.airQualityHealthConcern.airQualityHealthConcern
  local names = { [0] = "unknown", "good", "moderate", "slightlyUnhealthy", "unhealthy", "veryUnhealthy", "hazardous" }
  for value = 0, 6 do
    receive(AirQuality.attributes.AirQuality, value)
    expect(concern(names[value]))
    test.wait_for_events()
  end
end, opts)

test.register_coroutine_test("Temperature and humidity are scaled", function()
  receive(TempMeas.attributes.MeasuredValue, 2320)
  expect(capabilities.temperatureMeasurement.temperature({ value = 23.2, unit = "C" }))
  test.wait_for_events()
  receive(TempMeas.attributes.MeasuredValue, -550)
  expect(capabilities.temperatureMeasurement.temperature({ value = -5.5, unit = "C" }))
  test.wait_for_events()
  receive(Humidity.attributes.MeasuredValue, 4650)
  expect(capabilities.relativeHumidityMeasurement.humidity(47))
end, opts)

test.register_coroutine_test("Dust is reported in whole numbers", function()
  receive(Pm25.attributes.MeasuredValue, float(17.9))
  expect(capabilities.fineDustSensor.fineDustLevel({ value = 18, unit = UGM3 }))
  expect(capabilities.dustSensor.fineDustLevel({ value = 18, unit = UGM3 }))
  test.wait_for_events()
  receive(Pm10.attributes.MeasuredValue, float(6))
  expect(capabilities.dustSensor.dustLevel({ value = 6, unit = UGM3 }))
end, opts)

test.register_coroutine_test("Gases keep four decimals", function()
  receive(CO.attributes.MeasuredValue, float(1.23456))
  expect(capabilities.carbonMonoxideMeasurement.carbonMonoxideLevel({ value = 1.2346, unit = "ppm" }))
  test.wait_for_events()
  receive(NO2.attributes.MeasuredValue, float(0.0213))
  expect(capabilities.nitrogenDioxideMeasurement.nitrogenDioxide({ value = 0.0213, unit = "ppm" }))
  test.wait_for_events()
  receive(Ozone.attributes.MeasuredValue, float(0.0457))
  expect(capabilities.ozoneMeasurement.ozone({ value = 0.0457, unit = "ppm" }))
end, opts)

test.register_coroutine_test("Every gas level is reported", function()
  local names = { [0] = "unknown", "good", "moderate", "unhealthy", "hazardous" }
  for value = 0, 4 do
    receive(CO.attributes.LevelValue, value)
    expect(capabilities.carbonMonoxideHealthConcern.carbonMonoxideHealthConcern(names[value]))
    test.wait_for_events()
    receive(NO2.attributes.LevelValue, value)
    expect(capabilities.nitrogenDioxideHealthConcern.nitrogenDioxideHealthConcern(names[value]))
    test.wait_for_events()
    receive(Ozone.attributes.LevelValue, value)
    expect(capabilities.ozoneHealthConcern.ozoneHealthConcern(names[value]))
    test.wait_for_events()
  end
end, opts)

test.register_coroutine_test("Null readings are ignored, not shown as 0", function()
  for _, cluster in ipairs({ TempMeas, Humidity, Pm25, Pm10, CO, NO2, Ozone }) do
    receive_null(cluster, cluster.attributes.MeasuredValue)
    test.wait_for_events()
  end
  -- The driver still handles the next real reading
  receive(TempMeas.attributes.MeasuredValue, 2320)
  expect(capabilities.temperatureMeasurement.temperature({ value = 23.2, unit = "C" }))
end, opts)

test.register_coroutine_test("Wireless update is sent once each time the setting goes from idle to start", function()
  test.wait_for_events()
  change_preferences({ wirelessUpdate = "start" })
  expect_update_command()
  test.wait_for_events()
  -- Another setting changing while it still says start
  change_preferences({ wirelessUpdate = "start", tempOffset = 1 })
  test.wait_for_events()
  change_preferences({ wirelessUpdate = "idle" })
  test.wait_for_events()
  change_preferences({ wirelessUpdate = "start" })
  expect_update_command()
end, opts)

test.register_coroutine_test("Install, driver switch and unrelated changes never start a wireless update", function()
  test.wait_for_events()
  test.socket.device_lifecycle:__queue_receive({ mock_device.id, "added" })
  test.wait_for_events()
  test.socket.device_lifecycle:__queue_receive({ mock_device.id, "driverSwitched" })
  mock_device:expect_metadata_update({ provisioning_state = "PROVISIONED" })
  test.wait_for_events()
  change_preferences({ tempOffset = 1 })
end, opts)

-- As after a hub restart with the setting left on start (init runs before every test)
local restarted = { min_api_version = 17, test_init = function()
  rawget(mock_device, "raw_st_data").preferences.wirelessUpdate = "start"
  test_init()
end }
test.register_coroutine_test("A hub restart with the setting left on start sends nothing", function()
  test.wait_for_events()
  change_preferences({ wirelessUpdate = "start", tempOffset = 1 })
end, restarted)

-- As when the device arrives from a driver that doesn't have the setting
local no_setting = { min_api_version = 17, test_init = function()
  rawget(mock_device, "raw_st_data").preferences.wirelessUpdate = nil
  test_init()
end }
test.register_coroutine_test("The setting first appearing as start sends nothing", function()
  test.wait_for_events()
  change_preferences({ wirelessUpdate = "start" })
end, no_setting)

test.run_registered_tests()
