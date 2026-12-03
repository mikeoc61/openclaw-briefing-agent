"""Home vs away/vacation in the water heater section.

EcoNet keeps away/vacation in a single @AWAY flag that Home Assistant hangs
off the water_heater entity as an away_mode *attribute* -- not a state, not an
entity of its own -- so it is the one field in this collector that comes from
somewhere other than the entity states map, and the easiest one to drop again
by accident.  A tank quietly coasting in away mode after a trip ends
looks like healthy "eco" in the brief, which is exactly the failure these
tests exist to prevent.

The script is bash with embedded python, so the tests run it for real with a
stub curl standing in for Home Assistant.
"""

import json
import os
import pathlib
import subprocess

import pytest


SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "scripts" / "econet_snapshot.sh"
WATER_HEATER = "water_heater.heat_pump_water_heater"
SENSOR = "sensor.heat_pump_water_heater_"


def states(away=..., mode="eco", temp=..., bounds=(110, 140)):
    """A believable /api/states body.

    `away` or `temp` omitted means the key is absent altogether, which is how
    an unsupported feature and a null between cloud polls both arrive.
    """
    attributes = {"operation_mode": mode}
    if bounds is not None:
        attributes["min_temp"], attributes["max_temp"] = bounds
    attributes["temperature"] = 120 if temp is ... else temp
    if away is not ...:
        attributes["away_mode"] = away
    return [
        {"entity_id": WATER_HEATER, "state": mode, "attributes": attributes},
        {
            "entity_id": "binary_sensor.heat_pump_water_heater_running",
            "state": "off",
            "attributes": {},
        },
        {"entity_id": SENSOR + "running_state", "state": "", "attributes": {}},
        {"entity_id": SENSOR + "available_hot_water", "state": "66", "attributes": {}},
        {"entity_id": SENSOR + "power_usage_today", "state": "0.1", "attributes": {}},
        {"entity_id": SENSOR + "compressor_health", "state": "100", "attributes": {}},
        {"entity_id": SENSOR + "tank_health", "state": "100", "attributes": {}},
        {"entity_id": SENSOR + "alert_count", "state": "0", "attributes": {}},
    ]


@pytest.fixture
def run(tmp_path):
    """Run the collector against a canned Home Assistant response."""
    home = tmp_path / "home"
    (home / ".openclaw").mkdir(parents=True)
    (home / ".openclaw" / "powerwall.token").write_text("test-token\n")

    bindir = tmp_path / "bin"
    bindir.mkdir()
    fixture = tmp_path / "states.json"
    curl = bindir / "curl"
    curl.write_text(f'#!/bin/sh\nexec cat "{fixture}"\n')
    curl.chmod(0o755)

    def runner(doc):
        fixture.write_text(json.dumps(doc))
        env = dict(os.environ)
        env["HOME"] = str(home)
        env["PATH"] = f"{bindir}{os.pathsep}{env['PATH']}"
        proc = subprocess.run(
            ["bash", str(SCRIPT)],
            capture_output=True,
            text=True,
            env=env,
            timeout=60,
        )
        assert proc.returncode == 0, proc.stderr
        return proc.stdout.strip()

    return runner


def test_away_mode_on_is_named_in_the_summary(run):
    line = run(states(away="on"))

    assert "away/vacation mode ON" in line
    assert "home (not away)" not in line


def test_away_mode_on_says_what_to_do_about_it(run):
    # Away is deliberate, so the note reads as a reminder for the morning
    # after a trip rather than as a fault: "eco" alone reads as healthy and
    # says nothing about a tank still coasting once the house is occupied.
    line = run(states(away="on"))

    assert "Away/vacation mode is on" in line
    assert "once you are home" in line
    assert "EcoNet app" in line


def test_away_mode_off_reports_home(run):
    line = run(states(away="off"))

    assert "home (not away)" in line
    assert "away/vacation mode ON" not in line
    assert "Away/vacation mode is on" not in line


def test_booleans_are_accepted_as_well_as_strings(run):
    # Home Assistant renders away_mode as "on"/"off", but the attribute
    # originates as a bool and a template or a newer integration can hand one
    # straight through; a bare True must not read as unknown.
    assert "away/vacation mode ON" in run(states(away=True))
    assert "home (not away)" in run(states(away=False))


def test_missing_away_attribute_is_left_out_rather_than_guessed(run):
    """A unit without away support must not be reported as home."""
    line = run(states(away=...))

    assert "away" not in line.lower()
    assert "Mode eco, set to 120°F, running off" in line


def test_unrecognised_away_value_is_left_out(run):
    line = run(states(away="unavailable"))

    assert "away" not in line.lower()
    assert "home (not away)" not in line


def test_the_target_setpoint_is_reported_with_its_unit(run):
    assert "set to 120°F" in run(states(away="off"))


def test_a_celsius_instance_is_not_labelled_fahrenheit(run):
    """No unit_of_measurement on a water_heater entity, so the scale is read
    off the setpoint bounds: a tank maxes out near 60 in Celsius."""
    line = run(states(away="off", temp=49, bounds=(40, 60)))

    assert "set to 49°C" in line
    assert "°F" not in line


def test_a_whole_setpoint_keeps_no_decimal(run):
    line = run(states(away="off", temp=120.0))

    assert "set to 120°F" in line
    assert "120.0" not in line


def test_a_fractional_setpoint_keeps_its_decimal(run):
    assert "set to 122.5°F" in run(states(away="off", temp=122.5))


def test_a_missing_setpoint_is_dashed_rather_than_invented(run):
    # EcoNet reports null between cloud polls; 0°F would read as a fault.
    assert "set to —," in run(states(away="off", temp=None))

    # Absent key, not just a null one.
    doc = states(away="off")
    del doc[0]["attributes"]["temperature"]
    assert "set to —," in run(doc)


def test_the_rest_of_the_section_is_unchanged(run):
    line = run(states(away="off"))

    assert line == (
        "Heat Pump Water Heater: Mode eco, home (not away), set to 120°F, "
        "running off, 66% hot water available. Power today: 0.1 kWh. "
        "Health: compressor 100%, tank 100%."
    )
