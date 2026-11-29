extends SceneTree
## Bake screen-space LOD indices from the same district mesh used for close views.
## Run with the Godot editor binary, --headless --path game --script res://tests/art/bake_district_lods.gd.

const Art = preload("res://world/district/district_art.gd")
const Plan = preload("res://world/district/district_plan.gd")


func _initialize() -> void:
	var kinds: Array = Plan.REVIEWED_M.keys() + ["vehicle_bus", "vehicle_truck", "vehicle_van"]
	for kind: String in kinds:
		if not _bake(kind):
			push_error("Could not bake district LODs for " + kind)
			quit(1)
			return
	quit(0)


func _bake(kind: String) -> bool:
	var original_path := Art.DIR + "meshes/" + kind + ".res"
	var path := original_path
	if kind in Art.CROPPED:
		path = Art.DIR + "cropped/" + kind + ".res"
	var source: ArrayMesh = load(path)
	if source == null:
		return false
	var prepared := ImporterMesh.new()
	for index in range(source.get_surface_count()):
		prepared.add_surface(
			source.surface_get_primitive_type(index), source.surface_get_arrays(index), [], {},
			source.surface_get_material(index), source.surface_get_name(index)
		)
	prepared.generate_lods(25.0, 60.0, [])
	var result := prepared.get_mesh()
	if result == null or not result.get_aabb().is_equal_approx(source.get_aabb()):
		return false
	if kind in Art.CROPPED:
		var uncropped: ArrayMesh = load(original_path)
		result.set_meta("uncropped_bounds", uncropped.get_aabb())
	var uid := ResourceLoader.get_resource_uid(path)
	if ResourceSaver.save(result, path, ResourceSaver.FLAG_COMPRESS) != OK:
		return false
	if uid != ResourceUID.INVALID_ID and ResourceSaver.set_uid(path, uid) != OK:
		return false
	var levels := 0
	for index in range(prepared.get_surface_count()):
		levels += prepared.get_surface_lod_count(index)
	print(kind, ": ", levels, " surface LODs")
	return levels > 0
