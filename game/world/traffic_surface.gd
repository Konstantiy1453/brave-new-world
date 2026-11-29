extends RefCounted
## A height query against the triangles that actually carry traffic, including intersections.
## Each visible district has its own index. Road geometry is static between town rebuilds.
const BIN_SIZE: float = 0.22
var cells: Dictionary = {}
var triangles: Array[Transform2D] = []
var elevations := PackedVector3Array()


func add_mesh(road: MeshInstance3D, to_local_space: Transform3D) -> void:
	var faces: PackedVector3Array = road.mesh.get_faces()
	for i: int in range(0, faces.size(), 3):
		var a: Vector3 = to_local_space * faces[i]
		var b: Vector3 = to_local_space * faces[i + 1]
		var c: Vector3 = to_local_space * faces[i + 2]
		var pa := Vector2(a.x, a.z)
		var pb := Vector2(b.x, b.z)
		var pc := Vector2(c.x, c.z)
		var frame := Transform2D(pb - pa, pc - pa, pa)
		if absf(frame.determinant()) < 0.00000001:
			continue
		var idx: int = triangles.size()
		triangles.append(frame.affine_inverse())
		elevations.append(Vector3(a.y, b.y - a.y, c.y - a.y))
		var low := Vector2i((pa.min(pb).min(pc) / BIN_SIZE).floor())
		var high := Vector2i((pa.max(pb).max(pc) / BIN_SIZE).floor())
		for z: int in range(low.y, high.y + 1):
			for x: int in range(low.x, high.x + 1):
				var key := Vector2i(x, z)
				if not cells.has(key):
					cells[key] = []
				cells[key].append(idx)


func height(at: Vector2) -> float:
	var key := Vector2i((at / BIN_SIZE).floor())
	if not cells.has(key):
		return -INF
	var top: float = -INF
	for i: int in cells[key]:
		var uv: Vector2 = triangles[i] * at
		if uv.x >= -.0001 and uv.y >= -.0001 and uv.x + uv.y <= 1.0001:
			var plane: Vector3 = elevations[i]
			top = maxf(top, plane.x + uv.x * plane.y + uv.y * plane.z)
	return top
