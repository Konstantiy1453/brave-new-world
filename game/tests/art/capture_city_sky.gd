extends SceneTree
## GPU regression for the sun bearing, regional horizons and weather at a fixed camera.
## --script res://tests/art/capture_city_sky.gd -- --save=<path> --out=<directory>

const Map = preload("res://world/map_view.gd")
const Sim = preload("res://simulation/sim.gd")
const Watchdog = preload("res://tests/support/watchdog.gd")

var view := SubViewport.new()
var map: Node3D
var folder: String
var failures: Array[String] = []


func _initialize() -> void:
	Watchdog.arm(self, 240.0)
	call_deferred("run")


func run() -> void:
	var save_path := "res://data/v17/acceptance_midgame.save"
	folder = ProjectSettings.globalize_path("user://sky_captures")
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--save="):
			save_path = arg.trim_prefix("--save=")
		elif arg.begins_with("--out="):
			folder = arg.trim_prefix("--out=")
	DirAccess.make_dir_recursive_absolute(folder)
	var sim: RefCounted = Sim.new()
	var error: String = sim.load_game(save_path)
	if error != "" or sim.state.settlements.is_empty():
		push_error("Could not open populated sky fixture: " + error)
		quit(1)
		return
	view.size = Vector2i(1100, 680)
	view.own_world_3d = true
	view.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	root.add_child(view)
	map = Map.new()
	view.add_child(map)
	map.setup(sim.geo)
	map.sync_state(sim.state)
	map.freeze_motion()
	map.set_visual_options(false, true, true)
	while map.atlas_refining:
		await process_frame
	var home: Dictionary = sim.geo.regions[int(sim.state.settlements[0].region)]
	map.focus_site = -1
	map.planet_yaw = map.sky.sun_yaw - 0.82
	map.planet_pitch = 0.07
	map._update_camera(1.0)
	var img: Image = await _capture("orbit_sun")
	var star: Vector2 = map.camera.unproject_position(map.star_glare.global_position)
	var centre: Vector2 = map.camera.unproject_position(Vector3.ZERO)
	var sun: Vector3 = map.sky.sun_world()
	var eye: Vector3 = map.camera.get_camera_transform().origin.normalized()
	var bearing: Vector2 = map.camera.unproject_position((sun - eye * eye.dot(sun)).normalized()) - centre
	if not Rect2(Vector2.ZERO, Vector2(view.size)).has_point(star) or (star - centre).normalized().dot(bearing.normalized()) < 0.995:
		failures.append("star bearing")
	var core: Color = img.get_pixelv(Vector2i(star))
	if core.r < 0.8 or core.g < 0.7:
		failures.append("star core not bright in rendered image: " + str(core))
	map.sky.weather_time += 30.0
	await _capture("orbit_clouds_30s")
	map.show_flat()
	if map.star_glare.visible or map.space_dome.visible:
		failures.append("orbital sky remained on flat map")
	map.show_region(int(home.id))
	while map.region_busy:
		await process_frame
	map.local_distance = 18.0
	map.local_pitch = 0.10
	var town := Vector2.ZERO
	for lot: Dictionary in map.town_lots:
		town += Vector2(lot.pos)
	town /= maxf(1.0, float(map.town_lots.size()))
	map.camera_pivot = Vector3(town.x, map._ground(town.x, town.y) + 0.65, town.y)
	for morning: bool in [true, false]:
		map.sky.spin = map.sky.sun_yaw - deg_to_rad(float(home.lon)) + (-1.51 if morning else 1.51)
		map.planet.rotation.y = map.sky.spin
		map._aim_sun()
		var toward_sun: Vector3 = map.sun_light.global_basis.z
		if signf(toward_sun.x) != (1.0 if morning else -1.0):
			failures.append("sun on wrong horizon")
		map.local_yaw = atan2(-toward_sun.x, -toward_sun.z)
		map._update_camera(1.0)
		await _capture("district_sunrise" if morning else "district_sunset")
	map.sky.weather_time += 35
	await _capture("district_clouds_35s")
	map.set_visual_options(false, true, false)
	await _capture("district_clear")
	map.sky.spin = map.sky.sun_yaw - deg_to_rad(float(home.lon)) + PI
	map.planet.rotation.y = map.sky.spin
	await _capture("district_night")
	print("CITY_SKY_RESULT failures=", failures.size(), " ", failures, " core=", core, " bearing=", star)
	quit(1 if failures.size() else 0)


func _capture(label: String) -> Image:
	for frame: int in range(4):
		await process_frame
	RenderingServer.force_draw(false)
	RenderingServer.force_sync()
	var img := view.get_texture().get_image()
	img.save_png(folder.path_join(label + ".png"))
	return img
