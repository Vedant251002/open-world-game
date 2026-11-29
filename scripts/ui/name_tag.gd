extends Node3D
class_name NameTag
## The name over a person's head: name, a small role line under it, and above
## it a badge when they want something from you.
##
## The old tag was a plain Label3D, which scales with perspective like any other
## object: a smudge across the plaza and a name the size of a door when you
## stood beside them. Here the scale is driven from the camera distance every
## frame so the tag holds roughly the same size on screen between a couple of
## metres and fourteen, then lets go and shrinks and fades with distance so a
## whole town of them does not turn into a wall of text.

const PX := 0.0024                  ## metres per font pixel at scale one
const REF_DIST := 4.0               ## distance at which scale is one
const FADE_FROM := 17.0
const FADE_TO := 30.0

var worker: Worker
var focused := false                ## the crosshair is on them: brighter, bigger

var _name: Label3D
var _role: Label3D
## What a hired hand is doing right now, over their name: "Ploughing — 40%".
var _task: Label3D
var _bar_bg: Sprite3D
var _bar: Sprite3D
var _task_progress := -1.0
var _badge: Sprite3D
var _glyph: Label3D
var _alpha := 1.0
var _focus := 0.0
var _status := ""
var _role_timer := 0.0
var _phase := randf() * TAU

static var _disc: Texture2D = null
## Off while the title screen is up: the tags of whoever stands by the camera
## otherwise sit on top of the game's name.
static var hidden := false
## Every tag on screen this frame: screen position and distance. When two land
## on top of each other ("MiraTobias") the nearer keeps its tag and the farther
## steps back, unless it is the one being looked at.
static var _placed: Dictionary = {}       ## instance id -> [Vector2, float], this frame
static var _last: Dictionary = {}         ## the same, last frame
static var _placed_frame := -1
const OVERLAP_PX := Vector2(150.0, 34.0)


func setup(w: Worker) -> void:
	worker = w
	position.y = 2.02
	_name = _label(w.memory.display_name, 64, 800, 16)
	_name.modulate = w.body.cloth_colour.lightened(0.62).lerp(Color(1, 0.96, 0.88), 0.45)
	_name.render_priority = 4
	_name.outline_render_priority = 3
	add_child(_name)
	_role = _label("", 40, 600, 11)
	_role.modulate = Color(UiTheme.GOLD.r, UiTheme.GOLD.g, UiTheme.GOLD.b, 0.95)
	_role.position.y = -0.155
	_role.render_priority = 4
	_role.outline_render_priority = 3
	add_child(_role)

	_task = _label("", 38, 700, 10)
	_task.modulate = Color("#b9f0b0")
	_task.position.y = 0.17
	_task.render_priority = 4
	_task.outline_render_priority = 3
	_task.visible = false
	add_child(_task)
	# A thin progress bar under the line, for jobs that have an end.
	_bar_bg = _bar_sprite(Color(0.10, 0.08, 0.05, 0.9))
	_bar_bg.position.y = 0.10
	add_child(_bar_bg)
	_bar = _bar_sprite(Color("#8fdc7e"))
	_bar.position.y = 0.10
	_bar.render_priority = 5
	_bar.region_enabled = true
	add_child(_bar)

	_badge = Sprite3D.new()
	_badge.texture = _disc_texture()
	_badge.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	_badge.pixel_size = 0.0030
	_badge.texture_filter = BaseMaterial3D.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS_ANISOTROPIC
	_badge.render_priority = 5
	_badge.position.y = 0.23
	_badge.visible = false
	_badge.set_meta("no_highlight", true)
	add_child(_badge)
	_glyph = _label("?", 62, 800, 0)
	_glyph.render_priority = 6
	_glyph.position.y = 0.23
	_glyph.visible = false
	add_child(_glyph)
	_refresh_role()


## A flat strip BAR_PX wide. Offset rather than centred, in pixels, so that
## cropping the fill with region_rect shortens it from the right in screen
## space — a billboard ignores any x offset given to its position.
const BAR_PX := Vector2(100.0, 9.0)
static var _white: Texture2D = null


func _bar_sprite(c: Color) -> Sprite3D:
	if _white == null:
		var img := Image.create(int(BAR_PX.x), int(BAR_PX.y), false, Image.FORMAT_RGBA8)
		img.fill(Color.WHITE)
		_white = ImageTexture.create_from_image(img)
	var sp := Sprite3D.new()
	sp.texture = _white
	sp.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	sp.centered = false
	sp.offset = -BAR_PX * 0.5
	sp.pixel_size = 0.003
	sp.modulate = c
	sp.render_priority = 4
	sp.visible = false
	sp.set_meta("no_highlight", true)
	return sp


func _label(text: String, size: int, weight: int, outline: int) -> Label3D:
	var l := Label3D.new()
	l.text = text
	l.font = UiTheme.font(weight)
	l.font_size = size
	l.pixel_size = PX
	l.outline_size = outline
	l.outline_modulate = Color(0.04, 0.03, 0.02, 0.92)
	l.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	l.texture_filter = BaseMaterial3D.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS_ANISOTROPIC
	l.alpha_cut = Label3D.ALPHA_CUT_DISABLED
	return l


## A dark disc with a gold ring, drawn once and shared.
static func _disc_texture() -> Texture2D:
	if _disc != null:
		return _disc
	var n := 96
	var img := Image.create(n, n, true, Image.FORMAT_RGBA8)
	var c := (n - 1) * 0.5
	for y in n:
		for x in n:
			var d := Vector2(x - c, y - c).length() / (n * 0.5)
			var a := clampf((1.0 - d) * n * 0.5, 0.0, 1.0)
			var ring := smoothstep(0.78, 0.86, d)
			var col := Color(0.09, 0.07, 0.05).lerp(Color(0.96, 0.76, 0.38), ring)
			img.set_pixel(x, y, Color(col, a * 0.96))
	img.generate_mipmaps()
	_disc = ImageTexture.create_from_image(img)
	return _disc


func _refresh_role() -> void:
	var r := ""
	if worker.role != null and worker.role.id != "builder":
		r = worker.role.name
	elif worker.role != null:
		r = "Builder"
	_role.text = r.to_lower().capitalize() if r != "" else ""
	# Who does what, on the tag of everybody who works for you, so a "not my
	# trade" never comes as a surprise.
	if worker.hired and r != "":
		var trade := Crew.trade_short(worker.role)
		if trade != "":
			_role.text += "  ·  " + trade
	_role.visible = r != ""
	# Only for people working for you, and only while they are at something:
	# a line saying "idle" over everyone standing about is just clutter.
	var t := ""
	_task_progress = -1.0
	if worker.sleeping:
		t = "asleep  z z"
	elif worker.hired and worker.busy():
		t = worker.status_text()
		var cut := t.find(" — ")
		if cut >= 0:
			t = t.substr(0, cut)
			_task_progress = worker.progress()
	_task.text = t.substr(0, 1).to_upper() + t.substr(1) if t != "" else ""


func _process(delta: float) -> void:
	var cam := get_viewport().get_camera_3d()
	if cam == null or worker == null:
		return
	_role_timer -= delta
	if _role_timer <= 0.0:
		_role_timer = 1.0
		_refresh_role()
		_status = ""
		if worker.pending_question != "" or worker.state == Worker.State.ASKING:
			_status = "?"
		elif worker.state == Worker.State.REPORTING:
			_status = "!"
	# Thinking outranks everything else on the badge, and animates every frame:
	# the model is answering something the player just said to this person.
	var thinking := worker.awaiting_ai
	if thinking:
		_status = ["\u2022", "\u2022\u2009\u2022", "\u2022\u2009\u2022\u2009\u2022"][int(Time.get_ticks_msec() / 380) % 3]
	elif _status.begins_with("\u2022"):
		_status = ""
	var d := cam.global_position.distance_to(global_position)
	_focus = move_toward(_focus, 1.0 if focused else 0.0, delta * 8.0)
	# Constant screen size across the working range; the floor stops it
	# growing as you walk up to someone, the fade stops it cluttering the
	# distance. A focused tag gets a little larger and always stays solid.
	var s := clampf(d, 1.5, 14.0) / REF_DIST * (1.0 + 0.12 * _focus)
	scale = Vector3.ONE * s
	_alpha = 1.0 - smoothstep(FADE_FROM, FADE_TO, d)
	_alpha = maxf(_alpha, _focus * 0.9) if d < 40.0 else 0.0
	# Close enough that the head is off the top of the screen: let it go.
	_alpha *= smoothstep(0.7, 1.4, d)
	_alpha *= _declutter(cam, d)
	var shown := _alpha > 0.02 and not hidden
	_name.visible = shown
	_role.visible = shown and _role.text != ""
	var bubble_up: bool = worker.bubble != null and worker.bubble.visible
	var badge := shown and _status != "" and (not bubble_up or thinking)
	# While thinking, the task line carries the wait: "Sketching the plan… 12 s".
	if thinking and worker.pending_question == "":
		var hint := worker.thinking_hint()
		var tt := "%s…  %d s" % [hint.substr(0, 1).to_upper() + hint.substr(1), worker.thinking_seconds()]
		if _task.text != tt:
			_task.text = tt
		_task_progress = -1.0
	var task := shown and _task.text != "" and (not bubble_up or thinking)
	_task.visible = task
	var bar := task and _task_progress >= 0.0
	_bar_bg.visible = bar
	_bar.visible = bar
	var badge_y := 0.40 if task else 0.23
	_badge.visible = badge
	_glyph.visible = badge
	if not shown:
		return
	var a := _alpha
	var base := _name.modulate
	base.a = a
	_name.modulate = base
	_name.outline_modulate.a = 0.92 * a
	var rc := _role.modulate
	rc.a = 0.95 * a
	_role.modulate = rc
	_role.outline_modulate.a = 0.92 * a
	if task:
		_task.modulate.a = a
		_task.outline_modulate.a = 0.92 * a
		# A slow pulse so a working tag reads as live, not a caption.
		var glow := 0.85 + 0.15 * sin(Time.get_ticks_msec() * 0.004 + _phase)
		_task.modulate = Color(Color("#9fd4ff" if thinking else "#b9f0b0") * glow, a)
	if bar:
		var w := maxf(BAR_PX.x * clampf(_task_progress, 0.0, 1.0), 1.0)
		_bar.region_rect = Rect2(0.0, 0.0, w, BAR_PX.y)
		_bar_bg.modulate.a = 0.85 * a
		_bar.modulate.a = a
	if badge:
		var bob := sin(Time.get_ticks_msec() * 0.006 + _phase) * 0.018
		_badge.position.y = badge_y + bob
		_glyph.position.y = badge_y + bob
		_badge.modulate = Color(1, 1, 1, a)
		var gc := Color("#ffe08a") if _status == "?" else Color("#b9f0b0")
		if thinking:
			gc = Color("#9fd4ff")
		_glyph.modulate = Color(gc, a)
		_glyph.text = _status


## 1 if this tag has its own patch of screen, less if a nearer tag sits on it.
## Tags register as they are drawn and compare against this frame's and last
## frame's positions, so a tag processed before a nearer one still sees it
## (one frame late), and the nearer of any overlapping pair wins either way.
func _declutter(cam: Camera3D, d: float) -> float:
	var f := Engine.get_process_frames()
	if f != _placed_frame:
		_placed_frame = f
		_last = _placed
		_placed = {}
	if cam.is_position_behind(global_position):
		return 1.0
	var at := cam.unproject_position(global_position)
	_placed[get_instance_id()] = [at, d]
	if focused:
		return 1.0
	var keep := 1.0
	var others := _last.duplicate()
	others.merge(_placed, true)
	for id: int in others:
		if id == get_instance_id():
			continue
		var o: Array = others[id]
		var gap: Vector2 = ((o[0] as Vector2) - at).abs()
		if gap.x < OVERLAP_PX.x and gap.y < OVERLAP_PX.y and float(o[1]) < d:
			keep = minf(keep, 0.12)
	return keep
