extends RigidBody3D

const DiceVariants = preload("res://dice_variants.gd")
const DiceStats = preload("res://dice_stats.gd")

# --- Appearance variant -------------------------------------------------------

# Which appearance variant this die wears. Tier 1 variants are appearance
# only — the mesh, collision shape, face count and face values are all
# identical no matter which variant is set. The variant id maps to a pair of
# surface materials in dice_variants.gd, which get applied to the mesh at
# startup (see _apply_variant).
#
# Set from world.gd via `set("variant_id", ...)` before the die enters the
# tree, so the right materials are in place on the first rendered frame.
@export var variant_id: String = "classic":
	set = _set_variant_id

# --- Drag-and-toss tuning (visible in the inspector) ---------------------------

# Y-plane the die floats along while you drag it. Camera looks down on it.
@export var drag_height: float = 5.0

# --- Slingshot throw ----------------------------------------------------------
#
# The throw is a SLINGSHOT, not a flick: you drag the die BACK and release
# to launch it the opposite way. The launch direction is the reverse of the
# pull vector, and the speed comes from how FAR you pulled, not how fast
# the cursor moved at the release — so the power meter can be honest: half
# a pull is half a throw, always.
@export_group("Slingshot throw")
# Pull distance (drag-plane units) that reaches 100% power.
@export var pull_max: float = 6.0
# Below this pull length the release is a "drop in place" — the die falls
# off the drag plane with a small tumble rather than launching.
@export var min_pull: float = 0.75
# Launch speed at the first bit of pull, and at a full pull.
@export var launch_min_speed: float = 10.0
@export var launch_max_speed: float = 34.0
# Upward velocity added to every launch, so the die pops off the drag plane
# and gets air time to tumble.
@export var launch_lift: float = 3.0
# End-over-end tumble rate at minimum and full pull. Spin scales with power
# so a hard throw visibly tumbles harder.
@export var launch_spin_min: float = 6.0
@export var launch_spin_max: float = 16.0
# Magnitude of the downward impulse used when the release is a drop in
# place. Combined with `grab_offset` via apply_impulse, this produces torque
# proportional to where you grabbed — a top-corner grab flips the die around
# a horizontal axis onto a new face.
@export var min_release_force: float = 5.0

# --- Inventory drop-in-place feel ---------------------------------------------
# A tap on a slot (no real pull) still spawns the die and drops it: lift
# gives it air time, the capped spin gives it a tumble. A tap has no pull
# to source variation from, so the drop injects a little randomness across
# axis / spin / lift — otherwise consecutive taps land on the same face
# every time. Tight ranges so the drop still feels physical.
@export_group("Inventory drop-in-place feel")
@export var inventory_lift: float = 4.0
@export var inventory_spin_cap: float = 18.0

# --- Face values --------------------------------------------------------------
# Each face of your dice model has a number. Match these to whichever face
# of the GLB points in that local direction. Defaults assume:
#   1 on top (+Y), 3 on +X, 5 on +Z (the three visible in your screenshot
#   meeting at the top corner), with opposites summing to 7.
# If `get_top_value()` ever reports the wrong face, swap values here.
@export_group("Face Values")
@export var face_pos_y: int = 1   # +Y direction (top of die)
@export var face_neg_y: int = 6   # -Y direction (bottom)
@export var face_pos_x: int = 3   # +X direction
@export var face_neg_x: int = 4   # -X direction
@export var face_pos_z: int = 5   # +Z direction
@export var face_neg_z: int = 2   # -Z direction

# --- State --------------------------------------------------------------------

var start_pos
var roll_strength = 30

var _dragging: bool = false
## Where the die was when the drag began, XZ only. The PULL is measured from
## here: the die's current plane position minus this anchor. The launch is
## the pull reversed, with speed from the pull's length.
var _drag_anchor: Vector3 = Vector3.ZERO
# 3D world-space offset from die center to the player's "grab point" —
# captured at the moment of grab. Used as the torque arm on release so the
# spin comes from real off-center impulse physics. Y component matters:
# a click above/below center is what gives pitch/roll (X/Z) spin, not just yaw.
var _grab_offset: Vector3 = Vector3.ZERO
# Where the die was sitting just before we picked it up. Restored exactly
# (position + rotation) when the player cancels the throw with right-click —
# so the die goes back to where it was, frozen, and no score is awarded.
var _pre_drag_transform: Transform3D = Transform3D.IDENTITY

# Inventory-drag tracking: which HUD slot spawned this die. -1 means the die
# was picked up from the arena via _input_event (the original path).
# The world marks this on spawn; on right-click cancel during an inventory
# drag, world refunds the slot and frees the die.
var _inventory_slot_index: int = -1

# Which loadout slot this die belongs to, permanently. Unlike
# _inventory_slot_index (which is cleared once the drag ends), this survives
# re-throws from the arena — the world needs it to attribute each landing to
# the right slot's score. -1 means the die wasn't spawned from the strip.
var slot_index: int = -1

# Set to false at the start of each toss; flipped to true after roll_finished
# fires, so we emit exactly once per roll even though `sleeping` stays true.
var _emitted_for_current_roll: bool = false

# --- Landing bookkeeping (round scoring) -------------------------------------
#
# A "landing" is one time this die comes to rest and reports a face. The
# throw out of the inventory strip is landing one; every re-throw of a die
# already sitting in the arena is one more.
#
# A die keeps its BEST landing. Re-throwing can therefore only ever improve
# a die, never make it worse — so hunting for a better face is always a
# good call, and the only cost of a re-throw is the landing it spends.
#
# max_landings caps how many landings a die gets, which is what stops a die
# from being farmed for points by throwing it over and over.
var max_landings: int = 2

# The score of each landing this die has recorded this round.
var _landing_scores: Array[int] = []

# The best of those landings — the only number that counts toward the round
# score.
var best_score: int = 0

# Whether the most recent landing actually counted. False once the die has
# used up its landings and is locked.
var last_landing_counted: bool = true

# True while the Space-key debug roll is in flight. A debug roll is a
# testing tool, not a throw, so it must not spend a landing.
var _debug_roll: bool = false

# --- Explosion chain state ----------------------------------------------------

# Some variants explode: a 6 scores, then the die tumbles again and the
# chain continues (up to DiceStats.MAX_EXPLOSIONS extra rolls). The chain
# reports as ONE roll_finished event carrying the accumulated score, so the
# world scores it once and the player hears one chime.
var _chain_score: int = 0
var _chain_faces: Array[int] = []
var _chain_notes: Array[String] = []

# Emitted when the die settles.
#   score — points this roll is worth AFTER the variant's stat is applied
#   faces — the raw face(s) that landed, in order. One entry for a normal
#           roll; several for an explosion chain.
#   notes — human-readable explanation of what the stat did
signal roll_finished(score: int, faces: Array[int], notes: Array[String])
# Fired when an inventory-origin drag is canceled (right-click). The world
# handler frees this die and refunds the slot.
signal inventory_drag_canceled(slot_index: int)
# Fired every frame while a slingshot drag is in flight: `power` is the
# charge (0..1) and `launch_dir` the XZ direction the die will fly on
# release. The world's HUD shows the power meter and aims the arrow from
# this.
signal drag_updated(power: float, launch_dir: Vector3)
# Fired when the drag is over — launched, dropped or canceled. The HUD hides
# the power meter and the aim arrow on this.
signal drag_ended

# --- Lifecycle ----------------------------------------------------------------

func _ready():
	start_pos = global_position
	_apply_variant()


# Setter for variant_id — re-applies the materials whenever the variant
# changes, so a die can be re-dressed at runtime (not just at spawn).
func _set_variant_id(value: String) -> void:
	variant_id = value
	if is_inside_tree():
		_apply_variant()


# Apply the appearance variant's materials to the die's mesh.
#
# The imported GLB mesh has two surfaces:
#   0 = "Dice" — the body
#   1 = "Hole" — the recessed pip cavities
# They're separate surfaces, which is what makes it possible to dress the
# body and the pips independently without touching Blender. We override the
# materials per-surface (set_surface_override_material) rather than using
# material_override, which would paint every surface the same color and
# make the pips disappear.
func _apply_variant() -> void:
	var definition: Dictionary = DiceVariants.get_definition(variant_id)
	var mesh_instance := _find_mesh_instance(self)
	if mesh_instance == null or mesh_instance.mesh == null:
		return
	var surface_count := mesh_instance.mesh.get_surface_count()
	if surface_count > 0:
		mesh_instance.set_surface_override_material(0, definition["body"])
	if surface_count > 1:
		mesh_instance.set_surface_override_material(1, definition["pips"])


# Depth-first search for the first MeshInstance3D in the subtree. The mesh
# lives inside the instanced GLB, so it isn't a direct child of the die.
func _find_mesh_instance(node: Node) -> MeshInstance3D:
	if node is MeshInstance3D:
		return node as MeshInstance3D
	for child in node.get_children():
		var found := _find_mesh_instance(child)
		if found != null:
			return found
	return null


# Global input — catches left-release anywhere on screen while dragging,
# and right-click for cancel (mid-drag only). Post-release right-click
# is intentionally a no-op: once you let go, the throw is committed and
# whatever the die lands on is the roll.
func _input(event):
	if event.is_action_pressed("ui_accept"):
		_roll()
	elif _dragging and event is InputEventMouseButton:
		if not event.pressed and event.button_index == MOUSE_BUTTON_LEFT:
			_end_drag()
		elif event.pressed and event.button_index == MOUSE_BUTTON_RIGHT:
			_on_right_click()


# Fires only when the click actually hits the die's collision shape — use for grab.
# `position` here is the world-space hit point on the collision shape; we need
# it (not just screen coords) so the grab offset can keep its Y component.
func _input_event(_camera, event, position, _normal, _shape_idx):
	if event is InputEventMouseButton \
			and event.pressed \
			and event.button_index == MOUSE_BUTTON_LEFT:
		_start_drag(event.position, position)


func _process(delta):
	if _dragging:
		_update_drag(delta)
	elif not freeze and not _emitted_for_current_roll and sleeping:
		# Die has settled after a toss — resolve it through the stat layer.
		_resolve_settle()


# Resolve a settled die: read the face, apply the variant's stat, and either
# emit the roll or continue an explosion chain.
func _resolve_settle() -> void:
	_emitted_for_current_roll = true
	var face := get_top_value()
	var result: Dictionary = DiceStats.evaluate(variant_id, face, RunState.round_context(variant_id))
	var score: int = result["score"]
	var notes: Array = result["notes"]

	_chain_score += score
	_chain_faces.append(face)
	for note in notes:
		_chain_notes.append(str(note))

	# Does this variant explode on the face that just landed? If so, score it
	# and tumble again instead of reporting — the chain keeps going until a
	# non-exploding face lands or the chain cap is reached.
	var explode_faces := DiceStats.explode_faces(variant_id)
	if explode_faces.has(face) and _chain_faces.size() <= DiceStats.MAX_EXPLOSIONS:
		_chain_notes.append("explodes")
		_rethrow()
		return

	# Chain complete — report it as a single roll.
	if _chain_faces.size() > 1:
		_chain_notes.append("%d-roll chain" % _chain_faces.size())
	# The loadout bonus belongs to the LANDING, so it is added once here and
	# not once per face of the chain.
	var bonus := DiceStats.landing_bonus(
		variant_id, _chain_score, RunState.round_context(variant_id)
	)
	var landing := _chain_score + bonus
	if bonus != 0:
		_chain_notes.append("loadout %+d" % bonus)
	var blind_score := DiceStats.apply_blind(
		landing, RunState.current_blind_rules(), DiceStats.get_rules(variant_id)
	)
	if blind_score != landing:
		_chain_notes.append("blind %d → %d" % [landing, blind_score])
	_record_landing(blind_score, _debug_roll)
	roll_finished.emit(blind_score, _chain_faces.duplicate(), _chain_notes)
	print("[die] rolled ", _chain_faces, " -> ", blind_score, " ", _chain_notes)
	_reset_chain()


# Record a landing and update the die's best score.
#
# Returns true if the landing counted. Once a die has used all of its
# landings it is locked: it can still be picked up and thrown (it's a
# physical die in a physical arena), but the result no longer changes the
# round score.
#
# `is_debug` landings don't count at all — the Space-key debug roll is a
# testing tool, not a throw.
func _record_landing(score: int, is_debug: bool = false) -> bool:
	if is_debug:
		last_landing_counted = false
		return false
	if _landing_scores.size() >= max_landings:
		last_landing_counted = false
		_chain_notes.append("locked")
		return false
	_landing_scores.append(score)
	if score > best_score:
		best_score = score
	last_landing_counted = true
	return true


# How many landings this die has used this round.
func landing_count() -> int:
	return _landing_scores.size()


## Whether this die is SITTING on the table, showing a face the player can
## read and count.
##
## This is what makes the hand work: the hand is made of the faces the dice
## are SHOWING, so a die in mid-air — tumbling, or held under the cursor —
## must not count. It has to have landed at least once (otherwise it has no
## face the player has seen) and it has to be still.
func is_resting() -> bool:
	if _dragging:
		return false
	if _landing_scores.is_empty():
		return false
	return linear_velocity.length() < 0.4 and angular_velocity.length() < 0.4


# Whether this die still has a landing to give. A locked die is done.
func can_land() -> bool:
	return _landing_scores.size() < max_landings


# --- Re-throw budget ---------------------------------------------------------

# Set by world.gd. Called when the player grabs a die that has already
# landed to re-throw it. Returns true if the round has a retry left to
# spend; false means the budget is gone and the die stays put.
var retry_request: Callable = Callable()


# Set by world.gd. Called when a re-throw is canceled (right-click), so the
# spent retry goes back in the pot.
var retry_refund: Callable = Callable()


# True while a grabbed re-throw is holding a retry from the round's budget.
# Cleared if the throw actually happens.
var _holding_retry: bool = false


# If the player grabbed the die while an explosion chain was still in
# flight, finalize the chain so the points earned so far aren't silently
# lost. A no-op when no chain is pending.
func _finalize_pending_chain() -> void:
	if _chain_faces.is_empty():
		return
	var bonus := DiceStats.landing_bonus(
		variant_id, _chain_score, RunState.round_context(variant_id)
	)
	var landing := _chain_score + bonus
	if bonus != 0:
		_chain_notes.append("loadout %+d" % bonus)
	var blind_score := DiceStats.apply_blind(
		landing, RunState.current_blind_rules(), DiceStats.get_rules(variant_id)
	)
	if blind_score != landing:
		_chain_notes.append("blind %d → %d" % [landing, blind_score])
	_record_landing(blind_score)
	roll_finished.emit(blind_score, _chain_faces.duplicate(), _chain_notes)
	_reset_chain()


# Tumble the die again for an explosion chain. Unlike the Space debug roll
# this does NOT teleport the die back to its start position — it tumbles
# where it lies, with a small impulse so it lands on a new face.
func _rethrow() -> void:
	freeze = false
	sleeping = false
	# Re-arm the settle check so the next landing is detected.
	_emitted_for_current_roll = false

	transform.basis = Basis(Vector3.RIGHT, randf_range(0, 2 * PI)) * transform.basis
	transform.basis = Basis(Vector3.UP, randf_range(0, 2 * PI)) * transform.basis
	transform.basis = Basis(Vector3.FORWARD, randf_range(0, 2 * PI)) * transform.basis

	var throw_vector := Vector3(randf_range(-1, 1), 0, randf_range(-1, 1)).normalized()
	angular_velocity = throw_vector * roll_strength / 2
	# A little lift so the die has airtime to settle flat on a face rather
	# than teetering on an edge.
	apply_central_impulse(throw_vector * roll_strength * 0.5 + Vector3.UP * 3.0)


# Clear the explosion chain. Called at the start of every fresh toss so a
# previous chain can never leak its score into the next throw.
func _reset_chain() -> void:
	_chain_score = 0
	_chain_faces = []
	_chain_notes = []

# --- Drag ---------------------------------------------------------------------

# Called by world.gd when the player click+drags on an inventory slot button.
# Spawns the die under the cursor at drag_height, follows the mouse like an
# arena drag, and releases via the normal _end_drag() path. Right-click cancel
# refunds the slot via inventory_drag_canceled (the die is freed by world).
#
# Inventory throws use _grab_offset = Vector3.ZERO because there's no way to
# "grab off-center" from a 2D slot — the cursor already spawned the die at
# its center. The throw itself is the same slingshot as an arena grab: pull
# back from the spawn point, release to launch. A tap with no pull drops the
# die in place (see _drop_inventory).
func start_inventory_drag(screen_pos: Vector2, slot_index: int) -> void:
	_inventory_slot_index = slot_index
	_pre_drag_transform = global_transform
	_grab_offset = Vector3.ZERO

	var mouse_world: Vector3 = _screen_to_drag_plane(screen_pos)
	_dragging = true
	linear_velocity = Vector3.ZERO
	angular_velocity = Vector3.ZERO
	freeze = true
	# Arm the "don't auto-emit" flag. The die is frozen and never settles on
	# its own during a drag, so this is mostly consistency with the post-toss
	# invariant — but if a future refactor unfreezes mid-drag, this keeps the
	# score safe.
	_emitted_for_current_roll = true

	# Clamp spawn into arena bounds so the die can't appear outside the walls
	# when the cursor is over a HUD panel (which projects behind/over the walls).
	var clamped := _clamp_to_arena(mouse_world)
	global_position = Vector3(
		clamped.x - _grab_offset.x,
		drag_height,
		clamped.z - _grab_offset.z
	)
	# The pull is measured from where the die actually appears (after the
	# arena clamp), so a spawn under a HUD panel still reads as "no pull".
	_drag_anchor = Vector3(global_position.x, 0.0, global_position.z)


func _start_drag(screen_pos: Vector2, hit_world_pos: Vector3):
	# A die that has used up its landings is done — it can't score again, so
	# don't let the player pick it up and then wonder why nothing changed.
	if not can_land():
		return
	# Grabbing a die mid-chain (an explosion still tumbling) ends the chain
	# and banks the points it already earned. This happens BEFORE the retry
	# check below, because banking the chain can turn a die that hasn't
	# landed yet into one that has — and a die that's already landed needs a
	# retry to be thrown again.
	_finalize_pending_chain()
	# A die that already landed needs a re-throw. Retries are a shared
	# round-wide budget, so this is a real decision: is this die worth one
	# of the round's few retries? If the budget's gone, the die stays put.
	if landing_count() > 0:
		if retry_request.is_valid() and not retry_request.call():
			return
		_holding_retry = true
	_inventory_slot_index = -1  # arena origin, not inventory-spawned
	_pre_drag_transform = global_transform
	# Full 3D offset from die center to the actual hit point on the collision
	# shape. Y is preserved — that's what produces pitch/roll torque later.
	_grab_offset = hit_world_pos - global_position

	var mouse_world: Vector3 = _screen_to_drag_plane(screen_pos)
	_dragging = true
	linear_velocity = Vector3.ZERO
	angular_velocity = Vector3.ZERO
	freeze = true
	# The pull is measured from where the die is sitting when grabbed — pull
	# BACK from the rest position, release to launch the other way.
	_drag_anchor = Vector3(global_position.x, 0.0, global_position.z)
	# Snap die up to drag plane, trailing the cursor by the XZ component
	# of the grab offset (Y is overridden so the die floats at drag_height).
	global_position = Vector3(
		mouse_world.x - _grab_offset.x,
		drag_height,
		mouse_world.z - _grab_offset.z
	)


func _end_drag():
	if not _dragging:
		return
	var was_inventory := _inventory_slot_index >= 0
	# Read the pull BEFORE the drag state comes down — _current_pull() only
	# answers while _dragging is true.
	var pull := _current_pull()
	_dragging = false
	_inventory_slot_index = -1  # drag is over; right-click is no-op from here on
	# The throw happened, so the retry it was holding is spent for good.
	_holding_retry = false
	# The HUD hides the power meter and the aim arrow on this, whatever the
	# release turns out to be.
	drag_ended.emit()
	if pull.length() < min_pull:
		# Barely any pull: a drop in place. The die falls off the drag plane
		# with a small tumble — the residual pressure of a hand letting go.
		if was_inventory:
			_drop_inventory()
		else:
			_drop_arena()
		return
	_launch(pull)


# Right-click handler. ONLY meaningful during a drag — once the left mouse
# has released (_end_drag ran), the throw is committed: whatever the die
# lands on is the roll. Refusing post-release refund intentionally makes
# that commitment feel real (no "I tossed too early" undo).
# Mid-drag: inventory dice get freed + slot refunds; arena dice snap
# back to pre-drag pose. See _cancel_drag for the actual cancellation.
func _on_right_click() -> void:
	if _dragging:
		_cancel_drag()


# Right-click during a drag: either restore the die (arena drag) or refund
# the inventory slot + free the die (inventory drag). Both paths keep the
# score untouched. Called only from _on_right_click when _dragging is true.
func _cancel_drag():
	if not _dragging:
		return
	var was_inventory: bool = _inventory_slot_index >= 0
	var slot_index: int = _inventory_slot_index
	_inventory_slot_index = -1
	_dragging = false
	drag_ended.emit()
	linear_velocity = Vector3.ZERO
	angular_velocity = Vector3.ZERO

	if was_inventory:
		# Inventory cancel: die disappears, slot refunds. The world handler
		# (connected to inventory_drag_canceled) frees this node. We stay
		# frozen and emission-suppressed so we can't spuriously fire
		# roll_finished before being freed.
		freeze = true
		_emitted_for_current_roll = true
		inventory_drag_canceled.emit(slot_index)
		return

	# Arena cancel: restore the die to its exact pre-drag pose, locked.
	# The retry this grab was holding goes back in the pot — the player
	# never actually threw it.
	if _holding_retry:
		_holding_retry = false
		if retry_refund.is_valid():
			retry_refund.call()
	freeze = true
	_emitted_for_current_roll = true
	global_transform = _pre_drag_transform


func _update_drag(_delta: float):
	var mouse_pos: Vector2 = get_viewport().get_mouse_position()
	var grab_world: Vector3 = _screen_to_drag_plane(mouse_pos)
	# Die center trails the cursor by the XZ component of the grab offset,
	# so the grab point (not the center) follows the mouse — like a real
	# finger on the die. Y is forced to drag_height.
	var die_pos: Vector3 = Vector3(
		grab_world.x - _grab_offset.x,
		drag_height,
		grab_world.z - _grab_offset.z
	)
	# Tell the HUD what the slingshot is doing: how charged it is and which
	# way the die will fly. The pull is the die's displacement from its grab
	# anchor, so the meter reads the throw the player can see happening.
	var pull := Vector3(
		die_pos.x - _drag_anchor.x,
		0.0,
		die_pos.z - _drag_anchor.z
	)
	var launch := compute_launch(pull, pull_max, launch_min_speed, launch_max_speed)
	drag_updated.emit(launch["power"], launch["dir"])
	# Kinematic move with collision: the die is `freeze = true` during drag,
	# so setting `global_position` directly teleports past walls without any
	# physics check — on release, gravity pushed the embedded die out the
	# far side of the arena and it fell off the map. `move_and_collide`
	# queries the physics space along the desired motion and stops the body
	# at the first solid surface. Works on a frozen RigidBody3D because it
	# operates at the physics-server level (no simulation needed). Drag still
	# feels snappy because we're still moving the full requested distance per
	# frame — we just stop short if a wall is in the way.
	var motion: Vector3 = die_pos - global_position
	move_and_collide(motion)


# Project a screen-space mouse position onto the horizontal Y = drag_height plane.
func _screen_to_drag_plane(screen_pos: Vector2) -> Vector3:
	var camera: Camera3D = get_viewport().get_camera_3d()
	if not camera:
		return global_position
	var origin: Vector3 = camera.project_ray_origin(screen_pos)
	var dir: Vector3 = camera.project_ray_normal(screen_pos)
	if abs(dir.y) < 0.001:
		return global_position
	var t: float = (drag_height - origin.y) / dir.y
	return origin + dir * t


# Clamp an XZ point into the playable arena so an inventory drag can't dump
# the die outside the walls (e.g., when the cursor is over a HUD panel and
# the ray misses the play area). Bounds are loose — the 2u die can't quite
# touch the walls even at these clamps.
func _clamp_to_arena(p: Vector3) -> Vector3:
	return Vector3(
		clamp(p.x, -6.5, 7.5),
		p.y,
		clamp(p.z, -9.5, 10.0)
	)

# --- Score detection ----------------------------------------------------------

# Returns the value of the face currently pointing world-up.
# Uses face normals — one dot product per face, no raycasts/physics queries.
# `global_transform.basis` rotates each face's LOCAL normal into world space.
func get_top_value() -> int:
	var world_up := Vector3.UP
	var best_dot := -2.0
	var best_value := 0
	var faces: Array = [
		[face_pos_y, Vector3.UP],
		[face_neg_y, Vector3.DOWN],
		[face_pos_x, Vector3.RIGHT],
		[face_neg_x, Vector3.LEFT],
		[face_pos_z, Vector3.FORWARD],
		[face_neg_z, Vector3.BACK],
	]
	for entry in faces:
		var value: int = entry[0]
		var local_normal: Vector3 = entry[1]
		var world_normal: Vector3 = global_transform.basis * local_normal
		var dot: float = world_normal.dot(world_up)
		if dot > best_dot:
			best_dot = dot
			best_value = value
	return best_value

# --- Toss / Roll --------------------------------------------------------------

# The launch implied by a pull vector: {dir, speed, power}.
#
# Static and pure on purpose: the throw, the HUD's power meter and the test
# suite all read the SAME numbers, so the meter can never disagree with the
# die. dir is the pull reversed (XZ, normalized); speed is lerped from the
# pull's length against max_pull; power is the normalized charge (0..1).
static func compute_launch(
	pull: Vector3, max_pull: float, min_speed: float, max_speed: float
) -> Dictionary:
	var power := clampf(pull.length() / maxf(max_pull, 0.001), 0.0, 1.0)
	var dir := Vector3(-pull.x, 0.0, -pull.z)
	dir = dir.normalized() if dir.length() > 0.001 else Vector3.ZERO
	var speed := lerpf(min_speed, max_speed, power)
	return {"dir": dir, "speed": speed, "power": power}


# The pull vector of the drag in progress, XZ only: how far the die has been
# drawn back from where it was grabbed. Only meaningful while _dragging.
func _current_pull() -> Vector3:
	if not _dragging:
		return Vector3.ZERO
	var mouse_world: Vector3 = _screen_to_drag_plane(get_viewport().get_mouse_position())
	var die_xz := Vector3(
		mouse_world.x - _grab_offset.x,
		0.0,
		mouse_world.z - _grab_offset.z
	)
	return Vector3(
		die_xz.x - _drag_anchor.x,
		0.0,
		die_xz.z - _drag_anchor.z
	)


# Release a slingshot throw.
#
# Velocities are set directly rather than through apply_impulse so the throw
# is mass-independent: the power meter stays honest (half a pull is half the
# speed, always) and the inspector numbers mean what they say. Tumble is
# end-over-end along the throw — the axis on the table plane perpendicular
# to the launch direction, the natural flip of a die thrown flat out — and
# it scales with power so a hard throw visibly tumbles harder. No randomness
# anywhere: the same pull is always the same throw.
func _launch(pull: Vector3) -> void:
	var launch := compute_launch(pull, pull_max, launch_min_speed, launch_max_speed)
	var dir: Vector3 = launch["dir"]
	var power: float = launch["power"]
	var speed: float = launch["speed"]
	_debug_roll = false
	freeze = false
	# Wake the body so the velocities take effect. Without this, `sleeping`
	# carries over from the previous settle and the next-frame settle check
	# fires immediately, double-counting the previous score.
	sleeping = false
	_emitted_for_current_roll = false  # arm the signal for this new toss
	_reset_chain()  # a fresh toss starts a fresh explosion chain

	linear_velocity = dir * speed + Vector3.UP * launch_lift
	if dir != Vector3.ZERO:
		var tumble_axis := Vector3.UP.cross(dir).normalized()
		var spin := lerpf(launch_spin_min, launch_spin_max, power)
		angular_velocity = tumble_axis * spin
	else:
		angular_velocity = Vector3.ZERO


# Drop in place, inventory path: the die falls off the drag plane with lift
# and a tumble. A tap has no pull to source variation from, so the axis,
# spin and lift are randomized within tight ranges — otherwise consecutive
# taps would land on the same face every time (same spin → same rotations
# in air → same face). Still feels physical.
func _drop_inventory() -> void:
	_debug_roll = false
	freeze = false
	sleeping = false
	_emitted_for_current_roll = false
	_reset_chain()

	var axis_perturbation := Vector3(
		randf_range(-0.3, 0.3),
		0.0,
		randf_range(-0.3, 0.3)
	)
	var tumble_axis := (Vector3.RIGHT + axis_perturbation).normalized()
	var spin := randf_range(inventory_spin_cap * 0.4, inventory_spin_cap * 0.7)
	# Small lift variance so flight time varies slightly — different
	# rotations in air → different landing faces.
	linear_velocity = Vector3.UP * (
		inventory_lift + randf_range(-inventory_lift * 0.15, inventory_lift * 0.15)
	)
	angular_velocity = tumble_axis * spin


# Drop in place, arena path: a small downward impulse at the grab point.
# Combined with `grab_offset` via apply_impulse, this produces torque
# proportional to where you grabbed — a top-corner grab flips the die around
# a horizontal axis onto a new face; a dead-center grab drops flat.
func _drop_arena() -> void:
	_debug_roll = false
	freeze = false
	sleeping = false
	_emitted_for_current_roll = false
	_reset_chain()
	apply_impulse(Vector3.DOWN * min_release_force, _grab_offset)


func _roll():
	# Keyboard "press Space to roll in place" — kept as a quick test alternate.
	# It's a debug tool, not a throw: it doesn't spend a landing, so it can't
	# be used to farm points.
	_debug_roll = true
	_emitted_for_current_roll = false
	sleeping = false
	freeze = false
	_reset_chain()
	transform.origin = start_pos
	linear_velocity = Vector3.ZERO
	angular_velocity = Vector3.ZERO

	# random die rotation
	transform.basis = Basis(Vector3.RIGHT , randf_range(0,2 * PI)) * transform.basis
	transform.basis = Basis(Vector3.UP , randf_range(0,2 * PI)) * transform.basis
	transform.basis = Basis(Vector3.FORWARD , randf_range(0,2 * PI)) * transform.basis

	var throw_vector = Vector3(randf_range(-1,1), 0, randf_range(-1,1)).normalized()
	angular_velocity = throw_vector * roll_strength / 2
	apply_central_impulse(throw_vector * roll_strength)
