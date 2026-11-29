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
	await _check_orbital_sun(sim)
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
	print("CITY_SKY_RESULT failures=", failures.size(), " ", failures)
	quit(1 if failures.size() else 0)


func _check_orbital_sun(sim: RefCounted) -> void:
	map.focus_site = -1
	var base_yaw: float = map.sky.sun_yaw + PI + 0.47
	var base_pitch: float = -map.sky.declination() + 0.10
	map.planet_yaw = base_yaw
	map.planet_pitch = base_pitch
	map._update_camera(1.0)
	var img: Image = await _capture("orbit_sun")
	var sun: Vector3 = map.sky.sun_world()
	var anchor: Vector3 = map.star_glare.global_position
	var star: Vector2 = map.camera.unproject_position(anchor)
	var centre: Vector2 = map.camera.unproject_position(Vector3.ZERO)
	var ray: Vector3 = map.camera.project_ray_normal(star)
	var limb: float = float(view.size.y) * 0.5 / tan(deg_to_rad(map.camera.fov * 0.5)) * tan(
		asin(map.GLOBE_RADIUS / map.camera.global_position.length()))
	var gap: float = star.distance_to(centre) - limb
	var in_frame := Rect2(Vector2.ZERO, Vector2(view.size))
	if not in_frame.has_point(star) or gap < 100.0 or ray.dot(sun) < 0.99999:
		failures.append("initial star framing or bearing")
		return
	var core: Color = img.get_pixelv(Vector2i(star))
	var inner: Color = img.get_pixelv(Vector2i(star) + Vector2i(0, 35))
	var outer: Color = img.get_pixelv(Vector2i(star) + Vector2i(0, 95))
	if core.r < 0.80 or core.g < 0.70 or inner.r < outer.r + 0.1 or outer.r < 0.07:
		failures.append("rendered star core/halo falloff: " + str([core, inner, outer]))
	print("ORBIT_STAR xy=", star, " limb_gap_px=", gap, " core=", core, " halo=", [inner, outer])
	map.sky.weather_time += 30.0
	await _capture("orbit_clouds_30s")
	map.sky.spin = 1.1
	map.planet.rotation.y = map.sky.spin
	var rotated: Image = await _capture("orbit_rotated_planet")
	var light: Vector3 = map.sun_light.global_basis.z
	if sun.dot(light) < 0.99999 or map.camera.unproject_position(map.star_glare.global_position).distance_to(star) > 0.1:
		failures.append("star moved when the surface rotated")
	if absf(rotated.get_pixelv(Vector2i(star)).r - core.r) > 0.03:
		failures.append("distant star changed radiance during spin")
	for amount: int in [30, 60, 120]:
		map.planet_yaw = base_yaw
		map.orbit(amount, 0.0)
		map._update_camera(1.0)
		var dragged: Image = await _capture("orbit_drag_%dpx" % amount)
		var projected: Vector2 = map.camera.unproject_position(map.star_glare.global_position)
		var shift: float = projected.distance_to(star)
		if map.star_glare.global_position.distance_to(anchor) > 0.1 or shift < amount * 0.8 or shift > amount * 1.6:
			failures.append("star drag angular response at %d px" % amount)
		if not in_frame.has_point(projected) or dragged.get_pixelv(Vector2i(projected)).g < 0.65:
			failures.append("star missing from rendered drag at %d px" % amount)
		print("ORBIT_DRAG input_px=", amount, " star_shift_px=", shift, " xy=", projected)
	map.planet_yaw = base_yaw
	for amount: int in [-100, 100]:
		map.zoom(amount)
		map._update_camera(1.0)
		var zoom_img: Image = await _capture("orbit_zoom_%s" % ("near" if amount < 0 else "far"))
		var point: Vector2 = map.camera.unproject_position(map.star_glare.global_position)
		var drift: float = point.distance_to(star)
		if drift > 0.2 or zoom_img.get_pixelv(Vector2i(point)).g < 0.65:
			failures.append("star parallax with zoom")
		print("ORBIT_ZOOM distance=", map.planet_distance, " drift_px=", drift)
	map.planet_distance = 13.6
	map.planet_yaw = map.sky.sun_yaw + PI + 0.76
	map.planet_pitch = base_pitch
	map._update_camera(1.0)
	await _capture("orbit_crescent")
	map.planet_distance = map.TIMELAPSE_DISTANCE
	map.planet_yaw = map.sky.sun_yaw + PI
	map.planet_pitch = -map.sky.declination()
	map._update_camera(1.0)
	var eclipse: Image = await _capture("orbit_occulted")
	var hidden_at: Vector2 = map.camera.unproject_position(map.star_glare.global_position)
	var hidden: Color = eclipse.get_pixelv(Vector2i(hidden_at))
	if hidden.r > core.r - 0.25:
		failures.append("planet did not occult the star: " + str(hidden))
	map.planet_yaw = map.sky.sun_yaw
	map._update_camera(1.0)
	await _capture("orbit_dayside")
	if not map.camera.is_position_behind(map.star_glare.global_position):
		failures.append("star followed the camera onto the dayside")
	map.planet_yaw = base_yaw
	map.planet_pitch = base_pitch
	map.set_visual_options(false, false, true)
	map._update_camera(1.0)
	var day_only: Image = await _capture("orbit_daynight_off")
	if not map.star_glare.visible or map.star_glare.global_position.normalized().dot(sun) < 0.99999:
		failures.append("sky bearing changed with day/night lighting off")
	if day_only.get_pixelv(Vector2i(star)).g < 0.65:
		failures.append("star missing from evenly lit overview")
	map.show_flat()
	map.show_planet()
	if not map.space_dome.visible or map.camera.unproject_position(map.star_glare.global_position).distance_to(star) > 0.1:
		failures.append("star moved after switching maps")
	var snapshot: Dictionary = preload("res://simulation/light_record.gd").snapshot(sim)
	map.play_timelapse([snapshot], 60.0)
	map._update_camera(1.0)
	var capital: Dictionary = snapshot.towns[0]
	var outward: Vector3 = map.planet.global_basis * map.Geo.unit_point(float(capital.lat), float(capital.lon))
	if not map.star_glare.visible or map.star_glare.global_position.normalized().dot(outward) > -0.9999:
		failures.append("replay sun no longer opposite the capital")
	map.stop_timelapse()
	map.set_visual_options(false, true, true)


func _capture(label: String) -> Image:
	for frame: int in range(4):
		await process_frame
	RenderingServer.force_draw(false)
	RenderingServer.force_sync()
	var img := view.get_texture().get_image()
	img.save_png(folder.path_join(label + ".png"))
	return img
