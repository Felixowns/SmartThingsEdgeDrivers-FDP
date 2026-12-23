# Landroid LAN Bridge (SmartThings Edge)

Worx Landroid robot mowers in SmartThings. Kress, LandXcape and Ferrex mowers use
the same Positec cloud and should work with `brand` set in the bridge config
(only Worx has been looked at so far).

Landroid mowers have no local API. They hold an MQTT connection to the Positec
cloud, and the phone app (and the Landroid DeskApp this is modeled on) talk to
them through it. Edge drivers can only reach the local network, so a small Python
bridge (`bridge/landroid_bridge.py`) keeps the cloud connection open and serves a
LAN API. The driver discovers every mower on the account and gets state pushed
to it, the same way as the Ring and Bluelink bridges.

```
Mower ⇄ Positec cloud (MQTT) ⇄ landroid_bridge.py (Termux, PM2) ⇄ LAN ⇄ Hub (this driver)
```

## Device

One device per mower, profile `landroid-mower`:

| Component | Capabilities | Notes |
|---|---|---|
| Mower (main) | `worldinside12377.mowerStatus`, `switch`, `battery`, `temperatureMeasurement`, `signalStrength`, `refresh` | Switch on = start mowing, off = go home. Switch shows on while the mower is out working. Temperature is the battery's. Refresh asks the mower to report now (once a minute at most). |
| Pause | `momentary` | Stops where it is |
| Edge cut | `momentary` | One border cut |
| Go home (blades off) | `momentary` | "Safe homing" |
| Party mode | `switch` | On = schedule paused until you turn it off |
| Lock | `lock` | The mower's PIN lock |
| Rain sensor | `waterSensor` | Wet / dry |

**Status** values: home, charging, mowing, goingHome, paused, idle, startSequence,
leavingHome, followingWire, searchingWire, searchingHome, borderCut, zoneSearch,
zoneTraining, lifted, trapped, bladeBlocked, offLimitsEscape, remoteControl, debug,
offline, unknown.

**Error** values: none, trapped, lifted, wireMissing, outsideWire, rainDelay,
closeDoorToMow, closeDoorToGoHome, bladeMotorFault, wheelMotorFault, trappedTimeout,
upsideDown, batteryLow, wireReversed, chargeError, homeFindTimeout, locked,
batteryTempError, dummyModel, batteryTrunkOpen, wireSync, unknown.

Both can be used as routine conditions (e.g. notify when Error is not "No error").

Setting: **Rain delay (minutes)** is sent to the mower when you change it.

## Bridge setup (Termux + PM2)

1. In Termux:
   ```sh
   pkg update && pkg install python
   pip install paho-mqtt
   ```
2. Copy the `bridge/` folder to the phone, e.g. `~/landroid/`.
3. `cp config.example.json config.json`, fill it in, then `chmod 600 config.json`.

   | Key | Meaning |
   |---|---|
   | `username`, `password` | Your Landroid app login |
   | `brand` | `worx`, `kress`, `landxcape`, `ferrex` |
   | `port` | LAN port (default 8082; Ring uses 8080, Bluelink 8081) |
   | `api_key` | Optional shared secret. Set the same in the driver's **Bridge API key** preference. Recommended, because the bridge can start the blades and unlock the mower. |
   | `rest_refresh_minutes` | How often the mower list / online flag is re-read from the REST API. Live status comes over MQTT and doesn't depend on this. `0` = only at startup. |
   | `min_poke_seconds` | Floor between "report now" requests per mower |
   | `exclude_serials` | Serial numbers to hide |
4. Test it: `python landroid_bridge.py`, then from another device
   `curl http://<phone-ip>:8082/api/states`.
5. Run under PM2:
   ```sh
   pm2 start landroid_bridge.py --name landroid --interpreter python
   pm2 save
   ```

The login token is cached in `.landroid-token` next to the script. Delete it to force a fresh login.

Positec temporarily blocks accounts that log in or call the API too often. The
bridge logs in once, refreshes the token only when it has to, and backs off after
errors, so don't restart it in a tight loop while testing.

## Driver setup

1. Create the custom capability (once per SmartThings account):
   ```sh
   cd drivers/Unofficial/landroid-lan-bridge
   smartthings capabilities:create -i capabilities/mowerStatus.json
   smartthings capabilities:presentation:create worldinside12377.mowerStatus 1 -i capabilities/mowerStatus.presentation.json
   ```
   If your namespace isn't `worldinside12377`, replace it in `profiles/landroid-mower.yaml`
   and `STATUS_CAP` in `src/init.lua`.
2. `smartthings edge:drivers:package drivers/Unofficial/landroid-lan-bridge`, then install it to your hub.
3. **Add device → Scan nearby**. Discovery uses `192.168.1.17:8082` by default. If your bridge
   is elsewhere, add a device first, fix **Bridge IP address/port** in its settings, and scan again.

## Bridge API

| Method | Path | Body |
|---|---|---|
| GET | `/api/status` | |
| GET | `/api/devices` | |
| GET | `/api/states` | |
| GET | `/api/mowers/<serial>` | |
| POST | `/api/subscribe` | `{"url": "http://hub:port/landroid/event"}` |
| POST | `/api/mowers/<serial>/command` | `{"command": "...", "args": {...}}` |
| POST | `/api/refresh` | `{"id": "<serial>"}` (omit `id` for all) |

Add `-H "X-Bridge-Key: <key>"` if you set `api_key`.

Commands: `start`, `pause`, `home`, `safe_home`, `edge_cut`, `lock`, `unlock`,
`party_on`, `party_off`, `party_timed` (`minutes`), `mow_once` (`minutes`, `edge`),
`set_rain_delay` (`minutes`), `zone_search`, `pause_over_wire`, `reset_log`, and
`raw` (`json`), which sends any JSON the DeskApp plugins send, for example:

```sh
curl -X POST http://<phone-ip>:8082/api/mowers/<serial>/command \
  -d '{"command":"raw","args":{"json":{"al":{"lvl":1,"t":60}}}}'    # auto-lock after 60 s
```

State also carries things the profile doesn't show yet: battery volts and charge
cycles, blade/work minutes, distance, torque, schedule extension and rain-delay
minutes left.
