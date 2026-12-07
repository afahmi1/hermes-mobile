"""Battery telemetry for the connection sheet. Reads run off request threads."""
import json
import os
import re
import subprocess
import sys
import threading
import time


def parse_mac(batt, settings, registry):
    match = re.search(r'(?<!\d)(\d{1,3})%;\s*([^;\n]+)', batt)
    if not match or int(match[1]) > 100:
        return None
    ac = "'AC Power'" in batt
    state = match[2].strip().lower()
    result = {"percent": int(match[1]), "state": "onBattery"}
    if ac:
        result["state"] = {"charging": "charging", "charged": "charged"}.get(state, "pluggedIn")
    duration = re.search(r'(\d+):(\d{2}) remaining', batt)
    if duration:
        result["minutes"] = int(duration[1]) * 60 + int(duration[2])
    for field in ("powermode", "lowpowermode"):
        value = re.search(r'^\s*' + field + r'\s+(\d+)\s*$', settings, re.M)
        if value:
            result[field] = int(value[1])
    for key, name in (("CycleCount", "cycles"), ("MaxCapacity", "health")):
        value = re.search(r'^\s*[| ]*"' + key + r'"\s*=\s*(\d+)', registry, re.M)
        if value and (name != "health" or int(value[1]) <= 100):
            result[name] = int(value[1])
    for key in ("OptimizedBatteryChargingEngaged", "ChargingPaused", "ChargeLimit"):
        value = re.search(r'^\s*[| ]*"' + key + r'"\s*=\s*(Yes|No|\d+)', registry, re.M)
        if value:
            result[key] = value[1]
    return result


def parse_windows(raw):
    data = json.loads(raw or "null")
    if not isinstance(data, dict):
        return None
    percent = data.get("EstimatedChargeRemaining")
    if type(percent) is not int or not 0 <= percent <= 100:
        return None
    status = data.get("BatteryStatus")
    if type(status) is not int:
        return None
    state = {2: "pluggedIn", 3: "charged", 6: "charging", 7: "charging",
             8: "charging", 9: "charging", 11: "pluggedIn"}.get(status, "onBattery")
    result = {"percent": percent, "state": state}
    minutes = data.get("EstimatedRunTime")
    if state == "onBattery" and type(minutes) is int and 0 <= minutes < 71582788:
        result["minutes"] = minutes
    return result


def output(argv):
    try:
        return subprocess.run(argv, capture_output=True, text=True, timeout=2,
                              check=True).stdout
    except (OSError, UnicodeError, subprocess.SubprocessError):
        return ""


def sample():
    if sys.platform == "darwin":
        batt = output(["/usr/bin/pmset", "-g", "batt"])
        if "%" in batt:
            return parse_mac(batt, output(["/usr/bin/pmset", "-g"]),
                             output(["/usr/sbin/ioreg", "-rn", "AppleSmartBattery"]))
    elif sys.platform == "win32":
        exe = os.path.join(os.environ["SystemRoot"], "System32", "WindowsPowerShell",
                           "v1.0", "powershell.exe")
        return parse_windows(output([exe, "-NoProfile", "-NonInteractive", "-Command",
            "Get-CimInstance Win32_Battery | Select-Object -First 1 EstimatedChargeRemaining,"
            "BatteryStatus,EstimatedRunTime | ConvertTo-Json -Compress"]))


_value = None


def _monitor():
    global _value
    while True:
        try:
            _value = sample()
        except (ValueError, OSError, KeyError):
            _value = None
        time.sleep(30)


def start():
    if sys.platform in ("darwin", "win32"):
        threading.Thread(target=_monitor, name="gateway-battery", daemon=True).start()


def cached():
    return _value
