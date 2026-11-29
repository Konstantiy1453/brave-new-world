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
	if (road) {
		vec2 tile = texture(aggregate, at / 3.2).rg;
		float across = abs(UV.x);
		float lane = .52 * UV.y;
		float wheel = abs(abs(across - lane) - .72);
		float wheel_wear = 1. - smoothstep(.09,.48,wheel);
		float rim = smoothstep(.75,1.,across / max(UV.y,.1));
		variation = 1.0 + .76*(tile.r-.49) + .095*coarse + .065*rim - .065*wheel_wear;
		roughness = clamp(.76 + .24*(tile.g-.55) - .06*wheel_wear, .62, .94);
	}
	ALBEDO = tint.rgb * variation;
	ROUGHNESS = roughness;
	SPECULAR = .24;
}
"""

static var _shader: Shader
static var _materials: Dictionary = {}
static var _aggregate: Texture2D

const JUNCTION_CELL: float = 1.5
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
		var low := Vector2i(((a.min(b) - Vector2.ONE * radius) / JUNCTION_CELL).floor())
		var high := Vector2i(((a.max(b) + Vector2.ONE * radius) / JUNCTION_CELL).floor())
		var segment: Array = [owner, a, b, (b - a).normalized(), radius * radius]
		for row: int in range(low.y, high.y + 1):
			for column: int in range(low.x, high.x + 1):
				var cell := Vector2i(column, row)
				if not carriageways.has(cell):
					carriageways[cell] = []
				carriageways[cell].append(segment)


func _crossing(at: Vector2, heading: Vector2) -> bool:
	var cell := Vector2i((at / JUNCTION_CELL).floor())
	for segment: Array in carriageways.get(cell, []):
		if int(segment[0]) == current_run or absf(heading.dot(segment[3])) > .94:
			continue
		var near: Vector2 = Geometry2D.get_closest_point_to_segment(at, segment[1], segment[2])
		if at.distance_squared_to(near) <= float(segment[4]):
			return true
	return false


func _pave(path: PackedVector2Array, points: PackedVector2Array, kind: String, half: float) -> void:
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
			_ribbon(path, "asphalt", -half, half)
			_ribbon(path, "gutter", -half, -half + GUTTER_M)
			_ribbon(path, "gutter", half - GUTTER_M, half)
			if kind == "through":
				_ribbon(path, "walk", half, half + FOOTWAY_M)
				_ribbon(path, "walk", -half - FOOTWAY_M, -half)
				_ribbon(path, "edge", half, half + .18)
				_ribbon(path, "edge", -half - .18, -half)
				_centre_line(path)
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
	carriageways.clear()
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
func _ribbon(path: PackedVector2Array, key: String, left: float, right: float) -> void:
	var st: SurfaceTool = buffers[key]
	var lift: float = float(LIFT_M.get(key, .12)) * DistrictPlan.UNIT
	var lo: float = minf(left, right)
	var hi: float = maxf(left, right)
	var half_span: float = .5 * (hi - lo)
	for index: int in range(path.size() - 1):
		var a: Vector2 = path[index]
		var b: Vector2 = path[index + 1]
		var side_a: Vector2 = _side(path, index)
		var side_b: Vector2 = _side(path, index + 1)
		if key != "asphalt":
			var centre: Vector2 = (a + b) * .5 + (side_a + side_b) * (.25 * (lo + hi) * DistrictPlan.UNIT)
			if _crossing(centre, (b - a).normalized()):
				continue
		var al: Vector3 = _surface(a + side_a * lo * DistrictPlan.UNIT, lift)
		var ar: Vector3 = _surface(a + side_a * hi * DistrictPlan.UNIT, lift)
		var bl: Vector3 = _surface(b + side_b * lo * DistrictPlan.UNIT, lift)
		var br: Vector3 = _surface(b + side_b * hi * DistrictPlan.UNIT, lift)
		var points: Array = [al, bl, ar, ar, bl, br]
		var across: Array = [lo, lo, hi, hi, lo, hi]
		for corner: int in range(6):
			st.set_normal(Vector3.UP)
			st.set_uv(Vector2(float(across[corner]), half_span))
			st.add_vertex(points[corner])


## Dashes down the middle of the through road (streets06.gd: 3.25 m in every 8.8 m).
func _centre_line(path: PackedVector2Array) -> void:
	var st: SurfaceTool = buffers.paint
	var lift: float = float(LIFT_M.paint) * DistrictPlan.UNIT
	var travelled: float = 0.0
	for index: int in range(path.size() - 1):
		var a: Vector2 = path[index]
		var b: Vector2 = path[index + 1]
		var step: float = a.distance_to(b) * DistrictPlan.METRES_PER_UNIT
		var middle: float = travelled + step * .5
		travelled += step
		if fmod(middle, 8.8) >= 3.25 or _crossing((a + b) * .5, (b - a).normalized()):
			continue
		var side_a: Vector2 = _side(path, index)
		var side_b: Vector2 = _side(path, index + 1)
		var w: float = .072 * DistrictPlan.UNIT
		var al: Vector3 = _surface(a - side_a * w, lift)
		var ar: Vector3 = _surface(a + side_a * w, lift)
		var bl: Vector3 = _surface(b - side_b * w, lift)
		var br: Vector3 = _surface(b + side_b * w, lift)
		for corner: Vector3 in [al, bl, ar, ar, bl, br]:
			st.set_normal(Vector3.UP)
			st.set_uv(Vector2(0.0, .072))
			st.add_vertex(corner)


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
