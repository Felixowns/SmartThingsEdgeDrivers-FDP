#!/usr/bin/env python3
"""
Bluelink / Kia Connect probe: show everything the API exposes about your car(s).

READ-ONLY: it never locks, unlocks, starts or changes anything.

    pip install hyundai_kia_connect_api
    python bluelink_probe.py                      # cached data (doesn't wake the car)
    python bluelink_probe.py --force              # wake the car for fresh data first
    python bluelink_probe.py --region usa --brand hyundai
    python bluelink_probe.py --extras --location    # + enrollment details, camera data, fresh location
    python bluelink_probe.py --get some/api/path    # read-only GET of any extra endpoint (US API)
    python bluelink_probe.py --web                  # US Hyundai: website health report / alerts / usage

Credentials come from (in order): environment BLUELINK_USERNAME / BLUELINK_PASSWORD /
BLUELINK_PIN, config.json next to this script (same format as the bridge), or a prompt.

Output (next to this script):
    probe_<car>.json            everything, including VIN, location and the raw API payload
    probe_<car>_redacted.json   same with VIN / location / address / account ids masked (safe to share)
"""

import argparse
import dataclasses
import datetime as dt
import getpass
import json
import os
import re
import sys

try:
    from hyundai_kia_connect_api import VehicleManager
except ImportError:
    sys.exit("Install the library first:  pip install hyundai_kia_connect_api   (needs Python 3.12+)")

HERE = os.path.dirname(os.path.abspath(__file__))
REGIONS = {"europe": 1, "canada": 2, "usa": 3, "china": 4, "australia": 5,
           "india": 6, "nz": 7, "brazil": 8, "europe-cci": 9}
BRANDS = {"kia": 1, "hyundai": 2, "genesis": 3}

SENSITIVE = re.compile(r"(^vin|vin$|latitude|longitude|^lat$|^lon$|address|geocode|email|phone|plate|token|regid|"
                       r"vehicleid|^id$|_id$|userid|username|deviceid|serial|imei|nadid|enrollmentid|regid|customer|firstname|lastname|zip|dealer|^key$|apikey|accesskey|^pin$|password)", re.I)


# ---------------------------------------------------------------------------

def load_credentials(args):
    cfg = {}
    path = os.path.join(HERE, "config.json")
    if os.path.exists(path):
        with open(path, encoding="utf-8") as f:
            cfg = json.load(f)
        print(f"Using {path}")
    user = os.environ.get("BLUELINK_USERNAME") or cfg.get("username") or input("Bluelink email: ").strip()
    pw = os.environ.get("BLUELINK_PASSWORD") or cfg.get("password") or getpass.getpass("Bluelink password: ")
    pin = os.environ.get("BLUELINK_PIN") or str(cfg.get("pin") or "") or getpass.getpass("Bluelink PIN (blank if none): ")
    region = args.region or cfg.get("region") or "usa"
    brand = args.brand or cfg.get("brand") or "hyundai"
    return user, pw, pin, region, brand


def lookup(value, table, what):
    if str(value).isdigit():
        return int(value)
    try:
        return table[str(value).lower()]
    except KeyError:
        sys.exit(f"Unknown {what} '{value}'. Options: {', '.join(table)}")


def login(vm):
    result = vm.login()
    if result is True:
        return
    if result is False:
        sys.exit("Login failed (check username/password/region/brand).")
    # OTP required
    print("\nThis account needs a one-time code.")
    print(f"  email: {getattr(result, 'email', None)}   sms: {getattr(result, 'sms', None)}")
    method = input("Send code by [e]mail or [s]ms? ").strip().lower()[:1]
    try:
        from hyundai_kia_connect_api.const import OTP_NOTIFY_TYPE
        kind = OTP_NOTIFY_TYPE.SMS if method == "s" else OTP_NOTIFY_TYPE.EMAIL
    except Exception:
        kind = "SMS" if method == "s" else "EMAIL"
    vm.send_otp(kind)
    code = input("Code: ").strip()
    vm.verify_otp_and_complete_login(code)


# ---------------------------------------------------------------------------

def jsonable(value):
    if isinstance(value, (str, int, float, bool)) or value is None:
        return value
    if isinstance(value, (dt.datetime, dt.date, dt.time)):
        return value.isoformat()
    if isinstance(value, dict):
        return {str(k): jsonable(v) for k, v in value.items()}
    if isinstance(value, (list, tuple, set)):
        return [jsonable(v) for v in value]
    if dataclasses.is_dataclass(value):
        return {f.name: jsonable(getattr(value, f.name)) for f in dataclasses.fields(value)}
    if hasattr(value, "name") and hasattr(value, "value"):  # Enum
        return f"{value.name} ({value.value})"
    return str(value)


def vehicle_fields(v):
    """All library fields; private _x replaced by its public property x where one exists."""
    out = {}
    cls = type(v)
    for f in dataclasses.fields(v):
        name = f.name
        if name in ("data",) or name.endswith("_value"):
            continue
        public = name.lstrip("_")
        if name.startswith("_") and isinstance(getattr(cls, public, None), property):
            try:
                out[public] = jsonable(getattr(v, public))
                continue
            except Exception:
                pass
        try:
            out[public] = jsonable(getattr(v, name))
        except Exception as e:
            out[public] = f"<error: {e}>"
    return out


EMAIL = re.compile(r"[^@\s\"']+@[^@\s\"']+\.[A-Za-z]{2,}")
PERSONAL_KEY = re.compile(r"(email|loginid|login_id|phone|street|city|postal|zip|address|firstname|lastname|"
                          r"first_name|last_name|middlename|prefix|suffix|birth|dob|license|ssn|accountid|ownerid|"
                          r"emergency|contact|driveraddress)", re.I)
DROP_SECTIONS = {"addressDetails", "emergencyContacts", "user", "driverDetails", "Srvn_Service_Notes", "RepairOrder"}


def redact(obj):
    if isinstance(obj, dict):
        out = {}
        for k, v in obj.items():
            if k in DROP_SECTIONS:
                out[k] = "<removed>"
            elif (SENSITIVE.search(str(k)) or PERSONAL_KEY.search(str(k))) and not isinstance(v, (dict, list, bool)) \
                    and v not in (None, ""):
                out[k] = "***"
            else:
                out[k] = redact(v)
        return out
    if isinstance(obj, list):
        return [redact(x) for x in obj]
    if isinstance(obj, str):
        return EMAIL.sub("***@***", obj)
    return obj


def is_empty(v):
    return v is None or v == [] or v == {}


def print_report(name, fields):
    populated = {k: v for k, v in fields.items() if not is_empty(v)}
    empty = sorted(k for k, v in fields.items() if is_empty(v))
    width = max((len(k) for k in populated), default=10)
    print(f"\n=== {name}: {len(populated)} fields reported, {len(empty)} empty ===")
    for k in sorted(populated):
        val = json.dumps(populated[k], default=str)
        if len(val) > 100:
            val = val[:97] + "..."
        print(f"  {k:<{width}}  {val}")
    print(f"\n  Not reported by this car/region ({len(empty)}):")
    line = "   "
    for k in empty:
        if len(line) + len(k) > 100:
            print(line)
            line = "   "
        line += " " + k
    print(line)


def bridge_preview(v, brand_id):
    """What the SmartThings bridge/driver would see (if bluelink_bridge.py is next to this script)."""
    try:
        sys.path.insert(0, HERE)
        import bluelink_bridge
        return bluelink_bridge.normalize(v, brand_id)
    except Exception as e:
        return {"unavailable": str(e)}


def _trim(obj, limit=400):
    """Shorten huge strings (e.g. base64 camera images) so the JSON stays readable."""
    if isinstance(obj, dict):
        return {k: _trim(v, limit) for k, v in obj.items()}
    if isinstance(obj, list):
        return [_trim(x, limit) for x in obj]
    if isinstance(obj, str) and len(obj) > limit:
        return obj[:80] + f"...<{len(obj)} chars>"
    return obj


def _api_get(vm, v, path):
    """Read-only GET against the region's API with the library's own session/headers."""
    api = vm.api
    if not (hasattr(api, "_get_vehicle_headers") and hasattr(api, "API_URL")):
        raise RuntimeError(f"--get is only wired for APIs with _get_vehicle_headers ({type(api).__name__} has none)")
    base = api.API_URL
    url = path if path.startswith("https://") else base + path.lstrip("/")
    if not url.startswith(base.split("/ac/")[0]):
        raise RuntimeError("refusing to send credentials to a different host")
    headers = api._get_vehicle_headers(vm.token, v)
    headers.setdefault("userId", headers.get("username"))
    r = api.session.get(url, headers=headers)
    try:
        body = r.json()
    except ValueError:
        body = r.text[:2000]
    return {"url": url, "status": r.status_code, "body": body}


WEB_BASE = "https://owners.hyundaiusa.com/bin/common/"
# (servlet, service) pairs the MyHyundai website uses to READ data. Nothing here changes settings.
WEB_SERVICES = [
    ("VehicleHealthServlet", "MVHR_Date"),             # monthly health report dates (+ odometer per report)
    ("VehicleHealthServlet", "vehicleHealthServices"), # outstanding DTC alerts
    ("VehicleHealthServlet", "maintanance"),           # "maintenance due" message (sic)
    ("VehicleHealthServlet", "getRecMaintenanceTimeline"),
    ("alertAction", "getAlertStatus"),                 # curfew / valet / geofence / speed on-off
    ("alertAction", "getSpeedAlert"),
    ("alertAction", "getValetAlert"),
    ("alertAction", "getCurfewAlert"),
    ("alertAction", "getGeoFenceAlert"),
    ("usagestats", "getUsageStats"),                   # remote feature usage counts
]


def _parse(r):
    text = r.text or ""
    if text[:1] in "{[":
        try:
            return r.json()
        except ValueError:
            pass
    # Keep a readable hint of error pages (Akamai "Access Denied" vs AEM CSRF etc.)
    return re.sub(r"\s+", " ", re.sub(r"<[^>]+>", " ", text)).strip()[:300]


def _web_call(session, servlet, params, csrf=None):
    url = WEB_BASE + servlet
    attempts = []
    for method in ("GET", "POST"):
        try:
            if method == "GET":
                r = session.get(url, params=params, timeout=30)
            else:
                headers = {"CSRF-Token": csrf} if csrf else {}
                r = session.post(url, data=params, headers=headers, timeout=30)
        except Exception as e:
            attempts.append({"method": method, "error": str(e)})
            continue
        body = _parse(r)
        ok = isinstance(body, dict) and str(body.get("E_IFRESULT", "")).startswith("Z")
        attempts.append({"method": method, "status": r.status_code, "ok": ok, "body": body})
        if ok:
            break
    best = next((a for a in attempts if a.get("ok")), attempts[-1] if attempts else {})
    return dict(best, attempts=[{k: a.get(k) for k in ("method", "status", "error")} for a in attempts],
                hint=None if best.get("ok") else (attempts[0].get("body") if attempts else None))


def _csrf_token(session):
    try:
        r = session.get("https://owners.hyundaiusa.com/libs/granite/csrf/token.json", timeout=15)
        return r.json().get("token")
    except Exception:
        return None


def _login_fields(vm):
    """Log in once more on the same endpoint the library uses and keep the whole response.
    The library only keeps access_token; the website uses jwt_id."""
    api = vm.api
    try:
        r = api.session.post(api.LOGIN_API + "oauth/token",
                             json={"username": vm.username, "password": vm.password}, headers=api.API_HEADERS)
        return r.json()
    except Exception as e:
        print(f"web: extra login failed: {e}")
        return {}


def web_services(vm, v, label, login=None):
    """Try the website's read-only servlets with the account's own tokens. Tells us if the bridge can use them."""
    import requests
    login = login if login is not None else _login_fields(vm)
    raw = getattr(v, "data", None) or {}
    details = raw.get("vehicleDetails") or {}
    candidates = {k: login.get(k) for k in ("jwt_id", "access_token", "id_token") if login.get(k)}
    if getattr(vm.token, "access_token", None) and "access_token" not in candidates:
        candidates["access_token"] = vm.token.access_token
    base = {"vin": v.VIN, "username": login.get("username") or getattr(vm.token, "username", ""),
            "gen": str(details.get("vehicleGeneration") or getattr(v, "generation", "") or "2"),
            "regID": details.get("regid", ""), "regId": details.get("regid", ""),
            "url": "https://owners.hyundaiusa.com/us/en/page/vehicle-health"}
    s = requests.Session()
    s.headers.update({
        "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) "
                      "Chrome/131.0 Safari/537.36",
        "Accept": "application/json, text/javascript, */*; q=0.01",
        "X-Requested-With": "XMLHttpRequest",
        "Origin": "https://owners.hyundaiusa.com",
        "Referer": "https://owners.hyundaiusa.com/us/en/page/vehicle-health",
    })
    s.get("https://owners.hyundaiusa.com/us/en/index.html", timeout=30)  # pick up site cookies first
    csrf = _csrf_token(s)
    print(f"[{label}] web: login response fields = {sorted(login.keys())}")
    print(f"[{label}] web: token candidates = {list(candidates)}; csrf {'obtained' if csrf else 'not available'}")
    results = {"_login_response_fields": sorted(login.keys()), "_token_candidates": list(candidates),
               "_csrf_token_obtained": bool(csrf)}
    working = None
    for servlet, service in WEB_SERVICES:
        res = None
        for name in ([working] if working else list(candidates)) or [None]:
            params = dict(base, service=service, token=candidates.get(name, ""))
            res = _web_call(s, servlet, params, csrf)
            res["token_used"] = name
            if res.get("ok"):
                working = working or name
                break
        results[f"{servlet}:{service}"] = res
        status = "OK" if res.get("ok") else " / ".join(f"{a['method']} {a.get('status') or a.get('error')}" for a in res["attempts"])
        print(f"[{label}] web {servlet}:{service} -> {status}" + (f" (token={res['token_used']})" if res.get("ok") else ""))
        if not res.get("ok") and res.get("hint"):
            print(f"      {str(res['hint'])[:160]}")
    # Latest monthly health report needs the date + tid from MVHR_Date
    hist = _dig_path(results.get("VehicleHealthServlet:MVHR_Date", {}), "body", "RESPONSE_STRING", "signalHistoryDetails")
    if isinstance(hist, list) and hist:
        latest = hist[0]
        res = _web_call(s, "VehicleHealthServlet",
                        dict(base, service="MVHR", date=latest.get("signalDate"), tid=latest.get("tid"),
                             token=candidates.get(working, "")), csrf)
        results["VehicleHealthServlet:MVHR"] = res
        print(f"[{label}] web VehicleHealthServlet:MVHR -> {'OK' if res.get('ok') else res.get('status')}")
    results["_working_token"] = working
    return results


def _dig_path(d, *path):
    for p in path:
        if not isinstance(d, dict):
            return None
        d = d.get(p)
    return d


def explore(vm, vid, v, label, args):
    out = {}
    if args.extras:
        try:
            details = vm.api._get_enrollment_details(vm.token) or {}
            out["enrollment_details"] = {"enrolledVehicleDetails": [
                {k: e.get(k) for k in ("packageDetails", "vehicleDetails", "roleDetails")}
                for e in details.get("enrolledVehicleDetails", [])]}
            print(f"[{label}] saved enrollment/details")
        except Exception as e:
            out["enrollment_details"] = f"<unavailable: {e}>"
        try:
            out["svm_details"] = jsonable(vm.get_svm_details(vid))
            print(f"[{label}] saved cached surround-view (SVM) details")
        except Exception as e:
            out["svm_details"] = f"<unavailable: {e}>"
    if args.location:
        try:
            out["find_my_car"] = vm.api._get_vehicle_location(vm.token, v)
            print(f"[{label}] saved findMyCar")
        except Exception as e:
            out["find_my_car"] = f"<unavailable: {e}>"
    if args.web:
        if not hasattr(vm, "_probe_login"):
            vm._probe_login = _login_fields(vm)
        out["web"] = web_services(vm, v, label, vm._probe_login)
    for path in args.get:
        try:
            res = _api_get(vm, v, path)
            print(f"[{label}] GET {path} -> {res['status']}")
        except Exception as e:
            res = f"<failed: {e}>"
            print(f"[{label}] GET {path} failed: {e}")
        out.setdefault("endpoints", {})[path] = res
    return _trim(jsonable(out))


# ---------------------------------------------------------------------------

def main():
    ap = argparse.ArgumentParser(description="Read-only dump of everything Bluelink/Kia Connect reports.")
    ap.add_argument("--region", help="usa, canada, europe, europe-cci, australia, nz, india, china, brazil")
    ap.add_argument("--brand", help="hyundai, kia, genesis")
    ap.add_argument("--force", action="store_true", help="wake the car for fresh data (uses a remote request)")
    ap.add_argument("--trips", action="store_true", help="also fetch this month's trip info (some regions)")
    ap.add_argument("--extras", action="store_true",
                    help="also save the full enrollment/details response and cached surround-view (SVM) data")
    ap.add_argument("--location", action="store_true",
                    help="also call findMyCar for a fresh location (a remote request; rate limited)")
    ap.add_argument("--web", action="store_true",
                    help="US Hyundai: also try the read-only owners.hyundaiusa.com services "
                         "(health report, maintenance, alerts, usage) with the same login")
    ap.add_argument("--get", action="append", default=[], metavar="PATH",
                    help="GET an extra API path, e.g. --get ts/alerts/maintenance/evTripDetails (repeatable; US API)")
    args = ap.parse_args()

    user, pw, pin, region, brand = load_credentials(args)
    region_id, brand_id = lookup(region, REGIONS, "region"), lookup(brand, BRANDS, "brand")
    print(f"\nLogging in ({brand} / {region})...")
    vm = VehicleManager(region=region_id, brand=brand_id, username=user, password=pw, pin=pin)
    login(vm)
    if not vm.vehicles:
        vm.initialize_vehicles()
    print(f"Found {len(vm.vehicles)} vehicle(s).")

    for vid, v in vm.vehicles.items():
        label = v.name or v.model or vid
        try:
            if args.force:
                print(f"[{label}] forcing refresh (waking the car, can take ~30-60 s)...")
                vm.force_refresh_vehicle_state(vid)
            print(f"[{label}] reading cached state...")
            vm.update_vehicle_with_cached_state(vid)
        except Exception as e:
            print(f"[{label}] update failed: {e}")

        if args.trips:
            try:
                vm.update_month_trip_info(vid, dt.datetime.now().strftime("%Y%m"))
            except Exception as e:
                print(f"[{label}] trip info not available: {e}")

        fields = vehicle_fields(v)
        print_report(label, fields)
        extras = explore(vm, vid, v, label, args)

        result = {
            "probed_at": dt.datetime.now().isoformat(),
            "region": region, "brand": brand, "forced": args.force,
            "api_class": type(vm.api).__name__,
            "library_fields": fields,
            "bridge_state": bridge_preview(v, brand_id),
            "raw_api_data": jsonable(getattr(v, "data", None)),
            "extras": extras,
        }
        safe = re.sub(r"[^A-Za-z0-9_-]+", "_", str(label)).strip("_") or "vehicle"
        full_path = os.path.join(HERE, f"probe_{safe}.json")
        red_path = os.path.join(HERE, f"probe_{safe}_redacted.json")
        with open(full_path, "w", encoding="utf-8") as f:
            json.dump(result, f, indent=2, default=str)
        with open(red_path, "w", encoding="utf-8") as f:
            json.dump(redact(result), f, indent=2, default=str)
        print(f"\n  Saved: {full_path}")
        print(f"  Saved: {red_path}  (share this one)")

    print("\nDone. Nothing on the car was changed.")


if __name__ == "__main__":
    main()
