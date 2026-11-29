extends SceneTree
## Render the saved colony's actual waterfront at four player camera distances.
## Can run as an external --script against an exported --main-pack.
## -- --save=<save> --region=11 --out=<folder> [--movie=24] [--bench=90]
## The optional sequence captures one engine frame per PNG (use --fixed-fps 24 for film).
const Sim = preload("res://simulation/sim.gd")
const Map = preload("res://world/map_view.gd")
const Plan = preload("res://world/district/district_plan.gd")

var viewport := SubViewport.new()
var map: Node3D
var folder: String
var report := {"views": {}, "failures": []}
var movie_frames := 0
var first_water_frame: Image
var bench_frames := 90


func _initialize() -> void:
	call_deferred("_run")


func _run() -> void:
	var save := ""
	var region := 11
	folder = ProjectSettings.globalize_path("user://capture_ocean")
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--save="):
			save = arg.trim_prefix("--save=")
		elif arg.begins_with("--region="):
			region = int(arg.trim_prefix("--region="))
		elif arg.begins_with("--out="):
			folder = arg.trim_prefix("--out=")
		elif arg.begins_with("--bench="):
			bench_frames = maxi(0, int(arg.trim_prefix("--bench=")))
		elif arg.begins_with("--movie="):
			movie_frames = maxi(0, int(arg.trim_prefix("--movie=")))
	DirAccess.make_dir_recursive_absolute(folder)
	var sim: RefCounted = Sim.new()
	var reason: String = sim.load_game(save)
	if reason != "" or sim.state.settlements.is_empty():
		report.failures.append("Save failed: " + reason)
		_finish()
		return
	viewport.size = Vector2i(1280, 720)
	viewport.own_world_3d = true
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	root.add_child(viewport)
	map = Map.new()
	viewport.add_child(map)
	map.setup(sim.geo)
	map.sync_state(sim.state)
	map.freeze_motion()
	map.set_visual_options(false, true, false)
	while map.atlas_refining:
		await process_frame
	map.show_region(region)
	while map.region_busy:
		await process_frame
	var harbor: Dictionary = map.harbor_spot(region)
	if not map.field_has_sea or harbor.is_empty():
		report.failures.append("No coastline or harbor site on region %d" % region)
		_finish()
		return
	var shore: Vector2 = harbor.shore
	var outward: Vector2 = harbor.heading
	var tangent: Vector2 = Vector2(-outward.y, outward.x)
	var sea: float = map.sea_level()
	report.merge({
		"version": ProjectSettings.get_setting("application/config/version"),
		"day": sim.state.day, "region": region, "coast": map.field_has_sea,
		"harbor_state": map._harbor_state(sim.settlement(region)),
		"shore_xz": [shore.x, shore.y], "heading_xz": [outward.x, outward.y], "sea": sea,
		"adapter": RenderingServer.get_video_adapter_name(),
		"renderer": RenderingServer.get_current_rendering_method(), "image_size": [1280, 720]
	})
	map.set_route_overlay(false)
	for label in map.find_children("*", "Label3D", true, false):
		label.visible = false
	map.marker_root.visible = false
	map.sky.spin = map.sky.sun_yaw - deg_to_rad(float(sim.geo.regions[region].lon)) - 0.75
	map.planet.rotation.y = map.sky.spin
	map._apply_sky()
	# Aim along the waterline. Fixed local offsets keep the port and sea in one image.
	_pose(shore + outward * 1.5, tangent * 0.73 + outward * 0.68, 67.0, 0.75, sea)
	await _sample("district")
	_pose(shore + outward * 2.0, tangent * 0.75 + outward * 0.66, 17.0, 0.36, sea)
	await _sample("harbor")
	_pose(shore + outward * 3.0, tangent * 0.88 - outward * 0.46, 5.5, 0.26, sea + 0.07)
	await _sample("shore")
	# A neighboring stretch of the coast gives the waves room to break without harbor props.
	var beach: Vector2 = _beach(shore - tangent * 10.0, outward, sea)
	_pose(beach + outward * 1.4, tangent * 0.86 + outward * 0.50, 7.5, 0.38, sea)
	await _sample("breakers")
	if movie_frames > 0:
		DirAccess.make_dir_recursive_absolute(folder.path_join("frames"))
		for i in range(movie_frames):
			await process_frame
			RenderingServer.force_draw(false)
			RenderingServer.force_sync()
			var frame := viewport.get_texture().get_image()
			if i == 0:
				first_water_frame = frame
			if i == 23:
				var motion: float = _water_change(first_water_frame, frame)
				report.movie_water_change_8bit = motion
				if motion < 0.025:
					report.failures.append("Waterfront remained still across 24 frames")
			if frame.save_png(folder.path_join("frames/shore_%03d.png" % i)) != OK:
				report.failures.append("Could not write movie frame %d" % i)
				break
		report.movie_frames = movie_frames

	# A diagnostic patch in addition to the four perspective player views. North-up orthographic
	# projection turns the old texture periods into fixed pixel offsets on x and z.
	map.set_process(false)
	var ocean := shore + outward * 58.0
	var centre := Vector3(ocean.x, sea, ocean.y)
	map.camera.position = centre + Vector3.UP * 44.0
	map.camera.look_at(centre, Vector3.FORWARD)
	map.camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	map.camera.size = 40.0
	map.camera.h_offset = 0.0
	RenderingServer.force_draw(false)
	RenderingServer.force_sync()
	if viewport.get_texture().get_image().save_png(folder.path_join("water_patch.png")) != OK:
		report.failures.append("Could not write orthographic diagnostic")
	report.patch_pixels_per_world_unit = float(viewport.size.y) / map.camera.size
	_finish()


## Sample the visible water below the shoreline. Keep the camera, lights and weather fixed.
func _water_change(a: Image, b: Image) -> float:
	var total := 0.0
	var count := 0
	for y in range(510, 660, 5):
		for x in range(620, 1050, 5):
			var p := a.get_pixel(x, y)
			var q := b.get_pixel(x, y)
			total += absf(p.r - q.r) + absf(p.g - q.g) + absf(p.b - q.b)
			count += 3
	return 255.0 * total / count


## Locate the local wet/dry boundary along the same offshore heading as the port.
func _beach(near: Vector2, outward: Vector2, sea: float) -> Vector2:
	for i in range(-24, 25):
		var p := near + outward * (0.5 * i)
		if map._ground(p.x, p.y) <= sea:
			return p
	return near


func _pose(pivot: Vector2, eye: Vector2, distance: float, pitch: float, height: float) -> void:
	map.camera_pivot = Vector3(pivot.x, height, pivot.y)
	map.local_distance = distance
	map.local_yaw = atan2(eye.x, eye.y)
	map.local_pitch = pitch
	map._update_camera(1.0)
	map._apply_sky()


func _sample(label: String) -> void:
	for i in range(6):
		await process_frame
	RenderingServer.force_draw(false)
	RenderingServer.force_sync()
	var image := viewport.get_texture().get_image()
	if image.save_png(folder.path_join(label + ".png")) != OK:
		report.failures.append("Could not write " + label)
	var stats := {
		"distance_m": map.local_distance * Plan.METRES_PER_UNIT,
		"eye": var_to_str(map.camera.get_camera_transform().origin),
		"pivot": var_to_str(map.camera_pivot), "yaw": map.local_yaw, "pitch": map.local_pitch
	}
	if bench_frames > 0:
		var times := PackedFloat32Array()
		for i in range(bench_frames + 8):
			var start := Time.get_ticks_usec()
			RenderingServer.force_draw(false)
			RenderingServer.force_sync()
			if i >= 8:
				times.append((Time.get_ticks_usec() - start) / 1000.0)
		times.sort()
		stats.merge({
			"draw_sync_median_ms": times[times.size() / 2],
			"draw_sync_p95_ms": times[int(times.size() * 0.95)],
			"draw_count": times.size(),
			"draw_calls": viewport.get_render_info(Viewport.RENDER_INFO_TYPE_VISIBLE, Viewport.RENDER_INFO_DRAW_CALLS_IN_FRAME),
			"primitives": viewport.get_render_info(Viewport.RENDER_INFO_TYPE_VISIBLE, Viewport.RENDER_INFO_PRIMITIVES_IN_FRAME)
		})
	report.views[label] = stats


func _finish() -> void:
	var file := FileAccess.open(folder.path_join("ocean.json"), FileAccess.WRITE)
	if file == null:
		quit(1)
		return
	file.store_string(JSON.stringify(report, "\t"))
	file.close()
	print("OCEAN_CAPTURE failures=", report.failures.size(), " ", report.failures)
	quit(0 if report.failures.is_empty() else 1)
