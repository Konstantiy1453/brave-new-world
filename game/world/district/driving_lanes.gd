extends RefCounted
## Converts a centreline through the live road network to a trip on one side of its asphalt.
const Plan = preload("res://world/district/district_plan.gd")
const STRAIGHT_STEP: float = 0.9
const BEND_RADIUS: float = 7.0 * Plan.UNIT
const STOP_SETBACK: float = 10.0 * Plan.UNIT


## Remove shared approaches and centreline points that would send the car past its
## destination and immediately back along the same road.
static func _route(points: PackedVector2Array) -> PackedVector2Array:
	var route := PackedVector2Array()
	for p: Vector2 in points:
		var previous: int = route.find(p)
		if previous >= 0:
			route.resize(previous + 1)
			continue
		while route.size() >= 2:
			var a: Vector2 = route[-1] - route[-2]
			var b: Vector2 = p - route[-1]
			if absf(a.normalized().cross(b.normalized())) > .001:
				break
			route.resize(route.size()-1)
		route.append(p)
	return route


static func _right(h: Vector2) -> Vector2:
	return Vector2(-h.y, h.x)


## Resample the already surveyed road in world coordinates before taking its normal.
## A bend or coastal deviation of the road consequently carries every lane with it.
static func build(points: PackedVector2Array, warp: Callable, paving: Callable, outer: bool) -> PackedVector2Array:
	var route: PackedVector2Array = _route(points)
	if route.size() < 2:
		return PackedVector2Array()
	var centres := PackedVector2Array()
	for i: int in range(route.size()-1):
		var a: Vector2 = route[i]
		var b: Vector2 = route[i+1]
		var n: int = maxi(1, ceili(a.distance_to(b) / STRAIGHT_STEP))
		for k: int in range(n):
			var p: Vector2 = warp.call(a.lerp(b, float(k) / n))
			if centres.is_empty() or centres[-1].distance_squared_to(p) > .000001:
				centres.append(p)
	var last: Vector2 = warp.call(route[-1])
	if centres.is_empty() or centres[-1].distance_squared_to(last) > .000001:
		centres.append(last)
	if centres.size() < 2:
		return PackedVector2Array()
	var offsets := PackedFloat32Array()
	for i: int in range(centres.size()-1):
		var a: Vector2 = centres[i]
		var b: Vector2 = centres[i+1]
		var half: float = paving.call((a+b)*.5, a.direction_to(b))
		if half <= 0.0:
			return PackedVector2Array()
		var offset: float = half * .44
		if half > 6.0 * Plan.UNIT:
			offset = (1.5 if outer else .5) * Plan.ARTERIAL_LANE_M * Plan.UNIT
		offsets.append(offset)
	# Enter the inner lane for the return manoeuvre, leaving steering room at the kerb.
	for i: int in [0, offsets.size()-1]:
		offsets[i] = minf(offsets[i], .5 * Plan.ARTERIAL_LANE_M * Plan.UNIT)
	# Move into the surviving lane on the wide approach before the carriageway narrows.
	# Sweep in both directions so the opposite trip waits until the road has widened.
	for pass_index: int in range(2):
		for k: int in range(1, offsets.size()):
			var i: int = k if pass_index == 0 else offsets.size() - 1 - k
			var adjacent: int = i - 1 if pass_index == 0 else i + 1
			var available: float = maxf(0.0, centres[i].distance_to(centres[i+1]) - .32)
			offsets[i] = minf(offsets[i], offsets[adjacent] + .18 * available)
	var shifted := PackedVector2Array()
	var first_dir: Vector2 = centres[0].direction_to(centres[1])
	var last_dir: Vector2 = centres[-2].direction_to(centres[-1])
	shifted.append(centres[0] + _right(first_dir)*offsets[0])
	for i: int in range(1, centres.size()-1):
		var incoming: Vector2 = centres[i-1].direction_to(centres[i])
		var outgoing: Vector2 = centres[i].direction_to(centres[i+1])
		var a: Vector2 = centres[i] + _right(incoming)*offsets[i-1]
		var b: Vector2 = centres[i] + _right(outgoing)*offsets[i]
		var junction: Vector2 = (a + b) * .5
		var cross: float = incoming.cross(outgoing)
		if absf(cross) > .16:
			junction = a + incoming * ((b-a).cross(outgoing) / cross)
		shifted.append(junction)
	shifted.append(centres[-1] + _right(last_dir)*offsets[-1])
	var path: PackedVector2Array = _rounded(shifted)
	# Set back along the whole route, even when the final tessellation segment is short.
	var total: float = 0.0
	for i: int in range(1,path.size()):
		total += path[i].distance_to(path[i-1])
	for end: int in range(2):
		var stop: float = minf(STOP_SETBACK, total * .22)
		while path.size() > 2 and path[0].distance_to(path[1]) < stop:
			stop -= path[0].distance_to(path[1])
			path.remove_at(0)
		path[0] = path[0].move_toward(path[1], stop)
		path.reverse()
	return path


## Bezier fillets are tangent to both approaches. Limit the trim on short adjacent
## links so two fillets never overlap or reverse the direction of travel.
static func _rounded(points: PackedVector2Array) -> PackedVector2Array:
	var result := PackedVector2Array([points[0]])
	for i: int in range(1, points.size()-1):
		var p: Vector2 = points[i]
		var incoming: Vector2 = points[i-1].direction_to(p)
		var outgoing: Vector2 = p.direction_to(points[i+1])
		if incoming.dot(outgoing) > .997:
			result.append(p)
			continue
		var trim: float = minf(BEND_RADIUS, .47 * minf(p.distance_to(points[i-1]), p.distance_to(points[i+1])))
		var start: Vector2 = p - incoming * trim
		var finish: Vector2 = p + outgoing * trim
		var samples: int = maxi(3, ceili(absf(incoming.angle_to(outgoing)) / deg_to_rad(5.0)))
		for k: int in range(samples+1):
			var t: float = float(k)/samples
			result.append(start.lerp(p,t).lerp(p.lerp(finish,t),t))
	result.append(points[-1])
	return result


## Continue from the previous endpoint on the same carriageway. On a return errand
## the two lane centres form the diameter of a U-turn with the incoming tangent.
static func join(first: PackedVector2Array, second: PackedVector2Array) -> PackedVector2Array:
	if first.size() < 2:
		return second
	if second.size() < 2:
		return first
	var start: Vector2 = first[-1]
	var finish: Vector2 = second[0]
	var incoming: Vector2 = first[-2].direction_to(start)
	var outgoing: Vector2 = finish.direction_to(second[1])
	var path: PackedVector2Array = first.duplicate()
	if start.distance_to(finish) > .001:
		if incoming.dot(outgoing) < -.95:
			var half: float = .5 * start.distance_to(finish)
			var reach: float = maxf(0.0, 3.1 * Plan.UNIT - half)
			var advance: float = reach * 3.1
			var across: Vector2 = finish.direction_to(start)
			var a: Vector2 = start + across * reach + incoming * advance
			var b: Vector2 = finish - across * reach + incoming * advance
			if reach > .001:
				for k: int in range(1,10):
					path.append(start.bezier_interpolate(start+incoming*advance*.52, a-incoming*advance*.52, a, k/9.0))
			var centre: Vector2 = (a+b)*.5
			var spoke: Vector2 = a-centre
			var turn: float = PI if _right(spoke).dot(incoming) > 0.0 else -PI
			for k: int in range(1,36):
				path.append(centre+spoke.rotated(turn * float(k)/36.0))
			if reach > .001:
				for k: int in range(9):
					path.append(b.bezier_interpolate(b+outgoing*advance*.52, finish-outgoing*advance*.52, finish, k/9.0))
		else:
			var arm: float = start.distance_to(finish) * .4
			for k: int in range(1,16):
				var t: float = float(k)/16
				path.append(start.bezier_interpolate(start+incoming*arm, finish-outgoing*arm, finish, t))
	path.append_array(second)
	return path
