extends SceneTree
## Active traffic must continue sampling the surveyed district after refreshing orbital map data.
## Optional --save=<path> uses a saved expedition with a coastal colony.

const Map = preload("res://world/map_view.gd")
const Sim = preload("res://simulation/sim.gd")
const Plan = preload("res://world/district/district_plan.gd")

var failures: Array[String] = []


func _initialize() -> void:
	create_timer(180).timeout.connect(func(): quit(2))
	call_deferred("_run")


func _run() -> void:
	var sim = Sim.new()
	var save := ""
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--save="):
			save = arg.trim_prefix("--save=")
	if save.is_empty():
		sim.new_game(260129, "capital", 1, "normal")
		for reg in sim.geo.regions:
			if reg.get("coast", false) and sim.settle_refusal(reg.id) == "":
				sim.act("settle", {"site": reg.id})
				break
	elif sim.load_game(save) != "":
		push_error("Could not load coastal save")
		quit(1)
		return
	var map = Map.new()
	root.add_child(map)
	map.setup(sim.geo)
	while map.atlas_refining:
		await process_frame
	map.sync_state(sim.state)
	map.freeze_motion()
	if sim.state.settlements.is_empty():
		push_error("Missing coastal colony")
		quit(1)
		return
	var tested := 0
	for town in sim.state.settlements:
		var id: int = town.region
		if not bool(sim.geo.regions[id].get("coast", false)):
			continue
		for visit in range(2):
			map.show_region(id)
			while map.region_busy:
				await process_frame
			await _inspect(map, sim, id, visit)
			map.show_planet()
		tested += 1
	print("TRAFFIC_REFRESH tested=", tested, " failures=", failures)
	quit(0 if tested > 0 and failures.is_empty() else 1)


func _inspect(map, sim, id: int, visit: int) -> void:
	var span := Vector2(map.field_width, map.field_depth)
	var resolution: int = map.field_res
	var cells: int = map.height_field.size()
	var samples := PackedVector2Array()
	var reference := PackedFloat64Array()
	for z in range(1, 16):
		for x in range(1, 16):
			var at := (Vector2(x, z) / 16.0 - Vector2.ONE * 0.5) * span
			samples.append(at)
			reference.append(map._mesh_ground(at.x, at.y))
	map.sync_state(sim.state)
	var after_sync := Vector2i(map.field_res, map.height_field.size())
	map.set_marker_filter("ore")
	map.set_marker_filter("all")
	map.landing_camps()
	map.harbor_spots()
	await process_frame
	var max_error := 0.0
	for i in samples.size():
		max_error = maxf(max_error, absf(map._mesh_ground(samples[i].x, samples[i].y) - reference[i]))
	var stable: bool = span == Vector2(map.field_width, map.field_depth)
	stable = stable and resolution == map.field_res and cells == (resolution + 1) ** 2
	stable = stable and max_error < 0.0001
	if not stable:
		failures.append("region %d visit %d lost surveyed pavement elevations" % [id, visit])
	print("GRID_REFRESH region=", id, " visit=", visit,
		" initial_resolution=", resolution, " after_sync=", after_sync,
		" final_resolution=", map.field_res, " span=", span,
		" final_span=", Vector2(map.field_width, map.field_depth),
		" max_sample_change_m=", max_error * Plan.METRES_PER_UNIT)
