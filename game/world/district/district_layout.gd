extends RefCounted
## The district's parcel survey, in display units. Saved plot indexes continue to identify
## resources and buildings; this layout provides their surveyed positions and the local shoreline.

const Plan = preload("res://world/district/district_plan.gd")
## Buildings retain their metric footprints. Widen the clear space on a standard
## row of smelters, then use the same square survey grid for mixed neighbourhoods.
const PREVIOUS_PITCH: float = 6.55
const CLEAR_SPACE_FACTOR: float = 1.4
const REFERENCE_WIDTH: float = Plan.REVIEWED_M["smelter"].x * Plan.DISTRICT_SCALE * Plan.UNIT
const PARCEL_PITCH: float = REFERENCE_WIDTH + (PREVIOUS_PITCH - REFERENCE_WIDTH) * CLEAR_SPACE_FACTOR
const SAVED_PITCH: float = 6.0
const PREVIOUS_HALF_FIELD := Vector2(69.0, 59.0)
const FIELD_SCALE: float = 1.5
const FIELD_HALF: Vector2 = PREVIOUS_HALF_FIELD * FIELD_SCALE
## Largest reviewed footprint's circumscribed radius, bend, lot offset and a dry verge.
const DRY_RADIUS: float = 6.0
const MODEL_SHORE_SLOPE: float = 0.17


static func shore_depth(at: Vector2, shore: Dictionary) -> float:
	var out: Vector2 = shore.out
	var t: float = at.dot(out.orthogonal())
	var p: Vector2 = shore.phase
	var bends: float = 5.1 * sin(t * 0.063 + p.x) + 2.05 * sin(t * 0.151 + p.y)
	bends += 0.70 * sin(t * 0.293 + p.x - p.y)
	return float(shore.reach) + bends - at.dot(out)


static func shore_height(at: Vector2, shore: Dictionary, sea: float, natural: float) -> float:
	var depth: float = shore_depth(at, shore)
	var bank: float = sea + depth * MODEL_SHORE_SLOPE
	if depth < 0.0:
		return maxf(sea - 5.0, bank)
	var dry: float = maxf(sea + 1.0, natural)
	return lerpf(bank, dry, smoothstep(3.0, 14.0, depth))


## Keep both the main street and the branch serving an outer lot inland. The margin covers
## the bent centreline, the road edge, and the space between coastal-profile samples.
static func _dry_approach(at: Vector2, shore: Dictionary, lakes: Array) -> bool:
	if shore.is_empty() and lakes.is_empty():
		return true
	var lane_z: float = Plan.access(at, PARCEL_PITCH * .5).lane
	var turn := Vector2(0.0, lane_z)
	var path := PackedVector2Array([Vector2.ZERO, turn, Vector2(at.x, lane_z), at])
	for i: int in range(1, path.size()):
		if path[i - 1].is_equal_approx(path[i]):
			continue
		for lake: Dictionary in lakes:
			var nearest: Vector2 = Geometry2D.get_closest_point_to_segment(lake.center, path[i - 1], path[i])
			if nearest.distance_to(lake.center) < float(lake.radius) + 2.8:
				return false
		if shore.is_empty():
			continue
		var steps: int = maxi(1, ceili(path[i - 1].distance_to(path[i]) / 2.0))
		for j: int in range(steps):
			if shore_depth(path[i - 1].lerp(path[i], float(j) / steps), shore) < 4.5:
				return false
	return true


static func survey(plots: Array, shore: Dictionary, lakes: Array, half: Vector2, reserve: int) -> Dictionary:
	var candidates: Array[Vector2] = []
	var nx: int = floori((half.x - DRY_RADIUS - 1.0) / PARCEL_PITCH)
	var nz: int = floori((half.y - DRY_RADIUS - 1.0) / PARCEL_PITCH)
	for row: int in range(-nz, nz + 1):
		for col: int in range(-nx, nx + 1):
			if col == 0:
				continue
			var at := Vector2(col, row) * PARCEL_PITCH
			if not shore.is_empty():
				# shore_depth measures along the outward normal. Its largest tangent slope is 0.84.
				if shore_depth(at, shore) < DRY_RADIUS * 1.32:
					continue
			var clear: bool = true
			for lake: Dictionary in lakes:
				if at.distance_to(lake.center) < float(lake.radius) + DRY_RADIUS:
					clear = false
					break
			if clear:
				candidates.append(at)
	candidates.sort_custom(func(a: Vector2, b: Vector2) -> bool:
		return a.length_squared() < b.length_squared() if a.length_squared() != b.length_squared() else a < b
	)
	var slots: Array[Vector2] = []
	slots.resize(plots.size())
	var remaining: Array[int] = []
	var edge_plots: Array[int] = []
	for index: int in range(plots.size()):
		var p: Dictionary = plots[index]
		if p.get("district_edge", false):
			edge_plots.append(index)
			continue
		var desired := Vector2(float(p.x), float(p.z)) * (PARCEL_PITCH / SAVED_PITCH)
		var exact: int = candidates.find(desired.snapped(Vector2.ONE * PARCEL_PITCH))
		if exact >= 0:
			slots[index] = candidates[exact]
			candidates.remove_at(exact)
		else:
			remaining.append(index)
	for index: int in remaining:
		var p: Dictionary = plots[index]
		var desired := Vector2(float(p.x), float(p.z)) * (PARCEL_PITCH / SAVED_PITCH)
		var best: int = -1
		var nearest: float = INF
		for i: int in range(candidates.size()):
			var gap: float = candidates[i].distance_squared_to(desired)
			if gap < nearest:
				nearest = gap
				best = i
		if best < 0:
			# The region builder expands the field and repeats the survey for large old colonies.
			return {}
		slots[index] = candidates[best]
		candidates.remove_at(best)
	if candidates.size() < reserve + 1 + edge_plots.size():
		return {}
	var camp: Vector2 = candidates.pop_front()
	var surveyed := {"plots": slots, "camp": camp, "spares": candidates, "shore": shore, "half": half}
	if edge_plots.is_empty():
		return surveyed
	# Allocate the old camp and unplotted facilities first. A new plot should never move either.
	var outer: Array[Vector2] = []
	var detours: Array[Vector2] = []
	for i: int in range(reserve, candidates.size()):
		var at: Vector2 = candidates[i]
		if absf(at.x) <= PREVIOUS_HALF_FIELD.x and absf(at.y) <= PREVIOUS_HALF_FIELD.y:
			continue
		if _dry_approach(at, shore, lakes):
			outer.append(at)
		else:
			detours.append(at)
	if outer.size() + detours.size() < edge_plots.size():
		return {}
	var chosen: Array[Vector2] = []
	for index: int in edge_plots:
		# An old site can have water at its central crossroads. Keep its outer dry plots
		# available even if every direct approach needs the town's shore-following road.
		if outer.is_empty():
			outer = detours
		var p: Dictionary = plots[index]
		var desired := Vector2(float(p.x), float(p.z)) * (PARCEL_PITCH / SAVED_PITCH)
		var best: Vector2 = outer[0]
		var best_score: float = INF
		for at: Vector2 in outer:
			var score: float = at.distance_squared_to(desired)
			# If a coast takes one side of the field, distribute its lots along the dry sides.
			for used: Vector2 in chosen:
				if at.distance_squared_to(used) < 9.0 * PARCEL_PITCH * PARCEL_PITCH:
					score += half.length_squared() * 8.0
			if score < best_score:
				best_score = score
				best = at
		slots[index] = best
		chosen.append(best)
		outer.erase(best)
		candidates.erase(best)
	return surveyed
