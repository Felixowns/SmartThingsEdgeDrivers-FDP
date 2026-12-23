# Bluelink LAN Bridge (SmartThings Edge)

Hyundai Bluelink, Kia Connect (UVO) and Genesis vehicles in SmartThings, for any
region and powertrain that [hyundai_kia_connect_api](https://github.com/Hyundai-Kia-Connect/hyundai_kia_connect_api)
supports.

Edge drivers can only reach the local network, so a small Python bridge
(`bridge/bluelink_bridge.py`) talks to the manufacturer cloud and serves a LAN API.
The driver discovers every vehicle on the account and pushes/polls state like
the Ring LAN Bridge.

```
Car ⇄ Hyundai/Kia cloud ⇄ bluelink_bridge.py (Termux, PM2) ⇄ LAN ⇄ Hub (this driver)
```

## Profiles

Picked automatically from the car's powertrain (switches itself if it changes):

| Profile | Used for |
|---|---|
| `bluelink-vehicle-ice` | gas and hybrid (HEV) |
| `bluelink-vehicle-phev` | plug-in hybrid |
| `bluelink-vehicle-ev` | electric |

| Component | Capabilities | Notes |
|---|---|---|
| Vehicle (main) | `lock`, `vehicleEngine`, `vehicleFuelLevel`, `battery` (EV %), `vehicleRange`, `vehicleOdometer`, `vehicleInformation`, `refresh` | Engine start/stop = remote start with climate |
| Climate | `switch`, `vehicleHvac`, `vehicleHvacRemoteSwitch`, `temperatureMeasurement` | Switch uses the climate preferences |
| Charging / Charge port | `switch`, `doorControl` | EV and PHEV only |
| Doors, Trunk, Hood | `contactSensor` | Doors = open if any door is open |
| Windows | `contactSensor`, `vehicleWindowState` | Includes sunroof in the contact |
| Warnings | `vehicleWarning`, `vehicleTirePressureMonitor` | `supportedAttributes` lists what the car reports |
| 12V battery | `battery` | |
| At home | `presenceSensor` | Set home latitude/longitude in preferences |
| Flash hazard lights / Hazard lights + horn | `momentary` | |
| Wake car & refresh | `momentary` | Forces the car's modem to report, so use sparingly |

`vehicle*` capabilities are SmartThings **proposed** capabilities. The app's detail
view may not render all of them yet, so each has a standard capability alongside
it (lock, switch, contactSensor, battery). Values a car doesn't report are never emitted.

**Advanced climate:** from the Rules API you can call
`vehicleHvacRemoteSwitch.on` with an `hvacRemote` object to override preferences,
e.g. `{"temperature": 68, "defrost": true, "duration": 15, "frontLeftSeat": 8}`.

## Bridge setup (Termux + PM2)

1. In Termux:
   ```sh
   pkg update && pkg install python clang make libffi openssl rust
   pip install hyundai_kia_connect_api
   ```
   It needs Python 3.12 or newer (`python --version`). `rust`/`clang` are only there in case a
   dependency has to compile on the phone.
2. Copy the `bridge/` folder to the phone, e.g. `~/bluelink/`.
3. `cp config.example.json config.json`, fill it in, then `chmod 600 config.json`.

   | Key | Meaning |
   |---|---|
   | `username`, `password`, `pin` | Your Bluelink / Kia Connect login and app PIN |
   | `region` | `usa`, `canada`, `europe`, `europe-cci`, `australia`, `nz`, `india`, `china`, `brazil` |
   | `brand` | `hyundai`, `kia`, `genesis` |
   | `port` | LAN port (default 8081; the Ring bridge uses 8080) |
   | `api_key` | Optional shared secret. Set the same in the driver's **Bridge API key** preference. Recommended, because the bridge can unlock the car. |
   | `poll_minutes` | Cached reads from the cloud. These don't wake the car. |
   | `force_refresh_hours` | Auto-wake the car if data is older than this. `0` = off (default; protects the 12V battery and daily API limits) |
   | `min_force_refresh_minutes` | Floor between forced refreshes, including the button |
   | `exclude_vins` | VINs to hide |
4. Test it: `python bluelink_bridge.py`, then from another device
   `curl http://<phone-ip>:8081/api/states`.
5. Run under PM2:
   ```sh
   pm2 start bluelink_bridge.py --name bluelink --interpreter python
   pm2 save
   ```

The login token is cached in `.bluelink-token` next to the script. Delete it to force a fresh login.

**One-time codes (some regions/accounts):** if `GET /api/status` shows
`"otp_required": true`:
```sh
curl -X POST http://<phone-ip>:8081/api/otp/send   -d '{"method":"email"}'
curl -X POST http://<phone-ip>:8081/api/otp/verify -d '{"code":"123456"}'
```
(add `-H "X-Bridge-Key: <key>"` if you set `api_key`).

## Driver setup

1. `smartthings edge:drivers:package drivers/Unofficial/bluelink-lan-bridge`, then install it to your hub.
2. **Add device → Scan nearby**. Discovery uses `192.168.1.17:8081` by default. If your bridge
   is elsewhere, add a device first, fix **Bridge IP address/port** in its settings, and scan again.
3. Per vehicle settings: climate temperature/unit/duration/defrost, heated accessories, seat
   heat/vent, home location for **At home**, and (EV/PHEV) AC/DC charge limits.

## Bridge API

| Method | Path | Body |
|---|---|---|
| GET | `/api/status` | |
| GET | `/api/devices` | |
| GET | `/api/states` | |
| GET | `/api/vehicles/<id>` | |
| POST | `/api/subscribe` | `{"url": "http://hub:port/bluelink/event"}` |
| POST | `/api/vehicles/<id>/command` | `{"command": "...", "args": {...}}` |
| POST | `/api/refresh` | `{"id": "...", "force": false}` |
| POST | `/api/otp/send`, `/api/otp/verify` | `{"method": "email"}`, `{"code": "..."}` |

Commands: `lock`, `unlock`, `start_climate` (`temperature`, `unit`, `duration`, `defrost`,
`climate`, `heating`, `front_left_seat`, `front_right_seat`, `rear_left_seat`,
`rear_right_seat`, `steering_wheel`), `stop_climate`, `start_charge`, `stop_charge`,
`set_charge_limits` (`ac`, `dc`), `open_charge_port`, `close_charge_port`,
`hazard_lights`, `hazard_horn`.

Commands are queued and run one at a time. The bridge waits for the car to confirm
(where the region supports it), applies the expected state at once, holds it until the
car reports newer data, and re-reads the cache 45 s and 3 min later.

Seat values (where supported): 0 don't change, 1 on, 2 off, 3–5 cool low/med/high, 6–8 heat low/med/high.
Remote features depend on the car's model year, trim and telematics generation, so commands a car
doesn't support fail at the cloud, and the result is logged by both the bridge and the driver.
