#!/usr/bin/env python3
"""
Hyundai Bluelink / Kia Connect / Genesis LAN bridge for SmartThings Edge.

Runs on any always-on machine on your LAN (Termux + PM2 on Android works well).
It talks to the manufacturer cloud through hyundai_kia_connect_api and exposes
a small local HTTP API that the "Bluelink LAN Bridge" Edge driver uses:

  GET  /api/status                    bridge / login health
  GET  /api/devices                   vehicles on the account (discovery)
  GET  /api/states                    { vehicle_id: normalized state }
  GET  /api/vehicles/<id>             one vehicle's state
  POST /api/subscribe {url}           hub registers its push callback
  POST /api/vehicles/<id>/command     {command, args} -> queued (202)
  POST /api/refresh {id?, force?}     cached (default) or forced refresh
  POST /api/otp/send {method}         "email" | "sms"   (regions that need OTP)
  POST /api/otp/verify {code}

Every brand/region the library supports works; set "region"/"brand" in
config.json. Features the car doesn't report are simply left out of the state.

Setup: see README.md in the driver folder.
"""

import json
import logging
import os
import pickle
import queue
import re
import threading
import time
import urllib.request
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from hyundai_kia_connect_api import VehicleManager
from hyundai_kia_connect_api.ApiImpl import ClimateRequestOptions
from hyundai_kia_connect_api.exceptions import AuthenticationError, AuthenticationOTPRequired

try:
    from hyundai_kia_connect_api.const import OTP_NOTIFY_TYPE
except ImportError:  # older library versions
    OTP_NOTIFY_TYPE = None

VERSION = "1.0.0"
HERE = os.path.dirname(os.path.abspath(__file__))
CONFIG_FILE = os.path.join(HERE, "config.json")
TOKEN_FILE = os.path.join(HERE, ".bluelink-token")

SUBSCRIBER_TTL = 5 * 60      # hub re-registers about every minute
PUSH_TIMEOUT = 3
ACTION_STATUS_TIMEOUT = 60   # seconds to wait for the car to confirm a command
FOLLOWUP_REFRESHES = (45, 180)  # cached refreshes after a command (seconds)
LOGIN_RETRY = 300            # seconds between failed login attempts
OVERLAY_SECONDS = 10 * 60    # how long an optimistic command result is held

REGIONS = {"europe": 1, "canada": 2, "usa": 3, "china": 4, "australia": 5,
           "india": 6, "nz": 7, "brazil": 8, "europe-cci": 9}
BRANDS = {"kia": 1, "hyundai": 2, "genesis": 3}
BRAND_NAMES = {1: "Kia", 2: "Hyundai", 3: "Genesis"}

DEFAULTS = {
    "username": "",
    "password": "",
    "pin": "",
    "region": "usa",
    "brand": "hyundai",
    "port": 8081,
    "api_key": "",                 # optional shared secret; set the same in the driver
    "poll_minutes": 5,             # cached reads (free; don't wake the car)
    "force_refresh_hours": 0,      # 0 = never auto-wake the car (protects 12V + rate limits)
    "min_force_refresh_minutes": 15,
    "geocode": False,
    "language": "en",
    "exclude_vins": [],
    "log_level": "INFO",
}

logging.basicConfig(format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("bluelink")


# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

def load_config():
    cfg = dict(DEFAULTS)
    try:
        with open(CONFIG_FILE, encoding="utf-8") as f:
            cfg.update(json.load(f))
    except FileNotFoundError:
        log.warning("No config.json found; using environment variables only")
    for key in ("username", "password", "pin", "region", "brand", "port", "api_key"):
        env = os.environ.get("BLUELINK_" + key.upper())
        if env:
            cfg[key] = env
    cfg["region_id"] = _lookup(cfg["region"], REGIONS, "region")
    cfg["brand_id"] = _lookup(cfg["brand"], BRANDS, "brand")
    cfg["port"] = int(cfg["port"])
    cfg["exclude_vins"] = [v.strip().upper() for v in cfg.get("exclude_vins") or []]
    log.setLevel(str(cfg.get("log_level", "INFO")).upper())
    if not cfg["username"] or not cfg["password"]:
        raise SystemExit("username and password are required (config.json or BLUELINK_USERNAME/PASSWORD)")
    return cfg


def _lookup(value, table, what):
    if isinstance(value, int) or str(value).isdigit():
        return int(value)
    key = str(value).strip().lower()
    if key not in table:
        raise SystemExit(f"Unknown {what} '{value}'. Use one of: {', '.join(table)}")
    return table[key]


# ---------------------------------------------------------------------------
# State normalization (library Vehicle -> plain JSON the driver understands)
# ---------------------------------------------------------------------------

def _get(obj, name):
    try:
        return getattr(obj, name)
    except Exception:
        return None


def _num(v):
    try:
        return None if v is None else float(v)
    except (TypeError, ValueError):
        return None


def _iso(dt):
    if dt is None:
        return None
    try:
        return dt.astimezone(timezone.utc).isoformat()
    except Exception:
        return str(dt)


def _temp_unit(u):
    if not u:
        return None
    u = str(u).upper()
    return "F" if "F" in u else ("C" if "C" in u else None)


def _dist_unit(u):
    if not u:
        return None
    u = str(u).lower()
    if u.startswith("mi"):
        return "mi"
    if u.startswith("km"):
        return "km"
    return u


def _measure(value, unit):
    value = _num(value)
    return None if value is None else {"value": value, "unit": unit}


def engine_type(v):
    et = _get(v, "engine_type")
    if et is None:
        # Infer when the library didn't: EV fields without fuel fields => EV
        if _get(v, "ev_battery_percentage") is not None:
            return "phev" if _get(v, "fuel_level") is not None else "ev"
        return "ice"
    name = str(getattr(et, "name", None) or getattr(et, "value", None) or et).lower()
    for key in ("phev", "hev", "ev", "ice"):
        if key in name:
            return key
    return "ice"


def prune(obj):
    """Drop None values and empty containers so the driver only sees real data."""
    if isinstance(obj, dict):
        out = {k: prune(v) for k, v in obj.items()}
        return {k: v for k, v in out.items() if v is not None and v != {} and v != []}
    if isinstance(obj, list):
        return [prune(x) for x in obj if x is not None]
    return obj


def _bool(x):
    """Library fields are sometimes 0/1 or "true"/"false" (e.g. US door states)."""
    if isinstance(x, bool) or x is None:
        return x
    if isinstance(x, (int, float)):
        return x != 0
    if isinstance(x, str) and x.lower() in ("true", "false", "yes", "no", "on", "off", "0", "1"):
        return x.lower() in ("true", "yes", "on", "1")
    return x


BOOL_GROUPS = ("doors", "windows", "warnings")
BOOL_KEYS = ("locked", "engine_running", "trunk_open", "hood_open", "sunroof_open")


def _coerce_bools(state):
    for k in BOOL_KEYS:
        state[k] = _bool(state.get(k))
    for group in BOOL_GROUPS:
        state[group] = {k: _bool(x) for k, x in (state.get(group) or {}).items()}
    climate = state.get("climate") or {}
    for k in ("on", "defrost", "steering_wheel_heater", "rear_window_heater", "side_mirror_heater"):
        climate[k] = _bool(climate.get(k))
    ev = state.get("ev") or {}
    for k in ("charging", "plugged_in", "charge_port_open"):
        ev[k] = _bool(ev.get(k))


def _dig(d, *path):
    for p in path:
        if not isinstance(d, dict):
            return None
        d = d.get(p)
    return d


def _enrich_from_raw(state, raw):
    """Fill gaps from the raw payload. Keys are region specific; anything missing is skipped."""
    if not isinstance(raw, dict):
        return
    details, status = raw.get("vehicleDetails") or {}, raw.get("vehicleStatus") or {}
    if not state.get("year"):
        year = details.get("modelYear") or re.match(r"^\s*(\d{4})\b", str(state.get("name") or ""))
        year = year.group(1) if hasattr(year, "group") else year
        if year and str(year).isdigit():
            state["year"] = int(year)
    state["trim"] = details.get("trim") or None
    state["color"] = (details.get("color") or "").title() or None
    image = details.get("dynamicDashboard") or details.get("defaultDashboard")
    if isinstance(image, str) and image.startswith("http"):
        state["image"] = image
    w = state.setdefault("warnings", {})
    if w.get("engine_oil") is None and "engineOilStatus" in status:
        w["engine_oil"] = _bool(status.get("engineOilStatus"))
    lamps = status.get("lampWireStatus")
    if isinstance(lamps, dict):
        flags = [x for grp in lamps.values() if isinstance(grp, dict) for x in grp.values() if isinstance(x, bool)]
        if flags:
            w["lamp_wire"] = any(flags)
    soc = _dig(status, "battery", "batSoc")
    threshold = _dig(status, "battery", "batSignalReferenceValue", "batWarning")
    if w.get("auxiliary_battery") is None and isinstance(soc, (int, float)) and isinstance(threshold, (int, float)):
        w["auxiliary_battery"] = soc <= threshold
    # "LO"/"HI" means no set point (climate off); the library turns LO into 62 °F
    air = _dig(status, "airTemp", "value")
    if isinstance(air, str) and not re.match(r"^-?\d+(\.\d+)?$", air.strip()):
        (state.get("climate") or {}).pop("set_temp", None)


def normalize(v, brand_id):
    state = _normalize(v, brand_id)
    _coerce_bools(state)
    try:
        _enrich_from_raw(state, _get(v, "data"))
    except Exception as e:
        log.debug("raw enrichment failed: %s", e)
    return prune(state)


def _normalize(v, brand_id):
    lat, lon = _get(v, "location_latitude"), _get(v, "location_longitude")
    geocode = _get(v, "geocode") or (None, None)
    total_range = _get(v, "total_driving_range")
    state = {
        "name": _get(v, "name"),
        "model": _get(v, "model"),
        "year": _get(v, "year"),
        "vin": _get(v, "VIN"),
        "brand": BRAND_NAMES.get(brand_id),
        "engine_type": engine_type(v),
        "last_updated": _iso(_get(v, "last_updated_at")),
        "locked": _get(v, "is_locked"),
        "engine_running": _get(v, "engine_is_running"),
        "climate": {
            "on": _get(v, "air_control_is_on"),
            "defrost": _get(v, "defrost_is_on"),
            "set_temp": _measure(_get(v, "air_temperature"), _temp_unit(_get(v, "_air_temperature_unit"))),
            "steering_wheel_heater": _get(v, "steering_wheel_heater_is_on"),
            "rear_window_heater": _get(v, "back_window_heater_is_on"),
            "side_mirror_heater": _get(v, "side_mirror_heater_is_on"),
        },
        "outside_temp": _measure(_get(v, "outside_temperature"), _temp_unit(_get(v, "_outside_temperature_unit"))),
        "doors": {
            "front_left": _get(v, "front_left_door_is_open"),
            "front_right": _get(v, "front_right_door_is_open"),
            "rear_left": _get(v, "back_left_door_is_open"),
            "rear_right": _get(v, "back_right_door_is_open"),
        },
        "trunk_open": _get(v, "trunk_is_open"),
        "hood_open": _get(v, "hood_is_open"),
        "windows": {
            "front_left": _get(v, "front_left_window_is_open"),
            "front_right": _get(v, "front_right_window_is_open"),
            "rear_left": _get(v, "back_left_window_is_open"),
            "rear_right": _get(v, "back_right_window_is_open"),
        },
        "sunroof_open": _get(v, "sunroof_is_open"),
        "fuel_level": _num(_get(v, "fuel_level")),
        "range": _measure(total_range, _dist_unit(_get(v, "total_driving_range_unit"))),
        "fuel_range": _measure(_get(v, "fuel_driving_range"), _dist_unit(_get(v, "_fuel_driving_range_unit"))),
        "ev_range": _measure(_get(v, "ev_driving_range"), _dist_unit(_get(v, "ev_driving_range_unit"))),
        "odometer": _measure(_get(v, "odometer"), _dist_unit(_get(v, "odometer_unit"))),
        "aux_battery": _num(_get(v, "car_battery_percentage")),
        "ev": {
            "battery": _num(_get(v, "ev_battery_percentage")),
            "charging": _get(v, "ev_battery_is_charging"),
            "plugged_in": _get(v, "ev_battery_is_plugged_in"),
            "charge_port_open": _get(v, "ev_charge_port_door_is_open"),
            "limit_ac": _get(v, "ev_charge_limits_ac"),
            "limit_dc": _get(v, "ev_charge_limits_dc"),
            "charge_minutes": _get(v, "ev_estimated_current_charge_duration"),
        },
        "warnings": {
            "tire_all": _get(v, "tire_pressure_all_warning_is_on"),
            "tire_front_left": _get(v, "tire_pressure_front_left_warning_is_on"),
            "tire_front_right": _get(v, "tire_pressure_front_right_warning_is_on"),
            "tire_rear_left": _get(v, "tire_pressure_rear_left_warning_is_on"),
            "tire_rear_right": _get(v, "tire_pressure_rear_right_warning_is_on"),
            "washer_fluid": _get(v, "washer_fluid_warning_is_on"),
            "brake_fluid": _get(v, "brake_fluid_warning_is_on"),
            "smart_key_battery": _get(v, "smart_key_battery_warning_is_on"),
            "engine_oil": _get(v, "oil_level_warning_is_on"),
            "auxiliary_battery": _get(v, "battery_auxiliary_fail_warning_is_on"),
            "fuel": _get(v, "fuel_level_is_low"),
        },
        "location": None if lat is None or lon is None else {
            "lat": _num(lat), "lon": _num(lon), "updated": _iso(_get(v, "location_last_updated_at")),
        },
        "address": geocode[1] if isinstance(geocode, (tuple, list)) and len(geocode) > 1 else None,
        "dtc_count": _get(v, "dtc_count"),
        "next_service": _measure(_get(v, "next_service_distance"), _dist_unit(_get(v, "_next_service_distance_unit"))),
    }
    return state


# Optimistic state after a command the car accepted, so the app updates at once.
def optimistic(command, etype):
    ice = etype in ("ice", "hev", "phev")
    return {
        "lock": {"locked": True},
        "unlock": {"locked": False},
        "start_climate": {"climate": {"on": True}, **({"engine_running": True} if ice else {})},
        "stop_climate": {"climate": {"on": False}, **({"engine_running": False} if ice else {})},
        "start_charge": {"ev": {"charging": True}},
        "stop_charge": {"ev": {"charging": False}},
        "open_charge_port": {"ev": {"charge_port_open": True}},
        "close_charge_port": {"ev": {"charge_port_open": False}},
    }.get(command)


def deep_merge(base, patch):
    out = dict(base)
    for k, v in patch.items():
        out[k] = deep_merge(out[k], v) if isinstance(v, dict) and isinstance(out.get(k), dict) else v
    return out


def climate_options(args):
    """Driver args -> ClimateRequestOptions. Unknown/absent keys stay None (library default)."""
    def opt_int(key):
        val = args.get(key)
        return None if val in (None, "") else int(float(val))

    def opt_bool(key):
        val = args.get(key)
        return None if val is None else bool(val)

    temp = args.get("temperature")
    unit = str(args.get("unit") or "").upper()
    return ClimateRequestOptions(
        set_temp=None if temp in (None, "") else float(temp),
        duration=opt_int("duration"),
        defrost=opt_bool("defrost"),
        climate=opt_bool("climate") if args.get("climate") is not None else True,
        heating=opt_int("heating"),
        front_left_seat=opt_int("front_left_seat"),
        front_right_seat=opt_int("front_right_seat"),
        rear_left_seat=opt_int("rear_left_seat"),
        rear_right_seat=opt_int("rear_right_seat"),
        steering_wheel=opt_int("steering_wheel"),
        temp_unit=1 if unit == "F" else (0 if unit == "C" else None),
    )


# ---------------------------------------------------------------------------
# Bridge
# ---------------------------------------------------------------------------

class Bridge:
    def __init__(self, cfg):
        self.cfg = cfg
        self.vm_lock = threading.RLock()     # VehicleManager is not thread-safe
        self.state_lock = threading.Lock()
        self.vm = None
        self.status = "starting"
        self.last_error = None
        self.otp_pending = False
        self.states = {}
        self.subscribers = {}
        self.last_force = {}
        self.overlays = {}
        self.commands = queue.Queue()

    # ---- login / token ---------------------------------------------------

    def _load_token(self):
        try:
            with open(TOKEN_FILE, "rb") as f:
                return pickle.load(f)
        except Exception:
            return None

    def _save_token(self):
        token = self.vm.token if self.vm else None
        if token is None:
            return
        try:
            with open(TOKEN_FILE, "wb") as f:
                pickle.dump(token, f)
            os.chmod(TOKEN_FILE, 0o600)
        except Exception as e:
            log.warning("Could not save token: %s", e)

    def _make_vm(self, token=None):
        c = self.cfg
        self.vm = VehicleManager(
            region=c["region_id"], brand=c["brand_id"],
            username=c["username"], password=c["password"], pin=str(c["pin"] or ""),
            geocode_api_enable=bool(c["geocode"]), language=c["language"], token=token,
        )

    def ensure_session(self):
        """Log in / refresh the token. Returns True when ready for API calls."""
        with self.vm_lock:
            if self.otp_pending:
                return False
            try:
                if self.vm is None:
                    self._make_vm(self._load_token())
                if self.vm.token is None:
                    result = self.vm.login()
                    if result is False:
                        raise AuthenticationError("login failed")
                    if result is not True:  # OTPRequest
                        self._need_otp()
                        return False
                else:
                    try:
                        self.vm.check_and_refresh_token()
                    except AuthenticationOTPRequired:
                        self._need_otp()
                        return False
                    except AuthenticationError:
                        log.info("Saved token rejected; logging in again")
                        self._make_vm(None)
                        return self.ensure_session()
                if not self.vm.vehicles:
                    self.vm.initialize_vehicles()
                self._save_token()
                if self.status != "ok":
                    log.info("Logged in; %d vehicle(s): %s", len(self.vm.vehicles),
                             ", ".join(f"{v.name} ({v.model})" for v in self.vm.vehicles.values()))
                self.status, self.last_error = "ok", None
                return True
            except Exception as e:
                self.status, self.last_error = "error", str(e)
                log.error("Login/session error: %s", e)
                return False

    def _need_otp(self):
        self.otp_pending = True
        self.status = "otp_required"
        log.warning("Account needs a one-time code. POST /api/otp/send {\"method\":\"email\"|\"sms\"}, "
                    "then POST /api/otp/verify {\"code\":\"123456\"}")

    def send_otp(self, method):
        with self.vm_lock:
            if self.vm is None or getattr(self.vm, "otp_request", None) is None:
                self._make_vm(None)
                result = self.vm.login()
                if result is True:
                    self.otp_pending = False
                    self.status = "ok"
                    return "not needed"
            kind = getattr(OTP_NOTIFY_TYPE, str(method).upper(), None) if OTP_NOTIFY_TYPE else method
            self.vm.send_otp(kind)
            return "sent"

    def verify_otp(self, code):
        with self.vm_lock:
            self.vm.verify_otp_and_complete_login(str(code))
            self.otp_pending = False
            self._save_token()
            self.status = "ok"
        self.refresh_all()

    # ---- vehicles / state -------------------------------------------------

    def vehicles(self):
        if not self.vm:
            return {}
        return {vid: v for vid, v in self.vm.vehicles.items()
                if (getattr(v, "VIN", "") or "").upper() not in self.cfg["exclude_vins"]}

    def set_state(self, vid, state, command=None):
        with self.state_lock:
            changed = self.states.get(vid) != state
            self.states[vid] = state
        if changed or command:
            self.push(vid, state, command)

    def _should_force(self, vid, v):
        hours = float(self.cfg["force_refresh_hours"] or 0)
        if hours <= 0:
            return False
        now = time.time()
        if now - self.last_force.get(vid, 0) < hours * 3600:
            return False
        updated = _get(v, "last_updated_at")
        if updated is not None:
            try:
                if (datetime.now(timezone.utc) - updated).total_seconds() < hours * 3600:
                    return False
            except Exception:
                pass
        return True

    def refresh(self, vid, force=False):
        with self.vm_lock:
            if not self.ensure_session():
                return
            v = self.vm.vehicles.get(vid)
            if v is None:
                return
            try:
                min_gap = float(self.cfg["min_force_refresh_minutes"]) * 60
                if (force or self._should_force(vid, v)) and time.time() - self.last_force.get(vid, 0) >= min_gap:
                    log.info("[%s] force refresh (wakes the car)", v.name)
                    self.last_force[vid] = time.time()
                    self.vm.force_refresh_vehicle_state(vid)
                    # Some regions only fill everything in on the next cached read
                    self.vm.update_vehicle_with_cached_state(vid)
                else:
                    if force:
                        log.info("[%s] force refresh skipped (min interval)", v.name)
                    self.vm.update_vehicle_with_cached_state(vid)
            except Exception as e:
                self.last_error = str(e)
                log.warning("[%s] refresh failed: %s", v.name, e)
            state = self._apply_overlay(vid, normalize(v, self.cfg["brand_id"]))
        self.set_state(vid, state)

    def refresh_all(self, force=False):
        if not self.ensure_session():
            return
        for vid in list(self.vehicles()):
            self.refresh(vid, force)

    # ---- commands --------------------------------------------------------

    def queue_command(self, vid, command, args):
        if vid not in self.vehicles():
            raise KeyError("unknown vehicle")
        self.commands.put((vid, command, args or {}))

    def _call(self, vid, command, args):
        vm = self.vm
        if command == "lock":
            return vm.lock(vid)
        if command == "unlock":
            return vm.unlock(vid)
        if command == "start_climate":
            return vm.start_climate(vid, climate_options(args))
        if command == "stop_climate":
            return vm.stop_climate(vid)
        if command == "start_charge":
            return vm.start_charge(vid)
        if command == "stop_charge":
            return vm.stop_charge(vid)
        if command == "set_charge_limits":
            return vm.set_charge_limits(vid, int(args["ac"]), int(args["dc"]))
        if command == "open_charge_port":
            return vm.open_charge_port(vid)
        if command == "close_charge_port":
            return vm.close_charge_port(vid)
        if command == "hazard_lights":
            return vm.start_hazard_lights(vid)
        if command == "hazard_horn":
            return vm.start_hazard_lights_and_horn(vid)
        raise ValueError(f"unknown command {command}")

    def _wait_for_result(self, vid, action_id):
        if not action_id:
            return "sent"
        try:
            status = self.vm.check_action_status(vid, action_id, synchronous=True, timeout=ACTION_STATUS_TIMEOUT)
            return str(getattr(status, "name", status)).lower()
        except NotImplementedError:
            return "sent"
        except Exception as e:
            log.debug("action status unavailable: %s", e)
            return "sent"

    def command_worker(self):
        while True:
            vid, command, args = self.commands.get()
            result, error = "failed", None
            with self.vm_lock:
                v = self.vm.vehicles.get(vid) if self.vm else None
                name = getattr(v, "name", vid)
                try:
                    if not self.ensure_session():
                        raise RuntimeError(self.last_error or self.status)
                    log.info("[%s] %s %s", name, command, json.dumps(args) if args else "")
                    action_id = self._call(vid, command, args)
                    result = self._wait_for_result(vid, action_id)
                except Exception as e:
                    error = str(e)
                    log.warning("[%s] %s failed: %s", name, command, e)
                state = normalize(v, self.cfg["brand_id"]) if v else {}
            ok = result in ("sent", "success")
            patch = optimistic(command, state.get("engine_type")) if ok else None
            if patch:
                state = deep_merge(state, patch)
            log.info("[%s] %s -> %s", name, command, result if ok else f"{result} {error or ''}")
            self.set_state(vid, state, {"name": command, "result": "success" if ok else "failed", "error": error})
            if ok:
                if patch:
                    # Keep the optimistic value until the car reports newer data
                    # (or OVERLAY_SECONDS pass), so a stale cached read can't flip it back.
                    self.overlays[vid] = (patch, time.time() + OVERLAY_SECONDS, state.get("last_updated"))
                for delay in FOLLOWUP_REFRESHES:
                    threading.Timer(delay, self.refresh, (vid,)).start()

    def _apply_overlay(self, vid, state):
        overlay = self.overlays.get(vid)
        if not overlay:
            return state
        patch, expires, baseline = overlay
        if time.time() > expires or state.get("last_updated") != baseline:
            self.overlays.pop(vid, None)
            return state
        return deep_merge(state, patch)

    # ---- push to hubs ----------------------------------------------------

    def subscribe(self, url):
        if url not in self.subscribers:
            log.info("Hub subscribed: %s", url)
        self.subscribers[url] = time.time()

    def push(self, vid, state, command=None):
        body = json.dumps({"id": vid, "state": state, "command": command}).encode()
        now = time.time()
        for url, seen in list(self.subscribers.items()):
            if now - seen > SUBSCRIBER_TTL:
                self.subscribers.pop(url, None)
                continue
            threading.Thread(target=self._post, args=(url, body), daemon=True).start()

    @staticmethod
    def _post(url, body):
        try:
            req = urllib.request.Request(url, data=body, method="POST",
                                         headers={"Content-Type": "application/json"})
            urllib.request.urlopen(req, timeout=PUSH_TIMEOUT).close()
        except Exception as e:
            log.debug("push to %s failed: %s", url, e)

    # ---- background loops ------------------------------------------------

    def poll_loop(self):
        interval = max(1.0, float(self.cfg["poll_minutes"])) * 60
        while True:
            self.refresh_all()
            time.sleep(interval if self.status == "ok" else min(interval, LOGIN_RETRY))

    def device_list(self):
        out = []
        for vid, v in self.vehicles().items():
            st = self.states.get(vid) or normalize(v, self.cfg["brand_id"])
            out.append({
                "id": vid, "name": v.name or v.model or "Vehicle", "model": v.model, "year": st.get("year") or v.year,
                "vin": v.VIN, "brand": BRAND_NAMES.get(self.cfg["brand_id"]),
                "engine_type": st.get("engine_type", "ice"),
            })
        return out


# ---------------------------------------------------------------------------
# HTTP API
# ---------------------------------------------------------------------------

BRIDGE = None
VEHICLE_RE = re.compile(r"^/api/vehicles/([^/]+)(/command)?$")


class Handler(BaseHTTPRequestHandler):
    server_version = "BluelinkBridge/" + VERSION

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
            return json.loads(self.rfile.read(length) or b"{}")
        except ValueError:
            return {}

    def do_GET(self):
        if not self._authorized():
            return
        path = self.path.split("?")[0]
        b = BRIDGE
        if path == "/api/status":
            return self._send(200, {"status": b.status, "otp_required": b.otp_pending, "error": b.last_error,
                                    "vehicles": len(b.vehicles()), "version": VERSION})
        if path == "/api/devices":
            return self._send(200, b.device_list())
        if path == "/api/states":
            return self._send(200, b.states)
        m = VEHICLE_RE.match(path)
        if m and not m.group(2):
            st = b.states.get(m.group(1))
            return self._send(200, st) if st else self._send(404, {"error": "unknown vehicle"})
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
                vid, force = data.get("id"), bool(data.get("force"))
                target = (lambda: b.refresh(vid, force)) if vid else (lambda: b.refresh_all(force))
                threading.Thread(target=target, daemon=True).start()
                return self._send(202, {"queued": True})
            if path == "/api/otp/send":
                return self._send(200, {"result": b.send_otp(data.get("method", "email"))})
            if path == "/api/otp/verify":
                b.verify_otp(data["code"])
                return self._send(200, {"result": "ok"})
            m = VEHICLE_RE.match(path)
            if m and m.group(2):
                b.queue_command(m.group(1), data.get("command"), data.get("args"))
                return self._send(202, {"queued": True})
        except KeyError as e:
            return self._send(404, {"error": str(e)})
        except Exception as e:
            return self._send(500, {"error": str(e)})
        self._send(404, {"error": "not found"})


def main():
    global BRIDGE
    cfg = load_config()
    BRIDGE = Bridge(cfg)
    threading.Thread(target=BRIDGE.command_worker, daemon=True, name="commands").start()
    threading.Thread(target=BRIDGE.poll_loop, daemon=True, name="poll").start()
    server = ThreadingHTTPServer(("0.0.0.0", cfg["port"]), Handler)
    log.info("Bluelink bridge %s on port %d (region=%s brand=%s)", VERSION, cfg["port"], cfg["region"], cfg["brand"])
    server.serve_forever()


if __name__ == "__main__":
    main()
