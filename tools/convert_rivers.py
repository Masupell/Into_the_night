"""Bakes the rivers from HydroRIVERS into polylines per tile, with a water level and width per point.

The lines come from a 15 arc second flow grid, so they are stair steps. They get resampled, moved out of the high
pixels next to a valley and smoothed. The level only goes down along a river, starts and ends at the level of lakes
and the sea, and side rivers end at the level of the river they flow into. Parts inside lakes and the sea are left out.

HydroRIVERS v1.0 (Lehner & Grill 2013, https://www.hydrosheds.org/products/hydrorivers)

Output:
  <out>.bin   table of (offset, bytes) as uint32 per tile, level after level, index (face * n + y) * n + x with n = 2^level.
              Each tile is a list of pieces: uint16 vertex count, then per vertex
              uint16 x, uint16 y (0..65535 across the tile), int16 level in meters, uint16 real width in meters.
              Pieces go downstream and are cut at the tile borders
  <out>.json  levels, table size, ...

Usage (from the project root):
  tools/.venv/bin/python tools/convert_rivers.py data/etopo_lakes_30s data/water_30s \\
      data/source/hydrorivers/HydroRIVERS_v10_shp.zip data/earth_rivers --max-level 7
"""

import argparse
import json
import struct
import time
from pathlib import Path

import numpy as np
import scipy.ndimage as nd
import shapely
from pyogrio.raw import read

MIN_DISCHARGE = 100.0  # m3/s
RESAMPLE_DEGREES = 1.0 / 240.0  # 15 arc seconds
SMOOTH_SIGMA = 1.5  # resampled points
SNAP_ABOVE = 30  # meters, points this far above the lowest pixel around move there
EXTEND_PIXELS = 40  # river ends this close to water get extended to it
JOIN_POINTS = 8  # how many points of a side river bend to meet the main river
WIDTH_FACTOR = 7.0  # width = factor * discharge ^ exponent
WIDTH_EXPONENT = 0.5
NO_LAND = 32767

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


def extend_to_water(point, wet):
    # Nearest water in a window around the end of a river
    col = int((point[0] + 180.0) * 120.0) % wet.shape[1]
    row = min(max(int((90.0 - point[1]) * 120.0), 0), wet.shape[0] - 1)
    if wet[row, col]:
        return None, 0.0
    r0, r1 = max(row - EXTEND_PIXELS, 0), min(row + EXTEND_PIXELS + 1, wet.shape[0])
    c0, c1 = max(col - EXTEND_PIXELS, 0), min(col + EXTEND_PIXELS + 1, wet.shape[1])
    ys, xs = np.nonzero(wet[r0:r1, c0:c1])
    if len(ys) == 0:
        return None, -1.0
    distances = np.hypot(ys + r0 - row, xs + c0 - col)
    best = np.argmin(distances)
    if distances[best] > EXTEND_PIXELS:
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
    records = np.empty(len(x), dtype=[("x", "<u2"), ("y", "<u2"), ("level", "<i2"), ("width", "<u2")])
    records["x"], records["y"] = local_x, local_y
    records["level"] = np.clip(np.rint(data[:, 0]), -32768, 32767)
    records["width"] = np.clip(np.rint(data[:, 1]), 1, 65535)
    return struct.pack("<H", len(x)) + records.tobytes()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("heights", type=Path, help="heights with the lake beds, without extension")
    parser.add_argument("water", type=Path, help="water levels, without extension")
    parser.add_argument("rivers", type=Path, help="HydroRIVERS_v10_shp.zip")
    parser.add_argument("output", type=Path, help="output path without extension")
    parser.add_argument("--max-level", type=int, default=7)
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

    # Snap the inner points, all at once
    sizes = np.array([len(p) for p in points_of])
    all_points, moved = snap_to_valleys(np.concatenate(points_of), land, heights)
    print(f"{moved} of {len(all_points)} points moved to the valley ({time.time() - start:.0f} s)")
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
        row, col = pixel_of(points, shape)
        in_water = wet[row, col]
        ground = heights[row, col].astype(np.int32)
        base = lowest[row, col].astype(np.int32)
        base = np.where(base == NO_LAND, ground, base).astype(np.float64)
        level = np.empty(len(points))
        level[in_water] = water[row, col][in_water]
        # Dry runs between the water
        edges = np.flatnonzero(np.diff(np.concatenate(([False], ~in_water, [False])).astype(np.int8)))
        kept = []
        for a, b in zip(edges[::2], edges[1::2]):
            run = base[a:b].copy()
            if a > 0:
                run = np.minimum(run, level[a - 1])
            run = np.minimum.accumulate(run)
            low_end = level[b] if b < len(points) else floor
            if a > 0 and low_end > level[a - 1]:
                rising += 1
            level[a:b] = np.maximum(run, low_end)
            # one point in the water on both sides, so it reaches the shore
            kept.append((max(a - 1, 0), min(b + 1, len(points))))
        levels_of[i] = level
        total_points += len(points)
        dry = ~in_water
        above_ground += int((level[dry] > ground[dry]).sum())
        cuts.append((ground[dry] - level[dry]).astype(np.float32))
        pieces_of.append(kept)
    cuts = np.concatenate(cuts)
    print(f"ground over the river level, real m: median {np.median(cuts):.0f}, 90% {np.percentile(cuts, 90):.0f}, "
          f"99% {np.percentile(cuts, 99):.0f}, 99.9% {np.percentile(cuts, 99.9):.0f}, max {cuts.max():.0f}, "
          f"over 100 m {(cuts > 100).mean() * 100:.2f} %")
    print(f"{above_ground} of {total_points} points have the river above the ground, "
          f"{rising} river stretches between lakes have to rise ({time.time() - start:.0f} s)")
    del heights, water, wet, land, lowest

    # Tiles, coarser levels only have the bigger rivers and fewer points
    tiles = [{} for _ in range(args.max_level + 1)]
    for i, kept in enumerate(pieces_of):
        points = points_of[i]
        width = WIDTH_FACTOR * flow_of[i] ** WIDTH_EXPONENT
        directions = lon_lat_to_dir(points[:, 0], points[:, 1])
        data = np.stack([levels_of[i], width], -1)
        for a, b in kept:
            if b - a < 2:
                continue
            for level in range(args.max_level + 1):
                coarser = args.max_level - level
                begin = a
                big = flow_of[i][a:b] >= MIN_DISCHARGE * (1 << coarser)
                if not big.any():
                    continue
                begin = a + int(np.argmax(big))
                if b - begin < 2:
                    continue
                pick = np.arange(begin, b, 1 << coarser)
                if pick[-1] != b - 1:
                    pick = np.append(pick, b - 1)
                n = 1 << level
                for face, face_dirs, face_data in split_at_faces(directions[pick], data[pick]):
                    u, v = face_uv(face_dirs, face)
                    for tile_x, tile_y, x, y, piece_data in split_at_tiles(u, v, face_data, n):
                        index = (face * n + tile_y) * n + tile_x
                        tiles[level].setdefault(index, []).append(encode_piece(tile_x, tile_y, x, y, piece_data))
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
                blob = b"".join(level_tiles[index])
                out.write(blob)
                table[first + index] = (offset, len(blob))
                offset += len(blob)
            first += 6 * (1 << (2 * level))
        out.seek(0)
        out.write(table.tobytes())
    meta = {
        "format": "rivers_int16_level_uint16_width",
        "max_level": args.max_level,
        "table_entries": table_entries,
        "levels": levels,
        "min_discharge": MIN_DISCHARGE,
        "layout": "table of (uint32 offset, uint32 bytes) per tile, then per tile pieces: uint16 count, count * (uint16 x, uint16 y, int16 level, uint16 width)",
        "source": "HydroRIVERS v1.0 (Lehner & Grill 2013)",
    }
    args.output.with_suffix(".json").write_text(json.dumps(meta, indent=2) + "\n")
    print(f"wrote {args.output.with_suffix('.bin')}: {offset / 1e6:.1f} MB ({time.time() - start:.0f} s)")


if __name__ == "__main__":
    main()
