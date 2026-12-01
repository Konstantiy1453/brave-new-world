extends SceneTree
## The district skyline keeps one building, foundation and orientation across the old 700 m cutoff.
const Art = preload("res://world/district/district_art.gd")
const Layout = preload("res://world/district/district_layout.gd")
const Plan = preload("res://world/district/district_plan.gd")
const Map = preload("res://world/map_view.gd")
const Sim = preload("res://simulation/sim.gd")
const Watchdog = preload("res://tests/support/watchdog.gd")

var failures: Array[String] = []
var checks := 0


func _initialize() -> void:
	Watchdog.arm(self, 120)
	call_deferred("_run")


func _check(ok: bool, label: String) -> void:
	checks += 1
	if not ok:
		failures.append(label)
		push_error(label)


func _run() -> void:
	_parcel_spacing()
	for kind: String in Plan.REVIEWED_M.keys() + Plan.CITY_SIZE_M.keys():
		var model := Art.building(kind, true)
		_check(model != null, kind + " has a finished district mesh")
		if model == null:
			continue
		var bounds: AABB = model.transform * model.mesh.get_aabb()
		var expected: float = Plan.height_m(kind) * Plan.UNIT
		_check(absf(bounds.size.y - expected) < 0.02 and absf(bounds.position.y) < 0.02, kind + " roof and foundation")
		_check(model.visibility_range_begin == 0 and model.visibility_range_end == 0, kind + " appears at all district zooms")
		model.free()
	var occupied := Art.building("apartment", true)
	var vacant := Art.building("apartment", false)
	for index in range(occupied.mesh.get_surface_count()):
		if occupied.mesh.surface_get_name(index) == "window_warm":
			var glass := occupied.get_surface_override_material(index) as ShaderMaterial
			var dark := vacant.get_surface_override_material(index) as ShaderMaterial
			Art.set_night(1.0)
			_check(float(glass.get_shader_parameter("night_light")) > 0.99, "occupied night windows")
			_check(is_zero_approx(float(dark.get_shader_parameter("warmth"))), "empty homes stay dark")
			Art.set_night(0.0)
			_check(is_zero_approx(float(glass.get_shader_parameter("night_light"))), "daylight dims the same glass")
	occupied.free()
	vacant.free()
	var sim: RefCounted = Sim.new()
	sim.new_game(260129, "capital", 1, "normal")
	var site: int = int(sim.geo.playability.pairs[0][0])
	_check(sim.act("settle", {"site": site}) == "", "settled fixture")
	var state: Dictionary = sim.state.duplicate(true)
	# A display fixture with one finished model, a build in progress, and a levelled great work.
	state.settlements[0].buildings = []
	for kind: String in ["apartment", "hospital", "institute", "capital_district"]:
		var i: int = state.settlements[0].buildings.size()
		state.settlements[0].buildings.append({
			"uid": i + 50, "kind": kind, "plot": i, "level": 2, "enabled": true,
			"active": true, "remaining": 3 if kind == "institute" else 0
		})
	var map := Map.new()
	root.add_child(map)
	map.setup(sim.geo)
	map.sync_state(state)
	map.show_region(site)
	while map.region_busy:
		await process_frame
	for node: Node in map.buildings_root.get_children():
		if not node.has_meta("building_kind"):
			continue
		var kind: String = node.get_meta("building_kind")
		var district := node.get_node_or_null("Reviewed_" + kind)
		if kind in ["apartment", "hospital"]:
			_check(district != null, kind + " in the actual town")
			var bodies: int = 0
			for child: Node in node.get_children():
				if child is MeshInstance3D:
					bodies += 1
			_check(bodies == 1, kind + " has one body across the old cutoff")
		elif kind == "institute":
			_check(district == null and node.get_child_count() > 0, "unfinished research site uses its construction art")
		else:
			_check(node.get_child_count() >= 2, "capital district keeps its level extension")
	_check(map.buildings_root.has_node("StreetLamps"), "street lamp instances on live paving")
	root.remove_child(map)
	map.free()
	print("DISTRICT_SKYLINE checks=%d failures=%d %s" % [checks, failures.size(), failures])
	quit(0 if failures.is_empty() else 1)


func _parcel_spacing() -> void:
	# A standard row of smelters had 66.88 m clear between footprints in 1.12.13.
	# Saved plot coordinates are the same even after the district lays the row out.
	var plots: Array = [{"x": 6.0, "z": 0.0}, {"x": 6.0, "z": 6.0}, {"x": 12.0, "z": 0.0}]
	var positions: Array = Layout.survey(plots, {}, [], Vector2(69, 59), 0).plots
	var first: Vector2 = positions[0]
	var along: float = first.distance_to(positions[1]) * Plan.METRES_PER_UNIT
	var across: float = first.distance_to(positions[2]) * Plan.METRES_PER_UNIT
	var clear: float = across - Plan.footprint_m("smelter").x
	_check(absf(clear - 66.88 * 1.4) < .01, "standard surveyed building clear distance increases by forty percent")
	_check(is_equal_approx(along, across), "east-west and north-south parcel pitches agree")
