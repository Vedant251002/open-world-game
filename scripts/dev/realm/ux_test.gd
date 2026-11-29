extends Node
## Offline checks for the player-experience pass: corrections said mid-think,
## the AVAILABLE list matching the tools sent, the sickness grace period, the
## village -> town -> city goal line, and the thinking hint.
## Run with:  godot --headless --path . -- --realmtest=ux --nosave --offline

var town: Town
var clock: GameClock
var crew: Crew
var dispatch: Dispatcher
var realm: Realm
var farm: Farm

const HS := preload("res://scripts/realm/health.gd")

var _fails := 0
var _checks := 0


func begin() -> void:
	await get_tree().process_frame
	await _run()
	print("[ux_test] %d checks, %d failed" % [_checks, _fails])
	get_tree().quit(1 if _fails > 0 else 0)


func _ok(cond: bool, what: String) -> void:
	_checks += 1
	if not cond:
		_fails += 1
		printerr("[ux_test] FAIL: %s" % what)
	else:
		print("[ux_test] ok: %s" % what)


func _run() -> void:
	# --- corrections ----------------------------------------------------------
	_ok(Dispatcher.is_correction("actually, make it a barn"), "\"actually...\" is a correction")
	_ok(Dispatcher.is_correction("no, make it a barn"), "\"no, ...\" is a correction")
	_ok(Dispatcher.is_correction("make it a barn instead"), "\"... instead\" is a correction")
	_ok(not Dispatcher.is_correction("build a barn"), "a plain order is not a correction")
	_ok(not Dispatcher.is_correction("wait here"), "\"wait here\" is not a correction")
	var m1 := Dispatcher.merge_correction("build a bakery near the well", "no, make it a barn")
	_ok(m1 == "build a barn near the well", "the building is swapped, the place kept: %s" % m1)
	var m2 := Dispatcher.merge_correction("build a hut", "actually, make it bigger")
	_ok(m2 == "build a hut, make it bigger", "a non-building correction is added on: %s" % m2)

	var tob := crew.get_worker("tobias")
	var heard: Array[String] = []
	dispatch.plan_accepted.connect(func(w: Worker, _a: Array) -> void:
		if w == tob:
			heard.append("plan"))
	# A pending order with a reply still out (faked: the offline library
	# answers inside the call, so nothing is ever really in flight here).
	var plot: Plot = null
	for p: Plot in realm.village.plots:
		if not p.reserved and not town.built_fronts.has(p.id):
			plot = p
			break
	dispatch._open["tobias"] = {"worker": tob, "instruction": "build a bakery near the well",
		"plot": plot, "since_ms": Time.get_ticks_msec(), "routine": false, "answered": false}
	if plot != null:
		plot.reserved = true
	tob.begin_awaiting(null)
	dispatch.llm._busy["tobias"] = true
	var said: Array[String] = []
	tob.said.connect(func(_w: Worker, line: String, _k: String) -> void: said.append(line))
	dispatch.spoke.connect(func(w: Worker, line: String, _k: String) -> void:
		if w == tob:
			said.append(line))
	dispatch.instruct(tob, "no, make it a barn")
	var job: Dictionary = dispatch._open.get("tobias", {})
	_ok(str(job.get("superseded_by", "")) == "build a barn near the well",
		"a correction while thinking replaces the pending order: %s" % str(job.get("superseded_by", "")))
	_ok(tob.awaiting_ai, "the worker is still thinking (not refused)")
	# The stale reply lands: it is thrown away and the merged order planned.
	dispatch.llm._busy.erase("tobias")
	dispatch._on_plan_ready("tobias", {"kind": "talk", "worker_line": "stale"})
	var t_end := Time.get_ticks_msec() + 8000
	while Time.get_ticks_msec() < t_end and heard.is_empty() and not tob.busy():
		await get_tree().process_frame
	print("[ux_test] after correction: open=%s busy=%s status=%s said=%s" % [
		str(dispatch._open.get("tobias", {}).get("instruction", "-")), str(tob.busy()), tob.status_text(), str(said)])
	_ok(not heard.is_empty() or tob.busy(),
		"the merged order was planned (plan=%s, busy=%s)" % [str(heard), str(tob.busy())])

	# --- AVAILABLE == tools -------------------------------------------------
	for role_id: String in ["builder", "farmer", "shopkeeper"]:
		var role: Role = crew.roles.get_role(role_id)
		var allowed: Array = []
		if role != null and role.id != "builder":
			for c: String in role.ready_capabilities():
				allowed.append(c)
		var tools := PlanSchema.tools_for(1, allowed)
		var tool_names: Array[String] = []
		for t: Variant in tools:
			var n := str(((t as Dictionary)["function"] as Dictionary)["name"])
			if n != "reply" and n != "ask":
				tool_names.append(n)
		var listed := Steps.offered(1, allowed, false)
		tool_names.sort()
		listed.sort()
		_ok(tool_names == listed, "%s: AVAILABLE lists exactly the tools sent (%d)" % [role_id, listed.size()])
		var mem := tob.memory
		var sys := Prompt.system(mem, {"tier": 1, "role": role}, true)
		var leaked := ""
		for v: String in Steps.all():
			if v not in listed and sys.find("\n%s(" % v) >= 0:
				leaked = v
				break
		_ok(leaked == "", "%s: the tool prompt promises no verb it cannot call (%s)" % [role_id, leaked])

	# --- Tobias does not question everything ----------------------------------
	var sys_t := Prompt.system(tob.memory, {"tier": 1, "role": tob.role}, true)
	_ok(sys_t.find("before nearly every job") < 0, "Tobias's prompt no longer says he asks before every job")
	_ok(sys_t.find("A named building or job is never vague") >= 0, "the rules say a named building goes straight to a plan")

	# --- sickness grace -------------------------------------------------------
	var hl: Node = realm.system("Health")
	_ok(hl != null, "health system present")
	if hl != null:
		_ok(HS.in_grace(1) and HS.in_grace(HS.GRACE_DAYS - 1) and not HS.in_grace(HS.GRACE_DAYS),
			"no outbreak on its own before day %d" % HS.GRACE_DAYS)
		var sick: Dictionary = hl.get("sick")
		sick.clear()
		for d in range(1, HS.GRACE_DAYS):
			hl.call("on_day", d)
		_ok(sick.is_empty(), "nobody fell ill in the grace days (%d sick)" % sick.size())
		_ok(HS.severity_for(HS.GRACE_DAYS) < 1.0 and HS.severity_for(HS.SOFT_UNTIL_DAY) == 1.0,
			"early cases are milder")
		var before := sick.size()
		hl.call("on_day", HS.GRACE_DAYS + 1)
		_ok(sick.size() - before <= HS.MAX_NEW_PER_DAY, "at most %d new cases a night" % HS.MAX_NEW_PER_DAY)
		sick.clear()

	# --- progression ----------------------------------------------------------
	var prog: Progression = get_parent().get("progression")
	_ok(prog != null, "progression present")
	if prog != null:
		var line := prog.next_goal_line()
		_ok(line.begins_with("Next: Village") or line.begins_with("Ready"), "a next-goal line: %s" % line)
		_ok(line.find("buildings raised") >= 0 or prog.built_by_crew() >= Progression.TIER_MIN_BUILT[2],
			"the goal names the buildings still to raise")
		_ok(prog.status_line().find("people") >= 0, "status line: %s" % prog.status_line())
		_ok(prog.rank_progress() >= 0.0 and prog.rank_progress() <= 1.0, "rank bar stays in 0..1")
		var tier0 := town.tier
		_ok(not town.try_advance() or prog.built_by_crew() >= 2, "no rank-up before the crew has built")
		town.tier = tier0

	# --- the wait -------------------------------------------------------------
	var ren := crew.get_worker("ren")
	ren.begin_awaiting(null)
	ren.await_text = "sow wheat in the field"
	_ok(ren.thinking_hint() != "" and ren.thinking_seconds() >= 0, "thinking hint: %s" % ren.thinking_hint())
	ren.awaiting_ai = false
	ren.await_text = ""

	# --- the tutorial's hire line is a hire -----------------------------------
	var cit: Worker = null
	for w: Worker in crew.workers:
		if not w.hired:
			cit = w
			break
	if cit != null:
		dispatch.instruct(cit, "I'd like to hire you as a baker")
		for _i in 3:
			await get_tree().process_frame
		_ok(cit.hired and cit.role != null and cit.role.id == "cook",
			"\"I'd like to hire you as a baker\" hires them (role %s)" % (cit.role.id if cit.role != null else "-"))
