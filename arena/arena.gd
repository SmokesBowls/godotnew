extends Node3D
## Gameplay arena: one permanent test encounter. A flat floor with collision, the player character and the
## enemies of the arena scene document, and a HUD showing HP, STAM, MP and TP.
##
## Godot presents and requests; EngAIn decides. Every number shown comes from EngAIn's snapshot
## (GET /snapshot/peek). Attack and End turn go to POST /command through EngAIn's gateway (AP rules, loaded
## SheetSmith Test Bench values) and run at the next tick boundary. Reset encounter re-activates the arena scene
## through signed POST /scene/activate, which restores every pool; a loaded Test Bench stays loaded.
## Movement is local presentation only: positions are not sent to EngAIn (it has no range rules yet).
##
## Launch: python3 integration/engain/arena.py run   (in unified-codex-prototype; builds the scene document)
## Env: ENGAIN_ARENA_SCENE (scene document JSON), ENGAIN_RUNTIME_URL, ENGAIN_ACTIVATOR_CLIENT_ID/_KEY_FILE.
## Self-test (headless, used by tests/arena_check.py): add `-- --arena-selftest`.

const RuntimeLink := preload("res://scripts/EngAInRuntimeLink.gd")
const POLL_SECONDS := 0.3
const SPEED := 5.0
const GRAVITY := 9.8
## Gameplay commands go in as an AI-tier actor: enough to act, not enough to change Test Bench values.
const ACTOR := {"reality_mode": "DRAFT", "actor_authority_tier": 1, "actor_id": "arena-tester"}
## [label, pool]; "" is the entity's own health.
const POOLS := [["HP", ""], ["STAM", "resource.stamina"], ["MP", "resource.mp"], ["TP", "resource.tp"]]

var link: Node
var scene_doc: Dictionary = {}
var arena: Dictionary = {}
var order: Array = []            # entity ids in scene-document order (player first)
var bodies: Dictionary = {}      # entity id -> PhysicsBody3D
var tags: Dictionary = {}        # entity id -> Label3D
var meshes: Dictionary = {}      # entity id -> MeshInstance3D
var entities: Dictionary = {}    # latest snapshot entities ({} while the arena scene is not active)
var scene_active := false
var actor_id := ""
var target_id := ""
var player: CharacterBody3D
var camera: Camera3D
var hud_bench: Label
var hud_status: Label
var hud_log: Label
var _log_lines: Array = []
var _events_seen := 0
var last_resolution: Dictionary = {}  # the last attack EngAIn resolved (display and self-test only)
var _polling := false


func _ready() -> void:
	link = RuntimeLink.new()
	add_child(link)
	_build_environment()
	_build_hud()
	var problem := _load_scene_doc()
	if not problem.is_empty():
		hud_status.text = problem
		if OS.get_cmdline_user_args().has("--arena-selftest"):
			print("ARENA_RESULT " + JSON.stringify({"checks": [["scene_document", false, problem]]}))
			get_tree().quit(1)
		return
	_build_combatants()
	if OS.get_cmdline_user_args().has("--arena-selftest"):
		_selftest.call_deferred()
		return
	var timer := Timer.new()
	timer.wait_time = POLL_SECONDS
	timer.autostart = true
	timer.timeout.connect(refresh)
	add_child(timer)
	refresh()


func _load_scene_doc() -> String:
	var path := OS.get_environment("ENGAIN_ARENA_SCENE")
	if path.is_empty() or not FileAccess.file_exists(path):
		return "No arena scene document (ENGAIN_ARENA_SCENE='%s'). Launch with integration/engain/arena.py run." % path
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	if not parsed is Dictionary or not parsed.get("arena") is Dictionary or not parsed.get("entities") is Array:
		return "Not an arena scene document: " + path
	scene_doc = parsed
	arena = parsed["arena"]
	return ""


# ── World ─────────────────────────────────────────────────────────────────

func _build_environment() -> void:
	var world := WorldEnvironment.new()
	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.15, 0.17, 0.21)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.55, 0.55, 0.6)
	world.environment = env
	add_child(world)
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-55, 30, 0)
	add_child(sun)
	var floor_body := StaticBody3D.new()
	floor_body.name = "Floor"
	var box := BoxShape3D.new()
	box.size = Vector3(40, 1, 40)
	var shape := CollisionShape3D.new()
	shape.shape = box
	shape.position.y = -0.5
	floor_body.add_child(shape)
	var mesh := MeshInstance3D.new()
	var box_mesh := BoxMesh.new()
	box_mesh.size = box.size
	mesh.mesh = box_mesh
	mesh.position.y = -0.5
	mesh.material_override = _material(Color(0.34, 0.36, 0.32))
	floor_body.add_child(mesh)
	add_child(floor_body)
	camera = Camera3D.new()
	add_child(camera)


func _build_combatants() -> void:
	var placements: Dictionary = arena.get("placements", {})
	for ent in scene_doc["entities"]:
		var eid := str(ent.get("entity_id"))
		var is_player: bool = eid == str(arena.get("player"))
		var body: PhysicsBody3D = CharacterBody3D.new() if is_player else StaticBody3D.new()
		body.name = eid.replace(".", "_")
		var capsule := CapsuleShape3D.new()
		capsule.radius = 0.4
		capsule.height = 1.8
		var shape := CollisionShape3D.new()
		shape.shape = capsule
		shape.position.y = 0.9
		body.add_child(shape)
		var mesh := MeshInstance3D.new()
		var capsule_mesh := CapsuleMesh.new()
		capsule_mesh.radius = capsule.radius
		capsule_mesh.height = capsule.height
		mesh.mesh = capsule_mesh
		mesh.position.y = 0.9
		body.add_child(mesh)
		var tag := Label3D.new()
		tag.billboard = BaseMaterial3D.BILLBOARD_ENABLED
		tag.position.y = 2.4
		tag.font_size = 48
		tag.pixel_size = 0.01
		tag.outline_size = 8
		body.add_child(tag)
		var p: Variant = placements.get(eid, [0, 0, 0])
		body.position = Vector3(float(p[0]), float(p[1]), float(p[2])) if p is Array and p.size() == 3 else Vector3.ZERO
		add_child(body)
		order.append(eid)
		bodies[eid] = body
		tags[eid] = tag
		meshes[eid] = mesh
		if is_player:
			player = body
	actor_id = str(arena.get("player"))
	target_id = _next_id(actor_id, actor_id)
	_update_view()


func _material(color: Color) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = color
	return m


func _physics_process(delta: float) -> void:
	if player == null:
		return
	var x := float(Input.is_physical_key_pressed(KEY_D) or Input.is_key_pressed(KEY_RIGHT)) \
		- float(Input.is_physical_key_pressed(KEY_A) or Input.is_key_pressed(KEY_LEFT))
	var z := float(Input.is_physical_key_pressed(KEY_S) or Input.is_key_pressed(KEY_DOWN)) \
		- float(Input.is_physical_key_pressed(KEY_W) or Input.is_key_pressed(KEY_UP))
	var move := Vector3(x, 0, z).normalized() * SPEED
	player.velocity.x = move.x
	player.velocity.z = move.z
	player.velocity.y = 0.0 if player.is_on_floor() else player.velocity.y - GRAVITY * delta
	player.move_and_slide()
	camera.position = player.position + Vector3(0, 9, 9)
	camera.look_at(player.position + Vector3(0, 1, 0))


# ── HUD ───────────────────────────────────────────────────────────────────

func _build_hud() -> void:
	var layer := CanvasLayer.new()
	add_child(layer)
	var panel := PanelContainer.new()
	panel.position = Vector2(10, 10)
	layer.add_child(panel)
	var box := VBoxContainer.new()
	panel.add_child(box)
	box.add_child(_label("GAMEPLAY ARENA — test only. Numbers come from EngAIn; arena values are placeholders."))
	hud_bench = _label("")
	box.add_child(hud_bench)
	hud_status = _label("Waiting for EngAIn…")
	box.add_child(hud_status)
	var row := HBoxContainer.new()
	box.add_child(row)
	for spec in [["Attack [F]", attack], ["End turn [Enter]", end_turn], ["Reset encounter [R]", reset_encounter],
			["Next target [Tab]", cycle_target], ["Act as [Q]", cycle_actor]]:
		var button := Button.new()
		button.text = spec[0]
		button.focus_mode = Control.FOCUS_NONE  # keep arrow keys and Enter for the arena
		button.pressed.connect(spec[1])
		row.add_child(button)
	box.add_child(_label("Move: WASD / arrow keys (local only)."))
	hud_log = _label("")
	hud_log.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	hud_log.custom_minimum_size.x = 700
	box.add_child(hud_log)


func _label(text: String) -> Label:
	var label := Label.new()
	label.text = text
	return label


func _unhandled_input(event: InputEvent) -> void:
	if not event is InputEventKey or not event.pressed or event.echo:
		return
	match event.keycode:
		KEY_F: attack()
		KEY_ENTER, KEY_KP_ENTER: end_turn()
		KEY_R: reset_encounter()
		KEY_TAB: cycle_target()
		KEY_Q: cycle_actor()


func _log(line: String) -> void:
	print("[ARENA] " + line)
	_log_lines.append(line)
	_log_lines = _log_lines.slice(-8)
	hud_log.text = "\n".join(_log_lines)


# ── EngAIn state ──────────────────────────────────────────────────────────

## Read EngAIn's snapshot (non-consuming peek) and redraw.
func refresh() -> void:
	if _polling:
		return
	_polling = true
	var result: Dictionary = await link.peek()
	_polling = false
	if result.code != 200 or not result.body is Dictionary:
		hud_status.text = "EngAIn runtime not reachable at %s (code %s)" % [link.runtime_url, result.code]
		return
	var payload: Dictionary = result.body.get("payload", {}) if result.body.get("payload") is Dictionary else {}
	var stamp: Variant = payload.get("scene_activation")
	scene_active = stamp is Dictionary and str(stamp.get("scene_id")) == str(arena.get("runtime_scene_id"))
	entities = payload.get("entities", {}) if scene_active and payload.get("entities") is Dictionary else {}
	var bench: Variant = payload.get("gameplay_test_bench")
	hud_bench.text = ("Test Bench: %s  revision %s" % [bench.get("config_id"), bench.get("revision")]) \
		if bench is Dictionary else "Test Bench: none loaded (no TP capacity, no action costs)"
	var events: Array = payload.get("events", []) if payload.get("events") is Array else []
	if events.size() < _events_seen:
		_events_seen = 0
	for i in range(_events_seen, events.size()):
		var e: Variant = events[i]
		if e is Dictionary and str(e.get("type", "")).begins_with("gameplay/") and e.get("type") != "gameplay/test_bench_applied":
			if e.get("type") == "gameplay/attack_resolved" and e.get("resolution") is Dictionary:
				last_resolution = e
			_log(_describe(e))
	_events_seen = events.size()
	_update_view()


func _describe(e: Dictionary) -> String:
	match str(e.get("type")):
		"gameplay/action":
			return "EngAIn: %s %s, spent %s" % [e.get("actor"), e.get("action_id"), e.get("spent")]
		"gameplay/action_refused":
			return "EngAIn refused at the tick: %s %s: %s" % [e.get("actor"), e.get("action_id"), e.get("reasons")]
		"gameplay/turn_advance":
			return "EngAIn: turn %s begins" % _num(e.get("turn"))
		"gameplay/attack_resolved":
			var res: Dictionary = e.get("resolution", {})
			return "EngAIn: %s -> %s %s, %s damage" % [e.get("actor"), e.get("target"), res.get("outcome"),
				_num(res.get("amount"))]
	return "EngAIn: %s" % JSON.stringify(e)


func _update_view() -> void:
	if not scene_active:
		hud_status.text = "The arena encounter is not active in EngAIn. Press Reset encounter [R]."
	var lines: Array = []
	for eid in order:
		var ent: Dictionary = entities.get(eid, {})
		var down := _is_down(ent)
		var parts: Array = []
		for p in POOLS:
			parts.append("%s %s" % [p[0], _pool_text(ent, p[1])])
		var mark := (">" if eid == actor_id else " ") + ("*" if eid == target_id else " ")
		var name := str(ent.get("name", eid))
		lines.append("%s %s%s  %s" % [mark, name, "  (DOWN)" if down else "", "  ".join(parts)])
		tags[eid].text = "%s%s\n%s  %s" % [name, " (DOWN)" if down else "", parts[0], parts[3]]  # HP, TP; HUD has all
		var color := Color(0.25, 0.45, 0.9) if eid == str(arena.get("player")) else Color(0.85, 0.25, 0.2)
		meshes[eid].material_override = _material(Color(0.4, 0.4, 0.4) if down else color)
	if scene_active:
		hud_status.text = "\n".join(lines) + "\n> acting   * target"


func _is_down(ent: Dictionary) -> bool:
	return ent.get("alive") == false or (ent.get("health") is float and ent.get("health") <= 0.0)


## "current/max" from the snapshot; "—" where EngAIn holds no such pool.
func _pool_text(ent: Dictionary, pool: String) -> String:
	if ent.is_empty():
		return "—"
	if pool.is_empty():
		return "%s/%s" % [_num(ent.get("health")), _num(ent.get("max_health"))]
	var p: Variant = (ent.get("resources", {}) as Dictionary).get(pool) if ent.get("resources") is Dictionary else null
	if not p is Dictionary:
		return "—"
	return _num(p.get("current")) + ("/" + _num(p.get("max")) if p.get("max") != null else "")


func _num(v: Variant) -> String:
	if not (v is float or v is int):
		return "—"
	return String.num(float(v), 2).trim_suffix(".0")


# ── Requests ──────────────────────────────────────────────────────────────

## Attack intent only: EngAIn validates it, resolves the damage and commits the result. The client never sends an
## amount (EngAIn's AP rules refuse one).
func attack() -> Dictionary:
	var spec: Dictionary = arena.get("basic_attack", {})
	return await _command({"command": spec.get("command", "combat/damage"), "source": actor_id,
		"target": target_id, "action_id": spec.get("action_id", "action.basic_attack")},
		"%s attacks %s" % [actor_id, target_id])


func end_turn() -> Dictionary:
	return await _command({"command": "turn/advance"}, "End turn")


## Signed re-activation of the arena scene (fresh pools), then the first turn (TP from the Test Bench).
func reset_encounter() -> Dictionary:
	var observed: Dictionary = await link.peek()
	var expected: Variant = null
	if observed.body is Dictionary and observed.body.get("payload") is Dictionary:
		expected = observed.body["payload"].get("scene_activation")
	var doc := scene_doc.duplicate(true)
	doc.erase("arena")  # presentation settings stay in Godot
	var result: Dictionary = await link.activate_scene(doc, expected)
	if result.code != 200:
		var errors: Variant = result.body.get("errors", result.body) if result.body is Dictionary else result.body
		_log("Reset refused by EngAIn (%s): %s" % [result.code, errors])
		return result
	_events_seen = 0
	_log("Encounter reset: arena scene activated (load %s)" % _num(result.body["scene_activation"].get("load_seq")))
	await _command({"command": "turn/advance"}, "First turn")
	await refresh()
	return result


func _command(body: Dictionary, what: String) -> Dictionary:
	body.merge(ACTOR)
	var result: Dictionary = await link.command(body)
	var reply: Dictionary = result.body if result.body is Dictionary else {}
	if result.code == 200:
		_log("%s: %s" % [what, reply.get("status", "ok")])
	else:
		_log("%s REFUSED (%s): %s" % [what, result.code, reply.get("reason", reply.get("errors", reply))])
	return result


func cycle_target() -> void:
	target_id = _next_id(target_id, actor_id)
	_update_view()


func cycle_actor() -> void:
	actor_id = _next_id(actor_id, "")
	if target_id == actor_id:
		target_id = _next_id(target_id, actor_id)
	_update_view()


## The id after `current` in scene order, skipping `skip`.
func _next_id(current: String, skip: String) -> String:
	var i := order.find(current)
	for step in range(1, order.size() + 1):
		var eid: String = order[(i + step) % order.size()]
		if eid != skip:
			return eid
	return current


# ── Self-test: the same requests the buttons send, against a real EngAIn runtime ─

func _selftest() -> void:
	var checks: Array = []
	var pid := str(arena.get("player"))
	var enemy_a: String = order[1]

	var r: Dictionary = await reset_encounter()
	checks.append(["reset_activates_the_arena", r.code == 200, r.body])
	var ok := await _wait_for(func(): return scene_active and _tp(pid) != null)
	checks.append(["first_turn_gives_tp_from_the_test_bench", ok and _tp(pid) == 1.0 and _tp(enemy_a) == 2.0,
		{"player": _tp(pid), "enemy": _tp(enemy_a)}])
	checks.append(["hud_shows_all_four_pools", hud_status.text.contains("HP 30/30") and hud_status.text.contains("STAM")
		and hud_status.text.contains("MP 10/10") and hud_status.text.contains("TP 1"), hud_status.text])
	var enemy_max := float(entities[enemy_a]["max_health"])

	actor_id = pid
	target_id = enemy_a
	r = await attack()
	ok = await _wait_for(func(): return not last_resolution.is_empty())
	var damage := float(last_resolution.get("resolution", {}).get("amount", -1.0)) if ok else -1.0
	ok = ok and damage > 0.0 and await _wait_for(func(): return float(entities[enemy_a]["health"]) == enemy_max - damage)
	checks.append(["attack_is_resolved_and_executed_by_engain", r.code == 200 and ok and _tp(pid) == 0.0
		and last_resolution.get("actor") == pid and last_resolution.get("target") == enemy_a,
		{"code": r.code, "resolved": last_resolution, "enemy_health": entities[enemy_a]["health"], "player_tp": _tp(pid)}])

	r = await attack()
	await _wait_for(func(): return false, 1.0)
	checks.append(["attack_without_tp_is_refused_and_changes_nothing",
		r.code == 403 and str(r.body.get("reason", "")).contains("resource.tp")
		and float(entities[enemy_a]["health"]) == enemy_max - damage, {"code": r.code, "body": r.body}])

	r = await end_turn()
	ok = await _wait_for(func(): return _tp(pid) == 1.0)
	checks.append(["end_turn_refills_tp", r.code == 200 and ok, {"player_tp": _tp(pid)}])

	actor_id = enemy_a
	target_id = pid
	var player_max := float(entities[pid]["max_health"])
	last_resolution = {}
	r = await attack()
	ok = await _wait_for(func(): return last_resolution.get("actor") == enemy_a)
	damage = float(last_resolution.get("resolution", {}).get("amount", -1.0)) if ok else -1.0
	ok = ok and await _wait_for(func(): return float(entities[pid]["health"]) == player_max - damage)
	checks.append(["an_enemy_can_act_with_its_own_tp", r.code == 200 and ok and _tp(enemy_a) == 1.0,
		{"code": r.code, "player_health": entities[pid]["health"], "enemy_tp": _tp(enemy_a)}])

	r = await reset_encounter()
	var restored := func(): return float(entities[enemy_a]["health"]) == enemy_max \
		and float(entities[pid]["health"]) == player_max and _tp(pid) == 1.0
	ok = await _wait_for(restored)
	checks.append(["reset_restores_the_encounter", r.code == 200 and ok, {"enemy": entities[enemy_a].get("health")}])

	for i in 30:
		await get_tree().physics_frame
	checks.append(["player_stands_on_the_floor", player.is_on_floor() and absf(player.position.y) < 0.05,
		{"y": player.position.y}])

	var failed := checks.filter(func(c): return not c[1]).size()
	print("ARENA_RESULT " + JSON.stringify({"checks": checks}))
	for arg in OS.get_cmdline_user_args():  # --screenshot=<png> (needs a display, not --headless)
		if arg.begins_with("--screenshot="):
			await RenderingServer.frame_post_draw
			get_viewport().get_texture().get_image().save_png(arg.trim_prefix("--screenshot="))
	get_tree().quit(1 if failed else 0)


func _tp(eid: String) -> Variant:
	var res: Variant = entities.get(eid, {}).get("resources")
	var p: Variant = (res as Dictionary).get("resource.tp") if res is Dictionary else null
	return float(p["current"]) if p is Dictionary and p.get("current") != null else null


func _wait_for(condition: Callable, seconds: float = 10.0) -> bool:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000)
	while Time.get_ticks_msec() < deadline:
		await refresh()
		if condition.call():
			return true
		await get_tree().create_timer(0.15).timeout
	return false
