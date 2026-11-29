extends CharacterBody3D
class_name Worker
## Mira, Tobias or Ren.
##
## State machine per build-order.md slice 3:
##   idle -> walking -> gathering -> building -> reporting
##
## The worker goes away and does the job over in-game hours. That gap is the
## design: if you stand and watch, it is a progress bar; if you wander off and
## come back, it is a surprise. So construction advances whether or not anyone
## is looking, and the worker walks back to tell you when it is done.

signal said(worker: Worker, line: String, kind: String)
signal job_finished(worker: Worker, patch: VoxelPatch)
signal job_failed(worker: Worker, err: Dictionary)
## Any job of any kind is over and this worker's hands are free.
##
## Separate from job_finished because that one carries a patch, and half the
## jobs there are now do not produce one — an errand for six hens leaves nothing
## behind but six hens. The dispatcher runs multi-step orders off this, so it
## has to fire for every kind of work or a plan stalls on its second step.
signal step_done(worker: Worker)

enum State { IDLE, WALKING, GATHERING, BUILDING, REPORTING, ASKING }

## True while the model is still answering something said to this worker (an
## order or a line of talk). Set every frame by the Dispatcher. While it is up
## the worker stands, turns to whoever spoke, and the tag over his head shows
## a thinking badge: a reply that takes five seconds then reads as a man
## considering the question, not as one who ignored it and walked off.
var awaiting_ai := false
var await_face: Node3D = null
var await_since_ms := 0
## Past this the worker moves on regardless, so a hung request can never
## freeze anybody for good. The request itself still lands when it lands.
## Longer than LLM.TIMEOUT (90 s) plus its one retry, because a slow model is
## an accepted trade-off: the worker standing there "preparing the task" for
## a minute or two is the intended look, and the timeout itself ends the wait.
const AWAIT_HOLD_MS := 200000


## Called the moment an order or a line goes to the model, not a frame later:
## the day's routine ticks on its own timer and used to send the worker off to
## bed or into a shop in the gap, which is how an order came back to a worker
## who was "on his way somewhere" and refused it.
func begin_awaiting(face_to: Node3D) -> void:
	if not awaiting_ai:
		await_since_ms = Time.get_ticks_msec()
	awaiting_ai = true
	await_face = face_to


## Standing still for the model right now (the flag, inside the hold cap).
func holding_for_ai() -> bool:
	return awaiting_ai and Time.get_ticks_msec() - await_since_ms < AWAIT_HOLD_MS


## What the model is thinking about for this worker, set by the Dispatcher
## each frame: the order being planned, or "" for a line of talk.
var await_text := ""


## Whole seconds since the current wait began (0 when not waiting).
func thinking_seconds() -> int:
	if not awaiting_ai:
		return 0
	return int((Time.get_ticks_msec() - await_since_ms) / 1000)


## A light line for the wait, in the trade's own terms: "sketching the plan",
## then "working out the materials", then "nearly there" — so a 20 s reply
## reads as somebody getting on with it. Talk is just "thinking".
func thinking_hint() -> String:
	var secs := thinking_seconds()
	if await_text == "":
		return "thinking"
	var builder := role == null or role.id == "builder" or role.can("build")
	var stages: Array = ["sketching the plan", "working out the materials", "checking the plot",
		"nearly there"] if builder else ["thinking it over", "working out the job", "nearly there"]
	var i := mini(int(secs / 8), stages.size() - 1)
	if secs >= 45:
		return "still thinking (a slow reply)"
	return str(stages[i])


## A walk of their own — a stroll, the day's routine taking them to work or
## home — rather than a job. A player's order always takes precedence.
func on_ambient_walk() -> bool:
	return state == State.WALKING and _after_arrival == "idle"


## The walk home to report a finished job, or standing about with the news.
## The job itself is over and the "it is finished" line has been said, so
## somebody you walk up to with the next order takes it rather than telling
## you they are "in the middle of something" all the way home.
func reporting_only() -> bool:
	if job_patch != null or job_quarry != null or job_craft != null \
			or job_field != null or not job_stock.is_empty() or not job_errand.is_empty():
		return false
	if state == State.REPORTING:
		return true
	return state == State.WALKING and _after_arrival == "report"


## Drops a stroll or a report walk for an order given in person.
func yield_to_order() -> void:
	if on_ambient_walk():
		stop_wandering()
	elif reporting_only():
		_path = PackedVector3Array()
		_path_i = 0
		_after_arrival = ""
		state = State.IDLE
		velocity = Vector3.ZERO

const WALK_SPEED := 2.6
const HURRY_SPEED := 4.1
const ARRIVE_DIST := 1.1
## How long a worker stands about after reporting before their hands are free
## again. Long enough for the player to read the line over their head and turn
## round to look at them.
const REPORT_BEAT := 3.0

## Following the employer. The design doc has the crew living in the town, but
## the three of them are the game: if you have to walk back to the well to give
## an instruction, you stop giving instructions. So when they have nothing to do
## they come with you, each to their own side so they do not stand in a stack.
const FOLLOW_SLOT_M := 2.9
## Where each of the three stands, as a bearing off directly-behind. An arc
## rather than a rank: abreast put two of them within a few degrees of one
## another from the player's eye, so aiming at Tobias picked up Ren. Forty
## degrees apart, nobody is ambiguous.
##
## Six, not three, now that the crew can grow. The first three are the arc the
## starting crew always had; the next three are a second, wider arc behind it,
## so a hired fourth does not stand in Mira's spot.
const FOLLOW_BEARINGS: Array[float] = [0.0, -0.72, 0.72, -1.25, 1.25, 0.0]
const FOLLOW_CLOSE := 2.0      ## stop closing in
const FOLLOW_CHASE := 3.6      ## start closing in
const FOLLOW_RUN := 9.0        ## far enough behind to break into a run
const FOLLOW_GIVE_UP := 90.0   ## teleport rather than be lost forever
## Walk up to somebody you have hired and they notice: the head comes round to
## you, and if their hands are free they turn and face you. A small circle on
## purpose — at ten metres the whole crew swivelling to track you across the
## plaza is surveillance, not attention. The second number is where they let
## go, so standing on the line does not flicker them on and off.
const ATTEND_M := 4.0
const ATTEND_LET_GO_M := 5.0

## The one player, for the attention check. Set by the crew when it spawns.
static var player: Node3D = null

## How far round their anchor somebody pottering about their day strays.
const ROUTINE_WANDER_M := 3.5

## Set by main each physics tick: the ground under this body has no collision
## yet. Stand still until it does rather than fall into it.
var ground_wait := false
var memory: WorkerMemory
var body: Humanoid
var nav: NavGrid
var world: VoxelWorld
var clock: GameClock
var town: Town

var state: State = State.IDLE
var home: Vector3 = Vector3.ZERO

# --- current job ---
var job_plot: Plot = null
var job_spec: Dictionary = {}
var job_patch: VoxelPatch = null
var job_construction: Construction = null
## Ploughing and sowing, when the job is a field rather than a building. Only
## one of these two is ever set.
var job_field: FieldWork = null
## Digging a material out of the world. Only one of the three job kinds is
## ever set at a time.
var job_quarry: Quarry = null
## Making shot, powder or a gun at the armoury. Same shape as a quarry job:
## hours on the clock, then a result in the stores.
var job_craft: CraftJob = null
## Getting shot. A worker can be hurt and knocked down; they cannot be
## killed, because the three of them are the game.
var health := 100.0
var _down := 0.0
## Driving animals back and turning them out. The one job with no work in it —
## the whole of it is the walk — so it has no progress object, only a target.
var job_stock: Dictionary = {}
## An errand: a walk with something at the end of it. One job for go, wait,
## station, patrol, harvest, collect, rest and scout, because they differ only
## in what happens on arrival and how long it takes — see take_errand_job.
##   {"kind", "target": Vector3, "hours", "left", "line", "legs": [Vector3],
##    "leg": int, "extra": {...}}
var job_errand: Dictionary = {}
var job_assumptions: Array = []

## Who this person is in the town, and whether they work for you.
##
## Every person is a Worker; a role is what makes one a shepherd and another a
## builder, and `hired` is the difference between somebody who takes your orders
## and somebody who lives here. Citizens are not hired: they wander, they talk,
## and they will take a job if you offer them one.
var role: Role = null
var hired := true
## What this person does each morning without being told. Their own, if you
## have set one ("every morning, bring in the harvest"); otherwise the role's.
## Empty means nothing — most people wait to be asked.
var standing := ""
## A standing objective, for somebody who can give orders. See Goal.
var goal: Goal = null
## How far an idle person drifts from home. Seven metres keeps the crew at
## your elbow; a citizen roams the whole town.
var wander_m := 7.0
var _rehome_left := 0.0
## The ground an idle person keeps to, in metres; empty means anywhere. Set
## for citizens to the town itself. Without it a citizen's home drifted a
## few metres each time it was re-drawn, and in ten minutes one had wandered
## eighty metres out to where no chunk is loaded — and fell through the
## world, mid-errand, with no floor under them and nothing to say about it.
var roam_rect := Rect2()

## Where this job is, said the way a person would say it ("on Mill Street",
## "out past the well"). A building takes it from its plot; a pen has no plot
## to take it from, which is why this is a string and not a Plot.
var job_where := "the town"
var job_started_hour := 0.0
var job_eta_hours := 0.0
var pending_question := ""
## A plan this worker has in hand and cannot start, and what it is short of.
## They are idle in every mechanical sense — they will follow you, they can be
## given something else — but they are not free, and the roster has to say so or
## the player is left wondering why nothing is happening.
var waiting_for := ""
var last_line := ""

var _path: PackedVector3Array = PackedVector3Array()
var _path_i := 0
var _after_arrival := ""
var _idle_target := Vector3.ZERO
var _idle_timer := 0.0
var _speak_timer := 0.0
var _gather_hours := 0.0
var _shown_load := ""           ## what the body is visibly carrying
var _carry_for: VoxelPatch = null
var _carry_cached := "planks"
## Who to walk behind while idle, and where in the huddle this one stands.
var employer: Node3D = null
var follow_slot := 0
var _closing := false
## Progress watchdog. A worker who has stopped covering ground is stuck on
## something, and a stuck worker is a job that never finishes and a player
## waiting for news that will not come.
var _blocked_for := 0.0
## Where he was at the start of the window being judged, and how much of that
## window has run.
var _was_at := Vector3.ZERO
var _since_check := 0.0
## The wall he last walked into, as its outward normal, and how long that
## reading is kept before another is taken.
var _slide := Vector3.ZERO
var _slide_hold := 0.0
## How many times this one walk has had to be rescued. The second time is the
## last: after that he is put where he was going rather than back on his feet.
var _unwedges := 0
## Keeps a following worker from asking for a new route every frame while the
## employer is stood on the far side of a wall.
var _follow_repath := 0.0
## What they are doing on the site this minute, and how long until they pick
## something else and somewhere else to do it.
var _gesture := "plan"
var _gesture_left := 0.0
var _station_left := 0.0
var _repaths := 0
## Standing on a plot waiting for a plan to arrive. Idle, but not free to
## wander off after the employer.
var _holding := false
## The order this worker has been given and is still waiting on a plan for.
##
## The gap between "build me a bakery" and the first voxel is the better part
## of a minute on a free model, and for that whole minute the worker was
## reported as "idle" and behaved like it — they wandered in circles round the
## well, because _tick_idle never asked whether they were in the middle of
## anything. From the player's side that is indistinguishable from the order
## having been dropped on the floor.
var pondering := ""
## The journal id of the order currently being carried out, so that what gets
## built can be filed against what was asked for. Zero between orders.
var current_order := 0

## Where the employer was last frame, and which way he has been travelling.
## The follow slots hang off the heading rather than off his facing.
var _employer_was := Vector3.ZERO
var _employer_heading := Vector3(0.0, 0.0, 1.0)
## Speech is shown in world space rather than in the HUD, so you can tell at a
## glance which of the three said it without reading a name.
var bubble: SpeechBubble
var nametag: NameTag
## Whether they are looking at you right now, and how long until they will
## greet you again — once when you walk up, not every time you step in and out.
var attending := false
var _greet_left := 0.0
var _attend_hold := 0.0
## How long somebody stops for you before going back to what they were doing.
const ATTEND_HOLD_S := 8.0

## "male" or "female". Decides the body and how they are spoken of.
var gender := ""
## Who they are married to (a worker id), the Town id of the house they share,
## and the two places their day moves between: a step inside their own front
## door, and a step inside the door of where they work. INF where there is none.
var partner_id := ""
var home_building_id := -1
var house_pos := Vector3.INF
var work_pos := Vector3.INF
## Where their day has them right now — the workplace, home, the tavern —
## set by DailyLife. They potter about it when nobody needs them. INF leaves
## them to wander as before.
var routine_anchor := Vector3.INF
## In bed. The body lies on the mattress and nothing is simulated until they
## get up again.
var sleeping := false
## Taken up by a conversation the village is having: whoever is talking stays
## where they are until it is over.
var engaged := false
## Inside a building, walking its own small grid rather than the town's (see
## IndoorNav). Physics, gravity and the town pathfinder are all set aside
## while this is set: indoors the top of the world is the roof.
var indoors: IndoorNav = null
var _in_route := PackedVector3Array()
var _in_i := 0
var _in_then := ""
var _potter_t := 0.0
const INDOOR_SPEED := 1.6
## Sent somewhere by you: the routine leaves them be until this game hour
## (absolute: day * 24 + hour).
var stay_put_until := -1.0
const STAY_PUT_HOURS := 3.0


func setup(mem: WorkerMemory, n: NavGrid, w: VoxelWorld, c: GameClock, t: Town) -> void:
	memory = mem
	nav = n
	world = w
	clock = c
	town = t

	var shape := CollisionShape3D.new()
	var cap := CapsuleShape3D.new()
	cap.radius = 0.3
	cap.height = 1.6
	shape.shape = cap
	shape.position.y = 0.8
	add_child(shape)

	# Workers collide with the world and with nothing else. On the shared layer
	# the three of them jammed each other in doorways, and walking into one
	# pushed them off the path they were following — the animals were already
	# set up this way for the same reason.
	collision_layer = 0
	collision_mask = 1

	body = Humanoid.new()
	gender = Crew.gender_of(mem.worker_id)
	_style_body()
	body.gender = gender
	add_child(body)

	# A talk target on layer 4, which is what the player's look ray reads.
	var area := Area3D.new()
	area.collision_layer = 4
	area.collision_mask = 0
	var acs := CollisionShape3D.new()
	var asphere := CapsuleShape3D.new()
	# Close to the width of the body. At 0.9 m this was a metre and a half
	# across, and two workers standing near each other became one target the
	# player could not choose between.
	asphere.radius = 0.62
	asphere.height = 2.4
	acs.shape = asphere
	acs.position.y = 1.0
	area.add_child(acs)
	add_child(area)

	bubble = SpeechBubble.new()
	add_child(bubble)

	# A name over the head, so the three of them are learnable on sight. It
	# sizes and fades itself from the camera distance (see NameTag).
	nametag = NameTag.new()
	add_child(nametag)
	nametag.setup(self)

	floor_max_angle = deg_to_rad(55.0)
	floor_snap_length = 0.5


## Three people the player has to tell apart instantly and remember for hours.
## Colour alone does not do that at forty metres in a brown town, so each one
## also gets a different silhouette above the shoulders and a different cut
## below them.
func _style_body() -> void:
	match memory.worker_id:
		"mira":
			# Warm, quick, sleeves already rolled up before you finish asking.
			body.cloth_colour = Color("#c4632f")
			body.accent_colour = Color("#e8ae4e")
			body.hair_colour = Color("#5d2f18")
			body.body_colour = Color("#c99070")
			body.accessory = "scarf"
			body.rolled_sleeves = true
		"tobias":
			# Cool, buttoned, a long coat and a flat cap. Grey at the temples.
			body.cloth_colour = Color("#44546a")
			body.accent_colour = Color("#8c96a6")
			body.hair_colour = Color("#8a8a86")
			body.body_colour = Color("#b08a68")
			body.accessory = "cap"
			body.long_coat = true
		"ren":
			# A broad-brimmed hat with a band, and the loudest green in town.
			body.cloth_colour = Color("#3f7a4c")
			body.accent_colour = Color("#b9cf5e")
			body.hair_colour = Color("#22201c")
			body.body_colour = Color("#7d5638")
			body.accessory = "brim"
		"greta":
			# The baker: a floury apron over russet, a headscarf, sleeves up.
			body.cloth_colour = Color("#9c4f3a")
			body.accent_colour = Color("#e6c98a")
			body.hair_colour = Color("#c8a26a")
			body.body_colour = Color("#d8b090")
			body.accessory = "scarf"
			body.rolled_sleeves = true
		"lena":
			# Out with the animals all day: a blue dress and a straw hat.
			body.cloth_colour = Color("#4a6b9a")
			body.accent_colour = Color("#d9c27a")
			body.hair_colour = Color("#3b2a1c")
			body.body_colour = Color("#a87a58")
			body.accessory = "brim"
		"anselm":
			# The innkeeper: a long coat, a full beard, and no hat indoors.
			body.cloth_colour = Color("#6e5c8a")
			body.accent_colour = Color("#c9a38a")
			body.hair_colour = Color("#9a8a7a")
			body.body_colour = Color("#c99070")
			body.accessory = ""
			body.long_coat = true
		_:
			# Everybody else. Dressed from their name, so the same citizen looks
			# the same every time the town is raised, and no two of a dozen look
			# alike — the crew are told apart by their clothes, and so should
			# the person you are about to hire be.
			var h := hash(memory.worker_id)
			var rng := RandomNumberGenerator.new()
			rng.seed = h
			var cloths: Array[String] = ["#6b5b95", "#88705c", "#5c7d88", "#8a5c5c",
				"#7a8a5c", "#5c6e8a", "#8a7d5c", "#6e5c8a", "#5c8a7a", "#8a6a5c"]
			var accents: Array[String] = ["#d9c27a", "#c9a38a", "#a3c9c2", "#c99a9a",
				"#b8c98a", "#9ab0c9"]
			var hairs: Array[String] = ["#2a1e14", "#4a3220", "#7a5a3a", "#8a8a86",
				"#1e1a16", "#b08a5a"]
			var skins: Array[String] = ["#c99070", "#b08a68", "#7d5638", "#d8b090",
				"#8c6444", "#a87a58"]
			body.cloth_colour = Color(cloths[rng.randi() % cloths.size()])
			body.accent_colour = Color(accents[rng.randi() % accents.size()])
			body.hair_colour = Color(hairs[rng.randi() % hairs.size()])
			body.body_colour = Color(skins[rng.randi() % skins.size()])
			var hats: Array[String] = ["", "", "cap", "scarf", "brim", ""]
			body.accessory = hats[rng.randi() % hats.size()]
			body.long_coat = rng.randf() < 0.3


func display_name() -> String:
	return memory.display_name


## Free to be taken up by their own day: not on a job, not waiting on a plan
## or a question, not asleep, not mid-conversation. A stroll counts as free —
## it is what somebody does with nothing to do.
func free_for_life() -> bool:
	if sleeping or engaged or _holding or pondering != "" or pending_question != "":
		return false
	if is_following():
		return false
	# Waiting on the model for something the player said: not free for the
	# day's routine, or they would walk off (or go to bed) mid-thought.
	if holding_for_ai():
		return false
	if state == State.IDLE:
		return true
	return state == State.WALKING and _after_arrival == "idle"


## A walk to the nearest ground the crew can stand on by `at`. False when
## there is none near enough to try.
func go_near(at: Vector3) -> bool:
	var cell := nav.nearest_walkable(nav.to_cell(at), 6)
	if not nav.is_walkable(cell):
		return false
	var go := nav.to_world(cell)
	go.y = world.ground_m(go.x, go.z)
	return walk_to(go, "idle")


## A line out loud in the bubble, and nothing else: talk between villagers,
## not something said to you, so it does not go in your conversation log.
func say_aloud(line: String) -> void:
	if bubble != null:
		bubble.say(line, "talk", clampf(2.4 + line.length() * 0.045, 3.0, 7.0))


func face(at: Vector3) -> void:
	var to := at - global_position
	if Vector2(to.x, to.z).length() > 0.3:
		rotation.y = atan2(to.x, to.z)


# --------------------------------------------------------------- indoors

## Step in off the front step: from here the building's own grid has them.
func enter_building(nav: IndoorNav) -> void:
	if nav == null or not nav.usable():
		return
	stop_wandering()
	_path = PackedVector3Array()
	_path_i = 0
	velocity = Vector3.ZERO
	indoors = nav
	_in_route = PackedVector3Array()
	global_position = nav.exit_point()
	_potter_t = 0.0


## Straight inside, standing at `at` — for somebody who arrives out of sight.
func appear_inside(nav: IndoorNav, at: Vector3) -> void:
	enter_building(nav)
	if indoors != null:
		global_position = indoors.world_of(indoors.cell_of(at)) if indoors.contains(at) \
			else indoors.random_spot()


## Out onto the step in front of the door, back on the town's ground.
func leave_building() -> void:
	if indoors == null:
		return
	var out := indoors.exit_point()
	indoors = null
	_in_route = PackedVector3Array()
	_in_then = ""
	global_position = Vector3(out.x, out.y + 0.1, out.z)
	velocity = Vector3.ZERO
	_idle_timer = randf_range(0.5, 2.0)


## Walk somewhere inside. `then` is "exit" to step out of the door at the end.
func indoor_walk_to(at: Vector3, then: String = "") -> bool:
	if indoors == null:
		return false
	var r := indoors.route(global_position, at)
	if r.is_empty():
		return false
	_in_route = r
	_in_i = 0
	_in_then = then
	return true


func indoor_walking() -> bool:
	return indoors != null and not _in_route.is_empty()


func _indoor_tick(delta: float) -> void:
	velocity = Vector3.ZERO
	var speed := 0.0
	if not _in_route.is_empty():
		var goal := _in_route[_in_i]
		var to := Vector3(goal.x - global_position.x, 0.0, goal.z - global_position.z)
		var d := to.length()
		var stepm := INDOOR_SPEED * memory.work_rate() * delta
		if d <= stepm:
			global_position = Vector3(goal.x, goal.y, goal.z)
			_in_i += 1
			if _in_i >= _in_route.size():
				_in_route = PackedVector3Array()
				if _in_then == "exit":
					_in_then = ""
					leave_building()
					return
				_in_then = ""
		else:
			global_position += to / d * stepm
			global_position.y = goal.y
			rotation.y = lerp_angle(rotation.y, atan2(to.x, to.z), minf(delta * 10.0, 1.0))
			speed = INDOOR_SPEED
	_update_attention(delta)
	if state == State.BUILDING:
		body.work(delta, _gesture)
	else:
		body.animate(delta, speed, false)
		if attending and speed == 0.0:
			var face_to := player.global_position - global_position
			rotation.y = lerp_angle(rotation.y, atan2(face_to.x, face_to.z), delta * 4.0)
	var eye := global_position + Vector3(0.0, 1.5, 0.0)
	if attending:
		eye = player.global_position + Vector3(0.0, 1.6, 0.0)
	body.attend(delta, eye, attending)


## Somebody at home or at work with nothing on: across the room now and then,
## and otherwise standing about.
func _potter(delta: float) -> void:
	if indoor_walking() or (attending and _attend_hold < ATTEND_HOLD_S):
		return
	_potter_t -= delta
	if _potter_t > 0.0:
		return
	_potter_t = randf_range(6.0, 16.0)
	indoor_walk_to(indoors.random_spot())


## Sent to a building by name ("go home"): in through the door rather than
## stood on the step, and left there a while — the day's routine does not
## march them straight back out.
func _go_inside_if_asked(extra: Dictionary) -> void:
	var bid := int(extra.get("enter", -1))
	if bid < 0 or town == null:
		return
	for rec: Dictionary in town.buildings:
		if int(rec["id"]) == bid:
			var nav := IndoorNav.of(rec.get("patch", null))
			if nav != null and nav.usable():
				enter_building(nav)
				indoor_walk_to(nav.random_spot())
				stay_put_until = clock.day * 24.0 + clock.hour + STAY_PUT_HOURS
			return


## Where they live, in their own words — what they say when asked, and what
## the planner is told so "go home" means their own front door.
func home_sentence(town_ref: Town = null) -> String:
	var t := town_ref if town_ref != null else town
	if home_building_id < 0 or t == null:
		return ""
	for rec: Dictionary in t.buildings:
		if int(rec["id"]) != home_building_id:
			continue
		var with := ""
		if partner_id != "":
			var crew_node := get_parent() as Crew
			var other: Worker = crew_node.get_worker(partner_id) if crew_node != null else null
			if other != null:
				with = " with %s" % other.display_name()
		var walls := str((rec.get("spec", {}) as Dictionary).get("materials", {}).get("walls", ""))
		var kind := "%s cottage" % ("stone" if walls in ["granite", "sandstone"] else "timber") \
			if str(rec["archetype"]) == "cottage" else str(rec["archetype"]).replace("_", " ")
		return "I live in the %s on %s%s." % [kind, str(rec["street"]), with]
	return ""


## Where to put somebody back on a load: indoors and in bed are both under a
## roof, and a save puts people back on the top of the world.
func outdoor_position() -> Vector3:
	if indoors != null:
		return indoors.exit_point()
	return global_position


## Into bed: feet at `feet`, lying along `yaw` with the head at the
## headboard. Physics goes off and stays off until wake().
func lie_down(feet: Vector3, yaw: float) -> void:
	stop_wandering()
	_path = PackedVector3Array()
	_path_i = 0
	_in_route = PackedVector3Array()
	velocity = Vector3.ZERO
	sleeping = true
	set_physics_process(false)
	global_position = feet
	rotation.y = yaw
	body.lie(true)


## Up again, standing at `stand` (beside the bed) or where they are.
func wake(stand: Vector3 = Vector3.INF) -> void:
	if not sleeping:
		return
	sleeping = false
	body.lie(false)
	if stand != Vector3.INF and indoors != null:
		global_position = indoors.world_of(indoors._nearest_open(indoors.cell_of(stand)))
	elif stand != Vector3.INF:
		global_position = stand + Vector3(0, 0.15, 0)
	else:
		global_position = Vector3(global_position.x,
			world.ground_m(global_position.x, global_position.z) + 0.3, global_position.z)
	set_physics_process(true)
	_idle_timer = randf_range(1.0, 4.0)


## Who they are to the people they live with, in a sentence the model can be
## given: "You are a woman. You are married to Tobias, the town's builder. You
## live together in your house on Well Row."
func family_line(town_ref: Town = null) -> String:
	var bits: Array[String] = []
	if gender != "":
		bits.append("You are a %s." % ("woman" if gender == "female" else "man"))
	if partner_id != "":
		var crew_node := get_parent() as Crew
		var other: Worker = crew_node.get_worker(partner_id) if crew_node != null else null
		if other != null:
			var trade := other.role.name if other.role != null and other.role.id != "citizen" else ""
			bits.append("You are married to %s%s." % [other.display_name(),
				(", the town's " + trade) if trade != "" else ""])
	if home_building_id >= 0 and town_ref != null:
		for rec: Dictionary in town_ref.buildings:
			if int(rec["id"]) == home_building_id:
				bits.append("You live together in your house on %s." % str(rec["street"]))
				break
	return " ".join(bits)


## The morning's job, if any: the one set on this person, else the role's.
func standing_task() -> String:
	# "-" is the player having said "stop": deliberately nothing, and not the
	# role's default either.
	if standing == "-":
		return ""
	if standing != "":
		return standing
	if role != null:
		return role.standing
	return ""


## Whether this worker's hands are spoken for.
##
## Includes the thinking phase, which it did not before. A worker walking to a
## plot with an order they have not seen the plan for yet is not available: not
## for a fetching errand, not for a second instruction, and not to be painted
## in the roster as though they were standing about.
func busy() -> bool:
	if _holding or pondering != "":
		return true
	return state != State.IDLE and state != State.ASKING


# ------------------------------------------------------------------ movement

## How hard a worker has to be failing before anything is done about it.
##
## Ground actually covered, over half a second, against the ground he meant to
## cover. Both halves of that matter and both were got wrong once:
##
##   - Distance to the next waypoint is not headway. A worker scraping along a
##     wall he cannot get round is going nowhere, but the gap to the waypoint
##     shrinks the whole time, so the first watchdog never fired at all.
##   - Neither is distance covered this frame. A body wedged in a corner still
##     twitches a centimetre each way every frame as the solver pushes it out
##     and the steering pushes it back, so a per-frame test says he is walking
##     — and one of them stood in the same square metre for a minute with the
##     watchdog perfectly content.
const CHECK_WINDOW := 0.5          ## how long a stretch headway is judged over
const HEADWAY_FRACTION := 0.3      ## of the distance he meant to cover
## The ladder, in seconds of no headway. Only ever a whole number of windows,
## since that is the granularity the counter moves in — SLIDE_AFTER is really
## "on the first window he loses".
const SLIDE_AFTER := 0.4           ## start feeling along the wall
const REPATH_AFTER := 2.0          ## ask for a different route
const SKIP_AFTER := 4.5            ## give up on this waypoint
const UNWEDGE_AFTER := 7.5         ## put him back on open ground
const MAX_REPATHS := 3
## The tallest thing a worker steps up without it being a wall. A doorstep, a
## kerb, one course of foundation.
const STEP_UP_M := 0.7


func _physics_process(delta: float) -> void:
	if indoors != null:
		if holding_for_ai():
			# Indoors too: no pottering across the kitchen while thinking.
			_in_route = PackedVector3Array()
		_indoor_tick(delta)
		_tick_state(delta)
		return
	# No ground under them is not a fall, it is a chunk that is not loaded.
	# Stand still until it is. And a body that is somehow well below the
	# ground that IS loaded has slipped through a seam: put it back on top.
	var col := VoxelWorld.to_voxel(global_position)
	if ground_wait or world.height_at(col.x, col.z) < 0:
		velocity = Vector3.ZERO
		return
	var floor_m := world.ground_m(global_position.x, global_position.z)
	if global_position.y < floor_m - 4.0:
		global_position.y = floor_m + 0.3
		velocity = Vector3.ZERO

	if not is_on_floor():
		velocity.y -= 22.0 * delta
	else:
		velocity.y = 0.0

	var planar := 0.0
	if holding_for_ai():
		velocity.x = move_toward(velocity.x, 0.0, 18.0 * delta)
		velocity.z = move_toward(velocity.z, 0.0, 18.0 * delta)
		if await_face != null and is_instance_valid(await_face):
			face(await_face.global_position)
		move_and_slide()
		_update_attention(delta)
		return
	if not _path.is_empty():
		planar = _follow_path(delta)
	elif _tags_along():
		planar = _steer_to_employer(delta)
	else:
		velocity.x = move_toward(velocity.x, 0.0, 18.0 * delta)
		velocity.z = move_toward(velocity.z, 0.0, 18.0 * delta)

	move_and_slide()
	_note_headway(planar, delta)

	_update_attention(delta)
	if state == State.BUILDING and _path.is_empty():
		_face_the_work(delta)
		body.work(delta, _gesture)
	else:
		var load_kind := _carry_kind()
		body.animate(delta, planar, load_kind != "")
		_show_load(load_kind)
		# Fetching: bent to the pile, hefting a bundle, rather than standing.
		if state == State.GATHERING and job_construction != null and planar < 0.1:
			body.work(delta, "lift")
		# Nothing in their hands and nowhere to be: turn and face you.
		elif attending and planar < 0.1 and _path.is_empty():
			var face := player.global_position - global_position
			rotation.y = lerp_angle(rotation.y, atan2(face.x, face.z), delta * 4.0)
	var eye := global_position + Vector3(0.0, 1.5, 0.0)
	if attending:
		eye = player.global_position + Vector3(0.0, 1.6, 0.0)
	body.attend(delta, eye, attending)

	_tick_state(delta)


## Whether the player is close enough to have their attention. Hired people
## only: a citizen has no reason to stop what they are doing for you.
func _update_attention(delta: float) -> void:
	_greet_left = maxf(_greet_left - delta, 0.0)
	var was := attending
	attending = false
	if not hired or _down > 0.0 or player == null or not is_instance_valid(player):
		return
	var d := Vector2(player.global_position.x - global_position.x,
		player.global_position.z - global_position.z).length()
	attending = d < (ATTEND_LET_GO_M if was else ATTEND_M)
	_attend_hold = _attend_hold + delta if attending else 0.0
	if attending and not was and _greet_left <= 0.0:
		_greet_left = 90.0
		# A word only when it will not talk over something that matters.
		var quiet: bool = bubble == null or not bubble.visible
		if quiet and pending_question == "" and state != State.ASKING \
				and state != State.REPORTING:
			murmur(_greeting())


func _greeting() -> String:
	if state == State.BUILDING:
		return _one_of(["Coming along.", "Nearly there.", "Busy, but listening.",
			"Hands full, ears open."])
	if busy():
		return _one_of(["On my way.", "Still on it.", "Won't be long."])
	return _one_of(["Need something?", "At your service.", "Boss.", "Here."])


## What they are carrying right now, for the picture only: the material of the
## building they are walking out to, a basket on the way to bring in a harvest.
func _carry_kind() -> String:
	if state != State.WALKING:
		return ""
	if job_patch != null:
		if job_patch != _carry_for:
			_carry_for = job_patch
			_carry_cached = CarriedItem.kind_for_patch(job_patch)
		return _carry_cached
	if not job_errand.is_empty() and str(job_errand.get("kind", "")) in ["harvest", "collect"]:
		return "basket"
	return ""


## Puts the load in their arms, and when they put it down at a site, leaves it
## there as a pile for the length of the job.
func _show_load(kind: String) -> void:
	if kind == _shown_load:
		return
	var was := _shown_load
	_shown_load = kind
	CarriedItem.set_on(body, kind)
	if kind == "" and was != "" and job_construction != null:
		var fwd := Vector3(sin(rotation.y), 0.0, cos(rotation.y))
		var at := global_position + fwd * 0.9
		at.y = world.ground_m(at.x, at.z)
		job_construction.drop_material(was, at)


## Whether the last half second actually went anywhere, and which way to lean
## if it did not.
##
## Sliding is worked out here rather than in the steering because the wall
## normal only exists once move_and_slide has already run into something.
func _note_headway(wanted: float, delta: float) -> void:
	if wanted <= 0.0:
		_blocked_for = 0.0
		_slide = Vector3.ZERO
		_since_check = 0.0
		_was_at = global_position
		return

	# Held for half a second once taken. A normal read fresh every frame flips
	# as he rocks between two faces of a corner, and a slide direction that
	# flips with it is the rocking rather than a way out of it.
	if is_on_wall():
		_slide_hold -= delta
		if _slide == Vector3.ZERO or _slide_hold <= 0.0:
			var n := get_wall_normal()
			n.y = 0.0
			if n.length() > 0.01:
				_slide = n.normalized()
				_slide_hold = 0.5

	_since_check += delta
	if _since_check < CHECK_WINDOW:
		return
	var net := Vector2(global_position.x - _was_at.x,
		global_position.z - _was_at.z).length()
	var wanted_m := wanted * _since_check * HEADWAY_FRACTION
	_was_at = global_position
	_since_check = 0.0
	if net >= wanted_m:
		_blocked_for = 0.0
		_slide = Vector3.ZERO
		return
	_blocked_for += CHECK_WINDOW


## Turns a direction the worker wants to go in into one they can actually go
## in, given whatever they last walked into.
func _steer(dir: Vector3) -> Vector3:
	if _blocked_for < SLIDE_AFTER or _slide == Vector3.ZERO:
		return dir
	# Two ways along a wall; take the one that is not backwards.
	var along := Vector3(-_slide.z, 0.0, _slide.x)
	if along.dot(dir) < 0.0:
		along = -along
	# A little push off the wall as well, or he shaves along it and catches on
	# the next corner exactly as he caught on this one.
	return (along + _slide * 0.25 + dir * 0.2).normalized()


## A doorstep is not a wall. Rather than the old hop — which fired every frame
## a worker touched anything, and was itself most of how they ended up on
## rooftops — this measures the ground just ahead and lifts him onto it only if
## it is a step rather than a storey, and only if there is room over it.
func _try_step_up(dir: Vector3) -> void:
	if not is_on_floor() or not is_on_wall():
		return
	var ahead := global_position + dir * 0.55
	var top := world.ground_m(ahead.x, ahead.z)
	var rise := top - global_position.y
	if rise <= 0.05 or rise > STEP_UP_M:
		return
	var head := VoxelWorld.to_voxel(Vector3(ahead.x, top + 1.9, ahead.z))
	if world.is_solid(head):
		return
	global_position.y = top + 0.02
	velocity.y = 0.0


func _follow_path(delta: float) -> float:
	var target := _path[_path_i]
	var to := Vector3(target.x - global_position.x, 0.0, target.z - global_position.z)
	if to.length() < ARRIVE_DIST:
		_path_i += 1
		if _path_i >= _path.size():
			_path = PackedVector3Array()
			_path_i = 0
			_repaths = 0
			_blocked_for = 0.0
			_slide = Vector3.ZERO
			_on_arrived()
			return 0.0
		target = _path[_path_i]
		to = Vector3(target.x - global_position.x, 0.0, target.z - global_position.z)

	var speed := WALK_SPEED * memory.work_rate()
	if _after_arrival == "report":
		speed = HURRY_SPEED * memory.work_rate()
	var dir := to.normalized()
	var go := _steer(dir)
	velocity.x = go.x * speed
	velocity.z = go.z * speed

	# Face where they are going. Workers who moonwalk are not people, and +Z
	# is the front of every model in the project.
	rotation.y = lerp_angle(rotation.y, atan2(go.x, go.z), delta * 7.0)

	_try_step_up(go)
	_unwedge()
	return speed


## What to do about a worker who has been getting nowhere for a while.
##
## A ladder, gentlest first, because every rung is more of a lie than the one
## before it. Leaning along the wall is free and usually enough. A fresh route
## costs a search. Skipping the waypoint admits the route was wrong. Only the
## last rung moves a body through the world, and by the time it fires the
## alternative is a worker stood against a bakery for the rest of the session
## with a job the player is still waiting to hear about.
func _unwedge() -> void:
	if _blocked_for < REPATH_AFTER:
		return
	var goal: Vector3 = _path[_path.size() - 1]

	if _blocked_for < SKIP_AFTER:
		if _repaths >= MAX_REPATHS:
			return
		_repaths += 1
		var after := _after_arrival
		var keep := state != State.WALKING
		var had := _path
		var had_i := _path_i
		# A search that comes back with nothing must not leave him with no
		# route and no errand: walk_to empties both on the way out, and a
		# worker in that state simply stops, mid-job, for good. Put the old
		# route back and let the ladder carry on to the next rung.
		if not walk_to(goal, after, keep):
			_path = had
			_path_i = had_i
			_after_arrival = after
			_blocked_for = SKIP_AFTER
		return

	if _blocked_for < UNWEDGE_AFTER:
		if _path_i < _path.size() - 1:
			_path_i += 1
			_blocked_for = REPATH_AFTER
			_slide = Vector3.ZERO
		return

	_blocked_for = 0.0
	_repaths = 0
	_slide = Vector3.ZERO
	_unwedges += 1
	if _unwedges < 2:
		# Back onto open ground. The nav grid is asked where that is rather
		# than dropping him on the waypoint: a waypoint can sit under an eave,
		# and the old version put a wedged worker straight back into the place
		# he was wedged in.
		var here := nav.nearest_walkable_world(global_position)
		global_position = Vector3(here.x, world.ground_m(here.x, here.z) + 0.3, here.z)
		velocity = Vector3.ZERO
		return

	# Twice is enough. Whatever is wrong with this route is not going to come
	# right by trying it again, and a job the player is waiting on matters more
	# than the walk to it looking honest, so he finishes the journey the only
	# way left and gets on with the work.
	var end := nav.nearest_walkable_world(goal)
	global_position = Vector3(end.x, world.ground_m(end.x, end.z) + 0.3, end.z)
	velocity = Vector3.ZERO
	_path = PackedVector3Array()
	_path_i = 0
	_unwedges = 0
	_on_arrived()


## Whether the worker should be trailing the player right now. Only when idle:
## a worker who abandons a half-built wall because you walked past is not a
## worker, and being asked a question is a conversation you are standing in.
## Nobody trails the player any more: between jobs the crew live their own
## day like every other villager (_tick_idle), and only an order redirects them.
##
## The one exception is being asked: "follow me" sets following_until, and
## until then (or "wait here", or a job) they fall in behind the player.
## Without it "follow me" answered "I am right here." and then stayed put.
func _tags_along() -> bool:
	return is_following() and state == State.IDLE and not _holding


## Game hour (day * 24 + hour) until which "follow me" holds.
var following_until := -1.0
## How long one "follow me" lasts, in game hours, before they go back to
## their own day. A player who forgets they asked is not trailed for a week.
const FOLLOW_HOURS := 6.0


func is_following() -> bool:
	if employer == null or following_until < 0.0 or clock == null:
		return false
	return clock.day * 24.0 + clock.hour < following_until


func start_following(who: Node3D) -> void:
	employer = who
	following_until = clock.day * 24.0 + clock.hour + FOLLOW_HOURS
	stop_wandering()
	if indoors != null:
		leave_building()
	seed_follow(who.global_position)


func stop_following() -> void:
	following_until = -1.0


## Direct steering rather than a path. Following happens at three metres and
## changes target every frame, which is the one case A* is worse at than
## walking straight at the thing — and the crew follows you off the nav grid
## and into open country, where there is no graph to search at all.
func _steer_to_employer(delta: float) -> float:
	_track_employer(delta)
	var want := _follow_spot()
	var to := Vector3(want.x - global_position.x, 0.0, want.z - global_position.z)
	var d := to.length()

	if d > FOLLOW_GIVE_UP:
		# Lost. Rather than trudge home across a continent, catch up off screen.
		global_position = Vector3(want.x, world.ground_m(want.x, want.z) + 0.3, want.z)
		velocity = Vector3.ZERO
		return 0.0

	# Hysteresis, or the crew jitters in and out of range at exactly one radius.
	if _closing and d < FOLLOW_CLOSE:
		_closing = false
	elif not _closing and d > FOLLOW_CHASE:
		_closing = true

	if not _closing:
		velocity.x = move_toward(velocity.x, 0.0, 18.0 * delta)
		velocity.z = move_toward(velocity.z, 0.0, 18.0 * delta)
		# Turn to face the employer while waiting, so they read as attending.
		var face := employer.global_position - global_position
		if face.length() > 0.4:
			rotation.y = lerp_angle(rotation.y, atan2(face.x, face.z), delta * 5.0)
		return 0.0

	var speed := (HURRY_SPEED if d > FOLLOW_RUN else WALK_SPEED) * memory.work_rate()
	var dir := to / maxf(d, 0.001)
	var go := _steer(dir)
	velocity.x = go.x * speed
	velocity.z = go.z * speed
	rotation.y = lerp_angle(rotation.y, atan2(go.x, go.z), delta * 7.0)
	_try_step_up(go)

	# Walking straight at the employer is right up until a house is in the way.
	# Leaning along a wall gets somebody round a corner; it does not get them
	# round a whole building, so after a couple of seconds of getting nowhere
	# the crew stops improvising and asks for a route like anybody else.
	#
	# Only from a distance, though. Within a few metres there is nothing
	# between them worth routing around, and a follower who switches to a path
	# walks all the way onto their slot instead of easing up short of it —
	# which reads as the crew shuffling about while you stand still.
	_follow_repath -= delta
	if d > FOLLOW_CHASE * 1.6 and _blocked_for > REPATH_AFTER \
			and _follow_repath <= 0.0:
		_follow_repath = 3.0
		_blocked_for = 0.0
		_slide = Vector3.ZERO
		walk_to(want, "idle", true)
	return speed


## A fan behind the employer, one slot each.
##
## Behind where he has been WALKING, not behind where he is currently looking.
## Taken off his facing, the whole crew slid round to stay at his back the
## instant he turned his head — so turning to look at somebody chased them out
## of view, and there was no way to put one in the crosshair and speak to them.
##
## The heading only updates while he is actually moving, which is what makes
## standing still and turning round work: the anchor is frozen, so they hold
## their ground and you can face whichever one you want.
func _follow_spot() -> Vector3:
	var bearing: float = FOLLOW_BEARINGS[follow_slot % FOLLOW_BEARINGS.size()]
	var out := (-_employer_heading).rotated(Vector3.UP, bearing)
	# Each ring of six stands a pace and a half further back than the last.
	var ring := follow_slot / FOLLOW_BEARINGS.size()
	var back := 1.0 if follow_slot % FOLLOW_BEARINGS.size() < 3 else 1.55
	return employer.global_position + out * FOLLOW_SLOT_M * (back + ring * 0.9)


## Starts the tracker where the employer actually is, so the first frame of the
## game is not a scramble away from the origin.
func seed_follow(at: Vector3) -> void:
	_employer_was = at


## Tracks which way the employer is travelling, ignoring which way he is facing.
func _track_employer(delta: float) -> void:
	var now := employer.global_position
	var moved := Vector3(now.x - _employer_was.x, 0.0, now.z - _employer_was.z)
	_employer_was = now
	# A fifth of a metre a second: enough to ignore the jitter of standing on a
	# slope, far below any real walking pace.
	if moved.length() < 0.2 * delta:
		return
	_employer_heading = _employer_heading.lerp(moved.normalized(), 0.18).normalized()


## `keep_state` is for a worker who is walking somewhere *as part of* what they
## are already doing — crossing their own building site to work the other
## corner — rather than setting off on a new job. Their state is still
## BUILDING, so the wall keeps going up while they cross.
func walk_to(target: Vector3, then: String = "", keep_state: bool = false) -> bool:
	# Called away from indoors: out of the front door first. A job does not
	# wait for somebody to finish their walk round the kitchen.
	if indoors != null:
		leave_building()
	_after_arrival = then
	_path = nav.path(global_position, target)
	var here := nav.to_cell(global_position)
	if _path.is_empty() and not nav.in_bounds(here):
		# Out past the town's grid — somebody who followed the player into
		# open country. There is no graph out here, so every errand failed
		# from where they stood and they never came home. Walk straight back
		# to the nearest edge of it, and route from there.
		# The rim of the grid is often ground nobody has seen yet, so the way
		# in is the first point, stepping in from the rim towards the target,
		# that has a route on to it.
		var edge := Vector2i(clampi(here.x, 0, nav.size.x - 1), clampi(here.y, 0, nav.size.y - 1))
		var from := nav.to_world(edge)
		for i in 25:
			var entry := nav.nearest_walkable_world(from.lerp(target, float(i) / 24.0), 6)
			var rest := nav.path(entry, target)
			if not rest.is_empty():
				_path = PackedVector3Array([entry])
				_path.append_array(rest)
				break
	_path_i = 0
	_blocked_for = 0.0
	_slide = Vector3.ZERO
	_slide_hold = 0.0
	_since_check = 0.0
	_was_at = global_position
	_unwedges = 0
	if _path.is_empty():
		_after_arrival = ""
		return false
	if not keep_state:
		state = State.WALKING
	return true


## A job that cannot start because there is no way to it. Said out loud as
## well as reported: the failure alone reached the player as a toast of an
## error code, from a worker who had just said they were on their way.
func _cannot_reach(code: String, line: String) -> void:
	_say(line, "refuse")
	job_failed.emit(self, Validator.error(code, line))


func _on_arrived() -> void:
	match _after_arrival:
		"build":
			state = State.GATHERING
			_gather_hours = 0.0
			if job_construction != null:
				job_construction.begin_show()
			_say("%s. I will fetch what I need." % _acknowledge(), "work")
		"report":
			state = State.REPORTING
			_speak_timer = 0.0
		"stock":
			# The errand ends where it arrives. There is nothing to put up, so
			# the animals are turned out on the spot and that is the job done.
			_deliver_stock()
		"errand":
			_arrive_errand()
		"station":
			# Only crossed the site. Still building, and now facing the work.
			state = State.BUILDING
		"hold":
			# Arrived at the site before the plan did. Wait here.
			state = State.IDLE
		"idle":
			state = State.IDLE
		_:
			state = State.IDLE
	_after_arrival = ""


# --------------------------------------------------------------------- state

func _tick_state(delta: float) -> void:
	var game_hours := delta / 60.0 * GameClock.HOURS_PER_REAL_MINUTE * clock.speed
	if clock.paused:
		game_hours = 0.0

	match state:
		State.IDLE:
			_tick_idle(delta)
		State.GATHERING:
			_gather_hours += game_hours
			# Gathering is a beat, not a minigame: it exists so the player sees
			# the worker doing something before the walls appear.
			if _gather_hours >= 0.8 / maxf(memory.work_rate(), 0.2):
				state = State.BUILDING
				_say("Right. Starting now.", "work")
		State.BUILDING:
			# An errand with hours in it — a shift, a rest, a watch — is worked
			# on the spot rather than round a site, so it does not go through
			# _work_the_site and its wandering between stations.
			if not job_errand.is_empty():
				_tick_errand(game_hours, delta)
				return
			_work_the_site(game_hours)
			if job_quarry != null:
				job_quarry.advance(game_hours)
				if job_quarry.finished:
					_finish_quarry()
				return
			if job_craft != null:
				job_craft.advance(game_hours)
				if job_craft.finished:
					_finish_craft()
				return
			if job_field != null:
				job_field.advance(game_hours)
				if job_field.finished:
					_finish_field()
				return
			if job_construction == null:
				state = State.IDLE
				return
			job_construction.advance(game_hours)
			if job_construction.finished:
				_finish_job()
		State.REPORTING:
			# Coming back to say the job is done is a beat, not a place to
			# live. Nothing used to end this state: a worker walked home,
			# reported, and then stood by the well for the rest of the
			# session — never idle, so never following, never wandering, and
			# never a candidate for the next errand. One job each and then
			# three statues, which from where the player stands is exactly
			# what being stuck looks like.
			_speak_timer += delta
			if _speak_timer >= REPORT_BEAT:
				_speak_timer = 0.0
				_clear_job()      # which puts them back to idle


func _tick_idle(delta: float) -> void:
	if _tags_along():
		return                        # steering handles it, no wandering
	if attending and _attend_hold < ATTEND_HOLD_S:
		# You are stood right here: they stay put and hear you out rather than
		# strolling off mid-sentence — for a while. Stand there long enough
		# without saying anything and they get on with their day.
		_idle_timer = maxf(_idle_timer, 2.0)
		return
	if _holding or pondering != "":
		# Waiting on a plan for an order already given. Standing on the plot
		# looking at it is the whole point; drifting back to the well is how
		# this looked like three people ignoring you.
		return
	_idle_timer -= delta
	if _idle_timer > 0.0 or not _path.is_empty():
		return
	_idle_timer = randf_range(4.0, 11.0)
	# Drift around home rather than standing to attention — but drift to
	# somewhere there is actually room to stand. A random point near the well
	# lands inside whatever has just been built there about a third of the
	# time, and a worker sent to the middle of a bakery walks into the front
	# wall and stays there.
	#
	# A citizen roams further, and now and then moves house: the point of
	# people in the streets is that they are in the streets, not standing in a
	# knot round one spot for the whole session.
	# Somebody with a day to live (DailyLife sets where it has them now) drifts
	# round that place, and walks there first when it has moved. A hired hand
	# you posted somewhere stays posted.
	if engaged:
		return
	if indoors != null:
		_potter(delta)
		return
	if routine_anchor != Vector3.INF and (not hired or employer != null):
		var want := routine_anchor
		if Vector2(home.x - want.x, home.z - want.z).length() > 1.0:
			home = want
			wander_m = ROUTINE_WANDER_M
			if global_position.distance_to(want) > 6.0:
				if go_near(want):
					return
	elif not hired:
		_rehome_left -= delta
		if _rehome_left <= 0.0:
			_rehome_left = randf_range(60.0, 140.0)
			var far := Vector3(randf_range(-wander_m, wander_m), 0.0,
				randf_range(-wander_m, wander_m)) * 1.6
			var next := _keep_in(home + far)
			var ncell := nav.nearest_walkable(nav.to_cell(next), 12)
			if nav.is_walkable(ncell):
				home = nav.to_world(ncell)
	var away := Vector3(randf_range(-wander_m, wander_m), 0.0,
		randf_range(-wander_m, wander_m))
	var tcell := nav.nearest_walkable(nav.to_cell(_keep_in(home + away)), 8)
	if not nav.is_walkable(tcell):
		return
	var target := nav.to_world(tcell)
	target.y = world.ground_m(target.x, target.z)
	walk_to(target, "idle")


## Drops everything: the job, the walk, the question. For somebody being let
## go — a dismissed worker does not finish the errand they were on, and a
## worker rehired later must not still be carrying it.
func drop_everything() -> void:
	_path = PackedVector3Array()
	_path_i = 0
	_after_arrival = ""
	pending_question = ""
	pondering = ""
	waiting_for = ""
	velocity = Vector3.ZERO
	_clear_job()


## Ends an idle stroll on the spot. A citizen has nothing else to be in the
## middle of, so this is safe to call the moment they are taken on — and it
## has to be, or the first order they get is refused for the walk they were
## on when you spoke to them.
func stop_wandering() -> void:
	if state == State.WALKING and _after_arrival == "idle":
		_path = PackedVector3Array()
		_path_i = 0
		_after_arrival = ""
		state = State.IDLE
		velocity = Vector3.ZERO


## A point pulled back inside the roam rectangle, if there is one.
func _keep_in(p: Vector3) -> Vector3:
	if roam_rect.size.x <= 0.0:
		return p
	return Vector3(clampf(p.x, roam_rect.position.x, roam_rect.end.x), p.y,
		clampf(p.z, roam_rect.position.y, roam_rect.end.y))


# --------------------------------------------------------------- errands

## A walk with something at the end of it.
##
## Every role that is not a builder is mostly made of these — a watchman is
## patrol and wait, a shopkeeper is station, a farmhand is harvest and collect.
## They share one job because they differ only in what happens on arrival and
## how long it takes; giving each its own state would have been the same
## walk-out, do, walk-back written eight times.
##
## `legs` is for a patrol: the places in order, walked round until the hours
## run out. Everything else has one target.
func take_errand_job(kind: String, target: Vector3, hours: float, line: String,
		extra: Dictionary = {}, legs: Array = []) -> bool:
	job_errand = {
		"kind": kind, "target": target, "hours": hours, "left": hours,
		"line": line, "legs": legs, "leg": 0, "extra": extra,
		"count": 0,
	}
	job_where = str(extra.get("where", "there"))
	job_started_hour = clock.day * 24.0 + clock.hour
	job_eta_hours = maxf(hours, 0.3)
	_holding = false

	if line != "":
		_say(line, "plan")
	# "Say this" has no walk in it at all.
	if kind == "speak":
		_say(str(extra.get("line", "")), "talk")
		_finish_errand()
		return true

	var stand := target
	if not legs.is_empty():
		stand = legs[0]
	stand.y = world.ground_m(stand.x, stand.z)
	if Vector2(global_position.x - stand.x, global_position.z - stand.z).length() < 2.0:
		_path = PackedVector3Array()
		_arrive_errand()
		return true
	if not walk_to(stand, "errand"):
		job_errand = {}
		_cannot_reach("unreachable_ground",
			"I cannot get there — something is in the way.")
		_clear_job()
		return false
	return true


## On arrival. What happens depends on the errand: some are over the moment
## they get there, some are a shift that now starts, and a patrol is only at
## the end of one leg.
func _arrive_errand() -> void:
	if job_errand.is_empty():
		state = State.IDLE
		return
	var kind := str(job_errand["kind"])
	var extra: Dictionary = job_errand["extra"]
	match kind:
		"go":
			_go_inside_if_asked(extra)
			_say("Here.", "done")
			_finish_errand()
		"wait", "station", "rest":
			if float(job_errand["hours"]) <= 0.0:
				_finish_errand()
				return
			# A shift. Stay here and be seen doing it.
			_go_inside_if_asked(extra)
			state = State.BUILDING
			var default_gesture := "hammer"
			if kind == "wait":
				default_gesture = "survey"
			elif kind == "rest":
				default_gesture = "plan"
			_gesture = str(extra.get("doing", default_gesture))
			if _gesture not in Humanoid.GESTURES:
				_gesture = default_gesture
			_gesture_left = 0.0
			if kind == "rest":
				_say("Turning in for a while.", "talk")
		"patrol":
			var legs: Array = job_errand["legs"]
			if legs.is_empty():
				_finish_errand()
				return
			# On to the next place. Hours tick down while walking, in
			# _tick_errand, which is what ends the round.
			job_errand["leg"] = (int(job_errand["leg"]) + 1) % legs.size()
			state = State.BUILDING
			var next: Vector3 = legs[int(job_errand["leg"])]
			next.y = world.ground_m(next.x, next.z)
			if not walk_to(next, "errand", true):
				_finish_errand()
		"harvest":
			var farm: Farm = extra.get("farm", null)
			var rect: Rect2i = extra.get("rect", Rect2i())
			var n := 0
			if farm != null:
				for z in range(rect.position.y, rect.end.y):
					for x in range(rect.position.x, rect.end.x):
						if farm.harvest(Vector2i(x, z)) != "":
							n += 1
			job_errand["count"] = n
			memory.practise("carpentry", 0.2)
			if n == 0:
				_say("Nothing ripe out here yet.", "refuse")
			else:
				_say("Brought in %d. It is in the stores." % n, "done")
			_finish_errand()
		"collect":
			var stock: Livestock = extra.get("livestock", null)
			var got := {}
			if stock != null:
				got = stock.collect_near(global_position, float(extra.get("radius", 14.0)))
			var total := 0
			for k: String in got:
				total += int(got[k])
			job_errand["count"] = total
			if total == 0:
				_say("Nothing lying about to pick up.", "refuse")
			else:
				var parts: Array[String] = []
				for k2: String in got:
					parts.append("%d %s" % [int(got[k2]), k2])
				_say("Picked up %s." % " and ".join(parts), "done")
			_finish_errand()
		"scout":
			var report := str(extra.get("report", ""))
			if report != "":
				_say(report, "done")
			_finish_errand()
		"trade":
			var t: Town = extra.get("town", null)
			var action := str(extra.get("action", "sell"))
			var what := str(extra.get("kind", ""))
			var n := int(extra.get("count", 0))
			if t == null or what == "":
				_finish_errand()
				return
			if action == "buy":
				var got := t.buy(what, n)
				if got == 0:
					_say("The purse would not stretch to any %s." % what.replace("_", " "), "refuse")
				else:
					_say("Bought %d %s. The purse holds %d." % [got, what.replace("_", " "), t.coins], "done")
			else:
				var made := t.sell(what, n)
				if made == 0:
					_say("There was no %s to sell." % what.replace("_", " "), "refuse")
				else:
					_say("Sold %s for %d coins." % [what.replace("_", " "), made], "done")
			_finish_errand()
		"cook", "craft", "fish", "hunt":
			# A shift with something to show at the end of it. The yield is
			# applied when the hours are up, in _tick_errand.
			if float(job_errand["hours"]) <= 0.0:
				job_errand["hours"] = 4.0
				job_errand["left"] = 4.0
			state = State.BUILDING
			_gesture = str(extra.get("doing", "hammer"))
			if _gesture not in Humanoid.GESTURES:
				_gesture = "hammer"
			_gesture_left = 0.0
		"water":
			var farm: Farm = extra.get("farm", null)
			var rect: Rect2i = extra.get("rect", Rect2i())
			var n2 := farm.water(rect, 2.0) if farm != null else 0
			if n2 == 0:
				_say("There is nothing sown here to water.", "refuse")
			else:
				_say("Watered %d tiles. They will come on quicker for a couple of days." % n2, "done")
			memory.practise("carpentry", 0.1)
			_finish_errand()
		"tend":
			var stock: Livestock = extra.get("livestock", null)
			var n3 := 0
			if stock != null:
				n3 = stock.tend_near(global_position, float(extra.get("radius", 14.0)), 24.0)
			if n3 == 0:
				_say("No animals here to see to.", "refuse")
			else:
				_say("Saw to %d of them. They will give well for a day." % n3, "done")
			_finish_errand()
		"teach":
			# A lesson: stand with them for the hours, then they are better at
			# it. The pupil is nudged when the time is up.
			if float(job_errand["hours"]) <= 0.0:
				job_errand["hours"] = 3.0
				job_errand["left"] = 3.0
			state = State.BUILDING
			_gesture = "plan"
			_gesture_left = 0.0
		"decorate":
			var root: Node = extra.get("props_root", null)
			var spots: Array = extra.get("spots", [])
			var kinds: Array = ["lantern", "basket", "pot", "barrel", "crate", "hay"]
			var placed := 0
			if root != null:
				for i in spots.size():
					var at: Vector3 = spots[i]
					var prop := str(kinds[i % kinds.size()])
					Props.spawn(prop, at, randf() * TAU, root, true)
					placed += 1
			if placed == 0:
				_say("There was nowhere to put anything.", "refuse")
			else:
				_say("Dressed the front up a bit — %d pieces." % placed, "done")
			_finish_errand()
		_:
			_finish_errand()


## Working a shift: hours tick down, the gesture repeats, and when the time is
## up they are done. A patrol also ticks here, while walking, so a watchman's
## night ends at the hour and not at the end of a lap.
##
## Only the hours are counted here. _physics_process already walks whatever
## path is set and plays the work gesture whenever the state is BUILDING with
## nowhere to go, so a patrol moves and a shift is seen to be worked without
## this needing to touch either.
func _tick_errand(game_hours: float, _delta: float) -> void:
	job_errand["left"] = float(job_errand["left"]) - game_hours
	var kind := str(job_errand["kind"])
	if float(job_errand["left"]) <= 0.0:
		var extra: Dictionary = job_errand["extra"]
		match kind:
			"rest":
				memory.nudge("morale", 0.15)
				_say("Better for that.", "talk")
			"station":
				_say("Shift's done.", "done")
			"patrol":
				_say("Round's done. All quiet.", "done")
			"cook", "craft":
				var t: Town = extra.get("town", null)
				var batches := int(extra.get("batches", 1))
				var made := t.convert(extra.get("inputs", {}), extra.get("outputs", {}),
					batches) if t != null else 0
				memory.practise("machining" if kind == "craft" else "carpentry", 0.4)
				if made == 0:
					_say("There was nothing in the stores to %s with." % kind, "refuse")
				else:
					var out: Dictionary = extra.get("outputs", {})
					var parts: Array[String] = []
					for k: String in out:
						parts.append("%d %s" % [int(out[k]) * made, k])
					_say("Made %s." % " and ".join(parts), "done")
			"fish", "hunt":
				var t2: Town = extra.get("town", null)
				var n := int(extra.get("food", 0))
				if t2 != null and n > 0:
					t2.produce("food", n)
					_say("Back with food for %d." % n, "done")
				else:
					_say("Nothing biting today.", "refuse")
			"teach":
				var pupil: Worker = extra.get("pupil", null)
				var skill := str(extra.get("skill", "carpentry"))
				if pupil != null and is_instance_valid(pupil):
					pupil.memory.practise(skill, 2.0)
					pupil.memory.remember(clock.day, "%s taught me some %s." % [
						display_name(), skill], 0.2)
					_say("%s knows a bit more %s now." % [pupil.display_name(), skill], "done")
		_finish_errand()


func _finish_errand() -> void:
	var kind := str(job_errand.get("kind", ""))
	var hours := (clock.day * 24.0 + clock.hour) - job_started_hour
	if kind != "" and kind != "speak" and kind != "go":
		memory.remember(clock.day, "%s: %s. About %d hours." % [
			kind.capitalize(), job_where, int(hours)], 0.05)
	job_errand = {}
	job_where = "the town"
	job_assumptions = []
	# Straight back to idle. Errands end where the player can see them, or
	# where the report is the whole of the result and has just been said.
	state = State.IDLE
	_path = PackedVector3Array()
	step_done.emit(self)


# ------------------------------------------------------------- on the site

## How long they keep doing one thing, and how long before they move to work a
## different part of it — both in game hours, and both ranges rather than
## fixed numbers so three workers do not switch in lockstep like machinery.
##
## Game hours rather than seconds, because a building takes eight or nine of
## them and the player can wind the clock forward through the wait. On a real
## timer, a fast-forwarded build would finish with the worker having never once
## moved off the spot they started on — which is the exact thing this is here
## to fix.
const GESTURE_HOURS := Vector2(0.22, 0.50)
const STATION_HOURS := Vector2(0.80, 1.70)


## Working the site rather than standing on one paving stone for a day.
##
## Two clocks. One picks what they are doing — reading the drawings, nailing,
## laying a course, standing back to look at it. The other walks them round to
## a different part of their own building, because nobody builds a house from a
## single spot, and a worker rooted to the ground for an in-game day is a prop
## with an animation on it rather than somebody at work.
func _work_the_site(hours: float) -> void:
	_gesture_left -= hours
	if _gesture_left <= 0.0:
		_gesture_left = randf_range(GESTURE_HOURS.x, GESTURE_HOURS.y)
		_gesture = _pick_gesture()

	# Only buildings have a site to walk round. A shaft and a field are one
	# place by definition, and sending somebody on a lap of a hole in the
	# ground would look like they had lost it.
	if job_patch == null or not _path.is_empty():
		return
	_station_left -= hours
	if _station_left > 0.0:
		return
	_station_left = randf_range(STATION_HOURS.x, STATION_HOURS.y)
	_move_station()


## What the job looks like depends on how far along it is. Setting out at the
## start, the trades in the middle, checking and making good at the end —
## somebody rendering a wall that does not exist yet is worse than no animation
## at all.
func _pick_gesture() -> String:
	if job_quarry != null:
		return _one_of(["hammer", "hammer", "lift", "lay"])
	if job_craft != null:
		return _one_of(["hammer", "measure", "lift"])
	if job_field != null:
		return _one_of(["lay", "lay", "lift", "survey"])
	var done := progress()
	if done < 0.25:
		return _one_of(["plan", "measure", "plan", "lay", "survey"])
	if done < 0.75:
		return _one_of(["hammer", "lay", "saw", "lift", "hammer", "plan"])
	return _one_of(["hammer", "survey", "plan", "lay", "measure"])


## A typed array, deliberately: indexing an untyped literal loses the element
## type and GDScript then infers Variant for whatever it is assigned to.
func _one_of(pool: Array[String]) -> String:
	return pool[randi() % pool.size()]


## Somewhere else round the building to work from. Points outside the
## footprint, a step or two back from the wall, so they are standing on the
## street rather than inside the room they have not finished yet.
func _move_station() -> void:
	var fp := job_patch.footprint
	var v := VoxelChunk.VOXEL_M
	var centre := Vector3((fp.position.x + fp.size.x * 0.5) * v, 0.0,
		(fp.position.y + fp.size.y * 0.5) * v)
	var out_m := maxf(fp.size.x, fp.size.y) * v * 0.5
	for _attempt in 8:
		var ang := randf() * TAU
		var at := centre + Vector3(cos(ang), 0.0, sin(ang)) 			* (out_m + randf_range(1.8, 3.4))
		# Round the site, not into it: on a corner of a big footprint that
		# radius still lands inside the walls.
		at = nav.nearest_walkable_world(at, 8)
		at.y = world.ground_m(at.x, at.z)
		if at.distance_to(global_position) < 2.0:
			continue
		if walk_to(at, "station", true):
			return


## Turn to the work. A worker who walked to the far corner and then hammered
## with his back to the wall is worse than one who never moved at all.
func _face_the_work(delta: float) -> void:
	var at := _work_centre()
	var to := Vector3(at.x - global_position.x, 0.0, at.z - global_position.z)
	if to.length() < 0.6:
		return
	rotation.y = lerp_angle(rotation.y, atan2(to.x, to.z), delta * 4.0)


func _work_centre() -> Vector3:
	var v := VoxelChunk.VOXEL_M
	if job_patch != null:
		var fp := job_patch.footprint
		return Vector3((fp.position.x + fp.size.x * 0.5) * v, global_position.y,
			(fp.position.y + fp.size.y * 0.5) * v)
	if job_quarry != null:
		return Vector3(job_quarry.site) * v
	if job_craft != null:
		return global_position + Vector3(sin(rotation.y), 0.0, cos(rotation.y)) * 1.5
	if job_field != null and job_field.rect.size.x > 0:
		var fr := job_field.rect
		return Vector3((fr.position.x + fr.size.x * 0.5) * v, global_position.y,
			(fr.position.y + fr.size.y * 0.5) * v)
	return global_position


# ---------------------------------------------------------------------- jobs

## Accepts a validated plan and goes to build it. Everything about *what* to
## build was settled upstream; from here it is legwork.
## Sets off for the plot before anyone knows what is going in it.
##
## The model takes the better part of a minute to answer on a free
## endpoint. Spent standing still that is a player watching a man think;
## spent walking it is a man on his way to work, and by the time the plan
## lands he is usually there. This is what §5.2 means by hiding the latency
## behind in-game time.
## Sets off for the plot before anyone knows what is going in it, and says so.
func start_thinking(instruction: String, plot: Plot) -> void:
	pondering = instruction
	job_where = plot.street_name
	current_order = memory.remember(clock.day,
		"You told me: \"%s\"." % instruction, 0.0, {
			"kind": "order", "instruction": instruction,
			"street": plot.street_name, "plot": plot.id,
		})
	set_out_for(plot)


## The plan landed, or it did not. Either way the waiting is over and whatever
## happens next has a status of its own.
func stop_thinking() -> void:
	pondering = ""


func set_out_for(plot: Plot) -> void:
	if state != State.IDLE:
		return
	_holding = true
	var stand := _stand_for(plot)
	if not walk_to(stand, "hold"):
		_holding = false


## How far off the plot edge they stand. It has to clear the margin the nav
## grid blocks off around a building site (NavGrid.refresh_world_rect, three
## cells), or the stand point is inside the block and the worker reports that
## they cannot reach a plot they are looking straight at.
const STAND_CLEAR_M := 4.5


## Where a worker stands to work on a plot: off the front of it, on the street
## side, so they are not inside their own building site.
func _stand_for(plot: Plot) -> Vector3:
	var dir := plot.street_dir
	# The plot's extent along the street direction, not always its x.
	var half := (plot.size_m().x if absi(dir.x) > 0 else plot.size_m().y) * 0.5
	var stand := plot.centre_m() + Vector3(dir) * (half + STAND_CLEAR_M)
	stand.y = world.ground_m(stand.x, stand.z)
	return stand


## Returns false if they cannot get there, so the caller can put the material
## back rather than charging the town for a house nobody can reach.
func take_job(plot: Plot, spec: Dictionary, patch: VoxelPatch,
		assumptions: Array, line: String, props_root: Node3D) -> bool:
	job_plot = plot
	job_spec = spec
	job_patch = patch
	job_assumptions = assumptions
	job_where = plot.street_name
	job_started_hour = clock.day * 24.0 + clock.hour
	memory.remember(clock.day, "Started on a %s on %s." % [
		patch.archetype.replace("_", " "), plot.street_name], 0.05, {
			"kind": "plan", "order": current_order,
			"archetype": patch.archetype, "street": plot.street_name,
			"plot": plot.id,
		})

	job_construction = Construction.new(patch, world, props_root)
	job_construction.voxels_per_hour = 2200.0 * memory.work_rate()
	# Relationships (features wave 2): somebody who resents you mutters, a
	# confidant is glad to. At most once a day, "" the rest of the time.
	var mutter := Relationships.grumble(memory, clock.day)
	if mutter != "":
		_say(mutter, "talk")
	job_eta_hours = float(patch.build_order.size()) / maxf(job_construction.voxels_per_hour, 1.0)

	_holding = false
	var stand := _stand_for(plot)
	if Vector2(global_position.x - stand.x, global_position.z - stand.z).length() < 2.5:
		# Already here — they walked over while the model was thinking.
		_path = PackedVector3Array()
		state = State.GATHERING
		_gather_hours = 0.0
		if job_construction != null:
			job_construction.begin_show()
		_say("%s. I will fetch what I need." % _acknowledge(), "work")
	elif not walk_to(stand, "build"):
		# No route: that is a question, not a crash.
		_cannot_reach("unreachable_plot",
			"I cannot get to that plot — something is in the way.")
		_clear_job()
		return false
	if line != "":
		_say(line, "plan")
	return true


## A fence, rather than a building. Deliberately almost the same function, and
## almost the same function is the whole argument for making an enclosure a
## VoxelPatch: it is Construction, the same pacing, the same walk out, the same
## report on the way back. The only thing a pen does not have is a plot.
func take_enclosure_job(patch: VoxelPatch, where: String, assumptions: Array,
		line: String, props_root: Node3D) -> bool:
	job_plot = null
	job_spec = {}
	job_patch = patch
	job_assumptions = assumptions
	job_where = where
	job_started_hour = clock.day * 24.0 + clock.hour

	job_construction = Construction.new(patch, world, props_root)
	# Faster than a house per voxel, because a fence is a tenth of the voxels
	# and a day and a half to put up eighty posts would read as a punishment.
	# Knocking down is quicker still, and a road is laid a stone at a time.
	var rate := 900.0
	match patch.archetype:
		"demolition": rate = 6000.0
		"road", "levelled ground": rate = 2500.0
		"tree", "grove": rate = 1500.0
	job_construction.voxels_per_hour = rate * memory.work_rate()
	job_eta_hours = float(patch.build_order.size()) / maxf(job_construction.voxels_per_hour, 1.0)

	_holding = false
	# A demolition stands at the building's own door, a pace out: its centre is
	# inside the walls, and a walk to a cell the grid cannot reach fails
	# quietly, which read as a worker ignoring you. Everything else stands in
	# the middle of what it is making — open ground when they get there, and
	# for a pen the inside of the fence, which is where the animals go next
	# and where a gate the nav grid has just learned about is no obstacle.
	var stand := Vector3.ZERO
	if patch.archetype == "demolition" and not patch.doors.is_empty():
		var d := patch.doors[0]
		stand = Vector3(float(d.x) * VoxelChunk.VOXEL_M, 0.0, float(d.z) * VoxelChunk.VOXEL_M) 			+ Vector3(patch.front) * 1.5
	else:
		var c := patch.footprint.get_center()
		stand = Vector3(float(c.x) * VoxelChunk.VOXEL_M, 0.0, float(c.y) * VoxelChunk.VOXEL_M)
	stand.y = world.ground_m(stand.x, stand.z)
	if Vector2(global_position.x - stand.x, global_position.z - stand.z).length() < 2.5:
		_path = PackedVector3Array()
		state = State.GATHERING
		_gather_hours = 0.0
		if job_construction != null:
			job_construction.begin_show()
		_say("%s. I will fetch what I need." % _acknowledge(), "work")
	elif not walk_to(stand, "build"):
		_cannot_reach("unreachable_ground",
			"I cannot get out to that ground — something is in the way.")
		_clear_job()
		return false
	if line != "":
		_say(line, "plan")
	return true


## An errand for livestock. There is no work object because there is no work:
## the job is the walk, and the animals are there when they arrive, which is
## the fiction — they were driven back, they did not appear.
func take_stock_job(stock: Livestock, species: String, count: int,
		centre: Vector3, spread: float, where: String, line: String) -> bool:
	job_stock = {
		"livestock": stock, "species": species, "count": count,
		"centre": centre, "spread": spread,
	}
	job_where = where
	job_started_hour = clock.day * 24.0 + clock.hour
	job_eta_hours = 0.5

	_holding = false
	var stand := centre
	stand.y = world.ground_m(stand.x, stand.z)
	# Said before the errand, not after it. When the target is where they are
	# already standing — the pen they have just this moment finished — delivery
	# is immediate, and announcing the trip afterwards had them saying "I will
	# go and fetch two hens" to two hens already standing in front of them.
	if line != "":
		_say(line, "plan")
	if Vector2(global_position.x - stand.x, global_position.z - stand.z).length() < 2.5:
		_path = PackedVector3Array()
		_deliver_stock()
		return true
	if not walk_to(stand, "stock"):
		job_stock = {}
		_cannot_reach("unreachable_ground",
			"I cannot get them out to there — something is in the way.")
		_clear_job()
		return false
	return true


## Turning the animals out, on arrival. A pen that takes fewer than asked for is
## not an error — the ground decides how many will stand up, and the worker says
## the real number rather than the one they were given.
func _deliver_stock() -> void:
	var job := job_stock
	job_stock = {}
	if job.is_empty():
		state = State.IDLE
		return
	var stock: Livestock = job["livestock"]
	var species := str(job["species"])
	var made := stock.stock_area(species, job["centre"], int(job["count"]),
		float(job["spread"]))
	memory.remember(clock.day, "Brought %d %s back." % [made, species], 0.1, {
		"kind": "done", "order": current_order, "species": species,
		"count": made, "street": job_where,
	})

	if made == 0:
		_say("There was nowhere to put them. Somewhere more open?", "refuse")
	else:
		_say("%d %s, turned out %s." % [made, Steps.plural(species, made), job_where], "done")
	# Idle rather than reporting, and straight away rather than after the report
	# beat. REPORTING is the pause for news carried home from somewhere the
	# player could not see; there is none of that here, because the errand ends
	# in front of them and they have just been told out loud.
	state = State.IDLE
	step_done.emit(self)


func _finish_job() -> void:
	var patch := job_patch
	memory.practise(_skill_for(patch), 1.0)
	nav.refresh_world_rect(patch.footprint, 3)

	var hours := (clock.day * 24.0 + clock.hour) - job_started_hour
	memory.remember(clock.day,
		"Built the %s on %s. Took about %d hours." % [
			patch.archetype.replace("_", " "), job_where, int(hours)], 0.2, {
			"kind": "done", "order": current_order,
			"archetype": patch.archetype, "street": job_where,
			"plot": job_plot.id if job_plot != null else -1,
			"hours": int(hours),
		})

	job_finished.emit(self, patch)
	# The building is done; only the walk home is left. Kept, it read as a job
	# in hand for as long as the next step took to start (or for good, if the
	# next step was not a build): answers said "building it, 100%", and the
	# next quarry or field job kept strolling round the old site.
	job_patch = null
	job_construction = null
	job_plot = null
	job_spec = {}

	# Walk back and say so. Coming back to report is the beat that closes the
	# loop; a notification would not be the same thing at all.
	#
	# step_done goes out after the report walk is set up, not instead of it: if
	# there is another step, taking it re-routes them from wherever this line
	# left them, and if there is not, they carry on home with the news.
	var back := home
	back.y = world.ground_m(back.x, back.z)
	if not walk_to(back, "report"):
		state = State.REPORTING
	var line := _completion_line(patch, hours)
	if line != "":
		_say(line, "done")
	step_done.emit(self)


## A field, rather than a building. Same rhythm — walk out, work for hours,
## walk back and report — because that rhythm is what the player learns to
## read, and a job that behaved differently would just be confusing.
func take_field_job(work: FieldWork, assumptions: Array, line: String) -> void:
	job_field = work
	job_assumptions = assumptions
	job_started_hour = clock.day * 24.0 + clock.hour
	job_field.tiles_per_hour = 26.0 * memory.work_rate()
	job_eta_hours = float(work.total()) / maxf(job_field.tiles_per_hour, 1.0)

	var c := work.rect.get_center()
	var stand := Vector3(float(c.x) * 0.25, 0.0, float(c.y) * 0.25)
	stand.y = world.ground_m(stand.x, stand.z)
	if not walk_to(stand, "build"):
		_cannot_reach("unreachable_plot",
			"I cannot get out to that ground — something is in the way.")
		_clear_job()
		return
	if line != "":
		_say(line, "plan")


## Sends a worker out to dig. The site is outside the town, so fetching is
## a real errand with a walk at each end rather than a number going up.
func take_quarry_job(q: Quarry, line: String) -> bool:
	job_quarry = q
	job_started_hour = clock.day * 24.0 + clock.hour
	q.voxels_per_hour = 34.0 * memory.work_rate()
	job_eta_hours = float(q.total()) / maxf(q.voxels_per_hour, 1.0)

	var stand := Vector3(q.site) * VoxelChunk.VOXEL_M
	stand.y = world.ground_m(stand.x, stand.z)
	if not walk_to(stand, "build"):
		job_quarry = null
		return false
	if line != "":
		_say(line, "plan")
	return true


## Goes to the armoury and makes the batch. `stand` is the spot in front of
## its door; the manager worked it out because it knows which building that is.
func take_craft_job(job: CraftJob, stand: Vector3, line: String) -> bool:
	job_craft = job
	job_started_hour = clock.day * 24.0 + clock.hour
	job_eta_hours = job.total_hours
	job_where = "the armoury"
	if not walk_to(stand, "build"):
		job_craft = null
		return false
	if line != "":
		_say(line, "plan")
	return true


func _finish_craft() -> void:
	var job := job_craft
	job_craft = null
	memory.remember(clock.day, "Made %s at the armoury." % job.summary(), 0.1, {
		"kind": "done", "order": current_order, "errand": job.summary(),
	})
	var back := home
	back.y = world.ground_m(back.x, back.z)
	if not walk_to(back, "report"):
		state = State.REPORTING
	_say("%s, in the stores." % Answers._sentence(job.summary()), "done")
	step_done.emit(self)


## Shot, or a blast. Knocks them down at nothing; never kills. They lie where
## they fell for a while, then get up with the job still theirs.
func take_hit(dmg: float, _from: Vector3, _who: Node3D) -> void:
	if _down > 0.0:
		return
	health -= dmg
	if health > 0.0:
		if randf() < 0.5:
			_say(_one_of(["Argh!", "They are shooting at us!", "Get down!"]), "refuse")
		return
	health = 0.0
	_down = 25.0
	_say("I am hit —", "refuse")
	set_physics_process(false)
	rotation.x = -PI * 0.5
	get_tree().create_timer(_down).timeout.connect(func() -> void:
		if not is_instance_valid(self):
			return
		_down = 0.0
		health = 100.0
		rotation.x = 0.0
		set_physics_process(true)
		_say("On my feet. Where was I.", "talk"))


func _finish_quarry() -> void:
	var q := job_quarry
	job_quarry = null
	var hours := (clock.day * 24.0 + clock.hour) - job_started_hour
	memory.practise("masonry", 0.3)
	memory.remember(clock.day, "Went out for %s. Took about %d hours."
		% [q.summary(), int(hours)], 0.1, {
		"kind": "done", "order": current_order, "errand": q.summary(),
		"hours": int(hours),
	})

	var back := home
	back.y = world.ground_m(back.x, back.z)
	if not walk_to(back, "report"):
		state = State.REPORTING
	_say("Back with %s." % q.summary(), "done")
	step_done.emit(self)


func _finish_field() -> void:
	var work := job_field
	var hours := (clock.day * 24.0 + clock.hour) - job_started_hour
	memory.practise("carpentry", 0.4)
	memory.remember(clock.day, "Ploughed a field: %s." % work.summary(), 0.15, {
		"kind": "done", "order": current_order, "field": work.summary(),
	})

	var back := home
	back.y = world.ground_m(back.x, back.z)
	if not walk_to(back, "report"):
		state = State.REPORTING
	_say("Field is in — %s." % work.summary(), "done")
	job_field = null
	job_assumptions = []
	step_done.emit(self)


func _clear_job() -> void:
	_holding = false
	if job_construction != null:
		job_construction.abandon_show()
	job_quarry = null
	job_craft = null
	job_plot = null
	job_spec = {}
	job_patch = null
	job_construction = null
	job_field = null
	job_stock = {}
	job_errand = {}
	job_where = "the town"
	job_assumptions = []
	state = State.IDLE


func _skill_for(patch: VoxelPatch) -> String:
	var walls := str(patch.cost.keys()[0] if not patch.cost.is_empty() else "timber")
	if walls in ["brick", "sandstone", "granite", "cobble", "concrete"]:
		return "masonry"
	return "carpentry"


func progress() -> float:
	if not job_errand.is_empty():
		var h := float(job_errand["hours"])
		if h <= 0.0:
			return 0.0
		return clampf(1.0 - float(job_errand["left"]) / h, 0.0, 1.0)
	if job_quarry != null:
		return job_quarry.progress()
	if job_craft != null:
		return job_craft.progress()
	if job_field != null:
		return job_field.progress()
	if job_construction == null:
		return 0.0
	return job_construction.progress()


## Where this worker is and what is holding them up. Diagnostic only.
func debug_state() -> String:
	return "%s at %s, path %d/%d, after=%s, on_floor=%s, vel=%.1f, blocked=%.1fs" % [
		status_text(), str(global_position.round()), _path_i, _path.size(),
		_after_arrival if _after_arrival != "" else "-",
		"yes" if is_on_floor() else "NO",
		Vector2(velocity.x, velocity.z).length(), _blocked_for]


func status_text() -> String:
	if sleeping:
		return "asleep"
	if engaged:
		return "talking"
	# Waiting on the model for the player's order: the plan is being drawn up.
	# "idle" here read as the order having been ignored.
	if holding_for_ai() and pending_question == "":
		return "thinking over your order" if await_face != null else "thinking over the day's work"
	# Said before the state machine gets a look in, because during the wait the
	# state is IDLE or WALKING and neither of those words is true: they have
	# your order, they are on it, and the plan is what has not arrived yet.
	if pondering != "":
		if state == State.WALKING:
			return "heading to %s" % job_where
		return "sizing up the plot on %s" % job_where

	match state:
		State.IDLE:
			if waiting_for != "":
				return "waiting on %s" % waiting_for
			if goal != null and not goal.done:
				return "seeing to the %s" % goal.text.get_slice(" ", 0) if goal.text.find(" ") < 0 \
					else "seeing to: %s" % goal.text
			return "idle"
		State.WALKING:
			if job_quarry != null:
				return "off to fetch %s" % job_quarry.material.replace("_", " ")
			if job_craft != null:
				return "off to the armoury" 
			if not job_stock.is_empty():
				return "off for the %s" % str(job_stock["species"])
			if not job_errand.is_empty():
				return "off to %s" % job_where
			return "on the way" if (job_patch != null or job_field != null) 				else "walking"
		State.GATHERING:
			return "fetching materials"
		State.BUILDING:
			if not job_errand.is_empty():
				match str(job_errand["kind"]):
					"patrol": return "on the round"
					"rest": return "resting"
					"wait": return "waiting at %s" % job_where
					_: return "working %s — %d%%" % [job_where, int(progress() * 100.0)]
			if job_quarry != null:
				return "digging — %d%%" % int(progress() * 100.0)
			if job_craft != null:
				return "making %s — %d%%" % [job_craft.summary(), int(progress() * 100.0)]
			if job_field != null:
				return "ploughing — %d%%" % int(progress() * 100.0)
			# A pen has a patch but no plot, which is the only place that
			# distinction ever surfaces to the player.
			if job_patch != null and job_plot == null:
				return "fencing — %d%%" % int(progress() * 100.0)
			return "building — %d%%" % int(progress() * 100.0)
		State.REPORTING:
			return "back with news"
		State.ASKING:
			return "waiting on you"
	return ""


# ------------------------------------------------------------------ dialogue

func _say(line: String, kind: String) -> void:
	last_line = line
	if bubble != null:
		# Long lines stay up longer, at roughly reading speed.
		bubble.say(line, kind, clampf(2.2 + line.length() * 0.04, 2.8, 8.0))
	said.emit(self, line, kind)
	# Voices (features wave 2): spoken aloud if enabled, near, and supported.
	Voice.speak(self, memory.worker_id, line, kind)


func speak(line: String, kind: String = "talk") -> void:
	_say(line, kind)


## Something said about their own state ("I am burning up", "on my feet
## again") rather than to the player. Into the conversation log only from
## the crew or from somebody standing near the player; anybody else says it
## over their head. An outbreak used to put twenty "I am burning up" lines
## in a row into the log, burying whatever the crew had just said.
const REMARK_NEAR_M := 14.0
func remark(line: String, kind: String = "talk") -> void:
	var near := player != null and is_instance_valid(player) \
		and global_position.distance_to(player.global_position) < REMARK_NEAR_M
	if hired or near:
		_say(line, kind)
	else:
		say_aloud(line)


## Over their head only, not in the subtitles: the "…" of somebody about to
## answer you, while the model works out what they say.
func murmur(line: String) -> void:
	if bubble == null:
		return
	bubble.say(line, "talk", 12.0)


func _acknowledge() -> String:
	match memory.worker_id:
		"mira": return "Already going"
		"tobias": return "Very well"
		"ren": return "Sure"
	return "Right"


func _completion_line(patch: VoxelPatch, hours: float) -> String:
	var what := patch.archetype.replace("_", " ")
	# Works that are not buildings do not go "up". The demolition says
	# nothing here at all: the dispatcher says what came down and what was
	# salvaged, the moment the register is updated.
	match patch.archetype:
		"demolition": return ""
		"road": return "The road is laid."
		"tree": return "The tree is in."
		"grove": return "The trees are in."
		"levelled ground": return "That ground is level now."
		"pen": return "The pen is up."
	match memory.worker_id:
		"mira":
			if hours < job_eta_hours * 0.9:
				return "%s is done, and early. Come and look." % Answers._sentence(what)
			return "%s is up. I did exactly what you said." % Answers._sentence(what)
		"tobias":
			return "The %s is finished. It took the time it needed to take." % what
		"ren":
			return "%s is done. I changed a couple of things — you will like it." % Answers._sentence(what)
	return "The %s is finished." % what


## A clarifying question, which is a gameplay beat rather than an error.
func ask_player(question: String) -> void:
	pending_question = question
	state = State.ASKING
	# Whatever they walked out to a plot for is not coming until the player
	# answers, so they are no longer standing by for it. Without this a worker
	# whose plan was refused held the plot for the rest of the session: still
	# idle, but never free to fall in behind the player again, which from the
	# outside is a man who has wandered off and will not come back.
	_holding = false
	memory.ask(clock.day, question)
	memory.remember(clock.day, "Asked you: \"%s\"" % question, 0.0, {
		"kind": "asked", "order": current_order, "question": question,
	})
	_say(question, "question")


func resolve_question() -> void:
	pending_question = ""
	_holding = false
	if state == State.ASKING:
		state = State.IDLE


# ------------------------------------------------------------------ reaction

## Player reactions write to memory. This is what makes the workers people
## rather than units, and it is where progression actually lives.
func react_praise() -> void:
	memory.nudge("morale", 0.18)
	memory.nudge("confidence", 0.10)
	memory.nudge("trust_in_player", 0.06)
	var ev := memory.remember(clock.day, "Player praised the last job.", 0.8)
	if job_patch != null:
		memory.learn("player likes %s buildings" % job_patch.archetype.replace("_", " "),
			0.35, ev)
	_say(_praise_reply(), "talk")


func react_criticise(about: String = "") -> void:
	var sting: float = memory.traits["criticism_sensitivity"]
	memory.nudge("morale", -0.22 * sting)
	memory.nudge("confidence", -0.14 * sting)
	var ev := memory.remember(clock.day,
		"Player criticised the last job%s." % ("" if about == "" else " — " + about), -0.6)
	if about != "":
		memory.learn("player dislikes %s" % about, 0.55, ev)
	_say(_criticism_reply(), "talk")


func react_correction(preference: String) -> void:
	var ev := memory.remember(clock.day, "Player changed %s afterwards." % preference, -0.25)
	memory.learn(preference, 0.6, ev)
	memory.nudge("trust_in_player", 0.03)
	_say(_correction_reply(preference), "talk")


func react_demolish() -> void:
	var sting: float = memory.traits["criticism_sensitivity"]
	memory.nudge("morale", -0.30 * sting)
	memory.nudge("confidence", -0.20 * sting)
	memory.remember(clock.day, "Player pulled down what I built.", -0.9)
	_say(_demolish_reply(), "talk")


func _praise_reply() -> String:
	match memory.worker_id:
		"mira": return "Oh — thank you. I will do the next one the same way."
		"tobias": return "It was a straightforward job, but I am glad it suits."
		"ren": return "Of course it is good. I made it."
	return "Thank you."


func _criticism_reply() -> String:
	match memory.worker_id:
		"mira": return "...oh. I did what you asked. I thought that was what you wanted."
		"tobias": return "I did mention this at the time."
		"ren": return "You will come round to it."
	return "Noted."


func _correction_reply(pref: String) -> String:
	match memory.worker_id:
		"mira": return "I will remember. %s." % Answers._sentence(pref)
		"tobias": return "Good. Now I know for next time: %s." % pref
		"ren": return "If you say so. %s." % Answers._sentence(pref)
	return Answers._sentence(pref) + "."


func _demolish_reply() -> String:
	match memory.worker_id:
		"mira": return "You pulled it down. ...Right. What should I have done?"
		"tobias": return "A shame. Two days of work, that."
		"ren": return "Your town. I still think it was the best thing on that street."
	return "Understood."
