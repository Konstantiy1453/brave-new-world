extends SceneTree
## Order a home outside the former survey through the construction page, then reload its plot.
const Sim = preload("res://simulation/sim.gd")
const OLD_HALF := Vector2(69.0, 59.0)
const ORDER_SAVE := "user://edge-order-test.save"

var failures: Array[String] = []


func _initialize() -> void:
	create_timer(180.0).timeout.connect(func(): quit(2))
	call_deferred("_run")


func check(ok: bool, message: String) -> void:
	if not ok:
		failures.append(message)
		push_error(message)


func _run() -> void:
	var game = load("res://main.tscn").instantiate()
	root.add_child(game)
	await process_frame
	game.set_process(false)
	game.close_modal()
	var input: String = ""
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--save="):
			input = arg.trim_prefix("--save=")
	var sim = game.sim
	if input.is_empty():
		sim.new_game(260129, "capital", 1, "normal")
		var first: int = int(sim.geo.playability.pairs[0][0])
		check(sim.act("settle", {"site": first}) == "", "new settlement")
	else:
		check(sim.load_game(input) == "", "open existing save")
	if failures.is_empty():
		await _order(game)
	game.close_modal()
	root.remove_child(game)
	game.free()
	print("DISTRICT_EXPANSION ", "PASS" if failures.is_empty() else failures)
	quit(0 if failures.is_empty() else 1)


func _order(game) -> void:
	var sim = game.sim
	var site: int = int(sim.state.settlements[0].region)
	game.selected = site
	var map = game.map
	map.setup(sim.geo)
	map.sync_state(sim.state)
	while map.atlas_refining:
		await process_frame
	await map.show_region(site)
	var span := Vector2(map.field_width, map.field_depth)
	check(span.is_equal_approx(OLD_HALF * 3.0), "standard construction survey width and depth")
	var before: Array = sim.state.world.regions[site].plots.duplicate(true)
	game.build_category = "all"
	game.build_selected = "habitat"
	game.open_page("build")
	await process_frame
	var menu: OptionButton = game.modal_box.find_child("Plot_habitat", true, false)
	var choices: Array = sim.plot_choices(site, "habitat")
	check(
		menu != null and menu.item_count == choices.size(),
		"selectable residential plots in construction UI"
	)
	if menu == null:
		return
	var chosen: int = -1
	for i in range(choices.size()):
		var id: int = choices[i].index
		var at: Vector2 = map.plot_lot(site, id, "habitat").pos
		if (
			(absf(at.x) > OLD_HALF.x or absf(at.y) > OLD_HALF.y)
			and menu.get_item_text(i).contains("外围用地")
		):
			chosen = id
			menu.select(i)
			menu.item_selected.emit(i)
			break
	check(chosen >= 0, "edge parcel is named in the residential menu and lies beyond the old field")
	if chosen < 0:
		return
	await process_frame
	var lot: Dictionary = map.plot_lot(site, chosen, "habitat")
	for side_x in [-1, 1]:
		for side_z in [-1, 1]:
			var corner: Vector2 = (
				lot.pos
				+ (Vector2(side_x, side_z) * Vector2(lot.size) * .5).rotated(-float(lot.yaw))
			)
			check(map._road_is_dry(corner), "house footprint on dry ground")
	check(
		game.build_plots.get("habitat", -1) == chosen, "construction UI retained the selected plot"
	)
	var order: Button = game.modal_box.find_child("BuildSelected", true, false)
	check(order != null and not order.disabled, "house order enabled")
	if order == null or order.disabled:
		return
	var count: int = sim.settlement(site).buildings.size()
	order.pressed.emit()
	await process_frame
	var buildings: Array = sim.settlement(site).buildings
	check(
		buildings.size() == count + 1 and buildings[-1].plot == chosen,
		"order occupies the selected edge parcel"
	)
	if buildings.size() != count + 1:
		return
	var uid: int = buildings[-1].uid
	var shown := false
	for model in map.buildings_root.get_children():
		if model.get_meta("building_uid", -1) == uid:
			shown = Vector2(model.position.x, model.position.z).distance_to(lot.pos) < .001
	check(shown, "construction site is drawn on the chosen plot")
	var lane: Vector2 = map._road_point(Vector2(lot.slot.x, lot.lane))
	check(map.town_streets.driving_half_width(lane) > 0.0, "access road reaches the new plot")
	check(sim.save_game(ORDER_SAVE) == "", "save after building")
	var reopened = Sim.new()
	check(reopened.load_game(ORDER_SAVE) == "", "reopen built parcel")
	if not reopened.state.is_empty():
		check(
			reopened.state.world.regions[site].plots == before,
			"reload preserves every plot record and index"
		)
		check(
			reopened.settlement(site).buildings[-1].plot == chosen,
			"reload preserves the building on the edge"
		)
	print(
		(
			"EDGE_ORDER day=%s region=%d plot=%d pos=%s span=%s plot_count=%d"
			% [sim.state.day, site, chosen, lot.pos, span, before.size()]
		)
	)
