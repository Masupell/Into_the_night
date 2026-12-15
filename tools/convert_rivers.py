"""Bakes the rivers from HydroRIVERS into polylines per tile, with a water level and width per point.

The lines come from a 15 arc second flow grid, so they are stair steps. They get resampled, moved out of the high
pixels next to a valley and smoothed. The level only goes down along a river, starts and ends at the level of lakes
and the sea, and side rivers end at the level of the river they flow into. Parts inside lakes and the sea are left out.

Big rivers in the far north follow GRWL, HydroRIVERS is off there. River ends get narrower until nothing is left,
in the water they go on a bit under the surface.

HydroRIVERS never splits, so the delta channels come from GRWL: its tidal channels that HydroRIVERS doesn't have,
and whatever connects to them upstream, only the part near the sea counts as tidal. Canals only if they connect
something on both ends (the Suez canal ends in the sea).
Widths are the ones GRWL measured, where it has the river, otherwise they come from the discharge.

HydroRIVERS v1.0 (Lehner & Grill 2013, https://www.hydrosheds.org/products/hydrorivers)
GRWL (Allen & Pavelsky 2018, https://doi.org/10.5281/zenodo.1297434), license CC BY 4.0

Output:
  <out>.bin   table of (offset, bytes) as uint32 per tile, level after level, index (face * n + y) * n + x with n = 2^level.
              Each tile is a list of pieces: uint16 vertex count, then per vertex
              uint16 x, uint16 y (0..65535 across the tile), int16 level in meters, uint16 real width in meters,
              uint8 taper (0..127 for 0..TAPER_MAX, how much of the width is left, over 1 wider at joins) + 128 for delta channels,
              int8 shift (the middle moves left by this many widths, -127..127 for -SHIFT_MAX..SHIFT_MAX).
              Pieces go downstream and are cut at the tile borders
  <out>.json  levels, table size, ...

Usage (from the project root):
  tools/.venv/bin/python tools/convert_rivers.py data/etopo_lakes_30s data/water_30s \\
      data/source/hydrorivers/HydroRIVERS_v10_shp.zip data/source/grwl/GRWL_vector_V01.01.zip data/earth_rivers --max-level 7
"""

import argparse
import json
import struct
import time
import zipfile
from pathlib import Path

import numpy as np
import scipy.ndimage as nd
import shapely
from pyogrio.raw import read
from scipy.spatial import cKDTree

MIN_DISCHARGE = 100.0  # m3/s
RESAMPLE_DEGREES = 1.0 / 240.0  # 15 arc seconds
SMOOTH_SIGMA = 1.5  # resampled points
SNAP_ABOVE = 30  # meters, points this far above the lowest pixel around move there
EXTEND_PIXELS = 40  # river ends this close to water get extended to it
JOIN_POINTS = 8  # how many points of a side river bend to meet the main river
WIDTH_FACTOR = 7.0  # width = factor * discharge ^ exponent
WIDTH_EXPONENT = 0.5
WIDTH_WINDOW = 1  # pixels around a point to look for a GRWL width
WIDTH_MEDIAN = 15  # resampled points
WIDTH_SMOOTH = 20.0  # resampled points
POINT_METERS = 460.0  # real distance of the resampled points, about
HEAD_TAPER = 16  # points until a river has its width
END_TAPER = 12  # same for loose ends of delta channels
# Joins: the banks of a side river curve into the main river's banks. Needs the game widths, same as the defaults in planet.gd
FILLET_WIDTHS = 1.0  # curve radius, in side river widths
FILLET_STEPS = 6  # points per radius along the curve
FILLET_SAMPLES = 61  # steps out from the bank to find where the water stops
FILLET_CHECKS = 8  # points checked between two edge points
FILLET_SHRINKS = 12  # tries to pull an edge off the land
FILLET_REACH = 2.5  # that far out, in radii
FILLET_MAIN_POINTS = 10  # points of the main river on each side of the join, for its real shape
FILLET_MAIN_INSIDE = 0.9  # of its half width, the side river's end stays this far in so it doesn't show
FILLET_MIN_SIN = 0.35  # sine of the angle between the rivers, under this no curve
FILLET_FADE_SIN = 0.3  # over this much more the curve grows to full size
GAME_METERS_PER_DEGREE = 111320.0 / 20.0  # the planet is 1/20 of the Earth
GAME_WIDTH_SCALE, GAME_WIDE_FROM, GAME_WIDE_SCALE, GAME_MIN_WIDTH = 0.15, 1000.0, 0.05, 7.0
GAME_CHANNEL_SCALE, GAME_CHANNEL_MIN_WIDTH = 0.075, 3.0
TAPER_MAX = 1.0 + 2.0 * FILLET_WIDTHS * FILLET_REACH  # stored taper goes up to this, over 1 is wider
SHIFT_MAX = FILLET_WIDTHS * FILLET_REACH  # stored shift of the middle, in river widths
THROUGH_OVERLAP = 3  # points they go on along each other, so a corner there has no notch
THROUGH_POINTS = 7  # a channel meeting another one this close to its end is one channel, cut in two by GRWL
WATER_GAP = 6  # points, over shorter stretches of water a river only gets thin
MOUTH_MIN = 8  # points a river goes on in the water
MOUTH_MAX = 40
MOUTH_WIDTHS = 3.0  # that long, in river widths
MOUTH_SINK = 40.0  # meters under the water surface at the very end, so it goes under the bed
NORTH_LAT = 55.0  # above this big rivers follow GRWL
NORTH_FLOW = 500.0  # m3/s
NORTH_REACH = 10.0 / 6371.0  # 10 km on the unit sphere
NORTH_SMOOTH = 6.0  # resampled points
WIDTH_RATIO = (0.25, 6.0)  # measured width against the discharge one, for side rivers next to wide ones
JOIN_SKIP = 8  # end of a side river, this close to the main river the width would be the main river's
RIVER = 0  # GRWL lakeFlag
TIDAL = 2
LAKE = 1
CANAL = 3
CHANNEL_MIN_WIDTH = 100  # meters
CHANNEL_MIN_POINTS = 100  # GRWL points, 30 m apart
CHANNEL_COVERED = 2  # pixels around HydroRIVERS, those channels are the same river
CHANNEL_JOIN = 3.0 / 6371.0  # 3 km on the unit sphere, channel ends this close to something connect to it
CHANNEL_WATER_PIXELS = 4  # channel ends this close to water reach it
CHANNEL_MAX_WIDTH = 1500.0  # meters, wider ones are bays in GRWL but land in the heights
CHANNEL_WIDTH_MEDIAN = 31  # GRWL points, 30 m apart
CHANNEL_MAX_FLOW = 1500.0  # m3/s for the coarser levels, so a delta doesn't show up from space
DEAD_END_POINTS = 60  # shorter channels with a loose end are dropped
NO_LAND = 32767
# --water-out: a water level just under every river, so the game fades its detail noise there like around lakes
SINK = 24.0  # meters under the river, the game's bed is 1.5 game m (12 m) deep
SINK_CORE = 1.0  # pixels past the river's edge at the full sink
SINK_SLOPE = 150.0  # meters per pixel further out, the game's detail fades over 442 m
SINK_PIXELS = 3  # that far past the core
SINK_DRY = 10  # meters under the lowest ground around, so it never counts as water

# CubeSphere.FACES: [top_left, top_right, bottom_right, bottom_left]
FACES = np.array([
    [(-1, 1, 1), (1, 1, 1), (1, -1, 1), (-1, -1, 1)],      # 0 Front (+Z)
    [(1, 1, 1), (1, 1, -1), (1, -1, -1), (1, -1, 1)],      # 1 Right (+X)
    [(1, 1, -1), (-1, 1, -1), (-1, -1, -1), (1, -1, -1)],  # 2 Back  (-Z)
    [(-1, 1, -1), (-1, 1, 1), (-1, -1, 1), (-1, -1, -1)],  # 3 Left  (-X)
    [(-1, 1, -1), (1, 1, -1), (1, 1, 1), (-1, 1, 1)],      # 4 Top   (+Y)
    [(-1, -1, 1), (1, -1, 1), (1, -1, -1), (-1, -1, -1)],  # 5 Bottom(-Y)
], dtype=np.float64)


def lon_lat_to_dir(lon, lat):
    # north pole at -Y, like the planet
    lon, lat = np.radians(lon), np.radians(lat)
    return np.stack([np.cos(lat) * np.cos(lon), -np.sin(lat), np.cos(lat) * np.sin(lon)], -1)


def get_face(d):
    # CubeSphere.get_face
    a = np.abs(d)
    return np.where((a[..., 0] >= a[..., 1]) & (a[..., 0] >= a[..., 2]), np.where(d[..., 0] > 0, 1, 3),
                    np.where(a[..., 1] >= a[..., 2], np.where(d[..., 1] > 0, 4, 5), np.where(d[..., 2] > 0, 0, 2)))


def unspherify_pair(a, b):
    # CubeSphere.unspherify_pair
    a2, b2 = a * a * 2.0, b * b * 2.0
    inner = -a2 + b2 - 3.0
    root = -np.sqrt(np.maximum(0.0, inner * inner - 12.0 * a2))
    x = np.sqrt(np.maximum(0.0, root + a2 - b2 + 3.0)) * np.sqrt(0.5) * np.sign(a)
    y = np.sqrt(np.maximum(0.0, root - a2 + b2 + 3.0)) * np.sqrt(0.5) * np.sign(b)
    return np.clip(x, -1.0, 1.0), np.clip(y, -1.0, 1.0)


def face_uv(d, face):
    # CubeSphere.get_face_uv
    c = FACES[face]
    cube = np.empty(d.shape)
    if face in (0, 2):
        cube[..., 0], cube[..., 1] = unspherify_pair(d[..., 0], d[..., 1])
        cube[..., 2] = c[0][2]
    elif face in (1, 3):
        cube[..., 1], cube[..., 2] = unspherify_pair(d[..., 1], d[..., 2])
        cube[..., 0] = c[0][0]
    else:
        cube[..., 0], cube[..., 2] = unspherify_pair(d[..., 0], d[..., 2])
        cube[..., 1] = c[0][1]
    to_p = cube - c[0]
    return np.clip(to_p @ (c[1] - c[0]) / 4.0, 0.0, 1.0), np.clip(to_p @ (c[3] - c[0]) / 4.0, 0.0, 1.0)


def read_reaches(path, min_discharge):
    shp = f"/vsizip/{path}/HydroRIVERS_v10_shp/HydroRIVERS_v10.shp"
    # columns come back in file order
    meta, _, _, columns = read(shp, columns=["HYRIV_ID", "NEXT_DOWN", "DIS_AV_CMS"], read_geometry=False)
    table = dict(zip(meta["fields"], columns))
    index = {int(i): n for n, i in enumerate(table["HYRIV_ID"])}
    down = table["NEXT_DOWN"]
    keep = table["DIS_AV_CMS"] >= min_discharge
    # everything downstream too, so no river just stops
    for n in np.nonzero(keep)[0]:
        while True:
            n = index.get(int(down[n]))
            if n is None or keep[n]:
                break
            keep[n] = True
    extra = table["HYRIV_ID"][keep & (table["DIS_AV_CMS"] < min_discharge)]
    where = f"DIS_AV_CMS >= {min_discharge}"
    if len(extra):
        where += " OR HYRIV_ID IN (" + ",".join(str(int(i)) for i in extra) + ")"
    meta, _, wkb, columns = read(shp, columns=["HYRIV_ID", "NEXT_DOWN", "DIST_DN_KM", "DIS_AV_CMS"], where=where)
    table = dict(zip(meta["fields"], columns))
    return shapely.from_wkb(wkb), table["HYRIV_ID"], table["NEXT_DOWN"], table["DIST_DN_KM"], table["DIS_AV_CMS"], len(extra)


def build_stems(ids, down, discharge):
    # A stem follows the biggest river upstream, the others end at it
    index = {int(i): n for n, i in enumerate(ids)}
    next_reach = np.array([index.get(int(d), -1) for d in down])
    main_upstream = np.full(len(ids), -1)
    for n, m in enumerate(next_reach):
        if m >= 0 and (main_upstream[m] < 0 or discharge[n] > discharge[main_upstream[m]]):
            main_upstream[m] = n
    stems = []
    for n in range(len(ids)):
        m = next_reach[n]
        if m >= 0 and main_upstream[m] == n:
            continue  # part of a longer stem
        # n is the end of a side river or nothing flows on: walk upstream
        stem = [n]
        while main_upstream[stem[-1]] >= 0:
            stem.append(main_upstream[stem[-1]])
        stems.append(stem[::-1])
    return stems, next_reach


def read_grwl(path):
    # 64 million points, reading the shapefiles takes a while, so this is kept next to the zip
    cache = path.with_name("grwl_points.npz")
    if cache.exists():
        data = np.load(cache)
        return {key: data[key] for key in data.files}
    names = [info.filename for info in zipfile.ZipFile(path).infolist() if info.filename.endswith(".shp")]
    parts = []
    for tile, name in enumerate(names):
        meta, _, _, columns = read(f"/vsizip/{path}/{name}", columns=["width_m", "segmentID", "segmentInd", "lakeFlag", "lon", "lat"], read_geometry=False)
        table = dict(zip(meta["fields"], columns))
        if len(table["lon"]) == 0:
            continue
        parts.append({
            "lon": table["lon"].astype(np.float32),
            "lat": table["lat"].astype(np.float32),
            "width": np.clip(table["width_m"], 0, 65535).astype(np.uint16),
            "flag": table["lakeFlag"].astype(np.uint8),
            "segment": table["segmentID"].astype(np.int64) + tile * 1000000,  # only unique per file
            "order": table["segmentInd"].astype(np.int64),
        })
    points = {key: np.concatenate([part[key] for part in parts]) for key in parts[0]}
    np.savez(cache, **points)
    return points


def width_grid(grwl, shape):
    # Median of the GRWL widths per pixel
    usable = (grwl["flag"] != LAKE) & (grwl["flag"] != CANAL)
    row, col = pixel_of(np.stack([grwl["lon"][usable], grwl["lat"][usable]], -1).astype(np.float64), shape)
    keys = (row * shape[1] + col) * 65536 + grwl["width"][usable].astype(np.int64)
    del usable, row, col
    keys.sort()
    cells = keys >> 16
    bounds = np.concatenate(([0], np.flatnonzero(cells[1:] != cells[:-1]) + 1, [len(keys)]))
    grid = np.zeros(shape, dtype=np.uint16)
    grid.flat[cells[bounds[:-1]]] = keys[(bounds[:-1] + bounds[1:]) // 2] & 65535
    return grid


def follow_grwl(points_of, flow_of, grwl):
    # Big rivers in the north move to the nearest GRWL line. Returns which points moved
    wide = (grwl["lat"] >= NORTH_LAT - 1.0) & (grwl["width"] >= CHANNEL_MIN_WIDTH) & (grwl["flag"] != LAKE) & (grwl["flag"] != CANAL)
    lines = np.stack([grwl["lon"][wide], grwl["lat"][wide]], -1).astype(np.float64)
    tree = cKDTree(lon_lat_to_dir(lines[:, 0], lines[:, 1]))
    moved_of = []
    for i, points in enumerate(points_of):
        moved = np.zeros(len(points), dtype=bool)
        want = (points[:, 1] >= NORTH_LAT) & (flow_of[i] >= NORTH_FLOW)
        if want.any():
            distance, hit = tree.query(lon_lat_to_dir(points[want, 0], points[want, 1]), distance_upper_bound=NORTH_REACH)
            found = np.zeros(len(points), dtype=np.float64)
            offset = np.zeros(points.shape)
            good = np.isfinite(distance)
            found[np.flatnonzero(want)[good]] = 1.0
            offset[np.flatnonzero(want)[good]] = lines[hit[good]] - points[want][good]
            weight = nd.gaussian_filter1d(found, NORTH_SMOOTH, mode="nearest")
            smooth = nd.gaussian_filter1d(offset, NORTH_SMOOTH, axis=0, mode="nearest") / np.maximum(weight, 1e-6)[:, None]
            points_of[i] = points + smooth * np.minimum(weight * 3.0, 1.0)[:, None]
            moved = weight > 0.1
        moved_of.append(moved)
    return moved_of


def find_channels(grwl, wet, covered, shape):
    # Stretches of channels nothing else has yet
    row, col = pixel_of(np.stack([grwl["lon"], grwl["lat"]], -1).astype(np.float64), shape)
    usable = (grwl["flag"] != LAKE) & ~wet[row, col] & ~covered[row, col]
    picked = np.flatnonzero(usable)
    del row, col, usable
    picked = picked[np.lexsort((grwl["order"][picked], grwl["segment"][picked]))]
    segment, order = grwl["segment"][picked], grwl["order"][picked]
    breaks = np.flatnonzero((segment[1:] != segment[:-1]) | (order[1:] - order[:-1] > 3)) + 1
    bounds = np.concatenate(([0], breaks, [len(picked)]))
    channels = []
    for a, b in zip(bounds[:-1], bounds[1:]):
        # the typical width, single points are often narrower
        if b - a >= CHANNEL_MIN_POINTS and np.median(grwl["width"][picked[a:b]]) >= CHANNEL_MIN_WIDTH:
            run = picked[a:b]
            kind = TIDAL if (grwl["flag"][run] == TIDAL).mean() >= 0.5 else CANAL if (grwl["flag"][run] == CANAL).mean() >= 0.5 else RIVER
            width = nd.median_filter(grwl["width"][run].astype(np.float64), size=CHANNEL_WIDTH_MEDIAN, mode="nearest")
            channels.append((np.stack([grwl["lon"][run], grwl["lat"][run]], -1).astype(np.float64), width, kind))
    return channels


def measured_widths(points, flow, grwl_width, skip_end):
    # GRWL where it has the river, smooth along the river, the discharge width elsewhere
    formula = WIDTH_FACTOR * flow ** WIDTH_EXPONENT
    row, col = pixel_of(points, grwl_width.shape)
    # its own pixel if it has one, the median around it otherwise, so a channel next to it doesn't count
    around = np.empty((len(points), (2 * WIDTH_WINDOW + 1) ** 2), dtype=np.float64)
    k = 0
    for dy in range(-WIDTH_WINDOW, WIDTH_WINDOW + 1):
        for dx in range(-WIDTH_WINDOW, WIDTH_WINDOW + 1):
            around[:, k] = grwl_width[np.clip(row + dy, 0, grwl_width.shape[0] - 1), (col + dx) % grwl_width.shape[1]]
            k += 1
    has = (around > 0.0).sum(axis=1)
    around[around <= 0.0] = np.inf
    around.sort(axis=1)
    found = around[np.arange(len(points)), np.maximum(has - 1, 0) // 2]
    found[has == 0] = 0.0
    own = grwl_width[row, col] > 0
    found[own] = grwl_width[row, col][own]
    valid = found > 0.0
    if skip_end:
        valid[-JOIN_SKIP:] = False
    ratio = np.zeros(len(points))
    ratio[valid] = nd.median_filter(np.log(np.clip(found[valid] / formula[valid], *WIDTH_RATIO)), size=WIDTH_MEDIAN, mode="nearest") if valid.any() else 0.0
    weight = nd.gaussian_filter1d(valid.astype(np.float64), WIDTH_SMOOTH, mode="nearest")
    smooth = nd.gaussian_filter1d(ratio, WIDTH_SMOOTH, mode="nearest")
    return formula * np.exp(smooth / np.maximum(weight, 1e-6) * np.minimum(weight * 4.0, 1.0))


def extend_to_water(point, wet, radius=EXTEND_PIXELS):
    # Nearest water in a window around the end of a river
    col = int((point[0] + 180.0) * 120.0) % wet.shape[1]
    row = min(max(int((90.0 - point[1]) * 120.0), 0), wet.shape[0] - 1)
    if wet[row, col]:
        return None, 0.0
    r0, r1 = max(row - radius, 0), min(row + radius + 1, wet.shape[0])
    c0, c1 = max(col - radius, 0), min(col + radius + 1, wet.shape[1])
    ys, xs = np.nonzero(wet[r0:r1, c0:c1])
    if len(ys) == 0:
        return None, -1.0
    distances = np.hypot(ys + r0 - row, xs + c0 - col)
    best = np.argmin(distances)
    if distances[best] > radius:
        return None, -1.0
    return np.array([(xs[best] + c0 + 0.5) / 120.0 - 180.0, 90.0 - (ys[best] + r0 + 0.5) / 120.0]), distances[best]


def resample(points, values):
    steps = np.hypot(*(points[1:] - points[:-1]).T)
    s = np.concatenate(([0.0], np.cumsum(steps)))
    count = max(int(np.ceil(s[-1] / RESAMPLE_DEGREES)), 1) + 1
    t = np.linspace(0.0, s[-1], count)
    return np.stack([np.interp(t, s, points[:, 0]), np.interp(t, s, points[:, 1])], -1), np.interp(t, s, values)


def smooth_pinned(points):
    # The ends stay where they are: mirrored through the end point
    n = len(points)
    if n < 3:
        return points
    pad = min(int(SMOOTH_SIGMA * 4) + 1, n - 1)
    head = 2.0 * points[0] - points[pad:0:-1]
    tail = 2.0 * points[-1] - points[-2:-pad - 2:-1]
    smoothed = nd.gaussian_filter1d(np.concatenate((head, points, tail)), SMOOTH_SIGMA, axis=0, mode="nearest")
    return smoothed[pad:pad + n]


def dry_runs(in_water, count):
    # Dry stretches with one point in the water on both sides, so they reach the shore
    edges = np.flatnonzero(np.diff(np.concatenate(([False], ~in_water, [False])).astype(np.int8)))
    runs = []
    for a, b in zip(edges[::2], edges[1::2]):
        # over a few water pixels it just goes on
        if runs and a - runs[-1][1] <= WATER_GAP:
            runs[-1][1] = b
        else:
            runs.append([a, b])
    return [(max(a - 1, 0), min(b + 1, count)) for a, b in runs]


def mouth(points, in_water, index, step, width, level):
    # The part that goes on in the water, past the point at index, step is the direction along the line
    count = int(np.clip(width * MOUTH_WIDTHS / POINT_METERS, MOUTH_MIN, MOUTH_MAX))
    n = len(points)
    extra = []
    i = index + step
    while len(extra) < count and 0 <= i < n and in_water[i]:
        extra.append(points[i])
        i += step
    if len(extra) < count and not 0 <= i < n:
        # the line ends, straight on
        back = points[max(min(index - step * 4, n - 1), 0)]
        direction = points[index] - back
        length = np.hypot(*direction)
        if length > 0.0:
            direction = direction / length * RESAMPLE_DEGREES
            last = extra[-1] if extra else points[index]
            while len(extra) < count:
                last = last + direction
                extra.append(last)
    if not extra:
        return None
    left = np.linspace(1.0, 0.0, len(extra) + 1)[1:]
    return np.array(extra), level - MOUTH_SINK * (1.0 - left), left


def game_width(width, channel):
    if channel:
        return max(width * GAME_CHANNEL_SCALE, GAME_CHANNEL_MIN_WIDTH)
    return max(min(width, GAME_WIDE_FROM) * GAME_WIDTH_SCALE + max(width - GAME_WIDE_FROM, 0.0) * GAME_WIDE_SCALE, GAME_MIN_WIDTH)


def fillet(points, run, flow, main_half, main_points, main_halves):
    # The end of a river that runs into the middle of another one: wider near the other river's bank,
    # so the banks curve into each other instead of a hard corner. main_half in game meters,
    # main_points / main_halves: the main river around the join (lon / lat, game meters)
    side = game_width(run[-1, 1], run[-1, 3] > 0.5)
    radius = FILLET_WIDTHS * side
    reach = FILLET_REACH * radius  # the stored extra width goes up to this
    step = np.hypot(np.diff(points[:, 0]) * np.cos(np.radians(points[1:, 1])), np.diff(points[:, 1])) * GAME_METERS_PER_DEGREE
    keep = np.concatenate((step > 1e-6, [True]))
    points, run, flow = points[keep], run[keep], flow[keep]
    if len(points) < 2:
        return points, run, flow
    step = np.hypot(np.diff(points[:, 0]) * np.cos(np.radians(points[1:, 1])), np.diff(points[:, 1])) * GAME_METERS_PER_DEGREE
    from_end = np.concatenate((np.cumsum(step[::-1])[::-1], [0.0]))
    near = (main_half + side) / FILLET_MIN_SIN + reach
    # more points along the curve
    finer = np.arange(0.0, min(near, from_end[0]), max(radius / FILLET_STEPS, 1.0))
    at = np.unique(np.concatenate((from_end, finer)))[::-1]
    def along(values):
        values = values.reshape(len(from_end), -1)
        return np.stack([np.interp(at[::-1], from_end[::-1], values[::-1, k])[::-1] for k in range(values.shape[1])], -1)
    points, run, flow = along(points), along(run), along(flow)[:, 0]
    # flat game meters around the end
    origin = points[-1]
    cos_lat = np.cos(np.radians(origin[1]))
    xy = (points - origin) * (cos_lat, 1.0) * GAME_METERS_PER_DEGREE
    main_xy = (main_points - origin) * (cos_lat, 1.0) * GAME_METERS_PER_DEGREE
    tangent = np.gradient(xy, axis=0)
    tangent /= np.maximum(np.hypot(tangent[:, 0], tangent[:, 1]), 1e-9)[:, None]
    left = np.stack([-tangent[:, 1], tangent[:, 0]], -1)
    rows = np.flatnonzero(at < near)
    extras = []
    for sign in (1.0, -1.0):  # left, right looking downstream
        extra = np.zeros(len(at))
        bank = xy[rows] + sign * 0.5 * side * left[rows]
        extra[rows] = fillet_bank(bank, sign * left[rows], tangent[rows], at[rows], xy[rows], 0.5 * side, main_xy, main_halves, radius, reach)
        extras.append(extra)
    run[:, 2] *= (side + extras[0] + extras[1]) / side
    # the middle moves toward the wider side, in widths of the river, to the left
    run[:, 4] = 0.5 * (extras[0] - extras[1]) / side
    return points, run, flow


def fillet_bank(bank, out, tangent, at, side_xy, side_half, main_xy, main_halves, radius, reach):
    # How far one bank of the side river goes out per point (going downstream to the end), so it curves into the
    # main river's bank. A circle in the land between them touches both banks. Each point goes out as far as there
    # is water (side river, the corner outside the circle, the main river), the edge between two points must not
    # cover land. The main river is drawn first and hides the rest
    extra = np.zeros(len(bank))
    main_halves = main_halves * FILLET_MAIN_INSIDE  # so the curve ends under the main river
    margin = ribbon_margin(bank, main_xy, main_halves).min(-1)
    entering = np.flatnonzero((margin[:-1] > 0.0) & (margin[1:] <= 0.0))
    if len(entering) == 0:
        return extra
    c = entering[-1] + 1
    t = margin[c - 1] / (margin[c - 1] - margin[c])
    corner = bank[c - 1] + (bank[c] - bank[c - 1]) * t
    corner_at = at[c - 1] + (at[c] - at[c - 1]) * t
    # angle of the land between the banks, nearly parallel rivers get no curve
    up = -(tangent[c - 1] + tangent[c])
    up /= max(np.hypot(*up), 1e-9)
    nearest = int(np.argmin(ribbon_margin(corner, main_xy, main_halves)))
    away = main_xy[nearest + 1] - main_xy[nearest]
    away /= max(np.hypot(*away), 1e-9)
    if away @ out[c] < 0.0:
        away = -away
    angle = np.arccos(np.clip(up @ away, -1.0, 1.0))
    radius *= np.clip((np.sin(angle) - FILLET_MIN_SIN) / FILLET_FADE_SIN, 0.0, 1.0)
    # the circle's middle is that far from both banks, smaller if the curve would get too long
    center = None
    for _ in range(8):
        if radius < 0.5:
            break
        offset = bank[:c] + out[:c] * radius
        gap = ribbon_margin(offset, main_xy, main_halves).min(-1) - radius
        crossing = np.flatnonzero((gap[:-1] > 0.0) & (gap[1:] <= 0.0))
        if len(crossing) > 0:
            j = crossing[-1]
            s = gap[j] / (gap[j] - gap[j + 1])
            center_at = at[j] + (at[j + 1] - at[j]) * s
            if center_at - corner_at <= reach:
                center = offset[j] + (offset[j + 1] - offset[j]) * s
                touch_side = bank[j] + (bank[j + 1] - bank[j]) * s
                side_bank = bank[j + 1:c]
                break
        radius *= 0.75
    if center is None:
        return extra
    a, b = main_xy[:-1], main_xy[1:]
    t = np.clip(((center - a) * (b - a)).sum(-1) / np.maximum(((b - a) ** 2).sum(-1), 1e-12), 0.0, 1.0)
    foot = a + (b - a) * t[:, None]
    k = int(np.argmin(np.hypot(*(center - foot).T) - (main_halves[:-1] + (main_halves[1:] - main_halves[:-1]) * t)))
    toward = (center - foot[k]) / max(np.hypot(*(center - foot[k])), 1e-9)
    touch_main = foot[k] + toward * (main_halves[k] + (main_halves[k + 1] - main_halves[k]) * t[k])
    # its sides along the real banks, those aren't straight
    main_bank = corner + (touch_main - corner) * np.linspace(0.0, 1.0, FILLET_CHECKS + 2)[1:-1, None]
    a, b = main_xy[:-1], main_xy[1:]
    t = np.clip(((main_bank[:, None] - a) * (b - a)).sum(-1) / np.maximum(((b - a) ** 2).sum(-1), 1e-12), 0.0, 1.0)
    foot = a + (b - a) * t[..., None]
    distance = np.hypot(*np.moveaxis(main_bank[:, None] - foot, -1, 0))
    k = np.argmin(distance - (main_halves[:-1] + (main_halves[1:] - main_halves[:-1]) * t), axis=1)
    rows_k = np.arange(len(main_bank))
    foot, distance = foot[rows_k, k], np.maximum(distance[rows_k, k], 1e-9)
    halves_k = main_halves[k] + (main_halves[k + 1] - main_halves[k]) * t[rows_k, k]
    main_bank = foot + (main_bank - foot) * (halves_k / distance)[:, None]
    corner_area = [touch_side] + list(side_bank) + [corner] + list(main_bank) + [touch_main, center]

    def wet(xy, round_corner):
        water = ribbon_margin(xy, main_xy, main_halves).min(-1) <= 0.0
        water |= ribbon_margin(xy, side_xy, np.full(len(side_xy), side_half)).min(-1) <= 0.02 * side_half
        area = in_polygon(xy, corner_area)
        if round_corner:
            area &= ((xy - center) ** 2).sum(-1) >= radius * radius
        return water | area

    rows = np.flatnonzero(at <= center_at)
    samples = np.linspace(0.0, reach, FILLET_SAMPLES)
    water = wet(bank[rows, None, :] + samples[None, :, None] * out[rows, None, :], True)
    water[:, 0] = True
    found = np.where((~water).any(1), samples[np.maximum(np.argmax(~water, 1) - 1, 0)], samples[-1])
    # in the main river only as far as needed to reach the curve's end
    past = rows >= c
    found[past] = np.minimum(found[past], 1.1 * np.hypot(*(touch_main - bank[rows[past]]).T))
    # between two points the edge may cut a bit into the circle, not into land outside the corner
    between = np.linspace(0.0, 1.0, FILLET_CHECKS + 2)[1:-1]
    for _ in range(FILLET_SHRINKS):
        edge = bank[rows] + found[:, None] * out[rows]
        line = edge[:-1, None, :] + (edge[1:] - edge[:-1])[:, None, :] * between[None, :, None]
        bad = np.flatnonzero(~wet(line, False).all(1))
        if len(bad) == 0:
            break
        pick = np.where(found[bad] >= found[bad + 1], bad, bad + 1)
        found[pick] *= 0.7
    extra[rows] = found
    return np.minimum(extra, reach)


def in_polygon(xy, corners):
    # points (..., 2) inside the polygon, even-odd
    x, y = xy[..., 0], xy[..., 1]
    inside = np.zeros(xy.shape[:-1], dtype=bool)
    for p, q in zip(corners, corners[1:] + corners[:1]):
        crosses = (p[1] > y) != (q[1] > y)
        x_cross = p[0] + (y - p[1]) * (q[0] - p[0]) / np.where(q[1] == p[1], 1e-12, q[1] - p[1])
        inside ^= crosses & (x < x_cross)
    return inside


def ribbon_margin(xy, line, halves):
    # per segment of the polyline (n, 2) how far points (..., 2) are outside its half width, half widths per point
    a, b = line[:-1], line[1:]
    ab = b - a
    length2 = np.maximum((ab * ab).sum(-1), 1e-12)
    p = xy[..., None, :] - a
    t = np.clip((p * ab).sum(-1) / length2, 0.0, 1.0)
    distance = np.hypot(*np.moveaxis(p - ab * t[..., None], -1, 0))
    return distance - (halves[:-1] + (halves[1:] - halves[:-1]) * t)


def join_at(points, widths, index, channel):
    # What fillet needs from the river something runs into
    near = slice(max(index - FILLET_MAIN_POINTS, 0), min(index + FILLET_MAIN_POINTS + 1, len(points)))
    halves = np.array([0.5 * game_width(width, channel) for width in widths[near]])
    return 0.5 * game_width(widths[index], channel), points[near].copy(), halves


def build_pieces(points, level, width, flow, in_water, loose_start, loose_end, channel, join_start=None, join_end=None):
    # join_start / join_end: the river it runs into there (join_at)
    # What gets baked: the dry stretches with their ends done. Rows of the data: level, width, taper, is channel, shift
    pieces = []
    for a, b in dry_runs(in_water, len(points)):
        if b - a < 2:
            continue
        run = np.stack([level[a:b], width[a:b], np.ones(b - a), np.full(b - a, float(channel)), np.zeros(b - a)], -1)
        run_points = points[a:b]
        run_flow = flow[a:b]
        count = b - a
        if loose_start and a == 0 and not in_water[0]:
            k = min(HEAD_TAPER, count // 2 + 1)
            run[:k, 2] = np.minimum(run[:k, 2], np.linspace(0.0, 1.0, k + 1)[:-1])
        if loose_end and b == len(points) and not in_water[-1]:
            k = min(END_TAPER, count // 2 + 1)
            run[-k:, 2] = np.minimum(run[-k:, 2], np.linspace(1.0, 0.0, k + 1)[1:])
        # joins keep their width up to the middle of the other river, that one is drawn first and hides the rest
        if join_end is not None and b == len(points) and not in_water[-1]:
            run_points, run, run_flow = fillet(run_points, run, run_flow, *join_end)
        if join_start is not None and a == 0 and not in_water[0]:
            run_points, run, run_flow = fillet(run_points[::-1], run[::-1], run_flow[::-1], *join_start)
            run_points, run, run_flow = run_points[::-1], run[::-1], run_flow[::-1]
        if in_water[a]:
            extra = mouth(points, in_water, a, -1, width[a], level[a])
            if extra is not None:
                rows = np.stack([extra[1], np.full(len(extra[0]), width[a]), extra[2], np.full(len(extra[0]), float(channel)), np.zeros(len(extra[0]))], -1)[::-1]
                run_points = np.concatenate((extra[0][::-1], run_points))
                run = np.concatenate((rows, run))
                run_flow = np.concatenate((np.full(len(rows), flow[a]), run_flow))
        if in_water[b - 1]:
            extra = mouth(points, in_water, b - 1, 1, width[b - 1], level[b - 1])
            if extra is not None:
                rows = np.stack([extra[1], np.full(len(extra[0]), width[b - 1]), extra[2], np.full(len(extra[0]), float(channel)), np.zeros(len(extra[0]))], -1)
                run_points = np.concatenate((run_points, extra[0]))
                run = np.concatenate((run, rows))
                run_flow = np.concatenate((run_flow, np.full(len(rows), flow[b - 1])))
        pieces.append((run_points, run, run_flow))
    return pieces


def sink_rivers(pieces, water, lowest):
    # Under each river the level goes SINK under it, past its edge it drops SINK_SLOPE per pixel. Always under the
    # lowest ground around, the game only fades the detail noise there and keeps the ground above it
    points = np.concatenate([piece[0] for piece in pieces])
    level = np.concatenate([piece[1][:, 0] for piece in pieces])
    half = np.concatenate([0.5 * np.abs(piece[1][:, 1]) * np.minimum(piece[1][:, 2], 1.0) for piece in pieces]) / 926.6
    y = (90.0 - points[:, 1]) * 120.0
    x = (points[:, 0] + 180.0) * 120.0
    cos_lat = np.cos(np.radians(points[:, 1]))
    result = water.copy()
    flat = result.reshape(-1)
    reach = np.ceil(half + SINK_CORE + SINK_PIXELS).astype(np.int64)
    for r in np.unique(reach):
        pick = np.flatnonzero(reach == r)
        for dy in range(-r, r + 1):
            row = y[pick].astype(np.int64) + dy
            inside = (row >= 0) & (row < water.shape[0])
            for dx in range(-r, r + 1):
                col = x[pick].astype(np.int64) + dx
                distance = np.hypot((row + 0.5 - y[pick]), (col + 0.5 - x[pick]) * cos_lat[pick])
                value = level[pick] - SINK - SINK_SLOPE * np.maximum(distance - half[pick] - SINK_CORE, 0.0)
                index = np.clip(row, 0, water.shape[0] - 1) * water.shape[1] + col % water.shape[1]
                ground = lowest.reshape(-1)[index]
                value = np.minimum(value, ground.astype(np.float64) - SINK_DRY)
                use = inside & (ground != NO_LAND) & (distance <= r)
                np.maximum.at(flat, index[use], np.clip(np.floor(value[use]), -32768, 32767).astype(np.int16))
    return result


def pixel_of(points, shape):
    return (np.clip(((90.0 - points[:, 1]) * 120.0).astype(np.int64), 0, shape[0] - 1),
            ((points[:, 0] + 180.0) * 120.0).astype(np.int64) % shape[1])


def snap_to_valleys(points, land, heights):
    # Inner points on a pixel much higher than one next to it go to that one
    row, col = pixel_of(points, heights.shape)
    best = land[row, col].astype(np.int32)
    best_row, best_col = row.copy(), col.copy()
    for dy in (-1, 0, 1):
        for dx in (-1, 0, 1):
            r = np.clip(row + dy, 0, heights.shape[0] - 1)
            c = (col + dx) % heights.shape[1]
            value = land[r, c].astype(np.int32)
            lower = value < best
            best[lower], best_row[lower], best_col[lower] = value[lower], r[lower], c[lower]
    move = (heights[row, col].astype(np.int32) - best > SNAP_ABOVE) & (land[row, col] != NO_LAND)
    result = points.copy()
    result[move, 0] = (best_col[move] + 0.5) / 120.0 - 180.0
    result[move, 1] = 90.0 - (best_row[move] + 0.5) / 120.0
    return result, int(move.sum())


def split_at_faces(d, data):
    # data: rows of level, width. Returns pieces (face, u, v, data), the crossing point is on both faces
    faces = get_face(d)
    if (faces == faces[0]).all():
        return [(int(faces[0]), d, data)]
    pieces = []
    start = 0
    dirs, rows = d, data
    for i in np.nonzero(faces[1:] != faces[:-1])[0]:
        a, b = dirs[i], dirs[i + 1]
        face_a = faces[i]
        lo, hi = 0.0, 1.0
        for _ in range(40):
            mid = 0.5 * (lo + hi)
            p = a + (b - a) * mid
            if get_face(p) == face_a:
                lo = mid
            else:
                hi = mid
        p = a + (b - a) * hi
        p /= np.linalg.norm(p)
        row = rows[i] + (rows[i + 1] - rows[i]) * hi
        pieces.append((int(face_a), np.concatenate((dirs[start:i + 1], [p])), np.concatenate((rows[start:i + 1], [row]))))
        dirs = np.concatenate((dirs[:i + 1], [p], dirs[i + 1:]))
        rows = np.concatenate((rows[:i + 1], [row], rows[i + 1:]))
        faces = np.concatenate((faces[:i + 1], [faces[i + 1]], faces[i + 1:]))
        start = i + 1
        break
    # the rest may cross again
    pieces.extend(split_at_faces(dirs[start:], rows[start:]))
    return pieces


def split_at_tiles(u, v, data, n):
    # Adds a point on every tile border crossed, then groups the segments by the tile of their middle
    x, y = u * n, v * n
    tile_x, tile_y = np.minimum(x.astype(np.int64), n - 1), np.minimum(y.astype(np.int64), n - 1)
    if (tile_x == tile_x[0]).all() and (tile_y == tile_y[0]).all():
        return [(int(tile_x[0]), int(tile_y[0]), x, y, data)]
    new_x, new_y, new_data = [x[:1]], [y[:1]], [data[:1]]
    for i in range(len(x) - 1):
        lines = []
        for line in range(int(min(x[i], x[i + 1])) + 1, int(np.ceil(max(x[i], x[i + 1])))):
            lines.append(((line - x[i]) / (x[i + 1] - x[i]), line, None))
        for line in range(int(min(y[i], y[i + 1])) + 1, int(np.ceil(max(y[i], y[i + 1])))):
            lines.append(((line - y[i]) / (y[i + 1] - y[i]), None, line))
        for t, line_x, line_y in sorted(lines, key=lambda entry: entry[0]):
            new_x.append(np.array([line_x if line_x is not None else x[i] + (x[i + 1] - x[i]) * t], dtype=np.float64))
            new_y.append(np.array([line_y if line_y is not None else y[i] + (y[i + 1] - y[i]) * t], dtype=np.float64))
            new_data.append((data[i] + (data[i + 1] - data[i]) * t)[None])
        new_x.append(x[i + 1:i + 2])
        new_y.append(y[i + 1:i + 2])
        new_data.append(data[i + 1:i + 2])
    x, y, data = np.concatenate(new_x), np.concatenate(new_y), np.concatenate(new_data)
    tile_x = np.minimum(((x[:-1] + x[1:]) * 0.5).astype(np.int64), n - 1)
    tile_y = np.minimum(((y[:-1] + y[1:]) * 0.5).astype(np.int64), n - 1)
    pieces = []
    breaks = np.nonzero((tile_x[1:] != tile_x[:-1]) | (tile_y[1:] != tile_y[:-1]))[0] + 1
    bounds = np.concatenate(([0], breaks, [len(tile_x)]))
    for a, b in zip(bounds[:-1], bounds[1:]):
        pieces.append((int(tile_x[a]), int(tile_y[a]), x[a:b + 1], y[a:b + 1], data[a:b + 1]))
    return pieces


def encode_piece(tile_x, tile_y, x, y, data):
    local_x = np.clip(np.rint((x - tile_x) * 65535.0), 0, 65535).astype("<u2")
    local_y = np.clip(np.rint((y - tile_y) * 65535.0), 0, 65535).astype("<u2")
    records = np.empty(len(x), dtype=[("x", "<u2"), ("y", "<u2"), ("level", "<i2"), ("width", "<u2"), ("taper", "u1"), ("shift", "i1")])
    records["x"], records["y"] = local_x, local_y
    records["level"] = np.clip(np.rint(data[:, 0]), -32768, 32767)
    records["width"] = np.clip(np.rint(data[:, 1]), 1, 65535)
    records["shift"] = np.clip(np.rint(data[:, 4] / SHIFT_MAX * 127.0), -127, 127)
    records["taper"] = np.clip(np.rint(data[:, 2] / TAPER_MAX * 127.0), 0, 127).astype(np.uint8) + (data[:, 3] > 0.5) * 128
    return struct.pack("<H", len(x)) + records.tobytes()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("heights", type=Path, help="heights with the lake beds, without extension")
    parser.add_argument("water", type=Path, help="water levels, without extension")
    parser.add_argument("rivers", type=Path, help="HydroRIVERS_v10_shp.zip")
    parser.add_argument("grwl", type=Path, help="GRWL_vector_V01.01.zip")
    parser.add_argument("output", type=Path, help="output path without extension")
    parser.add_argument("--max-level", type=int, default=7)
    parser.add_argument("--water-out", type=Path, help="also write the water levels with the rivers sinking, without extension")
    args = parser.parse_args()
    start = time.time()

    info = json.loads(args.heights.with_suffix(".json").read_text())
    shape = (info["height"], info["width"])
    heights = np.fromfile(args.heights.with_suffix(".bin"), dtype="<i2").reshape(shape)
    water = np.fromfile(args.water.with_suffix(".bin"), dtype="<i2").reshape(shape)
    wet = water > heights
    land = np.where(wet, np.int16(NO_LAND), heights)
    lowest = nd.minimum_filter(land, size=3, mode=("nearest", "wrap"))
    print(f"grids loaded ({time.time() - start:.0f} s)")

    grwl = read_grwl(args.grwl)
    print(f"{len(grwl['lon'])} GRWL points ({time.time() - start:.0f} s)")
    grwl_width = width_grid(grwl, shape)
    print(f"width grid done ({time.time() - start:.0f} s)")

    geometries, ids, down, distance_down, discharge, extra = read_reaches(args.rivers, MIN_DISCHARGE)
    counts = shapely.get_num_coordinates(geometries)
    coordinates = shapely.get_coordinates(geometries)
    starts = np.concatenate(([0], np.cumsum(counts)))
    stems, next_reach = build_stems(ids, down, discharge)
    print(f"{len(ids)} reaches ({extra} only because they are downstream), {len(stems)} rivers ({time.time() - start:.0f} s)")

    # Most downstream first, so a side river finds its main river done
    stems.sort(key=lambda stem: distance_down[stem[-1]])
    points_of = []
    flow_of = []
    extended = []
    not_reached = 0
    for stem in stems:
        parts = [coordinates[starts[n]:starts[n + 1]] for n in stem]
        flows = [np.full(len(part), discharge[n]) for part, n in zip(parts, stem)]
        points = np.concatenate([parts[0]] + [part[1:] for part in parts[1:]])
        flow = np.concatenate([flows[0]] + [part[1:] for part in flows[1:]])
        if next_reach[stem[-1]] < 0:
            target, distance = extend_to_water(points[-1], wet)
            if target is not None:
                points = np.concatenate((points, [target]))
                flow = np.concatenate((flow, flow[-1:]))
                extended.append(distance)
            elif distance < 0.0:
                not_reached += 1
        points, flow = resample(points, flow)
        points_of.append(points)
        flow_of.append(np.maximum.accumulate(flow))
    print(f"{len(extended)} river ends extended to water, median {np.median(extended):.1f} px, "
          f"{not_reached} ends have no water within {EXTEND_PIXELS} px ({time.time() - start:.0f} s)")

    moved_north = follow_grwl(points_of, flow_of, grwl)
    print(f"{sum(m.sum() for m in moved_north)} points in the north follow GRWL ({time.time() - start:.0f} s)")

    # Snap the inner points, all at once
    sizes = np.array([len(p) for p in points_of])
    all_points, moved = snap_to_valleys(np.concatenate(points_of), land, heights)
    print(f"{moved} of {len(all_points)} points moved to the valley ({time.time() - start:.0f} s)")
    north = np.concatenate(moved_north)
    all_points[north] = np.concatenate(points_of)[north]
    del north, moved_north
    offset = 0
    for i, size in enumerate(sizes):
        snapped = all_points[offset:offset + size]
        snapped[0], snapped[-1] = points_of[i][0], points_of[i][-1]
        points_of[i] = smooth_pinned(snapped)
        offset += size
    del all_points

    # Levels and side rivers meeting the main river
    stem_of_reach = {}
    for i, stem in enumerate(stems):
        for n in stem:
            stem_of_reach[n] = i
    levels_of = [None] * len(stems)
    rising = 0
    above_ground = 0
    total_points = 0
    cuts = []
    pieces_of = []
    joins = [None] * len(stems)  # (main river, its point) where a side river ends
    for i, stem in enumerate(stems):
        points = points_of[i]
        floor = -np.inf
        m = next_reach[stem[-1]]
        if m >= 0:
            main = stem_of_reach[m]
            main_points = points_of[main]
            nearest = int(np.argmin(np.hypot(*(main_points - points[-1]).T)))
            bend = main_points[nearest] - points[-1]
            count = min(JOIN_POINTS, len(points))
            points[-count:] += bend * np.linspace(0.0, 1.0, count + 1)[1:, None]
            floor = levels_of[main][nearest]
            joins[i] = (main, nearest)
        row, col = pixel_of(points, shape)
        in_water = wet[row, col]
        ground = heights[row, col].astype(np.int32)
        base = lowest[row, col].astype(np.int32)
        base = np.where(base == NO_LAND, ground, base).astype(np.float64)
        level = np.empty(len(points))
        level[in_water] = water[row, col][in_water]
        # Dry runs between the water
        edges = np.flatnonzero(np.diff(np.concatenate(([False], ~in_water, [False])).astype(np.int8)))
        for a, b in zip(edges[::2], edges[1::2]):
            run = base[a:b].copy()
            if a > 0:
                run = np.minimum(run, level[a - 1])
            run = np.minimum.accumulate(run)
            low_end = level[b] if b < len(points) else floor
            if a > 0 and low_end > level[a - 1]:
                rising += 1
            level[a:b] = np.maximum(run, low_end)
        levels_of[i] = level
        total_points += len(points)
        dry = ~in_water
        above_ground += int((level[dry] > ground[dry]).sum())
        cuts.append((ground[dry] - level[dry]).astype(np.float32))
    widths_of = [measured_widths(points_of[i], flow_of[i], grwl_width, joins[i] is not None) for i in range(len(stems))]
    for i in range(len(stems)):
        row, col = pixel_of(points_of[i], shape)
        pieces_of.extend(build_pieces(points_of[i], levels_of[i], widths_of[i], flow_of[i], wet[row, col], True, False, False,
                                     join_end=None if joins[i] is None else join_at(points_of[joins[i][0]], widths_of[joins[i][0]], joins[i][1], False)))
    ratios = np.concatenate([np.log(widths_of[i] / (WIDTH_FACTOR * flow_of[i] ** WIDTH_EXPONENT)) for i in range(len(stems))])
    print(f"measured width against the discharge one: median {np.exp(np.median(ratios)):.2f}, 10% {np.exp(np.percentile(ratios, 10)):.2f}, "
          f"90% {np.exp(np.percentile(ratios, 90)):.2f}, points unchanged {(np.abs(ratios) < 0.01).mean() * 100:.0f} % ({time.time() - start:.0f} s)")
    del ratios, grwl_width

    # Delta channels
    covered = np.zeros(shape, dtype=bool)
    near = np.arange(-CHANNEL_COVERED, CHANNEL_COVERED + 1)
    row, col = pixel_of(np.concatenate(points_of), shape)
    for dy in near:
        for dx in near:
            covered[np.clip(row + dy, 0, shape[0] - 1), (col + dx) % shape[1]] = True
    del row, col
    channels = find_channels(grwl, wet, covered, shape)
    del covered, grwl
    print(f"{len(channels)} channels found, {sum(c[2] == TIDAL for c in channels)} tidal, {sum(c[2] == CANAL for c in channels)} canals ({time.time() - start:.0f} s)")

    channel_points = []
    channel_widths = []
    channel_kind = [channel[2] for channel in channels]
    for points, width, _ in channels:
        points, width = resample(points, width)
        channel_points.append(smooth_pinned(points))
        channel_widths.append(np.minimum(nd.gaussian_filter1d(nd.median_filter(width, size=WIDTH_MEDIAN, mode="nearest"), WIDTH_SMOOTH / 2.0, mode="nearest"), CHANNEL_MAX_WIDTH))
    del channels

    # What each channel end touches: a river, another channel or the water
    river_points = np.concatenate(points_of)
    river_owner = np.repeat(np.arange(len(points_of)), [len(p) for p in points_of])
    river_index = np.concatenate([np.arange(len(p)) for p in points_of])
    river_tree = cKDTree(lon_lat_to_dir(river_points[:, 0], river_points[:, 1]))
    channel_all = np.concatenate(channel_points)
    channel_owner = np.repeat(np.arange(len(channel_points)), [len(p) for p in channel_points])
    channel_index = np.concatenate([np.arange(len(p)) for p in channel_points])
    channel_tree = cKDTree(lon_lat_to_dir(channel_all[:, 0], channel_all[:, 1]))
    links = [[None, None] for _ in channel_points]
    for i, points in enumerate(channel_points):
        for side, end in ((0, 0), (1, len(points) - 1)):
            here = lon_lat_to_dir(points[end, 0], points[end, 1])
            best = CHANNEL_JOIN
            distance, hit = river_tree.query(here, distance_upper_bound=CHANNEL_JOIN)
            if distance < best:
                best = distance
                links[i][side] = ("river", int(river_owner[hit]), int(river_index[hit]))
            distances, hits = channel_tree.query(here, k=32, distance_upper_bound=CHANNEL_JOIN)
            for distance, hit in zip(distances, hits):
                if distance < best and hit < len(channel_all) and channel_owner[hit] != i:
                    best = distance
                    links[i][side] = ("channel", int(channel_owner[hit]), int(channel_index[hit]))
                    break
            target, distance = extend_to_water(points[end], wet, CHANNEL_WATER_PIXELS)
            if distance == 0.0 or target is not None:
                if links[i][side] is None or links[i][side][0] != "river":
                    links[i][side] = ("water", target)
    del river_tree, channel_tree, river_points, channel_all

    # Only the tidal channels and what connects to them
    for i, ends in enumerate(links):
        if channel_kind[i] == CANAL and not all(link is not None and link[0] != "water" for link in ends):
            links[i] = [None, None]
    for ends in links:
        for side, link in enumerate(ends):
            if link is not None and link[0] == "channel" and links[link[1]] == [None, None]:
                ends[side] = None
    neighbours = [[] for _ in channel_points]
    for i, ends in enumerate(links):
        for link in ends:
            if link is not None and link[0] == "channel":
                neighbours[i].append(link[1])
                neighbours[link[1]].append(i)
    keep = [kind == TIDAL for kind in channel_kind]
    stack = [i for i, tidal in enumerate(keep) if tidal]
    while stack:
        for other in neighbours[stack.pop()]:
            if not keep[other]:
                keep[other] = True
                stack.append(other)
    for i, kept_channel in enumerate(keep):
        if not kept_channel:
            links[i] = [None, None]
    for ends in links:
        for side, link in enumerate(ends):
            if link is not None and link[0] == "channel" and not keep[link[1]]:
                ends[side] = None
    print(f"{sum(keep)} channels are tidal or connect to one ({time.time() - start:.0f} s)")

    # Short loose ends go, then what isn't part of the river network or between two shores
    pruned = True
    while pruned:
        pruned = False
        for i, ends in enumerate(links):
            if keep[i] and (ends == [None, None] or (None in ends and len(channel_points[i]) < DEAD_END_POINTS)):
                keep[i] = False
                links[i] = [None, None]
                pruned = True
        for ends in links:
            for side, link in enumerate(ends):
                if link is not None and link[0] == "channel" and not keep[link[1]]:
                    ends[side] = None
    neighbours = [[] for _ in channel_points]
    for i, ends in enumerate(links):
        for link in ends:
            if link is not None and link[0] == "channel":
                neighbours[i].append(link[1])
                neighbours[link[1]].append(i)
    # Everything in one delta is shown from the same distance, otherwise it falls apart into pieces
    delta_flow = [0.0] * len(channel_points)
    seen = [False] * len(channel_points)
    deltas = 0
    for first in range(len(channel_points)):
        if seen[first] or not keep[first]:
            continue
        members = [first]
        seen[first] = True
        for i in members:
            for other in neighbours[i]:
                if not seen[other]:
                    seen[other] = True
                    members.append(other)
        ends = [link for i in members for link in links[i] if link is not None]
        if not any(link[0] == "river" for link in ends) and sum(link[0] == "water" for link in ends) < 2:
            for i in members:
                keep[i] = False
                links[i] = [None, None]
            continue
        deltas += 1
        widest = max(float(np.median(channel_widths[i])) for i in members)
        for i in members:
            delta_flow[i] = min((widest / WIDTH_FACTOR) ** (1.0 / WIDTH_EXPONENT), CHANNEL_MAX_FLOW)
    print(f"{sum(keep)} channels left in {deltas} deltas ({time.time() - start:.0f} s)")

    # Channels get their level from what they touch, so this goes on until nothing changes
    level_of_channel = [None] * len(channel_points)
    changed = True
    while changed:
        changed = False
        for i, points in enumerate(channel_points):
            if level_of_channel[i] is not None:
                continue
            ends = [None, None]
            for side in (0, 1):
                link = links[i][side]
                if link is None:
                    continue
                if link[0] == "river":
                    ends[side] = levels_of[link[1]][link[2]]
                elif link[0] == "channel" and level_of_channel[link[1]] is not None:
                    ends[side] = level_of_channel[link[1]][link[2]]
                elif link[0] == "water":
                    end = len(points) - 1 if side else 0
                    target = points[end] if link[1] is None else link[1]
                    row, col = pixel_of(target[None], shape)
                    ends[side] = float(water[row, col][0])
            if ends[0] is None and ends[1] is None:
                continue
            # downstream is the lower end, an end with a known level next to water is the high one
            row, col = pixel_of(points, shape)
            base = lowest[row, col].astype(np.float64)
            base = np.where(base == NO_LAND, heights[row, col], base)
            forward = ends[1] is None or (ends[0] is not None and ends[0] >= ends[1])
            if not forward:
                base = base[::-1]
            high, low = (ends[0], ends[1]) if forward else (ends[1], ends[0])
            if high is not None:
                base[0] = min(base[0], high)
            level = np.minimum.accumulate(base)
            if low is not None:
                level = np.maximum(level, low)
            level_of_channel[i] = level if forward else level[::-1]
            changed = True

    # Channels GRWL cut in two go on without a tip, with the same width where they meet
    through = [[None, None] for _ in channel_points]
    no_bend = [[False, False] for _ in channel_points]
    for i, ends in enumerate(links):
        for side, link in enumerate(ends):
            if link is None or link[0] != "channel" or level_of_channel[i] is None or level_of_channel[link[1]] is None:
                continue
            other, index = link[1], link[2]
            count = len(channel_points[other])
            other_side = 0 if index < THROUGH_POINTS else 1 if index >= count - THROUGH_POINTS else None
            if other_side is None or through[other][other_side] is not None:
                continue
            back = links[other][other_side]
            if back is not None and not (back[0] == "channel" and back[1] == i):
                continue
            through[i][side] = (other, other_side)
            through[other][other_side] = (i, side)
            if back is not None:
                no_bend[other][other_side] = True
            a, b = channel_widths[i], channel_widths[other]
            meet = 0.5 * ((a[-1] if side else a[0]) + (b[-1] if other_side else b[0]))
            for array, array_side in ((a, side), (b, other_side)):
                k = min(JOIN_POINTS, len(array))
                blend = np.linspace(0.0, 1.0, k)
                if array_side:
                    array[-k:] += (meet - array[-1]) * blend
                else:
                    array[:k] += (meet - array[0]) * blend[::-1]

    # Connect the ends and add what is connected to everything else
    added = 0
    added_points = 0
    dropped = 0
    for i, points in enumerate(channel_points):
        level = level_of_channel[i]
        if level is None:
            dropped += 1 if keep[i] else 0
            continue
        width = channel_widths[i]
        for side in (0, 1):
            link = links[i][side]
            if link is None or link[0] == "water" or no_bend[i][side]:
                continue
            target = points_of[link[1]][link[2]] if link[0] == "river" else channel_points[link[1]][link[2]]
            count = min(JOIN_POINTS, len(points))
            bend = np.linspace(0.0, 1.0, count + 1)[1:, None]
            if side:
                points[-count:] += (target - points[-1]) * bend
            else:
                points[:count] += (target - points[0]) * bend[::-1]
        for side in (0, 1):
            if through[i][side] is None:
                continue
            other, other_side = through[i][side]
            other_points = channel_points[other]
            count = min(THROUGH_OVERLAP, len(other_points) - 1)
            if side:
                extra = other_points[-2:-count - 2:-1] if other_side else other_points[1:count + 1]
                points = np.concatenate((points, extra))
                level = np.concatenate((level, np.full(count, level[-1])))
                width = np.concatenate((width, np.full(count, width[-1])))
            else:
                extra = other_points[count:0:-1] if not other_side else other_points[-count - 1:-1]
                points = np.concatenate((extra, points))
                level = np.concatenate((np.full(count, level[0]), level))
                width = np.concatenate((np.full(count, width[0]), width))
        for side in (0, 1):
            link = links[i][side]
            if link is not None and link[0] == "water" and link[1] is not None:
                if side:
                    points = np.concatenate((points, [link[1]]))
                    level = np.concatenate((level, level[-1:]))
                    width = np.concatenate((width, width[-1:]))
                else:
                    points = np.concatenate(([link[1]], points))
                    level = np.concatenate((level[:1], level))
                    width = np.concatenate((width[:1], width))
        row, col = pixel_of(points, shape)
        in_water = wet[row, col]
        level = np.where(in_water, water[row, col], level)
        loose_start, loose_end = links[i][0] is None and through[i][0] is None, links[i][1] is None and through[i][1] is None
        join_start, join_end = [None if links[i][side] is None or links[i][side][0] == "water" or through[i][side] is not None
                                else join_at(points_of[links[i][side][1]], widths_of[links[i][side][1]], links[i][side][2], False)
                                if links[i][side][0] == "river"
                                else join_at(channel_points[links[i][side][1]], channel_widths[links[i][side][1]], links[i][side][2], True)
                                for side in (0, 1)]
        # downstream, GRWL has no direction
        if level[0] < level[-1] or (level[0] == level[-1] and in_water[0] and not in_water[-1]):
            points, level, width, in_water = points[::-1], level[::-1], width[::-1], in_water[::-1]
            loose_start, loose_end = loose_end, loose_start
            join_start, join_end = join_end, join_start
        pieces_of.extend(build_pieces(points, level, width, np.full(len(points), delta_flow[i]), in_water, loose_start, loose_end, True, join_start, join_end))
        added += 1
        added_points += len(points)
    print(f"{added} delta channels added ({added_points} points), {dropped} not connected to anything ({time.time() - start:.0f} s)")
    cuts = np.concatenate(cuts)
    print(f"ground over the river level, real m: median {np.median(cuts):.0f}, 90% {np.percentile(cuts, 90):.0f}, "
          f"99% {np.percentile(cuts, 99):.0f}, 99.9% {np.percentile(cuts, 99.9):.0f}, max {cuts.max():.0f}, "
          f"over 100 m {(cuts > 100).mean() * 100:.2f} %")
    print(f"{above_ground} of {total_points} points have the river above the ground, "
          f"{rising} river stretches between lakes have to rise ({time.time() - start:.0f} s)")
    if args.water_out:
        sunk = sink_rivers(pieces_of, water, lowest)
        print(f"water with the rivers: {(sunk != water).sum()} pixels lower than the ground get a level, "
              f"{((sunk > heights) & ~wet).sum()} of them wet ({time.time() - start:.0f} s)")
        sunk.astype("<i2").tofile(args.water_out.with_suffix(".bin"))
        meta = json.loads(args.water.with_suffix(".json").read_text())
        meta["source"] += ", rivers sinking: HydroRIVERS v1.0, GRWL"
        args.water_out.with_suffix(".json").write_text(json.dumps(meta, indent=2) + "\n")
        del sunk
    del heights, water, wet, land, lowest

    # Tiles, coarser levels only have the bigger rivers and fewer points
    tiles = [{} for _ in range(args.max_level + 1)]
    for points, data, flow in pieces_of:
        directions = lon_lat_to_dir(points[:, 0], points[:, 1])
        count = len(points)
        for level in range(args.max_level + 1):
            coarser = args.max_level - level
            big = flow >= MIN_DISCHARGE * (1 << coarser)
            if not big.any():
                continue
            begin = int(np.argmax(big))
            if count - begin < 2:
                continue
            pick = np.arange(begin, count, 1 << coarser)
            if pick[-1] != count - 1:
                pick = np.append(pick, count - 1)
            rows = data[pick]
            # the river starts here on this level, also not with a straight end
            if begin > 0:
                k = min(3, len(rows))
                rows = rows.copy()
                rows[:k, 2] = np.minimum(rows[:k, 2], np.linspace(0.0, 1.0, k + 1)[:-1])
            n = 1 << level
            for face, face_dirs, face_data in split_at_faces(directions[pick], rows):
                u, v = face_uv(face_dirs, face)
                for tile_x, tile_y, x, y, piece_data in split_at_tiles(u, v, face_data, n):
                    index = (face * n + tile_y) * n + tile_x
                    tiles[level].setdefault(index, []).append((float(flow.max()), encode_piece(tile_x, tile_y, x, y, piece_data)))
    print(f"tiles cut ({time.time() - start:.0f} s)")

    table_entries = sum(6 * (1 << (2 * level)) for level in range(args.max_level + 1))
    table = np.zeros((table_entries, 2), dtype="<u4")
    offset = table_entries * 8
    first = 0
    levels = []
    with open(args.output.with_suffix(".bin"), "wb") as out:
        out.write(table.tobytes())
        for level, level_tiles in enumerate(tiles):
            levels.append({"level": level, "first_entry": first, "tiles_with_rivers": len(level_tiles)})
            for index in sorted(level_tiles):
                # biggest first, the game draws them in this order, so a main river is there before the side rivers
                blob = b"".join(piece for _, piece in sorted(level_tiles[index], key=lambda entry: -entry[0]))
                out.write(blob)
                table[first + index] = (offset, len(blob))
                offset += len(blob)
            first += 6 * (1 << (2 * level))
        out.seek(0)
        out.write(table.tobytes())
    meta = {
        "format": "rivers_level_width_taper_shift",
        "max_level": args.max_level,
        "table_entries": table_entries,
        "levels": levels,
        "min_discharge": MIN_DISCHARGE,
        "layout": "table of (uint32 offset, uint32 bytes) per tile, then per tile pieces: uint16 count, count * (uint16 x, uint16 y, int16 level, uint16 width, uint8 taper (0..127 for 0..taper_max) + 128 for delta channels, int8 shift (-127..127 for -shift_max..shift_max river widths to the left))",
        "shift_max": SHIFT_MAX,
        "taper_max": TAPER_MAX,
        "source": "HydroRIVERS v1.0 (Lehner & Grill 2013), GRWL (Allen & Pavelsky 2018, CC BY 4.0)",
    }
    args.output.with_suffix(".json").write_text(json.dumps(meta, indent=2) + "\n")
    print(f"wrote {args.output.with_suffix('.bin')}: {offset / 1e6:.1f} MB ({time.time() - start:.0f} s)")


if __name__ == "__main__":
    main()
