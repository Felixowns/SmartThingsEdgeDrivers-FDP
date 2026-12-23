#!/usr/bin/env python3
"""Landroid LAN Bridge

Worx Landroid (and Kress / LandXcape / Ferrex) mowers only talk to the Positec
cloud: a REST API for login and the mower list, and AWS IoT MQTT for live
status and commands. SmartThings Edge drivers can only reach the LAN, so this
bridge keeps the cloud session open and serves a small local HTTP API that the
landroid-lan-bridge driver uses.

    Mower <-> Positec cloud (MQTT) <-> landroid_bridge.py <-> LAN <-> hub driver

Protocol details (endpoints, client ids, MQTT login, command JSON) follow what
the Landroid DeskApp (AvaDeskApp) does.

Needs: Python 3.9+, paho-mqtt  (pip install paho-mqtt)
Run:   python landroid_bridge.py        (config.json next to this file)
"""

import json
import logging
import os
import random
import re
import ssl
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VERSION = "1.0.0"
HERE = os.path.dirname(os.path.abspath(__file__))
CONFIG_FILE = os.environ.get("LANDROID_CONFIG", os.path.join(HERE, "config.json"))
TOKEN_FILE = os.path.join(HERE, ".landroid-token")

log = logging.getLogger("landroid")

# brand -> (client id prefix, login host, API base, OAuth client id)
BRANDS = {
    "worx": ("WX", "https://id.worx.com/", "https://api.worxlandroid.com/api/v2/",
             "013132A8-DB34-4101-B993-3C8348EA0EBC"),
    "kress": ("KR", "https://id.kress.com/", "https://api.kress-robotik.com/api/v2/",
              "62FA25FB-3509-4778-A835-D5C50F4E5D88"),
    "landxcape": ("LX", "https://id.landxcape-services.com/", "https://api.landxcape-services.com/api/v2/",
                  "4F1B89F0-230F-410A-8436-D9610103A2A4"),
    "ferrex": ("SM", "https://id.watermelon.smartmower.cloud/", "https://api.watermelon.smartmower.cloud/api/v2/",
               "AFD0DA53-FC0C-49FA-9A8F-1C2342F95E3E"),
}

DEFAULTS = {
    "brand": "worx",
    "port": 8082,
    "api_key": "",
    "rest_refresh_minutes": 30,   # mower list / online flag / counters from the REST API
    "min_poke_seconds": 60,       # floor between "report now" requests per mower
    "exclude_serials": [],
    "log_level": "INFO",
}

# dat.ls -> status key (keys are the enum of the mowerStatus capability)
STATUS = {
    0: "idle", 1: "home", 2: "startSequence", 3: "leavingHome", 4: "followingWire",
    5: "searchingHome", 6: "searchingWire", 7: "mowing", 8: "lifted", 9: "trapped",
    10: "bladeBlocked", 11: "debug", 12: "remoteControl", 13: "offLimitsEscape",
    30: "goingHome", 31: "zoneTraining", 32: "borderCut", 33: "zoneSearch", 34: "paused",
}
# dat.le -> error key
ERRORS = {
    0: "none", 1: "trapped", 2: "lifted", 3: "wireMissing", 4: "outsideWire", 5: "rainDelay",
    6: "closeDoorToMow", 7: "closeDoorToGoHome", 8: "bladeMotorFault", 9: "wheelMotorFault",
    10: "trappedTimeout", 11: "upsideDown", 12: "batteryLow", 13: "wireReversed",
    14: "chargeError", 15: "homeFindTimeout", 16: "locked", 17: "batteryTempError",
    18: "dummyModel", 19: "batteryTrunkOpen", 20: "wireSync",
}
# Mower is out working (drives the main on/off switch)
ACTIVE = {"startSequence", "leavingHome", "followingWire", "searchingWire", "mowing", "lifted",
          "trapped", "bladeBlocked", "remoteControl", "offLimitsEscape", "zoneTraining",
          "borderCut", "zoneSearch"}

# command name -> payload sent to <command_in>
SIMPLE_COMMANDS = {
    "start": {"cmd": 1},
    "pause": {"cmd": 2},
    "home": {"cmd": 3},
    "zone_search": {"cmd": 4},
    "lock": {"cmd": 5},
    "unlock": {"cmd": 6},
    "reset_log": {"cmd": 7},
    "pause_over_wire": {"cmd": 8},
    "safe_home": {"cmd": 9},
    "party_on": {"sc": {"m": 2, "distm": 0}},
    "party_off": {"sc": {"m": 1, "distm": 0}},
    "edge_cut": {"sc": {"ots": {"bc": 1, "wtm": 0}}},
}


class BridgeError(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


def load_config():
    cfg = dict(DEFAULTS)
    try:
        with open(CONFIG_FILE, encoding="utf-8") as f:
            cfg.update(json.load(f))
    except FileNotFoundError:
        raise SystemExit("config.json not found: copy config.example.json to config.json and fill it in")
    except ValueError as e:
        raise SystemExit("config.json is not valid JSON: %s" % e)
    cfg["brand"] = str(cfg.get("brand", "worx")).lower()
    if cfg["brand"] not in BRANDS:
        raise SystemExit("brand must be one of: " + ", ".join(sorted(BRANDS)))
    if not cfg.get("username") or not cfg.get("password"):
        raise SystemExit("config.json needs username and password")
    return cfg


def _num(v):
    return v if isinstance(v, (int, float)) and not isinstance(v, bool) else None


def _int(v):
    n = _num(v)
    return int(n) if n is not None else None


def prune(obj):
    """Drop None values so the driver only sees what the mower reported."""
    if isinstance(obj, dict):
        out = {k: prune(v) for k, v in obj.items()}
        return {k: v for k, v in out.items() if v is not None and v != {}}
    return obj


def normalize(payload, base=None):
    """Mower payload {"cfg": {...}, "dat": {...}} -> flat state for the driver.

    Partial payloads (the activity log leaves fields out) only update what they
    contain, so `base` (the previous state) is carried forward.
    """
    state = dict(base or {})
    if not isinstance(payload, dict):
        return state
    cfg = payload.get("cfg") if isinstance(payload.get("cfg"), dict) else {}
    dat = payload.get("dat") if isinstance(payload.get("dat"), dict) else {}

    ls, le = _int(dat.get("ls")), _int(dat.get("le"))
    bt = dat.get("bt") if isinstance(dat.get("bt"), dict) else {}
    charging = _int(bt.get("c"))
    if ls is not None:
        status = STATUS.get(ls, "unknown")
        state["status_code"] = ls
        state["home"] = status == "home"
        state["active"] = status in ACTIVE
        if status == "home" and charging == 1:
            status = "charging"
        state["status"] = status
    if le is not None:
        state["error_code"] = le
        state["error"] = ERRORS.get(le, "unknown")

    battery = dict(state.get("battery") or {})
    for key, src in (("percent", "p"), ("temp_c", "t"), ("volts", "v"), ("cycles", "nr")):
        if _num(bt.get(src)) is not None:
            battery[key] = bt[src]
    if charging is not None:
        battery["charging"] = charging == 1
        battery["charge_error"] = charging == 2
    if battery:
        state["battery"] = battery

    if _int(dat.get("lk")) is not None:
        state["locked"] = dat["lk"] == 1
    if _num(dat.get("rsi")) is not None:
        state["rssi"] = dat["rsi"]
    if dat.get("fw") is not None:
        state["firmware"] = str(dat["fw"])
    if isinstance(dat.get("mac"), str):
        state["mac"] = dat["mac"]

    rain = dict(state.get("rain") or {})
    r = dat.get("rain") if isinstance(dat.get("rain"), dict) else {}
    if _int(r.get("s")) is not None:
        rain["wet"] = r["s"] == 1
    if _int(r.get("cnt")) is not None:
        rain["minutes_left"] = r["cnt"]
    if _int(cfg.get("rd")) is not None:
        rain["delay"] = cfg["rd"]
    if rain:
        state["rain"] = rain

    sc = cfg.get("sc") if isinstance(cfg.get("sc"), dict) else {}
    if _int(sc.get("m")) is not None:
        # 1 = schedule runs; 2 = party mode (schedule paused); 0 = paused for distm minutes
        state["schedule_mode"] = sc["m"]
        state["party_mode"] = sc["m"] == 2 or (sc["m"] == 0 and (_int(sc.get("distm")) or 0) > 0)
    if _int(sc.get("p")) is not None:
        state["schedule_extension"] = sc["p"]
    if _int(cfg.get("tq")) is not None:
        state["torque"] = cfg["tq"]

    st = dat.get("st") if isinstance(dat.get("st"), dict) else {}
    stats = dict(state.get("stats") or {})
    for key, src in (("blade_minutes", "b"), ("distance_m", "d"), ("work_minutes", "wt")):
        if _num(st.get(src)) is not None:
            stats[key] = st[src]
    if stats:
        state["stats"] = stats

    if isinstance(cfg.get("dt"), str) and isinstance(cfg.get("tm"), str):
        state["mower_time"] = cfg["dt"] + " " + cfg["tm"]
    state["updated"] = datetime.now(timezone.utc).isoformat(timespec="seconds")
    return prune(state)


def mqtt_username(access_token):
    """AWS IoT custom authorizer login: JWT header.payload plus its signature."""
    parts = access_token.replace("_", "/").replace("-", "+").split(".")
    if len(parts) != 3:
        raise BridgeError(500, "access token is not a JWT")
    return "da?jwt=%s.%s&x-amz-customauthorizer-signature=%s" % (parts[0], parts[1], parts[2])


class Cloud:
    """Positec REST API: OAuth login, token refresh, mower list."""

    def __init__(self, cfg):
        self.cfg = cfg
        self.prefix, self.login_url, self.api_url, self.client_id = BRANDS[cfg["brand"]]
        self.lock = threading.Lock()
        self.token = self._load()

    def _load(self):
        try:
            with open(TOKEN_FILE, encoding="utf-8") as f:
                tok = json.load(f)
            if tok.get("username") == self.cfg["username"] and tok.get("brand") == self.cfg["brand"]:
                return tok
        except (OSError, ValueError):
            pass
        return {}

    def _save(self):
        try:
            fd = os.open(TOKEN_FILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(self.token, f)
        except OSError as e:
            log.warning("could not save token: %s", e)

    @property
    def app_uuid(self):
        if not self.token.get("uuid"):
            self.token["uuid"] = str(uuid.uuid4())
        return self.token["uuid"]

    def _http(self, method, url, form=None, bearer=None):
        headers = {"Accept": "application/json", "User-Agent": "landroid-lan-bridge/" + VERSION}
        data = None
        if form is not None:
            data = urllib.parse.urlencode(form).encode()
            headers["Content-Type"] = "application/x-www-form-urlencoded"
        if bearer:
            headers["Authorization"] = "Bearer " + bearer
        req = urllib.request.Request(url, data=data, method=method, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                return resp.status, json.loads(resp.read() or b"null")
        except urllib.error.HTTPError as e:
            body = e.read()
            try:
                return e.code, json.loads(body)
            except ValueError:
                return e.code, {"error": body[:200].decode("utf-8", "replace")}

    def _oauth(self, form):
        form = dict(form, client_id=self.client_id, scope="*")
        code, body = self._http("POST", self.login_url + "oauth/token", form=form)
        if code != 200 or not isinstance(body, dict) or "access_token" not in body:
            desc = body.get("error_description") or body.get("error") if isinstance(body, dict) else body
            raise BridgeError(code, "login failed: %s" % desc)
        self.token.update({
            "username": self.cfg["username"], "brand": self.cfg["brand"],
            "access_token": body["access_token"],
            "refresh_token": body.get("refresh_token", self.token.get("refresh_token")),
            "expires_at": time.time() + int(body.get("expires_in", 3600)),
        })
        self.app_uuid  # make sure it's stored with the token
        self._save()

    def access_token(self, force=False):
        """A valid access token: cached, refreshed, or from a fresh login."""
        with self.lock:
            tok = self.token
            if not force and tok.get("access_token") and tok.get("expires_at", 0) - time.time() > 300:
                return tok["access_token"]
            if tok.get("refresh_token"):
                try:
                    self._oauth({"grant_type": "refresh_token", "refresh_token": tok["refresh_token"]})
                    log.info("token refreshed")
                    return self.token["access_token"]
                except BridgeError as e:
                    log.info("refresh token rejected (%s), logging in again", e)
            self._oauth({"grant_type": "password", "username": self.cfg["username"],
                         "password": self.cfg["password"]})
            log.info("logged in as %s", self.cfg["username"])
            return self.token["access_token"]

    def get(self, path):
        code, body = self._http("GET", self.api_url + path, bearer=self.access_token())
        if code == 401:
            code, body = self._http("GET", self.api_url + path, bearer=self.access_token(force=True))
        if code != 200:
            raise BridgeError(code, "GET %s -> %s" % (path, code))
        return body


class Bridge:
    def __init__(self, cfg):
        self.cfg = cfg
        self.cloud = Cloud(cfg)
        self.lock = threading.RLock()
        self.mowers = {}        # serial -> info (name, topics, model, ...)
        self.states = {}        # serial -> normalized state
        self.by_topic = {}      # command_out topic -> serial
        self.subscribers = set()
        self.clients = {}       # mqtt endpoint -> paho client
        self.connected = {}     # mqtt endpoint -> bool
        self.last_poke = {}
        self.models = {}
        self.status = "starting"
        self.last_error = None

    # -- mower list ---------------------------------------------------------

    def load_mowers(self):
        items = self.cloud.get("product-items?status=1")
        if not isinstance(items, list):
            raise BridgeError(502, "unexpected product list")
        if not self.models:
            try:
                self.models = {p["id"]: p for p in self.cloud.get("products") if isinstance(p, dict) and "id" in p}
            except Exception as e:  # model names are only cosmetic
                log.debug("product catalogue not loaded: %s", e)
        excluded = {str(s) for s in self.cfg.get("exclude_serials") or []}
        with self.lock:
            for it in items:
                serial = str(it.get("serial_number") or "")
                topics = it.get("mqtt_topics") or {}
                if not serial or serial in excluded:
                    continue
                if not it.get("mqtt_endpoint") or not topics.get("command_in") or not topics.get("command_out"):
                    log.warning("%s has no MQTT topics, skipped", it.get("name") or serial)
                    continue
                model = self.models.get(it.get("product_id")) or {}
                self.mowers[serial] = {
                    "id": serial, "name": it.get("name") or "Landroid", "mac": it.get("mac_address"),
                    "user_id": it.get("user_id"), "endpoint": it["mqtt_endpoint"],
                    "command_in": topics["command_in"], "command_out": topics["command_out"],
                    "model": model.get("code") or model.get("default_name") or "Landroid",
                    "firmware": it.get("firmware_version"), "capabilities": it.get("capabilities") or [],
                }
                self.by_topic[topics["command_out"]] = serial
                state = dict(self.states.get(serial) or {})
                state["online"] = bool(it.get("online", True))
                last = it.get("last_status") if isinstance(it.get("last_status"), dict) else {}
                if "status" not in state and isinstance(last.get("payload"), dict):
                    state = normalize(last["payload"], state)
                self.states[serial] = state
        log.info("mowers: %s", ", ".join("%s (%s)" % (m["name"], s) for s, m in self.mowers.items()) or "none")

    def device_list(self):
        with self.lock:
            return [{"id": s, "name": m["name"], "model": m["model"], "mac": m["mac"],
                     "firmware": m["firmware"], "brand": self.cfg["brand"]} for s, m in self.mowers.items()]

    # -- MQTT ---------------------------------------------------------------

    def _user_id(self):
        for m in self.mowers.values():
            if m.get("user_id"):
                return m["user_id"]
        return self.cloud.get("users/me")["id"]

    def start_mqtt(self):
        import paho.mqtt.client as mqtt

        endpoints = {m["endpoint"] for m in self.mowers.values()}
        user_id = self._user_id()
        for endpoint in endpoints - set(self.clients):
            client_id = "%s/USER/%s/st-bridge/%s" % (self.cloud.prefix, user_id, self.cloud.app_uuid)
            try:  # paho-mqtt 2.x
                client = mqtt.Client(mqtt.CallbackAPIVersion.VERSION1, client_id=client_id,
                                     clean_session=True, protocol=mqtt.MQTTv311)
            except AttributeError:  # paho-mqtt 1.x
                client = mqtt.Client(client_id=client_id, clean_session=True, protocol=mqtt.MQTTv311)
            ctx = ssl.create_default_context()
            ctx.set_alpn_protocols(["mqtt"])     # custom-auth MQTT on port 443 needs this
            client.tls_set_context(ctx)
            client.username_pw_set(mqtt_username(self.cloud.access_token()))
            client.reconnect_delay_set(min_delay=5, max_delay=300)
            client.user_data_set(endpoint)
            client.on_connect = self._on_connect
            client.on_disconnect = self._on_disconnect
            client.on_message = self._on_message
            self.clients[endpoint] = client
            self.connected[endpoint] = False
            log.info("connecting to %s", endpoint)
            client.connect_async(endpoint, 443, keepalive=45)
            client.loop_start()

    def _on_connect(self, client, endpoint, flags, rc):
        if rc != 0:
            log.warning("MQTT %s refused the connection (rc=%s)", endpoint, rc)
            self.last_error = "MQTT connection refused (rc=%s)" % rc
            self._renew_login(client, force=True)
            return
        self.connected[endpoint] = True
        self.status = "ok"
        self.last_error = None
        log.info("MQTT connected to %s", endpoint)
        with self.lock:
            mine = [m for m in self.mowers.values() if m["endpoint"] == endpoint]
        for m in mine:
            client.subscribe(m["command_out"], qos=1)
        # Ask each mower for a fresh report
        for m in mine:
            try:
                self.poke(m["id"], force=True)
            except BridgeError:
                pass

    def _on_disconnect(self, client, endpoint, rc):
        if self.connected.get(endpoint):
            log.warning("MQTT %s disconnected (rc=%s); reconnecting", endpoint, rc)
        self.connected[endpoint] = False
        if not any(self.connected.values()):
            self.status = "disconnected"
        # paho reconnects by itself; make sure it does so with a token that's still valid
        self._renew_login(client)

    def _renew_login(self, client, force=False):
        try:
            client.username_pw_set(mqtt_username(self.cloud.access_token(force=force)))
        except Exception as e:
            self.last_error = str(e)
            log.error("could not renew the login: %s", e)

    def _on_message(self, client, endpoint, msg):
        serial = self.by_topic.get(msg.topic)
        if not serial:
            return
        try:
            payload = json.loads(msg.payload)
        except ValueError:
            log.debug("non-JSON message on %s", msg.topic)
            return
        with self.lock:
            state = normalize(payload, self.states.get(serial))
            state["online"] = True
            self.states[serial] = state
        log.debug("%s: %s / %s", self.mowers[serial]["name"], state.get("status"), state.get("error"))
        self.push(serial, state)

    def publish(self, serial, body):
        m = self.mowers.get(serial)
        if not m:
            raise BridgeError(404, "unknown mower")
        client = self.clients.get(m["endpoint"])
        if not client or not self.connected.get(m["endpoint"]):
            raise BridgeError(503, "not connected to the mower cloud")
        now = datetime.now()
        message = {"id": random.randint(1024, 65535), "sn": serial, "lg": "en",
                   "tm": now.strftime("%H:%M:%S"), "dt": now.strftime("%d/%m/%Y")}
        message.update(body)
        info = client.publish(m["command_in"], json.dumps(message, separators=(",", ":")), qos=1)
        if info.rc != 0:
            raise BridgeError(502, "publish failed (rc=%s)" % info.rc)
        log.info("%s <- %s", m["name"], json.dumps(body, separators=(",", ":")))

    def poke(self, serial, force=False):
        """Ask the mower to report now (an empty command). Rate limited."""
        now = time.time()
        if not force and now - self.last_poke.get(serial, 0) < float(self.cfg["min_poke_seconds"]):
            return False
        self.last_poke[serial] = now
        self.publish(serial, {})
        return True

    # -- commands -----------------------------------------------------------

    def command(self, serial, name, args):
        args = args if isinstance(args, dict) else {}
        if name in SIMPLE_COMMANDS:
            body = SIMPLE_COMMANDS[name]
        elif name == "party_timed":       # pause the schedule for N minutes
            body = {"sc": {"m": 0, "distm": self._minutes(args, 1, 1440)}}
        elif name == "mow_once":          # one-time mow; edge=true cuts the border first
            body = {"sc": {"ots": {"bc": 1 if args.get("edge") else 0, "wtm": self._minutes(args, 10, 720)}}}
        elif name == "set_rain_delay":
            body = {"rd": self._minutes(args, 0, 750)}
        elif name == "raw":               # anything the DeskApp can send
            body = args.get("json")
            if isinstance(body, str):
                try:
                    body = json.loads(body)
                except ValueError:
                    raise BridgeError(400, "json is not valid JSON")
            if not isinstance(body, dict):
                raise BridgeError(400, "raw needs args.json (an object)")
        else:
            raise BridgeError(400, "unknown command: %s" % name)
        self.publish(serial, body)

    @staticmethod
    def _minutes(args, low, high):
        try:
            minutes = int(args.get("minutes"))
        except (TypeError, ValueError):
            raise BridgeError(400, "args.minutes is required")
        if not low <= minutes <= high:
            raise BridgeError(400, "minutes must be %d-%d" % (low, high))
        return minutes

    # -- push to the hub ----------------------------------------------------

    def subscribe(self, url):
        with self.lock:
            self.subscribers.add(url)

    def push(self, serial, state):
        with self.lock:
            urls = list(self.subscribers)
        body = json.dumps({"id": serial, "state": state}).encode()
        for url in urls:
            threading.Thread(target=self._post, args=(url, body), daemon=True).start()

    def _post(self, url, body):
        req = urllib.request.Request(url, data=body, method="POST",
                                     headers={"Content-Type": "application/json"})
        try:
            urllib.request.urlopen(req, timeout=5).close()
        except Exception as e:
            log.debug("push to %s failed (%s), dropping subscriber", url, e)
            with self.lock:
                self.subscribers.discard(url)   # the driver re-subscribes every minute

    # -- background ---------------------------------------------------------

    def run(self):
        delay = 30
        while True:
            try:
                self.load_mowers()
                self.start_mqtt()
                break
            except Exception as e:
                self.status = "error"
                self.last_error = str(e)
                log.error("startup failed: %s (retry in %ds)", e, delay)
                time.sleep(delay)
                delay = min(delay * 2, 1800)    # back off: the cloud blocks accounts that hammer it
        minutes = float(self.cfg["rest_refresh_minutes"])
        while minutes > 0:
            time.sleep(max(minutes, 10) * 60)
            try:
                self.load_mowers()
                self.start_mqtt()               # picks up mowers on a new endpoint
                for serial, state in list(self.states.items()):
                    self.push(serial, state)
            except Exception as e:
                log.warning("mower list refresh failed: %s", e)


BRIDGE = None
MOWER_RE = re.compile(r"^/api/mowers/([^/]+)(/command)?$")


class Handler(BaseHTTPRequestHandler):
    server_version = "LandroidBridge/" + VERSION

    def log_message(self, fmt, *args):
        log.debug("%s %s", self.address_string(), fmt % args)

    def _send(self, code, obj=None):
        body = json.dumps(obj if obj is not None else {}).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _authorized(self):
        key = BRIDGE.cfg.get("api_key")
        if key and self.headers.get("X-Bridge-Key") != key:
            self._send(401, {"error": "bad or missing X-Bridge-Key"})
            return False
        return True

    def _body(self):
        length = int(self.headers.get("Content-Length") or 0)
        if length <= 0 or length > 64 * 1024:
            return {}
        try:
            data = json.loads(self.rfile.read(length) or b"{}")
            return data if isinstance(data, dict) else {}
        except ValueError:
            return {}

    def do_GET(self):
        if not self._authorized():
            return
        path = self.path.split("?")[0]
        b = BRIDGE
        if path == "/api/status":
            return self._send(200, {"status": b.status, "error": b.last_error, "mowers": len(b.mowers),
                                    "mqtt": b.connected, "version": VERSION})
        if path == "/api/devices":
            return self._send(200, b.device_list())
        if path == "/api/states":
            return self._send(200, b.states)
        m = MOWER_RE.match(path)
        if m and not m.group(2):
            st = b.states.get(m.group(1))
            return self._send(200, st) if st is not None else self._send(404, {"error": "unknown mower"})
        self._send(404, {"error": "not found"})

    def do_POST(self):
        if not self._authorized():
            return
        path = self.path.split("?")[0]
        data = self._body()
        b = BRIDGE
        try:
            if path == "/api/subscribe":
                url = data.get("url")
                if not isinstance(url, str) or not re.match(r"^http://[\d.]+:\d+/", url):
                    return self._send(400, {"error": "url must be http://<ip>:<port>/..."})
                b.subscribe(url)
                return self._send(200, {"success": True})
            if path == "/api/refresh":
                ids = [data["id"]] if data.get("id") else list(b.mowers)
                sent = [s for s in ids if b.poke(str(s))]
                return self._send(200, {"requested": sent})
            m = MOWER_RE.match(path)
            if m and m.group(2):
                b.command(m.group(1), data.get("command"), data.get("args"))
                return self._send(200, {"sent": True})
        except BridgeError as e:
            return self._send(e.code if 400 <= e.code < 600 else 500, {"error": str(e)})
        except Exception as e:
            log.exception("request failed")
            return self._send(500, {"error": str(e)})
        self._send(404, {"error": "not found"})


def main():
    global BRIDGE
    cfg = load_config()
    logging.basicConfig(level=getattr(logging, str(cfg["log_level"]).upper(), logging.INFO),
                        format="%(asctime)s %(levelname)s %(message)s")
    try:
        import paho.mqtt.client  # noqa: F401
    except ImportError:
        raise SystemExit("paho-mqtt is missing: pip install paho-mqtt")
    BRIDGE = Bridge(cfg)
    threading.Thread(target=BRIDGE.run, daemon=True).start()
    server = ThreadingHTTPServer(("0.0.0.0", int(cfg["port"])), Handler)
    log.info("Landroid bridge %s listening on port %s", VERSION, cfg["port"])
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
