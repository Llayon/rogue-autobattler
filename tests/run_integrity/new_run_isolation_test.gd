extends SceneTree

## RI-07: a new run must not retain the runtime objects of the previous
## one.
##
## The defect: `start_run` created a fresh `state` and refreshed the
## shop, but it never reset `encounter_map`, `reward`, `runner`, `ctx`,
## `_battle_participants` or the phase-dependent flags.
##
## The consequence that matters: `_enter_map` creates the map LAZILY
## (`if encounter_map == null`), so the new run inherits the PREVIOUS
## run's map -- the already visited nodes and the current node -- and
## the run continues in the middle of the old map instead of at its
## start.
##
## The invariant: a new run starts from a clean runtime.

const RunControllerScript = preload("res://core/progression/run_controller.gd")
const RunSaveRepositoryScript = preload("res://core/save/run_save_repository.gd")
const MetaProfileScript = preload("res://core/progression/meta_profile.gd")

const ISOLATED_DIR: String = "user://run_integrity_ri07/"

var _passed: int = 0
var _failed: int = 0


## Removes every file of the isolated tree.
##
## A0.2.2: the suite owns its tree. The leftovers of a previous
## execution would make the slot of a seed OCCUPIED, and the run
## would be refused. The cleanup happens BEFORE the first test, so the
## suite starts from a known state.
func _clear_isolated_tree() -> void:
	var theDir: DirAccess = DirAccess.open(ISOLATED_DIR)
	if theDir == null:
		return
	for theFile in theDir.get_files():
		DirAccess.remove_absolute(
			ProjectSettings.globalize_path(ISOLATED_DIR + theFile))


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(
		ProjectSettings.globalize_path(ISOLATED_DIR))
	_clear_isolated_tree()
	await _test_A_the_new_run_has_no_map()
	await _test_B_the_new_run_has_no_battle_runtime()
	await _test_C_the_new_run_has_no_reward_offer()
	await _test_D_the_new_run_has_no_battle_participants()
	await _test_E_the_new_run_has_no_merchant_offer()
	print("")
	print("=== STAGE 4E: NEW RUN ISOLATION: %d pass / %d fail ==="
		% [_passed, _failed])
	if _failed > 0:
		quit(1)
		return
	quit(0)


## The map of the previous run must not survive.
func _test_A_the_new_run_has_no_map() -> void:
	var ctrl: Node = await _make_controller(590001)
	# The first run walks into the map.
	ctrl._enter_map()
	_assert(ctrl.encounter_map != null, "the first run has a map")
	# A new run.
	# A0.2.2: the seed's slot must be FREE -- the leftovers of
	# a previous execution would make it OCCUPIED and the run
	# would be refused. The suite owns its tree.
	var theFreeRepo_68: Object = 	ctrl.get("save_repository")
	if theFreeRepo_68 != null:
		theFreeRepo_68.delete_run(590002)
	ctrl.start_run(590002)
	_assert(ctrl.encounter_map == null,
		"the new run has no map of the previous run")


## The battle runtime of the previous run must not survive.
func _test_B_the_new_run_has_no_battle_runtime() -> void:
	var ctrl: Node = await _make_controller(590003)
	ctrl.start_battle()
	await process_frame
	_assert(ctrl.runner != null, "the first run has a runner")
	_assert(ctrl.ctx != null, "the first run has a context")
	# A0.2.2: the seed's slot must be FREE -- the leftovers of
	# a previous execution would make it OCCUPIED and the run
	# would be refused. The suite owns its tree.
	var theFreeRepo_80: Object = 	ctrl.get("save_repository")
	if theFreeRepo_80 != null:
		theFreeRepo_80.delete_run(590004)
	ctrl.start_run(590004)
	_assert(ctrl.runner == null, "the new run has no runner")
	_assert(ctrl.ctx == null, "the new run has no battle context")


## The reward offer of the previous run must not survive.
func _test_C_the_new_run_has_no_reward_offer() -> void:
	var ctrl: Node = await _make_controller(590005)
	ctrl.reward.generate_offer(2)
	_assert(ctrl.reward.offered_ids().size() > 0,
		"the first run has a reward offer")
	# A0.2.2: the seed's slot must be FREE -- the leftovers of
	# a previous execution would make it OCCUPIED and the run
	# would be refused. The suite owns its tree.
	var theFreeRepo_91: Object = 	ctrl.get("save_repository")
	if theFreeRepo_91 != null:
		theFreeRepo_91.delete_run(590006)
	ctrl.start_run(590006)
	_assert(ctrl.reward.offered_ids().is_empty(),
		"the new run has no reward offer")


## The participant bridge of the previous run must not survive.
func _test_D_the_new_run_has_no_battle_participants() -> void:
	var ctrl: Node = await _make_controller(590007)
	ctrl.start_battle()
	await process_frame
	_assert(ctrl._battle_participants != null,
		"the first run has the participant bridge")
	# A0.2.2: the seed's slot must be FREE -- the leftovers of
	# a previous execution would make it OCCUPIED and the run
	# would be refused. The suite owns its tree.
	var theFreeRepo_103: Object = 	ctrl.get("save_repository")
	if theFreeRepo_103 != null:
		theFreeRepo_103.delete_run(590008)
	ctrl.start_run(590008)
	_assert(ctrl._battle_participants == null,
		"the new run has no participant bridge")


## The merchant offer must not survive a new run.
##
## The merchant offer is a run-scoped, RNG-derived object exactly like
## the reward offer and the map: it is generated by the MERCHANT
## effect, snapshotted into the checkpoint and restored on resume.
## Left behind, it leaked into the new run -- `buy_item` succeeded in
## a run that never visited a merchant -- and it broke the determinism
## of the checkpoint for a fixed seed.
func _test_E_the_new_run_has_no_merchant_offer() -> void:
	var ctrl: Node = await _make_controller(590009)
	# The first run visits a merchant.
	ctrl._refresh_merchant_shop()
	_assert(ctrl.merchant_shop.get_offered_count() > 0,
		"the first run has a merchant offer")
	# A new run.
	# A0.2.2: the seed's slot must be FREE -- the leftovers of
	# a previous execution would make it OCCUPIED and the run
	# would be refused. The suite owns its tree.
	var theFreeRepo_123: Object = 	ctrl.get("save_repository")
	if theFreeRepo_123 != null:
		theFreeRepo_123.delete_run(590010)
	ctrl.start_run(590010)
	_assert(ctrl.merchant_shop.get_offered_count() == 0,
		"the new run has no merchant offer (got %d)"
			% ctrl.merchant_shop.get_offered_count())
	# The exploit: the stale offer must not be sellable.
	ctrl.state.gold = 9999
	var items_before: int = ctrl.state.items.size()
	var bought: bool = ctrl.buy_item(0)
	_assert(not bought,
		"the stale merchant offer is not sellable in a new run")
	_assert(ctrl.state.items.size() == items_before,
		"no item was granted from the stale offer")
	_assert(ctrl.state.gold == 9999, "the gold is unchanged")


# ----------------------------------------------------------------


func _make_controller(seed_value: int) -> Node:
	var ctrl: Node = RunControllerScript.new()
	ctrl.save_repository = RunSaveRepositoryScript.new(ISOLATED_DIR)
	ctrl.meta_writer = _MetaWriter.new()
	get_root().add_child(ctrl)
	await process_frame
	ctrl.profile = MetaProfileScript.new()
	ctrl.profile.unlocked_units = [&"warrior", &"archer", &"cleric",
		&"mage", &"knight", &"druid"] as Array[StringName]
	# A0.2.2: the seed's slot must be FREE -- the leftovers of
	# a previous execution would make it OCCUPIED and the run
	# would be refused. The suite owns its tree.
	var theFreeRepo_150: Object = 	ctrl.get("save_repository")
	if theFreeRepo_150 != null:
		theFreeRepo_150.delete_run(seed_value)
	ctrl.start_run(seed_value)
	await process_frame
	return ctrl


## A meta writer that does NOT touch the production meta file.
class _MetaWriter:
	extends RefCounted

	func write_meta(profile: Object) -> bool:
		return true


func _assert(cond: bool, label: String) -> void:
	if cond:
		_passed += 1
	else:
		_failed += 1
		print("  [FAIL] Stage 4E: %s" % label)
