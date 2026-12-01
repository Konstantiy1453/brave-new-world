extends RefCounted
## The settlement's paving (1.12): revision 06's street widths and revision 07's paved roads,
## gutters, footways, kerbs, gravel shoulders and yards (the district handoff's streets06.gd) on
## the live town's streets, in district units with metric widths. Roads are polylines already
## bent (district_plan.gd); each surface is a strip lifted a few centimetres over the ground's own
## triangles and drawn a little toward the camera, so it never sinks into the slope or flickers.

const DistrictIO = preload("res://world/district/district_io.gd")
const DistrictPlan = preload("res://world/district/district_plan.gd")

## Height over the ground of each surface, in metres (streets06.gd lifts).
const LIFT_M: Dictionary = {
	"asphalt": .115,
	"gutter": .126,
	"walk": .145,
	"edge": .171,
	"paint": .137,
	"white": .136,
	"gravel": .080,
	"yard": .110,
	"sand": .090,
}
const COLOURS: Dictionary = {
	"asphalt": ["555859", .22, true],
	"gutter": ["565a59", .20, false],
	"walk": ["626561", .26, false],
	"edge": ["6d706a", .20, false],
	"paint": ["aea990", .07, false],
	"white": ["c3c2ac", .08, false],
	"gravel": ["656450", .32, false],
	"yard": ["79786d", .26, false],
	"sand": ["998b70", .36, false],
}
## A strip is cut into pieces about this long, in metres, so it follows the ground.
const PIECE_M: float = 2.4
## Footways along the through road and the yards' gravel aprons, in metres.
const FOOTWAY_M: float = 2.2
const SHOULDER_M: float = .46
const GUTTER_M: float = .19

const PAVING_SHADER: String = """
shader_type spatial;
render_mode cull_disabled;
uniform vec4 tint : source_color;
uniform float grain = 0.11;
uniform bool road = false;
uniform sampler2D aggregate : filter_linear_mipmap_anisotropic, repeat_enable;
uniform float metres_per_unit = 16.6;
uniform float arterial_lane_m = 3.5;
varying vec2 at;
float hash(vec2 p) { vec3 q = fract(vec3(p.xyx) * 0.1031); q += dot(q, q.yzx + 33.33);
	return fract((q.x + q.y) * q.z); }
float value_noise(vec2 p) { vec2 a = floor(p), f = fract(p); f = f * f * (3.0 - 2.0 * f);
	return mix(mix(hash(a), hash(a + vec2(1, 0)), f.x), mix(hash(a + vec2(0, 1)),
		hash(a + vec2(1, 1)), f.x), f.y); }
void vertex() {
	at = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xz * metres_per_unit;
	// Drawn a little toward the camera, so paving never flickers against the ground below.
	vec4 view = MODELVIEW_MATRIX * vec4(VERTEX, 1.0);
	// Bound the depth bias. Scaling the entire view vector put roads in
	// front of walls at the far zoom (especially at junctions).
	view.xyz *= 1.0 - min(.00038, .012 / max(-view.z, .001));
	POSITION = PROJECTION_MATRIX * view;
}
void fragment() {
	float coarse = value_noise(at * .38) - .5;
	float fine = (value_noise(at * 11.) - .5) * (1.0 - smoothstep(.05, .30, max(fwidth(at.x),
		fwidth(at.y))));
	float middle = value_noise(at * 2.1) - .5;
	float variation = 1.0 + grain * (coarse * .86 + middle * .52 + fine * .54);
	float roughness = .92;
	vec3 finish = tint.rgb;
	if (road) {
		vec2 tile = texture(aggregate, at / 3.2).rg;
		float across = abs(UV.x);
		bool arterial = UV.y >= 2.0 * arterial_lane_m;
		float lane = arterial ? (floor(min(across / arterial_lane_m, 1.0)) + 0.5) * arterial_lane_m : .5 * UV.y;
		float wheel = abs(abs(across - lane) - .72);
		float wheel_wear = (1. - smoothstep(.09,.48,wheel)) * UV2.y;
		float rim = smoothstep(.75,1.,across / max(UV.y,.1)) * UV2.y;
		variation = 1.0 + .76*(tile.r-.49) + .095*coarse + .065*rim - .065*wheel_wear;
		roughness = clamp(.76 + .24*(tile.g-.55) - .06*wheel_wear, .62, .94);
		if (arterial) {
			// Paint shares the asphalt triangles and its relief, even on cross-slopes.
			float aa = max(fwidth(UV.x), .025);
			float centre = 1.0 - smoothstep(.065, .065 + aa, abs(across - .16));
			float divider = 1.0 - smoothstep(.075, .075 + aa, abs(across - arterial_lane_m));
			float shoulder = 1.0 - smoothstep(.07, .07 + aa, abs(across - arterial_lane_m * 2.0));
			float dash = abs(mod(UV2.x, 9.0) - 4.5);
			divider *= 1.0 - smoothstep(1.5, 1.5 + max(fwidth(UV2.x), .05), dash);
			float coverage = UV2.y * min(1.0, .15 / aa);
			finish = mix(finish, vec3(.73, .49, .16), centre * coverage);
			finish = mix(finish, vec3(.69, .71, .67), max(divider, shoulder) * coverage);
		}
	}
	ALBEDO = finish * variation;
	ROUGHNESS = roughness;
	SPECULAR = .24;
}
"""

static var _shader: Shader
static var _materials: Dictionary = {}
static var _aggregate: Texture2D

const JUNCTION_CELL: float = 1.5
const CURB_RADIUS_M: float = 5.5
# Lateral extensions in metres at the left and right edges of the arterial being drawn.
var curb_returns := PackedVector2Array()
var curb_half_m: float
var buffers: Dictionary = {}
var runs: Array = []
var carriageways: Dictionary = {}
var current_run: int = 0
var ground: Callable
var dry: Callable
## Paved footprints drawn, as [polyline (bent, units), half width (units)], for the shoulders'
## mask and for keeping rocks and plants off the paving.
var paved: Array = []
## The paving's outer edges by class for the ground's shoulders (district_ground.gd `fringe`):
## [bent polyline (units), half width to the edge (units), class index].
var edges: Array = []


func _init(height: Callable, on_land: Callable = Callable()) -> void:
	ground = height
	dry = on_land
	for key: String in COLOURS:
		var st := SurfaceTool.new()
		st.begin(Mesh.PRIMITIVE_TRIANGLES)
		buffers[key] = st


## A gate can continue the same centreline as a town road. Paint and pave the widest
## section once; include the narrower local road from the point where the highway ends.
static func coalesce_roads(entries: Array) -> Array:
	var arterials: Array = []
	var result: Array = []
	for entry: Array in entries:
		if entry[1] != "through":
			continue
		var points: PackedVector2Array = entry[0]
		var low: Vector2 = points[0].min(points[-1])
		var high: Vector2 = points[0].max(points[-1])
		var horizontal: bool = is_equal_approx(low.y, high.y)
		for i: int in range(arterials.size() - 1, -1, -1):
			var known: PackedVector2Array = arterials[i]
			var same_line: bool = (is_equal_approx(low.y, known[0].y) and is_equal_approx(known[0].y, known[1].y)
				if horizontal else is_equal_approx(low.x, known[0].x) and is_equal_approx(known[0].x, known[1].x))
			if same_line and low.x <= known[1].x and high.x >= known[0].x and low.y <= known[1].y and high.y >= known[0].y:
				low = low.min(known[0])
				high = high.max(known[1])
				arterials.remove_at(i)
		arterials.append(PackedVector2Array([low, high]))
	for run: PackedVector2Array in arterials:
		result.append([run, "through"])
	for entry: Array in entries:
		if entry[1] == "through":
			continue
		var points: PackedVector2Array = entry[0]
		for i: int in range(points.size() - 1):
			var a: Vector2 = points[i]
			var b: Vector2 = points[i+1]
			var delta: Vector2 = b-a
			if delta.length_squared() < 0.000001:
				continue
			var intervals: Array[Vector2] = [Vector2(0, 1)]
			for run: PackedVector2Array in arterials:
				if absf((run[0]-a).cross(delta)) > .0001 or absf((run[1]-a).cross(delta)) > .0001:
					continue
				var t0: float = (run[0]-a).dot(delta) / delta.length_squared()
				var t1: float = (run[1]-a).dot(delta) / delta.length_squared()
				for j: int in range(intervals.size()-1, -1, -1):
					var t: Vector2 = intervals[j]
					var lo: float = maxf(t.x, minf(t0, t1))
					var hi: float = minf(t.y, maxf(t0, t1))
					if hi <= lo:
						continue
					intervals.remove_at(j)
					if lo - t.x > .0001:
						intervals.append(Vector2(t.x, lo))
					if t.y - hi > .0001:
						intervals.append(Vector2(hi, t.y))
			for t: Vector2 in intervals:
				result.append([PackedVector2Array([a.lerp(b,t.x), a.lerp(b,t.y)]), entry[1]])
	return result


## A street along a bent polyline: "through" (paved, footways, centre line), "lane" or "works"
## (paved, gutters, gravel shoulders), "walk" (a footway) or "yard" (a service yard).
func street(points: PackedVector2Array, kind: String) -> void:
	if points.size() < 2:
		return
	var width_m: float = float(DistrictPlan.ROAD_M.get(kind, DistrictPlan.ROAD_M.lane))
	var path: PackedVector2Array = _resample(points, PIECE_M * DistrictPlan.UNIT)
	var half: float = width_m * .5
	if not dry.is_valid():
		_queue_run(path, points, kind, half)
		return
	var extra: float = FOOTWAY_M if kind == "through" else SHOULDER_M * 2.
	var reach: float = (half + extra) * DistrictPlan.UNIT
	var start: int = 0
	for i: int in range(path.size()):
		var side: Vector2 = _side(path, i) * reach
		var at: Vector2 = path[i]
		if dry.call(at) and dry.call(at + side) and dry.call(at - side):
			continue
		if i - start >= 2:
			var run := path.slice(start, i)
			_queue_run(run, _fringe_path(run), kind, half)
		start = i + 1
	if path.size() - start >= 2:
		var run := path.slice(start)
		_queue_run(run, points if start == 0 else _fringe_path(run), kind, half)


## Coarse centreline for the roadside soil mask when the shore clips a ribbon.
static func _fringe_path(run: PackedVector2Array) -> PackedVector2Array:
	var result := PackedVector2Array()
	for i: int in range(0, run.size()-1, 3):
		result.append(run[i])
	result.append(run[-1])
	return result


## Build a spatial index of the drivable strips before drawing their shoulders. A T junction
## opens only the side where the connecting street actually meets the main road.
func _queue_run(path: PackedVector2Array, points: PackedVector2Array, kind: String, half: float) -> void:
	var owner: int = runs.size()
	runs.append([path, points, kind, half])
	if kind == "walk":
		return
	var radius: float = (half + PIECE_M * .45) * DistrictPlan.UNIT
	for i: int in range(points.size() - 1):
		var a: Vector2 = points[i]
		var b: Vector2 = points[i + 1]
		if a.distance_squared_to(b) < .000001:
			continue
		var search_radius: float = radius + CURB_RADIUS_M * DistrictPlan.UNIT
		var low := Vector2i(((a.min(b) - Vector2.ONE * search_radius) / JUNCTION_CELL).floor())
		var high := Vector2i(((a.max(b) + Vector2.ONE * search_radius) / JUNCTION_CELL).floor())
		var segment: Array = [owner, a, b, (b - a).normalized(), radius * radius, half * DistrictPlan.UNIT]
		for row: int in range(low.y, high.y + 1):
			for column: int in range(low.x, high.x + 1):
				var cell := Vector2i(column, row)
				if not carriageways.has(cell):
					carriageways[cell] = []
				carriageways[cell].append(segment)


## Width of the finished drivable strip under this point. Heading selects a road at junctions.
## Keep the index with the district so new trips use the same clipped runs as the paving.
func driving_half_width(at: Vector2, heading: Vector2 = Vector2.ZERO) -> float:
	var width: float = 0.0
	var closest: float = INF
	for segment: Array in carriageways.get(Vector2i((at / JUNCTION_CELL).floor()), []):
		if heading != Vector2.ZERO and absf(heading.dot(segment[3])) < 0.82:
			continue
		var foot: Vector2 = Geometry2D.get_closest_point_to_segment(at, segment[1], segment[2])
		var half: float = segment[5]
		var distance: float = at.distance_squared_to(foot)
		if distance > half * half:
			continue
		if heading == Vector2.ZERO:
			width = maxf(width, half)
		elif distance < closest + .000004:
			width = maxf(width, half) if absf(closest-distance) <= .000004 else half
			closest = minf(closest, distance)
	return width


## A delivery stop on a narrow street needs room for the rear axle to swing around.
## Widen the paving to each side of the access, tapering the turnout into the existing lane.
func turning_apron(at: Vector2, heading: Vector2) -> void:
	var nearest: float = INF
	var along := Vector2.ZERO
	var half: float = 0.0
	for segment: Array in carriageways.get(Vector2i((at / JUNCTION_CELL).floor()), []):
		if not heading.is_zero_approx() and absf(heading.dot(segment[3])) < .82:
			continue
		var foot: Vector2 = Geometry2D.get_closest_point_to_segment(at, segment[1], segment[2])
		var distance: float = at.distance_squared_to(foot)
		if distance < nearest:
			nearest = distance
			along = segment[3]
			half = segment[5]
	if nearest > .01 or half >= 6.0 * DistrictPlan.UNIT:
		return
	var side := Vector2(-along.y, along.x)
	var unit: float = DistrictPlan.UNIT
	var rows := PackedVector2Array()
	for i: int in range(-8, 9):
		var metres: float = 2.0 * i
		var width: float = lerpf(6.55, half / unit, smoothstep(11.0, 16.0, absf(metres)))
		var centre: Vector2 = at + along * metres * unit
		var left: Vector2 = centre - side * width * unit
		var right: Vector2 = centre + side * width * unit
		for j: int in range(5):
			var sample: Vector2 = left.lerp(right, .25*j)
			if dry.is_valid() and not dry.call(sample):
				return
			rows.append(sample)
	var st: SurfaceTool = buffers.asphalt
	# Below the existing lane and above the terrain. The traffic contact mesh includes both.
	var lift: float = .082 * unit
	for i: int in range(16):
		for j: int in range(4):
			var idx: int = 5*i+j
			for k: int in [idx, idx+5, idx+1, idx+1, idx+5, idx+6]:
				st.set_normal(Vector3.UP)
				st.set_uv(Vector2((j - 2.0)*2.5, 3.0))
				st.set_uv2(Vector2.ZERO)
				st.add_vertex(_surface(rows[k], lift))
	var footprint := PackedVector2Array([at - along * 11.0 * unit, at + along * 11.0 * unit])
	paved.append([footprint, 6.55 * unit])
	edges.append([footprint, 6.55 * unit, 1])


## Two strips meeting at their ends leave an open wedge outside an elbow. Give the
## junction a continuous paved cap for the swept wheels of a turning bus or lorry.
func close_bends() -> void:
	var seen: Dictionary = {}
	for run: Array in runs:
		if run[2] not in ["lane", "works", "loading"]:
			continue
		var path: PackedVector2Array = run[0]
		# The coast can bend a single service road around a headland between
		# junctions. Leave room for a long vehicle's axles on the inside of that bend.
		var centres: PackedVector2Array = run[1]
		for i: int in range(1, centres.size() - 1):
			var incoming: Vector2 = centres[i - 1].direction_to(centres[i])
			var outgoing: Vector2 = centres[i].direction_to(centres[i + 1])
			var turn: float = absf(incoming.angle_to(outgoing))
			if turn > deg_to_rad(20.0):
				var sweep_m: float = 3.3 * sin(turn * .5)
				_round_cap(centres[i], (float(run[3]) + sweep_m) * DistrictPlan.UNIT)
		for at: Vector2 in [path[0], path[-1]]:
			if seen.has(at):
				continue
			seen[at] = true
			var heading := Vector2.ZERO
			var corner: bool = false
			var half: float = 0.0
			for segment: Array in carriageways.get(Vector2i((at / JUNCTION_CELL).floor()), []):
				var foot: Vector2 = Geometry2D.get_closest_point_to_segment(at, segment[1], segment[2])
				if at.distance_squared_to(foot) > .0004:
					continue
				half = maxf(half, segment[5])
				if heading.is_zero_approx():
					heading = segment[3]
				elif absf(heading.dot(segment[3])) < .74:
					corner = true
			if corner and half < 6.0 * DistrictPlan.UNIT:
				# Reserve a 6.8 m wheel-sweep radius for the longest district bus.
				_round_cap(at, maxf(6.8 * DistrictPlan.UNIT, half + 3.0 * DistrictPlan.UNIT))


func _round_cap(at: Vector2, radius: float) -> void:
	var ring := PackedVector2Array()
	for i: int in range(20):
		var direction: Vector2 = Vector2.from_angle(TAU * i / 20.0)
		var p: Vector2 = at + radius * direction
		if dry.is_valid() and (not dry.call(p) or not dry.call(at.lerp(p,.5))):
			return
		ring.append(p)
	var lift: float = .082 * DistrictPlan.UNIT
	var st: SurfaceTool = buffers.asphalt
	for i: int in range(ring.size()):
		var a: Vector2 = ring[i]
		var b: Vector2 = ring[(i+1) % ring.size()]
		for p: Vector2 in [at, at.lerp(a,.5), at.lerp(b,.5), at.lerp(a,.5), a, b, at.lerp(a,.5), b, at.lerp(b,.5)]:
			st.set_normal(Vector3.UP)
			st.set_uv(Vector2(0, 3))
			st.set_uv2(Vector2.ZERO)
			st.add_vertex(_surface(p, lift))
	var middle := PackedVector2Array([at, at+Vector2(.001,0)])
	paved.append([middle,radius])
	edges.append([middle,radius,1])


func _crossing(at: Vector2, heading: Vector2) -> bool:
	var cell := Vector2i((at / JUNCTION_CELL).floor())
	for segment: Array in carriageways.get(cell, []):
		if int(segment[0]) == current_run or absf(heading.dot(segment[3])) > .94:
			continue
		var near: Vector2 = Geometry2D.get_closest_point_to_segment(at, segment[1], segment[2])
		if at.distance_squared_to(near) <= float(segment[4]):
			return true
	return false


## The circular inside kerb is tangent to both arms of the junction. Check the road
## beyond each verge separately, so the closed side of a T keeps its straight footway.
func curb_return_m(at: Vector2, outward: Vector2, half_m: float) -> float:
	var radius_m: float = minf(CURB_RADIUS_M, half_m)
	var probe: Vector2 = at + outward * ((half_m + radius_m) * DistrictPlan.UNIT)
	var gap_m: float = radius_m
	for segment: Array in carriageways.get(Vector2i((probe / JUNCTION_CELL).floor()), []):
		if absf(outward.dot(segment[3])) < 0.72 or float(segment[5]) > half_m * DistrictPlan.UNIT + .001:
			continue
		var foot: Vector2 = Geometry2D.get_closest_point_to_segment(probe, segment[1], segment[2])
		if (foot - at).dot(outward) <= half_m * DistrictPlan.UNIT:
			continue
		var edge: float = (probe.distance_to(foot) - float(segment[5])) * DistrictPlan.METRES_PER_UNIT
		gap_m = minf(gap_m, maxf(edge, 0.0))
	var d: float = radius_m - gap_m
	var extension: float = radius_m - sqrt(maxf(0.0, radius_m * radius_m - d * d))
	if extension > 0.0 and dry.is_valid():
		for extra: float in [0.0, FOOTWAY_M]:
			if not dry.call(at + outward * ((half_m + extension + extra) * DistrictPlan.UNIT)):
				return 0.0
	return extension


func _curb_pair(path: PackedVector2Array, i: int, half: float) -> Vector2:
	var side: Vector2 = _side(path, i)
	return Vector2(curb_return_m(path[i], -side, half), curb_return_m(path[i], side, half))


func _pave(path: PackedVector2Array, points: PackedVector2Array, kind: String, half: float) -> void:
	curb_returns.clear()
	curb_half_m = half
	if kind in ["through", "lane", "works", "loading"]:
		var refined := PackedVector2Array([path[0]])
		var previous: Vector2 = _curb_pair(path, 0, half)
		for i: int in range(1, path.size()):
			var next: Vector2 = _curb_pair(path, i, half)
			if previous != Vector2.ZERO or next != Vector2.ZERO:
				refined.append(path[i - 1].lerp(path[i], 0.3333))
				refined.append(path[i - 1].lerp(path[i], 0.6667))
			refined.append(path[i])
			previous = next
		path = refined
		for i: int in range(path.size()):
			curb_returns.append(_curb_pair(path, i, half))
		# The same curved sidewalk edges exclude trees and rocks at the corner.
		var shoulder: float = FOOTWAY_M if kind == "through" else SHOULDER_M
		for flank: int in range(2):
			var verge := PackedVector2Array()
			for i: int in range(path.size()):
				var extension: float = curb_returns[i][flank]
				if extension > 0.01:
					var outward: Vector2 = _side(path, i) * (-1.0 if flank == 0 else 1.0)
					verge.append(path[i] + outward * ((half + extension) * DistrictPlan.UNIT))
				elif not verge.is_empty():
					edges.append([verge, shoulder * DistrictPlan.UNIT, 2])
					verge = PackedVector2Array()
			if not verge.is_empty():
				edges.append([verge, shoulder * DistrictPlan.UNIT, 2])
	match kind:
		"walk":
			_ribbon(path, "walk", -half, half)
			paved.append([path, half * DistrictPlan.UNIT])
			edges.append([points, half * DistrictPlan.UNIT, 2])
		"yard":
			_ribbon(path, "yard", -half, half)
			_ribbon(path, "gravel", half, half + SHOULDER_M * 2.0)
			_ribbon(path, "gravel", -half - SHOULDER_M * 2.0, -half)
			paved.append([path, half * DistrictPlan.UNIT])
			edges.append([points, (half + SHOULDER_M * 2.0) * DistrictPlan.UNIT, 1])
		_:
			# Sampling each lane separately seats the whole cross section against a sloped intersection.
			var bands: int = ceili(half * 2.0 / DistrictPlan.ARTERIAL_LANE_M)
			for band: int in range(bands):
				var left: float = lerpf(-half, half, float(band) / bands)
				var right: float = lerpf(-half, half, float(band + 1) / bands)
				_ribbon(path, "asphalt", left, right, half)
			_ribbon(path, "gutter", -half, -half + GUTTER_M)
			_ribbon(path, "gutter", half - GUTTER_M, half)
			if kind == "through":
				_ribbon(path, "walk", half, half + FOOTWAY_M)
				_ribbon(path, "walk", -half - FOOTWAY_M, -half)
				_ribbon(path, "edge", half, half + .18)
				_ribbon(path, "edge", -half - .18, -half)
				paved.append([path, (half + FOOTWAY_M) * DistrictPlan.UNIT])
				edges.append([points, (half + .18) * DistrictPlan.UNIT, 0])
				edges.append([points, (half + FOOTWAY_M) * DistrictPlan.UNIT, 2])
			else:
				_ribbon(path, "gravel", half - .03, half + SHOULDER_M)
				_ribbon(path, "gravel", -half - SHOULDER_M, -half + .03)
				paved.append([path, (half + SHOULDER_M) * DistrictPlan.UNIT])
				edges.append([points, (half + SHOULDER_M) * DistrictPlan.UNIT, 0])


## The meshes, one per surface that has any strip, under `parent`.
func commit(parent: Node3D) -> void:
	for index: int in range(runs.size()):
		current_run = index
		var run: Array = runs[index]
		_pave(run[0], run[1], run[2], run[3])
	runs.clear()
	for key: String in buffers:
		var st: SurfaceTool = buffers[key]
		var mesh: ArrayMesh = st.commit()
		if mesh == null or mesh.get_surface_count() == 0:
			continue
		var node := MeshInstance3D.new()
		node.name = "Paving_" + key
		node.mesh = mesh
		node.material_override = material(key)
		node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		parent.add_child(node)


## Distance in units from a ground point to the nearest paving edge (negative inside).
func clearance(at: Vector2) -> float:
	var best: float = INF
	for entry: Array in paved:
		var path: PackedVector2Array = entry[0]
		var half: float = float(entry[1])
		for index: int in range(path.size() - 1):
			var near: Vector2 = Geometry2D.get_closest_point_to_segment(
				at, path[index], path[index + 1]
			)
			best = minf(best, at.distance_to(near) - half)
	return best


static func material(key: String) -> ShaderMaterial:
	if _materials.has(key):
		return _materials[key]
	if _shader == null:
		_shader = Shader.new()
		_shader.code = PAVING_SHADER
	var spec: Array = COLOURS.get(key, COLOURS.walk)
	var m := ShaderMaterial.new()
	m.shader = _shader
	m.set_shader_parameter("tint", Color(str(spec[0])))
	m.set_shader_parameter("grain", float(spec[1]))
	m.set_shader_parameter("road", bool(spec[2]))
	if _aggregate == null:
		_aggregate = DistrictIO.texture("res://assets/district/streets/road_aggregate.png")
	m.set_shader_parameter("aggregate", _aggregate)
	_materials[key] = m
	m.set_shader_parameter("metres_per_unit", DistrictPlan.METRES_PER_UNIT)
	return m


## A strip from `left` to `right` metres across the path, as the reference's `_strip`: UV.x the
## distance across in metres, UV.y half the strip's width in metres.
func _ribbon(path: PackedVector2Array, key: String, left: float, right: float, carriage_half: float = 0.0) -> void:
	var st: SurfaceTool = buffers[key]
	var lift: float = float(LIFT_M.get(key, .12)) * DistrictPlan.UNIT
	var lo: float = minf(left, right)
	var hi: float = maxf(left, right)
	var half_span: float = maxf(carriage_half, .5 * (hi - lo))
	var distance_m: float = 0.0
	for index: int in range(path.size() - 1):
		var a: Vector2 = path[index]
		var b: Vector2 = path[index + 1]
		var side_a: Vector2 = _side(path, index)
		var side_b: Vector2 = _side(path, index + 1)
		var range_a := Vector2(lo, hi)
		var range_b := Vector2(lo, hi)
		if not curb_returns.is_empty():
			range_a = _flared_edges(range_a, curb_returns[index])
			range_b = _flared_edges(range_b, curb_returns[index + 1])
		var al: Vector2 = a + side_a * (range_a.x * DistrictPlan.UNIT)
		var ar: Vector2 = a + side_a * (range_a.y * DistrictPlan.UNIT)
		var bl: Vector2 = b + side_b * (range_b.x * DistrictPlan.UNIT)
		var br: Vector2 = b + side_b * (range_b.y * DistrictPlan.UNIT)
		var heading: Vector2 = a.direction_to(b)
		if key != "asphalt" and _crossing((al + ar + bl + br) * .25, heading):
			_clip_verge(st, PackedVector2Array([al, bl, br, ar]), heading, lift)
			continue
		var points: Array[Vector3] = [_surface(al, lift), _surface(bl, lift), _surface(ar, lift)]
		points.append_array([points[2], points[1], _surface(br, lift)])
		var next_m: float = distance_m + a.distance_to(b) * DistrictPlan.METRES_PER_UNIT
		var mark: float = 0.0 if _crossing((a + b) * .5, heading) else 1.0
		if not curb_returns.is_empty() and curb_returns[index].length_squared() > .04:
			mark = 0.0
		var across: Array[float] = [range_a.x, range_b.x, range_a.y, range_a.y, range_b.x, range_b.y]
		for corner: int in range(6):
			st.set_normal(Vector3.UP)
			st.set_uv(Vector2(float(across[corner]), half_span))
			st.set_uv2(Vector2(next_m if corner in [1, 4, 5] else distance_m, mark))
			st.add_vertex(points[corner])
		distance_m = next_m


## Clip the end of the sidewalk to the entering carriageway. Dropping whole quads
## leaves triangular patches of earth visible at the tangent to the rounded kerb.
func _clip_verge(st: SurfaceTool, quad: PackedVector2Array, heading: Vector2, lift: float) -> void:
	var polygon := PackedVector2Array()
	var margins := PackedFloat32Array()
	for at: Vector2 in quad:
		var margin: float = PIECE_M * DistrictPlan.UNIT
		for segment: Array in carriageways.get(Vector2i((at / JUNCTION_CELL).floor()), []):
			if int(segment[0]) == current_run or absf(heading.dot(segment[3])) > .94:
				continue
			var foot: Vector2 = Geometry2D.get_closest_point_to_segment(at, segment[1], segment[2])
			margin = minf(margin, at.distance_to(foot) - float(segment[5]))
		margins.append(margin)
	for i: int in range(4):
		var j: int = (i + 1) % 4
		if margins[i] >= 0.0:
			polygon.append(quad[i])
		if (margins[i] > 0.0) != (margins[j] > 0.0):
			polygon.append(quad[i].lerp(quad[j], margins[i] / (margins[i] - margins[j])))
	for i: int in range(1, polygon.size() - 1):
		for at: Vector2 in [polygon[0], polygon[i], polygon[i + 1]]:
			st.set_normal(Vector3.UP)
			st.set_uv(Vector2.ZERO)
			st.set_uv2(Vector2.ZERO)
			st.add_vertex(_surface(at, lift))


func _flared_edges(lateral: Vector2, extensions: Vector2) -> Vector2:
	# The interior lane boundaries stay at their normal offsets. Only the outside
	# asphalt band, gutter, kerb and footway follow the curved verge.
	var limit: float = curb_half_m - GUTTER_M - .001
	for i: int in range(2):
		if lateral[i] <= -limit:
			lateral[i] -= extensions.x
		elif lateral[i] >= limit:
			lateral[i] += extensions.y
	return lateral


func _surface(at: Vector2, lift: float) -> Vector3:
	return Vector3(at.x, float(ground.call(at.x, at.y)) + lift, at.y)


static func _side(path: PackedVector2Array, index: int) -> Vector2:
	var before: Vector2 = path[maxi(index - 1, 0)]
	var after: Vector2 = path[mini(index + 1, path.size() - 1)]
	var heading: Vector2 = (after - before).normalized()
	return Vector2(-heading.y, heading.x)


static func _resample(points: PackedVector2Array, step: float) -> PackedVector2Array:
	var out := PackedVector2Array()
	for index: int in range(points.size() - 1):
		var a: Vector2 = points[index]
		var b: Vector2 = points[index + 1]
		var pieces: int = maxi(1, ceili(a.distance_to(b) / step))
		for piece: int in range(pieces):
			out.append(a.lerp(b, float(piece) / pieces))
	out.append(points[points.size() - 1])
	return out
