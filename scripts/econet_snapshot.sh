#!/usr/bin/env bash
# EcoNet Heat Pump Water Heater snapshot for Morning Intel Brief
# Reads Home Assistant token from a local-only file outside the mirrored workspace.
# Uses the same HA_TOKEN infrastructure as powerwall_snapshot.sh and blink_check.sh.

# No -e, matching powerwall_snapshot.sh: a failed step should still print an
# "unavailable" line for the composer instead of aborting with no output.
# Every fallible step below is checked explicitly.
set -uo pipefail

TOKEN_FILE="${HOME}/.openclaw/powerwall.token"
HA_URL_FILE="${HOME}/.config/openclaw/homeassistant.url"
DEFAULT_HA_URL="http://localhost:8123"
HA_MAX_TIME="${HA_MAX_TIME:-15}"

bail() {
  echo "Heat Pump Water Heater: unavailable ($1)"
  exit 0
}

[[ -r "$TOKEN_FILE" ]] || bail "missing token file: $TOKEN_FILE"

HA_TOKEN="$(tr -d '\r\n' < "$TOKEN_FILE")" || bail "cannot read $TOKEN_FILE"
# A readable but empty token file otherwise yields a 401 and a dashed-out
# summary with nothing pointing at the cause.
[[ -n "$HA_TOKEN" ]] || bail "empty token file: $TOKEN_FILE"

HA_URL="$DEFAULT_HA_URL"
if [[ -r "$HA_URL_FILE" ]]; then
  ha_url_override="$(tr -d '\r\n' < "$HA_URL_FILE")"
  [[ -n "$ha_url_override" ]] && HA_URL="$ha_url_override"
fi

# One request for every entity; the eight lookups then happen locally. The
# per-entity form meant eight round trips and sixteen processes, and
# briefing_parent.sh waits on collectors with a bare `wait`, so a request
# that hangs holds up the whole briefing. --max-time bounds that.
if ! STATES="$(curl -fsS --max-time "$HA_MAX_TIME" \
    -H "Authorization: Bearer ${HA_TOKEN}" \
    "${HA_URL}/api/states" 2>/dev/null)"; then
  bail "no response from Home Assistant at ${HA_URL}"
fi

# Held in a variable so the JSON can arrive on stdin.
PYCODE="$(cat <<'PY'
import json
import re
import sys

try:
    doc = json.load(sys.stdin)
except Exception:
    sys.exit(1)
if not isinstance(doc, list):
    sys.exit(1)

states = {}
attributes = {}
for item in doc:
    if isinstance(item, dict):
        entity = item.get("entity_id")
        if isinstance(entity, str):
            states[entity] = item.get("state")
            attrs = item.get("attributes")
            attributes[entity] = attrs if isinstance(attrs, dict) else {}

MISSING = ("", "unavailable", "unknown")
found = []


def get(entity, default="—"):
    """State of entity, or default when absent, null or not yet known."""
    val = states.get(entity)
    if not isinstance(val, str) or val.strip().lower() in MISSING:
        found.append(False)
        return default
    found.append(True)
    return val.strip()


NUMERIC = re.compile(r"^-?[0-9]+(\.[0-9]+)?$")


def with_unit(val, unit):
    """Append a unit only to a number, so '—' does not become '—%'."""
    return f"{val}{unit}" if NUMERIC.match(val) else val


AWAY_ON = ("on", "true", "away", "vacation")
AWAY_OFF = ("off", "false", "home")


def occupancy(entity):
    """Home vs away, from the away_mode attribute of the water_heater entity.

    EcoNet carries a single @AWAY flag, which Home Assistant surfaces as
    away_mode on the water_heater entity rather than as an operation mode or
    an entity of its own -- the integration deliberately drops VACATION from
    operation_list. So a vacation schedule and a hand-set Away are the same
    flag here and cannot be told apart; report both as away. Returns "" when
    the attribute is absent, which is what a unit without away support looks
    like.
    """
    val = attributes.get(entity, {}).get("away_mode")
    if isinstance(val, bool):
        return "away" if val else "home"
    if not isinstance(val, str):
        return ""
    val = val.strip().lower()
    if val in AWAY_ON:
        return "away"
    if val in AWAY_OFF:
        return "home"
    return ""


def target_temp(entity):
    """Setpoint with a unit, from the water_heater entity's attributes.

    water_heater entities carry no unit_of_measurement -- Home Assistant's
    frontend renders the number in whatever unit system the instance is
    configured for -- so rather than spend a second request on /api/config,
    read the scale off the setpoint's own bounds: a tank tops out near 140 in
    Fahrenheit and near 60 in Celsius, so anything from 100 up is Fahrenheit.
    Returns "—" when the attribute is absent or null, which is what EcoNet
    reports between cloud polls.
    """
    attrs = attributes.get(entity, {})
    val = attrs.get("temperature")
    if isinstance(val, bool) or not isinstance(val, (int, float)):
        return "—"
    scale = [v for v in (val, attrs.get("min_temp"), attrs.get("max_temp"))
             if isinstance(v, (int, float)) and not isinstance(v, bool)]
    unit = "°F" if max(scale) >= 100 else "°C"
    # 120.0 is a setpoint of 120; keep the decimal only when it carries one.
    shown = int(val) if float(val).is_integer() else round(float(val), 1)
    return f"{shown}{unit}"


SENSOR = "sensor.heat_pump_water_heater_"
WATER_HEATER = "water_heater.heat_pump_water_heater"
mode          = get(WATER_HEATER, "unknown")
occupied      = occupancy(WATER_HEATER)
target        = target_temp(WATER_HEATER)
running       = get("binary_sensor.heat_pump_water_heater_running")
running_state = get(SENSOR + "running_state", "")
available_hot = get(SENSOR + "available_hot_water")
power_today   = get(SENSOR + "power_usage_today")
compressor    = get(SENSOR + "compressor_health")
tank          = get(SENSOR + "tank_health")
alerts        = get(SENSOR + "alert_count", "0")

# Home Assistant answered but knows none of these entities: the integration
# is down, which is a different fault from an unreachable Home Assistant.
if not any(found):
    print("Heat Pump Water Heater: unavailable (no water heater entities in Home Assistant)")
    sys.exit(0)

# Running state: only include if non-empty
running_part = f" ({running_state})" if running_state else ""

# Alert handling: warn prominently when alerts are active
try:
    alert_int = int(float(alerts))
except ValueError:
    alert_int = 0

# Away/vacation is normally deliberate -- it goes on by hand before a trip --
# so this is a reminder, not a fault. The morning it matters is the one after
# the trip ends, when the flag is still on and nobody expects a cold tank.
if occupied == "away":
    occupancy_part = ", away/vacation mode ON"
    away_note = (
        " Away/vacation mode is on, so the tank will coast instead of holding"
        " its setpoint — switch it off in the EcoNet app once you are home."
    )
elif occupied == "home":
    occupancy_part = ", home (not away)"
    away_note = ""
else:
    occupancy_part = ""
    away_note = ""

if alert_int > 0:
    alert_note = f" ⚠️ {alert_int} active alert(s) — check EcoNet app; reported data may be incomplete."
else:
    alert_note = ""

summary = (
    f"Heat Pump Water Heater: Mode {mode}{occupancy_part}, "
    f"set to {target}, "
    f"running {running}{running_part}, "
    f"{with_unit(available_hot, '%')} hot water available. "
    f"Power today: {with_unit(power_today, ' kWh')}. "
    f"Health: compressor {with_unit(compressor, '%')}, tank {with_unit(tank, '%')}."
    f"{away_note}{alert_note}"
)

print(summary)
PY
)"

if ! summary="$(printf '%s' "$STATES" | python3 -c "$PYCODE" 2>/dev/null)" \
   || [[ -z "$summary" ]]; then
  bail "unreadable states response from ${HA_URL}"
fi

printf '%s\n' "$summary"
