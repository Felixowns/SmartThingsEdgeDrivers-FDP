# AirQino Air Quality (SmartThings Edge, Matter)

Edge driver for an ESP32-C6 (`AirQinoMatter` sketch) that listens to an AirQino air quality station and joins SmartThings as a Matter over Thread device. The hub needs a Thread border router.

**Status:** not tried on a hub or with the real device yet.

## What it shows in SmartThings

| Capability | Matter source |
|---|---|
| Air quality (Good to Hazardous) | Air Quality. The firmware works it out from PM2.5 and PM10 only |
| Fine dust (PM2.5) and dust (PM10), whole µg/m³ | PM2.5 / PM10 Concentration Measurement |
| Temperature, humidity | Temperature / Relative Humidity Measurement |
| CO, NO2 and ozone level | LevelValue of each gas cluster |
| CO, NO2 and ozone in ppm | MeasuredValue of each gas cluster |

A new reading arrives about every 5 minutes.

## Gases show Unknown on purpose

The AirQino's three gas numbers are raw sensor signals with no trusted conversion, so the firmware sends "no value" and the driver shows the level as Unknown with a blank ppm value. If the firmware gets a calibration and starts sending ppm, the values appear without a driver change.

The driver keeps four decimals (0.1 ppb). The stock Matter Sensor driver rounds gases to whole ppm, so normal NO2 and ozone would show as 0.

## When readings stop

After 20 minutes without data the firmware reports "no value". Air quality changes to Unknown, but the temperature, humidity and dust tiles keep their last reading, because SmartThings has no "unknown" for them.

## Wireless firmware updates

Needs firmware with the wireless update mode. In the SmartThings app, open the device, tap ⋮ then **Settings**, and change **Wireless firmware update** from Idle to **Start update mode**. The driver sends the Matter Identify command TriggerEffect with effect 0x0B (channel change), and the board restarts into its Wi-Fi update mode. The sensor is offline in SmartThings until it returns to Thread.

- It is sent once, only when the setting changes from Idle to Start. Installing, switching drivers or restarting the hub never sends it.
- Set it back to Idle afterwards. The next update needs a new change from Idle to Start.
- If nothing happens (for example, the sensor was offline), set Idle, then choose Start again.

## Install

From the repo root:

```
smartthings edge:drivers:package drivers/Unofficial/airqino-air-quality
smartthings edge:channels:assign          # pick your channel + this driver
smartthings edge:drivers:install          # pick your hub + this driver
smartthings edge:drivers:logcat           # pick this driver to watch it start
```

Then add the ESP32 in the SmartThings app as a Matter device.

### Fingerprint

Every Arduino-ESP32 Matter sketch shares the test VID/PID 0xFFF1 / 0x8000, so this driver matches the Air Quality Sensor device type (0x002C) instead. The stock Matter Sensor driver matches it too. If the hub picks that one, open the device, tap ⋮ then **Driver**, and choose **AirQino Air Quality**. With this driver installed, the hub may also pick it for other Matter air quality sensors.
