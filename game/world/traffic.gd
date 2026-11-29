extends Node3D
## Vehicles on a settlement's service roads. Cosmetic: they read where the roads and buildings are
## and never touch the simulation. Every trip runs building -> main street -> building, or out to
## a route gate, keeping to the right, then waits a moment and picks the next errand.
## Meshes come from the map (`vehicle_meshes`), so modelled vehicles can replace the procedural
## ones without touching this file.

const DrivingLanes = preload("res://world/district/driving_lanes.gd")

const SPEED: float = 2.2
const KEEP_RIGHT: float = 0.17
const TrafficSurface = preload("res://world/traffic_surface.gd")
const WAIT_SECONDS: Vector2 = Vector2(1.2, 4.0)
const MAX_VEHICLES: int = 14

## Mesh per vehicle kind: "truck", "van", "bus".
var vehicle_meshes: Dictionary = {}
## A generated town's vehicles (1.12): a node per kind, front to +z, at its metric size; when set
## it is used before `vehicle_meshes`.
var vehicle_factory: Callable
## A generated town bends its plot grid (district_plan.gd `warp`): trips run on the grid and
## vehicles are drawn where the bent streets are.
var warp: Callable
## Width query on the finished, dry road strips of a metric district.
var paving_width: Callable
var keep_right: float = KEEP_RIGHT
var speed: float = SPEED
## Road height at a ground point, bridges included.
var surface_height: Callable
var street_x: float = 0.0
## [{"end": Vector2, "via": Vector2 (optional), "approach": PackedVector2Array (optional: the
## corners of an outlying stop's road in to its lane or the main street), "z": float, "kind": String,
## "active": bool}]
var stops: Array = []
## [{"end": Vector2, "junction": Vector2 (optional)}] route gates at the edge of the region.
var gates: Array = []
## The ore run (consignments.gd): {"from", "to"} stop indices, the mine and the cargo station. A
## truck of its own carries the ore between them while the town sells ore; empty otherwise.
var ore_run: Dictionary = {}
## The newcomers' run: {"from", "to"} stop indices, the landing pads and the newest lived-in home.
var arrival_run: Dictionary = {}
var running: bool = true
var rate: float = 1.0
var pavement := TrafficSurface.new()
var _wheel_spans: Dictionary = {}
var _shadows: MultiMesh
var _vehicles: Array = []
var _rng := RandomNumberGenerator.new()


func setup(seed_value: int, count: int) -> void:
	_rng.seed = seed_value
	for child: Node in get_children():
		child.queue_free()
	_vehicles.clear()
	_shadows = null
	_wheel_spans.clear()
	if stops.is_empty() or vehicle_meshes.is_empty():
		return
	for index: int in range(mini(count, MAX_VEHICLES)):
		var kind: String = _pick_kind(index)
		var body: Node3D = _body(kind)
		add_child(body)
		var vehicle: Dictionary = {
			"node": body,
			"kind": kind,
			"path": PackedVector2Array(),
			"lengths": PackedFloat32Array(),
			"at": 0.0,
			"wait": _rng.randf_range(0.0, WAIT_SECONDS.y),
			"stop": _rng.randi_range(0, stops.size() - 1),
			"outer": index % 2 == 0,
		}
		_vehicles.append(vehicle)
		_next_trip(vehicle)
		# Spread them out along their first trip.
		vehicle.at = _rng.randf() * float(vehicle.lengths[vehicle.lengths.size() - 1])
		_place(vehicle)
	if not ore_run.is_empty():
		_add_ore_truck()
	if not arrival_run.is_empty():
		_add_shuttle("bus", "ArrivalBus", arrival_run)
	_build_contact_shadows()


## One soft patch per chassis, batched for the district. A contact shadow remains visible
## under diffuse evening light, when a small tyre cannot resolve in the main shadow map.
func _build_contact_shadows() -> void:
	var material := ShaderMaterial.new()
	material.shader = preload("res://world/district/vehicle_contact.gdshader")
	var plane := PlaneMesh.new()
	plane.size = Vector2.ONE
	plane.material = material
	_shadows = MultiMesh.new()
	_shadows.transform_format = MultiMesh.TRANSFORM_3D
	_shadows.mesh = plane
	_shadows.instance_count = _vehicles.size()
	var node := MultiMeshInstance3D.new()
	node.name = "ContactShadows"
	node.multimesh = _shadows
	node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(node)
	for i: int in range(_vehicles.size()):
		_vehicles[i]["shadow_slot"] = i
		_place_shadow(_vehicles[i])


func _place_shadow(vehicle: Dictionary) -> void:
	var car: Node3D = vehicle.node
	var span: Rect2 = car.get_meta("wheel_span")
	var size := Vector3(span.size.x * 1.66, 1.0, span.size.y * 1.50)
	var centre: Vector2 = span.get_center()
	var contact: Transform3D = car.transform.translated_local(Vector3(centre.x, .0015, centre.y))
	contact.basis = contact.basis.scaled_local(size)
	_shadows.set_instance_transform(int(vehicle.shadow_slot), contact)


## A vehicle that runs one fixed route back and forth: `run` {"from", "to"} stop indices.
func _add_shuttle(kind: String, name_text: String, run: Dictionary) -> void:
	var body: Node3D = _body(kind)
	body.name = name_text
	add_child(body)
	var vehicle: Dictionary = {
		"node": body,
		"kind": "run",
		"run": run,
		"path": PackedVector2Array(),
		"lengths": PackedFloat32Array(),
		"at": 0.0,
		"wait": 0.0,
		"stop": int(run.from),
	}
	_vehicles.append(vehicle)
	_next_trip(vehicle)
	_place(vehicle)


## The ore truck: out from the mine to the cargo station, back empty, and again.
func _add_ore_truck() -> void:
	var body: Node3D = _body("truck")
	body.name = "OreTruck"
	add_child(body)
	var vehicle: Dictionary = {
		"node": body,
		"kind": "ore",
		"path": PackedVector2Array(),
		"lengths": PackedFloat32Array(),
		"at": 0.0,
		"wait": 0.0,
		"stop": int(ore_run.from),
	}
	_vehicles.append(vehicle)
	_next_trip(vehicle)
	_place(vehicle)


## A vehicle's node: the town's own model of the kind, else its mesh.
func _body(kind: String) -> Node3D:
	var body: Node3D
	if vehicle_factory.is_valid():
		body = vehicle_factory.call(kind)
	if body == null:
		var fallback := MeshInstance3D.new()
		fallback.mesh = vehicle_meshes.get(kind, vehicle_meshes.values()[0])
		fallback.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		body = fallback
	var item: MeshInstance3D = body as MeshInstance3D
	var local := Transform3D.IDENTITY
	if item == null:
		item = body.get_child(0) as MeshInstance3D
		local = item.transform
	if not _wheel_spans.has(kind):
		var source: Mesh = item.get_meta("source_mesh", item.mesh)
		_wheel_spans[kind] = _axles(source, local)
	body.set_meta("wheel_span", _wheel_spans[kind])
	var wheels := item.get_node_or_null("Wheels") as MultiMeshInstance3D
	if wheels != null:
		body.set_meta("wheel_batch", wheels)
	return body


## Use the centre of each tyre's footprint at the front and rear axle. The imported fleet
## names the rubber surface; older baked vehicles keep their tyres in shared material groups.
static func _axles(mesh: Mesh, local: Transform3D) -> Rect2:
	var rubber: int = -1
	for i: int in range(mesh.get_surface_count()):
		if mesh is ArrayMesh and (mesh as ArrayMesh).surface_get_name(i) == "rubber":
			rubber = i
			break
	var bounds: AABB = local * mesh.get_aabb()
	var threshold: float = bounds.position.y + bounds.size.y * .012
	var x_left := Vector2(INF, -INF)
	var x_right := Vector2(INF, -INF)
	var z := Vector2(INF, -INF)
	for i: int in range(mesh.get_surface_count()):
		if rubber >= 0 and rubber != i:
			continue
		var vertices: PackedVector3Array = mesh.surface_get_arrays(i)[Mesh.ARRAY_VERTEX]
		for vertex: Vector3 in vertices:
			var v: Vector3 = local * vertex
			if v.y > threshold:
				continue
			if v.x < bounds.get_center().x:
				x_left = Vector2(minf(x_left.x, v.x), maxf(x_left.y, v.x))
			else:
				x_right = Vector2(minf(x_right.x, v.x), maxf(x_right.y, v.x))
			z = Vector2(minf(z.x, v.z), maxf(z.y, v.z))
	if not is_finite(x_left.x) or not is_finite(x_right.x) or z.y - z.x < .001:
		return Rect2(Vector2(bounds.position.x, bounds.position.z), Vector2(bounds.size.x, bounds.size.z))
	var left: float = (x_left.x + x_left.y) * .5
	var right: float = (x_right.x + x_right.y) * .5
	return Rect2(left, z.x, right - left, z.y - z.x)


func vehicle_count() -> int:
	return _vehicles.size()


func advance(delta: float) -> void:
	if not running:
		return
	var step: float = delta * rate
	for vehicle: Dictionary in _vehicles:
		if float(vehicle.wait) > 0.0:
			vehicle.wait = float(vehicle.wait) - step
			continue
		var total: float = float(vehicle.lengths[vehicle.lengths.size() - 1])
		var travel_speed: float = speed
		if paving_width.is_valid() and total > .01:
			var here: Vector2 = _point_at(vehicle, float(vehicle.at))
			var near: Vector2 = _point_at(vehicle, float(vehicle.at) + .17)
			var far: Vector2 = _point_at(vehicle, float(vehicle.at) + .55)
			if near.distance_squared_to(far) > .000001 and here.distance_squared_to(near) > .000001:
				var bend: float = absf(here.direction_to(near).angle_to(near.direction_to(far)))
				travel_speed *= lerpf(1.0, .32, smoothstep(.05, .65, bend))
		vehicle.at = float(vehicle.at) + step * travel_speed
		if float(vehicle.at) >= total:
			vehicle.at = total
			_place(vehicle)
			vehicle.wait = _rng.randf_range(WAIT_SECONDS.x, WAIT_SECONDS.y)
			_next_trip(vehicle)
			continue
		_place(vehicle)


func _pick_kind(index: int) -> String:
	if index == 0:
		return "bus"
	return "truck" if index % 3 != 2 else "van"


## Trucks serve working buildings and the gates; vans and buses go anywhere.
func _next_trip(vehicle: Dictionary) -> void:
	var previous_stop: int = int(vehicle.stop)
	var from: Dictionary = stops[previous_stop]
	var via_gate: Dictionary = {}
	var points := PackedVector2Array()
	if str(vehicle.kind) == "run":
		var route: Dictionary = vehicle.run
		var onward: int = int(route.to) if int(vehicle.stop) == int(route.from) else int(route.from)
		points = stop_path(from, stops[onward], street_x)
		vehicle.stop = onward
	elif str(vehicle.kind) == "ore":
		var next: int = (
			int(ore_run.to) if int(vehicle.stop) == int(ore_run.from) else int(ore_run.from)
		)
		points = stop_path(from, stops[next], street_x)
		vehicle.stop = next
	elif not gates.is_empty() and str(vehicle.kind) == "truck" and _rng.randf() < 0.3:
		var gate: Dictionary = gates[_rng.randi_range(0, gates.size() - 1)]
		points = gate_path(from, gate, street_x)
		via_gate = gate
	else:
		var choice: int = _choose_stop(vehicle)
		points = stop_path(from, stops[choice], street_x)
		vehicle.stop = choice
	if paving_width.is_valid():
		var outer: bool = vehicle.get("outer", true)
		if not via_gate.is_empty():
			var tip: int = points.find(via_gate.end)
			var outward: PackedVector2Array = DrivingLanes.build(points.slice(0, tip+1), warp, paving_width, outer)
			var inward: PackedVector2Array = DrivingLanes.build(points.slice(tip), warp, paving_width, outer)
			points = DrivingLanes.join(outward, inward) if not outward.is_empty() and not inward.is_empty() else PackedVector2Array()
		else:
			points = DrivingLanes.build(points, warp, paving_width, outer)
		var prior: PackedVector2Array = vehicle.path
		if not points.is_empty() and prior.size() >= 2:
			# The last tangent only guides the departure. Distance starts at the parked rear end.
			points = DrivingLanes.join(prior.slice(-2), points).slice(1)
		if points.size() < 2:
			vehicle.stop = previous_stop
			if prior.size() >= 2:
				vehicle.at = vehicle.lengths[-1]
				return
			# A one-stop settlement or an isolated, clipped spur has no available trip.
			var waiting: Vector2 = warp.call(from.get("via", from.end))
			points = PackedVector2Array([waiting, waiting])
	vehicle.path = points
	var lengths := PackedFloat32Array([0.0])
	for index: int in range(1, points.size()):
		lengths.append(lengths[index - 1] + points[index - 1].distance_to(points[index]))
	if lengths[lengths.size() - 1] < 0.01:
		lengths[lengths.size() - 1] = 0.01
	vehicle.lengths = lengths
	vehicle.at = 0.0


## A trip between two stops by the roads: out along the stop's spur and lane (its "via" corner
## when it has one), along the main street, and in by the other's lane and spur.
static func stop_path(from: Dictionary, to: Dictionary, street: float) -> PackedVector2Array:
	var points := PackedVector2Array()
	points.append(from.end)
	if from.has("via"):
		points.append(from.via)
	points.append_array(from.get("approach", PackedVector2Array()))
	points.append(Vector2(street, float(from.z)))
	points.append(Vector2(street, float(to.z)))
	var inward: PackedVector2Array = to.get("approach", PackedVector2Array())
	for index: int in range(inward.size() - 1, -1, -1):
		points.append(inward[index])
	if to.has("via"):
		points.append(to.via)
	points.append(to.end)
	return points


## Out to a route gate and back: by the gate's junction with the main street, when it has one.
static func gate_path(from: Dictionary, gate: Dictionary, street: float) -> PackedVector2Array:
	var junction: Vector2 = gate.get("junction", Vector2(street, 0.0))
	var approach: PackedVector2Array = from.get("approach", PackedVector2Array())
	var points := PackedVector2Array()
	points.append(from.end)
	if from.has("via"):
		points.append(from.via)
	points.append_array(approach)
	points.append(Vector2(street, float(from.z)))
	points.append(Vector2(street, junction.y))
	points.append(junction)
	points.append(gate.end)
	points.append(junction)
	points.append(Vector2(street, junction.y))
	points.append(Vector2(street, float(from.z)))
	for index: int in range(approach.size() - 1, -1, -1):
		points.append(approach[index])
	if from.has("via"):
		points.append(from.via)
	points.append(from.end)
	return points


func _choose_stop(vehicle: Dictionary) -> int:
	for _attempt: int in range(6):
		var index: int = _rng.randi_range(0, stops.size() - 1)
		if index == int(vehicle.stop) and stops.size() > 1:
			continue
		if str(vehicle.kind) == "truck" and not bool(stops[index].active) and _rng.randf() < 0.7:
			continue
		return index
	return _rng.randi_range(0, stops.size() - 1)


func _point_at(vehicle: Dictionary, at: float) -> Vector2:
	var path: PackedVector2Array = vehicle.path
	var lengths: PackedFloat32Array = vehicle.lengths
	var segment: int = clampi(lengths.bsearch(at, false) - 1, 0, lengths.size() - 2)
	var a: Vector2 = path[segment]
	var b: Vector2 = path[mini(segment + 1, path.size() - 1)]
	var span: float = maxf(
		lengths[mini(segment + 1, lengths.size() - 1)] - lengths[segment], 0.0001
	)
	var t: float = clampf((at - lengths[segment]) / span, 0.0, 1.0)
	return a.lerp(b, t)


func _place(vehicle: Dictionary) -> void:
	var at: float = vehicle.at
	var flat: Vector2 = _point_at(vehicle, at)
	var tangent: Vector2 = _point_at(vehicle, at + .06) - _point_at(vehicle, at - .06)
	var heading: Vector2 = tangent.normalized() if tangent.length_squared() > .000001 else Vector2.RIGHT
	if not paving_width.is_valid():
		flat += Vector2(-heading.y, heading.x) * keep_right
	var ahead: Vector2 = flat + heading * .4
	var node: Node3D = vehicle.node
	var forward: Vector2 = (ahead - flat).normalized()
	if forward.is_zero_approx():
		return
	_seat(node, flat, forward)
	if _shadows != null:
		_place_shadow(vehicle)


## A rigid chassis rests on its front and rear tyres. The two axles follow the grade and
## the left/right wheels follow the camber without pitching the body ahead of a turn.
func _seat(node: Node3D, at: Vector2, forward: Vector2) -> void:
	var span: Rect2 = node.get_meta("wheel_span")
	var across := Vector2(forward.y, -forward.x)
	var left: Vector2 = at + across * span.position.x
	var right: Vector2 = at + across * span.end.x
	var rear: Vector2 = forward * span.position.y
	var front: Vector2 = forward * span.end.y
	var lb: float = _height(left + rear)
	var rb: float = _height(right + rear)
	var lf: float = _height(left + front)
	var rf: float = _height(right + front)
	var roll: float = (rb + rf - lb - lf) / maxf(2.0 * span.size.x, .001)
	var grade: float = (lf + rf - lb - rb) / maxf(2.0 * span.size.y, .001)
	var slope: Vector2 = across * roll + forward * grade
	var up := Vector3(-slope.x, 1.0, -slope.y).normalized()
	var nose := Vector3(forward.x, grade, forward.y).normalized()
	var centre: Vector2 = span.get_center()
	var y: float = (lb + rb + lf + rf) * .25 - roll * centre.x - grade * centre.y
	node.transform = Transform3D(Basis(up.cross(nose).normalized(), up, nose), Vector3(at.x, y, at.y))
	if node.has_meta("wheel_batch"):
		var wheels: MultiMeshInstance3D = node.get_meta("wheel_batch")
		var mounts: PackedVector3Array = wheels.get_meta("mounts")
		var flips: PackedByteArray = wheels.get_meta("flips")
		var item: Node3D = wheels.get_parent()
		var wheel_frame: Transform3D = node.transform * item.transform
		var lift: Vector3 = wheel_frame.basis.inverse() * Vector3.UP
		for i: int in range(mounts.size()):
			var contact: Vector3 = wheel_frame * mounts[i]
			var sprung := Transform3D(Basis(Vector3.UP, PI) if flips[i] else Basis.IDENTITY, mounts[i])
			sprung.origin = mounts[i] + lift * (_height(Vector2(contact.x, contact.z)) - contact.y)
			wheels.multimesh.set_instance_transform(i, sprung)


func _height(point: Vector2) -> float:
	var top: float = pavement.height(point)
	if is_finite(top):
		return top
	if surface_height.is_valid():
		return float(surface_height.call(point.x, point.y))
	return 0.0
