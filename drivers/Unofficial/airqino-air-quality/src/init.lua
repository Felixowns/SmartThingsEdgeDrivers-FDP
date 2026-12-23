-- AirQino Air Quality
-- SmartThings Edge driver for the ESP32-C6 Matter over Thread bridge (AirQinoMatter sketch)
-- that listens to an AirQino air quality station.
--
-- The firmware exposes one Air Quality Sensor endpoint (0x002C) with these clusters:
--   AirQuality                     : overall level, worked out from PM2.5 / PM10 only
--   TemperatureMeasurement         : 0.01 C
--   RelativeHumidityMeasurement    : 0.01 %
--   PM2.5 / PM10 concentration     : ug/m3
--   CO / NO2 / ozone concentration : ppm, plus a level. The value is null and the level is
--                                    "unknown" until the firmware has a trusted calibration.
--
-- A null value means "no reading". Nothing is emitted for it, so it never shows up as 0.
--
-- Unlike the stock Matter Sensor driver, gases keep their decimals: normal NO2 and ozone are
-- well under 1 ppm and would otherwise round to 0.

local capabilities = require "st.capabilities"
local clusters     = require "st.matter.clusters"
local MatterDriver = require "st.matter.driver"
local log          = require "log"

local AirQuality = clusters.AirQuality
local Identify   = clusters.Identify
local TempMeas   = clusters.TemperatureMeasurement
local Humidity   = clusters.RelativeHumidityMeasurement
local Pm25       = clusters.Pm25ConcentrationMeasurement
local Pm10       = clusters.Pm10ConcentrationMeasurement
local CO         = clusters.CarbonMonoxideConcentrationMeasurement
local NO2        = clusters.NitrogenDioxideConcentrationMeasurement
local Ozone      = clusters.OzoneConcentrationMeasurement

local TAG  = "[airqino] "
local UGM3 = "μg/m^3"

-- Matter AirQualityEnum -> SmartThings health concern
local AIR_QUALITY = {
  [0] = "unknown", [1] = "good", [2] = "moderate", [3] = "slightlyUnhealthy",
  [4] = "unhealthy", [5] = "veryUnhealthy", [6] = "hazardous",
}
local AIR_QUALITY_VALUES = {
  "unknown", "good", "moderate", "slightlyUnhealthy", "unhealthy", "veryUnhealthy", "hazardous",
}

-- Matter LevelValueEnum -> SmartThings health concern
local LEVEL = { [0] = "unknown", [1] = "good", [2] = "moderate", [3] = "unhealthy", [4] = "hazardous" }
local LEVEL_VALUES = { "unknown", "good", "moderate", "unhealthy", "hazardous" }

-- Everything the driver subscribes to and reads on refresh
local ATTRIBUTES = {
  { AirQuality, "AirQuality" },
  { TempMeas,   "MeasuredValue" },
  { Humidity,   "MeasuredValue" },
  { Pm25,       "MeasuredValue" },
  { Pm10,       "MeasuredValue" },
  { CO,         "MeasuredValue" },
  { CO,         "LevelValue" },
  { NO2,        "MeasuredValue" },
  { NO2,        "LevelValue" },
  { Ozone,      "MeasuredValue" },
  { Ozone,      "LevelValue" },
}

----------------------------------------------------------------------
-- subscribe / refresh
----------------------------------------------------------------------

local function send_all(device, kind)
  local req
  for _, a in ipairs(ATTRIBUTES) do
    local cluster, attr = a[1], a[1].attributes[a[2]]
    for _, ep in ipairs(device:get_endpoints(cluster.ID) or {}) do
      local ib = (kind == "subscribe") and attr:subscribe(device, ep) or attr:read(device, ep)
      if req == nil then req = ib else req:merge(ib) end
    end
  end
  if req then
    device:send(req)
  else
    log.warn(TAG .. "no air quality clusters found on this device")
  end
end

----------------------------------------------------------------------
-- attribute handlers
----------------------------------------------------------------------

-- Rounds to `decimals` places. The capabilities don't accept negative concentrations.
local function clean(v, decimals)
  local m = 10 ^ decimals
  return math.max(0, math.floor(v * m + 0.5) / m)
end

local function air_quality_handler(driver, device, ib, response)
  local level = AIR_QUALITY[ib.data.value]
  if level == nil then return end
  device:emit_event(capabilities.airQualityHealthConcern.airQualityHealthConcern(level))
end

local function temperature_handler(driver, device, ib, response)
  local v = ib.data.value
  if v == nil then return end
  device:emit_event(capabilities.temperatureMeasurement.temperature({ value = v / 100.0, unit = "C" }))
end

local function humidity_handler(driver, device, ib, response)
  local v = ib.data.value
  if v == nil then return end
  device:emit_event(capabilities.relativeHumidityMeasurement.humidity(math.floor(v / 100.0 + 0.5)))
end

-- SmartThings only accepts whole numbers for dust
local function pm25_handler(driver, device, ib, response)
  local v = ib.data.value
  if v == nil then return end
  local event = { value = math.floor(clean(v, 0)), unit = UGM3 }
  device:emit_event(capabilities.fineDustSensor.fineDustLevel(event))
  -- dustSensor has its own PM2.5 field, which would stay blank otherwise
  device:emit_event(capabilities.dustSensor.fineDustLevel(event))
end

local function pm10_handler(driver, device, ib, response)
  local v = ib.data.value
  if v == nil then return end
  device:emit_event(capabilities.dustSensor.dustLevel({ value = math.floor(clean(v, 0)), unit = UGM3 }))
end

-- The firmware reports gases in ppm. Four decimals = 0.1 ppb.
local function gas_value_handler(attribute)
  return function(driver, device, ib, response)
    local v = ib.data.value
    if v == nil then return end
    device:emit_event(attribute({ value = clean(v, 4), unit = "ppm" }))
  end
end

local function gas_level_handler(attribute)
  return function(driver, device, ib, response)
    local level = LEVEL[ib.data.value]
    if level == nil then return end
    device:emit_event(attribute(level))
  end
end

----------------------------------------------------------------------
-- lifecycle
----------------------------------------------------------------------

local function device_init(driver, device)
  local hide = { visibility = { displayed = false } }
  device:emit_event(capabilities.airQualityHealthConcern.supportedAirQualityValues(AIR_QUALITY_VALUES, hide))
  device:emit_event(capabilities.carbonMonoxideHealthConcern.supportedCarbonMonoxideValues(LEVEL_VALUES, hide))
  device:emit_event(capabilities.nitrogenDioxideHealthConcern.supportedNitrogenDioxideValues(LEVEL_VALUES, hide))
  device:emit_event(capabilities.ozoneHealthConcern.supportedOzoneValues(LEVEL_VALUES, hide))
  send_all(device, "subscribe")
end

local function handle_refresh(driver, device, cmd)
  send_all(device, "read")
end

-- Restarts the board into its Wi-Fi update mode. The firmware listens for this Identify effect.
local function start_wireless_update(device)
  local endpoint = device:get_endpoints(Identify.ID)[1]
  if endpoint == nil then
    log.warn(TAG .. "wireless update not sent: the device has no Identify cluster")
    return
  end
  log.info(TAG .. "asking the board to restart into wireless update mode")
  device:send(Identify.server.commands.TriggerEffect(device, endpoint,
    Identify.types.EffectIdentifierEnum.CHANNEL_CHANGE, Identify.types.EffectVariantEnum.DEFAULT))
end

-- Fires only when the setting is seen going from "idle" to "start". An unknown old value (install,
-- driver switch, profile update) never counts, and init doesn't look at the setting at all.
local function device_info_changed(driver, device, event, args)
  local old = ((args.old_st_store or {}).preferences or {}).wirelessUpdate
  if old == "idle" and device.preferences.wirelessUpdate == "start" then
    start_wireless_update(device)
  end
end

----------------------------------------------------------------------
-- driver
----------------------------------------------------------------------

local function gas_handlers(cluster, value_attribute, level_attribute)
  return {
    [cluster.attributes.MeasuredValue.ID] = gas_value_handler(value_attribute),
    [cluster.attributes.LevelValue.ID]    = gas_level_handler(level_attribute),
  }
end

local driver = MatterDriver("airqino-air-quality", {
  lifecycle_handlers = {
    init = device_init,
    infoChanged = device_info_changed,
  },
  matter_handlers = {
    attr = {
      [AirQuality.ID] = { [AirQuality.attributes.AirQuality.ID] = air_quality_handler },
      [TempMeas.ID]   = { [TempMeas.attributes.MeasuredValue.ID] = temperature_handler },
      [Humidity.ID]   = { [Humidity.attributes.MeasuredValue.ID] = humidity_handler },
      [Pm25.ID]       = { [Pm25.attributes.MeasuredValue.ID] = pm25_handler },
      [Pm10.ID]       = { [Pm10.attributes.MeasuredValue.ID] = pm10_handler },
      [CO.ID] = gas_handlers(CO,
        capabilities.carbonMonoxideMeasurement.carbonMonoxideLevel,
        capabilities.carbonMonoxideHealthConcern.carbonMonoxideHealthConcern),
      [NO2.ID] = gas_handlers(NO2,
        capabilities.nitrogenDioxideMeasurement.nitrogenDioxide,
        capabilities.nitrogenDioxideHealthConcern.nitrogenDioxideHealthConcern),
      [Ozone.ID] = gas_handlers(Ozone,
        capabilities.ozoneMeasurement.ozone,
        capabilities.ozoneHealthConcern.ozoneHealthConcern),
    },
  },
  capability_handlers = {
    [capabilities.refresh.ID] = {
      [capabilities.refresh.commands.refresh.NAME] = handle_refresh,
    },
  },
  supported_capabilities = {
    capabilities.airQualityHealthConcern,
    capabilities.fineDustSensor,
    capabilities.dustSensor,
    capabilities.temperatureMeasurement,
    capabilities.relativeHumidityMeasurement,
    capabilities.carbonMonoxideHealthConcern,
    capabilities.carbonMonoxideMeasurement,
    capabilities.nitrogenDioxideHealthConcern,
    capabilities.nitrogenDioxideMeasurement,
    capabilities.ozoneHealthConcern,
    capabilities.ozoneMeasurement,
    capabilities.refresh,
  },
})

log.info(TAG .. "AirQino Air Quality driver starting")
driver:run()
