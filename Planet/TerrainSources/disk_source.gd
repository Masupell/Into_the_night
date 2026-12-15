class_name DiskSource
extends TerrainSource

# Tiles baked by tools/bake_tiles.py, own FileAccess per tile so they load on several threads
var river_taper_max := 1.0 # from the river json, over 1 is wider (joins)
var river_shift_max := 1.0
var path: String
var meters_per_unit: float # meters that become planet.max_height
var tile_size: int
var max_level: int
var tile_bytes: int
var level_offsets: PackedInt64Array
# Moisture tiles, empty path for default moisture
var moisture_path := ""
var moisture_tile_bytes: int
var moisture_level_offsets: PackedInt64Array
# Water tiles, empty path for sea level everywhere
var water_path := ""
var water_tile_bytes: int
var water_level_offsets: PackedInt64Array
# Rivers, empty path for none
var rivers_path := ""
const RIVER_MARGIN := 0.1 # of a tile
var river_first_entries: PackedInt32Array

func _init(_path: String, _meters_per_unit: float, _moisture_path := "", _water_path := "", _rivers_path := "") -> void:
	path = _path + ".bin"
	meters_per_unit = _meters_per_unit

	var info: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(_path + ".json"))
	assert(info["format"] == "int16_le_meters", "DiskSource: unknown format %s" % info["format"])
	tile_size = int(info["tile_size"])
	max_level = int(info["max_level"])
	tile_bytes = int(info["tile_bytes"])
	for entry in info["levels"]:
		level_offsets.append(int(entry["offset"]))

	if _water_path != "":
		if not FileAccess.file_exists(_water_path + ".json") or not FileAccess.file_exists(_water_path + ".bin"):
			push_warning("DiskSource: no water tiles at %s, see tools/install.txt" % _water_path)
		else:
			var water_info: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(_water_path + ".json"))
			assert(water_info["format"] == "int16_le_water_meters", "DiskSource: unknown water format %s" % water_info["format"])
			assert(int(water_info["tile_size"]) == TerrainTile.WATER_SIZE, "DiskSource: water tile size doesn't match TerrainTile.WATER_SIZE")
			assert(int(water_info["max_level"]) >= max_level, "DiskSource: water tiles have fewer levels than the heights")
			water_path = _water_path + ".bin"
			water_tile_bytes = int(water_info["tile_bytes"])
			for entry in water_info["levels"]:
				water_level_offsets.append(int(entry["offset"]))

	if _rivers_path != "":
		if not FileAccess.file_exists(_rivers_path + ".json") or not FileAccess.file_exists(_rivers_path + ".bin"):
			push_warning("DiskSource: no river tiles at %s, see tools/install.txt" % _rivers_path)
		else:
			var rivers_info: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(_rivers_path + ".json"))
			assert(rivers_info["format"] == "rivers_level_width_taper_shift", "DiskSource: unknown river format %s" % rivers_info["format"])
			assert(int(rivers_info["max_level"]) >= max_level, "DiskSource: river tiles have fewer levels than the heights")
			rivers_path = _rivers_path + ".bin"
			river_taper_max = float(rivers_info["taper_max"])
			river_shift_max = float(rivers_info["shift_max"])
			for entry in rivers_info["levels"]:
				river_first_entries.append(int(entry["first_entry"]))

	if _moisture_path != "":
		if not FileAccess.file_exists(_moisture_path + ".json") or not FileAccess.file_exists(_moisture_path + ".bin"):
			push_warning("DiskSource: no moisture tiles at %s, see tools/install.txt" % _moisture_path)
			return
		var moisture_info: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(_moisture_path + ".json"))
		assert(moisture_info["format"] == "uint8_moisture", "DiskSource: unknown moisture format %s" % moisture_info["format"])
		assert(int(moisture_info["tile_size"]) == TerrainTile.MOISTURE_SIZE, "DiskSource: moisture tile size doesn't match TerrainTile.MOISTURE_SIZE")
		assert(int(moisture_info["max_level"]) >= max_level, "DiskSource: moisture tiles have fewer levels than the heights")
		moisture_path = _moisture_path + ".bin"
		moisture_tile_bytes = int(moisture_info["tile_bytes"])
		for entry in moisture_info["levels"]:
			moisture_level_offsets.append(int(entry["offset"]))

func fill_heights(tile: TerrainTile) -> void:
	assert(tile.size == tile_size and tile.level <= max_level, "DiskSource: tile does not match the baked data")
	var n := tile.tiles_per_face
	var index := (tile.face * n + tile.tile_y) * n + tile.tile_x

	var file := FileAccess.open(path, FileAccess.READ)
	file.seek(level_offsets[tile.level] + index * tile_bytes)
	var bytes := file.get_buffer(tile_bytes)

	for i in range(tile_size * tile_size):
		tile.heights[i] = bytes.decode_s16(i * 2) / meters_per_unit

func fill_moisture(tile: TerrainTile) -> void:
	if moisture_path == "":
		super(tile)
		return
	var n := tile.tiles_per_face
	var index := (tile.face * n + tile.tile_y) * n + tile.tile_x

	var file := FileAccess.open(moisture_path, FileAccess.READ)
	file.seek(moisture_level_offsets[tile.level] + index * moisture_tile_bytes)
	var bytes := file.get_buffer(moisture_tile_bytes)

	for i in range(moisture_tile_bytes):
		tile.moisture[i] = bytes[i] / 255.0

func fill_water(tile: TerrainTile) -> void:
	if water_path == "":
		super(tile)
		return
	var n := tile.tiles_per_face
	var index := (tile.face * n + tile.tile_y) * n + tile.tile_x

	var file := FileAccess.open(water_path, FileAccess.READ)
	file.seek(water_level_offsets[tile.level] + index * water_tile_bytes)
	var bytes := file.get_buffer(water_tile_bytes)

	for i in range(TerrainTile.WATER_SIZE * TerrainTile.WATER_SIZE):
		tile.water[i] = bytes.decode_s16(i * 2) / meters_per_unit

func fill_rivers(tile: TerrainTile) -> void:
	if rivers_path == "":
		return
	var file := FileAccess.open(rivers_path, FileAccess.READ)
	var points := PackedFloat32Array()
	var shifts := PackedFloat32Array()
	var starts := PackedInt32Array()
	read_river_tile(file, tile, 0, 0, points, shifts, starts)
	var own_pieces := starts.size()
	var n := tile.tiles_per_face
	for dy in range(-1, 2):
		for dx in range(-1, 2):
			var x := tile.tile_x + dx
			var y := tile.tile_y + dy
			if (dx != 0 or dy != 0) and x >= 0 and y >= 0 and x < n and y < n:
				read_river_tile(file, tile, dx, dy, points, shifts, starts)
	if starts.is_empty():
		return
	@warning_ignore("integer_division")
	starts.append(points.size() / 5)
	tile.river_points = points
	tile.river_shifts = shifts
	tile.river_starts = starts
	tile.river_pieces = own_pieces

func read_river_tile(file: FileAccess, tile: TerrainTile, dx: int, dy: int, points: PackedFloat32Array, shifts: PackedFloat32Array, starts: PackedInt32Array) -> void:
	var n := tile.tiles_per_face
	var index := (tile.face * n + tile.tile_y + dy) * n + tile.tile_x + dx
	file.seek((river_first_entries[tile.level] + index) * 8)
	var offset := file.get_32()
	var size := file.get_32()
	if size == 0:
		return
	file.seek(offset)
	var bytes := file.get_buffer(size)

	var piece := PackedFloat32Array()
	var piece_shifts := PackedFloat32Array()
	var p := 0
	while p < size:
		var vertices := bytes.decode_u16(p)
		p += 2
		piece.resize(vertices * 5)
		piece_shifts.resize(vertices)
		for i in range(vertices):
			var taper := bytes[p + 8]
			piece[i * 5] = bytes.decode_u16(p) / 65535.0 + dx
			piece[i * 5 + 1] = bytes.decode_u16(p + 2) / 65535.0 + dy
			piece[i * 5 + 2] = bytes.decode_s16(p + 4) / meters_per_unit
			piece[i * 5 + 3] = bytes.decode_u16(p + 6) * (-1.0 if taper >= 128 else 1.0)
			piece[i * 5 + 4] = (taper & 127) / 127.0 * river_taper_max
			var shift := bytes[p + 9]
			piece_shifts[i] = (shift - 256 if shift >= 128 else shift) / 127.0 * river_shift_max
			p += 10
		if dx == 0 and dy == 0:
			@warning_ignore("integer_division")
			starts.append(points.size() / 5)
			points.append_array(piece)
			shifts.append_array(piece_shifts)
			continue
		# runs of segments near the tile
		var run_start := -1
		for i in range(vertices):
			var near := false
			if i < vertices - 1:
				var ax := piece[i * 5]
				var ay := piece[i * 5 + 1]
				var bx := piece[i * 5 + 5]
				var by := piece[i * 5 + 6]
				near = maxf(ax, bx) > -RIVER_MARGIN and minf(ax, bx) < 1.0 + RIVER_MARGIN and maxf(ay, by) > -RIVER_MARGIN and minf(ay, by) < 1.0 + RIVER_MARGIN
			if near and run_start == -1:
				run_start = i
			elif not near and run_start != -1:
				@warning_ignore("integer_division")
				starts.append(points.size() / 5)
				points.append_array(piece.slice(run_start * 5, (i + 1) * 5))
				shifts.append_array(piece_shifts.slice(run_start, i + 1))
				run_start = -1
