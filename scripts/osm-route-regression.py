#!/usr/bin/env python3
"""Replay known routes against the installed read-only OSM graph."""
# SPDX-License-Identifier: AGPL-3.0-or-later
import argparse
import json
import math
import os
from pathlib import Path
import subprocess
import sys
import time

ROUTER = Path(__file__).with_name("osm-rail-router.py").resolve()

# Public example corridors, independent of stored user journeys. All station
# coordinates come from the installed offline IRIS table. The deliberately broad
# distance bands are plausibility bounds, not measured route lengths.
CASES = {
    "essen-duisburg": (("Essen Hbf", "Duisburg Hbf"), 15, 40),
    "dortmund-duesseldorf": (("Dortmund Hbf", "Düsseldorf Hbf"), 50, 100),
    "ruhr-three-stops": (("Bochum Hbf", "Essen Hbf", "Duisburg Hbf"), 25, 55),
    "ruhr-rhine": (
        ("Dortmund Hbf", "Bochum Hbf", "Essen Hbf", "Duisburg Hbf",
         "Düsseldorf Hbf", "Leverkusen Mitte", "Köln Messe/Deutz", "Köln Hbf",
         "Bonn Hbf", "Remagen", "Andernach", "Koblenz Hbf"), 150, 260),
    "ruhr-via-wuppertal": (
        ("Dortmund Hbf", "Hagen Hbf", "Wuppertal Hbf", "Solingen Hbf",
         "Köln Messe/Deutz"), 75, 140),
}


def valid_point(point):
    return (isinstance(point, (list, tuple)) and len(point) == 2
            and all(type(value) in (float, int) and math.isfinite(value)
                    for value in point)
            and -90 <= point[0] <= 90 and -180 <= point[1] <= 180)


def distance(a, b):
    lat1, lon1 = map(math.radians, a)
    lat2, lon2 = map(math.radians, b)
    h = (math.sin((lat2 - lat1) / 2) ** 2
         + math.cos(lat1) * math.cos(lat2) * math.sin((lon2 - lon1) / 2) ** 2)
    return 6371000 * 2 * math.asin(math.sqrt(min(1, max(0, h))))


def iris_stations(names):
    """Use only the installed IRIS data, never an online service or PG."""
    if not names:
        return {}
    code = r'''
use strict;
use warnings;
use JSON::PP;
use Travel::Status::DE::IRIS::Stations;
my $json = JSON::PP->new->utf8;
my %wanted = map { $_ => 1 } @{$json->decode(do { local $/; <STDIN> })};
my %found;
for my $s (Travel::Status::DE::IRIS::Stations::get_stations()) {
    my ($ds100, $name, $eva, $lon, $lat) = @$s;
    utf8::decode($name) unless utf8::is_utf8($name);
    next unless $wanted{$name} && defined($lat) && defined($lon);
    push @{$found{$name}}, [0 + $lat, 0 + $lon];
}
print $json->encode(\%found);
'''
    result = subprocess.run(
        ["perl", "-e", code], input=json.dumps(sorted(names)), text=True,
        encoding="utf-8", capture_output=True, timeout=30, check=True,
    )
    return json.loads(result.stdout)


def resolve_stops(names, installed):
    points = []
    for name in names:
        choices = {tuple(p) for p in installed.get(name, []) if valid_point(p)}
        if len(choices) != 1:
            raise ValueError(f"IRIS coordinates for {name} are missing or ambiguous")
        points.append(choices.pop())
    return points


def validate_result(result, names, stops, min_km, max_km):
    if not isinstance(result, dict):
        raise ValueError("Invalid router response")
    if result.get("ok") is not True:
        raise ValueError(result.get("reason") or "Router did not report success")
    points = result.get("polyline")
    indices = result.get("stop_indices")
    if (not isinstance(points, list) or len(points) <= len(stops)
            or not all(valid_point(p) for p in points)):
        raise ValueError("Missing, overly coarse or invalid track geometry")
    if (not isinstance(indices, list) or len(indices) != len(stops)
            or any(type(i) is not int for i in indices)
            or indices[0] != 0 or indices[-1] != len(points) - 1
            or any(a >= b for a, b in zip(indices, indices[1:]))):
        raise ValueError("Stops are missing or not in travel order")
    for name, stop, index in zip(names, stops, indices):
        deviation = distance(stop, points[index])
        if deviation > 301:  # Existing 300 m station radius + rounding
            raise ValueError(f"{name}: rail node is {deviation:.0f} m away")
    km = sum(distance(a, b) for a, b in zip(points, points[1:])) / 1000
    if not min_km <= km <= max_km:
        raise ValueError(f"Route length {km:.1f} km outside {min_km}-{max_km} km")
    return km, len(points)


def run_case(database, case_id, names, stops, min_km, max_km, timeout, profile="rail"):
    print(f"TEST {case_id} ({profile}): {' -> '.join(names)}", flush=True)
    # Retain exact inputs in the output, including any updated IRIS positions.
    print("  Coordinates:", json.dumps(stops, separators=(",", ":")), flush=True)
    started = time.monotonic()
    try:
        process = subprocess.run(
            [sys.executable, "-B", str(ROUTER), "route", str(database)],
            input=json.dumps({"stops": stops, "profile": profile}),
            text=True, encoding="utf-8", capture_output=True,
            timeout=timeout, check=True,
        )
        result = json.loads(process.stdout)
        km, count = validate_result(result, names, stops, min_km, max_km)
        print(f"  OK: {km:.1f} km, {count} points, {time.monotonic()-started:.1f} s",
              flush=True)
        return True
    except subprocess.TimeoutExpired:
        print(f"  ERROR: Timeout ({timeout} s)", flush=True)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"  ERROR: {error}", flush=True)
        if isinstance(error, subprocess.CalledProcessError) and error.stderr:
            print(error.stderr[-1000:], flush=True)
    return False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--database", type=Path, default=(
        os.environ.get("TRAVELYNX_OSM_RAIL_DB") or "/var/lib/travelynx/osm/rail.sqlite"))
    parser.add_argument("--case", action="append", choices=CASES,
                        help="Run selected case(s) only")
    parser.add_argument("--profile", choices=("rail", "auto"), default="rail")
    parser.add_argument("--timeout", type=int,
                        default=os.environ.get("TRAVELYNX_OSM_TIMEOUT") or "600")
    args = parser.parse_args()
    if not 1 <= args.timeout <= 3600:
        parser.error("--timeout must be 1..3600 seconds")
    if not args.database.is_file():
        parser.error(f"OSM graph not found: {args.database}")

    selected = list(dict.fromkeys(args.case or CASES))
    needed = {name for case in selected for name in CASES[case][0]}
    try:
        installed = iris_stations(needed)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"Cannot read IRIS station data: {error}", file=sys.stderr)
        installed = {}
    passed = 0
    for case in selected:
        names, min_km, max_km = CASES[case]
        try:
            stops = resolve_stops(names, installed)
        except ValueError as error:
            print(f"ERROR {case}: {error}", flush=True)
            continue
        passed += run_case(args.database, case, names, stops, min_km, max_km, args.timeout, args.profile)
    print(f"{passed}/{len(selected)} routes passed", flush=True)
    return 0 if passed == len(selected) else 1


if __name__ == "__main__":
    sys.exit(main())
