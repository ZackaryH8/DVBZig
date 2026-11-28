#!/usr/bin/env python3
"""Build the UK terrestrial-transmitter scan table from the supplied CSV.

Usage:
    python3 scripts/build_uk_dtv_tables.py path/to/transmitters.csv

The output defaults to data/dtv-tables/uk/transmitters.json.  It deliberately
uses only the Python standard library, including a local British National Grid
(OSGB36) to WGS84 conversion, so rebuilding does not require a GIS install.
"""

from __future__ import annotations

import argparse
import csv
import json
import math
import re
from collections import OrderedDict
from pathlib import Path
from typing import Any


ROOT = Path(__file__).resolve().parents[1]
DEFAULT_OUTPUT = ROOT / "data" / "dtv-tables" / "uk" / "transmitters.json"
DEFAULT_ZIG_OUTPUT = ROOT / "src" / "dvb" / "uk_transmitters.zig"

MUXES = (
    ("PSB1", "BBC A", "DVBT", "2/3", "QAM/64", "8K", "1/32", None),
    ("PSB2", "D3&4", "DVBT", "2/3", "QAM/64", "8K", "1/32", None),
    ("PSB3", "BBC B", "DVBT2", "2/3", "QAM/256", "32K", "1/128", 0),
    ("COM4", "SDN", "DVBT", "3/4", "QAM/64", "8K", "1/32", None),
    ("COM5", "ARQ A", "DVBT", "3/4", "QAM/64", "8K", "1/32", None),
    ("COM6", "ARQ B", "DVBT", "3/4", "QAM/64", "8K", "1/32", None),
)


def nullable(value: str | None) -> str | None:
    value = (value or "").strip()
    return value or None


def number(value: str | None) -> int | float | None:
    value = nullable(value)
    if value is None:
        return None
    parsed = float(value)
    return int(parsed) if parsed.is_integer() else parsed


def slug(value: str) -> str:
    result = re.sub(r"[^a-z0-9]+", "-", value.lower()).strip("-")
    if not result:
        raise ValueError(f"Cannot create a key from {value!r}")
    return result


def grid_ref_to_en(grid_ref: str) -> tuple[int, int]:
    """Convert a standard two-letter Ordnance Survey grid reference to E/N."""
    compact = re.sub(r"\s+", "", grid_ref.upper())
    match = re.fullmatch(r"([A-Z])([A-Z])(\d+)", compact)
    if not match or len(match.group(3)) % 2:
        raise ValueError(f"Invalid British National Grid reference: {grid_ref!r}")

    first, second, digits = match.groups()
    l1, l2 = ord(first) - ord("A"), ord(second) - ord("A")
    if l1 > 7:
        l1 -= 1
    if l2 > 7:
        l2 -= 1
    e100k = ((l1 - 2) % 5) * 5 + (l2 % 5)
    n100k = (19 - (l1 // 5) * 5) - (l2 // 5)
    # The Channel Islands use the same OSGB grid but have negative northings.
    # Do not reject them: they are part of the supplied UK transmitter table.

    precision = len(digits) // 2
    scale = 10 ** (5 - precision)
    return (
        e100k * 100_000 + int(digits[:precision]) * scale,
        n100k * 100_000 + int(digits[precision:]) * scale,
    )


def osgb36_to_wgs84(easting: int, northing: int) -> tuple[float, float]:
    """Return latitude/longitude for OSGB36 easting/northing (about 5 m accuracy)."""
    # Airy 1830 / British National Grid inverse projection.
    a, b = 6377563.396, 6356256.909
    f0 = 0.9996012717
    lat0, lon0 = math.radians(49), math.radians(-2)
    n0, e0 = -100000, 400000
    e2 = 1 - (b * b) / (a * a)
    n = (a - b) / (a + b)
    lat = lat0
    m = -1.0
    while abs(northing - n0 - m) >= 0.00001:
        lat += (northing - n0 - m) / (a * f0)
        ma = (1 + n + (5 / 4) * n**2 + (5 / 4) * n**3) * (lat - lat0)
        mb = (3 * n + 3 * n**2 + (21 / 8) * n**3) * math.sin(lat - lat0) * math.cos(lat + lat0)
        mc = ((15 / 8) * n**2 + (15 / 8) * n**3) * math.sin(2 * (lat - lat0)) * math.cos(2 * (lat + lat0))
        md = (35 / 24) * n**3 * math.sin(3 * (lat - lat0)) * math.cos(3 * (lat + lat0))
        m = b * f0 * (ma - mb + mc - md)

    sin_lat, cos_lat = math.sin(lat), math.cos(lat)
    nu = a * f0 / math.sqrt(1 - e2 * sin_lat**2)
    rho = a * f0 * (1 - e2) / (1 - e2 * sin_lat**2) ** 1.5
    eta2 = nu / rho - 1
    tan_lat = math.tan(lat)
    sec_lat = 1 / cos_lat
    de = easting - e0
    vii = tan_lat / (2 * rho * nu)
    viii = tan_lat / (24 * rho * nu**3) * (5 + 3 * tan_lat**2 + eta2 - 9 * tan_lat**2 * eta2)
    ix = tan_lat / (720 * rho * nu**5) * (61 + 90 * tan_lat**2 + 45 * tan_lat**4)
    x = sec_lat / nu
    xi = sec_lat / (6 * nu**3) * (nu / rho + 2 * tan_lat**2)
    xii = sec_lat / (120 * nu**5) * (5 + 28 * tan_lat**2 + 24 * tan_lat**4)
    xiia = sec_lat / (5040 * nu**7) * (61 + 662 * tan_lat**2 + 1320 * tan_lat**4 + 720 * tan_lat**6)
    lat -= vii * de**2 - viii * de**4 + ix * de**6
    lon = lon0 + x * de - xi * de**3 + xii * de**5 - xiia * de**7

    # OSGB36 cartesian coordinates, then the official OSGB36 -> WGS84 Helmert transform.
    h = 0.0
    nu = a / math.sqrt(1 - e2 * math.sin(lat) ** 2)
    x1 = (nu + h) * math.cos(lat) * math.cos(lon)
    y1 = (nu + h) * math.cos(lat) * math.sin(lon)
    z1 = ((1 - e2) * nu + h) * math.sin(lat)
    tx, ty, tz = 446.448, -125.157, 542.060
    s = 20.4894e-6
    rx, ry, rz = (math.radians(value / 3600) for value in (0.1502, 0.2470, 0.8421))
    x2 = tx + (1 + s) * x1 - rz * y1 + ry * z1
    y2 = ty + rz * x1 + (1 + s) * y1 - rx * z1
    z2 = tz - ry * x1 + rx * y1 + (1 + s) * z1

    # WGS84 cartesian -> ellipsoidal coordinates.
    a, b = 6378137.0, 6356752.3141
    e2 = 1 - (b * b) / (a * a)
    p = math.hypot(x2, y2)
    lat = math.atan2(z2, p * (1 - e2))
    while True:
        nu = a / math.sqrt(1 - e2 * math.sin(lat) ** 2)
        next_lat = math.atan2(z2 + e2 * nu * math.sin(lat), p)
        if abs(next_lat - lat) < 1e-12:
            lat = next_lat
            break
        lat = next_lat
    return round(math.degrees(lat), 6), round(math.degrees(math.atan2(y2, x2)), 6)


def multiplexes(row: dict[str, str]) -> list[dict[str, Any]]:
    result = []
    for column, name, delivery, fec, modulation, mode, guard, stream_id in MUXES:
        channel = number(row[f"{column} Channel"])
        if channel is None:
            continue
        channel = int(channel)
        offset = nullable(row[f"{column} Offset"])
        offset_hz = {"+": 167000, "-": -167000, None: 0}.get(offset)
        if offset_hz is None:
            raise ValueError(f"Unknown channel offset {offset!r} at site {row['Site Name']}")
        item: dict[str, Any] = {
            "name": f"C{channel}{offset or ''} {name}",
            "network": name,
            "channel": channel,
            "channel_offset": offset,
            "frequency_hz": 306_000_000 + channel * 8_000_000 + offset_hz,
            "bandwidth_hz": 8_000_000,
            "delivery_system": delivery,
            "code_rate_hp": fec,
            "code_rate_lp": "NONE",
            "modulation": modulation,
            "transmission_mode": mode,
            "guard_interval": guard,
            "hierarchy": "NONE",
            "inversion": "AUTO",
            "erp_kw": number(row[f"{column} ERP (kW)"]),
        }
        if stream_id is not None:
            item["stream_id"] = stream_id
        result.append(item)
    return result


def site(row: dict[str, str], is_primary: bool) -> dict[str, Any]:
    grid_ref = row["GBNGR"]
    easting, northing = grid_ref_to_en(grid_ref)
    latitude, longitude = osgb36_to_wgs84(easting, northing)
    site_multiplexes = multiplexes(row)
    return {
        "site_number": int(row["Site Number"]),
        "site_name": row["Site Name"],
        "alternative_name": nullable(row["Alternative Form"]),
        "is_primary": is_primary,
        "status": "active" if site_multiplexes else "inactive",
        "broadcast_regions": {
            "itv": nullable(row["ITV Region"]),
            "itv_news": nullable(row["ITV Regional News Service"]),
            "bbc": nullable(row["BBC Region"]),
        },
        "location": {
            "os_grid_reference": grid_ref,
            "easting": easting,
            "northing": northing,
            "latitude": latitude,
            "longitude": longitude,
            "site_height_m": number(row["Site Height (m)"]),
            "average_antenna_height_m": number(row["Average Antenna Height (m)"]),
        },
        "polarisation": nullable(row["Polarisation"]),
        "aerial_group": nullable(row["Aerial Group"]),
        "multiplexes": site_multiplexes,
        "notes": nullable(row["Notes"]),
    }


def primary_rows(group: str, rows: list[dict[str, str]]) -> list[dict[str, str]]:
    exact = [row for row in rows if row["Site Name"] == group]
    if len(exact) == 1:
        return exact
    # Rosneath is the sole source exception: it is represented by HP and VP
    # entries at the same site instead of an entry named simply "Rosneath".
    variants = [row for row in rows if row["Site Name"].startswith(f"{group} ")]
    if not exact and variants:
        return variants
    raise ValueError(f"Expected one primary site for {group!r}; found {len(exact)}")


def build(input_path: Path) -> dict[str, Any]:
    with input_path.open(newline="", encoding="utf-8-sig") as source:
        rows = list(csv.DictReader(source))
    if not rows:
        raise ValueError("The input CSV has no site rows")

    by_group: OrderedDict[str, list[dict[str, str]]] = OrderedDict()
    for row in rows:
        by_group.setdefault(row["Transmitter Group"], []).append(row)

    groups: OrderedDict[str, dict[str, Any]] = OrderedDict()
    for name, group_rows in by_group.items():
        key = slug(name)
        if key in groups:
            raise ValueError(f"Duplicate group key {key!r}")
        primary = primary_rows(name, group_rows)
        primary_ids = {id(row) for row in primary}
        groups[key] = {
            "name": name,
            "primary_sites": [site(row, True) for row in primary],
            "relays": [site(row, False) for row in group_rows if id(row) not in primary_ids],
        }

    return {
        "schema_version": 1,
        "country": "GB",
        "network": "UK terrestrial television",
        "source": {
            "format": "UK transmitter-site CSV",
            "site_count": len(rows),
            "transmitter_group_count": len(groups),
            "active_site_count": sum(
                1
                for group in groups.values()
                for site_record in group["primary_sites"] + group["relays"]
                if site_record["status"] == "active"
            ),
            "coordinate_system": "WGS84 latitude/longitude; derived from supplied OSGB36 grid references",
        },
        "groups": groups,
    }


def zig_string(value: str) -> str:
    """Quote a UTF-8 string for the generated Zig source."""
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\r", "\\r") + '"'


def write_zig_table(table: dict[str, Any], output: Path) -> None:
    """Generate the compact, compile-time selection index used by DVBZig."""
    delivery = {"DVBT": "dvb.sys_dvbt", "DVBT2": "dvb.sys_dvbt2"}
    fec = {"2/3": 2, "3/4": 3}
    modulation = {"QAM/64": 3, "QAM/256": 5}
    transmission_mode = {"8K": 1, "32K": 6}
    guard = {"1/32": 0, "1/128": 5}
    lines = [
        "// Generated by scripts/build_uk_dtv_tables.py; do not edit manually.",
        'const dvb = @import("../dvb.zig");',
        "",
        "pub const Site = struct {",
        "    key: []const u8,",
        "    group_key: []const u8,",
        "    group_name: []const u8,",
        "    site_name: []const u8,",
        "    is_primary: bool,",
        "    latitude: f64,",
        "    longitude: f64,",
        "    targets: []const dvb.ScanTarget,",
        "};",
        "",
        "pub const sites = [_]Site{",
    ]
    for group_key, group in table["groups"].items():
        for site_record in group["primary_sites"] + group["relays"]:
            if site_record["status"] != "active":
                continue
            site_key = f"{group_key}:{site_record['site_number']}"
            lines.append("    .{")
            lines.append(f"        .key = {zig_string(site_key)},")
            lines.append(f"        .group_key = {zig_string(group_key)},")
            lines.append(f"        .group_name = {zig_string(group['name'])},")
            lines.append(f"        .site_name = {zig_string(site_record['site_name'])},")
            lines.append(f"        .is_primary = {'true' if site_record['is_primary'] else 'false'},")
            lines.append(f"        .latitude = {site_record['location']['latitude']},")
            lines.append(f"        .longitude = {site_record['location']['longitude']},")
            lines.append("        .targets = &.{")
            for mux in site_record["multiplexes"]:
                extras = ", .stream_id = 0" if mux.get("stream_id") is not None else ""
                lines.append(
                    "            .{ "
                    f".label = {zig_string(mux['name'])}, .frequency_hz = {mux['frequency_hz']}, "
                    f".transmitter_site = {zig_string(site_record['site_name'])}, "
                    f".delivery_system = {delivery[mux['delivery_system']]}, .code_rate_hp = {fec[mux['code_rate_hp']]}, "
                    f".modulation = {modulation[mux['modulation']]}, .transmission_mode = {transmission_mode[mux['transmission_mode']]}, "
                    f".guard_interval = {guard[mux['guard_interval']]}{extras} "
                    "},"
                )
            lines.append("        },")
            lines.append("    },")
    lines += [
        "};",
        "",
        "pub fn findSite(key: []const u8) ?*const Site {",
        "    for (&sites) |*site| if (std.mem.eql(u8, site.key, key)) return site;",
        "    return null;",
        "}",
        "",
        "pub fn appendSiteTargets(plan: *dvb.ScanPlan, key: []const u8) !void {",
        "    const site = findSite(key) orelse return error.UnknownSite;",
        "    for (site.targets) |target| try plan.appendUnique(target);",
        "}",
        "",
        "const std = @import(\"std\");",
    ]
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text("\n".join(lines) + "\n", encoding="utf-8")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", type=Path, help="CSV supplied by the transmitter data source")
    parser.add_argument("-o", "--output", type=Path, default=DEFAULT_OUTPUT)
    parser.add_argument("--zig-output", type=Path, default=DEFAULT_ZIG_OUTPUT, help="generated Zig selection index")
    args = parser.parse_args()
    table = build(args.input)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(table, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    write_zig_table(table, args.zig_output)
    print(f"Wrote {args.output} and {args.zig_output} ({table['source']['site_count']} sites in {table['source']['transmitter_group_count']} groups)")


if __name__ == "__main__":
    main()
