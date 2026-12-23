#!/usr/bin/env python3
"""Writes mowerStatus.json and mowerStatus.presentation.json (run after editing the lists)."""
import json
import os

STATUS = [
    ("home", "Home"), ("charging", "Charging"), ("mowing", "Mowing"), ("goingHome", "Going home"),
    ("paused", "Paused"), ("idle", "Idle"), ("startSequence", "Starting"), ("leavingHome", "Leaving home"),
    ("followingWire", "Following wire"), ("searchingWire", "Searching wire"), ("searchingHome", "Searching home"),
    ("borderCut", "Edge cut"), ("zoneSearch", "Searching zone"), ("zoneTraining", "Zone training"),
    ("lifted", "Lifted (recovering)"), ("trapped", "Trapped (recovering)"), ("bladeBlocked", "Blade blocked (recovering)"),
    ("offLimitsEscape", "Leaving off-limits area"), ("remoteControl", "Remote control"), ("debug", "Debug"),
    ("offline", "Offline"), ("unknown", "Unknown"),
]
ERROR = [
    ("none", "No error"), ("trapped", "Trapped"), ("lifted", "Lifted"), ("wireMissing", "Wire missing"),
    ("outsideWire", "Outside wire"), ("rainDelay", "Rain delay"), ("closeDoorToMow", "Close door to mow"),
    ("closeDoorToGoHome", "Close door to go home"), ("bladeMotorFault", "Blade motor blocked"),
    ("wheelMotorFault", "Wheel motor blocked"), ("trappedTimeout", "Trapped (timed out)"),
    ("upsideDown", "Upside down"), ("batteryLow", "Battery low"), ("wireReversed", "Wire reversed"),
    ("chargeError", "Charge error"), ("homeFindTimeout", "Could not find home"), ("locked", "Locked"),
    ("batteryTempError", "Battery temperature"), ("dummyModel", "Dummy model"),
    ("batteryTrunkOpen", "Battery trunk open"), ("wireSync", "Wire sync"), ("unknown", "Unknown"),
]


def attribute(values):
    return {"schema": {"type": "object",
                       "properties": {"value": {"type": "string", "enum": [k for k, _ in values]}},
                       "additionalProperties": False, "required": ["value"]},
            "enumCommands": []}


def alternatives(values):
    return [{"key": k, "value": label, "type": "active"} for k, label in values]


def state(label, attr, values):
    return {"label": label, "displayType": "state",
            "state": {"label": "{{%s.value}}" % attr, "alternatives": alternatives(values)}}


def condition(label, attr, values):
    return {"label": label, "displayType": "list",
            "list": {"alternatives": alternatives(values), "value": attr + ".value", "valueType": "string"}}


capability = {"name": "Mower Status",
              "attributes": {"status": attribute(STATUS), "error": attribute(ERROR)},
              "commands": {}}
presentation = {
    "dashboard": {"states": [{"label": "{{status.value}}", "alternatives": alternatives(STATUS)}], "actions": []},
    "detailView": [state("Status", "status", STATUS), state("Error", "error", ERROR)],
    "automation": {"conditions": [condition("Status", "status", STATUS), condition("Error", "error", ERROR)],
                   "actions": []},
}
here = os.path.dirname(os.path.abspath(__file__))
for name, data in (("mowerStatus.json", capability), ("mowerStatus.presentation.json", presentation)):
    with open(os.path.join(here, name), "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
