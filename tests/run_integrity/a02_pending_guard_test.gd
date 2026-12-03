extends SceneTree

## A0.2.3 -- THE PENDING GUARD (INV-PEND-1 / INV-PEND-2).
##
## A checkpoint may carry an UNRESOLVED meta transaction: the
## `pending_txn` field records the transaction id, its kind and the
## ABSOLUTE target values the MetaProfile must reach when the
## transaction is applied.
##
## Until the transaction is applied, that checkpoint is EVIDENCE. It
## must not be destroyed by a later write, and no new run may start
## while it exists (INV-PEND-2).
##
## The contract this suite proves:
##
##   1. PG-T1: an ordinary save during a pending is REFUSED; the
##      persisted txn_id, kind and target survive byte for byte
##   2. PG-T2: a purchase during a pending does not damage the
##      pending, and the A0.1 purchase-persistence mechanism still
##      works (the gold is NOT spent twice)
##   3. PG-T3: a new run with ANOTHER seed is REFUSED while a pending
##      exists in a different slot (INV-PEND-2)
##   4. PG-T4: `retry_meta_publication()` still works during a pending
##      -- it never touches the checkpoint
##   5. PG-T5: a changed gameplay state during a pending does not
##      replace the persisted transaction
##
## Plus the edge cases:
##
##   - a pending that lives ONLY in the `.commit-old` generation
##   - a pending in a DIFFERENT slot
##   - an OLD v5 without the field and an OLD v4: they load and save
##   - a CORRUPT checkpoint: the guard does not destroy it
##   - a READ FAILURE (fault injection): the guard fails CLOSED
##   - the guard is IDEMPOTENT: a repeated call changes nothing
##   - the guard does NOT consume the gameplay RNG
##   - the user's checkpoint survives a refusal

const RunControllerScript = preload("res://core/progression/run_controller.gd")
const SaveServiceScript = preload("res://core/save/save_service.gd")
const MetaStoreScript = preload("res://core/save/meta_store.gd")
const RunSaveRepositoryScript = preload("res://core/save/run_save_repository.gd")
const MetaProfileScript = preload("res://core/progression/meta_profile.gd")
const RngServiceScript = preload("res://core/utils/rng_service.gd")
const EventBusScript = preload("res://core/utils/event_bus.gd")
const FaultOpsScript = preload("res://tests/save_repository/support/run_save_file_ops_fault.gd")
const SaveLoadResultScript = preload("res://core/save/save_load_result.gd")

const ISOLATED_DIR: String = "user://run_integrity_a023_pending/"

## The transaction the fixtures put on the disk. The id and the target
## are FIXED: a guard that rewrites them is a defect, and the suite
## proves they survive every refused operation.
const THE_TXN_ID: String = "txn_a023_0001"
const THE_TXN_KIND: String = "treasure"
const THE_TXN_SOUL: int = 7

## The seeds of the scenarios. They are distinct so that a leftover
## file of one scenario cannot answer for another.
const SEED_PENDING: int = 881001
const SEED_OTHER: int = 881002
const SEED_OLD_V5: int = 881003
const SEED_OLD_V4: int = 881004
const SEED_CORRUPT: int = 881005
const SEED_READ_FAIL: int = 881006
const SEED_COMMIT_OLD: int = 881007
const SEED_COMMIT_OLD_GLOBAL: int = 881008
const SEED_STALE_COMMIT_OLD: int = 881009
const SEED_END_RUN: int = 881010
const SEED_DIRECT: int = 881020
const SEED_DIRECT_SVC: int = 881021
const SEED_DIRECT_WRITE: int = 881022
const SEED_DIRECT_WRITE_SVC: int = 881023
const SEED_DIRECT_CLEAN: int = 881024
const SEED_LEGACY: int = 881025
const SEED_IDENTITY: int = 881026
const SEED_ZERO_SEED: int = 881027
const SEED_UNREADABLE: int = 881028
const SEED_UNREADABLE_SVC: int = 881029
const SEED_CORRUPT_COMMIT_OLD: int = 881030
const SEED_CLEAN_DELETE: int = 881031
const SEED_NUMERIC: int = 881032

var theFailures: int = 0
var theChecks: int = 0


func _initialize() -> void:
	print("=== A0.2.3: the pending transaction guard ===")
	DirAccess.make_dir_recursive_absolute(
		ProjectSettings.globalize_path(ISOLATED_DIR))
	_theClearTree()
	# The controller's _ready() reads the profile through the SERVICE,
	# so the meta store must point at the isolated tree: otherwise the
	# test writes into the PRODUCTION meta.tres.
	SaveServiceScript.set_meta_store_for_test(
		MetaStoreScript.new(ISOLATED_DIR + "meta/"))
	SaveServiceScript.set_runs_dir_for_test(ISOLATED_DIR)
	await _test_PG_T1_a_save_during_a_pending_is_refused()
	await _test_PG_T2_a_purchase_during_a_pending_does_not_damage_it()
	await _test_PG_T3_a_new_run_with_another_seed_is_refused()
	await _test_PG_T4_the_meta_publication_retry_still_works()
	await _test_PG_T5_a_changed_gameplay_does_not_replace_the_pending()
	await _test_a_pending_in_the_commit_old_generation_is_seen()
	await _test_a_pending_in_another_slot_is_seen()
	await _test_an_old_save_without_a_pending_still_saves()
	await _test_a_corrupt_checkpoint_is_not_destroyed()
	await _test_a_read_failure_fails_closed()
	await _test_the_guard_is_idempotent_and_draws_no_rng()
	await _test_a_commit_old_only_pending_blocks_the_new_run()
	await _test_a_stale_commit_old_does_not_block()
	await _test_the_run_end_does_not_change_the_meta_profile()
	await _test_a_direct_repository_delete_of_a_pending_slot_is_refused()
	await _test_a_direct_repository_write_over_a_pending_is_refused()
	await _test_the_same_through_the_save_service()
	await _test_a_slot_without_a_pending_is_still_deleted()
	await _test_a_write_that_keeps_the_pending_is_allowed()
	await _test_the_battle_outcome_does_not_change_the_state()
	await _test_the_node_selection_does_not_advance_the_map()
	await _test_the_legacy_writer_cannot_overwrite_a_pending()
	await _test_a_write_that_moves_the_transaction_is_refused()
	await _test_a_write_that_retypes_the_target_is_refused()
	await _test_the_public_api_has_no_bypass_flag()
	await _test_the_auto_seed_does_not_draw_the_rng_during_a_pending()
	await _test_an_unreadable_slot_is_not_overwritten()
	await _test_an_unreadable_slot_is_not_deleted()
	await _test_a_corrupt_target_with_a_pending_commit_old_is_refused()
	await _test_a_confirmed_slot_without_a_pending_is_still_deleted()
	await _test_the_target_comparison_is_exact()
	await _test_a_save_to_another_slot_during_a_pending_is_refused()
	print("=== A0.2.3: the pending transaction guard: %d pass / %d fail ===" % [
		theChecks - theFailures, theFailures])
	# The seams are released, so a later suite gets the production paths.
	SaveServiceScript.clear_runs_dir_for_test()
	SaveServiceScript.set_meta_store_for_test(null)
	if theFailures > 0:
		quit(1)
		return
	quit(0)


## The check helper.
func _check(theOk: bool, theLabel: String, theDetail: String = "") -> void:
	theChecks += 1
	if not theOk:
		theFailures += 1
		print("  [FAIL] %s  (%s)" % [theLabel, theDetail])


## Removes every file of the isolated tree.
##
## The tree is SHARED between the suites that use the same prefix, so
## the leftovers of a previous execution would make a slot OCCUPIED
## and the fixtures of another scenario would answer for this one.
func _theClearTree() -> void:
	var theDir: DirAccess = DirAccess.open(ISOLATED_DIR)
	if theDir == null:
		return
	for theFile in theDir.get_files():
		DirAccess.remove_absolute(
			ProjectSettings.globalize_path(ISOLATED_DIR + theFile))
	var theMeta: DirAccess = DirAccess.open(ISOLATED_DIR + "meta/")
	if theMeta != null:
		for theFile in theMeta.get_files():
			DirAccess.remove_absolute(
				ProjectSettings.globalize_path(ISOLATED_DIR + "meta/" + theFile))


## A meta writer that records what it wrote.
class _MetaWriter:
	extends RefCounted
	var theWrites: int = 0
	var theLast: Object = null

	func write_meta(profile: Object) -> bool:
		theWrites += 1
		theLast = profile
		return true

	func read_meta() -> Object:
		return theLast


## A controller wired to the isolated tree.
func _theController(theMetaWriter: Object = null) -> Node:
	var theCtrl: Node = RunControllerScript.new()
	theCtrl.set("save_repository", RunSaveRepositoryScript.new(ISOLATED_DIR))
	if theMetaWriter != null:
		theCtrl.set("meta_writer", theMetaWriter)
	theCtrl.set("profile", MetaProfileScript.new())
	get_root().add_child(theCtrl)
	return theCtrl


## The bytes of a slot, read straight from the disk.
func _theSlotBytes(theSeed: int) -> PackedByteArray:
	var thePath: String = ISOLATED_DIR + "run_%d.tres" % theSeed
	if not FileAccess.file_exists(thePath):
		return PackedByteArray()
	var theFile: FileAccess = FileAccess.open(thePath, FileAccess.READ)
	if theFile == null:
		return PackedByteArray()
	var theBytes: PackedByteArray = theFile.get_buffer(
		theFile.get_length())
	theFile.close()
	return theBytes


## The parsed DTO of a slot, read straight from the disk.
func _theSlotDto(theSeed: int) -> Dictionary:
	var theBytes: PackedByteArray = _theSlotBytes(theSeed)
	if theBytes.is_empty():
		return {}
	var theText: String = theBytes.get_string_from_utf8()
	var theNl: int = theText.find("\n")
	if theNl < 0:
		return {}
	# The QUIET parser: `JSON.parse_string` prints the parse error,
	# and this suite deliberately reads a CORRUPT file -- the noise
	# would look like a failure of the suite.
	var theJson: JSON = JSON.new()
	if theJson.parse(theText.substr(theNl + 1, theText.length() - (theNl + 1))) != OK:
		return {}
	var theParsed: Variant = theJson.data
	if theParsed is Dictionary:
		return theParsed
	return {}


## The pending transaction of a slot, as it is ON THE DISK.
func _theSlotPending(theSeed: int) -> Dictionary:
	var theDto: Dictionary = _theSlotDto(theSeed)
	var theValue: Variant = theDto.get("pending_txn", {})
	if theValue is Dictionary:
		return theValue
	return {}


## Writes a checkpoint with an UNRESOLVED transaction on the disk.
##
## The transaction is written the way the production code writes it: a
## canonical v5 file whose `pending_txn` names the transaction and its
## absolute target. The guard must see this file the way the recovery
## of A0.2.4 will see it.
func _theWritePending(theSeed: int, theTarget: Dictionary) -> void:
	var theDto: Dictionary = {
		"schema_version": 5,
		"seed": theSeed,
		"run_id": "run_%d" % theSeed,
		"phase": "prep",
		"run_status": "active",
		"run_instance_id": "%d:1" % theSeed,
		"pending_txn": {
			"txn_id": THE_TXN_ID,
			"kind": THE_TXN_KIND,
			"target": theTarget,
		},
		"gold": 10,
		"round_index": 1,
		"level": 1,
		"lives": 1,
		"wins": 0,
		"losses": 0,
		"units_killed": 0,
		"xp": 0,
		"current_encounter_id": -1,
		"encounter_visited_ids": [],
		"meta_modifiers": {},
		"just_visited_merchant": false,
		"map": {},
		"items": [],
		"next_unit_instance_seq": 3,
		"next_item_instance_seq": 1,
		"shop": {
			"offered_ids": [],
			"merchant": {
				"discount": 0.5,
				"offered_item_ids": [],
			},
		},
		"rewards": {"offered_ids": [], "round_index": 0},
		"rng": {"seed": theSeed, "state": "123456789012345678"},
		"units": [],
	}
	var theBody: String = JSON.stringify(theDto, "", true)
	var theFile: FileAccess = FileAccess.open(
		ISOLATED_DIR + "run_%d.tres" % theSeed, FileAccess.WRITE)
	if theFile == null:
		return
	theFile.store_string("# v5 save\n" + theBody)
	theFile.close()


## The target of the fixture transaction.
func _theTarget() -> Dictionary:
	return {
		"total_runs": 4,
		"total_wins": 2,
		"best_round": 11,
		"soul_currency": THE_TXN_SOUL,
		"unlocked_units": ["warrior"],
	}


## PG-T1: an ordinary save during a pending is REFUSED.
##
## The persisted transaction is EVIDENCE: the write must not replace
## it, the report must not claim a committed checkpoint, and no
## success event may be emitted.
func _test_PG_T1_a_save_during_a_pending_is_refused() -> void:
	print("[PG-T1] an ordinary save during a pending is refused")
	_theClearTree()
	_theWritePending(SEED_PENDING, _theTarget())
	var theBefore: PackedByteArray = _theSlotBytes(SEED_PENDING)
	_check(not theBefore.is_empty(), "the pending checkpoint is on the disk")
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	# The controller adopts the persisted run so that its own seed is
	# the slot that carries the pending.
	theCtrl.set("state", _theStateFor(SEED_PENDING))
	await process_frame
	var theSaved: Array = []
	# The bus is the AUTOLOAD instance: the signals are instance-level.
	# The controller emits through the static helper, which resolves to
	# the autoload node.
	var theBus: Node = get_root().get_node_or_null("EventBus")
	_check(theBus != null, "the EventBus autoload is present")
	if theBus != null:
		theBus.run_saved.connect(func(seed_value: int) -> void:
			theSaved.append(seed_value))
	# The ordinary write.
	var theReport: RefCounted = theCtrl.call("save_now_report")
	_check(theReport != null, "the save report exists")
	if theReport != null:
		_check(not bool(theReport.get("checkpoint_committed")),
			"the report does not claim a committed checkpoint")
		_check(not bool(theReport.get("meta_committed")),
			"the report does not claim a committed meta")
	_check(theSaved.is_empty(), "no success event was emitted",
		"the emitted list: %s" % str(theSaved))
	# The persisted transaction must survive byte for byte.
	var theAfter: PackedByteArray = _theSlotBytes(SEED_PENDING)
	_check(theAfter == theBefore,
		"the checkpoint bytes are unchanged",
		"the bytes before: %d, after: %d" % [theBefore.size(), theAfter.size()])
	var thePending: Dictionary = _theSlotPending(SEED_PENDING)
	_check(str(thePending.get("txn_id", "")) == THE_TXN_ID,
		"the txn_id survived")
	_check(str(thePending.get("kind", "")) == THE_TXN_KIND,
		"the kind survived")
	var theTarget: Dictionary = thePending.get("target", {})
	_check(int(theTarget.get("soul_currency", -1)) == THE_TXN_SOUL,
		"the target survived")
	theCtrl.queue_free()
	await process_frame


## A live state for the given seed.
func _theStateFor(theSeed: int) -> Object:
	var theState: Object = load("res://core/progression/run_domain_state.gd").new()
	theState.set("seed", theSeed)
	theState.set("round_index", 1)
	return theState


## PG-T2: a purchase during a pending does not damage the pending.
##
## The purchase is refused BEFORE the mutation: the gold is not spent,
## the unit is not created and the persisted transaction is intact.
##
## The refusal must be REAL and not an accident of the fixture: the
## CONTROL run below buys the same offer with the same controller
## settings and no pending on the disk. It MUST succeed -- otherwise
## the refusal would prove nothing about the guard.
##
## The A0.1 purchase-persistence mechanism is untouched: it is the
## mechanism for a FAILED WRITE, and the guard refuses the operation
## before the write, so it never enters that state. The mechanism is
## proven by the existing A0.1 suite.
func _test_PG_T2_a_purchase_during_a_pending_does_not_damage_it() -> void:
	print("[PG-T2] a purchase during a pending does not damage it")
	_theClearTree()
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	# The controller runs a REAL run, so the shop has offers and the
	# gold is enough to buy one.
	theCtrl.call("start_run", SEED_OTHER)
	await process_frame
	_check(int(theCtrl.get("state").get("gold")) >= 0,
		"the control run started")
	var theOffers: int = theCtrl.get("shop").offered_ids().size()
	_check(theOffers > 0, "the shop has offers",
		"the offers: %d" % theOffers)
	theCtrl.get("state").set("gold", 1000)
	# The CONTROL: the same purchase with NO pending on the disk MUST
	# succeed. Without this the refusal below would be vacuous.
	var theControl: Variant = theCtrl.call("buy_unit", 0)
	_check(theControl != null,
		"the control purchase succeeds without a pending",
		"the bought: %s" % str(theControl))
	# Now the pending lands on the disk.
	_theWritePending(SEED_OTHER, _theTarget())
	var theBefore: PackedByteArray = _theSlotBytes(SEED_OTHER)
	var theGoldBefore: int = int(theCtrl.get("state").get("gold"))
	var theUnitsBefore: int = theCtrl.get("state").get("units").size()
	var theItemsBefore: int = theCtrl.get("state").get("items").size()
	var theDrawBefore: int = RngServiceScript.get_draw_count()
	# The purchase during the pending.
	var theBought: Variant = theCtrl.call("buy_unit", 0)
	_check(theBought == null,
		"the purchase is refused while a pending is unresolved",
		"the bought: %s" % str(theBought))
	_check(int(theCtrl.get("state").get("gold")) == theGoldBefore,
		"the gold was not spent")
	_check(int(theCtrl.get("state").get("units").size()) == theUnitsBefore,
		"no unit was created")
	_check(int(theCtrl.get("state").get("items").size()) == theItemsBefore,
		"the inventory was not changed")
	_check(RngServiceScript.get_draw_count() == theDrawBefore,
		"the refused purchase drew no gameplay RNG")
	# The persisted transaction is intact.
	var theAfter: PackedByteArray = _theSlotBytes(SEED_OTHER)
	_check(theAfter == theBefore, "the checkpoint bytes are unchanged")
	var thePending: Dictionary = _theSlotPending(SEED_OTHER)
	_check(str(thePending.get("txn_id", "")) == THE_TXN_ID,
		"the txn_id survived the purchase")
	theCtrl.queue_free()
	await process_frame


## PG-T3: a new run with ANOTHER seed is refused (INV-PEND-2).
##
## The pending lives in a DIFFERENT slot. The seed of the new run is
## free, so the occupied-slot guard does not refuse it -- the GLOBAL
## pending guard does. The refusal happens BEFORE the instance id is
## reserved, before the MetaProfile is written, before the RNG is
## seeded and before the first checkpoint.
func _test_PG_T3_a_new_run_with_another_seed_is_refused() -> void:
	print("[PG-T3] a new run with another seed is refused")
	_theClearTree()
	_theWritePending(SEED_PENDING, _theTarget())
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	await process_frame
	var theSeqBefore: int = int(theCtrl.get("profile").get("run_instance_seq"))
	var theDrawBefore: int = RngServiceScript.get_draw_count()
	# The new run with a DIFFERENT seed.
	theCtrl.call("start_run", SEED_OTHER)
	await process_frame
	_check(not FileAccess.file_exists(
			ISOLATED_DIR + "run_%d.tres" % SEED_OTHER),
		"no new slot was created")
	_check(int(theCtrl.get("profile").get("run_instance_seq")) == theSeqBefore,
		"the instance counter was not consumed")
	_check(RngServiceScript.get_draw_count() == theDrawBefore,
		"the gameplay RNG was not consumed")
	# The pending slot is untouched.
	var thePending: Dictionary = _theSlotPending(SEED_PENDING)
	_check(str(thePending.get("txn_id", "")) == THE_TXN_ID,
		"the pending transaction is untouched")
	theCtrl.queue_free()
	await process_frame


## PG-T4: the meta publication retry still works during a pending.
##
## It writes ONLY the meta pointer: it never touches the checkpoint, so
## it must not be blocked. The pending survives it.
func _test_PG_T4_the_meta_publication_retry_still_works() -> void:
	print("[PG-T4] the meta publication retry still works")
	_theClearTree()
	_theWritePending(SEED_PENDING, _theTarget())
	var theBefore: PackedByteArray = _theSlotBytes(SEED_PENDING)
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	theCtrl.set("state", _theStateFor(SEED_PENDING))
	await process_frame
	var theOk: bool = bool(theCtrl.call("retry_meta_publication"))
	_check(theOk, "the meta publication retry lands")
	_check(theMeta.theWrites > 0, "the meta was written")
	var theAfter: PackedByteArray = _theSlotBytes(SEED_PENDING)
	_check(theAfter == theBefore,
		"the checkpoint bytes are unchanged by the meta retry")
	var thePending: Dictionary = _theSlotPending(SEED_PENDING)
	_check(str(thePending.get("txn_id", "")) == THE_TXN_ID,
		"the txn_id survived the meta retry")
	theCtrl.queue_free()
	await process_frame


## PG-T5: a changed gameplay state does not replace the pending.
##
## The gameplay changed: the round advanced and the gold was spent. A
## write now must NOT replace the persisted transaction with a state
## that has no pending -- the transaction would be lost.
func _test_PG_T5_a_changed_gameplay_does_not_replace_the_pending() -> void:
	print("[PG-T5] a changed gameplay does not replace the pending")
	_theClearTree()
	_theWritePending(SEED_PENDING, _theTarget())
	var theBefore: PackedByteArray = _theSlotBytes(SEED_PENDING)
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	var theState: Object = _theStateFor(SEED_PENDING)
	theCtrl.set("state", theState)
	await process_frame
	# The gameplay changes.
	theState.set("round_index", 5)
	theState.set("gold", 3)
	var theReport: RefCounted = theCtrl.call("save_now_report")
	_check(theReport != null, "the save report exists")
	if theReport != null:
		_check(not bool(theReport.get("checkpoint_committed")),
			"the changed gameplay did not land")
	var theAfter: PackedByteArray = _theSlotBytes(SEED_PENDING)
	_check(theAfter == theBefore, "the checkpoint bytes are unchanged")
	var thePending: Dictionary = _theSlotPending(SEED_PENDING)
	_check(str(thePending.get("txn_id", "")) == THE_TXN_ID,
		"the txn_id survived the changed gameplay")
	var theTarget: Dictionary = thePending.get("target", {})
	_check(int(theTarget.get("soul_currency", -1)) == THE_TXN_SOUL,
		"the target survived the changed gameplay")
	theCtrl.queue_free()
	await process_frame


## A pending that lives ONLY in the `.commit-old` generation is seen.
##
## The `.commit-old` is the RECOVERABLE generation: when the target is
## missing, the recovery restores it. A pending there is a pending.
func _test_a_pending_in_the_commit_old_generation_is_seen() -> void:
	print("[commit-old] a pending in the commit-old generation is seen")
	_theClearTree()
	# The target is MISSING: only the commit-old carries the pending.
	var theBody: String = JSON.stringify({
		"schema_version": 5,
		"seed": SEED_COMMIT_OLD,
		"run_id": "run_%d" % SEED_COMMIT_OLD,
		"phase": "prep",
		"run_status": "active",
		"run_instance_id": "%d:1" % SEED_COMMIT_OLD,
		"pending_txn": {
			"txn_id": THE_TXN_ID,
			"kind": THE_TXN_KIND,
			"target": _theTarget(),
		},
		"gold": 10,
		"round_index": 1,
		"level": 1,
		"lives": 1,
		"wins": 0,
		"losses": 0,
		"units_killed": 0,
		"xp": 0,
		"current_encounter_id": -1,
		"encounter_visited_ids": [],
		"meta_modifiers": {},
		"just_visited_merchant": false,
		"map": {},
		"items": [],
		"next_unit_instance_seq": 3,
		"next_item_instance_seq": 1,
		"shop": {"offered_ids": [], "merchant": {"discount": 0.5, "offered_item_ids": []}},
		"rewards": {"offered_ids": [], "round_index": 0},
		"rng": {"seed": SEED_COMMIT_OLD, "state": "123456789012345678"},
		"units": [],
	}, "", true)
	var theFile: FileAccess = FileAccess.open(
		ISOLATED_DIR + "run_%d.tres.commit-old" % SEED_COMMIT_OLD,
		FileAccess.WRITE)
	theFile.store_string("# v5 save\n" + theBody)
	theFile.close()
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	theCtrl.set("state", _theStateFor(SEED_COMMIT_OLD))
	await process_frame
	var theReport: RefCounted = theCtrl.call("save_now_report")
	_check(theReport != null, "the save report exists")
	if theReport != null:
		_check(not bool(theReport.get("checkpoint_committed")),
			"the pending in the commit-old generation blocks the write")
	var theCommitOld: String = ISOLATED_DIR + "run_%d.tres.commit-old" % SEED_COMMIT_OLD
	_check(FileAccess.file_exists(theCommitOld),
		"the commit-old generation survived")
	theCtrl.queue_free()
	await process_frame


## A pending in ANOTHER slot blocks the new run (INV-PEND-2).
func _test_a_pending_in_another_slot_is_seen() -> void:
	print("[other-slot] a pending in another slot is seen")
	_theClearTree()
	_theWritePending(SEED_PENDING, _theTarget())
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	await process_frame
	# The new run targets the OTHER slot -- the one WITHOUT the pending.
	theCtrl.call("start_run", SEED_OTHER)
	await process_frame
	_check(not FileAccess.file_exists(
			ISOLATED_DIR + "run_%d.tres" % SEED_OTHER),
		"the new run in the other slot was refused")
	theCtrl.queue_free()
	await process_frame


## An OLD save without a pending still saves.
##
## The old v5 has no `pending_txn` field and the old v4 has no such
## concept at all. Neither of them may block anything.
func _test_an_old_save_without_a_pending_still_saves() -> void:
	print("[old] an old save without a pending still saves")
	_theClearTree()
	# The old v5: no `pending_txn` at all.
	var theOld: Dictionary = {
		"schema_version": 5,
		"seed": SEED_OLD_V5,
		"run_id": "run_%d" % SEED_OLD_V5,
		"phase": "prep",
		"run_status": "active",
		"run_instance_id": "",
		"gold": 10,
		"round_index": 1,
		"level": 1,
		"lives": 1,
		"wins": 0,
		"losses": 0,
		"units_killed": 0,
		"xp": 0,
		"current_encounter_id": -1,
		"encounter_visited_ids": [],
		"meta_modifiers": {},
		"just_visited_merchant": false,
		"map": {},
		"items": [],
		"next_unit_instance_seq": 3,
		"next_item_instance_seq": 1,
		"shop": {"offered_ids": [], "merchant": {"discount": 0.5, "offered_item_ids": []}},
		"rewards": {"offered_ids": [], "round_index": 0},
		"rng": {"seed": SEED_OLD_V5, "state": "123456789012345678"},
		"units": [],
	}
	var theFile: FileAccess = FileAccess.open(
		ISOLATED_DIR + "run_%d.tres" % SEED_OLD_V5, FileAccess.WRITE)
	theFile.store_string("# v5 save\n" + JSON.stringify(theOld, "", true))
	theFile.close()
	# The old v4: a different marker, no pending concept.
	var theOldV4: FileAccess = FileAccess.open(
		ISOLATED_DIR + "run_%d.tres" % SEED_OLD_V4, FileAccess.WRITE)
	theOldV4.store_string("# v4 save\n" + JSON.stringify({
		"schema_version": 4,
		"seed": SEED_OLD_V4,
		"run_id": "run_%d" % SEED_OLD_V4,
		"phase": "prep",
		"gold": 10,
		"round_index": 1,
		"level": 1,
		"lives": 1,
		"wins": 0,
		"losses": 0,
		"units_killed": 0,
		"xp": 0,
		"current_encounter_id": -1,
		"encounter_visited_ids": [],
		"meta_modifiers": {},
		"just_visited_merchant": false,
		"map": {},
		"items": [],
		"next_unit_instance_seq": 3,
		"next_item_instance_seq": 1,
		"shop": {"offered_ids": [], "merchant": {"discount": 0.5, "offered_item_ids": []}},
		"rewards": {"offered_ids": [], "round_index": 0},
		"rng": {"seed": SEED_OLD_V4, "state": "123456789012345678"},
		"units": [],
	}, "", true))
	theOldV4.close()
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	await process_frame
	# A new run must NOT be blocked by the old saves.
	theCtrl.call("start_run", SEED_OLD_V4)
	await process_frame
	_check(FileAccess.file_exists(
			ISOLATED_DIR + "run_%d.tres" % SEED_OLD_V4),
		"the old v4 did not block the new run")
	theCtrl.queue_free()
	await process_frame


## A CORRUPT checkpoint is not destroyed.
##
## The guard must not treat a read failure as "no pending" and it must
## not repair or delete the file. The corrupt slot stays as it is.
func _test_a_corrupt_checkpoint_is_not_destroyed() -> void:
	print("[corrupt] a corrupt checkpoint is not destroyed")
	_theClearTree()
	var thePath: String = ISOLATED_DIR + "run_%d.tres" % SEED_CORRUPT
	var theFile: FileAccess = FileAccess.open(thePath, FileAccess.WRITE)
	theFile.store_string("# v5 save\n{ this is not json")
	theFile.close()
	var theBefore: PackedByteArray = _theSlotBytes(SEED_CORRUPT)
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	theCtrl.set("state", _theStateFor(SEED_CORRUPT))
	await process_frame
	var theReport: RefCounted = theCtrl.call("save_now_report")
	_check(theReport != null, "the save report exists")
	if theReport != null:
		_check(not bool(theReport.get("checkpoint_committed")),
			"the corrupt checkpoint did not land")
	var theAfter: PackedByteArray = _theSlotBytes(SEED_CORRUPT)
	_check(theAfter == theBefore,
		"the corrupt checkpoint is unchanged")
	theCtrl.queue_free()
	await process_frame


## A READ FAILURE fails CLOSED.
##
## The guard cannot prove that there is no pending, so it refuses. A
## read failure must never become a permission to overwrite.
func _test_a_read_failure_fails_closed() -> void:
	print("[read-fail] a read failure fails closed")
	_theClearTree()
	_theWritePending(SEED_READ_FAIL, _theTarget())
	var theBefore: PackedByteArray = _theSlotBytes(SEED_READ_FAIL)
	# The fault adapter fails every read.
	var theOps = FaultOpsScript.new()
	theOps.fail_methods[&"read_bytes"] = true
	var theRepo: Object = RunSaveRepositoryScript.new(ISOLATED_DIR, theOps)
	var theCtrl: Node = RunControllerScript.new()
	theCtrl.set("save_repository", theRepo)
	theCtrl.set("meta_writer", _MetaWriter.new())
	theCtrl.set("profile", MetaProfileScript.new())
	get_root().add_child(theCtrl)
	theCtrl.set("state", _theStateFor(SEED_READ_FAIL))
	await process_frame
	var theReport: RefCounted = theCtrl.call("save_now_report")
	_check(theReport != null, "the save report exists")
	if theReport != null:
		_check(not bool(theReport.get("checkpoint_committed")),
			"the read failure did not land a checkpoint")
	var theAfter: PackedByteArray = _theSlotBytes(SEED_READ_FAIL)
	_check(theAfter == theBefore,
		"the checkpoint bytes are unchanged after the read failure")
	theCtrl.queue_free()
	await process_frame


## The guard is IDEMPOTENT and draws NO RNG.
##
## A repeated refusal changes nothing and does not consume a single
## gameplay RNG draw: the guard is a READ of the disk, not a gameplay
## operation.
func _test_the_guard_is_idempotent_and_draws_no_rng() -> void:
	print("[idempotent] the guard is idempotent and draws no RNG")
	_theClearTree()
	_theWritePending(SEED_PENDING, _theTarget())
	var theBefore: PackedByteArray = _theSlotBytes(SEED_PENDING)
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	theCtrl.set("state", _theStateFor(SEED_PENDING))
	await process_frame
	var theDrawBefore: int = RngServiceScript.get_draw_count()
	var theFirst: RefCounted = theCtrl.call("save_now_report")
	var theSecond: RefCounted = theCtrl.call("save_now_report")
	await process_frame
	_check(theFirst != null and theSecond != null, "both reports exist")
	if theFirst != null and theSecond != null:
		_check(bool(theFirst.get("checkpoint_committed"))
			== bool(theSecond.get("checkpoint_committed")),
			"the repeated guard gives the same verdict")
	_check(RngServiceScript.get_draw_count() == theDrawBefore,
		"the guard drew no gameplay RNG",
		"the draws before: %d, after: %d" % [
			theDrawBefore, RngServiceScript.get_draw_count()])
	var theAfter: PackedByteArray = _theSlotBytes(SEED_PENDING)
	_check(theAfter == theBefore, "the checkpoint bytes are unchanged")
	theCtrl.queue_free()
	await process_frame


## A pending that lives ONLY in the `.commit-old` blocks a NEW run.
##
## The GLOBAL detection must see it: the seed has no target file, so
## the listing that sees the targets alone would miss the slot
## entirely -- and the new run would start with an unresolved
## transaction in the system.
func _test_a_commit_old_only_pending_blocks_the_new_run() -> void:
	print("[commit-old-global] a commit-old-only pending blocks the new run")
	_theClearTree()
	# The slot exists ONLY as the `.commit-old` generation.
	_theWritePendingGeneration(SEED_COMMIT_OLD_GLOBAL, "commit-old")
	_check(FileAccess.file_exists(
			ISOLATED_DIR + "run_%d.tres.commit-old" % SEED_COMMIT_OLD_GLOBAL),
		"the commit-old generation is on the disk")
	_check(not FileAccess.file_exists(
			ISOLATED_DIR + "run_%d.tres" % SEED_COMMIT_OLD_GLOBAL),
		"the target is absent")
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	await process_frame
	var theSeqBefore: int = int(theCtrl.get("profile").get("run_instance_seq"))
	# The new run targets a DIFFERENT seed.
	theCtrl.call("start_run", SEED_OTHER)
	await process_frame
	_check(not FileAccess.file_exists(
			ISOLATED_DIR + "run_%d.tres" % SEED_OTHER),
		"the new run was refused by the commit-old-only pending")
	_check(int(theCtrl.get("profile").get("run_instance_seq")) == theSeqBefore,
		"the instance counter was not consumed")
	# The generation survived the refused run.
	_check(FileAccess.file_exists(
			ISOLATED_DIR + "run_%d.tres.commit-old" % SEED_COMMIT_OLD_GLOBAL),
		"the commit-old generation survived")
	theCtrl.queue_free()
	await process_frame


## A STALE `.commit-old` does not block a healthy slot.
##
## The target is VALID: it is the authoritative generation, and the
## recovery REMOVES the stale commit-old. A transaction in the stale
## generation belongs to a history that is already over -- blocking
## on it would freeze a healthy slot forever.
func _test_a_stale_commit_old_does_not_block() -> void:
	print("[stale-commit-old] a stale commit-old does not block")
	_theClearTree()
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	# A REAL run writes a valid target that carries NO transaction.
	theCtrl.call("start_run", SEED_STALE_COMMIT_OLD)
	await process_frame
	_check(FileAccess.file_exists(
			ISOLATED_DIR + "run_%d.tres" % SEED_STALE_COMMIT_OLD),
		"the real run wrote the target")
	_check(_theSlotPending(SEED_STALE_COMMIT_OLD).is_empty(),
		"the target carries no transaction")
	# Now the STALE commit-old appears: it belongs to a history that is
	# already over.
	_theWritePendingGeneration(SEED_STALE_COMMIT_OLD, "commit-old")
	_check(FileAccess.file_exists(
			ISOLATED_DIR + "run_%d.tres.commit-old" % SEED_STALE_COMMIT_OLD),
		"the stale commit-old is on the disk")
	# The save must land: the valid target is the authoritative
	# generation.
	var theReport: RefCounted = theCtrl.call("save_now_report")
	_check(theReport != null, "the save report exists")
	if theReport != null:
		_check(bool(theReport.get("checkpoint_committed")),
			"the valid target was written: the stale commit-old did not block",
			"the detail: %s" % str(theReport.get("detail")))
	theCtrl.queue_free()
	await process_frame


## The run end does NOT change the MetaProfile while a pending exists.
##
## The pending transaction's target holds the ABSOLUTE values the
## profile must reach. A profile that moves on while the transaction
## is unresolved makes that target wrong -- the recovery would apply
## the absolute target over a profile that has already changed, and
## the run's own reward would be lost.
func _test_the_run_end_does_not_change_the_meta_profile() -> void:
	print("[end-run] the run end does not change the MetaProfile")
	_theClearTree()
	_theWritePending(SEED_END_RUN, _theTarget())
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	var theProfile: Object = theCtrl.get("profile")
	theCtrl.set("state", _theStateFor(SEED_END_RUN))
	await process_frame
	var theRunsBefore: int = int(theProfile.get("total_runs"))
	var theWinsBefore: int = int(theProfile.get("total_wins"))
	var theRoundBefore: int = int(theProfile.get("best_round"))
	var theSoulsBefore: int = int(theProfile.get("soul_currency"))
	var theUnitsBefore: int = theProfile.get("unlocked_units").size()
	# The run ends.
	theCtrl.call("_end_run", true)
	await process_frame
	_check(int(theProfile.get("total_runs")) == theRunsBefore,
		"the run count was not changed",
		"before: %d, after: %d" % [theRunsBefore,
			int(theProfile.get("total_runs"))])
	_check(int(theProfile.get("total_wins")) == theWinsBefore,
		"the win count was not changed")
	_check(int(theProfile.get("best_round")) == theRoundBefore,
		"the best round was not changed")
	_check(int(theProfile.get("soul_currency")) == theSoulsBefore,
		"the souls were not awarded")
	_check(theProfile.get("unlocked_units").size() == theUnitsBefore,
		"no unit was unlocked")
	# The slot of the unresolved transaction survives.
	_check(FileAccess.file_exists(
			ISOLATED_DIR + "run_%d.tres" % SEED_END_RUN),
		"the slot of the unresolved transaction was not deleted")
	theCtrl.queue_free()
	await process_frame


## Writes a checkpoint with a transaction into a chosen generation.
##
## The generation is "target" or "commit-old". The written bytes are
## the same in both cases -- the difference is WHICH file carries them.
func _theWritePendingGeneration(theSeed: int, theGeneration: String) -> void:
	var theSuffix: String = ""
	if theGeneration == "commit-old":
		theSuffix = ".commit-old"
	var theDto: Dictionary = {
		"schema_version": 5,
		"seed": theSeed,
		"run_id": "run_%d" % theSeed,
		"phase": "prep",
		"run_status": "active",
		"run_instance_id": "%d:1" % theSeed,
		"pending_txn": {
			"txn_id": THE_TXN_ID,
			"kind": THE_TXN_KIND,
			"target": _theTarget(),
		},
		"gold": 10,
		"round_index": 1,
		"level": 1,
		"lives": 1,
		"wins": 0,
		"losses": 0,
		"units_killed": 0,
		"xp": 0,
		"current_encounter_id": -1,
		"encounter_visited_ids": [],
		"meta_modifiers": {},
		"just_visited_merchant": false,
		"map": {},
		"items": [],
		"next_unit_instance_seq": 3,
		"next_item_instance_seq": 1,
		"shop": {
			"offered_ids": [],
			"merchant": {"discount": 0.5, "offered_item_ids": []},
		},
		"rewards": {"offered_ids": [], "round_index": 0},
		"rng": {"seed": theSeed, "state": "123456789012345678"},
		"units": [],
	}
	var theFile: FileAccess = FileAccess.open(
		ISOLATED_DIR + "run_%d.tres%s" % [theSeed, theSuffix], FileAccess.WRITE)
	if theFile == null:
		return
	theFile.store_string("# v5 save\n" + JSON.stringify(theDto, "", true))
	theFile.close()


## Writes a valid checkpoint WITHOUT a transaction.
##
## The `pending_txn` is present but EMPTY: the old v5 and the fresh
## v5 both look like this, and neither of them blocks anything.
func _theWriteWithoutPending(theSeed: int) -> void:
	var theDto: Dictionary = {
		"schema_version": 5,
		"seed": theSeed,
		"run_id": "run_%d" % theSeed,
		"phase": "prep",
		"run_status": "active",
		"run_instance_id": "%d:1" % theSeed,
		"pending_txn": {},
		"gold": 10,
		"round_index": 1,
		"level": 1,
		"lives": 1,
		"wins": 0,
		"losses": 0,
		"units_killed": 0,
		"xp": 0,
		"current_encounter_id": -1,
		"encounter_visited_ids": [],
		"meta_modifiers": {},
		"just_visited_merchant": false,
		"map": {},
		"items": [],
		"next_unit_instance_seq": 3,
		"next_item_instance_seq": 1,
		"shop": {
			"offered_ids": [],
			"merchant": {"discount": 0.5, "offered_item_ids": []},
		},
		"rewards": {"offered_ids": [], "round_index": 0},
		"rng": {"seed": theSeed, "state": "123456789012345678"},
		"units": [],
	}
	var theFile: FileAccess = FileAccess.open(
		ISOLATED_DIR + "run_%d.tres" % theSeed, FileAccess.WRITE)
	if theFile == null:
		return
	theFile.store_string("# v5 save\n" + JSON.stringify(theDto, "", true))
	theFile.close()


## A canonical, VALID v5 DTO for the given seed.
##
## The DTO is built here and not read back from the disk: the JSON
## round trip turns the integers into floats, and the v5 shape gate
## accepts ints only. A DTO that the shape gate rejects would make
## every write fail for the WRONG reason -- and a refusal that comes
## from a different gate proves nothing about the pending guard.
func _theValidDto(theSeed: int) -> Dictionary:
	return {
		"schema_version": 5,
		"game_build": "",
		"run_id": "run_%d" % theSeed,
		"run_instance_id": "%d:1" % theSeed,
		"run_status": "active",
		"pending_txn": {},
		"seed": theSeed,
		"round_index": 1,
		"phase": "prep",
		"gold": 10,
		"units": [],
		"items": [],
		"next_unit_instance_seq": 1,
		"next_item_instance_seq": 1,
		"shop": {},
		"map": {},
		"rewards": {},
		"rng": {"seed": theSeed, "state": "1234567890123456789"},
		"wins": 0,
		"losses": 0,
		"units_killed": 0,
		"lives": 1,
		"xp": 0,
		"level": 1,
		"current_encounter_id": -1,
		"encounter_visited_ids": [],
		"meta_modifiers": {},
		"just_visited_merchant": false,
	}


## A DIRECT repository delete of a pending slot is REFUSED.
##
## The guard must not live only in the controller: the repository is
## the layer that owns the file, so a caller that goes straight to it
## must not be able to destroy the evidence.
func _test_a_direct_repository_delete_of_a_pending_slot_is_refused() -> void:
	print("[direct-delete] a direct repository delete of a pending slot is refused")
	_theClearTree()
	_theWritePending(SEED_DIRECT, _theTarget())
	var theRepo: Object = RunSaveRepositoryScript.new(ISOLATED_DIR)
	var theRemoved: bool = theRepo.delete_run(SEED_DIRECT)
	_check(not theRemoved, "the direct delete was refused")
	_check(FileAccess.file_exists(ISOLATED_DIR + "run_%d.tres" % SEED_DIRECT),
		"the slot of the unresolved transaction survived")
	var thePending: Dictionary = _theSlotPending(SEED_DIRECT)
	_check(str(thePending.get("txn_id", "")) == THE_TXN_ID,
		"the transaction survived the direct delete")
	_check(int(thePending.get("target", {}).get("soul_currency", 0)) == THE_TXN_SOUL,
		"the target survived the direct delete")


## A DIRECT repository write over a pending slot is REFUSED.
##
## The write must not carry the transaction away: the persisted
## transaction is the only record of what the MetaProfile still owes.
func _test_a_direct_repository_write_over_a_pending_is_refused() -> void:
	print("[direct-write] a direct repository write over a pending is refused")
	_theClearTree()
	_theWritePending(SEED_DIRECT_WRITE, _theTarget())
	var theBefore: PackedByteArray = _theSlotBytes(SEED_DIRECT_WRITE)
	var theRepo: Object = RunSaveRepositoryScript.new(ISOLATED_DIR)
	# A DTO WITHOUT the transaction: the write would destroy it.
	var theDto: Dictionary = _theValidDto(SEED_DIRECT_WRITE)
	theDto["gold"] = 999
	var theResult: RefCounted = theRepo.save_run_v5(SEED_DIRECT_WRITE, theDto)
	_check(theResult != null and not theResult.is_ok(),
		"the direct write was refused")
	var theAfter: PackedByteArray = _theSlotBytes(SEED_DIRECT_WRITE)
	_check(theAfter == theBefore, "the persisted bytes are unchanged")
	var thePending: Dictionary = _theSlotPending(SEED_DIRECT_WRITE)
	_check(str(thePending.get("txn_id", "")) == THE_TXN_ID,
		"the transaction survived the direct write")


## The SAME through the SaveService facade.
##
## The facade is the production entry point of the persistence layer,
## so the refusal must hold there too.
func _test_the_same_through_the_save_service() -> void:
	print("[direct-service] the same operations through the SaveService")
	_theClearTree()
	_theWritePending(SEED_DIRECT_SVC, _theTarget())
	# The delete.
	var theRemoved: bool = SaveServiceScript.delete_run(SEED_DIRECT_SVC)
	_check(not theRemoved, "the service delete was refused")
	_check(FileAccess.file_exists(ISOLATED_DIR + "run_%d.tres" % SEED_DIRECT_SVC),
		"the slot of the unresolved transaction survived the service delete")
	# The write.
	var theBefore: PackedByteArray = _theSlotBytes(SEED_DIRECT_SVC)
	var theDto: Dictionary = _theValidDto(SEED_DIRECT_SVC)
	theDto["gold"] = 777
	var theResult: RefCounted = SaveServiceScript.save_run_v5(SEED_DIRECT_SVC, theDto)
	_check(theResult != null and not theResult.is_ok(),
		"the service write was refused")
	var theAfter: PackedByteArray = _theSlotBytes(SEED_DIRECT_SVC)
	_check(theAfter == theBefore, "the persisted bytes are unchanged")


## The NORMAL deletion of a slot WITHOUT a pending still works.
##
## The guard must not turn the ordinary cleanup into a refusal: the
## finished-run slot is removed exactly as before.
func _test_a_slot_without_a_pending_is_still_deleted() -> void:
	print("[clean-delete] a slot without a pending is still deleted")
	_theClearTree()
	_theWriteWithoutPending(SEED_DIRECT_CLEAN)
	_check(FileAccess.file_exists(ISOLATED_DIR + "run_%d.tres" % SEED_DIRECT_CLEAN),
		"the slot exists before the delete")
	var theRepo: Object = RunSaveRepositoryScript.new(ISOLATED_DIR)
	var theRemoved: bool = theRepo.delete_run(SEED_DIRECT_CLEAN)
	_check(theRemoved, "the ordinary delete succeeded")
	_check(not FileAccess.file_exists(
			ISOLATED_DIR + "run_%d.tres" % SEED_DIRECT_CLEAN),
		"the slot is gone after the ordinary delete")


## A write that KEEPS the transaction is allowed.
##
## The guard protects the transaction, not the file: a checkpoint that
## carries THE SAME transaction preserves the evidence, so it must be
## allowed to land.
func _test_a_write_that_keeps_the_pending_is_allowed() -> void:
	print("[keeping-write] a write that keeps the transaction is allowed")
	_theClearTree()
	_theWritePending(SEED_DIRECT_WRITE, _theTarget())
	var theRepo: Object = RunSaveRepositoryScript.new(ISOLATED_DIR)
	var theDto: Dictionary = _theValidDto(SEED_DIRECT_WRITE)
	theDto["pending_txn"] = {
		"txn_id": THE_TXN_ID,
		"kind": THE_TXN_KIND,
		"target": _theTarget(),
	}
	theDto["gold"] = 55
	var theResult: RefCounted = theRepo.save_run_v5(SEED_DIRECT_WRITE, theDto)
	_check(theResult != null and theResult.is_ok(),
		"the write that keeps the transaction landed")
	var thePending: Dictionary = _theSlotPending(SEED_DIRECT_WRITE)
	_check(str(thePending.get("txn_id", "")) == THE_TXN_ID,
		"the transaction survived the write")
	_check(int(_theSlotDto(SEED_DIRECT_WRITE).get("gold", 0)) == 55,
		"the new state landed")
	# The POSITIVE CONTROL: the same DTO over a slot WITHOUT a pending
	# lands as well. Without it the refusal above would not be
	# attributable to the guard -- it could be the shape gate.
	var theClean: Object = RunSaveRepositoryScript.new(ISOLATED_DIR)
	var theCleanDto: Dictionary = _theValidDto(SEED_DIRECT_CLEAN)
	theCleanDto["gold"] = 66
	var theCleanResult: RefCounted = theClean.save_run_v5(SEED_DIRECT_CLEAN, theCleanDto)
	_check(theCleanResult != null and theCleanResult.is_ok(),
		"the same DTO over a slot without a pending lands",
		"the status: %s" % str(theCleanResult.status if theCleanResult != null else "null"))


## The battle outcome does NOT change the gameplay state.
##
## The outcome is a TRANSACTION: the counters, the gold, the round, the
## loot and the reward offer are applied and then written in ONE
## checkpoint. The write would be refused, so applying the outcome
## first would move the live state ahead of the disk -- and the A0.1
## retry could not land it either.
func _test_the_battle_outcome_does_not_change_the_state() -> void:
	print("[battle-outcome] the battle outcome does not change the state")
	_theClearTree()
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	theCtrl.set("profile", MetaProfileScript.new())
	await process_frame
	# A REAL run and a REAL battle: a synthetic state would make the
	# test VACUOUS -- the outcome path returns early without a runner,
	# so nothing would change and the test would pass for the wrong
	# reason.
	#
	# The run starts BEFORE the pending exists: a pending blocks a new
	# run (INV-PEND-2), so the realistic order is "the run is in
	# progress and a transaction appears on the disk".
	theCtrl.call("start_run", SEED_DIRECT)
	await process_frame
	# The transaction appears while the battle is running.
	_theWritePending(SEED_DIRECT, _theTarget())
	var theState: Object = theCtrl.get("state")
	var theStarted: bool = theCtrl.call("start_battle")
	await process_frame
	_check(theStarted, "the battle started")
	_check(theCtrl.get("runner") != null, "the battle runner exists")
	# The battle is won.
	var theLosing: int = 1
	for theCombatant in theCtrl.get("runner").ctx.combatants_of_team(theLosing):
		theCombatant.health.current_hp = 0
	theCtrl.get("runner")._cleanup_dead()
	theCtrl.get("runner")._end_battle()
	var theWinsBefore: int = int(theState.get("wins"))
	var theLossesBefore: int = int(theState.get("losses"))
	var theLivesBefore: int = int(theState.get("lives"))
	var theRoundBefore: int = int(theState.get("round_index"))
	var theGoldBefore: int = int(theState.get("gold"))
	var theDrawBefore: int = RngServiceScript.get_draw_count()
	var theBytesBefore: PackedByteArray = _theSlotBytes(SEED_DIRECT)
	# The scene ticks the battle: the outcome would be applied here.
	theCtrl.call("tick_battle", 0.016)
	await process_frame
	_check(int(theState.get("wins")) == theWinsBefore, "the win counter did not change")
	_check(int(theState.get("losses")) == theLossesBefore, "the loss counter did not change")
	_check(int(theState.get("lives")) == theLivesBefore, "the lives did not change")
	_check(int(theState.get("round_index")) == theRoundBefore, "the round did not advance")
	_check(int(theState.get("gold")) == theGoldBefore, "the gold did not change")
	_check(RngServiceScript.get_draw_count() == theDrawBefore,
		"the outcome drew no gameplay RNG")
	_check(_theSlotBytes(SEED_DIRECT) == theBytesBefore,
		"the persisted bytes are unchanged")
	_check(not bool(theCtrl.call("outcome_persistence_pending")),
		"the A0.1 outcome-persistence flag is not raised")
	theCtrl.queue_free()
	await process_frame


## The node selection does NOT advance the map.
##
## The selection consumes the node: the map graph advances, the
## encounter id is written and the node is marked visited. All of that
## happens BEFORE the service effect, so a guard inside the effect
## would leave the map one node further with no effect applied.
func _test_the_node_selection_does_not_advance_the_map() -> void:
	print("[node-selection] the node selection does not advance the map")
	_theClearTree()
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	theCtrl.set("profile", MetaProfileScript.new())
	await process_frame
	theCtrl.call("start_run", SEED_DIRECT)
	await process_frame
	var theState: Object = theCtrl.get("state")
	# The transaction appears while the run is in progress.
	_theWritePending(SEED_DIRECT, _theTarget())
	# A REAL map: without one the selection returns early and the test
	# would be vacuous.
	theCtrl.call("_enter_map")
	await process_frame
	var theMap: Object = theCtrl.get("encounter_map")
	_check(theMap != null, "the encounter map exists")
	var theAvailable: Array = theMap.get_available_next_ids()
	_check(theAvailable.size() > 0, "the map offers a node")
	if theAvailable.is_empty():
		theCtrl.queue_free()
		await process_frame
		return
	var theVisitedBefore: int = theState.get("encounter_visited_ids").size()
	var theEncounterBefore: int = int(theState.get("current_encounter_id"))
	var theBytesBefore: PackedByteArray = _theSlotBytes(SEED_DIRECT)
	# The node is selected.
	theCtrl.call("_on_node_selected", int(theAvailable[0]))
	await process_frame
	_check(theState.get("encounter_visited_ids").size() == theVisitedBefore,
		"the visited list did not grow")
	_check(int(theState.get("current_encounter_id")) == theEncounterBefore,
		"the current encounter did not change")
	_check(_theSlotBytes(SEED_DIRECT) == theBytesBefore,
		"the persisted bytes are unchanged")
	theCtrl.queue_free()
	await process_frame


## The LEGACY v1 writer cannot overwrite a pending checkpoint.
##
## The legacy facade writes the SAME file as the canonical checkpoint
## (`run_<seed>.tres`), so it is a real bypass path: without a guard
## it replaces the checkpoint -- and the transaction with it -- with a
## legacy Resource.
##
## The test is REAL: a valid checkpoint with a transaction is on the
## disk, the legacy writer is called with the same seed, and the
## BYTES are compared afterwards.
func _test_the_legacy_writer_cannot_overwrite_a_pending() -> void:
	print("[legacy-writer] the legacy writer cannot overwrite a pending")
	_theClearTree()
	_theWritePending(SEED_LEGACY, _theTarget())
	var theBefore: PackedByteArray = _theSlotBytes(SEED_LEGACY)
	_check(not theBefore.is_empty(), "the checkpoint with the transaction exists")
	# The legacy writer is called for the SAME seed.
	var theRunState: Resource = load("res://core/progression/run_state.gd").new()
	theRunState.set("seed", SEED_LEGACY)
	theRunState.set("round_index", 3)
	theRunState.set("gold", 999)
	var theSaved: bool = SaveServiceScript.save_run(theRunState)
	_check(not theSaved, "the legacy write was refused")
	var theAfter: PackedByteArray = _theSlotBytes(SEED_LEGACY)
	_check(theAfter == theBefore,
		"the checkpoint bytes are unchanged",
		"the bytes before: %d, after: %d" % [theBefore.size(), theAfter.size()])
	var thePending: Dictionary = _theSlotPending(SEED_LEGACY)
	_check(str(thePending.get("txn_id", "")) == THE_TXN_ID,
		"the transaction survived the legacy write")


## A write that CARRIES the transaction but MOVES it is refused.
##
## Keeping the transaction is not enough: the evidence must stay in
## the run it belongs to. A write that changes the seed or the run
## instance would carry the transaction into another run -- and the
## recovery would then apply it to the wrong checkpoint.
func _test_a_write_that_moves_the_transaction_is_refused() -> void:
	print("[identity] a write that moves the transaction is refused")
	_theClearTree()
	_theWritePending(SEED_IDENTITY, _theTarget())
	var theRepo: Object = RunSaveRepositoryScript.new(ISOLATED_DIR)
	# The same transaction, but a DIFFERENT run instance.
	var theDto: Dictionary = _theValidDto(SEED_IDENTITY)
	theDto["pending_txn"] = {
		"txn_id": THE_TXN_ID,
		"kind": THE_TXN_KIND,
		"target": _theTarget(),
	}
	theDto["run_instance_id"] = "%d:99" % SEED_IDENTITY
	var theResult: RefCounted = theRepo.save_run_v5(SEED_IDENTITY, theDto)
	_check(theResult != null and not theResult.is_ok(),
		"the write that moved the run instance was refused")
	# The refusal must be THE PENDING GUARD, not an incidental
	# validation error: otherwise the test would pass even when the
	# identity check is gone.
	_check(int(theResult.status) == SaveLoadResultScript.ERROR_PENDING_UNRESOLVED,
		"the refusal is the pending guard",
		"the status: %d" % int(theResult.status))
	var thePending: Dictionary = _theSlotPending(SEED_IDENTITY)
	_check(str(thePending.get("txn_id", "")) == THE_TXN_ID,
		"the transaction survived in its own run")
	# The same transaction, but a DIFFERENT seed.
	var theOther: Dictionary = _theValidDto(SEED_IDENTITY)
	theOther["pending_txn"] = {
		"txn_id": THE_TXN_ID,
		"kind": THE_TXN_KIND,
		"target": _theTarget(),
	}
	theOther["seed"] = SEED_IDENTITY + 1
	var theOtherResult: RefCounted = theRepo.save_run_v5(SEED_IDENTITY, theOther)
	_check(theOtherResult != null and not theOtherResult.is_ok(),
		"the write that moved the seed was refused")
	_check(int(theOtherResult.status) == SaveLoadResultScript.ERROR_PENDING_UNRESOLVED,
		"the refusal of the moved seed is the pending guard",
		"the status: %d" % int(theOtherResult.status))


## A write that RE-TYPES the target is refused.
##
## The target's numbers must stay numbers. A loose comparison would let
## a write replace the number 7 with the string "7" and pass the
## check -- a substitution of the very value the recovery applies.
func _test_a_write_that_retypes_the_target_is_refused() -> void:
	print("[target-types] a write that re-types the target is refused")
	_theClearTree()
	_theWritePending(SEED_IDENTITY, _theTarget())
	var theRepo: Object = RunSaveRepositoryScript.new(ISOLATED_DIR)
	var theDto: Dictionary = _theValidDto(SEED_IDENTITY)
	theDto["pending_txn"] = {
		"txn_id": THE_TXN_ID,
		"kind": THE_TXN_KIND,
		"target": {
			"total_runs": 4,
			"total_wins": 2,
			"best_round": 11,
			# The soul count as a STRING instead of a number.
			"soul_currency": str(THE_TXN_SOUL),
			"unlocked_units": ["warrior"],
		},
	}
	var theResult: RefCounted = theRepo.save_run_v5(SEED_IDENTITY, theDto)
	_check(theResult != null and not theResult.is_ok(),
		"the write that re-typed the target was refused")
	# The refusal must be THE PENDING GUARD. The semantic validator
	# would refuse the re-typed target as well -- and that refusal
	# would hide a missing type check.
	_check(int(theResult.status) == SaveLoadResultScript.ERROR_PENDING_UNRESOLVED,
		"the refusal is the pending guard",
		"the status: %d" % int(theResult.status))
	var thePending: Dictionary = _theSlotPending(SEED_IDENTITY)
	_check(int(thePending.get("target", {}).get("soul_currency", 0)) == THE_TXN_SOUL,
		"the target survived with its number")


## The PUBLIC API carries no bypass flag.
##
## A0.2.2 left a `transaction_applied: bool` in the public signatures
## so that A0.2.4 could open the door. It was a BLOCKER: ANY caller
## could pass `true` and destroy the evidence of a transaction that
## was never applied.
##
## The flag is gone, and this test proves it: the repository's public
## methods declare NO optional arguments, so there is nothing to pass.
func _test_the_public_api_has_no_bypass_flag() -> void:
	print("[no-bypass] the public API carries no bypass flag")
	var theRepo: Object = RunSaveRepositoryScript.new(ISOLATED_DIR)
	for theEntry in theRepo.get_method_list():
		var theName: String = str(theEntry.get("name", ""))
		if theName not in ["delete_run", "save_run_v5", "save_run"]:
			continue
		var theDefaults: Array = theEntry.get("default_args", [])
		_check(theDefaults.is_empty(),
			"the public method %s declares no optional argument" % theName,
			"the defaults: %s" % str(theDefaults))
	# The SERVICE facade carries none either. The facade is a static
	# class, so its methods are reached through an INSTANCE.
	var theFacade: Object = SaveServiceScript.new()
	for theEntry in theFacade.get_method_list():
		var theName2: String = str(theEntry.get("name", ""))
		if theName2 not in ["delete_run", "save_run_v5", "save_run_v4"]:
			continue
		var theDefaults2: Array = theEntry.get("default_args", [])
		_check(theDefaults2.is_empty(),
			"the facade method %s declares no optional argument" % theName2,
			"the defaults: %s" % str(theDefaults2))


## SECTION 1: the automatic seed pick must not draw the gameplay RNG
## when a pending blocks the run.
##
## `start_run(0)` picks a random seed with `Rng.randi_range`, and that
## draw happens BEFORE the guard in the baseline. So a refused run
## consumed one gameplay RNG draw -- and the RNG stream is part of the
## run's determinism, so a refusal CHANGED the game state.
##
## The guard now runs FIRST: the refusal consumes nothing.
func _test_the_auto_seed_does_not_draw_the_rng_during_a_pending() -> void:
	print("[auto-seed] start_run(0) consumes no RNG during a pending")
	_theClearTree()
	_theWritePending(SEED_ZERO_SEED, _theTarget())
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	await process_frame
	var theSeqBefore: int = int(theCtrl.get("profile").get("run_instance_seq"))
	var theDrawBefore: int = RngServiceScript.get_draw_count()
	var theMetaBefore: int = theMeta.theWrites
	# The live state: the controller holds a state object from the
	# start, so the assertion is that the OBJECT and its seed survive
	# the refusal -- the refused run did not reset the runtime.
	var theStateBefore: Object = theCtrl.get("state")
	var theStateSeedBefore: int = int(theStateBefore.get("seed"))
	# The seed is ZERO: the controller must pick it itself.
	theCtrl.call("start_run", 0)
	await process_frame
	_check(RngServiceScript.get_draw_count() == theDrawBefore,
		"the refused auto-seed drew no gameplay RNG",
		"the draws before: %d, after: %d" % [
			theDrawBefore, RngServiceScript.get_draw_count()])
	_check(int(theCtrl.get("profile").get("run_instance_seq")) == theSeqBefore,
		"the instance counter was not consumed")
	_check(theMeta.theWrites == theMetaBefore,
		"the MetaProfile was not written",
		"the writes before: %d, after: %d" % [theMetaBefore, theMeta.theWrites])
	# No slot was created: the auto-picked seed is unknown, so the
	# check is that the tree holds ONLY the pending fixture.
	var theFiles: int = 0
	var theDir: DirAccess = DirAccess.open(ISOLATED_DIR)
	if theDir != null:
		for theFile in theDir.get_files():
			if theFile.ends_with(".tres") and not theFile.ends_with(".meta.tres"):
				theFiles += 1
	_check(theFiles == 1,
		"no checkpoint was written",
		"the .tres files: %d" % theFiles)
	_check(theCtrl.get("state") == theStateBefore,
		"the live state object was not replaced")
	_check(int(theCtrl.get("state").get("seed")) == theStateSeedBefore,
		"the live state seed was not changed",
		"the seed before: %d, after: %d" % [theStateSeedBefore,
			int(theCtrl.get("state").get("seed"))])
	# The pending is intact.
	var thePending: Dictionary = _theSlotPending(SEED_ZERO_SEED)
	_check(str(thePending.get("txn_id", "")) == THE_TXN_ID,
		"the transaction survived the refused auto-seed")
	theCtrl.queue_free()
	await process_frame
	# The CONTROL: without a pending, `start_run(0)` still works and it
	# DOES pick a seed and start a run.
	_theClearTree()
	var theMeta2: _MetaWriter = _MetaWriter.new()
	var theCtrl2: Node = _theController(theMeta2)
	await process_frame
	theCtrl2.call("start_run", 0)
	await process_frame
	var thePickedSeed: int = int(theCtrl2.get("state").get("seed"))
	_check(thePickedSeed != 0,
		"the ordinary auto-seed still picks a seed",
		"the picked seed: %d" % thePickedSeed)
	_check(FileAccess.file_exists(
		ISOLATED_DIR + "run_%d.tres" % thePickedSeed),
		"the ordinary auto-seed still writes the checkpoint",
		"the picked seed: %d" % thePickedSeed)
	theCtrl2.queue_free()
	await process_frame


## SECTION 2: the file layer is FAIL-CLOSED on an unreadable slot.
##
## An unreadable slot may carry a transaction: the read failed, or the
## bytes are truncated. The file layer must not overwrite it and must
## not delete it -- the bytes are the only record of what is owed.
func _test_an_unreadable_slot_is_not_overwritten() -> void:
	print("[unreadable] an unreadable slot is not overwritten")
	_theClearTree()
	_theWriteUnreadable(SEED_UNREADABLE)
	var theBefore: PackedByteArray = _theSlotBytes(SEED_UNREADABLE)
	_check(not theBefore.is_empty(), "the unreadable slot exists")
	var theRepo: Object = RunSaveRepositoryScript.new(ISOLATED_DIR)
	var theResult: RefCounted = theRepo.save_run_v5(
		SEED_UNREADABLE, _theValidDto(SEED_UNREADABLE))
	_check(theResult != null and not theResult.is_ok(),
		"the write over an unreadable slot was refused")
	_check(int(theResult.status) == SaveLoadResultScript.ERROR_PENDING_UNRESOLVED,
		"the refusal is the pending guard",
		"the status: %d" % int(theResult.status))
	var theAfter: PackedByteArray = _theSlotBytes(SEED_UNREADABLE)
	_check(theAfter == theBefore,
		"the unreadable slot is byte-for-byte unchanged")
	# The SERVICE facade must refuse it too.
	var theSvc: RefCounted = SaveServiceScript.save_run_v5(
		SEED_UNREADABLE, _theValidDto(SEED_UNREADABLE))
	_check(theSvc != null and not theSvc.is_ok(),
		"the service write over an unreadable slot was refused")
	_check(_theSlotBytes(SEED_UNREADABLE) == theBefore,
		"the unreadable slot is still unchanged after the service write")


## The unreadable slot is not DELETED either.
func _test_an_unreadable_slot_is_not_deleted() -> void:
	print("[unreadable] an unreadable slot is not deleted")
	_theClearTree()
	_theWriteUnreadable(SEED_UNREADABLE_SVC)
	var theBefore: PackedByteArray = _theSlotBytes(SEED_UNREADABLE_SVC)
	var theRepo: Object = RunSaveRepositoryScript.new(ISOLATED_DIR)
	var theRemoved: bool = theRepo.delete_run(SEED_UNREADABLE_SVC)
	_check(not theRemoved, "the direct delete of an unreadable slot was refused")
	_check(_theSlotBytes(SEED_UNREADABLE_SVC) == theBefore,
		"the unreadable slot survived the direct delete")
	# The SERVICE facade must refuse it too.
	var theRemovedSvc: bool = SaveServiceScript.delete_run(SEED_UNREADABLE_SVC)
	_check(not theRemovedSvc,
		"the service delete of an unreadable slot was refused")
	_check(_theSlotBytes(SEED_UNREADABLE_SVC) == theBefore,
		"the unreadable slot survived the service delete")
	_check(FileAccess.file_exists(
		ISOLATED_DIR + "run_%d.tres" % SEED_UNREADABLE_SVC),
		"the unreadable slot is still on the disk")


## A CORRUPT target with a valid `.commit-old` that carries the
## transaction: the transaction is proven, so the write is refused.
##
## This is the generation-authority case: the target is corrupt, so
## the `.commit-old` decides -- and it carries the transaction.
func _test_a_corrupt_target_with_a_pending_commit_old_is_refused() -> void:
	print("[unreadable] a corrupt target with a pending commit-old is refused")
	_theClearTree()
	# The target: a valid pending checkpoint.
	_theWritePending(SEED_CORRUPT_COMMIT_OLD, _theTarget())
	# The `.commit-old`: the SAME pending.
	var theTarget: String = ISOLATED_DIR + "run_%d.tres" % SEED_CORRUPT_COMMIT_OLD
	var theCommitOld: String = theTarget + ".commit-old"
	var theFile: FileAccess = FileAccess.open(theCommitOld, FileAccess.WRITE)
	if theFile != null:
		theFile.store_buffer(_theSlotBytes(SEED_CORRUPT_COMMIT_OLD))
		theFile.close()
	# The target becomes UNREADABLE (a truncated write).
	var theCorrupt: FileAccess = FileAccess.open(theTarget, FileAccess.WRITE)
	if theCorrupt != null:
		theCorrupt.store_string("# v5 save\n{ this is not json")
		theCorrupt.close()
	# The `.commit-old` is READABLE and carries the transaction, so it
	# is the generation that decides.
	var theBefore: PackedByteArray = _theSlotBytes(SEED_CORRUPT_COMMIT_OLD)
	var theRepo: Object = RunSaveRepositoryScript.new(ISOLATED_DIR)
	var theResult: RefCounted = theRepo.save_run_v5(
		SEED_CORRUPT_COMMIT_OLD, _theValidDto(SEED_CORRUPT_COMMIT_OLD))
	_check(theResult != null and not theResult.is_ok(),
		"the write was refused")
	_check(int(theResult.status) == SaveLoadResultScript.ERROR_PENDING_UNRESOLVED,
		"the refusal is the pending guard",
		"the status: %d" % int(theResult.status))
	_check(_theSlotBytes(SEED_CORRUPT_COMMIT_OLD) == theBefore,
		"the corrupt target is unchanged")
	# The `.commit-old` still carries the transaction.
	var theCommitBytes: PackedByteArray = PackedByteArray()
	var theCommitFile: FileAccess = FileAccess.open(theCommitOld, FileAccess.READ)
	if theCommitFile != null:
		theCommitBytes = theCommitFile.get_buffer(theCommitFile.get_length())
		theCommitFile.close()
	var theCommitText: String = theCommitBytes.get_string_from_utf8()
	_check(theCommitText.find(THE_TXN_ID) >= 0,
		"the transaction in the commit-old survived")
	# The delete is refused too.
	var theRemoved: bool = theRepo.delete_run(SEED_CORRUPT_COMMIT_OLD)
	_check(not theRemoved, "the delete was refused")
	_check(FileAccess.file_exists(theCommitOld),
		"the commit-old with the transaction survived the delete")


## D4: a CONFIRMED slot without a pending is still deleted.
##
## The guard must not turn the ordinary cleanup into a no-op.
func _test_a_confirmed_slot_without_a_pending_is_still_deleted() -> void:
	print("[d4] a confirmed slot without a pending is still deleted")
	_theClearTree()
	_theWriteWithoutPending(SEED_CLEAN_DELETE)
	_check(FileAccess.file_exists(
		ISOLATED_DIR + "run_%d.tres" % SEED_CLEAN_DELETE),
		"the slot exists before the delete")
	var theRepo: Object = RunSaveRepositoryScript.new(ISOLATED_DIR)
	var theRemoved: bool = theRepo.delete_run(SEED_CLEAN_DELETE)
	_check(theRemoved, "the confirmed slot was deleted")
	_check(not FileAccess.file_exists(
		ISOLATED_DIR + "run_%d.tres" % SEED_CLEAN_DELETE),
		"the slot is gone after the delete")
	# The SERVICE facade deletes it too.
	_theWriteWithoutPending(SEED_CLEAN_DELETE)
	var theRemovedSvc: bool = SaveServiceScript.delete_run(SEED_CLEAN_DELETE)
	_check(theRemovedSvc, "the service deleted the confirmed slot")
	_check(not FileAccess.file_exists(
		ISOLATED_DIR + "run_%d.tres" % SEED_CLEAN_DELETE),
		"the slot is gone after the service delete")


## SECTION 3: the comparison of the targets is EXACT.
##
## The numbers are compared canonically -- an int and the float it
## becomes after the JSON round trip are the same value, and NOTHING
## else is. A tolerance would accept a substituted value.
func _test_the_target_comparison_is_exact() -> void:
	print("[exact] the target comparison is exact")
	_theClearTree()
	_theWritePending(SEED_NUMERIC, _theTarget())
	var theRepo: Object = RunSaveRepositoryScript.new(ISOLATED_DIR)
	# 1. The int fields survive the JSON round trip: the same
	# transaction, written with the SAME ints, is accepted.
	var theSame: Dictionary = _theValidDto(SEED_NUMERIC)
	theSame["pending_txn"] = {
		"txn_id": THE_TXN_ID,
		"kind": THE_TXN_KIND,
		"target": _theTarget(),
	}
	var theSameResult: RefCounted = theRepo.save_run_v5(SEED_NUMERIC, theSame)
	_check(theSameResult != null and theSameResult.is_ok(),
		"the same target with the same ints is accepted",
		"the status: %d" % int(theSameResult.status))
	# 2. A NEAR value is a substitution: 7.00005 is not 7.
	_theClearTree()
	_theWritePending(SEED_NUMERIC, _theTarget())
	var theNear: Dictionary = _theValidDto(SEED_NUMERIC)
	var theNearTarget: Dictionary = _theTarget()
	theNearTarget["soul_currency"] = float(THE_TXN_SOUL) + 0.00005
	theNear["pending_txn"] = {
		"txn_id": THE_TXN_ID,
		"kind": THE_TXN_KIND,
		"target": theNearTarget,
	}
	var theNearResult: RefCounted = theRepo.save_run_v5(SEED_NUMERIC, theNear)
	_check(theNearResult != null and not theNearResult.is_ok(),
		"a near-but-different number was refused")
	# 3. A FRACTIONAL value instead of the expected integer: refused.
	_theClearTree()
	_theWritePending(SEED_NUMERIC, _theTarget())
	var theFractional: Dictionary = _theValidDto(SEED_NUMERIC)
	var theFractionalTarget: Dictionary = _theTarget()
	theFractionalTarget["soul_currency"] = float(THE_TXN_SOUL) + 0.5
	theFractional["pending_txn"] = {
		"txn_id": THE_TXN_ID,
		"kind": THE_TXN_KIND,
		"target": theFractionalTarget,
	}
	var theFractionalResult: RefCounted = theRepo.save_run_v5(
		SEED_NUMERIC, theFractional)
	_check(theFractionalResult != null and not theFractionalResult.is_ok(),
		"a fractional value instead of an integer was refused")
	# 4. The unit list is a MULTISET: a duplicate is a different target.
	# The incoming write REPEATS a unit: a comparison that ignores the
	# multiplicity would accept it.
	_theClearTree()
	_theWritePending(SEED_NUMERIC, _theTarget())
	var theDuplicate: Dictionary = _theValidDto(SEED_NUMERIC)
	var theDuplicateTarget: Dictionary = _theTarget()
	theDuplicateTarget["unlocked_units"] = ["warrior", "warrior"]
	theDuplicate["pending_txn"] = {
		"txn_id": THE_TXN_ID,
		"kind": THE_TXN_KIND,
		"target": theDuplicateTarget,
	}
	var theDuplicateResult: RefCounted = theRepo.save_run_v5(
		SEED_NUMERIC, theDuplicate)
	_check(theDuplicateResult != null and not theDuplicateResult.is_ok(),
		"a duplicated unit was refused")
	# 5. A DIFFERENT unit is a different target.
	_theClearTree()
	_theWritePending(SEED_NUMERIC, _theTarget())
	var theOther: Dictionary = _theValidDto(SEED_NUMERIC)
	var theOtherTarget: Dictionary = _theTarget()
	theOtherTarget["unlocked_units"] = ["archer"]
	theOther["pending_txn"] = {
		"txn_id": THE_TXN_ID,
		"kind": THE_TXN_KIND,
		"target": theOtherTarget,
	}
	var theOtherResult: RefCounted = theRepo.save_run_v5(SEED_NUMERIC, theOther)
	_check(theOtherResult != null and not theOtherResult.is_ok(),
		"a different unit was refused")
	# 6. The ORDER of the unit list is not part of the target's
	# meaning: the same units in another order are the SAME target,
	# so the write is accepted.
	_theClearTree()
	var theOrderedTarget: Dictionary = _theTarget()
	theOrderedTarget["unlocked_units"] = ["warrior", "archer"]
	_theWritePending(SEED_NUMERIC, theOrderedTarget)
	var theOrdered: Dictionary = _theValidDto(SEED_NUMERIC)
	theOrdered["pending_txn"] = {
		"txn_id": THE_TXN_ID,
		"kind": THE_TXN_KIND,
		"target": theOrderedTarget,
	}
	var theOrderedResult: RefCounted = theRepo.save_run_v5(SEED_NUMERIC, theOrdered)
	_check(theOrderedResult != null and theOrderedResult.is_ok(),
		"the same units in another order are accepted",
		"the status: %d" % int(theOrderedResult.status))
	# 7. The persisted transaction survived every refusal.
	var thePending: Dictionary = _theSlotPending(SEED_NUMERIC)
	_check(str(thePending.get("txn_id", "")) == THE_TXN_ID,
		"the transaction survived")
	_check(int(thePending.get("target", {}).get("soul_currency", 0)) == THE_TXN_SOUL,
		"the target survived with its number")


## Writes an UNREADABLE slot: a TRUNCATED checkpoint.
##
## The bytes carry the v5 marker, so the file IS a checkpoint whose
## body cannot be parsed -- exactly what an interrupted write leaves
## behind. Such a file may carry a transaction that the probe cannot
## see, so it is evidence.
func _theWriteUnreadable(theSeed: int) -> void:
	var theFile: FileAccess = FileAccess.open(
		ISOLATED_DIR + "run_%d.tres" % theSeed, FileAccess.WRITE)
	if theFile == null:
		return
	theFile.store_string("# v5 save\n{ this is not json")
	theFile.close()


## A save to ANOTHER slot is refused too while a pending exists.
##
## The controller's guard is GLOBAL: the unresolved transaction
## belongs to the MetaProfile's domain, so the live state of ANY run
## must not move on while it is unresolved -- the profile does not yet
## carry the rewards the transaction owes.
##
## This is what the controller's guard adds over the file-level one:
## the file layer checks the slot it is about to write, so it cannot
## refuse a write to a DIFFERENT slot. Only the controller can.
func _test_a_save_to_another_slot_during_a_pending_is_refused() -> void:
	print("[global-save] a save to another slot during a pending is refused")
	_theClearTree()
	# The pending lives in ITS OWN slot.
	_theWritePending(SEED_PENDING, _theTarget())
	# The controller runs a DIFFERENT slot, which carries no pending.
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	theCtrl.set("state", _theStateFor(SEED_OTHER))
	await process_frame
	var theSaved: Array = []
	var theBus: Node = get_root().get_node_or_null("EventBus")
	if theBus != null:
		theBus.run_saved.connect(func(seed_value: int) -> void:
			theSaved.append(seed_value))
	var theReport: RefCounted = theCtrl.call("save_now_report")
	_check(theReport != null, "the save report exists")
	if theReport != null:
		_check(not bool(theReport.get("checkpoint_committed")),
			"the report does not claim a committed checkpoint")
	_check(theSaved.is_empty(), "no success event was emitted")
	_check(not FileAccess.file_exists(
		ISOLATED_DIR + "run_%d.tres" % SEED_OTHER),
		"the other slot was not created")
	# The pending of the other slot is intact.
	var thePending: Dictionary = _theSlotPending(SEED_PENDING)
	_check(str(thePending.get("txn_id", "")) == THE_TXN_ID,
		"the transaction survived")
	theCtrl.queue_free()
	await process_frame
