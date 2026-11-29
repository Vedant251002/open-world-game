extends Node
class_name Dispatcher
## Turns a sentence into a job.
##
## The pipeline is the whole game (voxel-module-spec.md §0):
##
##   instruction -> LLM (or the offline library) -> plan
##   plan -> pre-validator -> a typed error, or a list of one to four steps
##   step -> the part of the town that already does that work
##   patch -> the stores, which either cover the bill or do not
##   patch -> the worker, who walks off and lays it down over in-game hours
##
## A plan is a short list rather than a single building because an order often
## has parts that have to happen in order — a pen has to stand before anything
## can go in it — and because the alternative, which this had, was a growing
## pile of keyword matches in instruct() that could each hear one kind of order
## and none of them hear two. See Steps for the verbs and _advance for the loop.
##
## The stores are a gate, not a counter. Nothing is started that the town
## cannot finish; a plan it cannot pay for is held whole and somebody is sent
## out to dig for what is missing, and the build begins by itself when the
## material is in. See _begin().
##
## Every error on that path is fail-closed and typed, and every typed error
## becomes a question the worker asks out loud rather than a message box. That
## is design pillar P3: failure has to be legible, and it has to be in character.

signal spoke(worker: Worker, line: String, kind: String)
signal plan_accepted(worker: Worker, assumptions: Array)
signal refused(worker: Worker, err: Dictionary)
signal status(text: String)
## A plan that is sound but unaffordable. The HUD puts the shortfall on screen;
## the worker says it out loud. Both, because this is the one refusal the player
## can actually do something about.
signal short_of(worker: Worker, missing: Dictionary)
## The player said "save" or "start over" to somebody. The text field is the
## only control in the game (pillar P1), so these are sentences too.
signal save_requested()
signal restart_requested()

var world: VoxelWorld
var village: Village
var gen: WorldGen
var town: Town
var clock: GameClock
var nav: NavGrid
var props_root: Node3D
var llm: LLM
## Everybody talking as themselves. See Conversation. Preloaded rather than
## named, so a checkout the editor has not scanned yet still finds it.
const ConversationScript := preload("res://scripts/ai/conversation.gd")
var conversation: RefCounted = ConversationScript.new()
## A line in flight: tag -> {worker, heard, situation, kind}.
var _talk_ctx: Dictionary = {}
var _talk_serial := 0
var map: MapScreen
var farm: Farm
var livestock: Livestock
var wildlife: Wildlife
var warfare: Warfare
var quick: QuickIntent
var realm: Realm
var player: Node3D
## Assigned from outside, which is why it is a setter rather than a plain field:
## a multi-step order advances when a worker finishes a step, and there is no
## other moment at which every worker is known to exist.
var crew: Crew: set = _set_crew

## worker_id -> {"worker": Worker, "instruction": String, "plot": Plot}
var _open: Dictionary = {}

## worker_id -> an accepted plan being carried out, one step at a time.
##
##   {"worker", "steps", "at", "sites", "assumptions", "plot", "instruction"}
##
## `sites` is what makes this a plan rather than a list: a step that claims
## ground records it under its id, and a later step's "into" / "in" / "near"
## resolves through here. It is the entire mechanism behind "fence the top
## corner and put the hens in it", and it is forty lines, because the steps
## themselves are all things the town already knew how to do.
var _running: Dictionary = {}

## Plans that are finished and correct but cannot be paid for yet. They sit
## here, whole, until the stores can cover them — the spec is not re-planned,
## downgraded or quietly swapped for something cheaper, because the player asked
## for a thing and is owed either that thing or a reason (pillar P3).
var _held: Array[Dictionary] = []
var _retry := 0.0

## Hires waiting on a job to be written up: role key -> the people who asked
## for it. One composition can serve several — "hire Ada and Bram as guards"
## is one job, twice.
var _pending_hires: Dictionary = {}

## The morning's orders, waiting their turn. Each hired person with a standing
## task is given it at the start of the day — one at a time, a few seconds
## apart, because five orders in one frame is five model calls in one frame,
## and the free gateway answers that with a rate limit and four fallbacks.
var _morning_queue: Array[Worker] = []
var _morning_wait := 0.0
## Orders that came from the morning rather than from you, so the plan panel
## does not go up five times before you have had breakfast; the roster and a
## toast say what everybody went off to do instead.
var _from_morning: Dictionary = {}
const MORNING_STAGGER_ONLINE := 8.0
const MORNING_STAGGER_OFFLINE := 0.4

## A goal's orders waiting to go out: {"foreman": Worker, "who": String,
## "order": String, "tries": int}. Drained a few seconds apart like the
## morning's, for the same reason.
var _goal_queue: Array[Dictionary] = []
var _goal_wait := 0.0
const GOAL_RETRY_WAIT := 6.0
## Whose goal an order belongs to: worker id -> foreman id, so a refusal or a
## finish finds its way back into the log the next round is planned from.
var _goal_orders: Dictionary = {}

## Questions a step asked the player after the plan was accepted ("where would
## you like the field?"): worker id -> the order it belongs to, so the answer
## can re-run it as answer() does for a question the planner asked.
var _asked: Dictionary = {}


func _set_crew(c: Crew) -> void:
	crew = c
	if crew == null:
		return
	if not crew.left.is_connected(_on_worker_left):
		crew.left.connect(_on_worker_left)
	for w: Worker in crew.workers:
		if not w.step_done.is_connected(_on_step_done):
			w.step_done.connect(_on_step_done)
		# A step that fails after the worker has taken it — no route to the
		# ground, the way blocked since the plan was made — ends the plan too.
		# Without this the run sits in _running waiting for a step_done that
		# cannot arrive, and the rest of the order is neither done nor refused.
		if not w.job_failed.is_connected(_on_step_failed):
			w.job_failed.connect(_on_step_failed)


## Somebody has died. Whatever they were thinking about, holding out for or in
## the middle of goes with them; left, a plan coming back for them would be
## handed to a freed body, and the plot it held would stay reserved for good.
func _on_worker_left(w: Worker) -> void:
	var id := w.memory.worker_id
	_forget_held(w)
	var job: Dictionary = _open.get(id, {})
	if not job.is_empty() and job.get("plot", null) != null:
		(job["plot"] as Plot).reserved = false
	_open.erase(id)
	_from_morning.erase(id)
	_goal_orders.erase(id)
	_asked.erase(id)
	_morning_queue.erase(w)
	for k: Variant in _pending_hires:
		(_pending_hires[k] as Array).erase(w)
	conversation.call("forget", id)


func setup(w: VoxelWorld, v: Village, g: WorldGen, t: Town, c: GameClock,
		n: NavGrid, pr: Node3D, m: MapScreen) -> void:
	world = w
	village = v
	gen = g
	town = t
	clock = c
	nav = n
	props_root = pr
	map = m

	llm = LLM.new()
	llm.name = "LLM"
	add_child(llm)

	# The fast front door, in front of the model and never instead of it.
	# It answers the handful of orders nobody could misread and hands over
	# everything else, so the model's turn is unchanged for all of it.
	quick = QuickIntent.new()
	quick.name = "QuickIntent"
	# One way to turn it off and get the old behaviour exactly: every order
	# goes to the model, as it did before this existed. Worth having while it
	# is new, because "is it the front door" is the first question to ask of
	# any order that came back wrong.
	quick.enabled = not ("--noquick" in QuickIntent.args()) \
		and OS.get_environment("DELEGATE_NO_QUICK") == ""
	add_child(quick)
	quick.decided.connect(_on_quick_decided)
	llm.plan_ready.connect(_on_plan_ready)
	llm.question_ready.connect(_on_question_ready)
	llm.failed.connect(_on_llm_failed)
	llm.answered.connect(_on_answered)
	llm.line_ready.connect(_on_line_ready)
	llm.role_ready.connect(_on_role_ready)
	llm.questions_ready.connect(_on_questions_ready)
	llm.round_ready.connect(_on_round_ready)
	llm.status.connect(func(t2: String) -> void: status.emit(t2))
	clock.day_passed.connect(_on_morning)
	# Everything the dispatcher says on a worker's behalf goes out through the
	# worker's own mouth. This signal was emitted and never connected in the
	# game itself — only the tests listened — so "I am in the middle of
	# something" and "there is nowhere left to put it" were never heard.
	spoke.connect(func(w: Worker, line: String, kind: String) -> void:
		w.speak(line, kind))


## Whether the AI is answering for real or the offline library is standing in.
func ai_online() -> bool:
	return llm != null and llm.available()


func describe_ai() -> String:
	var line := llm.describe() if llm != null else "no AI layer"
	if quick != null:
		line += "   |   " + quick.describe()
	return line


func instruct(worker: Worker, instruction: String) -> void:
	# "Tobias, build a hut": the name is who it is said to, not part of the
	# order. Left in, it reached the keyword routes and the planner as words.
	if worker != null:
		var lead := worker.display_name().to_lower()
		var low := instruction.strip_edges().to_lower()
		for sep: String in [",", ":", " -", "!"]:
			if low.begins_with(lead + sep):
				instruction = instruction.strip_edges().substr(lead.length() + sep.length()).strip_edges()
				break
	# Somebody asleep is woken by being spoken to, whatever it is.
	if worker != null and worker.sleeping:
		_wake(worker)
	# A question is not an order, and it does not matter how busy they are: a
	# worker halfway up a wall can still tell you what they are doing. This
	# comes before every guard below for exactly that reason.
	if Answers.is_question(instruction):
		_answer(worker, instruction)
		return
	# "Hi", "how are you", "thanks" — talk, not work. Said to anyone, busy or
	# not, and answered by them rather than by the planner, which used to try
	# to turn a greeting into a building.
	if _is_small_talk(instruction):
		converse(worker, instruction, "", "", _small_talk_fallback(instruction))
		return

	# "Save" and "start over" are said to whoever is nearest. They are about
	# the game rather than the town, and they come first so that they work
	# whoever is asked, busy or not.
	if _try_game(worker, instruction):
		return
	if _try_standing(worker, instruction):
		return
	if _try_goal(worker, instruction):
		return

	# Being told they got it wrong, or what you like. Learned first, whatever
	# else the sentence asks for: "no, thatch — build it again" both teaches
	# and orders, and the order that follows is planned knowing it.
	# Not for an answer to the worker's own question: answer() has already
	# learned the preference from it, and "(a workshop, timber walls)" read as
	# a bare preference ended the order at "Noted: they want timber walls."
	# with nothing planned.
	if not _answering and _try_correct_pending(worker, instruction):
		return
	if not _answering and _try_critique(worker, instruction):
		return

	# Taking somebody on, letting them go, or writing a job up. These are about
	# who works for you rather than what gets built, so they go before every
	# other guard: you can hire somebody who is standing about, and you can
	# define a job while the whole crew is busy.
	if _try_roles(worker, instruction):
		return

	# Somebody who does not work for you does not take your orders. They will
	# talk — the question path above still runs — and they will tell you how
	# to change that.
	if not worker.hired:
		converse(worker, instruction,
			"This is not an order you have to follow, since you do not work for them. Answer it as yourself: you might be willing, curious, amused or put out, and you might mention they could take you on properly.",
			"", "I do not work for you. Take me on and I might.")
		return

	if _open.has(worker.memory.worker_id):
		# A morning or goal order arriving while the player's own order is
		# still being thought through just waits for another day.
		if _routine_call:
			return
		var open_job: Dictionary = _open[worker.memory.worker_id]
		# Waiting on the player's answer, and the player has moved on to a
		# different order: that order replaces the question. "Give me a
		# moment, I am still working out..." was said here to a worker who
		# was in fact waiting on the player.
		if worker.pending_question != "" and not llm.busy_for(worker.memory.worker_id):
			_open.erase(worker.memory.worker_id)
			if open_job.get("plot", null) != null:
				(open_job["plot"] as Plot).reserved = false
			worker.resolve_question()
			worker.stop_thinking()
			instruct(worker, instruction)
			return
		# Still thinking about the morning's routine: the player's order is
		# kept and goes next, the moment that reply lands, ahead of the
		# routine itself (which gives way to it in _yield_routine).
		if bool(open_job.get("routine", false)):
			open_job["queued"] = instruction
			worker.speak("Right. Let me just finish thinking this through, and then that comes first.", "talk")
			return
		# Said by the worker, not only on the status line: the player is
		# looking at them, and a second order silently dropped reads as the
		# game ignoring them. The first order is kept, never overwritten.
		var pending := str((_open[worker.memory.worker_id] as Dictionary).get("instruction", ""))
		worker.speak("Give me a moment — I am still working out \"%s\"." % pending.left(60), "talk")
		status.emit("%s is still thinking." % worker.display_name())
		return
	# A stroll of their own is not work. Without this an order given to
	# somebody wandering about between jobs was refused as "busy — walking".
	# The day's routine walks (to work, home, the tavern) are the same kind of
	# walk and are stopped too. Somebody following you is left walking: that
	# is their catching up, and the follow resumes on its own after the job.
	if worker.employer == null or worker.on_ambient_walk() or worker.reporting_only():
		worker.yield_to_order()
	# A routine the player did not ask for just now — the every-morning job,
	# or one handed down by a foreman's goal — gives way to an order the
	# player is giving in person. The player's word comes first.
	if worker.busy() and not _routine_call:
		_yield_routine(worker)
	if worker.busy():
		converse(worker, instruction,
			"You are busy — %s — and cannot take anything new on until that is done. Say so in your own way." % worker.status_text(),
			"", "I am in the middle of something.", "refuse")
		return

	# "Wait here" and "follow me" are instructions like any other — the player
	# says them, so they go through the same text field as everything else
	# rather than becoming a key nobody would find (pillar P1).
	if _try_posting(worker, instruction):
		return

	# A new order replaces whatever this one was still holding out for.
	_forget_held(worker)
	_asked.erase(worker.memory.worker_id)

	# "Go and get some stone" does not need a model to understand it, and the
	# model costs the better part of a minute. This is the one keyword route
	# left, and it is a shortcut rather than a translation: it produces the same
	# gather step the model would have produced, and anything it is not certain
	# about it declines and lets the model have.
	#
	# The field and livestock routes that used to sit here are gone. They were
	# doing the model's job with a word list, which meant "fence the top corner
	# and put the hens in it" matched on "hens", went straight to the flock, and
	# the fence was never built or mentioned — the order was half-heard rather
	# than refused. Both are steps now, and a plan can hold them together.
	if _try_gather(worker, instruction):
		return
	if _try_war(worker, instruction):
		return
	# The kingdom's own orders: taxes, decrees, marriages, hunts, the lot.
	if realm != null and realm.handle(worker, instruction):
		return

	# "Build a bakery" to the shopkeeper. Her tools are filtered to her trade,
	# so the model was sent an order it had no tool for and answered with
	# the plumbing ("I don't have the town-building tool here, could you
	# resend the order?"). It is the same refusal every time; say it here,
	# with who to ask instead, and spend no call on it.
	if _out_of_trade_build(worker, instruction):
		var line := "Building is not my trade — I was taken on as a %s." % worker.role.name
		for o: Worker in crew.hired():
			if o != worker and o.role != null and o.role.can(Steps.capability_of("build")):
				line += " Ask %s; that is their line of work." % o.display_name()
				break
		worker.speak(line, "refuse")
		refused.emit(worker, Validator.error("outside_role", line, Steps.capability_of("build")))
		return

	var plot := _choose_plot(worker, instruction)
	if plot != null:
		plot.reserved = true
	else:
		# Every plot is built on. Only a building needs one, and refusing here
		# turned "go to the well" and "bring in the harvest" into "there is
		# nowhere left to put it" for the rest of the game. The nearest built
		# plot stands in for the planner, and a build step on it is refused.
		plot = _nearest_plot(worker)
		if plot == null:
			spoke.emit(worker, "There is nowhere left to put it. Clear a plot first.",
				"refuse")
			return
	_open[worker.memory.worker_id] = {
		"worker": worker, "instruction": instruction, "plot": plot,
		"since_ms": Time.get_ticks_msec(), "routine": _routine_call,
		"answered": _answering,
	}
	# Stops and turns to the player now, before the routine's next tick can
	# send them anywhere, and shows the thinking badge for the whole wait.
	worker.begin_awaiting(null if _routine_call else player)
	# The morning's routine ("work a shift at the store each day") is the
	# same errand every day. The plan library has it exactly; asking the
	# model each dawn cost a call per worker per day, and the model read
	# "each day" as being asked to set up a standing order, and asked the
	# player about it.
	if _routine_call and _from_morning.has(worker.memory.worker_id):
		var lib := ArchetypeLibrary.fallback(instruction, worker.memory, plot, town.tier)
		if not lib.is_empty() and str(lib.get("kind", "plan")) != "talk":
			lib["source"] = "library"
			_on_plan_ready(worker.memory.worker_id, lib)
			if not _open.has(worker.memory.worker_id):
				worker.awaiting_ai = false
			return
	# One question to the classifier first, if it will take it. It answers in
	# a fraction of a second or not at all, so nothing is said out loud and
	# nobody is sent walking until it has either produced the step or stood
	# aside.
	if quick != null and quick.available() \
			and quick.submit(instruction, worker.memory.worker_id, _quick_labels(worker)):
		return
	_ask_model(worker, instruction, plot)
	# Answered inside the call (cache, offline library): nothing to wait for.
	if not _open.has(worker.memory.worker_id):
		worker.awaiting_ai = false


## True while the morning queue or a foreman's goal is the one giving the
## order, so instruct() can tell routine from the player speaking in person.
var _routine_call := false
## True while answer() re-runs the order with the player's answer in it.
var _answering := false


## Who is waiting on the model for something the player said to them: an
## order still being planned (_open) or a line of talk not yet back
## (_talk_ctx). Mirrored onto each worker so the body can stand still and the
## name tag can show it is thinking. Cheap: a town is a few dozen people.
var _awaiting_ids: Dictionary = {}


func _sync_awaiting() -> void:
	var now: Dictionary = {}
	for id: String in _open.keys():
		var ow: Variant = (_open[id] as Dictionary).get("worker")
		# Asking the player something is not thinking: the badge is "?" and
		# the ball is in the player's court.
		if ow is Worker and is_instance_valid(ow) and (ow as Worker).pending_question != "":
			continue
		now[id] = true
	for tag: String in _talk_ctx.keys():
		var w: Variant = (_talk_ctx[tag] as Dictionary).get("worker")
		if w is Worker and is_instance_valid(w):
			now[(w as Worker).memory.worker_id] = true
	# Every worker, not just last frame's set: begin_awaiting() raises the
	# flag directly, and a reply that lands inside the same call (the offline
	# library, the cache) would otherwise leave it up for good.
	if crew != null:
		for w2: Worker in crew.workers:
			if is_instance_valid(w2) and w2.awaiting_ai \
					and not now.has(w2.memory.worker_id):
				w2.awaiting_ai = false
	for id: String in now.keys():
		var w3 := crew.get_worker(id) if crew != null else null
		if w3 == null:
			continue
		if not w3.awaiting_ai:
			w3.begin_awaiting(player)
		w3.await_text = str((_open[id] as Dictionary).get("superseded_by",
			(_open[id] as Dictionary).get("instruction", ""))) if _open.has(id) else ""
	_awaiting_ids = now


## Chat: words, and nothing else.
##
## The talk field has two modes. A command is an order and goes through
## instruct(), where the classifier and the planner turn it into work. Chat is
## for talking — asking, joking, passing the time — and it is answered by the
## model in the person's own voice and changes nothing in the town: no plan,
## no walk, no hire, whatever was said. Facts still come from the records, so
## "how much timber is there" is answered truly; the model only says it.
const CHAT_SITUATION := "This is only conversation. Nothing said here starts, stops or changes any work: you cannot do anything because of it, and you must not say you are doing something now. If they ask you to do a job, say you will do it if they give it to you as an order. Answer honestly and in character, in a sentence or two."


func chat(worker: Worker, said: String) -> void:
	if worker == null or not is_instance_valid(worker) or said.strip_edges() == "":
		return
	if worker.sleeping:
		_wake(worker)
	var facts := ""
	if Answers.is_question(said):
		facts = _answer_about_role(worker, said)
		if facts == "":
			facts = Answers.reply(said, worker, town, village, clock, player,
				farm, livestock, wildlife, warfare)
		if facts == "" and realm != null:
			facts = realm.answer(worker, said)
	var fallback := facts
	if fallback == "":
		fallback = _small_talk_fallback(said) if _is_small_talk(said) 			else "If you want that done, give it to me as an order."
	worker.memory.remember(clock.day, "You chatted with me: \"%s\"" % said, 0.0, {
		"kind": "told", "question": said,
	})
	converse(worker, said, CHAT_SITUATION, facts, fallback)


## The model's turn. The actions are tools on the call. They stay where they
## are until a tool comes back that is actually a job — "let me think" and a
## walk to an empty plot was the model being asked to plan a building out of
## a sentence that was not one.
func _ask_model(worker: Worker, instruction: String, plot: Plot) -> void:
	var c := _ctx(worker)
	# The player has already answered one question about this order. A
	# second and third ("what footprint and roof?") turned one order into an
	# interview; from here the worker decides the rest and says what they
	# decided in the assumptions.
	var job: Dictionary = _open.get(worker.memory.worker_id, {})
	if _answering or bool(job.get("answered", false)):
		c["asked_once"] = true
	llm.submit(instruction, worker.memory, plot, c, clock, town)


## The lists the classifier is allowed to choose from, built fresh for this
## worker and this town.
##
## Fresh matters more than it looks. "Go to the bakery" is only answerable
## because the bakery is standing — a fixed list would have the classifier
## confidently choosing buildings the town has never built, and a wrong place
## is a worker walking somewhere nobody asked for. Everything here is the town
## as it is right now, narrowed to what this person is allowed to do.
func _quick_labels(worker: Worker) -> Dictionary:
	var role := worker.role
	if role == null and crew != null and crew.roles != null:
		role = crew.roles.get_role("builder")
	var questions := RoleQuestions.of(role)
	if questions.is_empty():
		return {}
	var verbs: Array = []
	for v: String in RoleQuestions.verbs_in(questions, QuickIntent.SIMPLE):
		if Steps.verb_tier(v) > town.tier:
			continue
		if worker.role != null and not worker.role.can(Steps.capability_of(v)):
			continue
		if not Capabilities.is_ready(Steps.capability_of(v)):
			continue
		verbs.append(v)
	if verbs.is_empty():
		return {}

	# Buildings by the name they are spoken of, plus the handful of places
	# that are not buildings at all. Deduplicated: two bakeries are one label.
	var places: Array = []
	for rec: Dictionary in town.buildings:
		var arch := str(rec["archetype"]).replace("_", " ")
		if arch != "" and arch not in places:
			places.append(arch)
	for w: String in Steps.PLACE_WORDS:
		if w not in places:
			places.append(w)

	var who: Array = []
	if crew != null:
		for w2: Worker in crew.workers:
			if w2.hired and w2 != worker:
				who.append(w2.display_name())

	var materials: Array = []
	for m: String in VoxelTypes.names_for_tier(town.tier):
		materials.append(m)
	var goods: Array = []
	for g: String in Town.PRICE:
		goods.append(g)

	return {
		"questions": questions,
		"verbs": verbs,
		"places": places,
		"who": who,
		"materials": materials,
		"goods": goods,
		"species": Steps.SPECIES.duplicate(),
		"crops": Steps.CROPS.duplicate(),
		"directions": Steps.DIRECTIONS.duplicate(),
		"skills": Steps.SKILLS.duplicate(),
		"trade_actions": Steps.TRADE_ACTIONS.duplicate(),
	}


## The classifier's answer: a one-step plan to run, or {} meaning "not mine".
##
## A plan taken here goes through _on_plan_ready like any other, so it is
## validated, refused, announced, remembered and carried out by exactly the
## same code the model's plans use. That is the whole reason this is worth
## having rather than worrying about: it cannot reach anything the model could
## not, and it cannot skip a check the model's plan is held to.
func _on_quick_decided(worker_id: String, plan: Dictionary) -> void:
	var job: Dictionary = _open.get(worker_id, {})
	if job.is_empty():
		return
	if plan.is_empty():
		_ask_model(job["worker"], str(job.get("instruction", "")), job["plot"])
		return
	_on_plan_ready(worker_id, plan)


## Something the player wants to know rather than have done.
##
## The town's own records first, and the model only for what they cannot
## cover. The records are right every time and cost nothing; the model is
## right most of the time and costs a round trip, and for "how many bricks
## have we got" that is the wrong trade in both directions.
func _answer(worker: Worker, question: String) -> void:
	# Personality: a careless hand owns up if asked about corners (see Personality).
	var admit := Personality.admission(worker.memory, question)
	if admit != "":
		worker.speak(admit, "talk")
		return
	# About themselves first. "What do you do" has one right answer and the
	# role holds it; the records and the model are for everything else.
	var about := _answer_about_role(worker, question)
	var line := about
	if line == "":
		line = Answers.reply(question, worker, town, village, clock, player,
			farm, livestock, wildlife, warfare)
	if line == "" and realm != null:
		line = realm.answer(worker, question)
	if about == "":
		worker.memory.remember(clock.day, "You asked me: \"%s\"" % question, 0.0, {
			"kind": "told", "question": question,
		})
	# With a model, the records are what they know and the model is how they
	# say it: the same fact, in this person's voice, never the same sentence
	# twice. Without one, the records' own line.
	if ai_online():
		converse(worker, question, "", line,
			line if line != "" else "I could not tell you, sorry.")
		return
	if line != "":
		worker.speak(line, "talk")
		return
	if llm != null and llm.available():
		worker.speak("Let me think.", "talk")
		llm.ask(question, worker.memory, _ctx(worker), clock, town)
		return
	worker.speak("I could not tell you, sorry.", "talk")


## What this person is for, in their own words, from the role.
func _answer_about_role(worker: Worker, question: String) -> String:
	var q := question.to_lower()
	var about_job := q.find("your job") >= 0 or q.find("what do you do") >= 0 		or q.find("what can you do") >= 0 or q.find("your role") >= 0 		or q.find("what are you for") >= 0 or q.find("who are you") >= 0 		or q.find("work for me") >= 0 or q.find("do you work") >= 0 \
		or q.find("each morning") >= 0 or q.find("every morning") >= 0 \
		or q.find("daily") >= 0 or q.find("each day") >= 0 \
		or (worker.goal != null and (q.find("going") >= 0 or q.find("goal") >= 0
			or q.find("progress") >= 0 or q.find("where are we") >= 0 or q.find("how far") >= 0))
	if not about_job:
		return ""
	var r := worker.role
	if worker.goal != null and (q.find("going") >= 0 or q.find("goal") >= 0
			or q.find("progress") >= 0 or q.find("where are we") >= 0
			or q.find("how far") >= 0 or q.find("how is the") >= 0):
		return _goal_report(worker)
	if q.find("morning") >= 0 or q.find("each day") >= 0 or q.find("every day") >= 0 \
			or q.find("daily") >= 0:
		var task := worker.standing_task()
		if not worker.hired:
			return "I do not work for anyone, so nothing in particular."
		if task == "":
			return "Nothing without being asked. Tell me \"every morning, ...\" and I will."
		return "Each morning I %s." % task
	if r == null or not worker.hired:
		return "I live here. I do not work for anyone — take me on and give me a job, and I will."
	var can := r.ready_capabilities()
	var later := r.planned_capabilities()
	var line := "I am your %s. I can %s." % [r.name, _list_words(can)]
	if not later.is_empty():
		line += " The town has no means yet for me to %s." % _list_words(later)
	return line


static func _list_words(ids: Array) -> String:
	var words: Array[String] = []
	for id: Variant in ids:
		words.append(str(id).replace("_", " "))
	if words.size() <= 1:
		return "".join(words)
	var last: String = words.pop_back()
	return ", ".join(words) + " and " + last


# ------------------------------------------------------------- conversation

const SMALL_TALK := ["hi", "hey", "hello", "hiya", "yo", "howdy", "oi", "morning",
	"good morning", "good afternoon", "good evening", "good night", "evening",
	"how are you", "how are things", "how is it going", "how's it going",
	"how are you doing", "how you doing", "what's up", "whats up", "sup",
	"thanks", "thank you", "cheers", "ta", "bye", "goodbye", "see you",
	"see ya", "what is up", "well done", "sorry", "nice to meet you",
	"pleased to meet you", "you there", "excuse me"]


## Whether this is chat rather than an order: a greeting or a pleasantry, on
## its own or with a name or a few words after it.
static func _is_small_talk(text: String) -> bool:
	# Curly apostrophes are what a phone keyboard types, and "what’s up" is not
	# in the list until it is the straight one.
	var t := text.to_lower().strip_edges().replace("\u2019", "'").replace("\u2018", "'")
	for ch in [",", ".", "!", "?", ";", ":"]:
		t = t.replace(ch, " ")
	t = " ".join(t.split(" ", false))
	if t == "":
		return false
	# The greeting and at most a name after it: "hi mira", "thanks ren". Any
	# more and there is probably an order in it ("hi, build a hut"), which is
	# the planner's to hear.
	for p: String in SMALL_TALK:
		if t == p:
			return true
		if t.begins_with(p + " ") and t.substr(p.length() + 1).split(" ", false).size() <= 2:
			return true
	return false


## What somebody says back to a pleasantry when there is no model to say it in
## their own words. "Mm." to "good morning" reads as being ignored.
static func _small_talk_fallback(text: String) -> String:
	var t := text.to_lower()
	for w: String in ["thank", "cheers", "well done"]:
		if t.find(w) >= 0:
			return "Any time."
	for w2: String in ["bye", "see you", "see ya", "good night"]:
		if t.find(w2) >= 0:
			return "Goodbye, then."
	if t.find("sorry") >= 0:
		return "No harm done."
	for w3: String in ["how are", "how is", "how's", "how you", "what's up", "whats up", "what is up"]:
		if t.find(w3) >= 0:
			return "Well enough, thank you."
	if t.find("excuse me") >= 0 or t.find("you there") >= 0:
		return "Yes?"
	return "Hello."


## Somebody saying something in their own words: an answer to the player, or
## a reaction to what just happened to them. Anything in the game can call
## this — a home being walked into, a building going up — and the person
## says it the way they would. `fallback` is what they say with no model.
func converse(worker: Worker, heard: String, situation: String = "",
		facts: String = "", fallback: String = "", kind: String = "talk") -> void:
	if worker == null or not is_instance_valid(worker):
		return
	if fallback == "":
		fallback = "Mm." if heard != "" else "…"
	# Relationships: stock lines are warmer for a friend and curter for somebody
	# who resents you. (The model gets the relationship in its prompt instead.)
	fallback = Relationships.tint(worker.memory, fallback, kind)
	if llm == null or not llm.available():
		worker.speak(fallback, kind)
		return
	worker.murmur("…")
	_talk_serial += 1
	var tag := str(_talk_serial)
	_talk_ctx[tag] = {"worker": worker, "heard": heard, "situation": situation,
		"kind": kind}
	var req: Dictionary = conversation.call("build", worker, heard, situation, facts,
		town, clock, realm)
	llm.talk(worker.memory.worker_id, str(req["system"]), req["messages"], tag, fallback)


func _on_line_ready(worker_id: String, text: String, tag: String) -> void:
	var ctx: Dictionary = _talk_ctx.get(tag, {})
	_talk_ctx.erase(tag)
	# Swept as superseded by a newer line for the same person: not theirs to
	# say any more, and it would go on the record with nothing they heard.
	if ctx.is_empty():
		return
	# Anything older for the same person was superseded while they thought.
	for k: String in _talk_ctx.keys():
		var c: Dictionary = _talk_ctx[k]
		if is_instance_valid(c["worker"]) and (c["worker"] as Worker).memory.worker_id == worker_id \
				and int(k) < int(tag):
			_talk_ctx.erase(k)
	var worker: Worker = ctx.get("worker", null)
	if worker == null or not is_instance_valid(worker):
		worker = crew.get_worker(worker_id) if crew != null else null
	if worker == null:
		return
	worker.speak(text, str(ctx.get("kind", "talk")))
	conversation.call("record", worker, str(ctx.get("heard", "")),
		str(ctx.get("situation", "")), text)


func _on_answered(worker_id: String, text: String) -> void:
	var worker := crew.get_worker(worker_id) if crew != null else null
	if worker == null:
		return
	worker.speak(text, "talk")


# ------------------------------------------------------------------ fighting

const CRAFT_WORDS := ["make", "craft", "forge", "produce", "manufacture", "prepare",
	"load", "cast", "mould", "build", "assemble"]
const RECRUIT_WORDS := ["recruit", "enlist", "train", "raise", "hire", "muster", "conscript"]
const SOLDIER_WORDS := ["soldier", "soldiers", "men", "army", "militia", "guards",
	"troops", "company", "fighters"]
const ARM_WORDS := ["arm", "equip", "issue", "hand out", "give the men", "give them", "give everyone"]
const ATTACK_WORDS := ["attack", "charge", "fight", "engage", "kill", "drive off", "go after"]
const DEFEND_WORDS := ["defend", "guard", "protect", "hold", "watch"]
const RAID_WORDS := ["test the defences", "test the defenses", "sound the alarm",
	"drill", "call a raid", "simulate a raid"]
const TAKE_WORDS := ["give me", "hand me", "i want", "i will take", "i'll take",
	"pass me", "let me have"]


## Orders about the army, the armoury and the enemy. Keyword routes, like the
## errands: none of these needs a model to understand and all of them need to
## happen the moment they are said.
func _try_war(worker: Worker, instruction: String) -> bool:
	if warfare == null:
		return false
	var text := instruction.to_lower().strip_edges()
	var item := Arsenal.find_in(text)

	# "test the defences" — a raid, now.
	if _has_phrase(text, RAID_WORDS):
		warfare.raid(3 + warfare.soldiers.size() / 2)
		worker.speak("Here they come. To your posts!", "refuse")
		return true

	# "give me a rifle" — the player takes one.
	if _has_phrase(text, TAKE_WORDS) and item != "" and Arsenal.is_weapon(item):
		var r := warfare.arm_player(item)
		worker.speak(str(r["line"]), "talk" if r["ok"] else "refuse")
		return true

	# "recruit five soldiers"
	if _has_word(text, RECRUIT_WORDS) and _has_word(text, SOLDIER_WORDS):
		var n := _count_in(text, 3)
		var r2 := warfare.recruit(n)
		worker.speak(str(r2["line"]), "done" if r2["ok"] else "refuse")
		return true

	# "arm the men with rifles"
	if _has_phrase(text, ARM_WORDS) and item != "" and Arsenal.is_weapon(item):
		var r3 := warfare.arm_soldiers(item)
		worker.speak(str(r3["line"]), "done" if r3["ok"] else "refuse")
		return true

	# "attack the raiders"
	if _has_word(text, ATTACK_WORDS) and (_has_word(text, ["raiders", "raider", "them",
			"enemy", "bandits", "attackers", "invaders"]) or warfare.raiders.size() > 0):
		var r4 := warfare.attack()
		worker.speak(str(r4["line"]), "done" if r4["ok"] else "refuse")
		return true

	# "defend the well" / "guard the armoury" / "hold here"
	if _has_word(text, DEFEND_WORDS) and _has_word(text, ["well", "plaza", "square",
			"here", "armoury", "armory", "barracks", "town", "gate", "bakery", "store",
			"tavern", "me"]):
		var at := _defend_point(text, worker)
		var r5 := warfare.defend(at)
		worker.speak(str(r5["line"]), "done" if r5["ok"] else "refuse")
		return true

	# "make 40 shot" / "forge some rifles" / "load grenades"
	if item != "" and _has_word(text, CRAFT_WORDS) and not _has_word(text, ["armoury", "armory", "barracks"]):
		return _craft(worker, item, _count_in(text, int(Arsenal.item(item)["batch"])))

	return false


func _craft(worker: Worker, item: String, count: int) -> bool:
	var stand := warfare.armoury_stand()
	if stand == Vector3.INF:
		worker.speak("We have no armoury. Say \"build an armoury\" and I will put one up first.", "refuse")
		return true
	var batches := Arsenal.batches_for(item, count)
	var short := warfare.short_for(item, batches)
	if not short.is_empty():
		worker.speak("For %d %s I am short %s." % [
			batches * int(Arsenal.item(item)["batch"]), Arsenal.label(item),
			Resources.describe(short)], "refuse")
		return true
	if worker.busy():
		worker.speak("I am in the middle of something.", "refuse")
		return true
	var job := warfare.start_craft(item, count)
	var line := "%d %s — about %d hours at the armoury." % [
		job.made(), Arsenal.label(item), int(ceil(job.total_hours))]
	if not worker.take_craft_job(job, stand, line):
		# Give the materials back; the job never started.
		town.refund(Arsenal.bill(item, batches))
		worker.speak("I cannot get to the armoury from here.", "refuse")
	return true


func _defend_point(text: String, worker: Worker) -> Vector3:
	if _has_word(text, ["here", "me"]) and player != null:
		return player.global_position
	for key: String in ["armoury", "barracks", "bakery", "store", "tavern"]:
		if text.find(key) >= 0:
			for rec: Dictionary in town.buildings:
				if str(rec["archetype"]) == key:
					return warfare.stand_at(rec)
	return village.well_pos


func _has_phrase(text: String, phrases: Array) -> bool:
	for p: String in phrases:
		if text.find(p) >= 0:
			return true
	return false


## The first number in the sentence, or the default. "a dozen" is twelve.
func _count_in(text: String, fallback: int) -> int:
	if text.find("dozen") >= 0:
		return 12
	var words := {"one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6,
		"seven": 7, "eight": 8, "nine": 9, "ten": 10, "twenty": 20, "thirty": 30,
		"fifty": 50, "hundred": 100}
	for w: String in text.split(" ", false):
		if w.is_valid_int():
			return clampi(int(w), 1, 500)
		if words.has(w):
			return int(words[w])
	return fallback


## The nearest free plot to the worker. The design has the player pointing at a
## plot eventually; until then, nearest-free is the choice a person would make.
## A plain "build a <building>" said to somebody whose job does not build.
func _out_of_trade_build(worker: Worker, instruction: String) -> bool:
	if worker.role == null or worker.role.id == "builder":
		return false
	if worker.role.can(Steps.capability_of("build")):
		return false
	if ArchetypeLibrary.named_archetype(instruction) == "":
		return false
	var t := " " + instruction.to_lower() + " "
	for w: String in [" build ", " put up ", " raise ", " construct ", " bana ", " banao ", " bana do "]:
		if t.find(w) >= 0:
			return true
	return false


## Where the order says to put it, if it says: "near the well", "next to
## the bakery", "over here", "kuan ke paas". INF when it names nowhere.
##
## Plots used to be chosen nearest the worker whatever was said, so "build a
## hut near the well" was planned on a plot by the tavern; the model, told
## both, quite reasonably asked which one was meant — every time.
const NEAR_CUES := ["near", "next to", "beside", "by the", "behind", "opposite",
	"facing", "close to", "across from", "in front of", "ke paas", "ke pass",
	"ke saamne", "ke samne", "ke peeche", "ke bagal", "paas"]
const HERE_CUES := ["over here", "over there", "right here", "here",
	"yahan", "yaha", "wahan", "waha", "near me", "where i am", "where i'm standing"]
const WELL_WORDS := ["well", "kuan", "kuaan", "kuwan", "kuen", "kua", "square", "plaza", "chowk"]


## What the last order asked for by place, per worker: said to the planner so
## a plot 80 m off is explained ("nothing nearer the well is free") rather
## than asked about.
var _hint_label: Dictionary = {}


func _place_hint(worker: Worker, instruction: String) -> Vector3:
	var at := _place_hint_at(worker, instruction)
	return at


func _place_hint_at(worker: Worker, instruction: String) -> Vector3:
	_hint_label.erase(worker.memory.worker_id)
	var t := " " + instruction.to_lower().replace(",", " ").replace(".", " ") + " "
	# Only what follows the cue: in "build a bakery near the store" the
	# bakery is the thing being built, not the place.
	var cued := false
	var cue_at := t.length()
	var postposition := false
	for c: String in NEAR_CUES:
		var at := t.find(" " + c + " ")
		if at >= 0:
			cued = true
			cue_at = mini(cue_at, at)
			# Hindi puts the place before the word: "kuan ke paas".
			if c.begins_with("ke ") or c == "paas":
				postposition = true
	if cued and not postposition:
		t = t.substr(cue_at)
		for w: String in WELL_WORDS:
			if t.find(" " + w + " ") >= 0 and village != null:
				_hint_label[worker.memory.worker_id] = "the well"
				return village.well_pos
		# A building the town has, by what it is.
		for rec: Dictionary in town.buildings:
			var arch := str(rec.get("archetype", "")).replace("_", " ")
			if arch != "" and t.find(" " + arch + " ") >= 0:
				var place := _resolve_place(arch, worker)
				if not place.is_empty():
					_hint_label[worker.memory.worker_id] = "the " + arch
					return place["pos"]
	for h: String in HERE_CUES:
		if t.find(" " + h + " ") >= 0 and player != null:
			_hint_label[worker.memory.worker_id] = "where your employer is standing"
			return player.global_position
	return Vector3.INF


func _choose_plot(worker: Worker, instruction: String = "") -> Plot:
	var best: Plot = null
	var best_d := INF
	var anchor := _place_hint(worker, instruction) if instruction != "" else Vector3.INF
	if anchor == Vector3.INF:
		anchor = worker.global_position
	for p: Plot in village.plots:
		if p.occupied_by >= 0 or p.reserved:
			continue
		var d := p.centre_m().distance_squared_to(anchor)
		if d < best_d:
			best_d = d
			best = p
	return best


## Any plot at all, free or not: the reference an order is planned against
## when the town has no free ground left.
func _nearest_plot(worker: Worker) -> Plot:
	var best: Plot = null
	var best_d := INF
	for p: Plot in village.plots:
		var d := p.centre_m().distance_squared_to(worker.global_position)
		if d < best_d:
			best_d = d
			best = p
	return best


func _ctx(worker: Worker = null) -> Dictionary:
	var c := {
		"world": world, "village": village, "worldgen": gen,
		"tier": town.tier,
		"occupied_rects": town.occupied_rects,
		"built_fronts": town.built_fronts,
	}
	# The role travels with the order. It is what narrows the prompt to the
	# verbs this person may use and what the validator holds the plan to, so
	# a plan is never checked against a different job than it was made for.
	if worker != null and worker.role != null:
		c["role"] = worker.role
	if worker != null:
		c["home"] = worker.home_sentence(town)
		if _hint_label.has(worker.memory.worker_id):
			c["plot_hint"] = _hint_label[worker.memory.worker_id]
	return c


func _on_plan_ready(worker_id: String, plan: Dictionary) -> void:
	if _take_superseded(worker_id):
		return
	var job: Dictionary = _open.get(worker_id, {})
	if job.is_empty():
		return
	_run_queued_after(job)
	var worker: Worker = job["worker"]
	var plot: Plot = job["plot"]
	# A reply, not a job. The plot was only held in case a tool turned out to
	# need ground, and this one does not.
	if str(plan.get("kind", "")) == "talk":
		_open.erase(worker_id)
		worker.awaiting_ai = false
		_from_morning.erase(worker_id)
		# Not a job, so nothing will ever report back into the goal's log.
		_goal_outcome(worker, "refused")
		if plot != null:
			plot.reserved = false
		worker.stop_thinking()
		var said := str(plan.get("worker_line", "")).strip_edges()
		var heard := str(job.get("instruction", ""))
		# A routine order that came back as words: nobody asked, nobody is
		# listening. The status line is enough.
		if bool(job.get("routine", false)):
			status.emit("%s: %s" % [worker.display_name(), said if said != "" else heard])
			return
		# The planner's own reply is already the model speaking; it goes on
		# the record like any other line. A stock "I did not catch that" is
		# not — it is a person answered, in their own words, instead.
		if said == "" or str(plan.get("source", "")) == "fallback":
			converse(worker, heard,
				"What they said is not a job you can see how to do. Answer them as yourself.",
				"", said if said != "" else "I did not catch an order in that.")
			return
		worker.speak(said, "talk")
		conversation.call("record", worker, heard, "", said)
		return
	var assumptions: Array = plan.get("assumptions", [])
	var steps := Steps.normalise(plan)

	# Pre-validation, and all of it before anything starts. A plan that cannot
	# be carried out has to be refused before a single voxel is written, and
	# refused with a reason the worker can say — and for a plan with parts that
	# means checking the parts nobody has reached yet. Half an order carried out
	# and then refused would be the worst of both: it looks understood right up
	# until it stops.
	var err := Validator.check_plan(steps, plot, _ctx(worker))
	if not err.is_empty():
		_refuse(worker, plot, err)
		return

	_open.erase(worker_id)
	worker.awaiting_ai = false
	worker.stop_thinking()

	# --- PERSONALITY (features wave 2) ---------------------------------------
	# Who is doing the work changes what gets made: a proud hand adds a flourish,
	# a careless one cuts a corner, a meticulous one squares everything up. Done
	# here, after the plan was accepted and before anything starts, on a copy of
	# each build spec; if the changed plan no longer validates the original is
	# used unchanged. What changed is explained in the assumptions panel below.
	var quirk_notes: Array = []
	var quirk := {}
	var original_steps := steps          # untouched; the working copy below is edited
	steps = steps.duplicate(true)       # never edit what the plan cache may hold
	for st: Variant in steps:
		var sd: Dictionary = st
		if str(sd.get("do", "")) == "build" and sd.get("spec", null) is Dictionary:
			var pr := Personality.apply(sd["spec"], worker.memory)
			quirk_notes.append_array(pr["notes"])
			if str(pr["quirk"]) != "":
				sd["spec"] = pr["spec"]
				quirk = pr
	if not quirk.is_empty() and not Validator.check_plan(steps, plot, _ctx(worker)).is_empty():
		steps = original_steps
		quirk = {}
		quirk_notes = []
	if not quirk.is_empty():
		Personality.note_quirk(worker.memory, clock.day, str(quirk["quirk"]), str(quirk["detail"]))
	assumptions = assumptions + quirk_notes
	# --- end personality -------------------------------------------------------

	# A morning order is the routine, not a decision of yours; the panel is
	# for things you asked for. The worker still says their line.
	var routine: bool = _from_morning.erase(worker_id)

	# Said once, up front, for the whole plan. The assumptions go up while the
	# worker walks away, which is what makes the result fair (pillar P3) — and
	# a second panel three steps later would just be the same list again.
	#
	# A plan with parts leads with its shape. An order that quietly became two
	# jobs is the player's business before it starts, not after they notice the
	# worker has walked off twice.
	if steps.size() > 1:
		var shape: Array[String] = []
		for s: Variant in steps:
			shape.append(Steps.describe(s as Dictionary))
		var counts: Array[String] = ["", "", "two", "three", "four"]
		var many: String = counts[mini(steps.size(), 4)]
		assumptions = ["I took that as %s jobs: %s." % [many,
			", then ".join(shape)]] + assumptions
	if not routine:
		plan_accepted.emit(worker, assumptions)
	if str(plan.get("worker_line", "")) != "":
		worker.speak(str(plan["worker_line"]), "plan")

	var run := {
		"worker": worker, "steps": steps, "at": 0, "sites": {},
		"assumptions": assumptions, "plot": plot,
		"instruction": str(job.get("instruction", "")),
		"routine": routine or _goal_orders.has(worker_id),
	}
	_running[worker_id] = run
	_advance(run)


# ------------------------------------------------------------------ the plan

## Carry out the next step, or finish.
##
## Every step ends in one of four places and the caller does not have to know
## which: the worker walked off with it, it was over the moment it started, the
## stores could not cover it, or it cannot be done at all. Only the last one
## ends the plan — an unaffordable step is held exactly as an unaffordable
## building always was, and the rest of the order is still coming.
func _advance(run: Dictionary) -> void:
	if run.get("abandoned", false):
		return
	var worker: Worker = run["worker"]
	if worker == null or not is_instance_valid(worker):
		return

	var at := int(run["at"])
	if at >= (run["steps"] as Array).size():
		_finish_run(run)
		return

	var step: Dictionary = (run["steps"] as Array)[at]
	match _run_step(run, step):
		"started":
			return                      # the worker has it; step_done will wake us
		"done":
			run["at"] = at + 1
			_advance(run)
		"held":
			return                      # _process retries it
		_:
			_abandon(run)


## One step, dispatched to whichever part of the town already does that work.
##
## The whole of the new machinery is this match. Every arm below calls something
## that existed before the plan had steps in it — a generator, a field, a
## quarry, a flock — because a verb is meant to be a name for work the town can
## already do, not a new way of doing work.
func _run_step(run: Dictionary, step: Dictionary) -> String:
	match str(step.get("do", "")):
		"build":   return _step_build(run, step)
		"enclose": return _step_enclose(run, step)
		"stock":   return _step_stock(run, step)
		"sow":     return _step_sow(run, step)
		"gather":  return _step_gather(run, step)
		"go", "wait", "station", "patrol", "harvest", "collect", "rest", "speak", "scout":
			return _step_errand(run, step)
		"trade":      return _step_trade(run, step)
		"cook", "craft", "fish", "hunt":
			return _step_shift_with_yield(run, step)
		"water", "tend":
			return _step_land_care(run, step)
		"teach":      return _step_teach(run, step)
		"decorate":   return _step_decorate(run, step)
		"plant_tree", "pave", "level", "demolish":
			return _step_works(run, step)
		"delegate":   return _step_delegate(run, step)
		"recruit":    return _step_recruit(run, step)
		"report":     return _step_report(run, step)
		"follow":
			_follow_player(run["worker"])
			return "done"
	return "failed"


# ---------------------------------------------------------------- errands

## Every verb that is a walk with something at the end of it. The worker has
## one job for all of them; this only works out where, for how long, and what
## to say.
func _step_errand(run: Dictionary, step: Dictionary) -> String:
	var worker: Worker = run["worker"]
	var verb := str(step["do"])
	var hours := float(step.get("hours", 0))
	var extra := {}
	var target := worker.global_position
	var where := "here"
	var line := ""

	match verb:
		"go":
			var place := _resolve_place(str(step["place"]), worker)
			if place.is_empty():
				return _refuse_step(run, "I do not know where %s is." % _place_name(str(step["place"])))
			target = place["pos"]
			where = str(place["where"])
			line = "Off to %s." % where
			if int(place.get("enter", -1)) >= 0:
				extra["enter"] = int(place["enter"])
			_remember_site(run, step, {"centre": target, "spread": 3.0, "where": where})
		"wait":
			if step.has("place"):
				var place2 := _resolve_place(str(step["place"]), worker)
				if place2.is_empty():
					return _refuse_step(run, "I do not know where %s is." % _place_name(str(step["place"])))
				target = place2["pos"]
				where = str(place2["where"])
			# "Wait here" with no hours is the posting command, not a shift.
			if hours <= 0.0 and not step.has("place"):
				worker.employer = null
				worker.home = worker.global_position
				worker.speak("I will wait here, then.", "talk")
				return "done"
			var at_words := "here" if where == "here" else "at " + where
			var for_words := (" for %d hours" % int(hours)) if hours > 0 else ""
			line = "I will wait %s%s." % [at_words, for_words]
		"station":
			var place3 := _resolve_place(str(step["place"]), worker)
			if place3.is_empty():
				return _refuse_step(run, "There is no %s in this town to work at." % _place_name(str(step["place"])))
			target = place3["pos"]
			where = str(place3["where"])
			if hours <= 0.0:
				hours = 6.0
			extra["doing"] = str(step.get("doing", "hammer"))
			line = "I will take a %d hour shift at %s." % [int(hours), where]
			_remember_site(run, step, {"centre": target, "spread": 3.0, "where": where})
		"patrol":
			var legs: Array = []
			var names: Array[String] = []
			for pl: Variant in step.get("places", []):
				var place4 := _resolve_place(str(pl), worker)
				if place4.is_empty():
					return _refuse_step(run, "I do not know where %s is." % _place_name(str(pl)))
				legs.append(place4["pos"])
				names.append(str(place4["where"]))
			if hours <= 0.0:
				hours = 8.0
			where = " and ".join(names)
			line = "I will walk the round — %s — for %d hours." % [where, int(hours)]
			if not worker.take_errand_job("patrol", legs[0], hours, line,
					{"where": where}, legs):
				return "failed"
			return "started"
		"harvest":
			if farm == null or farm.tile_count() == 0:
				return _refuse_step(run, "There is no field to bring anything in from.")
			var rect := _field_rect(run, step)
			var c := rect.get_center()
			target = Vector3(c.x * VoxelChunk.VOXEL_M, 0.0, c.y * VoxelChunk.VOXEL_M)
			where = "the field"
			extra = {"farm": farm, "rect": rect}
			line = "I will see what is ripe."
		"collect":
			if livestock == null or livestock.total() == 0:
				return _refuse_step(run, "We have no animals to go round.")
			var site := _site_for(run, step, "in")
			target = site["centre"]
			where = str(site.get("where", "the pens"))
			extra = {"livestock": livestock,
				"radius": maxf(float(site["spread"]) + 6.0, 14.0)}
			line = "I will go round the animals."
		"rest":
			target = worker.home
			where = "home"
			var house := _house_place(worker)
			if not house.is_empty():
				target = house["pos"]
				extra["enter"] = int(house["enter"])
			if hours <= 0.0:
				hours = 4.0
			line = "I could do with a rest. Back in a few hours."
		"speak":
			extra["line"] = str(step["line"])
			if not worker.take_errand_job("speak", worker.global_position, 0.0, "", extra):
				return "failed"
			return "started"
		"scout":
			var dir := str(step["direction"])
			var dist := float(step.get("distance", 60))
			var d := Vector3.ZERO
			match dir:
				"north": d = Vector3(0, 0, -1)
				"south": d = Vector3(0, 0, 1)
				"east": d = Vector3(1, 0, 0)
				"west": d = Vector3(-1, 0, 0)
			var far := worker.global_position + d * dist
			target = nav.nearest_walkable_world(far, 20)
			if target == Vector3.ZERO:
				return _refuse_step(run, "There is no way out to the %s from here." % dir)
			where = "%d metres %s" % [int(dist), dir]
			extra["report"] = _describe_ground(target, dir)
			line = "I will have a look %s." % dir

	extra["where"] = where
	if not worker.take_errand_job(verb, target, hours, line, extra):
		return "failed"
	return "started"


# ---------------------------------------------------------- trades and works

func _step_trade(run: Dictionary, step: Dictionary) -> String:
	var worker: Worker = run["worker"]
	var action := str(step.get("action", "sell"))
	var kind := str(step.get("kind", ""))
	var count := int(step.get("count", 0))
	if count <= 0:
		count = 20 if action == "sell" else 10
	# The market is the store if there is one, and the square if there is not.
	var place := _resolve_place("store", worker)
	if place.is_empty():
		place = _resolve_place("square", worker)
	var line := "I will %s %d %s at %s." % [action, count, kind.replace("_", " "), str(place["where"])]
	if not worker.take_errand_job("trade", place["pos"], 0.0, line, {
			"town": town, "action": action, "kind": kind, "count": count,
			"where": str(place["where"])}):
		return "failed"
	return "started"


## Cooking, crafting, fishing and hunting: a shift somewhere with something
## in the stores at the end of it.
func _step_shift_with_yield(run: Dictionary, step: Dictionary) -> String:
	var worker: Worker = run["worker"]
	var verb := str(step["do"])
	var hours := float(step.get("hours", 0))
	if hours <= 0.0:
		hours = 4.0
	var extra := {"town": town}
	var target := Vector3.ZERO
	var where := ""
	var line := ""
	match verb:
		"cook":
			var at := _building_with(["oven", "hearth"], str(step.get("place", "")), worker)
			if at.is_empty():
				return _refuse_step(run, "There is no oven in this town to cook at.")
			target = at["pos"]
			where = str(at["where"])
			extra["inputs"] = {"food": 3}
			extra["outputs"] = {"meals": 2}
			extra["batches"] = int(hours / 2.0)
			extra["doing"] = "lay"
			line = "I will get the oven going at %s — %d hours." % [where, int(hours)]
		"craft":
			var at2 := _building_with(["workbench", "forge"], str(step.get("place", "")), worker)
			if at2.is_empty():
				return _refuse_step(run, "There is no bench in this town to work at.")
			target = at2["pos"]
			where = str(at2["where"])
			extra["inputs"] = {"timber": 4, "plank": 2}
			extra["outputs"] = {"tools": 2}
			extra["batches"] = int(hours / 2.0)
			extra["doing"] = "hammer"
			line = "I will make what I can at %s — %d hours." % [where, int(hours)]
		"fish":
			target = _nearest_ground_of([VoxelTypes.WATER], worker.global_position, true)
			if target == Vector3.ZERO:
				return _refuse_step(run, "There is no water within reach to fish.")
			where = "the water's edge"
			extra["food"] = int(hours * 2.0)
			extra["doing"] = "survey"
			line = "I will try the water for %d hours." % int(hours)
		"hunt":
			target = _nearest_ground_of([VoxelTypes.LEAF, VoxelTypes.BARK], worker.global_position, false)
			if target == Vector3.ZERO:
				return _refuse_step(run, "There are no woods within reach to hunt.")
			where = "the woods"
			extra["food"] = int(hours * 3.0)
			extra["doing"] = "survey"
			line = "I will see what the woods have — %d hours." % int(hours)
	extra["where"] = where
	if not worker.take_errand_job(verb, target, hours, line, extra):
		return "failed"
	return "started"


func _step_land_care(run: Dictionary, step: Dictionary) -> String:
	var worker: Worker = run["worker"]
	var verb := str(step["do"])
	if verb == "water":
		if farm == null or farm.tile_count() == 0:
			return _refuse_step(run, "There is no field to water.")
		var rect := _field_rect(run, step)
		var c := rect.get_center()
		var target := Vector3(c.x * VoxelChunk.VOXEL_M, 0.0, c.y * VoxelChunk.VOXEL_M)
		if not worker.take_errand_job("water", target, 0.0, "I will water the field.",
				{"farm": farm, "rect": rect, "where": "the field"}):
			return "failed"
		return "started"
	if livestock == null or livestock.total() == 0:
		return _refuse_step(run, "We have no animals to see to.")
	var site := _site_for(run, step, "in")
	if not worker.take_errand_job("tend", site["centre"], 0.0, "I will see to the animals.",
			{"livestock": livestock, "radius": maxf(float(site["spread"]) + 6.0, 14.0),
				"where": str(site.get("where", "the pens"))}):
		return "failed"
	return "started"


func _step_teach(run: Dictionary, step: Dictionary) -> String:
	var worker: Worker = run["worker"]
	var pupil := _worker_named(str(step.get("who", "")))
	if pupil == null or not pupil.hired:
		return _refuse_step(run, "There is nobody working for you called %s." % str(step.get("who", "")).capitalize())
	if pupil == worker:
		return _refuse_step(run, "I cannot teach myself.")
	var skill := str(step.get("skill", "carpentry"))
	var hours := float(step.get("hours", 0))
	if hours <= 0.0:
		hours = 3.0
	var line := "I will take %s through some %s — %d hours." % [pupil.display_name(), skill, int(hours)]
	if not worker.take_errand_job("teach", pupil.global_position, hours, line, {
			"pupil": pupil, "skill": skill, "where": "with " + pupil.display_name()}):
		return "failed"
	return "started"


func _step_decorate(run: Dictionary, step: Dictionary) -> String:
	var worker: Worker = run["worker"]
	var rec := _building_rec(str(step.get("place", "")), worker)
	if rec.is_empty():
		return _refuse_step(run, "There is no %s to dress up." % _place_name(str(step.get("place", ""))))
	var n := clampi(int(step.get("count", 4)), 1, 8)
	var spots := _front_spots(rec, n)
	var place := _resolve_place(str(step.get("place", "")), worker)
	if not worker.take_errand_job("decorate", place["pos"], 0.0,
			"I will smarten up the front of %s." % str(place["where"]), {
			"props_root": props_root, "spots": spots, "where": str(place["where"])}):
		return "failed"
	return "started"


## Trees, roads, levelling and demolition: all patches, all handled by the
## same construction the buildings use.
func _step_works(run: Dictionary, step: Dictionary) -> String:
	var worker: Worker = run["worker"]
	var verb := str(step["do"])
	var res := {}
	var where := ""
	var after := Callable()
	var seed := hash(worker.memory.worker_id + str(clock.day) + str(clock.hour)) & 0x7FFFFFFF
	match verb:
		"plant_tree":
			# "place" is either an earlier step's id or the name of somewhere;
			# with neither, the trees go in near the worker.
			var site := _site_for(run, step, "place")
			if step.has("place") and not (run["sites"] as Dictionary).has(str(step["place"])):
				var place := _resolve_place(str(step["place"]), worker)
				if place.is_empty():
					return _refuse_step(run, "I do not know where %s is." % _place_name(str(step["place"])))
				site = {"centre": place["pos"], "where": str(place["where"])}
			var count := clampi(int(step.get("count", 1)), 1, 12)
			res = TerrainWorks.trees(world, site["centre"], count, seed, _avoid_rects())
			where = "by " + str(site.get("where", "the town"))
		"pave":
			var a := _resolve_place(str(step["from"]), worker)
			var b := _resolve_place(str(step["to"]), worker)
			if a.is_empty() or b.is_empty():
				return _refuse_step(run, "I do not know both of those places.")
			var mat_name := str(step.get("material", "cobble"))
			var mat := VoxelTypes.id_of(mat_name)
			if mat < 0:
				return _refuse_step(run, "I cannot lay a road in %s." % mat_name)
			var width := clampi(int(step.get("width", 3)), 1, 6)
			res = TerrainWorks.road(world, a["pos"], b["pos"], mat,
				int(width / VoxelChunk.VOXEL_M), town.occupied_rects)
			where = "from %s to %s" % [str(a["where"]), str(b["where"])]
		"level":
			var centre := worker.global_position
			where = "here"
			if step.has("place"):
				var place2 := _resolve_place(str(step["place"]), worker)
				if place2.is_empty():
					return _refuse_step(run, "I do not know where %s is." % _place_name(str(step["place"])))
				centre = place2["pos"]
				where = "at " + str(place2["where"])
			var size_m := 8
			if step.has("size"):
				size_m = clampi(int((step["size"] as Array)[0]), 3, 24)
			var sv := int(size_m / VoxelChunk.VOXEL_M)
			var cv := VoxelWorld.to_voxel(centre)
			var rect := Rect2i(cv.x - sv / 2, cv.z - sv / 2, sv, sv)
			res = TerrainWorks.flatten(world, rect, -1, _avoid_rects())
			if res["ok"]:
				var r2 := rect
				_remember_site(run, step, {"centre": centre, "spread": size_m * 0.4,
					"where": "the levelled ground", "rect": r2})
		"demolish":
			var rec := _building_rec(str(step["place"]), worker)
			if rec.is_empty():
				return _refuse_step(run, "There is no %s to take down." % _place_name(str(step["place"])))
			res = TerrainWorks.demolition(rec)
			where = "the " + str(rec["archetype"]).replace("_", " ")
			var plot := _plot_of(int(rec.get("plot_id", -1)))
			var salvage := TerrainWorks.salvage(rec)
			# The register and the refund wait for the last voxel to go.
			after = func() -> void:
				_clear_props_in((rec["patch"] as VoxelPatch))
				if plot != null:
					town.unregister(rec, plot)
					plot.reserved = false
				town.refund(salvage)
				worker.speak("%s is down. Salvaged %s." % [Answers._sentence(where),
					Resources.describe(salvage) if not salvage.is_empty() else "nothing worth keeping"],
					"done")

	if not res.get("ok", false):
		return _refuse_step(run, str((res.get("error", {}) as Dictionary).get("question",
			"I could not do that there.")))
	var patch: VoxelPatch = res["patch"]
	var ready := {
		"kind": verb, "run": run, "worker": worker, "plot": null,
		"patch": patch, "assumptions": run["assumptions"], "where": where, "line": "",
	}
	if after.is_valid():
		run["after"] = after
	if not _begin(ready):
		_held.append(ready)
		return "held"
	return "started"


# ----------------------------------------------------------- running things

## A foreman: hands an order to another hired person. The order goes through
## instruct() like anything the player says, so it is planned, validated and
## refused exactly as if the player had said it — a foreman cannot get a
## shepherd to build a tavern any more than you can.
func _step_delegate(run: Dictionary, step: Dictionary) -> String:
	var worker: Worker = run["worker"]
	var who := str(step.get("who", ""))
	var target := _worker_named(who)
	if target == null or not target.hired:
		return _refuse_step(run, "There is nobody working for you called %s." % who.capitalize())
	if target == worker:
		return _refuse_step(run, "I cannot give myself orders.")
	var order := str(step.get("order", "")).strip_edges()
	if order == "":
		return _refuse_step(run, "Tell %s what?" % target.display_name())
	worker.speak("%s — %s." % [target.display_name(), order], "talk")
	instruct(target, order)
	return "done"


## A recruiter: takes somebody from the street on as a job, on your behalf.
func _step_recruit(run: Dictionary, step: Dictionary) -> String:
	var worker: Worker = run["worker"]
	var role_name := str(step.get("role", "")).strip_edges()
	if role_name == "":
		return _refuse_step(run, "Take somebody on as what?")
	var target: Worker = null
	if step.has("who") and str(step["who"]).strip_edges() != "":
		target = _worker_named(str(step["who"]))
		if target == null:
			return _refuse_step(run, "There is nobody here called %s." % str(step["who"]).capitalize())
	else:
		var free := crew.citizens()
		if free.is_empty():
			return _refuse_step(run, "There is nobody left in the town to take on.")
		# The nearest, so the person hired is one you can see.
		var best_d := INF
		for c: Worker in free:
			var d := c.global_position.distance_squared_to(worker.global_position)
			if d < best_d:
				best_d = d
				target = c
	worker.speak("I will have a word with %s." % target.display_name(), "talk")
	_hire_as(target, role_name, "", worker)
	return "done"


## An accountant: the state of the town, said out loud with the real numbers.
func _step_report(run: Dictionary, _step: Dictionary) -> String:
	var worker: Worker = run["worker"]
	var lines: Array[String] = []
	lines.append("The purse holds %d coins." % town.coins)
	lines.append(town.stock_line())
	lines.append("%d buildings, tier %d, %d of us working." % [town.buildings.size(),
		town.tier, crew.hired().size()])
	if livestock != null and livestock.total() > 0:
		lines.append("%d animals." % livestock.total())
	if farm != null and farm.tile_count() > 0:
		lines.append("%d tiles under crop, %d ripe." % [farm.planted_count(), farm.ripe_count()])
	return _step_errand(run, {"do": "speak", "line": " ".join(lines)})


# ------------------------------------------------------------------ lookups

## A building record by what it is or where it is, nearest first.
func _building_rec(name: String, worker: Worker) -> Dictionary:
	var p := name.strip_edges().to_lower().trim_prefix("the ").trim_prefix("a ")
	var best: Dictionary = {}
	var best_d := INF
	for rec: Dictionary in town.buildings:
		var arch := str(rec["archetype"]).replace("_", " ")
		var street := str(rec.get("street", "")).to_lower()
		if not (p == arch or p == arch + "s" or p.find(arch) >= 0 \
				or (street != "" and p.find(street) >= 0)):
			continue
		var patch: VoxelPatch = rec["patch"]
		var c := patch.footprint.get_center()
		var d := Vector2(c.x * VoxelChunk.VOXEL_M, c.y * VoxelChunk.VOXEL_M) \
			.distance_squared_to(Vector2(worker.global_position.x, worker.global_position.z))
		if d < best_d:
			best_d = d
			best = rec
	return best


## The nearest building with one of these modules in it, or the named one if
## a name was given. Returns {pos, where} like _resolve_place.
func _building_with(modules: Array, named: String, worker: Worker) -> Dictionary:
	if named.strip_edges() != "":
		return _resolve_place(named, worker)
	var best: Dictionary = {}
	var best_d := INF
	for rec: Dictionary in town.buildings:
		var patch: VoxelPatch = rec["patch"]
		var has := false
		for m: Dictionary in patch.modules:
			if str(m.get("type", "")) in modules:
				has = true
				break
		if not has:
			continue
		var c := patch.footprint.get_center()
		var d := Vector2(c.x * VoxelChunk.VOXEL_M, c.y * VoxelChunk.VOXEL_M) \
			.distance_squared_to(Vector2(worker.global_position.x, worker.global_position.z))
		if d < best_d:
			best_d = d
			best = rec
	if best.is_empty():
		return {}
	return _resolve_place(str(best["archetype"]).replace("_", " "), worker)


## Ground of a given kind nearest a point: water for fishing, trees for
## hunting. Rings out to the edge of the nav grid; the spot returned is the
## walkable cell beside it, not the water itself.
func _nearest_ground_of(tops: Array, from: Vector3, beside: bool) -> Vector3:
	var c := VoxelWorld.to_voxel(from)
	for radius in range(4, 200, 4):
		for dz in range(-radius, radius + 1, 4):
			for dx in range(-radius, radius + 1, 4):
				if maxi(absi(dx), absi(dz)) != radius:
					continue
				var x := c.x + dx
				var z := c.z + dz
				var h := world.height_at(x, z)
				if h < 0:
					continue
				var top := world.get_voxel(Vector3i(x, h, z))
				if not tops.any(func(t: int) -> bool: return VoxelTypes.same_source(t, top)):
					continue
				var at := Vector3(x * VoxelChunk.VOXEL_M, 0.0, z * VoxelChunk.VOXEL_M)
				var stand := nav.nearest_walkable_world(at, 12) if beside else at
				if stand != Vector3.ZERO:
					return stand
	return Vector3.ZERO


## Places along the front of a building, a pace out from the wall, for
## whatever is being put there.
func _front_spots(rec: Dictionary, n: int) -> Array:
	var patch: VoxelPatch = rec["patch"]
	var v := VoxelChunk.VOXEL_M
	var fp := patch.footprint
	var front := Vector3(patch.front)
	var out: Array = []
	var along := Vector3(-front.z, 0.0, front.x)
	var centre := Vector3((fp.position.x + fp.size.x * 0.5) * v, 0.0,
		(fp.position.y + fp.size.y * 0.5) * v)
	var half := (fp.size.x if absi(patch.front.z) > 0 else fp.size.y) * v * 0.5
	var edge := centre + front * (half + 0.9)
	var span := half * 0.8
	for i in n:
		var t := -span + (2.0 * span) * (float(i) + 0.5) / float(n)
		var at := edge + along * t
		# Not in the doorway.
		if not patch.doors.is_empty():
			var door := Vector3(patch.doors[0]) * v
			if Vector2(at.x - door.x, at.z - door.z).length() < 1.2:
				continue
		at.y = world.ground_m(at.x, at.z)
		out.append(at)
	return out


func _plot_of(plot_id: int) -> Plot:
	for p: Plot in village.plots:
		if p.id == plot_id:
			return p
	return null


## Free the furniture standing inside a building's box. The props were never
## kept against the building they went in, so this is the only way to find
## them: anything under props_root whose feet are inside the footprint.
func _clear_props_in(patch: VoxelPatch) -> void:
	if props_root == null:
		return
	var v := VoxelChunk.VOXEL_M
	var fp := patch.footprint
	var y0 := patch.origin.y * v - 0.5
	var y1 := (patch.origin.y + patch.size.y) * v + 0.5
	for n: Node in props_root.get_children():
		if not (n is Node3D):
			continue
		var at := (n as Node3D).global_position
		var vx := floori(at.x / v)
		var vz := floori(at.z / v)
		if fp.has_point(Vector2i(vx, vz)) and at.y >= y0 and at.y <= y1:
			n.queue_free()


## A refusal from inside a step: the worker says it, and the plan ends.
func _refuse_step(run: Dictionary, line: String) -> String:
	var worker: Worker = run["worker"]
	# A routine (the morning's job, a goal's order) that cannot be done today
	# is said once, not every morning: "there is no field" from the farmer at
	# every dawn until a field exists was noise the player could not act on.
	if bool(run.get("routine", false)):
		var said_key := "%s|%s" % [worker.memory.worker_id, line]
		if _routine_refusals.has(said_key):
			return "failed"
		_routine_refusals[said_key] = true
	worker.speak(line, "refuse")
	# Its own code: this is a step that could not be carried out, not a place
	# the plan named that the town does not have.
	refused.emit(worker, Validator.error("step_refused", line))
	return "failed"


var _routine_refusals: Dictionary = {}


## The field a harvest is about: the one a step in this plan sowed, if it
## names it, otherwise every field in the town at once.
func _field_rect(run: Dictionary, step: Dictionary) -> Rect2i:
	var site := _site_for(run, step, "in")
	if site.has("rect"):
		return site["rect"]
	return _all_fields()


func _all_fields() -> Rect2i:
	var lo := Vector2i(1 << 30, 1 << 30)
	var hi := Vector2i(-(1 << 30), -(1 << 30))
	for k: Vector2i in farm.tiles:
		lo = Vector2i(mini(lo.x, k.x), mini(lo.y, k.y))
		hi = Vector2i(maxi(hi.x, k.x), maxi(hi.y, k.y))
	if lo.x > hi.x:
		return Rect2i()
	return Rect2i(lo, hi - lo + Vector2i.ONE)


## A place, by the words a player uses for it.
##
## Buildings by what they are ("the bakery") or where they are ("the one on
## Mill Street"); the well, the field and home by name; "you" and "here" are
## wherever the player is standing. Returns {} for a place the town has not
## got, which the worker says out loud rather than walking to the origin.
func _resolve_place(name: String, worker: Worker) -> Dictionary:
	var p := name.strip_edges().to_lower().trim_prefix("the ").trim_prefix("a ")
	var v := VoxelChunk.VOXEL_M
	# Somebody's house. "home", "your house", "his place" is the worker's own;
	# "greta's house" is Greta's. The house is the one the town register
	# says their household lives in, which is saved with the town — so a
	# builder told to go home walks to his own front door, not to wherever
	# he last stood about.
	var own := p
	for lead: String in ["your ", "his ", "her ", "their ", "own "]:
		own = own.trim_prefix(lead)
	if own in ["home", "house", "place", "cottage", "own house", "bed"]:
		var mine := _house_place(worker)
		if not mine.is_empty():
			return mine
		if own == "home":
			return {"pos": worker.home, "where": "home"}
		return {}
	var rx := RegEx.create_from_string("^([a-z]+)'?s (home|house|place|cottage)$")
	var m := rx.search(p)
	if m != null:
		var who := _worker_named(m.get_string(1))
		if who != null:
			var theirs := _house_place(who)
			if not theirs.is_empty():
				theirs["where"] = "%s's house" % who.display_name()
				return theirs
	match p:
		"you", "here", "me", "player":
			var at := player.global_position if player != null else worker.global_position
			return {"pos": at, "where": "where you are"}
		"well":
			return {"pos": village.well_pos, "where": "the well"}
		"field", "fields", "farm":
			if farm == null or farm.tile_count() == 0:
				return {}
			var r := _all_fields()
			var c := r.get_center()
			return {"pos": Vector3(c.x * v, 0.0, c.y * v), "where": "the field"}
		"gate", "edge", "town edge":
			# The end of the last street: as far out as the town goes.
			var far := village.well_pos + Vector3(0, 0, 40)
			var edge := nav.nearest_walkable_world(far, 20)
			if edge == Vector3.ZERO:
				return {}                   # no way out, not a walk to the origin
			return {"pos": edge, "where": "the edge of town"}
		"square", "plaza", "middle", "centre", "center":
			return {"pos": village.well_pos, "where": "the square"}

	# A building. By archetype first — "bakery", "the tavern" — and by street
	# if nothing matched, so "the one on Mill Street" finds something.
	var best: Dictionary = {}
	var best_d := INF
	for rec: Dictionary in town.buildings:
		var arch := str(rec["archetype"]).replace("_", " ")
		var street := str(rec.get("street", "")).to_lower()
		var hit := p == arch or p == arch + "s" or p.find(arch) >= 0 \
			or (street != "" and p.find(street) >= 0)
		if not hit:
			continue
		var patch: VoxelPatch = rec["patch"]
		var door := Vector3i(patch.footprint.get_center().x, 0, patch.footprint.get_center().y)
		if not patch.doors.is_empty():
			door = patch.doors[0]
		# Stand a pace outside the door, not in it.
		var front := Vector3(patch.front)
		var pos := Vector3(door.x * v, 0.0, door.z * v) + front * 1.2
		var d := pos.distance_squared_to(worker.global_position)
		if d < best_d:
			best_d = d
			best = {"pos": pos, "where": "the " + arch}
	return best


## The step outside somebody's own front door, and which building it is, so
## arriving there can take them in. Empty for somebody with no house.
func _house_place(w: Worker) -> Dictionary:
	var bid := w.home_building_id
	if bid < 0 and realm != null and realm.get("population") != null:
		var c: Variant = realm.population.for_worker(w)
		if c != null:
			bid = int(c.home_id)
	if bid < 0:
		return {}
	for rec: Dictionary in town.buildings:
		if int(rec["id"]) != bid:
			continue
		var nav := IndoorNav.of(rec.get("patch", null))
		var pos := nav.exit_point() if nav != null and nav.usable() \
			else Crew.inside_door(rec)
		return {"pos": pos, "where": "home", "enter": bid}
	return {}


## "the bakery" from "bakery" or "the_bakery", for saying out loud.
static func _place_name(raw: String) -> String:
	var p := raw.strip_edges().to_lower().replace("_", " ")
	return p if p.begins_with("the ") else "the " + p


## What a scout reports from where they end up: the lie of the land in a few
## words, from the same terrain the generator reads.
func _describe_ground(at: Vector3, dir: String) -> String:
	var v := VoxelChunk.VOXEL_M
	var cx := int(at.x / v)
	var cz := int(at.z / v)
	var water := 0
	var lo := 1 << 30
	var hi := -(1 << 30)
	var trees := 0
	var n := 0
	for dz in range(-12, 13, 3):
		for dx in range(-12, 13, 3):
			var h := world.height_at(cx + dx, cz + dz)
			if h < 0:
				continue
			n += 1
			lo = mini(lo, h)
			hi = maxi(hi, h)
			var top := world.get_voxel(Vector3i(cx + dx, h, cz + dz))
			if top == VoxelTypes.WATER:
				water += 1
			elif VoxelTypes.is_leafy(top) or VoxelTypes.is_wood(top):
				trees += 1
	if n == 0:
		return "Nothing out %s but the edge of the world." % dir
	var parts: Array[String] = []
	if water > n / 4:
		parts.append("there is water")
	if trees > n / 4:
		parts.append("it is wooded")
	if hi - lo <= 3:
		parts.append("the ground is flat")
	elif hi - lo > 12:
		parts.append("it climbs steeply")
	else:
		parts.append("it rises a little")
	return "Out %s: %s." % [dir, ", ".join(parts)]


## Where a referenced step left its ground, or the player's feet if the step
## named nothing. "here" is not a failure to be specific: most orders are given
## while standing in the place they are about, and that is the whole reason the
## crew follows you around.
func _site_for(run: Dictionary, step: Dictionary, field: String) -> Dictionary:
	var id := str(step.get(field, ""))
	var sites: Dictionary = run["sites"]
	if id != "" and id != "here" and sites.has(id):
		return sites[id]
	var worker: Worker = run["worker"]
	var near := worker.global_position if player == null else player.global_position
	return {"centre": near, "spread": 9.0, "where": "where you were standing"}


func _finish_run(run: Dictionary) -> void:
	var worker: Worker = run["worker"]
	_running.erase(worker.memory.worker_id)
	_goal_outcome(worker, "abandoned" if run.get("abandoned", false) else "done")
	# A plot reserved for a plan that turned out to be all fences and hens is a
	# plot nobody can build on for the rest of the game.
	var plot: Plot = run["plot"]
	if plot != null and plot.occupied_by < 0:
		plot.reserved = false


func _abandon(run: Dictionary) -> void:
	run["abandoned"] = true
	_finish_run(run)


## A worker's hands are free. If they were in the middle of a plan, the next
## step of it starts.
##
## Deferred, because a step can finish inside the call that started it — an
## errand for hens given while standing on the spot has no walk in it — and
## advancing the plan from inside its own dispatch would run two steps into
## each other.
func _on_step_done(worker: Worker) -> void:
	var run: Dictionary = _running.get(worker.memory.worker_id, {})
	if run.is_empty():
		return                          # a one-off errand, not part of a plan
	# Some steps have a piece of bookkeeping that belongs to the moment the
	# work is finished, not the moment it was started — a demolished building
	# leaves the register when the last voxel is gone, not when the worker
	# sets off with a hammer.
	if run.has("after"):
		var after: Callable = run["after"]
		run.erase("after")
		after.call()
	run["at"] = int(run["at"]) + 1
	_advance.call_deferred(run)


## The worker could not do the step they had taken. They have already said so
## out loud, so this only has to stop the rest of the plan waiting on them.
func _on_step_failed(worker: Worker, _err: Dictionary) -> void:
	var run: Dictionary = _running.get(worker.memory.worker_id, {})
	if not run.is_empty():
		_abandon(run)


# ------------------------------------------------------------------ the steps

func _step_build(run: Dictionary, step: Dictionary) -> String:
	var worker: Worker = run["worker"]
	var plot: Plot = run["plot"]
	# Planned against a plot somebody has built on since, or that was only
	# ever a stand-in because every plot was taken.
	if plot == null or plot.occupied_by >= 0:
		_refuse(worker, plot, {"code": "no_free_plot",
			"question": "There is nowhere left to put it. Clear a plot first."})
		return "failed"
	var spec: Dictionary = step.get("spec", {})
	var res := BuildingGenerator.build(spec,
		hash(worker.memory.worker_id) & 0x7FFFFFFF, plot, _ctx())
	if not res["ok"]:
		_refuse(worker, plot, res["error"])
		return "failed"

	var patch: VoxelPatch = res["patch"]
	var ready := {
		"kind": "build", "run": run, "worker": worker, "plot": plot,
		"spec": spec, "patch": patch, "assumptions": run["assumptions"],
		"line": "",
	}
	# Before _begin, not after: a plan held for material returns "held" from
	# there, and a later "into" / "near" would never find where this went.
	_remember_site(run, step, {
		"centre": plot.centre_m(), "spread": 4.0, "where": plot.street_name,
	})
	if not _begin(ready):
		_held.append(ready)
		return "held"
	return "started"


func _step_enclose(run: Dictionary, step: Dictionary) -> String:
	var worker: Worker = run["worker"]
	var anchor := _site_for(run, step, "near")
	var size: Array = step["size"]
	var want := Vector2i(
		int(round(float(size[0]) / VoxelChunk.VOXEL_M)),
		int(round(float(size[1]) / VoxelChunk.VOXEL_M)))

	# A pen goes on open ground, never on a plot. That is partly so it does not
	# eat somewhere a building could stand, and partly because it is where a pen
	# belongs: behind the town, not on the high street.
	var site := EnclosureGenerator.find_site(world, anchor["centre"], want,
		_avoid_rects())
	var res := EnclosureGenerator.build(step, world, site, _ctx())
	if not res["ok"]:
		worker.ask_player(str((res["error"] as Dictionary).get("question",
			"I could not put a fence there.")))
		_note_asked(run, worker)
		refused.emit(worker, res["error"])
		return "failed"

	var patch: VoxelPatch = res["patch"]
	var inside := EnclosureGenerator.inside_of(site, world)
	var ready := {
		"kind": "enclose", "run": run, "worker": worker, "plot": null,
		"patch": patch, "assumptions": run["assumptions"],
		"where": "out past the town", "line": "",
	}
	_remember_site(run, step, {
		"centre": inside["centre"], "spread": inside["spread"],
		"where": "in the pen", "rect": site,
	})
	if not _begin(ready):
		_held.append(ready)
		return "held"
	return "started"


## Remember what a step's question was about, if nothing of the order has been
## done yet — re-running a half-carried-out plan would do its first steps twice.
func _note_asked(run: Dictionary, worker: Worker) -> void:
	if int(run["at"]) == 0 and str(run.get("instruction", "")) != "":
		_asked[worker.memory.worker_id] = str(run["instruction"])


func _step_stock(run: Dictionary, step: Dictionary) -> String:
	if livestock == null:
		return "failed"
	var worker: Worker = run["worker"]
	var species := str(step["species"])
	var target := _site_for(run, step, "into")
	var count := int(step.get("count", 0))
	if count <= 0:
		count = 6 if species == "hen" else 4

	# The pen decides how many will fit, not the order. Six hens in a three by
	# three is not six hens, it is a crate.
	#
	# Spread is the radius they may drift over, so the room is its circle at
	# roughly two square metres an animal. Squaring the radius and calling that
	# the area put six hens in an eight by six pen at two of them, which looked
	# like the order being ignored rather than the pen being full.
	var spread := maxf(float(target["spread"]), 0.6)
	var room := int(PI * spread * spread * 0.5)
	count = clampi(count, 1, maxi(room, 1))

	var line := "I will go and fetch %d %s." % [count, Steps.plural(species, count)]
	if not worker.take_stock_job(livestock, species, count, target["centre"],
			float(target["spread"]), str(target["where"]), line):
		return "failed"
	return "started"


func _step_sow(run: Dictionary, step: Dictionary) -> String:
	if farm == null:
		return "failed"
	var worker: Worker = run["worker"]
	var crop := str(step.get("crop", "wheat"))
	var anchor := _site_for(run, step, "in")

	var side := 20                        ## voxels — 5 m square, the usual field
	if step.has("size"):
		var size: Array = step["size"]
		side = int(round(float(size[0]) / VoxelChunk.VOXEL_M))
	var found := farm.find_field(anchor["centre"], Vector2i(side, side))
	if found.is_empty():
		worker.ask_player("There is no flat open ground near here for a field. "
			+ "Where would you like it?")
		_note_asked(run, worker)
		return "failed"

	var rect: Rect2i = found["rect"]
	_remember_site(run, step, {
		"centre": Vector3(rect.get_center().x * VoxelChunk.VOXEL_M,
			world.ground_m(rect.get_center().x * VoxelChunk.VOXEL_M,
				rect.get_center().y * VoxelChunk.VOXEL_M),
			rect.get_center().y * VoxelChunk.VOXEL_M),
		"spread": float(mini(rect.size.x, rect.size.y)) * VoxelChunk.VOXEL_M * 0.4,
		"where": "on the new field", "rect": rect,
	})
	worker.take_field_job(FieldWork.new(farm, rect, crop), run["assumptions"],
		"Right — %s it is." % crop)
	return "started"


func _step_gather(run: Dictionary, step: Dictionary) -> String:
	var worker: Worker = run["worker"]
	var mat := str(step["material"])
	var units := int(step.get("units", 0))
	if units <= 0:
		units = 240
	if not _dig(worker, mat, units):
		return "failed"
	return "started"


func _remember_site(run: Dictionary, step: Dictionary, site: Dictionary) -> void:
	var id := str(step.get("id", ""))
	if id == "":
		return
	(run["sites"] as Dictionary)[id] = site


## Ground a pen must not be put on: every building already standing, and every
## plot, taken or not, because a plot is where a building is going to stand.
func _avoid_rects() -> Array:
	var out: Array = []
	for r: Rect2i in town.occupied_rects:
		out.append(r)
	if village != null:
		for p: Plot in village.plots:
			out.append(p.rect_v())
	return out


# ---------------------------------------------------------------- the stores

## Everything between a finished plan and a worker walking off with it.
##
## The check that matters is the first one. A plan is not a job until the stores
## can pay for it, because the alternative — starting a wall the town cannot
## finish — is the worst failure this game can have: it looks like progress for
## an hour and then stops halfway up, with nothing to tell the player why.
##
## So the bill is settled before the first voxel, out loud, and a plan that
## cannot be paid for is held rather than refused. Held, because the answer is
## not "no": the answer is "not until somebody fetches the stone", and fetching
## the stone is a job like any other.
##
## Returns false when the plan is being held; the caller keeps it.
func _begin(job: Dictionary) -> bool:
	var worker: Worker = job["worker"]
	var patch: VoxelPatch = job["patch"]
	var bill := Resources.bill(patch.cost)

	if not town.can_afford(bill):
		var missing := Resources.shortfall(bill, town.stock)
		var wanted := Resources.describe(missing)
		# Said once, not once a second: the shortfall only changes when somebody
		# comes back with something.
		var already := worker.waiting_for == wanted
		worker.waiting_for = wanted
		if not already:
			worker.speak("We are short %s. I will see it fetched, and build once it is in."
				% wanted, "talk")
			short_of.emit(worker, missing)
		# Sent every time, though. The first errand can come up short — a seam
		# runs out, the only free hand was already busy — and a town that asked
		# once and then waited forever would just be a hang with dialogue.
		_send_for(missing, worker, not already)
		return false

	# Paid for at the start of the work, not at the end of it. A half-built
	# house has already consumed its timber.
	town.spend(bill)
	worker.waiting_for = ""

	# Nobody paths through a building site. A pen is a building site too — the
	# posts are solid, and a worker who pathed through where the fence is going
	# would walk out through it once it was there.
	nav.refresh_world_rect(patch.footprint, 3)

	# A fence and a house are the same job to everything above this line. They
	# part company only here, and only because one of them has a plot.
	var took := false
	if str(job.get("kind", "build")) != "build":
		# Anything with no plot: a fence, a road, a grove, a cut, a demolition.
		took = worker.take_enclosure_job(patch, str(job.get("where", "the town")),
			job["assumptions"], str(job["line"]), props_root)
	else:
		took = worker.take_job(job["plot"], job["spec"], patch, job["assumptions"],
			str(job["line"]), props_root)
	if not took:
		# The route was there when the plan was made and is not there now. The
		# worker has already said so; the town gets its material back, because
		# a bill for a house that was never started is just a leak.
		town.refund(bill)
		if job.get("plot", null) != null:
			(job["plot"] as Plot).reserved = false
		return true
	if map != null:
		map.note_building(patch, patch.archetype if patch.archetype != ""
			else str((job.get("spec", {}) as Dictionary).get("archetype", "building")))
	return true


## Send somebody out for what is missing.
##
## A free hand goes first, so one can stand at the plot with the plan while
## another walks to the hillside. When nobody else is free, the worker holding
## the plan goes for it themselves rather than standing about waiting: the held
## plan retries once they are back and idle, and sends them out again for
## whatever is still short.
func _send_for(missing: Dictionary, asker: Worker, announce: bool) -> void:
	var self_sent := false
	for mat: String in missing:
		if not Resources.gatherable(mat):
			continue
		if _already_fetching(mat):
			continue
		var hand := _free_hand(asker)
		if hand == null:
			if self_sent or asker == null or asker.busy():
				return
			hand = asker
			self_sent = true
		_dig(hand, mat, int(missing[mat]), announce)


func _already_fetching(mat: String) -> bool:
	if crew == null:
		return false
	for w: Worker in crew.workers:
		if w.job_quarry != null and w.job_quarry.material == mat:
			return true
	return false


## An idle worker who is not the one holding the plan.
func _free_hand(exclude: Worker) -> Worker:
	if crew == null:
		return null
	for w: Worker in crew.workers:
		if w == exclude or w.busy() or w.waiting_for != "":
			continue
		if _open.has(w.memory.worker_id):
			continue
		return w
	return null


## The errand itself. The site is a real place in the world with real voxels of
## the right kind in it, so the hole they leave is where the material came from.
##
## `announce` is false when a held plan is quietly having another go, because
## the retry runs on a timer and a worker who said "I cannot find any iron"
## every second and a half would be worse than one who said nothing.
func _dig(worker: Worker, mat: String, units: int, announce: bool = true) -> bool:
	var near := worker.global_position
	var site := Quarry.find_site(world, village, mat, near, nav.bounds_v())
	if site == Vector3i.ZERO:
		if announce:
			worker.speak("I cannot find any %s within reach of the town."
				% mat.replace("_", " "), "refuse")
		return false

	# A margin, so the next order does not send them straight back out.
	var q := Quarry.new(world, town, mat, int(units * 1.5) + 8, site)
	if q.total() == 0:
		if announce:
			worker.speak("There is no %s left in that seam."
				% mat.replace("_", " "), "refuse")
		return false

	var where := Resources.place_of(Resources.source_of(mat))
	var line := "I will go to %s for the %s." % [where, mat.replace("_", " ")]
	if not worker.take_quarry_job(q, line):
		if announce:
			worker.speak("I cannot get out to %s from here." % where, "refuse")
		return false
	status.emit("%s is off to %s for %s." % [worker.display_name(), where,
		mat.replace("_", " ")])
	return true


## Held plans wake up on their own the moment the stores can cover them. Nobody
## has to be told twice, and the player does not have to remember to re-ask.
## Longest an order may sit with nothing coming back before it is closed
## with an apology. Past LLM.TIMEOUT and its one retry; only reached if a
## reply was lost entirely, so the order is never silently dropped.
const OPEN_STALE_MS := 240000
var _stale_t := 0.0


func _sweep_stale_orders(delta: float) -> void:
	_stale_t += delta
	if _stale_t < 2.0:
		return
	_stale_t = 0.0
	var now := Time.get_ticks_msec()
	for id: String in _open.keys():
		var job: Dictionary = _open[id]
		var w: Variant = job.get("worker")
		if not (w is Worker) or not is_instance_valid(w):
			_open.erase(id)
			continue
		var worker: Worker = w
		if worker.pending_question != "":
			continue
		if llm != null and llm.busy_for(id):
			continue
		if now - int(job.get("since_ms", now)) < OPEN_STALE_MS:
			continue
		_open.erase(id)
		_from_morning.erase(id)
		if job.get("plot", null) != null:
			(job["plot"] as Plot).reserved = false
		worker.stop_thinking()
		worker.speak("I lost my train of thought on \"%s\". Tell me again and I will start over."
			% str(job.get("instruction", "")).left(60), "refuse")


func _process(delta: float) -> void:
	_sweep_stale_orders(delta)
	_sync_awaiting()
	_tick_morning(delta)
	_tick_goals(delta)
	if _held.is_empty():
		return
	# Once and a half a second is often enough to feel immediate and rare
	# enough that a town waiting on a two-day errand is not re-costing a
	# building sixty times a second.
	_retry -= delta
	if _retry > 0.0:
		return
	_retry = 1.5
	for i in range(_held.size() - 1, -1, -1):
		var job: Dictionary = _held[i]
		var worker: Worker = job["worker"]
		if worker == null or not is_instance_valid(worker):
			_held.remove_at(i)
			continue
		if worker.busy():
			continue
		var run: Dictionary = job.get("run", {})
		if run.get("abandoned", false):
			_held.remove_at(i)
			continue
		if _begin(job):
			_held.remove_at(i)


## A routine run (the morning's standing job, or a goal's order) put aside
## for an order given in person. Only runs nobody is watching for: a job the
## player gave themselves is still "busy" and is never silently thrown away.
func _yield_routine(worker: Worker) -> void:
	var run: Dictionary = _running.get(worker.memory.worker_id, {})
	if run.is_empty() or not bool(run.get("routine", false)):
		return
	# Never a building half up or a dig half done: the materials are spent
	# and the site is open. Errands, shifts and harvests can be picked up
	# again tomorrow at no cost.
	if worker.job_patch != null or worker.job_quarry != null or worker.job_craft != null:
		return
	_abandon(run)
	worker.drop_everything()
	worker.stop_wandering()


## An order the player gave while a routine one was still being thought
## about. Deferred, so it runs after whatever this reply sets going, and is
## then the player's order like any other (the routine gives way to it).
## "Actually, make it a barn" while they are still thinking about the bakery:
## a correction to the order in hand, not a second order (and not a critique of
## work that does not exist yet). The merged order replaces the pending one;
## the reply already on its way is thrown away when it lands
## (_take_superseded) and the merged order is planned in its place.
func _try_correct_pending(worker: Worker, instruction: String) -> bool:
	if worker == null or not _open.has(worker.memory.worker_id):
		return false
	var open_job: Dictionary = _open[worker.memory.worker_id]
	if bool(open_job.get("routine", false)) or worker.pending_question != "" \
			or not is_correction(instruction):
		return false
	var base := str(open_job.get("superseded_by", open_job.get("instruction", "")))
	var merged := merge_correction(base, instruction)
	open_job["superseded_by"] = merged
	worker.speak("Ah — %s. Let me rethink it." % correction_gist(instruction).trim_suffix("."), "talk")
	status.emit("%s will plan \"%s\" instead." % [worker.display_name(), merged.left(60)])
	# Nothing actually in flight (the classifier stood aside, or the reply is
	# already in): replace it now.
	if not llm.busy_for(worker.memory.worker_id):
		_take_superseded(worker.memory.worker_id)
	return true


## Words that open a correction to the order just given rather than a new one.
const CORRECTION_LEADS := ["actually", "no,", "no ", "nope", "wait,", "wait -", "hang on", "sorry,", "sorry ",
	"instead", "make it", "make that", "change it", "change that", "scratch that",
	"on second thought", "on second thoughts", "rather", "i meant", "i mean"]


static func is_correction(text: String) -> bool:
	var t := text.strip_edges().to_lower()
	if t == "":
		return false
	for lead: String in CORRECTION_LEADS:
		if t.begins_with(lead):
			return true
	return t.find(" instead") >= 0


## The correction without its "actually, no," lead-in: "make it a barn".
static func correction_gist(text: String) -> String:
	var t := text.strip_edges()
	var changed := true
	while changed:
		changed = false
		var low := t.to_lower()
		for lead: String in ["actually", "no", "nope", "wait", "sorry", "on second thoughts",
				"on second thought", "scratch that", "i meant", "i mean"]:
			if low.begins_with(lead) and (low.length() == lead.length()
					or not (low[lead.length()] >= "a" and low[lead.length()] <= "z")):
				t = t.substr(lead.length()).lstrip(" ,.!-—:;")
				changed = true
				break
	return t if t != "" else text.strip_edges()


## The pending order with the correction folded in. A different building
## named in the correction replaces the one in the order ("a bakery near the
## well" + "no, make it a barn" -> "a barn near the well"), so the cache and
## the offline library read the new building too. Anything else ("actually,
## make it bigger") is added on to the order.
static func merge_correction(original: String, correction: String) -> String:
	var gist := correction_gist(correction)
	var was := ArchetypeLibrary.named_archetype(original)
	var now := ArchetypeLibrary.named_archetype(gist)
	if now != "" and was != "" and now != was:
		var new_word := _keyword_in(gist, now)
		var old_word := _keyword_in(original, was)
		if new_word != "" and old_word != "":
			var re := RegEx.create_from_string("(?i)\\b%s(e?s)?\\b" % old_word)
			var swapped := re.sub(original, new_word, false)
			if swapped != original:
				return swapped
		return gist
	if now != "" and was == "":
		return gist
	return "%s, %s" % [original.strip_edges().rstrip(".!"), gist.trim_suffix(".")]


## The longest keyword in `text` that names `arch`.
static func _keyword_in(text: String, arch: String) -> String:
	var plain := " " + text.to_lower() + " "
	var best := ""
	for word: String in ArchetypeLibrary.KEYWORDS:
		if str(ArchetypeLibrary.KEYWORDS[word]) != arch or word.length() <= best.length():
			continue
		var re := RegEx.create_from_string("\\b%s(e?s)?\\b" % word)
		if re.search(plain) != null:
			best = word
	return best


## A reply has landed for an order the player corrected while it was being
## thought through: drop the reply and the old order, plan the merged one.
## True when it took the reply.
func _take_superseded(worker_id: String) -> bool:
	var job: Dictionary = _open.get(worker_id, {})
	if job.is_empty() or not job.has("superseded_by"):
		return false
	var merged := str(job["superseded_by"])
	var w: Variant = job.get("worker")
	_open.erase(worker_id)
	if job.get("plot", null) != null:
		(job["plot"] as Plot).reserved = false
	if not (w is Worker and is_instance_valid(w)):
		return true
	var worker := w as Worker
	worker.resolve_question()
	worker.awaiting_ai = false
	_reinstruct.call_deferred(worker, merged)
	return true


func _reinstruct(worker: Worker, instruction: String) -> void:
	if is_instance_valid(worker):
		instruct(worker, instruction)


func _run_queued_after(job: Dictionary) -> void:
	var q := str(job.get("queued", ""))
	if q == "":
		return
	job.erase("queued")
	var w: Variant = job.get("worker")
	if w is Worker and is_instance_valid(w):
		_instruct_queued.call_deferred(w, q)


func _instruct_queued(worker: Worker, instruction: String) -> void:
	if is_instance_valid(worker):
		# A routine question the reply raised is dropped: the player's word
		# replaces it.
		if worker.pending_question != "" and _open.has(worker.memory.worker_id):
			var j: Dictionary = _open[worker.memory.worker_id]
			_open.erase(worker.memory.worker_id)
			if j.get("plot", null) != null:
				(j["plot"] as Plot).reserved = false
			worker.resolve_question()
		instruct(worker, instruction)


## Drop a held plan — the player asked this worker for something else.
##
## The rest of the plan goes with it. A worker holding "fence it, then stock it"
## who is told to go and dig instead has been given a different order, and
## coming back to the hens an hour later would be a ghost of an instruction the
## player has forgotten giving.
func _forget_held(worker: Worker) -> void:
	for i in range(_held.size() - 1, -1, -1):
		var job: Dictionary = _held[i]
		if job["worker"] == worker:
			if job.get("plot", null) != null:
				(job["plot"] as Plot).reserved = false
			_held.remove_at(i)
	var run: Dictionary = _running.get(worker.memory.worker_id, {})
	if not run.is_empty():
		_abandon(run)
	worker.waiting_for = ""


func _on_question_ready(worker_id: String, question: String, line: String) -> void:
	if _take_superseded(worker_id):
		return
	var job: Dictionary = _open.get(worker_id, {})
	if job.is_empty():
		return
	var worker: Worker = job["worker"]
	# A morning or goal order the player did not give must not stand the
	# worker there with a question the player never saw coming. It is let go
	# for today and said on the status line.
	if bool(job.get("routine", false)):
		_open.erase(worker_id)
		worker.awaiting_ai = false
		_from_morning.erase(worker_id)
		_goal_outcome(worker, "refused")
		if job.get("plot", null) != null:
			(job["plot"] as Plot).reserved = false
		status.emit("%s was not sure about \"%s\" and left it for today." % [
			worker.display_name(), str(job.get("instruction", ""))])
		_run_queued_after(job)
		return
	# With tools the line and the question are the same sentence; saying it
	# twice put two identical bubbles up in a row.
	if line != "" and line.strip_edges() != question.strip_edges():
		worker.speak(line, "talk")
	worker.ask_player(question)
	_run_queued_after(job)
	# The plot stays reserved: the question is about that plot, and the answer
	# is coming.


## The call did not land. This is news, not a refusal: LLM always follows a
## failure with an offline plan, so the job carries on with the standard design
## and the player is told why it is not the clever one.
##
## Closing the job here — which is what this used to do — meant the plan that
## arrived a millisecond later had nowhere to go, and every API hiccup became a
## worker who shrugged and did nothing.
func _on_llm_failed(worker_id: String, reason: String) -> void:
	status.emit(reason)
	# Said by the worker too. A slow or unreachable model is an accepted part
	# of the game, but the player was watching this person think for a minute
	# and deserves to hear why what comes next is the plain version.
	var job: Dictionary = _open.get(worker_id, {})
	# A corrected order: this reply is being thrown away anyway, and the
	# offline plan that follows a failure is what _take_superseded catches.
	if job.has("superseded_by"):
		return
	var w: Variant = job.get("worker")
	if w is Worker and is_instance_valid(w):
		var why := "it took too long" if reason.find("timed out") >= 0 \
			else "my head is not clear just now"
		(w as Worker).speak("I could not think that one through — %s. I will do it the usual way, or ask me again." % why, "talk")


var _open_routine_was := false


func _refuse(worker: Worker, plot: Plot, err: Dictionary) -> void:
	_open_routine_was = bool((_open.get(worker.memory.worker_id, {}) as Dictionary).get("routine", false))
	_run_queued_after(_open.get(worker.memory.worker_id, {}))
	_open.erase(worker.memory.worker_id)
	worker.awaiting_ai = false
	# A refused morning order must not leave the next thing the player says
	# marked as routine, with its plan panel suppressed.
	_from_morning.erase(worker.memory.worker_id)
	_goal_outcome(worker, "refused")
	worker.stop_thinking()
	if plot != null:
		plot.reserved = false
	# A typed error is a question, not a stack trace. This is the moment the
	# design is built around: the worker turns "MODULE_WONT_FIT" into a sentence.
	# Only when it IS a question, though. "That is not my trade" left the
	# worker standing with a "?" over their head, and whatever the player said
	# next was taken as the answer to it and re-ran the refused order.
	var q := str(err.get("question", "I am not sure how to do that."))
	# Out of trade: say who in the crew does do it, so the player is not left
	# guessing who to walk over to.
	if str(err.get("code", "")) == "outside_role" and crew != null:
		var cap := str(err.get("detail", ""))
		for o: Worker in crew.hired():
			if o != worker and o.role != null and cap != "" and o.role.can(cap):
				q += " Ask %s — that is their line of work." % o.display_name()
				break
	if PlanSchema.is_question_reply(q) and not bool(_open_routine_was):
		worker.ask_player(q)
	else:
		worker.speak(q, "refuse")
	refused.emit(worker, err)



## Answering an open question re-runs the instruction with the answer appended,
## which is exactly how a person would take it.
func answer(worker: Worker, reply: String) -> void:
	var job: Dictionary = _open.get(worker.memory.worker_id, {})
	worker.resolve_question()
	# An answer is a preference too, said once and quietly: "use thatch" to
	# "what should I roof it with?" is worth remembering, if not as much as
	# being told off for getting it wrong.
	var learned := Critique.read("i want " + reply)
	if not learned.is_empty() and str(learned.get("about", "")) != "":
		worker.memory.learn_about(str(learned["about"]), str(learned["value"]),
			str(learned["text"]), 0.35, worker.current_order)
	if job.is_empty():
		# A question a step asked rather than the planner: the order it came
		# from is re-run with the answer, or the reply would go nowhere.
		var asked := str(_asked.get(worker.memory.worker_id, ""))
		_asked.erase(worker.memory.worker_id)
		if asked != "":
			_answering = true
			instruct(worker, "%s (%s)" % [asked, reply])
			_answering = false
		return
	_open.erase(worker.memory.worker_id)
	# Before instruct(), not after: a worker still marked as thinking counts as
	# busy now, and would be told they were in the middle of something by the
	# very call meant to restart them.
	worker.stop_thinking()
	var plot: Plot = job["plot"]
	plot.reserved = false
	_answering = true
	instruct(worker, "%s (%s)" % [str(job["instruction"]), reply])
	_answering = false



# ------------------------------------------------------------------- test hooks

## Hand a plan to a worker exactly as the planner's reply would arrive: with the
## job open and a plot held, the way instruct() leaves them, then through
## _on_plan_ready. For the harness, which has no model to wait on.
func accept_plan_for_test(worker: Worker, instruction: String, plot: Plot,
		plan: Dictionary) -> void:
	_open[worker.memory.worker_id] = {
		"worker": worker, "instruction": instruction, "plot": plot,
		"since_ms": Time.get_ticks_msec(),
	}
	_on_plan_ready(worker.memory.worker_id, plan)


## An order as the player would give it, with the plan already decided: the
## same guards as instruct() (nobody takes orders they are not employed to),
## then the same path as the planner's reply. Hiring, dismissing, standing
## orders, corrections and goals are sentences that instruct() answers itself
## and never sends to the planner, so a step naming one is said as the sentence.
func take_plan_for_test(worker: Worker, instruction: String, steps: Array,
		assumptions: Array = []) -> void:
	if steps.size() == 1:
		var only: Dictionary = steps[0]
		var verb := str(only.get("do", ""))
		if verb == "hire":
			_hire_as(worker, str(only.get("role", "")), str(only.get("description", "")), worker)
			return
		if verb in ["dismiss", "standing", "learn", "goal"]:
			instruct(worker, instruction)
			return
	if not worker.hired:
		converse(worker, instruction, "", "", "I do not work for you. Take me on and I might.")
		return
	_forget_held(worker)
	# Only a building wants a plot; a walk or a delivery must not need one.
	var plot: Plot = null
	for s: Variant in steps:
		if str((s as Dictionary).get("do", "")) == "build":
			plot = _choose_plot(worker)
			if plot == null:
				spoke.emit(worker, "There is nowhere left to put it. Clear a plot first.", "refuse")
				return
			plot.reserved = true
			break
	# A build with only a brief is what the planner would have written a spec
	# for; the offline library does that here.
	var filled: Array = []
	for s: Variant in steps:
		var st: Dictionary = (s as Dictionary).duplicate(true)
		if str(st.get("do", "")) == "build" and not st.has("spec"):
			var lib := ArchetypeLibrary.fallback(str(st.get("brief", instruction)),
				worker.memory, plot, town.tier)
			if lib.get("spec", null) is Dictionary:
				st["spec"] = lib["spec"]
				# What the library assumed goes up with the plan, as the planner's would.
				if assumptions.is_empty():
					assumptions = lib.get("assumptions", [])
		filled.append(st)
	accept_plan_for_test(worker, instruction, plot, {
		"kind": "plan", "steps": filled, "assumptions": assumptions, "worker_line": "",
	})


## Who is woken, and where they stand: DailyLife knows the beds.
var daily_life: Node = null

func _wake(worker: Worker) -> void:
	if daily_life != null and daily_life.has_method("wake"):
		daily_life.call("wake", worker)
	else:
		worker.wake()


## A job handed from one villager to another, already decided: the village
## organising itself (VillageCouncil). The same path as an order you give
## with its plan settled, so it runs, reports and is remembered exactly like
## one — but nobody had to be asked to work out what it meant.
func delegate_plan(worker: Worker, said: String, steps: Array) -> void:
	if worker.sleeping:
		_wake(worker)
	# Not a decision of yours, any more than a morning routine is: no plan
	# panel, and it does not count as an order you gave.
	var wid := worker.memory.worker_id
	_from_morning[wid] = true
	take_plan_for_test(worker, said, steps)
	if not _open.has(wid):
		_from_morning.erase(wid)


## Whether somebody is on, or about to start, a job of the dispatcher's.
func has_job(worker: Worker) -> bool:
	var wid := worker.memory.worker_id
	return _open.has(wid) or _running.has(wid)


## The verbs of every job running now, so the village does not send a
## second person to do what somebody is already doing.
func running_verbs() -> Dictionary:
	var out := {}
	for wid: Variant in _running:
		var run: Dictionary = _running[wid]
		for st: Variant in run.get("steps", []):
			if st is Dictionary:
				out[str((st as Dictionary).get("do", ""))] = true
	return out


## Run one step for a worker with no plan around it. True if it was taken.
func run_step_for_test(worker: Worker, step: Dictionary) -> bool:
	var run := {"worker": worker, "steps": [step], "at": 0, "sites": {},
		"assumptions": [], "plot": null, "instruction": ""}
	return _run_step(run, step) != "failed"


# ------------------------------------------------------------- corrections

## Words that make a sentence an order as well as a correction, so "no, thatch
## — build it again" learns and then builds.
const ORDER_WORDS := ["build", "put up", "make", "fence", "plant", "bring", "fetch",
	"sow", "go ", "again", "redo", "do it", "start over on"]


## Returns true if the sentence was ONLY a correction — learned and answered,
## nothing left to do. False lets the rest of instruct() have it.
func _try_critique(worker: Worker, instruction: String) -> bool:
	var learned := Critique.read(instruction)
	if learned.is_empty():
		return false
	var mem := worker.memory
	if str(learned.get("about", "")) == "":
		# A "no" with nothing in it. Asking is the honest move; guessing what
		# was wrong is how the next one is wrong too.
		mem.nudge("morale", -float(learned.get("sting", 0.0)) * float(mem.traits.get("criticism_sensitivity", 0.5)))
		worker.ask_player("What would you have had instead?")
		return true

	if not worker.hired:
		spoke.emit(worker, "You are not my employer.", "talk")
		return true

	mem.learn_about(str(learned["about"]), str(learned["value"]), str(learned["text"]),
		float(learned["weight"]), worker.current_order)
	var sting := float(learned.get("sting", 0.0)) * float(mem.traits.get("criticism_sensitivity", 0.5))
	if sting > 0.0:
		mem.nudge("morale", -sting)
	# Being told what you want is being trusted with it, a little.
	mem.nudge("trust_in_player", 0.03)
	mem.remember(clock.day, "Learned: %s." % str(learned["text"]), 0.05 if sting == 0.0 else -0.1, {
		"kind": "learned", "about": str(learned["about"]), "value": str(learned["value"]),
	})
	spoke.emit(worker, Critique.reaction(mem, learned), "talk")
	# Every preference is a plan the cache must not hand back unchanged.
	ArchetypeLibrary.clear_cache()

	var t := instruction.to_lower()
	for w: String in ORDER_WORDS:
		if t.find(w) >= 0:
			return false                # and on to the order in the same breath
	return true


# ----------------------------------------------------------------- mornings

## A new day: everyone with a standing task lines up for it.
##
## Not the busy — a night watchman still on the round, a builder halfway up a
## wall. The three have their trades' mornings like anyone: Mira opens the
## store and Ren sees to the crop, while Tobias, whose trade has none, waits
## for you. Somebody who was told to wait somewhere is left waiting.
func _on_morning(_day: int) -> void:
	if crew == null:
		return
	for f: Worker in crew.hired():
		if f.goal != null and not f.goal.done and f.goal.rounds < Goal.MAX_ROUNDS:
			_plan_round(f)
	for w: Worker in crew.hired():
		if w.standing_task() == "" or w.busy() or w in _morning_queue:
			continue
		if _open.has(w.memory.worker_id) or _running.has(w.memory.worker_id):
			continue
		_morning_queue.append(w)
	_morning_wait = 0.0


func _tick_morning(delta: float) -> void:
	if _morning_queue.is_empty():
		return
	_morning_wait -= delta
	if _morning_wait > 0.0:
		return
	_morning_wait = MORNING_STAGGER_ONLINE if ai_online() else MORNING_STAGGER_OFFLINE
	var w: Worker = _morning_queue.pop_front()
	if w == null or not is_instance_valid(w) or not w.hired or w.busy() \
			or _open.has(w.memory.worker_id) or w.pending_question != "":
		return
	var task := w.standing_task()
	if task == "":
		return
	_from_morning[w.memory.worker_id] = true
	status.emit("Morning: %s — %s." % [w.display_name(), task])
	_routine_call = true
	instruct(w, task)
	_routine_call = false
	# Answered on the spot — a question, an errand, a refusal that never opened
	# a job — so no plan is coming to consume the flag.
	if not _open.has(w.memory.worker_id):
		_from_morning.erase(w.memory.worker_id)


## "Every morning, bring in the harvest" and its opposite. Sets the task on
## the person, over whatever their job says; "stop" clears it, and clears it
## for good — they go back to waiting to be asked, not to the role's default.
const EVERY_RE := "^(?:every|each) (?:morning|day|dawn)[,:]?\\s+(?<task>.+)$"
const DAILY_RE := "^(?:your|the) (?:daily|morning|standing) (?:job|task|work|order) is[,:]?\\s+(?<task>.+)$"
const STOP_DAILY := ["stop your morning work", "stop your daily work", "no more morning work",
	"no more daily work", "forget the morning job", "forget your daily job",
	"stop doing that every morning", "no standing job", "stop your standing job"]
var _re_every := RegEx.new()
var _re_daily := RegEx.new()


func _try_standing(worker: Worker, instruction: String) -> bool:
	if _re_every.get_pattern() == "":
		_re_every.compile(EVERY_RE)
		_re_daily.compile(DAILY_RE)
	var t := instruction.strip_edges().to_lower().rstrip(".!")
	if t in STOP_DAILY:
		worker.standing = "-"          # set, and empty: nothing, not the role's
		spoke.emit(worker, "Right. I will wait to be asked, then.", "talk")
		return true
	var m := _re_every.search(t)
	if m == null:
		m = _re_daily.search(t)
	if m == null:
		return false
	var task := m.get_string("task").strip_edges()
	if task == "":
		return false
	if not worker.hired:
		spoke.emit(worker, "I do not work for you.", "talk")
		return true
	worker.standing = task
	worker.memory.remember(clock.day, "Told to %s every morning." % task, 0.1)
	spoke.emit(worker, "Every morning, then: %s." % task, "talk")
	return true


# ------------------------------------------------------------------- goals

## "Your goal is to get a farm going." Only somebody who can give orders can
## hold one; everybody else is told so. The first round is planned at once —
## the mornings take it from there.
const GOAL_RE := "^(?:your goal is|goal:|the goal is|see to it that|make sure that|make sure|take charge of|organise|organize|set up|i want you to see to|get)\\s+(?:to )?(?<goal>.+?)[.!]?$"
const DROP_GOAL := ["drop the goal", "forget the goal", "never mind the goal", "stop the goal",
	"forget about the goal", "leave the goal", "no more goal"]
var _re_goal := RegEx.new()


func _try_goal(worker: Worker, instruction: String) -> bool:
	if _re_goal.get_pattern() == "":
		_re_goal.compile(GOAL_RE)
	var t := instruction.strip_edges().to_lower().rstrip(".!")
	if t in DROP_GOAL:
		if worker.goal == null:
			spoke.emit(worker, "I had none.", "talk")
		else:
			spoke.emit(worker, "Right. I will leave the %s be." % _goal_word(worker.goal.text), "talk")
			worker.goal = null
		return true
	var m := _re_goal.search(t)
	if m == null:
		return false
	# "get" alone is nearly every order there is; as a goal it needs the tail —
	# "get a farm going" — or an explicit opener.
	if t.begins_with("get ") and not (t.ends_with(" going") or t.ends_with(" started")
			or t.ends_with(" running") or t.ends_with(" underway") or t.ends_with(" sorted")):
		return false
	var goal_text := m.get_string("goal").strip_edges()
	if goal_text == "":
		return false
	if not worker.hired:
		spoke.emit(worker, "I do not work for you.", "talk")
		return true
	if worker.role == null or not worker.role.can("delegate"):
		# "Set up a market stall" and "organise the wall" are ordinary orders to
		# somebody who cannot hold a goal; only an explicit goal is refused.
		if t.begins_with("set up") or t.begins_with("organise") or t.begins_with("organize") \
				or t.begins_with("get "):
			return false
		spoke.emit(worker, "That wants somebody who can give orders — a foreman, or the mayor. I only do my own work.", "talk")
		return true
	var g := Goal.new()
	g.text = goal_text
	g.given_day = clock.day
	worker.goal = g
	worker.memory.remember(clock.day, "Given the goal: %s." % goal_text, 0.2)
	spoke.emit(worker, "%s. Leave it with me — I will see who we have and set them to it." % _sentence_case(goal_text), "talk")
	_plan_round(worker)
	return true


static func _sentence_case(text: String) -> String:
	if text == "":
		return text
	return text.substr(0, 1).to_upper() + text.substr(1)


static func _goal_word(text: String) -> String:
	var t := text.to_lower()
	for w: String in ["farm", "bakery", "workshop", "orchard", "watch", "trade", "roads", "flock"]:
		if t.find(w) >= 0:
			return w
	return "goal"


func _plan_round(foreman: Worker) -> void:
	var g := foreman.goal
	if g == null or g.done:
		return
	if not _goal_queue.is_empty():
		for q: Dictionary in _goal_queue:
			if q["foreman"] == foreman:
				return                  # yesterday's orders are still going out
	llm.plan_round(foreman, g, crew, town, clock, farm, livestock)


## The morning's orders have come back — from the model, or from the campaign
## library. They go out one at a time; the foreman says where things stand.
func _on_round_ready(worker_id: String, round: Dictionary, source: String) -> void:
	var foreman := crew.get_worker(worker_id)
	if foreman == null or foreman.goal == null:
		return
	var g := foreman.goal
	if round.is_empty():
		foreman.speak("I would not know how to go about %s. Tell me what you want done, one thing at a time." % g.text, "refuse")
		foreman.goal = null
		return
	g.rounds += 1
	var note := str(round.get("note", "")).strip_edges()
	if bool(round.get("done", false)):
		g.done = true
		foreman.speak(note if note != "" else "That is %s seen to." % g.text, "done")
		foreman.memory.remember(clock.day, "Saw the goal through: %s." % g.text, 0.4)
		status.emit("%s: goal met — %s" % [foreman.display_name(), g.text])
		return
	var orders: Array = round.get("orders", [])
	if orders.is_empty():
		foreman.speak(note if note != "" else "Nothing to order today.", "talk")
		return
	for o: Variant in orders.slice(0, Goal.MAX_ORDERS_PER_ROUND):
		if not (o is Dictionary):
			continue
		var od: Dictionary = o
		_goal_queue.append({"foreman": foreman, "who": str(od.get("who", "")).strip_edges(),
			"order": str(od.get("order", "")).strip_edges(), "tries": 0})
	_goal_wait = 0.0
	if note != "":
		foreman.speak(note, "talk")
	status.emit("%s's %s, day %d: %d orders (%s)" % [foreman.display_name(),
		_goal_word(g.text), g.rounds, orders.size(), source])


func _tick_goals(delta: float) -> void:
	if _goal_queue.is_empty():
		return
	_goal_wait -= delta
	if _goal_wait > 0.0:
		return
	_goal_wait = MORNING_STAGGER_ONLINE if ai_online() else MORNING_STAGGER_OFFLINE
	var q: Dictionary = _goal_queue.pop_front()
	var foreman: Worker = q["foreman"]
	if foreman == null or not is_instance_valid(foreman) or foreman.goal == null:
		return
	var who := str(q["who"])
	var order := str(q["order"])
	var target := _resolve_who(who, foreman, order)
	if target == null:
		# Somebody is being taken on, or everybody is busy. Try again in a
		# little while, a few times, and then let it go as refused.
		q["tries"] = int(q["tries"]) + 1
		if int(q["tries"]) < 12:
			_goal_queue.append(q)
			# Somebody is mid-job; a field takes hours. Come back to it rather
			# than asking again in half a second and giving up inside a minute.
			_goal_wait = maxf(_goal_wait, GOAL_RETRY_WAIT)
		else:
			foreman.goal.note(clock.day, who, order, "refused")
			foreman.speak("Nobody free to %s." % order, "refuse")
		return
	if target == foreman:
		foreman.goal.note(clock.day, who, order, "refused")
		return
	foreman.goal.note(clock.day, target.display_name(), order)
	_goal_orders[target.memory.worker_id] = foreman.memory.worker_id
	foreman.speak("%s — %s." % [target.display_name(), order], "talk")
	_routine_call = true
	instruct(target, order)
	_routine_call = false
	# Answered without becoming a job (a question, a keyword errand): nothing
	# will report an outcome, and a stale entry would file the next refusal
	# from this person under the wrong goal.
	if not _open.has(target.memory.worker_id) and not _running.has(target.memory.worker_id):
		_goal_orders.erase(target.memory.worker_id)


## Who an order in a round goes to. A name; "new:<job>", which takes somebody
## on first; "role:<job>", anyone hired as it; "builder", anyone who can build;
## "anyone", whoever is free. Null when the right person is not free yet.
func _resolve_who(who: String, foreman: Worker, _order: String) -> Worker:
	var w := who.to_lower().strip_edges()
	if w.begins_with("new:"):
		var role_name := w.substr(4).strip_edges()
		var id := RoleBook.canonical(Role.id_of(role_name))
		# Somebody already doing that job is preferred over hiring another.
		var have := _idle_with_role(id, foreman)
		if have != null:
			return have
		var free := crew.citizens()
		if free.is_empty():
			return null
		var pick: Worker = null
		var best := INF
		for c: Worker in free:
			var d := c.global_position.distance_squared_to(foreman.global_position)
			if d < best:
				best = d
				pick = c
		_hire_as(pick, role_name, "", foreman)
		# A preset is hired on the spot; a composed job comes back later, and
		# the order is retried when it has.
		return pick if pick.hired else null
	if w.begins_with("role:"):
		return _idle_with_role(RoleBook.canonical(Role.id_of(w.substr(5))), foreman)
	if w == "builder" or w == "a builder" or w == "the builders":
		# Whoever can build, not whoever started with you: Mira keeps the
		# store now, and a homesteader taken on later can put up a wall.
		for b: Worker in crew.hired():
			var id2 := b.memory.worker_id
			if b != foreman and b.role != null and b.role.can("build") and not b.busy() \
					and not _open.has(id2) and not _running.has(id2):
				return b
		return null
	if w == "anyone" or w == "somebody" or w == "someone" or w == "":
		for h: Worker in crew.hired():
			if h != foreman and not h.busy() and not _open.has(h.memory.worker_id) \
					and not _running.has(h.memory.worker_id):
				return h
		return null
	var named := _worker_named(w)
	if named == null or not named.hired:
		return null
	if named.busy() or _open.has(named.memory.worker_id) or _running.has(named.memory.worker_id):
		return null
	return named


func _idle_with_role(role_id: String, foreman: Worker) -> Worker:
	for h: Worker in crew.hired():
		if h == foreman or h.role == null or h.role.id != role_id:
			continue
		if h.busy() or _open.has(h.memory.worker_id) or _running.has(h.memory.worker_id):
			continue
		return h
	return null


## What became of an order given toward a goal, into that goal's log.
func _goal_outcome(worker: Worker, outcome: String) -> void:
	var fid: String = _goal_orders.get(worker.memory.worker_id, "")
	if fid == "":
		return
	_goal_orders.erase(worker.memory.worker_id)
	var foreman := crew.get_worker(fid)
	if foreman == null or foreman.goal == null:
		return
	foreman.goal.mark(worker.display_name(), outcome)


## Where the goal stands, for "how is the farm going?"
func _goal_report(worker: Worker) -> String:
	var g := worker.goal
	if g == null:
		return "I have not been given anything to see to."
	if g.done:
		return "%s — done, as far as I can take it." % _sentence_case(g.text)
	var lines := g.recent_lines(4)
	if lines.is_empty():
		return "%s — I have only just started on it." % _sentence_case(g.text)
	return "%s: day %d. %s." % [_sentence_case(g.text), g.rounds, "; ".join(lines)]


# ------------------------------------------------------------------- roles

## Taking people on and writing jobs up.
##
## Kept as sentence patterns rather than sent to the model, for the same
## reason "wait here" is: they are about the crew, not the world, there is
## nothing to plan, and a forty-second pause before "you're hired" would be
## absurd. The job itself — what a "night watchman" is made of — is the part
## that goes to the model, once, the first time the town hears the name.
## A polite lead-in is still a hire: "I'd like to hire you as a baker" (the
## tutorial's own line) used to fall through to small talk, and the villager
## said yes without being taken on.
const HIRE_RE := "^(?:(?:i'd like to|i would like to|i want to|i wanna|i'd love to|can i|could i|may i|let me|i'll|i will|i'm going to|please|ok|okay|right|then)\\s+)*(?:hire|take on|employ|recruit|sign up)\\s+(?<who>you|me|him|her|them|[a-z]+)\\s+as\\s+(?:a |an |the |my )?(?<role>[a-z][a-z \\-]*?)(?:\\s*[:,;\\-–—]\\s*(?<desc>.+))?[.!]?$"
const HIRED_RE := "^(?:you're|you are|youre|your) hired as\\s+(?:a |an |the |my )?(?<role>[a-z][a-z \\-]*?)(?:\\s*[:,;\\-–—]\\s*(?<desc>.+))?[.!]?$"
const BE_MY_RE := "^(?:be my|work for me as|join me as|you can be my|i want you as)\\s+(?:a |an |the )?(?<role>[a-z][a-z \\-]*?)(?:\\s*[:,;\\-–—]\\s*(?<desc>.+))?[.!]?$"
const DEFINE_RE := "^(?:define|create|make|add|write up|new)\\s+(?:a |an )?(?:new )?(?:role|job)\\s+(?:called |named |for )?(?<role>[a-z][a-z \\-]*?)\\s*(?:[:,;\\-–—]|\\bwho\\b|\\bthat\\b|\\bto\\b)?\\s*(?<desc>.*)$"
const FIRE_RE := "^(?:you're fired|you are fired|youre fired|dismiss(?:ed)?|let you go|i'm letting you go|you can go home for good|you're let go)"

var _re_hire := RegEx.new()
var _re_hired := RegEx.new()
var _re_be_my := RegEx.new()
var _re_define := RegEx.new()
var _re_fire := RegEx.new()


func _compile_role_patterns() -> void:
	_re_hire.compile(HIRE_RE)
	_re_hired.compile(HIRED_RE)
	_re_be_my.compile(BE_MY_RE)
	_re_define.compile(DEFINE_RE)
	_re_fire.compile(FIRE_RE)


const SAVE_WORDS := ["save", "save the game", "save the town", "write it down",
	"save game", "save everything"]
const RESTART_WORDS := ["start over", "start again", "new game", "new town",
	"wipe the save", "reset the game", "reset everything"]


func _try_game(worker: Worker, instruction: String) -> bool:
	var t := instruction.strip_edges().to_lower().rstrip(".!")
	if t in SAVE_WORDS:
		spoke.emit(worker, "Written down.", "talk")
		save_requested.emit()
		return true
	if t in RESTART_WORDS:
		spoke.emit(worker, "Starting again, then.", "talk")
		restart_requested.emit()
		return true
	return false


## Returns true if the instruction was about hiring or roles, whatever it
## then did about it.
func _try_roles(worker: Worker, instruction: String) -> bool:
	if _re_hire.get_pattern() == "":
		_compile_role_patterns()
	var t := instruction.strip_edges().to_lower()

	if _re_fire.search(t) != null:
		if not worker.hired:
			spoke.emit(worker, "I never worked for you.", "talk")
		elif worker.memory.worker_id in ["mira", "tobias", "ren"]:
			spoke.emit(worker, "I am not going anywhere.", "talk")
		else:
			# Whatever plan they were in the middle of goes with them.
			_forget_held(worker)
			# A plan still being written holds a plot; nobody will come for it.
			var pending: Dictionary = _open.get(worker.memory.worker_id, {})
			if not pending.is_empty() and pending.get("plot", null) != null:
				(pending["plot"] as Plot).reserved = false
			_open.erase(worker.memory.worker_id)
			_from_morning.erase(worker.memory.worker_id)
			conversation.call("forget", worker.memory.worker_id)
			crew.dismiss(worker)
			worker.memory.remember(clock.day, "Let go.", -0.3)
			Relationships.record(worker.memory, "dismissed", clock.day, {"quiet": true})
			converse(worker, "", "The person you worked for has just let you go. You are back to being an ordinary resident of the town.",
				"", "Right. I will be about, if you change your mind.")
		return true

	var m := _re_hire.search(t)
	var target := worker
	if m == null:
		m = _re_hired.search(t)
	if m == null:
		m = _re_be_my.search(t)
	if m != null:
		var who := m.get_string("who") if m.names.has("who") else "you"
		if who not in ["", "you", "me", "him", "her", "them"]:
			target = _worker_named(who)
			if target == null:
				spoke.emit(worker, "There is nobody here called %s." % who.capitalize(), "talk")
				return true
		_hire_as(target, m.get_string("role"), m.get_string("desc"), worker)
		return true

	m = _re_define.search(t)
	if m != null and m.get_string("role").strip_edges() != "":
		_define_role(worker, m.get_string("role"), m.get_string("desc"), null)
		return true
	return false


func _worker_named(name: String) -> Worker:
	if crew == null:
		return null
	for w: Worker in crew.workers:
		if w.display_name().to_lower() == name.to_lower():
			return w
	return null


## Taking somebody on as a job. If the town knows the job, it is immediate;
## if not, the job is written up first and the hire waits on it.
func _hire_as(target: Worker, role_name: String, desc: String, asked: Worker) -> void:
	var id := RoleBook.canonical(Role.id_of(role_name))
	if id == "":
		spoke.emit(asked, "As a what?", "question")
		return
	if id == "citizen":
		spoke.emit(asked, "That is not a job, that is just living here.", "talk")
		return
	if target.hired and target.role != null and target.role.id == id:
		spoke.emit(target, "I already am.", "talk")
		return
	if crew.roles.has(id):
		_finish_hire(target, crew.roles.get_role(id))
		return
	_define_role(asked, role_name, desc, target)


## Writing a job up. `then_hire` is who to take on once it exists, or null to
## only define it.
func _define_role(asked: Worker, role_name: String, desc: String, then_hire: Worker) -> void:
	var id := RoleBook.canonical(Role.id_of(role_name))
	if id == "":
		spoke.emit(asked, "What is the job called?", "question")
		return
	if crew.roles.has(id) and then_hire == null:
		spoke.emit(asked, "We have %s already: %s." % [
			Validator.an(crew.roles.get_role(id).name), crew.roles.get_role(id).summary()], "talk")
		return
	if not _pending_hires.has(id):
		_pending_hires[id] = []
	# The same person asked for again while the job is still being written (a
	# goal's retry) is one hire, not one per ask.
	if then_hire != null and then_hire not in (_pending_hires[id] as Array):
		(_pending_hires[id] as Array).append(then_hire)
	spoke.emit(asked, "%s — let me think what that comes to." % role_name.capitalize(), "talk")
	llm.compose_role(id, role_name, desc.strip_edges(), _ctx(asked))


## The job has been written up, by the model or by the keyword composer. It
## is checked like everything else that comes back from a model: a role that
## names something the town has never heard of is refused out loud, not
## quietly trimmed.
func _on_role_ready(key: String, raw: Dictionary, source: String) -> void:
	var waiting: Array = _pending_hires.get(key, [])
	_pending_hires.erase(key)
	var mouth: Worker = waiting[0] if not waiting.is_empty() else _any_hired()

	var err := Validator.check_role(raw)
	if not err.is_empty():
		if mouth != null:
			mouth.speak(str(err["question"]), "refuse")
		refused.emit(mouth, err)
		return

	var role := Role.make(key, str(raw.get("name", key)).strip_edges().to_lower(),
		raw.get("capabilities", []), "")
	role.character = str(raw.get("character", "")).strip_edges()
	role.standing = str(raw.get("standing", "")).strip_edges()
	role.created_day = clock.day
	role.source = source
	# Everybody can walk, stand and talk, whatever the composer left out.
	for base: String in ["go", "wait", "speak"]:
		if base not in role.capabilities:
			role.capabilities.append(base)
	# The classifier's questions for this job, from the engine now and in the
	# job's own words as soon as the model has written them. Orders given in
	# the meantime use the plain wording, which works, just less well.
	role.questions = RoleQuestions.template(role)
	crew.roles.add(role)
	status.emit("New job: %s" % role.summary())
	if source == "model" and llm.available():
		llm.compose_questions(role.id, role, role.questions)

	var line := str(raw.get("line", "")).strip_edges()
	for w: Variant in waiting:
		_finish_hire(w as Worker, role, line)
	if waiting.is_empty() and mouth != null:
		mouth.speak("%s: %s." % [role.name.capitalize(),
			", ".join(role.ready_capabilities())], "talk")


## The job's questions came back in its own words. Laid over the template, so
## nothing the model wrote can change what the classifier may answer.
func _on_questions_ready(key: String, raw: Dictionary) -> void:
	if crew == null or not crew.roles.has(key) or raw.is_empty():
		return
	var role := crew.roles.get_role(key)
	role.questions = RoleQuestions.merge(RoleQuestions.of(role), raw)


func _finish_hire(target: Worker, role: Role, line: String = "") -> void:
	crew.hire(target, role)
	target.memory.remember(clock.day, "Taken on as %s." % Validator.an(role.name), 0.3)
	target.memory.nudge("trust_in_player", 0.1)
	if line == "":
		converse(target, "", "You have just been taken on as the town's %s by the person in front of you. %s" % [
			role.name, role.description], "", "Right. I am your %s, then." % role.name)
	else:
		target.speak(line, "talk")
	plan_accepted.emit(target, ["Taken on as %s." % Validator.an(role.name),
		"Can do: %s." % ", ".join(role.ready_capabilities()),
		("Cannot do yet: %s." % ", ".join(role.planned_capabilities()))
			if not role.planned_capabilities().is_empty() else "Nothing waiting on the town."])


func _any_hired() -> Worker:
	if crew == null:
		return null
	for w: Worker in crew.hired():
		return w
	return null


const STAY_WORDS := ["wait", "stay", "stop", "hold"]
const COME_WORDS := ["follow", "come"]
## How long somebody called over stays by you before their day takes them back.
const COME_STAY_HOURS := 1.0


## Posting a worker: stand there, or come over. Returns true if that is what
## the instruction was.
func _try_posting(worker: Worker, instruction: String) -> bool:
	var text := instruction.to_lower()
	if _has_word(text, STAY_WORDS) and text.length() < 40:
		worker.stop_following()
		worker.employer = null
		worker.home = worker.global_position
		worker.speak("I will wait here, then.", "talk")
		return true
	# "with" alone is "build a bakery with a chimney"; only "with me" is a summons.
	if (_has_word(text, COME_WORDS) or text.find("with me") >= 0
			or text.find("with us") >= 0) and text.length() < 40:
		if _has_word(text, ["follow"]) or text.find("with me") >= 0 or text.find("with us") >= 0:
			_follow_player(worker)
		else:
			_come_to_player(worker)
		return true
	return false


## "Follow me": they fall in behind the player for a few hours, then go back
## to their own day. The crew do not trail the player unasked, but a player
## who says it means it, and the README promises it.
func _follow_player(worker: Worker) -> void:
	if player == null:
		worker.speak("Where are you?", "refuse")
		return
	worker.start_following(player)
	worker.speak("Right behind you. Say \"wait here\" when you want me to stop.", "talk")


## "Come here": one walk to where the player stands, a short stay, then back to
## their own day. Villagers do not trail the player, so this is never a follow.
func _come_to_player(worker: Worker) -> void:
	worker.employer = null
	if player == null:
		worker.speak("Where are you?", "refuse")
		return
	var at: Vector3 = player.global_position
	if worker.global_position.distance_to(at) < 3.0:
		worker.face(at)
		worker.speak("I am right here.", "talk")
		return
	# Set before the walk: free_for_life() is true on an idle walk, and the
	# daily routine would otherwise send them straight back to work.
	worker.stay_put_until = clock.day * 24.0 + clock.hour + COME_STAY_HOURS
	worker.home = at
	if worker.go_near(at):
		worker.speak("Coming.", "talk")
	else:
		worker.stay_put_until = -1.0
		worker.speak("I cannot find a way to you from here.", "refuse")


# ------------------------------------------------------------------ fetching

const DIG_WORDS := ["dig", "fetch", "mine", "quarry", "gather", "collect",
	"get", "bring", "chop", "fell", "cut"]

## Words that mean the dig shortcut should stand aside for the planner.
const GATHER_DECLINE := ["not", "dont", "never", "stop", "no", "unless", "until",
	"if", "hen", "hens", "chicken", "chickens", "sheep", "cow", "cows", "pig",
	"pigs", "goat", "goats", "horse", "horses", "animals", "flock", "build"]
## A material after one of these is where, not what.
const GATHER_PLACE_WORDS := ["to", "near", "by", "into", "beside", "behind",
	"under", "round", "around", "past", "toward", "towards", "at", "next", "on"]

## What a player calls a material, mapped to what the stores call it. The left
## side is the vocabulary of somebody standing in a field; the right side is a
## key in Town.stock.
const MATERIAL_WORDS := {
	"stone": "cobble", "stones": "cobble", "rock": "cobble", "rocks": "cobble",
	"cobble": "cobble", "granite": "granite", "gravel": "gravel",
	"concrete": "concrete", "asphalt": "asphalt",
	"wood": "timber", "timber": "timber", "logs": "timber", "log": "timber",
	"tree": "timber", "trees": "timber", "lumber": "timber",
	"plank": "plank", "planks": "plank", "oak": "dark_oak",
	"thatch": "thatch", "straw": "thatch", "reed": "thatch",
	"sand": "sand", "sandstone": "sandstone", "glass": "glass",
	"clay": "brick", "brick": "brick", "bricks": "brick", "tile": "clay_tile",
	"dirt": "dirt", "soil": "dirt", "earth": "dirt",
	"iron": "steel_frame", "ore": "steel_frame", "steel": "steel_frame",
	"metal": "sheet_metal", "chrome": "chrome",
}


## "go and dig up some iron" — a verb about the ground and a material. Both are
## required: "build a stone wall" has the material and no errand, and "get on
## with it" has the errand and no material.
func _try_gather(worker: Worker, instruction: String) -> bool:
	var text := instruction.to_lower().replace("\u2019", "").replace("'", "")
	if not _has_word(text, DIG_WORDS):
		return false
	# A refusal, or a second job riding along ("gather stone and build a
	# wall"): a dig would do the opposite, or only half of it.
	if _has_word(text, GATHER_DECLINE):
		return false
	for sep: String in [" and ", " then ", ";", " after "]:
		if text.find(sep) >= 0:
			return false
	var mat := ""
	var tokens := text.replace(",", " ").replace(".", " ").split(" ", false)
	for i in tokens.size():
		if not MATERIAL_WORDS.has(tokens[i]):
			continue
		# "Bring the hens to the tree" names a place, not what to fetch.
		var j := i - 1
		if j >= 0 and tokens[j] in ["the", "a", "an", "that", "this", "those", "some"]:
			j -= 1
		if j >= 0 and tokens[j] in GATHER_PLACE_WORDS:
			continue
		mat = str(MATERIAL_WORDS[tokens[i]])
		break
	if mat == "":
		return false

	var units := 240
	for token: String in text.replace(",", " ").split(" ", false):
		if token.is_valid_int():
			units = clampi(int(token), 10, 4000)
			break
	_dig(worker, mat, units)
	return true


static func _has_word(text: String, words: Array) -> bool:
	var t := " %s " % text.to_lower().replace(",", " ").replace(".", " ")
	for w: String in words:
		if t.find(" %s " % w) >= 0:
			return true
	return false
