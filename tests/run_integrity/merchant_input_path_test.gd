extends SceneTree

## RUN-ENTRY-02: the merchant input path.
##
## The shop scene closes on SPACE and on ESC:
##
##     match event.keycode:
##         KEY_ESCAPE, KEY_SPACE:
##             if visible:
##                 _on_close_pressed()
##             get_viewport().set_input_as_handled()
##
## The battle scene starts a battle on SPACE:
##
##     KEY_SPACE:
##         if run_controller.phase == RunController.Phase.PREP:
##             run_controller.start_battle()
##
## The two handlers must not both consume the same event. The shop
## scene calls `set_input_as_handled()`, but the ORDER of the
## `_unhandled_input` dispatch decides whether that helps: Godot
## delivers the event to the nodes in the reverse order of their
## place in the tree, so a scene added LATER sees it FIRST.
##
## The required behaviour:
##
##   MERCHANT visible -> SPACE -> the shop closes, the phase is MAP,
##                        NO battle starts
##   MERCHANT visible -> ESC   -> the shop closes, the phase is MAP,
##                        NO battle starts
##   a normal PREP    -> SPACE -> a valid battle starts
##   an invalid MAP   -> SPACE -> NO battle starts
##
## These are REAL input-event checks: the event is pushed through the
## viewport, not the handler called directly.

const RunSaveRepositoryScript = preload("res://core/save/run_save_repository.gd")
const MetaProfileScript = preload("res://core/progression/meta_profile.gd")
const BattleSceneScript = preload("res://scenes/battle/battle_scene.gd")
const SaveServiceScript = preload("res://core/save/save_service.gd")
const MetaStoreScript = preload("res://core/save/meta_store.gd")

const ISOLATED_DIR: String = "user://run_integrity_input/"

var _passed: int = 0
var _failed: int = 0


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(
		ProjectSettings.globalize_path(ISOLATED_DIR))
	# A0.2.2: the seams are set BEFORE anything is created.
	#
	# The controller's `_ready()` READS the profile through the service,
	# and a controller without a meta writer WRITES it back. The
	# meta-store seam redirects both into the suite's tree, so the
	# PRODUCTION profile is neither read nor written.
	SaveServiceScript.set_runs_dir_for_test(ISOLATED_DIR)
	SaveServiceScript.set_meta_store_for_test(
		MetaStoreScript.new(ISOLATED_DIR + "meta/"))
	await _test_A_the_merchant_space_closes_the_shop()
	await _test_B_the_merchant_escape_closes_the_shop()
	await _test_C_a_normal_prep_space_starts_the_battle()
	await _test_D_an_invalid_map_space_starts_nothing()
	print("")
	print("=== STAGE INPUT: THE MERCHANT INPUT PATH: %d pass / %d fail ==="
		% [_passed, _failed])
	# A0.2.2: the seams are released, so a later suite gets the
	# production paths.
	SaveServiceScript.clear_runs_dir_for_test()
	SaveServiceScript.set_meta_store_for_test(null)
	if _failed > 0:
		quit(1)
		return
	quit(0)


## Builds a battle scene and puts its OWN controller into the given
## phase.
##
## The battle scene creates its RunController in `_ready()` and drives
## it through `apply_launch_request()`, so the test uses the controller
## the scene owns -- a separate controller would not be the one the
## input path reaches.
func _build_scene(phase: int, merchant: bool, theSlot: String = "") -> Array:
	# A0.2.2: the scene's controller is created in `_ready()` and the
	# scene drives it through `apply_launch_request()` -- so without the
	# `suppress_run` meta the scene would start a run in the
	# PRODUCTION tree BEFORE the test can redirect anything.
	#
	# The order is therefore:
	#   1. the meta is set BEFORE the scene enters the tree;
	#   2. the scene enters the tree and builds its controller;
	#   3. the controller is redirected into the suite's tree;
	#   4. the scenario starts the run EXPLICITLY.
	var theDir: String = ISOLATED_DIR if theSlot == "" else theSlot
	DirAccess.make_dir_recursive_absolute(
		ProjectSettings.globalize_path(theDir))
	var scene: Node = BattleSceneScript.new()
	scene.set_meta("suppress_run", true)
	get_root().add_child(scene)
	await process_frame
	var ctrl: Node = scene.run_controller
	_assert(ctrl != null, "the battle scene owns a controller")
	if ctrl == null:
		return [scene, null, null]
	# A0.2.2: the controller writes into the suite's tree -- the
	# checkpoints through its repository, the profile through the
	# meta writer. Without the meta writer the profile would go to
	# the PRODUCTION meta.
	ctrl.save_repository = RunSaveRepositoryScript.new(theDir)
	ctrl.meta_writer = _MetaWriter.new()
	ctrl.profile = MetaProfileScript.new()
	ctrl.profile.unlocked_units = [&"warrior", &"archer"] as Array[StringName]
	# A0.2.2: the seed's slot must be FREE -- the leftovers of a
	# previous execution would make it OCCUPIED and the run would be
	# refused. The suite owns its tree.
	var theFreeRepo: Object = ctrl.get("save_repository")
	if theFreeRepo != null:
		theFreeRepo.delete_run(880001)
	ctrl.start_run(880001)
	await process_frame
	# A0.2.2: the run must ACTUALLY have started -- a refused start
	# would leave an empty state and make the scenario vacuous.
	_assert(ctrl.state != null and int(ctrl.state.seed) == 880001,
		"the run started with its seed")
	_assert(ctrl.state.get_board_units().size() > 0,
		"the run has its starter units")
	var theRepo: Object = ctrl.get("save_repository")
	_assert(theRepo != null and theRepo.has_run(880001),
		"the checkpoint is on the disk")
	ctrl._set_phase(phase)
	if merchant:
		ctrl.state.just_visited_merchant = true
		ctrl._refresh_merchant_shop()
	# The shop is VISIBLE only in the merchant case: a visible shop
	# consumes the SPACE and closes itself, so a "normal PREP" with a
	# visible shop would never reach the battle.
	var shop: Node = scene.shop_scene
	if shop != null:
		shop.visible = merchant
		shop.set_run_controller(ctrl)
	await process_frame
	return [scene, ctrl, shop]


## Releases a scene and confirms it handles no further events.
##
## A0.2.2: the scene listens to the EventBus. A scene left in the tree
## would keep reacting to the NEXT scenario's key events -- and the
## scenarios share the bus. The release removes it and waits a frame.
func _release_scene(scene: Node) -> void:
	if scene == null or not is_instance_valid(scene):
		return
	scene.queue_free()
	await process_frame
	await process_frame
	_assert(not is_instance_valid(scene), "the scene is released")


## A meta writer that does NOT touch the production meta file.
##
## A0.2.2: the controllers of this suite have no meta writer of their
## own, so the scene's controller would write the PRODUCTION profile.
class _MetaWriter:
	extends RefCounted
	var writes: int = 0

	func write_meta(profile: Object) -> bool:
		writes += 1
		return true


## Pushes a real key event through the viewport.
func _press_key(keycode: Key) -> void:
	var event: InputEventKey = InputEventKey.new()
	event.keycode = keycode
	event.physical_keycode = keycode
	event.pressed = true
	event.echo = false
	Input.parse_input_event(event)
	await process_frame
	await process_frame


## A. MERCHANT visible -> SPACE -> the shop closes, the phase is MAP,
##    NO battle starts.
func _test_A_the_merchant_space_closes_the_shop() -> void:
	# A0.2.2: each scenario owns its slot tree -- the four
	# scenarios use the SAME seed, so a shared tree would make
	# them overwrite each other's checkpoint.
	var built: Array = await _build_scene(0, true, ISOLATED_DIR + "a/")
	var scene: Node = built[0]
	var ctrl: Node = built[1]
	var shop: Node = built[2]
	_assert(shop != null, "the shop scene exists")
	_assert(shop != null and shop.visible, "the shop is visible")
	await _press_key(KEY_SPACE)
	_assert(not shop.visible, "SPACE closes the shop")
	_assert(int(ctrl.phase) == 4, "the phase is MAP after the close")
	_assert(ctrl.runner == null, "SPACE in the merchant starts NO battle")
	await _release_scene(scene)


## B. MERCHANT visible -> ESC -> the shop closes, the phase is MAP,
##    NO battle starts.
func _test_B_the_merchant_escape_closes_the_shop() -> void:
	# A0.2.2: each scenario owns its slot tree -- the four
	# scenarios use the SAME seed, so a shared tree would make
	# them overwrite each other's checkpoint.
	var built: Array = await _build_scene(0, true, ISOLATED_DIR + "b/")
	var scene: Node = built[0]
	var ctrl: Node = built[1]
	var shop: Node = built[2]
	_assert(shop != null, "the shop scene exists")
	_assert(shop != null and shop.visible, "the shop is visible")
	await _press_key(KEY_ESCAPE)
	_assert(not shop.visible, "ESC closes the shop")
	_assert(int(ctrl.phase) == 4, "the phase is MAP after the close")
	_assert(ctrl.runner == null, "ESC in the merchant starts NO battle")
	await _release_scene(scene)


## C. A normal PREP -> SPACE -> a valid battle starts.
func _test_C_a_normal_prep_space_starts_the_battle() -> void:
	# A0.2.2: each scenario owns its slot tree -- the four
	# scenarios use the SAME seed, so a shared tree would make
	# them overwrite each other's checkpoint.
	var built: Array = await _build_scene(0, false, ISOLATED_DIR + "c/")
	var scene: Node = built[0]
	var ctrl: Node = built[1]
	await _press_key(KEY_SPACE)
	_assert(ctrl.runner != null, "SPACE in a normal PREP starts the battle")
	_assert(int(ctrl.phase) == 1, "the phase is BATTLE")
	await _release_scene(scene)


## D. An invalid MAP -> SPACE -> NO battle starts.
func _test_D_an_invalid_map_space_starts_nothing() -> void:
	# A0.2.2: each scenario owns its slot tree -- the four
	# scenarios use the SAME seed, so a shared tree would make
	# them overwrite each other's checkpoint.
	var built: Array = await _build_scene(4, false, ISOLATED_DIR + "d/")
	var scene: Node = built[0]
	var ctrl: Node = built[1]
	await _press_key(KEY_SPACE)
	_assert(ctrl.runner == null, "SPACE in a MAP starts NO battle")
	_assert(int(ctrl.phase) == 4, "the phase stays MAP")
	await _release_scene(scene)


# ----------------------------------------------------------------


func _assert(cond: bool, label: String) -> void:
	if cond:
		_passed += 1
	else:
		_failed += 1
		print("  [FAIL] Stage INPUT: %s" % label)
