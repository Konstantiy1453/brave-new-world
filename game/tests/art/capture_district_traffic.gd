extends SceneTree
## Measure tire vertices against independent samples of the rendered asphalt.
## Film a truck turning at its settlement's main street.
## Run with --fixed-fps 24 --script ... -- --save=<path> --region=11 --out=<folder> [--movie=120].
## --extra-trips adds journeys after the first real trip. --expect-four-lanes requires traffic
## in both lane centres in both directions. --witness-xz=x,z and --witness-vehicle=i reuse
## a survey point and vehicle index for before/after images.
## --baseline retains observations of old players even if contact and turning limits fail.
const Sim = preload("res://simulation/sim.gd")
const Map = preload("res://world/map_view.gd")
const Plan = preload("res://world/district/district_plan.gd")
const INDEX_CELL := 0.75
const FPS := 24.0

var view := SubViewport.new()
var map: Node3D
var fleet: Node3D
var folder: String
var region := 11
var movie := 0
var extra_trips := 0
var baseline := false
var expect_four_lanes := false
var witness_xz := Vector2.INF
var witness_vehicle := -1
var triangles: Dictionary = {}
var arterial: Dictionary = {}
var lane_counts := {"forward_inner": 0, "forward_outer": 0, "reverse_inner": 0, "reverse_outer": 0}
var tires: Dictionary = {}
var instance_centres: Dictionary = {}
var gap_m := PackedFloat32Array()
var worst_all_wheel_gap := -INF
var offroad := 0
var tested := 0
var report := {"failures": [], "models": {}, "views": {}, "vehicles": []}


func _initialize() -> void:
	call_deferred("_run")


func _run() -> void:
	var save := _read_arguments()
	DirAccess.make_dir_recursive_absolute(folder)
	var sim: RefCounted = Sim.new()
	var refusal: String = sim.load_game(save)
	if not refusal.is_empty() or region >= sim.geo.regions.size() or region < 0:
		report.failures.append("Invalid save or region " + refusal)
		_finish()
		return
	root.add_child(view)
	view.size = Vector2i(1152, 648)
	view.own_world_3d = true
	view.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	map = Map.new()
	view.add_child(map)
	map.setup(sim.geo)
	map.sync_state(sim.state)
	map.freeze_motion()
	map.set_visual_options(false, true, false)
	while map.atlas_refining:
		await process_frame
	map.show_region(region)
	while map.region_busy:
		await process_frame
	var dimensions_before := [map.field_width, map.field_depth, map.field_res]
	map.sync_state(sim.state)
	report.field = {
		"before": dimensions_before, "after_refresh": [map.field_width, map.field_depth, map.field_res]
	}
	if not baseline and report.field.before != report.field.after_refresh:
		report.failures.append("HUD refresh changed the active terrain dimensions")
	map.set_process(false)
	fleet = map.traffic
	if fleet == null or fleet._vehicles.is_empty():
		report.failures.append("Populated street fleet required")
		_finish()
		return
	for node: Node in map.surface.find_children("Paving_*", "MeshInstance3D", true, false):
		if node.name in [&"Paving_asphalt", &"Paving_yard"]:
			_index_triangles(node)
	_index_arterials()
	if triangles.is_empty():
		report.failures.append("Missing rendered road triangles")
		_finish()
		return
	report.merge(
		{
			"version": ProjectSettings.get_setting("application/config/version"),
			"day": sim.state.day,
			"region": region,
			"renderer": RenderingServer.get_current_rendering_method(),
			"vehicles_count": fleet._vehicles.size(),
			"fps": FPS
		}
	)
	for label in map.surface.find_children("*", "Label3D", true, false):
		label.visible = false
	map.set_route_overlay(false)
	map.sky.spin = map.sky.sun_yaw - deg_to_rad(float(sim.geo.regions[region].lon)) - 0.85
	map.planet.rotation.y = map.sky.spin
	map._aim_sun()
	map._apply_sky()
	var truck: Dictionary = {}
	for vehicle: Dictionary in fleet._vehicles:
		var node := vehicle.node as Node3D
		var mesh := _body_mesh(node)
		if mesh == null:
			report.failures.append("Traffic vehicle lacks visible geometry")
			continue
		if truck.is_empty() and vehicle.kind == "truck":
			truck = vehicle
		var wheels := node.find_child("Wheels", true, false) as MultiMeshInstance3D
		_record_model(vehicle, node, mesh, wheels)
		_measure_route(vehicle, mesh, wheels)
	if extra_trips > 0:
		_measure_additional_trips()
	report.extra_trips_per_vehicle = extra_trips
	report.through_lane_samples = lane_counts
	if expect_four_lanes and lane_counts.values().min() == 0:
		report.failures.append("All four lanes must have a measured vehicle in this fixture")
	if truck.is_empty() or tested == 0 or gap_m.is_empty():
		report.failures.append("No measured tires or available truck")
		_finish()
		return
	gap_m.sort()
	report.wheels = {
		"tested": tested,
		"off_paving": offroad,
		"min_gap_m": gap_m[0],
		"median_gap_m": gap_m[gap_m.size() / 2],
		"p01_gap_m": gap_m[int((gap_m.size() - 1) * .01)],
		"p99_gap_m": gap_m[int((gap_m.size() - 1) * .99)],
		"max_gap_m": gap_m[-1]
	}
	if not baseline:
		if (
			absf(report.wheels.median_gap_m) > .055
			or report.wheels.p01_gap_m < -.15
			or report.wheels.p99_gap_m > .15
		):
			report.failures.append("Persistent tire/pavement separation")
		if maxf(absf(gap_m[0]), absf(gap_m[-1])) > .35:
			report.failures.append("A tire left the pavement vertically by more than 35 cm")
		if offroad > tested * .005:
			report.failures.append("More than 0.5% of tire contacts left the paved surface")
	if witness_xz.is_finite():
		await _capture_witness()
	await _film(truck)
	_finish()


func _read_arguments() -> String:
	var save := ""
	folder = ProjectSettings.globalize_path("user://traffic_captures")
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--save="):
			save = arg.trim_prefix("--save=")
		elif arg.begins_with("--region="):
			region = int(arg.trim_prefix("--region="))
		elif arg.begins_with("--out="):
			folder = arg.trim_prefix("--out=")
		elif arg.begins_with("--movie="):
			movie = maxi(0, int(arg.trim_prefix("--movie=")))
		elif arg == "--baseline":
			baseline = true
		elif arg == "--expect-four-lanes":
			expect_four_lanes = true
		elif arg.begins_with("--extra-trips="):
			extra_trips = maxi(0, int(arg.trim_prefix("--extra-trips=")))
		elif arg.begins_with("--witness-vehicle="):
			witness_vehicle = int(arg.trim_prefix("--witness-vehicle="))
		elif arg.begins_with("--witness-xz="):
			var xy := arg.trim_prefix("--witness-xz=").split(",")
			if xy.size() == 2:
				witness_xz = Vector2(float(xy[0]), float(xy[1]))
	return save


func _record_model(
	vehicle: Dictionary, node: Node3D, mesh: MeshInstance3D, wheels: MultiMeshInstance3D
) -> void:
	var source: ArrayMesh = mesh.mesh
	var original: Variant = mesh.get_meta("source_mesh", source)
	if original is ArrayMesh:
		source = original
	elif original is String and ResourceLoader.exists(original):
		source = load(original)
	var name_key := (
		source.resource_path.get_file() if not source.resource_path.is_empty() else str(vehicle.kind)
	)
	if wheels == null:
		if not tires.has(mesh.mesh):
			tires[mesh.mesh] = _tire_centres(mesh.mesh)
	elif not instance_centres.has(wheels.multimesh.mesh):
		instance_centres[wheels.multimesh.mesh] = _lowest_rubber_centre(wheels.multimesh.mesh)
	if not report.models.has(name_key):
		var box: AABB = node.global_transform.affine_inverse() * mesh.global_transform * source.get_aabb()
		report.models[name_key] = {
			"width_m": box.size.x * Plan.METRES_PER_UNIT,
			"length_m": box.size.z * Plan.METRES_PER_UNIT,
			"tire_source": "wheel_instances" if wheels != null else "rigid_mesh",
			"axles": _wheel_contacts(mesh, wheels).size() / 2
		}
		if int(report.models[name_key].axles) < 2:
			report.failures.append("Missing visible tire geometry on " + name_key)


func _measure_additional_trips() -> void:
	for vehicle: Dictionary in fleet._vehicles:
		var mesh := _body_mesh(vehicle.node)
		if mesh == null:
			continue
		var wheels := (vehicle.node as Node3D).find_child("Wheels", true, false) as MultiMeshInstance3D
		var sample: Dictionary = vehicle.duplicate()
		for trip in range(extra_trips):
			fleet._next_trip(sample)
			_measure_route(sample, mesh, wheels)
		fleet._place(vehicle)


func _body_mesh(root_node: Node3D) -> MeshInstance3D:
	if root_node is MeshInstance3D:
		return root_node as MeshInstance3D
	for mesh: Node in root_node.find_children("*", "MeshInstance3D", true, false):
		if mesh is MeshInstance3D and mesh.mesh != null:
			return mesh
	return null


## Group the actual bottom vertices in the tire material by side and axle.
func _tire_centres(mesh: ArrayMesh) -> PackedVector3Array:
	var points := PackedVector3Array()
	for surface: int in mesh.get_surface_count():
		if mesh.surface_get_name(surface) == "rubber":
			points.append_array(mesh.surface_get_arrays(surface)[Mesh.ARRAY_VERTEX])
	if points.is_empty():
		return points
	var bottom: float = INF
	for vertex in points:
		bottom = minf(bottom, vertex.y)
	var groups: Array = []
	var centre_x := mesh.get_aabb().get_center().x
	for vertex in points:
		if vertex.y > bottom + mesh.get_aabb().size.y * .0005:
			continue
		var found := false
		for group: Dictionary in groups:
			if (
				signf(vertex.x - centre_x) == signf(group.first.x - centre_x)
				and absf(group.first.z - vertex.z) < mesh.get_aabb().size.z * .025
			):
				group.sum += vertex
				group.count += 1
				found = true
				break
		if not found:
			groups.append({"first": vertex, "sum": vertex, "count": 1})
	var centres := PackedVector3Array()
	for group: Dictionary in groups:
		centres.append(group.sum / float(group.count))
	return centres


## The current renderer positions one wheel instance per suspension point. Sample its
## rendered rubber vertices through both instance transforms. Old builds baked all wheels
## into the rigid mesh and are sampled by axle in the original vertex data.
func _lowest_rubber_centre(wheel: ArrayMesh) -> Vector3:
	var vertices := PackedVector3Array()
	for i: int in wheel.get_surface_count():
		if wheel.surface_get_name(i) == "rubber":
			vertices.append_array(wheel.surface_get_arrays(i)[Mesh.ARRAY_VERTEX])
	var minimum := INF
	for vert in vertices:
		minimum = minf(minimum, vert.y)
	var sum := Vector3.ZERO
	var count := 0
	for vert in vertices:
		if vert.y < minimum + wheel.get_aabb().size.y * .0005:
			sum += vert
			count += 1
	return sum / float(count) if count else Vector3.INF


func _wheel_contacts(mesh: MeshInstance3D, wheels: MultiMeshInstance3D) -> PackedVector3Array:
	var result := PackedVector3Array()
	if wheels == null:
		for local: Vector3 in tires[mesh.mesh]:
			result.append(mesh.to_global(local))
	else:
		var instances := wheels.multimesh
		var contact: Vector3 = instance_centres[instances.mesh]
		if contact.is_finite():
			for i in instances.instance_count:
				result.append(wheels.to_global(instances.get_instance_transform(i) * contact))
	return result


func _index_triangles(node: MeshInstance3D) -> void:
	var vertices: PackedVector3Array = node.mesh.get_faces()
	for i in range(0, vertices.size(), 3):
		var a := node.to_global(vertices[i])
		var b := node.to_global(vertices[i + 1])
		var c := node.to_global(vertices[i + 2])
		var origin := Vector2(a.x, a.z)
		var next_xz := Vector2(b.x, b.z)
		var last_xz := Vector2(c.x, c.z)
		var edge_b := next_xz - origin
		var edge_c := last_xz - origin
		var determinant := edge_b.cross(edge_c)
		if absf(determinant) < .0000001:
			continue
		var triangle := [origin, edge_b, edge_c, 1.0 / determinant, a.y, b.y - a.y, c.y - a.y]
		var lower := Vector2i((origin.min(next_xz).min(last_xz) / INDEX_CELL).floor())
		var upper := Vector2i((origin.max(next_xz).max(last_xz) / INDEX_CELL).floor())
		for row in range(lower.y, upper.y + 1):
			for col in range(lower.x, upper.x + 1):
				var cell := Vector2i(col, row)
				if not triangles.has(cell):
					triangles[cell] = []
				triangles[cell].append(triangle)


func _paving_height(at: Vector2) -> float:
	var best := -INF
	for triangle: Array in triangles.get(Vector2i((at / INDEX_CELL).floor()), []):
		var relative: Vector2 = at - triangle[0]
		var weight_b: float = relative.cross(triangle[2]) * triangle[3]
		var weight_c: float = triangle[1].cross(relative) * triangle[3]
		if weight_b >= -.00001 and weight_c >= -.00001 and weight_b + weight_c <= 1.00001:
			best = maxf(best, triangle[4] + triangle[5] * weight_b + triangle[6] * weight_c)
	return best


## Count vehicle centres on each physical lane of a through road. Crossings and angled
## entries are ignored. Read the surveyed strip edges separately from the driving path.
func _index_arterials() -> void:
	for road: Array in map.town_streets.edges:
		if road[2] != 0 or float(road[1]) * Plan.METRES_PER_UNIT < 7.0:
			continue
		var line: PackedVector2Array = road[0]
		for i in range(line.size() - 1):
			var a := line[i]
			var b := line[i + 1]
			if a.distance_squared_to(b) < .000001:
				continue
			var lo := Vector2i((a.min(b) - Vector2.ONE * .47).floor())
			var hi := Vector2i((a.max(b) + Vector2.ONE * .47).floor())
			var segment := [a, b, a.direction_to(b)]
			for z in range(lo.y, hi.y + 1):
				for x in range(lo.x, hi.x + 1):
					var key := Vector2i(x, z)
					if not arterial.has(key):
						arterial[key] = []
					arterial[key].append(segment)


func _count_lane(body: Node3D) -> void:
	var pos := body.global_position
	var at := Vector2(pos.x, pos.z)
	var axis := body.global_basis.z
	var heading := Vector2(axis.x, axis.z).normalized()
	var nearest := INF
	var signed_width := 0.0
	var direction := 0.0
	for seg: Array in arterial.get(Vector2i(at.floor()), []):
		var bearing: float = heading.dot(seg[2])
		if absf(bearing) < .996:
			continue
		var closest := Geometry2D.get_closest_point_to_segment(at, seg[0], seg[1])
		var distance := at.distance_to(closest)
		if distance >= nearest:
			continue
		nearest = distance
		signed_width = heading.cross(at - closest) * Plan.METRES_PER_UNIT
		direction = bearing
	if signed_width < .95 or signed_width > 6.15:
		return
	var side := "forward_" if direction > 0 else "reverse_"
	if absf(signed_width - 1.75) < .8:
		lane_counts[side + "inner"] += 1
	elif absf(signed_width - 5.25) < .9:
		lane_counts[side + "outer"] += 1


func _measure_route(vehicle: Dictionary, mesh: MeshInstance3D, wheels: MultiMeshInstance3D) -> void:
	var start: float = vehicle.at
	var total: float = vehicle.lengths[-1]
	var initial_out := offroad
	var departure := []
	var peak := -INF
	var peak_at := Vector2.ZERO
	for sample_index in range(1, 101):
		# Skip the first and last half-percent where the nose can overhang the service yard.
		vehicle.at = total * (float(sample_index) - .5) / 100.
		fleet._place(vehicle)
		var smallest := INF
		var supported := 0
		_count_lane(vehicle.node)
		var contacts := _wheel_contacts(mesh, wheels)
		for wheel: Vector3 in contacts:
			var xz := Vector2(wheel.x, wheel.z)
			var pavement := _paving_height(xz)
			tested += 1
			if not is_finite(pavement):
				if departure.is_empty():
					departure = [vehicle.at, xz.x, xz.y]
				offroad += 1
				continue
			var gap: float = (wheel.y - pavement) * Plan.METRES_PER_UNIT
			gap_m.append(gap)
			smallest = minf(smallest, gap)
			supported += 1
			if gap > peak:
				peak = gap
				peak_at = xz
		if (
			vehicle.kind == "truck"
			and supported > 0
			and supported == contacts.size()
			and smallest > worst_all_wheel_gap
		):
			worst_all_wheel_gap = smallest
			var pos: Vector3 = vehicle.node.global_position
			report.most_airborne = {
				"station": vehicle.at,
				"xz": [pos.x, pos.z],
				"minimum_all_wheels_m": smallest,
				"vehicle_index": fleet._vehicles.find(vehicle)
			}
	report.vehicles.append(
		{
			"kind": str(vehicle.kind),
			"offroad": offroad - initial_out,
			"first_offroad_station_x_z": departure,
			"stop": vehicle.stop,
			"max_gap_m": peak if is_finite(peak) else null,
			"max_at": [peak_at.x, peak_at.y]
		}
	)
	vehicle.at = start
	fleet._place(vehicle)


func _location(vehicle: Dictionary, station: float) -> Vector3:
	vehicle.at = clampf(station, 0.0, vehicle.lengths[-1])
	fleet._place(vehicle)
	return (vehicle.node as Node3D).global_position


## Revisit a geographical location in two builds. The camera follows the baked asphalt
## elevation, so a bad vehicle height cannot pull the observation frame away from the road.
func _capture_witness() -> void:
	var best := INF
	var target: Dictionary = {}
	var station := 0.0
	for vehicle: Dictionary in fleet._vehicles:
		if (
			vehicle.kind != "truck"
			or (witness_vehicle >= 0 and fleet._vehicles.find(vehicle) != witness_vehicle)
		):
			continue
		var original: float = vehicle.at
		for sample_index in range(ceili(vehicle.lengths[-1] / .02)):
			var at: float = .02 * sample_index
			var location := _location(vehicle, at)
			var distance := witness_xz.distance_squared_to(Vector2(location.x, location.z))
			if distance < best:
				best = distance
				station = at
				target = vehicle
		_location(vehicle, original)
	if target.is_empty():
		return
	var previous: float = target.at
	var centre := _location(target, station)
	var y := _paving_height(witness_xz)
	if not is_finite(y):
		y = _paving_height(Vector2(centre.x, centre.z))
	if not is_finite(y):
		report.failures.append("Witness needs a point on the paving")
		return
	var aim := Vector3(witness_xz.x, y + .31, witness_xz.y)
	_camera(aim + Vector3(1.53, .17, 2.05), aim)
	await _shot("roadside")
	var day_spin: float = map.sky.spin
	var district: Dictionary = map.world.regions[region]
	var latitude := deg_to_rad(float(district.lat))
	var tilt: float = map.sky.declination()
	var hour_angle := acos(
		clampf((-.115 - sin(latitude) * sin(tilt)) / maxf(.001, cos(latitude) * cos(tilt)), -1.0, 1.0)
	)
	_set_light(map.sky.sun_yaw - deg_to_rad(float(district.lon)) + hour_angle)
	await _shot("roadside_night")
	_set_light(day_spin)
	report.witness = {
		"reference": [witness_xz.x, witness_xz.y],
		"position": [centre.x, centre.y, centre.z],
		"pavement_y": y,
		"distance_to_reference_m": sqrt(best) * Plan.METRES_PER_UNIT
	}
	_location(target, previous)


func _film(truck: Dictionary) -> void:
	var total: float = truck.lengths[-1]
	var best := -INF
	var at := 0.0
	# Find a turn on the through road in the truck's real trip.
	for i in range(12, ceili(total / .1) - 12):
		var station: float = .1 * i
		var before := _location(truck, station - .9)
		var centre := _location(truck, station)
		var after := _location(truck, station + .9)
		var bend := (centre - before).angle_to(after - centre)
		var street_point: Vector2 = map._road_point(Vector2(fleet.street_x, centre.z))
		var score: float = bend - 0.13 * absf(centre.x - street_point.x)
		if score > best:
			best = score
			at = station
	var pivot := _location(truck, at)
	report.turn = {"reference_distance": at, "position": [pivot.x, pivot.y, pivot.z]}
	_location(truck, at - .9)
	var body: Node3D = truck.node
	var side: Vector3 = body.global_basis.x
	var straight: Vector3 = body.global_basis.z
	var target: Vector3 = body.global_position + Vector3.UP * .065
	_camera(target + side * .86 + straight * .52 + Vector3.UP * .15, target)
	await _shot("wheels")
	_camera(pivot + Vector3(1.6, 3.4, 1.8), pivot)
	await _shot("junction")
	var frame_count := movie if movie > 0 else 120
	var view_offset := Vector3(1.30, 1.25, 2.27)
	var start: float = maxf(0.0, at - 0.5 * float(frame_count) / FPS * fleet.speed)
	_location(truck, start)
	truck.wait = 0.0
	fleet.running = true
	fleet.rate = 1.0
	if movie:
		DirAccess.make_dir_recursive_absolute(folder.path_join("frames"))
	var maximum_step := 0.0
	var previous: Vector3 = body.global_basis.z
	var initial_heading := Vector2(previous.x, previous.z).normalized()
	var maximum_move: float = 0.0
	var last_position: Vector3 = body.global_position
	for frame_index in range(frame_count):
		fleet.advance(1.0 / FPS)
		maximum_step = maxf(maximum_step, rad_to_deg(previous.angle_to(body.global_basis.z)))
		maximum_move = maxf(
			maximum_move, body.global_position.distance_to(last_position) * Plan.METRES_PER_UNIT
		)
		previous = body.global_basis.z
		last_position = body.global_position
		var focus := pivot.lerp(body.global_position, .37) + Vector3.UP * .04
		_camera(focus + view_offset, focus)
		if movie or frame_index == 60:
			await process_frame
			var image := _frame()
			if movie and image.save_png(folder.path_join("frames/turn_%04d.png" % frame_index)) != OK:
				report.failures.append("Failed to write frame %d" % frame_index)
				break
			if frame_index == frame_count / 2:
				image.save_png(folder.path_join("turn.png"))
	var end_heading := Vector2(previous.x, previous.z).normalized()
	report.turn.total_yaw_deg = rad_to_deg(initial_heading.angle_to(end_heading))
	report.turn.max_step_deg_at_24fps = maximum_step
	report.turn.max_step_m_at_24fps = maximum_move
	report.movie_frames = movie
	if not baseline and (maximum_step > 15.0 or maximum_move > 1.2):
		report.failures.append("Vehicle jumped on a corner")


func _set_light(spin: float) -> void:
	map.sky.spin = spin
	map.planet.rotation.y = spin
	map._aim_sun()
	map._apply_sky()
	map._animate_region(0.0)


func _camera(eye: Vector3, target: Vector3) -> void:
	map.camera.h_offset = 0.0
	map.camera.position = eye
	map.camera.look_at(target, Vector3.UP)
	map.camera.near = .02


func _shot(label: String) -> void:
	for i in range(3):
		await process_frame
	if _frame().save_png(folder.path_join(label + ".png")) != OK:
		report.failures.append("Could not write " + label)
	report.views[label] = var_to_str(map.camera.global_transform)


func _frame() -> Image:
	RenderingServer.force_draw(false)
	RenderingServer.force_sync()
	return view.get_texture().get_image()


func _finish() -> void:
	var file := FileAccess.open(folder.path_join("traffic.json"), FileAccess.WRITE)
	if file != null:
		file.store_string(JSON.stringify(report, "\t"))
	print(
		"TRAFFIC_CAPTURE failures=",
		report.failures,
		" wheels=",
		report.get("wheels", {}),
		" turn=",
		report.get("turn", {})
	)
	quit(0 if report.failures.is_empty() else 1)
