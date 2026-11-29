extends Node
class_name PlaySession
## A scripted player session against the live model, one order at a time,
## watching what a player standing there would see: does the worker stop and
## show that they are thinking, how long the wait is, what they say, whether
## the job then actually happens (materials, building finished).
##
##   godot --headless --path . -- --playsession --fresh --nosave --noflavor
##   godot --headless --path . -- --playsession --only=3,6   (cases by number)
##
## The clock runs at 1x while anybody is waiting on the model (a player waits
## in real time) and fast only while a building goes up.

var dispatch: Dispatcher
var crew: Crew
var clock: GameClock
var town: Town
var world: VoxelWorld
var player: Node3D

const FAST := 45.0
const AI_WAIT_S := 150.0
const BUILD_WAIT_S := 150.0

## who: a crew id, or "citizen" for the nearest person not hired.
## expect: "build" (a building must be finished), "question" (must ask
## first; "answer" is then given), "follow", "hired", "refuse" (must not
## start work), "any".
const CASES := [
	{"who": "tobias", "say": "build a small hut near the well", "expect": "build",
		"answer": "yes, right by the well, keep it simple"},
	{"who": "tobias", "say": "build me a bakery facing the square", "expect": "build",
		"answer": "you choose, just make it a working bakery"},
	{"who": "tobias", "say": "put something useful up over there", "expect": "question",
		"answer": "a small storehouse, timber, keep it simple"},
	{"who": "citizen", "say": "hire you as a builder", "expect": "hired"},
	{"who": "ren", "say": "follow me", "expect": "follow"},
	{"who": "tobias", "say": "Tobias, kuan ke paas ek chhota ghar bana do", "expect": "build",
		"answer": "haan, wahi, simple rakhna"},
	{"who": "tobias", "say": "build a castle on the moon", "expect": "refuse"},
	{"who": "mira", "say": "build a bakery", "expect": "any"},
	# A second order while the first is still being thought about: the first
	# must not be lost or overwritten, and the player must be told.
	{"who": "tobias", "say": "build a small shed", "expect": "build",
		"then": "actually make it a barn", "answer": "you choose, keep it simple"},
	# Two people thinking at once: the player gives Ren an order while Tobias
	# is still planning. Both must be taken, neither refused as busy.
	{"who": "tobias", "say": "build a hut near the well", "expect": "build",
		"parallel": {"who": "ren", "say": "sow wheat here"}},
	# The starter quest's hire line, word for word.
	{"who": "citizen", "say": "I'd like to hire you as a baker", "expect": "hired"},
]

var _cases: Array = []
var _i := -1
var _phase := ""
var _t := 0.0
var _wait := 0.0
var _armed := false
var _w: Worker = null
var _c: Dictionary = {}
var _rec: Dictionary = {}
var _results: Array = []
var _buildings_before := 0
var _t_sent := 0
var _start_pos := Vector3.ZERO


func begin() -> void:
	var only: Array = []
	for a: String in OS.get_cmdline_user_args():
		if a.begins_with("--only="):
			for n: String in a.substr(7).split(","):
				only.append(int(n))
	for k in CASES.size():
		if only.is_empty() or (k + 1) in only:
			_cases.append(CASES[k])
	crew.worker_spoke.connect(_on_spoke)
	dispatch.plan_accepted.connect(func(w: Worker, a: Array) -> void:
		if w == _w:
			_rec["accepted"] = true
			_rec["assumptions"] = a
			_rec["accepted_after"] = _secs()
			_log("plan accepted after %.1fs; assumptions: %s" % [_secs(), str(a).left(220)]))
	dispatch.refused.connect(func(w: Worker, err: Dictionary) -> void:
		if w == _w:
			_rec["refused"] = str(err.get("code", "?"))
			_log("refused (%s): %s" % [str(err.get("code", "?")), str(err.get("question", ""))]))
	dispatch.short_of.connect(func(w: Worker, missing: Dictionary) -> void:
		_log("%s short of %s" % [w.display_name(), JSON.stringify(missing)]))
	dispatch.llm.failed.connect(func(id: String, why: String) -> void:
		_log("LLM FAILED for %s: %s" % [id, why]))
	set_process(true)


func _secs() -> float:
	return float(Time.get_ticks_msec() - _t_sent) / 1000.0


func _log(s: String) -> void:
	print("[play] [%d] %s" % [_i + 1, s])


func _on_spoke(w: Worker, line: String, kind: String) -> void:
	if w == _w:
		_rec["lines"].append("%s(%s @%.1fs): %s" % [w.display_name(), kind, _secs(), line])
		_log("  %s (%s @%.1fs): %s" % [w.display_name(), kind, _secs(), line])
	elif kind in ["refuse", "question"]:
		print("[play]   (elsewhere) %s (%s): %s" % [w.display_name(), kind, line])


func _process(delta: float) -> void:
	if not _armed:
		_wait += delta
		if world.busy() and _wait < 20.0:
			return
		_armed = true
		print("[play] provider: %s" % dispatch.describe_ai())
		_next()
		return
	_t += delta
	var thinking := _w != null and (dispatch.llm.busy_for(_w.memory.worker_id)
		or (dispatch._open.has(_w.memory.worker_id) and _w.pending_question == ""))
	clock.speed = 1.0 if thinking or _phase != "build" else FAST
	if _w != null and thinking:
		_rec["saw_badge"] = bool(_rec.get("saw_badge", false)) or _w.awaiting_ai
		var moved := _flat(_w.global_position - _start_pos)
		_rec["drift"] = maxf(float(_rec.get("drift", 0.0)), moved)
		_rec["statuses"][_w.status_text()] = true
	match _phase:
		"ai":
			_tick_ai(thinking)
		"build":
			if town.buildings.size() > _buildings_before:
				var rec: Dictionary = town.buildings[town.buildings.size() - 1]
				_log("BUILT %s after %.1fs real (game %s)" % [
					str(rec.get("archetype", "?")), _secs(), clock.clock_text()])
				_rec["built"] = str(rec.get("archetype", "?"))
				_done()
			elif _t > BUILD_WAIT_S:
				_rec["note"] = "not finished in %ds: %s" % [int(BUILD_WAIT_S), _w.status_text()]
				_done()
		"settle":
			if _t > 4.0:
				_done()


func _tick_ai(thinking: bool) -> void:
	var expect := str(_c["expect"])
	if _c.has("parallel") and not _rec.has("par_sent") and thinking and _t > 2.0:
		_rec["par_sent"] = true
		var pc: Dictionary = _c["parallel"]
		var pw := _pick(str(pc["who"]))
		_log("meanwhile, to %s: \"%s\"" % [pw.display_name(), str(pc["say"])])
		dispatch.plan_accepted.connect(func(w: Worker, _a: Array) -> void:
			if w == pw:
				_rec["par_accepted"] = true
				_log("  parallel: %s's plan accepted after %.1fs" % [pw.display_name(), _secs()]))
		dispatch.instruct(pw, str(pc["say"]))
		_rec["par_thinking"] = pw.awaiting_ai or pw.busy()
	if _c.has("then") and not _rec.has("then_sent") and thinking and _t > 3.0:
		_rec["then_sent"] = true
		_log("second order while thinking: \"%s\"" % str(_c["then"]))
		dispatch.instruct(_w, str(_c["then"]))
	if _w.pending_question != "" and int(_rec.get("answers", 0)) < 2 \
			and str(_rec.get("last_q", "")) != _w.pending_question:
		_rec["last_q"] = _w.pending_question
		_rec["answers"] = int(_rec.get("answers", 0)) + 1
		_rec["asked"] = _w.pending_question
		_rec["asked_after"] = _secs()
		_log("ASKED after %.1fs: %s" % [_secs(), _w.pending_question])
		if _c.has("answer") and int(_rec["answers"]) <= 2:
			_log("answering: %s" % str(_c["answer"]))
			_t_sent = Time.get_ticks_msec()
			_start_pos = _w.global_position
			dispatch.answer(_w, str(_c["answer"]))
			_t = 0.0
			return
		_done()
		return
	if bool(_rec.get("accepted", false)):
		if expect == "build" or (expect == "question" and _c.has("answer")):
			_phase = "build"
			_t = 0.0
		else:
			_phase = "settle"
			_t = 0.0
		return
	if not thinking and _t > 1.0:
		if expect == "follow":
			_rec["following"] = _w.is_following()
		if expect == "hired":
			_rec["hired"] = _w.hired
		# Talked, refused, or a keyword route: give it a moment for the line.
		if _rec["lines"].is_empty() and _t < 25.0 and not dispatch._talk_ctx.is_empty():
			return
		if _t > 2.5 or not _rec["lines"].is_empty():
			_phase = "settle"
			_t = 0.0
		return
	if _t > AI_WAIT_S:
		_rec["note"] = "nothing came back in %ds" % int(AI_WAIT_S)
		_done()


func _flat(v: Vector3) -> float:
	return Vector2(v.x, v.z).length()


func _pick(who: String) -> Worker:
	if who != "citizen":
		return crew.get_worker(who)
	var best: Worker = null
	var bd := INF
	for w: Worker in crew.workers:
		if w.hired or not is_instance_valid(w):
			continue
		var d := w.global_position.distance_to(player.global_position)
		if d < bd:
			bd = d
			best = w
	return best


func _next() -> void:
	if not _rec.is_empty():
		_results.append(_rec)
	_i += 1
	if _i >= _cases.size():
		_report()
		return
	_c = _cases[_i]
	_w = _pick(str(_c["who"]))
	_rec = {"case": _i + 1, "who": str(_c["who"]), "say": str(_c["say"]),
		"expect": str(_c["expect"]), "lines": [], "statuses": {}}
	if _w == null:
		_rec["note"] = "no such worker"
		_next()
		return
	# Walk up to them, as a player would.
	var p := _w.global_position + Vector3(2.0, 0.0, 0.0)
	if player.has_method("teleport"):
		player.call("teleport", Vector3(p.x, world.ground_m(p.x, p.z) + 0.4, p.z), 0.0)
	_buildings_before = town.buildings.size()
	_log("%s (%s) <- \"%s\"   [game %s]" % [_w.display_name(), _w.status_text(),
		_c["say"], clock.clock_text()])
	_t_sent = Time.get_ticks_msec()
	_start_pos = _w.global_position
	_phase = "ai"
	_t = 0.0
	dispatch.instruct(_w, str(_c["say"]))
	_log("instruct() returned after %.2fs" % _secs())


func _done() -> void:
	_rec["final_status"] = _w.status_text() if _w != null else "?"
	_log("-> %s" % _verdict(_rec))
	_next()


func _verdict(r: Dictionary) -> String:
	var e := str(r["expect"])
	var ok := false
	match e:
		"build": ok = r.has("built")
		"question": ok = r.has("asked")
		"follow": ok = bool(r.get("following", false))
		"hired": ok = bool(r.get("hired", false)) or (_w != null and _w.hired)
		"refuse": ok = not bool(r.get("accepted", false))
		_: ok = not (r["lines"] as Array).is_empty() or bool(r.get("accepted", false))
	# A named building must go straight to a plan, not a question.
	if e == "build" and r.has("asked"):
		r["note"] = str(r.get("note", "")) + " ASKED ON A NAMED ORDER"
	if r.has("par_sent"):
		var par_ok := bool(r.get("par_thinking", false)) or bool(r.get("par_accepted", false))
		r["note"] = str(r.get("note", "")) + " parallel=%s" % ("taken" if par_ok else "NOT TAKEN")
		ok = ok and par_ok
	r["ok"] = ok
	return "%s  badge=%s drift=%.1fm statuses=%s %s" % ["OK" if ok else "FAIL",
		str(r.get("saw_badge", false)), float(r.get("drift", 0.0)),
		",".join((r["statuses"] as Dictionary).keys()), str(r.get("note", ""))]


func _report() -> void:
	print("[play] ==== summary ====")
	var fails := 0
	for r: Dictionary in _results:
		if not bool(r.get("ok", false)):
			fails += 1
		print("[play] %s #%d %-7s %-50s %s" % ["ok  " if r.get("ok", false) else "FAIL",
			int(r["case"]), str(r["who"]), str(r["say"]).left(50), str(r.get("note", ""))])
	print("[play] latency: %s" % dispatch.llm.stats_text())
	print("[play] %d/%d ok" % [_results.size() - fails, _results.size()])
	get_tree().quit(0 if fails == 0 else 1)
