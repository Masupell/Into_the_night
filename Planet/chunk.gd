class_name Chunk
extends MeshInstance3D

const DETAIL_TUNED_FOR_HEIGHT := 200.0 # detail noise was tuned for these
const DETAIL_TUNED_FOR_RADIUS := 5000.0

const MORPH_FORMAT := Mesh.ARRAY_CUSTOM_RGBA_FLOAT << Mesh.ARRAY_FORMAT_CUSTOM0_SHIFT
const WATER_FORMAT := Mesh.ARRAY_CUSTOM_RGB_FLOAT << Mesh.ARRAY_FORMAT_CUSTOM1_SHIFT
const NO_MORPH := -1000.0
const RIVER_ABOVE_WATER := 0.05

const BANK_BLEND_FROM := 0.3
const RIVER_SIDE_DROP := 3.0
const RIVER_SIDE_WIDTH := 3.0

var water_mesh_instance: MeshInstance3D
var river_mesh_instance: MeshInstance3D

var active_task_id: int = -1
var generation_id: int = 1
var task_result: Dictionary = {} # only read once the task is finished

var is_pending_recycle: bool = false
var is_ready: bool = false

var redraw_requested: bool = false
var waiting_for_tiles: bool = false
var owner_quad: Quad = null

var planet: Planet # Easier with reference right now

# Collider, see Planet.update_colliders
var collision_vertices: PackedVector3Array
var collision_indices: PackedInt32Array
var collider: StaticBody3D = null
var collider_outdated: bool = false

# Mesh vertices are relative to this (doubles), so they stay precise
var center: PackedFloat64Array

# Not call_deferred, the chunk could be freed in between
func poll_task() -> void:
	if active_task_id != -1:
		if WorkerThreadPool.is_task_completed(active_task_id):
			WorkerThreadPool.wait_for_task_completion(active_task_id)
			active_task_id = -1
			var result := task_result
			task_result = {}

			if is_pending_recycle:
				is_pending_recycle = false
				completely_reset_and_return()
				return
			if not result.is_empty():
				apply_generation_results(result)
			if redraw_requested:
				redraw_requested = false
				if owner_quad:
					owner_quad.draw_chunk()
	elif waiting_for_tiles:
		waiting_for_tiles = false
		if owner_quad:
			owner_quad.draw_chunk()


func recycle():
	generation_id += 1
	visible = false

	if active_task_id != -1:
		is_pending_recycle = true
	else:
		completely_reset_and_return()


func completely_reset_and_return():
	self.mesh = null
	is_ready = false
	redraw_requested = false
	waiting_for_tiles = false
	owner_quad = null
	center = PackedFloat64Array()
	if water_mesh_instance:
		water_mesh_instance.mesh = null
	if river_mesh_instance:
		river_mesh_instance.mesh = null
	remove_collider()
	collision_vertices = PackedVector3Array()
	collision_indices = PackedInt32Array()
	set_instance_shader_parameter("morph_start", NO_MORPH)
	planet.return_chunk(self)

# From the parent's shape to the real one
func start_morph():
	set_instance_shader_parameter("morph_start", planet.terrain_time)

func build_collider():
	var faces := PackedVector3Array() # 3 vertices per triangle
	faces.resize(collision_indices.size())
	for i in range(collision_indices.size()):
		faces[i] = collision_vertices[collision_indices[i]]
	var shape := ConcavePolygonShape3D.new()
	shape.set_faces(faces)
	var collision_shape := CollisionShape3D.new()
	collision_shape.shape = shape
	var body := StaticBody3D.new()
	body.add_child(collision_shape)
	remove_collider()
	add_child(body)
	collider = body

func remove_collider():
	if collider:
		collider.queue_free()
		collider = null
	collider_outdated = false


func update_position():
	if center.is_empty():
		return
	position = Vector3(center[0] - planet.true_x, center[1] - planet.true_y, center[2] - planet.true_z)

# On Main Thread
func apply_generation_results(total_data: Dictionary):
	if total_data["gen_id"] != generation_id:
		return

	center = total_data["center"]
	update_position()
	if owner_quad:
		owner_quad.set_surface_range(total_data["surface_range"])

	var terrain_data = total_data["terrain"]
	var water_data = total_data["water"]

	# Terrain
	var terrain_mesh = ArrayMesh.new()
	terrain_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, terrain_data, [], {}, MORPH_FORMAT | WATER_FORMAT)
	self.mesh = terrain_mesh

	collision_vertices = total_data["collision_vertices"]
	collision_indices = total_data["collision_indices"]
	if collider:
		collider_outdated = true

	self.material_override = planet.terrain_material


	# Water
	if not water_data["should_render"]:
		if water_mesh_instance:
			water_mesh_instance.mesh = null
	else:
		if not water_mesh_instance:
			water_mesh_instance = MeshInstance3D.new()
			add_child(water_mesh_instance)

		var water_mesh = ArrayMesh.new()
		water_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, water_data["mesh_array"])
		water_mesh_instance.mesh = water_mesh

		water_mesh_instance.material_override = planet.water_material

	# Rivers
	var river_data = total_data["rivers"]
	if river_data.is_empty():
		if river_mesh_instance:
			river_mesh_instance.mesh = null
	else:
		if not river_mesh_instance:
			river_mesh_instance = MeshInstance3D.new()
			river_mesh_instance.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			add_child(river_mesh_instance)
		var river_mesh = ArrayMesh.new()
		river_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, river_data)
		river_mesh_instance.mesh = river_mesh
		river_mesh_instance.material_override = planet.river_material
		river_mesh_instance.visible = planet.river_view != 3
	is_ready = true


static func generate_chunk_data(chunk_instance: Chunk, gen_id: int, detail_noise: FastNoiseLite, sampler: TerrainSampler, uv_min: Vector2, uv_max: Vector2, corners: Array, terrain_center: PackedFloat64Array, grid_size: int, radius: float, height: float, stitch_north: bool, stitch_south: bool, stitch_east: bool, stitch_west: bool, skirt_depth: float, morph_from_parent: bool, edge_samplers: Array, river_width_scale: float, river_wide_scale: float, river_wide_from: float, river_min_width: float, river_channel_scale: float, river_channel_min_width: float, river_bed_depth: float, river_bank_slope: float, river_bank_reach: float):
	var half_widths := river_half_widths(sampler.tile, river_width_scale, river_wide_scale, river_wide_from, river_min_width, river_channel_scale, river_channel_min_width)
	var edge_half_widths := []
	for entry in edge_samplers:
		edge_half_widths.append(river_half_widths(entry[1].tile, river_width_scale, river_wide_scale, river_wide_from, river_min_width, river_channel_scale, river_channel_min_width))
	var data = calculate_terrain_mesh(detail_noise, sampler, uv_min, uv_max, corners, terrain_center, grid_size, radius, height, stitch_north, stitch_south, stitch_east, stitch_west, skirt_depth, morph_from_parent, edge_samplers, half_widths, river_bed_depth, river_bank_slope, river_bank_reach, edge_half_widths)
	var total_data = {
		"gen_id": gen_id,
		"center": terrain_center,
		"terrain": data["mesh_array"],
		"collision_vertices": data["mesh_array"][Mesh.ARRAY_VERTEX],
		"collision_indices": data["mesh_array"][Mesh.ARRAY_INDEX],
		"water": data["water_data"],
		"rivers": calculate_river_mesh(sampler.tile, half_widths, uv_min, uv_max, corners, terrain_center, radius, height),
		"surface_range": data["surface_range"]
	}
	chunk_instance.task_result = total_data

static func calculate_terrain_mesh(detail_noise: FastNoiseLite, sampler: TerrainSampler, uv_min: Vector2, uv_max: Vector2, corners: Array, terrain_center: PackedFloat64Array, grid_size: int, radius: float, height: float, stitch_north: bool, stitch_south: bool, stitch_east: bool, stitch_west: bool, skirt_depth: float, morph_from_parent: bool = false, edge_samplers: Array = [], river_half_widths: PackedFloat32Array = PackedFloat32Array(), river_bed_depth: float = 0.0, river_bank_slope: float = 1.0, river_bank_reach: float = 0.0, edge_river_half_widths: Array = []) -> Dictionary:
	var mesh_array = []
	mesh_array.resize(Mesh.ARRAY_MAX)

	var num_vertices = grid_size + 1
	var total_vertices = num_vertices * num_vertices

	var skirt_vertex_count = num_vertices * 4
	var total_vertices_all = total_vertices + skirt_vertex_count

	var grid := ChunkGrid.for_size(grid_size)
	var vertices = PackedVector3Array()
	var normals = PackedVector3Array()
	var heights = PackedVector2Array() # UV2: height, moisture
	var water_levels = PackedFloat32Array()
	var surface_ratios = PackedFloat32Array() # height with detail
	var natural_ratios := PackedFloat32Array() # same before the river carving, the lakes keep their own shape

	vertices.resize(total_vertices_all)
	normals.resize(total_vertices_all)
	heights.resize(total_vertices_all)
	water_levels.resize(total_vertices_all)
	surface_ratios.resize(total_vertices_all)
	natural_ratios.resize(total_vertices_all)

	var sphere_points_cache = PackedFloat64Array() # for the water
	sphere_points_cache.resize(total_vertices * 3)

	var c0: Vector3 = corners[0]
	var c1: Vector3 = corners[1]
	var c2: Vector3 = corners[2]
	var c3: Vector3 = corners[3]
	var detail_scale := radius / DETAIL_TUNED_FOR_RADIUS

	var min_surface := INF
	var max_surface := -INF

	# No GDScript function calls in the vertex loops, they block each other between threads
	# Extra ring of vertices around the chunk, only for the normals, so the edges don't show
	var ext_size: int = num_vertices + 2
	var ext_count: int = ext_size * ext_size
	var macro_ratios := sampler.sample_grid(uv_min, uv_max, grid_size, 1)
	var moistures := sampler.sample_moisture_grid(uv_min, uv_max, grid_size)
	var waters := sampler.sample_water_grid(uv_min, uv_max, grid_size, 1)
	# Edges next to a coarser tile use its data, so both sides get the same surface
	var tile_of := PackedByteArray() # 0 own tile, else edge sampler + 1, for the river beds
	tile_of.resize(ext_count)
	for k in range(edge_samplers.size()):
		var entry: Array = edge_samplers[k]
		var edge_sampler: TerrainSampler = entry[1]
		for i in range(1 if entry[0] >= 4 else num_vertices):
			var x: int = i
			var y: int = i
			match entry[0]:
				0: y = 0
				1: y = grid_size
				2: x = grid_size
				3: x = 0
				4: x = grid_size # corners, from here on
				5: x = grid_size; y = grid_size
				6: y = grid_size
			var e: int = (x + 1) + (y + 1) * ext_size
			var uv := uv_min + (uv_max - uv_min) * Vector2(x, y) / grid_size
			macro_ratios[e] = edge_sampler.sample(uv)
			waters[e] = edge_sampler.sample_water(uv)
			tile_of[e] = k + 1

	var sphere_points := PackedVector3Array()
	sphere_points.resize(ext_count)
	var ext_cache := PackedFloat64Array()
	ext_cache.resize(ext_count * 3)

	# Plain floats, Vector3 is only ~3cm precise at 300km
	var top := PackedFloat64Array()
	var bottom := PackedFloat64Array()
	top.resize(ext_size * 3)
	bottom.resize(ext_size * 3)
	for ex in range(ext_size):
		var u := float(ex - 1) / grid_size
		top[ex * 3] = lerpf(c0.x, c1.x, u)
		top[ex * 3 + 1] = lerpf(c0.y, c1.y, u)
		top[ex * 3 + 2] = lerpf(c0.z, c1.z, u)
		bottom[ex * 3] = lerpf(c3.x, c2.x, u)
		bottom[ex * 3 + 1] = lerpf(c3.y, c2.y, u)
		bottom[ex * 3 + 2] = lerpf(c3.z, c2.z, u)

	for ey in range(ext_size):
		var v := float(ey - 1) / grid_size
		for ex in range(ext_size):
			var e: int = ex + ey * ext_size
			var px := lerpf(top[ex * 3], bottom[ex * 3], v)
			var py := lerpf(top[ex * 3 + 1], bottom[ex * 3 + 1], v)
			var pz := lerpf(top[ex * 3 + 2], bottom[ex * 3 + 2], v)
			var x2 := px * px
			var y2 := py * py
			var z2 := pz * pz
			# CubeSphere.spherify_axis, inlined
			var sx := px * sqrt(1.0 - y2 / 2.0 - z2 / 2.0 + y2 * z2 / 3.0)
			var sy := py * sqrt(1.0 - z2 / 2.0 - x2 / 2.0 + z2 * x2 / 3.0)
			var sz := pz * sqrt(1.0 - x2 / 2.0 - y2 / 2.0 + x2 * y2 / 3.0)
			ext_cache[e * 3] = sx
			ext_cache[e * 3 + 1] = sy
			ext_cache[e * 3 + 2] = sz
			sphere_points[e] = Vector3(sx, sy, sz)

	var surfaces := surface_heights(detail_noise, sphere_points, macro_ratios, waters, height, detail_scale)
	var natural_surfaces := surfaces.duplicate()
	surfaces = carve_river_beds(sampler.tile, river_half_widths, uv_min, uv_max, corners, grid_size, ext_cache, surfaces, waters, tile_of, 0, radius, height, river_bed_depth, river_bank_slope, river_bank_reach)
	for k in range(mini(edge_samplers.size(), edge_river_half_widths.size())):
		surfaces = carve_river_beds(edge_samplers[k][1].tile, edge_river_half_widths[k], uv_min, uv_max, corners, grid_size, ext_cache, surfaces, waters, tile_of, k + 1, radius, height, river_bed_depth, river_bank_slope, river_bank_reach)

	var ups := PackedVector3Array()
	ups.resize(total_vertices)
	var positions := PackedVector3Array() # ring included
	positions.resize(ext_count)
	for e in range(ext_count):
		var r: float = radius + surfaces[e]
		positions[e] = Vector3(ext_cache[e * 3] * r - terrain_center[0], ext_cache[e * 3 + 1] * r - terrain_center[1], ext_cache[e * 3 + 2] * r - terrain_center[2])

	for y in range(num_vertices):
		for x in range(num_vertices):
			var idx: int = x + y * num_vertices
			var e: int = (x + 1) + (y + 1) * ext_size
			sphere_points_cache[idx * 3] = ext_cache[e * 3]
			sphere_points_cache[idx * 3 + 1] = ext_cache[e * 3 + 1]
			sphere_points_cache[idx * 3 + 2] = ext_cache[e * 3 + 2]

			var macro_height_ratio := macro_ratios[e]
			var surface := surfaces[e]
			min_surface = minf(min_surface, surface)
			max_surface = maxf(max_surface, surface)
			var water_level := waters[e]
			if water_level > macro_height_ratio:
				max_surface = maxf(max_surface, water_level * height)
			water_levels[idx] = water_level
			surface_ratios[idx] = surface / height
			natural_ratios[idx] = natural_surfaces[e] / height
			vertices[idx] = positions[e]
			ups[idx] = sphere_points[e].normalized()
			heights[idx] = Vector2(macro_height_ratio, moistures[idx])

			# Smooth normal from the neighbours
			var normal := (positions[e + 1] - positions[e - 1]).cross(positions[e + ext_size] - positions[e - ext_size])
			if normal.dot(sphere_points[e]) < 0.0:
				normal = -normal
			normals[idx] = normal.normalized()

	var edges_to_stitch: Array[PackedInt32Array] = []

	if stitch_north:
		var edge := PackedInt32Array()
		for x in range(num_vertices):
			edge.push_back(x)
		edges_to_stitch.append(edge)

	if stitch_south:
		var edge := PackedInt32Array()
		for x in range(num_vertices):
			edge.push_back(x + grid_size * num_vertices)
		edges_to_stitch.append(edge)

	if stitch_west:
		var edge := PackedInt32Array()
		for y in range(num_vertices):
			edge.push_back(y * num_vertices)
		edges_to_stitch.append(edge)

	if stitch_east:
		var edge := PackedInt32Array()
		for y in range(num_vertices):
			edge.push_back(grid_size + y * num_vertices)
		edges_to_stitch.append(edge)

	for edge_indices in edges_to_stitch:
		for i in range(1, edge_indices.size() - 1, 2):
			var prev_idx = edge_indices[i - 1]
			var curr_idx = edge_indices[i]
			var next_idx = edge_indices[i + 1]

			vertices[curr_idx] = vertices[prev_idx].lerp(vertices[next_idx], 0.5)
			normals[curr_idx] = (normals[prev_idx] + normals[next_idx]).normalized()
			heights[curr_idx] = heights[prev_idx].lerp(heights[next_idx], 0.5)
			water_levels[curr_idx] = (water_levels[prev_idx] + water_levels[next_idx]) * 0.5
			surface_ratios[curr_idx] = (surface_ratios[prev_idx] + surface_ratios[next_idx]) * 0.5
			natural_ratios[curr_idx] = (natural_ratios[prev_idx] + natural_ratios[next_idx]) * 0.5

	# Geomorphing: offset to the parent's surface (xyz) and height (w), the shader slides it to the real one.
	# In between vertices take the average of their neighbours on the parent edge. Borders don't morph
	var morph_offsets := PackedFloat32Array()
	morph_offsets.resize(total_vertices_all * 4)
	var surface_morphs := PackedFloat32Array()
	surface_morphs.resize(total_vertices_all)
	for y in range(1, grid_size if morph_from_parent else 1):
		for x in range(1, grid_size):
			if x % 2 == 0 and y % 2 == 0:
				continue
			var idx: int = x + y * num_vertices
			var a: int
			var b: int
			if y % 2 == 0: # horizontal parent edge
				a = idx - 1
				b = idx + 1
			elif x % 2 == 0: # vertical parent edge
				a = idx - num_vertices
				b = idx + num_vertices
			else: # diagonal
				a = idx + 1 - num_vertices
				b = idx - 1 + num_vertices
			var offset: Vector3 = (vertices[a] + vertices[b]) * 0.5 - vertices[idx]
			morph_offsets[idx * 4] = offset.x
			morph_offsets[idx * 4 + 1] = offset.y
			morph_offsets[idx * 4 + 2] = offset.z
			morph_offsets[idx * 4 + 3] = (heights[a].x + heights[b].x) * 0.5 - heights[idx].x
			surface_morphs[idx] = (surface_ratios[a] + surface_ratios[b]) * 0.5 - surface_ratios[idx]

	# Skirt, so that the occasional still existing hole (nbo idea why though), dissapears
	var north_offset = total_vertices
	var south_offset = north_offset + num_vertices
	var west_offset = south_offset + num_vertices
	var east_offset = west_offset + num_vertices

	for x in range(num_vertices):
		var src_idx = x # north edge, y = 0
		var s_idx = north_offset + x
		vertices[s_idx] = vertices[src_idx] - ups[src_idx] * skirt_depth
		normals[s_idx] = normals[src_idx]
		heights[s_idx] = heights[src_idx]
		water_levels[s_idx] = water_levels[src_idx]
		surface_ratios[s_idx] = surface_ratios[src_idx]

	for x in range(num_vertices):
		var src_idx = x + grid_size * num_vertices # south edge
		var s_idx = south_offset + x
		vertices[s_idx] = vertices[src_idx] - ups[src_idx] * skirt_depth
		normals[s_idx] = normals[src_idx]
		heights[s_idx] = heights[src_idx]
		water_levels[s_idx] = water_levels[src_idx]
		surface_ratios[s_idx] = surface_ratios[src_idx]

	for y in range(num_vertices):
		var src_idx = y * num_vertices # west edge
		var s_idx = west_offset + y
		vertices[s_idx] = vertices[src_idx] - ups[src_idx] * skirt_depth
		normals[s_idx] = normals[src_idx]
		heights[s_idx] = heights[src_idx]
		water_levels[s_idx] = water_levels[src_idx]
		surface_ratios[s_idx] = surface_ratios[src_idx]

	for y in range(num_vertices):
		var src_idx = grid_size + y * num_vertices # east edge
		var s_idx = east_offset + y
		vertices[s_idx] = vertices[src_idx] - ups[src_idx] * skirt_depth
		normals[s_idx] = normals[src_idx]
		heights[s_idx] = heights[src_idx]
		water_levels[s_idx] = water_levels[src_idx]
		surface_ratios[s_idx] = surface_ratios[src_idx]

	mesh_array[Mesh.ARRAY_VERTEX] = vertices
	mesh_array[Mesh.ARRAY_INDEX] = grid.terrain_indices
	mesh_array[Mesh.ARRAY_NORMAL] = normals
	mesh_array[Mesh.ARRAY_TEX_UV2] = heights
	mesh_array[Mesh.ARRAY_TEX_UV] = grid.terrain_uvs
	mesh_array[Mesh.ARRAY_CUSTOM0] = morph_offsets
	# water level, surface, surface morph
	var water_custom := PackedFloat32Array()
	water_custom.resize(total_vertices_all * 3)
	for i in range(total_vertices_all):
		water_custom[i * 3] = water_levels[i]
		water_custom[i * 3 + 1] = surface_ratios[i]
		water_custom[i * 3 + 2] = surface_morphs[i]
	mesh_array[Mesh.ARRAY_CUSTOM1] = water_custom

	var water_data = calculate_water_mesh(grid, grid_size, radius, height, terrain_center, sphere_points_cache, natural_ratios, water_levels)


	return {
		"mesh_array": mesh_array,
		"water_data": water_data,
		"surface_range": Vector2(min_surface, max_surface)
	}

# Tile height + detail noise, in meters above the radius
static func surface_heights(detail_noise: FastNoiseLite, sphere_points: PackedVector3Array, macro_height_ratios: PackedFloat32Array, water_levels: PackedFloat32Array, height: float, detail_scale: float) -> PackedFloat32Array:
	var result := PackedFloat32Array()
	result.resize(sphere_points.size())
	var detail_height_scale := height / DETAIL_TUNED_FOR_HEIGHT
	for i in range(sphere_points.size()):
		var sphere_point := sphere_points[i]
		var macro_height_ratio := macro_height_ratios[i]
		var macro_height := macro_height_ratio * height
		var water_level := water_levels[i]
		if macro_height_ratio <= water_level:
			result[i] = macro_height
			continue

		# A bit more detail, needs twaking, but first step
		var large_detail := detail_noise.get_noise_3dv(sphere_point * (80.0 * detail_scale))
		var medium_detail := detail_noise.get_noise_3dv(sphere_point * (250.0 * detail_scale))
		var small_detail := detail_noise.get_noise_3dv(sphere_point * (700.0 * detail_scale))

		var detail := large_detail * 4.0 + medium_detail * 1.5 + small_detail * 0.4
		var land := smoothstep(0.0, 0.05, macro_height_ratio - water_level) # less detail near the water
		var mountain_factor := smoothstep(0.25, 0.67, macro_height_ratio)
		var detail_strength := lerpf(1.0, 6.0, mountain_factor)

		# never down to the water
		var offset := detail * detail_strength * land * detail_height_scale
		if offset < 0.0:
			var room := (macro_height_ratio - water_level) * height
			offset = -room * (1.0 - exp(offset / room))
		result[i] = macro_height + offset
	return result

# Half width per point, then per point how far the middle moves along the ribbon's across direction (joins)
static func river_half_widths(tile: TerrainTile, width_scale: float, wide_scale: float, wide_from: float, min_width: float, channel_scale: float, channel_min_width: float) -> PackedFloat32Array:
	var points := tile.river_points
	@warning_ignore("integer_division")
	var count: int = points.size() / 5
	var shifts := tile.river_shifts
	var result := PackedFloat32Array()
	result.resize(count * 2)
	for i in range(count):
		var width := points[i * 5 + 3]
		var game_width: float
		if width < 0.0:
			game_width = maxf(-width * channel_scale, channel_min_width)
		else:
			game_width = maxf(minf(width, wide_from) * width_scale + maxf(width - wide_from, 0.0) * wide_scale, min_width)
		result[i] = game_width * points[i * 5 + 4] * 0.5
		if shifts.size() == count:
			result[count + i] = -game_width * shifts[i] # left is -across
	return result

static func carve_river_beds(tile: TerrainTile, half_widths: PackedFloat32Array, uv_min: Vector2, uv_max: Vector2, corners: Array, grid_size: int, ext_cache: PackedFloat64Array, surfaces: PackedFloat32Array, waters: PackedFloat32Array, tile_of: PackedByteArray, this_tile: int, radius: float, height: float, bed_depth: float, bank_slope: float, bank_reach: float) -> PackedFloat32Array:
	if half_widths.is_empty() or tile.river_starts.is_empty():
		return surfaces
	var n := float(tile.tiles_per_face)
	var x_min := uv_min.x * n - tile.tile_x
	var y_min := uv_min.y * n - tile.tile_y
	var x_max := uv_max.x * n - tile.tile_x
	var y_max := uv_max.y * n - tile.tile_y
	var c0: Vector3 = corners[0]
	var c1: Vector3 = corners[1]
	var c2: Vector3 = corners[2]
	var c3: Vector3 = corners[3]
	var ext_size: int = grid_size + 3
	var cells_x := grid_size / (x_max - x_min)
	var cells_y := grid_size / (y_max - y_min)

	var s0 := CubeSphere.spherify(c0)
	var s1 := CubeSphere.spherify(c1)
	var s2 := CubeSphere.spherify(c2)
	var s3 := CubeSphere.spherify(c3)
	var min_cell := minf(minf(s0.distance_to(s1), s3.distance_to(s2)), minf(s0.distance_to(s3), s1.distance_to(s2))) * radius / grid_size * 0.7
	var points := tile.river_points
	@warning_ignore("integer_division")
	var point_count: int = points.size() / 5
	var slope := maxf(bank_slope, 0.001)

	var max_surface := -INF
	for e in range(surfaces.size()):
		max_surface = maxf(max_surface, surfaces[e])

	for piece in range(tile.river_starts.size() - 1):
		for i in range(tile.river_starts[piece], tile.river_starts[piece + 1] - 1):
			var level_a := points[i * 5 + 2] * height
			var level_b := points[i * 5 + 7] * height
			var taper_a := points[i * 5 + 4]
			var taper_b := points[i * 5 + 9]
			if minf(level_a - bed_depth * taper_a, level_b - bed_depth * taper_b) >= max_surface:
				continue
			var half_a := half_widths[i]
			var half_b := half_widths[i + 1]
			var offset_a := half_widths[point_count + i]
			var offset_b := half_widths[point_count + i + 1]
			var reach := clampf((max_surface - minf(level_a, level_b)) / slope, 0.0, bank_reach)
			var limit := maxf(half_a + absf(offset_a), half_b + absf(offset_b)) + reach
			var look := limit / min_cell + 1.0
			var gax := (points[i * 5] - x_min) * cells_x + 1.0
			var gay := (points[i * 5 + 1] - y_min) * cells_y + 1.0
			var gbx := (points[i * 5 + 5] - x_min) * cells_x + 1.0
			var gby := (points[i * 5 + 6] - y_min) * cells_y + 1.0
			var from_x := maxi(floori(minf(gax, gbx) - look), 0)
			var to_x := mini(ceili(maxf(gax, gbx) + look), ext_size - 1)
			var from_y := maxi(floori(minf(gay, gby) - look), 0)
			var to_y := mini(ceili(maxf(gay, gby) + look), ext_size - 1)
			if from_x > to_x or from_y > to_y:
				continue

			var u := (points[i * 5] - x_min) / (x_max - x_min)
			var v := (points[i * 5 + 1] - y_min) / (y_max - y_min)
			var px := lerpf(lerpf(c0.x, c1.x, u), lerpf(c3.x, c2.x, u), v)
			var py := lerpf(lerpf(c0.y, c1.y, u), lerpf(c3.y, c2.y, u), v)
			var pz := lerpf(lerpf(c0.z, c1.z, u), lerpf(c3.z, c2.z, u), v)
			var x2 := px * px
			var y2 := py * py
			var z2 := pz * pz
			var ax := px * sqrt(1.0 - y2 / 2.0 - z2 / 2.0 + y2 * z2 / 3.0)
			var ay := py * sqrt(1.0 - z2 / 2.0 - x2 / 2.0 + z2 * x2 / 3.0)
			var az := pz * sqrt(1.0 - x2 / 2.0 - y2 / 2.0 + x2 * y2 / 3.0)
			u = (points[i * 5 + 5] - x_min) / (x_max - x_min)
			v = (points[i * 5 + 6] - y_min) / (y_max - y_min)
			px = lerpf(lerpf(c0.x, c1.x, u), lerpf(c3.x, c2.x, u), v)
			py = lerpf(lerpf(c0.y, c1.y, u), lerpf(c3.y, c2.y, u), v)
			pz = lerpf(lerpf(c0.z, c1.z, u), lerpf(c3.z, c2.z, u), v)
			x2 = px * px
			y2 = py * py
			z2 = pz * pz
			var dx := px * sqrt(1.0 - y2 / 2.0 - z2 / 2.0 + y2 * z2 / 3.0) - ax
			var dy := py * sqrt(1.0 - z2 / 2.0 - x2 / 2.0 + z2 * x2 / 3.0) - ay
			var dz := pz * sqrt(1.0 - x2 / 2.0 - y2 / 2.0 + x2 * y2 / 3.0) - az
			if offset_a != 0.0 or offset_b != 0.0:
				# the middle moved sideways, across like the ribbon: direction x up
				var cx := dy * az - dz * ay
				var cy := dz * ax - dx * az
				var cz := dx * ay - dy * ax
				var c_length := sqrt(cx * cx + cy * cy + cz * cz) * radius
				if c_length > 0.0:
					ax += cx * offset_a / c_length
					ay += cy * offset_a / c_length
					az += cz * offset_a / c_length
					dx += cx * (offset_b - offset_a) / c_length
					dy += cy * (offset_b - offset_a) / c_length
					dz += cz * (offset_b - offset_a) / c_length
			var length2 := dx * dx + dy * dy + dz * dz
			var limit2 := limit * limit / (radius * radius)

			for gy in range(from_y, to_y + 1):
				for gx in range(from_x, to_x + 1):
					var e: int = gx + gy * ext_size
					if tile_of[e] != this_tile or surfaces[e] <= waters[e] * height:
						continue
					var vx := ext_cache[e * 3] - ax
					var vy := ext_cache[e * 3 + 1] - ay
					var vz := ext_cache[e * 3 + 2] - az
					var t := 0.0
					if length2 > 0.0:
						t = clampf((vx * dx + vy * dy + vz * dz) / length2, 0.0, 1.0)
					vx -= dx * t
					vy -= dy * t
					vz -= dz * t
					var distance2 := vx * vx + vy * vy + vz * vz
					if distance2 > limit2:
						continue
					var distance := sqrt(distance2) * radius
					var half := lerpf(half_a, half_b, t)
					if distance > half + bank_reach:
						continue
					var level := maxf(lerpf(level_a, level_b, t), waters[e] * height + RIVER_ABOVE_WATER) # same as the ribbon
					var cap := maxf(level - bed_depth * minf(lerpf(taper_a, taper_b, t), 1.0), level + (distance - half) * bank_slope)
					if distance > half:
						cap = maxf(cap, waters[e] * height) # banks not under a lake next to it, the bed can be, the lake water fills it
						var back := (distance - half) / bank_reach
						if back > BANK_BLEND_FROM:
							back = (back - BANK_BLEND_FROM) / (1.0 - BANK_BLEND_FROM)
							cap = lerpf(cap, surfaces[e], back * back * (3.0 - 2.0 * back))
					if cap < surfaces[e]:
						surfaces[e] = cap
	return surfaces

static func calculate_river_mesh(tile: TerrainTile, half_widths: PackedFloat32Array, uv_min: Vector2, uv_max: Vector2, corners: Array, terrain_center: PackedFloat64Array, radius: float, height: float) -> Array:
	if tile.river_starts.is_empty():
		return []
	var n := float(tile.tiles_per_face)
	var x_min := uv_min.x * n - tile.tile_x
	var y_min := uv_min.y * n - tile.tile_y
	var x_max := uv_max.x * n - tile.tile_x
	var y_max := uv_max.y * n - tile.tile_y
	var c0: Vector3 = corners[0]
	var c1: Vector3 = corners[1]
	var c2: Vector3 = corners[2]
	var c3: Vector3 = corners[3]
	var points := tile.river_points
	@warning_ignore("integer_division")
	var point_count: int = points.size() / 5

	# Part of each segment inside the chunk
	var t_begin := PackedFloat32Array()
	var t_end := PackedFloat32Array()
	t_begin.resize(point_count)
	t_end.resize(point_count)
	var any_inside := false
	for piece in range(tile.river_pieces):
		for i in range(tile.river_starts[piece], tile.river_starts[piece + 1] - 1):
			var ax := points[i * 5]
			var ay := points[i * 5 + 1]
			var bx := points[i * 5 + 5]
			var by := points[i * 5 + 6]
			if maxf(ax, bx) < x_min or minf(ax, bx) > x_max or maxf(ay, by) < y_min or minf(ay, by) > y_max:
				continue
			var t0 := 0.0
			var t1 := 1.0
			var dx := bx - ax
			var dy := by - ay
			if dx != 0.0:
				var ta := (x_min - ax) / dx
				var tb := (x_max - ax) / dx
				t0 = maxf(t0, minf(ta, tb))
				t1 = minf(t1, maxf(ta, tb))
			if dy != 0.0:
				var ta := (y_min - ay) / dy
				var tb := (y_max - ay) / dy
				t0 = maxf(t0, minf(ta, tb))
				t1 = minf(t1, maxf(ta, tb))
			if t0 < t1:
				t_begin[i] = t0
				t_end[i] = t1
				any_inside = true
	if not any_inside:
		return []

	var vertices := PackedVector3Array()
	var normals := PackedVector3Array()
	var sides := PackedFloat32Array() # tangent, across the river, for minimum width on screen
	var tapers := PackedVector2Array() # UV: taper, -1..1 across
	var half_widths_out := PackedVector2Array() # UV2: half width, depth of a lake under it (under 0 on land)
	var ground_sampler := TerrainSampler.new(tile)
	var water_step := float(TerrainTile.WATER_SIZE - 1)
	var above_water := RIVER_ABOVE_WATER / height
	var indices := PackedInt32Array()
	var run_positions := PackedVector3Array()
	var run_ups := PackedVector3Array()
	var run_lake_depths := PackedFloat32Array()
	for piece in range(tile.river_pieces):
		var last_segment: int = tile.river_starts[piece + 1] - 2
		var first: int = tile.river_starts[piece]
		while first <= last_segment:
			if t_end[first] <= t_begin[first]:
				first += 1
				continue
			# Segments that connect inside the chunk
			var last := first
			while last < last_segment and t_end[last] == 1.0 and t_end[last + 1] > t_begin[last + 1] and t_begin[last + 1] == 0.0:
				last += 1

			var count: int = last - first + 2
			run_positions.resize(count)
			run_ups.resize(count)
			run_lake_depths.resize(count)
			for k in range(count):
				var i: int = first + k
				var u := (points[i * 5] - x_min) / (x_max - x_min)
				var v := (points[i * 5 + 1] - y_min) / (y_max - y_min)
				var px := lerpf(lerpf(c0.x, c1.x, u), lerpf(c3.x, c2.x, u), v)
				var py := lerpf(lerpf(c0.y, c1.y, u), lerpf(c3.y, c2.y, u), v)
				var pz := lerpf(lerpf(c0.z, c1.z, u), lerpf(c3.z, c2.z, u), v)
				var x2 := px * px
				var y2 := py * py
				var z2 := pz * pz
				var sx := px * sqrt(1.0 - y2 / 2.0 - z2 / 2.0 + y2 * z2 / 3.0)
				var sy := py * sqrt(1.0 - z2 / 2.0 - x2 / 2.0 + z2 * x2 / 3.0)
				var sz := pz * sqrt(1.0 - x2 / 2.0 - y2 / 2.0 + x2 * y2 / 3.0)
				var wx := clampf(points[i * 5] * water_step, 0.0, water_step - 0.001)
				var wy := clampf(points[i * 5 + 1] * water_step, 0.0, water_step - 0.001)
				var w0: int = int(wx) + int(wy) * TerrainTile.WATER_SIZE
				var fx := wx - floorf(wx)
				var fy := wy - floorf(wy)
				var water := lerpf(lerpf(tile.water[w0], tile.water[w0 + 1], fx), lerpf(tile.water[w0 + TerrainTile.WATER_SIZE], tile.water[w0 + TerrainTile.WATER_SIZE + 1], fx), fy)
				var r := radius + maxf(points[i * 5 + 2], water + above_water) * height
				var ground := ground_sampler.sample((Vector2(points[i * 5], points[i * 5 + 1]) + Vector2(tile.tile_x, tile.tile_y)) / n)
				run_lake_depths[k] = (water - ground) * height
				run_positions[k] = Vector3(sx * r - terrain_center[0], sy * r - terrain_center[1], sz * r - terrain_center[2])
				run_ups[k] = Vector3(sx, sy, sz)

			var base := vertices.size()
			for k in range(count):
				var i: int = first + k
				var pos := run_positions[k]
				var up := run_ups[k]
				var half := half_widths[i]
				var offset := half_widths[point_count + i]
				var taper := points[i * 5 + 4]
				var lake_depth := run_lake_depths[k]
				var direction: Vector3
				# Ends along their segment, so the next chunk continues exactly there
				if k == 0:
					var t := t_begin[first]
					direction = run_positions[1] - run_positions[0]
					if first == tile.river_starts[piece] and t == 0.0:
						var before := river_neighbor_point(tile, i, true)
						if before != -1:
							direction = run_positions[1] - river_point_position(points, before, x_min, y_min, x_max, y_max, corners, terrain_center, radius, height)
					pos = pos.lerp(run_positions[1], t)
					up = up.lerp(run_ups[1], t)
					half = lerpf(half, half_widths[i + 1], t)
					offset = lerpf(offset, half_widths[point_count + i + 1], t)
					taper = lerpf(taper, points[i * 5 + 9], t)
					lake_depth = lerpf(lake_depth, run_lake_depths[1], t)
				elif k == count - 1:
					var t := t_end[last]
					direction = run_positions[k] - run_positions[k - 1]
					if last == last_segment and t == 1.0:
						var after := river_neighbor_point(tile, i, false)
						if after != -1:
							direction = river_point_position(points, after, x_min, y_min, x_max, y_max, corners, terrain_center, radius, height) - run_positions[k - 1]
					pos = run_positions[k - 1].lerp(pos, t)
					up = run_ups[k - 1].lerp(up, t)
					half = lerpf(half_widths[i - 1], half, t)
					offset = lerpf(half_widths[point_count + i - 1], offset, t)
					taper = lerpf(points[i * 5 - 1], taper, t)
					lake_depth = lerpf(run_lake_depths[k - 1], lake_depth, t)
				else:
					direction = run_positions[k + 1] - run_positions[k - 1]
				up = up.normalized()

				var across := direction.cross(up).normalized()
				var side := across * half
				pos += across * offset
				# no sides in a lake, the lake is there
				var out := across * RIVER_SIDE_WIDTH if lake_depth <= 0.0 else Vector3.ZERO
				var down := up * RIVER_SIDE_DROP if lake_depth <= 0.0 else Vector3.ZERO
				vertices.append(pos - side - out - down)
				vertices.append(pos - side)
				vertices.append(pos + side)
				vertices.append(pos + side + out - down)
				for j in range(4):
					normals.append(up)
					sides.append_array([across.x, across.y, across.z, 1.0])
					half_widths_out.append(Vector2(half, lake_depth))
				tapers.append(Vector2(taper, -2.0)) # past 1 is the side
				tapers.append(Vector2(taper, -1.0))
				tapers.append(Vector2(taper, 1.0))
				tapers.append(Vector2(taper, 2.0))
			for k in range(count - 1):
				var a: int = base + k * 4
				for j in range(3):
					indices.append(a + j)
					indices.append(a + j + 4)
					indices.append(a + j + 1)
					indices.append(a + j + 1)
					indices.append(a + j + 4)
					indices.append(a + j + 5)
			first = last + 1

	if indices.is_empty():
		return []
	var mesh_array := []
	mesh_array.resize(Mesh.ARRAY_MAX)
	mesh_array[Mesh.ARRAY_VERTEX] = vertices
	mesh_array[Mesh.ARRAY_NORMAL] = normals
	mesh_array[Mesh.ARRAY_TANGENT] = sides
	mesh_array[Mesh.ARRAY_TEX_UV] = tapers
	mesh_array[Mesh.ARRAY_TEX_UV2] = half_widths_out
	mesh_array[Mesh.ARRAY_INDEX] = indices
	return mesh_array

# A piece cut at the tile border goes on in the neighbour's piece, both ends point through the border the same way.
# The point before (or after) the border point i in that piece, -1 if none
static func river_neighbor_point(tile: TerrainTile, i: int, before: bool) -> int:
	var points := tile.river_points
	var x := points[i * 5]
	var y := points[i * 5 + 1]
	if not (x < 1e-6 or x > 1.0 - 1e-6 or y < 1e-6 or y > 1.0 - 1e-6):
		return -1
	var found := -1
	var widest := -INF
	for piece in range(tile.river_starts.size() - 1):
		var start: int = tile.river_starts[piece]
		var end: int = tile.river_starts[piece + 1] - 1
		if end - start < 1 or (i >= start and i <= end):
			continue
		var j := end if before else start
		if absf(points[j * 5] - x) < 1e-6 and absf(points[j * 5 + 1] - y) < 1e-6:
			# side rivers can end there too, the widest is the main one
			var width := absf(points[j * 5 + 3])
			if width > widest:
				widest = width
				found = j - 1 if before else j + 1
	return found

static func river_point_position(points: PackedFloat32Array, i: int, x_min: float, y_min: float, x_max: float, y_max: float, corners: Array, terrain_center: PackedFloat64Array, radius: float, height: float) -> Vector3:
	var u := (points[i * 5] - x_min) / (x_max - x_min)
	var v := (points[i * 5 + 1] - y_min) / (y_max - y_min)
	var c0: Vector3 = corners[0]
	var c1: Vector3 = corners[1]
	var c2: Vector3 = corners[2]
	var c3: Vector3 = corners[3]
	var p := Vector3(lerpf(lerpf(c0.x, c1.x, u), lerpf(c3.x, c2.x, u), v), lerpf(lerpf(c0.y, c1.y, u), lerpf(c3.y, c2.y, u), v), lerpf(lerpf(c0.z, c1.z, u), lerpf(c3.z, c2.z, u), v))
	var s := CubeSphere.spherify(p)
	var r := radius + points[i * 5 + 2] * height
	return Vector3(s.x * r - terrain_center[0], s.y * r - terrain_center[1], s.z * r - terrain_center[2])

# Only cells with water, at the water level. The water gets the depth of the ground under it (UV2.x)
# The ground with the detail noise, but not the river carving: inside the river ribbons the rivers draw
# Only the vertices the water triangles touch are kept, an inland chunk uploads a few instead of the whole grid
static func calculate_water_mesh(grid: ChunkGrid, grid_size: int, radius: float, height: float, terrain_center: PackedFloat64Array, sphere_points_cache: PackedFloat64Array, terrain_heights: PackedFloat32Array, water_levels: PackedFloat32Array) -> Dictionary:
	var num_vertices = grid_size + 1
	var total_vertices = num_vertices * num_vertices

	# 0.1 above the ground still counts, the detail noise can dip the shore below the water
	var wet := PackedByteArray()
	wet.resize(total_vertices)
	var wet_count := 0
	for idx in range(total_vertices):
		if water_levels[idx] > terrain_heights[idx] - 0.1:
			wet[idx] = 1
			wet_count += 1
	if wet_count == 0:
		return { "should_render": false }

	# A drawn cell keeps all four corners, triangles can reference a dry corner next to the water
	var needed := PackedByteArray()
	needed.resize(total_vertices)
	for y in range(grid_size):
		for x in range(grid_size):
			var i: int = x + y * num_vertices
			if wet[i] or wet[i + 1] or wet[i + num_vertices] or wet[i + num_vertices + 1]:
				needed[i] = 1
				needed[i + 1] = 1
				needed[i + num_vertices] = 1
				needed[i + num_vertices + 1] = 1

	var remap := PackedInt32Array()
	remap.resize(total_vertices)
	var compact_count := 0
	for idx in range(total_vertices):
		if needed[idx]:
			remap[idx] = compact_count
			compact_count += 1
		else:
			remap[idx] = -1

	var mesh_array = []
	mesh_array.resize(Mesh.ARRAY_MAX)

	var vertices := PackedVector3Array()
	var normals := PackedVector3Array()
	var depths := PackedVector2Array()
	var uvs := PackedVector2Array()
	vertices.resize(compact_count)
	normals.resize(compact_count)
	depths.resize(compact_count)
	uvs.resize(compact_count)

	var c := 0
	for y in range(num_vertices):
		for x in range(num_vertices):
			var idx: int = x + y * num_vertices
			if not needed[idx]:
				continue
			var sx := sphere_points_cache[idx * 3]
			var sy := sphere_points_cache[idx * 3 + 1]
			var sz := sphere_points_cache[idx * 3 + 2]

			# flat at the water level, but not too far under the ground
			var ground := terrain_heights[idx]
			var r := radius + maxf(water_levels[idx], ground - 1.0) * height
			vertices[c] = Vector3(sx * r - terrain_center[0], sy * r - terrain_center[1], sz * r - terrain_center[2])
			normals[c] = Vector3(sx, sy, sz)
			depths[c] = Vector2((water_levels[idx] - ground) * height, 0.0) # under 0 on land, the shore is where it crosses
			uvs[c] = Vector2(float(x) / grid_size, float(y) / grid_size) # same as ChunkGrid.water_uvs
			c += 1

	var all_indices := grid.water_indices
	var indices := PackedInt32Array()
	indices.resize(all_indices.size())
	var count := 0
	for y in range(grid_size):
		for x in range(grid_size):
			var i2: int = x + y * num_vertices
			if wet[i2] or wet[i2 + 1] or wet[i2 + num_vertices] or wet[i2 + num_vertices + 1]:
				var cell: int = (x + y * grid_size) * 6
				for k in range(6):
					indices[count + k] = remap[all_indices[cell + k]]
				count += 6
	indices.resize(count)

	mesh_array[Mesh.ARRAY_VERTEX] = vertices
	mesh_array[Mesh.ARRAY_INDEX] = indices
	mesh_array[Mesh.ARRAY_NORMAL] = normals
	mesh_array[Mesh.ARRAY_TEX_UV] = uvs
	mesh_array[Mesh.ARRAY_TEX_UV2] = depths

	return {
		"should_render": true,
		"mesh_array": mesh_array
	}
