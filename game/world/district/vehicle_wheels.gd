extends RefCounted
## Split one authored tyre and hub from the reviewed model. All of the car's actual wheels
## share this two-surface mesh, with independent suspension travel and the original finishes.
static func split(mesh: ArrayMesh, rubber_material: Material, rim_material: Material) -> Dictionary:
	var contacts := PackedVector3Array()
	var rubber: int = mesh.surface_find_by_name("rubber")
	var rim: int = mesh.surface_find_by_name("rim")
	var vertices: PackedVector3Array = mesh.surface_get_arrays(rubber)[Mesh.ARRAY_VERTEX]
	var bounds := mesh.get_aabb()
	var axles: Array = []
	for point: Vector3 in vertices:
		if point.y > bounds.position.y + bounds.size.y * .0005:
			continue
		var found: bool = false
		for axle: Dictionary in axles:
			if signf(point.x - bounds.get_center().x) == signf(axle.first.x - bounds.get_center().x) and absf(point.z - axle.first.z) < bounds.size.z * .025:
				axle.lo = (axle.lo as Vector3).min(point)
				axle.hi = (axle.hi as Vector3).max(point)
				found = true
				break
		if not found:
			axles.append({"first": point, "lo": point, "hi": point})
	for axle: Dictionary in axles:
		contacts.append((axle.lo + axle.hi) * .5)
	var reference: Vector3 = contacts[0]
	var wheel := ArrayMesh.new()
	for surface: int in [rubber, rim]:
		var data := MeshDataTool.new()
		data.create_from_surface(mesh, surface)
		var st := SurfaceTool.new()
		st.begin(Mesh.PRIMITIVE_TRIANGLES)
		st.set_material(rubber_material if surface == rubber else rim_material)
		for face: int in range(data.get_face_count()):
			var ids := Vector3i(data.get_face_vertex(face, 0), data.get_face_vertex(face, 1), data.get_face_vertex(face, 2))
			var centre: Vector3 = (data.get_vertex(ids.x) + data.get_vertex(ids.y) + data.get_vertex(ids.z)) / 3.0
			var here := Vector2(centre.x, centre.z)
			var closest: int = 0
			var best: float = INF
			for i: int in range(contacts.size()):
				var d: float = here.distance_squared_to(Vector2(contacts[i].x, contacts[i].z))
				if d < best:
					best = d
					closest = i
			if closest != 0:
				continue
			for corner: int in range(3):
				var j: int = ids[corner]
				st.set_normal(data.get_vertex_normal(j))
				st.set_uv(data.get_vertex_uv(j))
				st.set_uv2(data.get_vertex_uv2(j))
				st.set_color(data.get_vertex_color(j))
				st.add_vertex(data.get_vertex(j) - reference)
		st.index()
		st.commit(wheel)
		wheel.surface_set_name(wheel.get_surface_count() - 1, mesh.surface_get_name(surface))
	var body: ArrayMesh = mesh.duplicate() as ArrayMesh
	body.surface_remove(maxi(rubber, rim))
	body.surface_remove(mini(rubber, rim))
	return {"body": body, "wheel": wheel, "contacts": contacts, "centre_x": bounds.get_center().x}


static func attach(parts: Dictionary, body: MeshInstance3D, source: ArrayMesh) -> void:
	body.set_meta("source_mesh", source)
	var mounts: PackedVector3Array = parts.contacts
	var wheels := MultiMeshInstance3D.new()
	wheels.name = "Wheels"
	var batch := MultiMesh.new()
	batch.transform_format = MultiMesh.TRANSFORM_3D
	batch.mesh = parts.wheel
	batch.instance_count = mounts.size()
	for i: int in range(mounts.size()):
		var opposite: bool = (mounts[i].x < parts.centre_x) != (mounts[0].x < parts.centre_x)
		batch.set_instance_transform(i, Transform3D(Basis(Vector3.UP, PI) if opposite else Basis.IDENTITY, mounts[i]))
	wheels.multimesh = batch
	wheels.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	wheels.set_meta("mounts", mounts)
	var flips := PackedByteArray()
	for mount: Vector3 in mounts:
		flips.append(int((mount.x < parts.centre_x) != (mounts[0].x < parts.centre_x)))
	wheels.set_meta("flips", flips)
	wheels.custom_aabb = source.get_aabb().grow(.1)
	body.add_child(wheels)
