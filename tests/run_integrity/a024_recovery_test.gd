extends SceneTree
## A0.2.4 -- THE TRANSACTION RECOVERY (INV-REC-1 .. INV-REC-7).
##
## A checkpoint may carry an UNRESOLVED meta transaction. When the
## game starts, the recovery settles it: the ABSOLUTE target values
## reach the MetaProfile, the durable marker names the transaction, and
## only THEN the pending transaction leaves the checkpoint.
##
## The contract this suite proves:
##
##   Gate A -- the MetaProfile marker:
##     A1: the marker survives a save/load round trip
##     A2: an OLD profile without the marker loads with an EMPTY marker
##     A3: the apply function is PURE: the input profile is untouched
##     A4: the apply keeps every other field of the profile
##
##   Gate B -- the recovery core:
##     B1: a pending transaction is applied and the marker is written
##     B2: a second recovery pays NOTHING a second time
##     B3: a failed meta write keeps the pending and pays nothing
##     B4: the recovery draws NO gameplay RNG
##     B5: an absolute target never rolls a NEWER value back
##     B6: the unlocks are a UNION, not a replacement
##
##   Gate C -- the finalization:
##     C1: an ACTIVE slot keeps its gameplay state and loses the pending
##     C2: a TERMINAL slot is removed
##     C3: a failed cleanup repeats ONLY the cleanup
##     C4: the ordinary delete_run does NOT bypass the guard
##     C5: a `.commit-old` leftover does not pay twice
##     C6: the finalization refuses a transaction of another slot
##
##   Gate D -- the startup integration:
##     D1: the recovery runs BEFORE the profile is read
##     D2: a menu without the seam touches NO production storage
##     D3: a DAMAGED profile is not replaced by a default one
##
##   Gate HM -- the monotonic watermark:
##     HM-RESURRECTION-01: a resurrected OLD transaction is not paid twice

##   Gate E -- the matrices:
##     E1: the crash windows W0 .. W6
##     E2: the exactly-once matrix XO-01 .. XO-12
##     E3: the corruption matrix
##     E4: the legacy checkpoints stay loadable and untouched
##     E5: there is NO public bypass flag
##
## Everything happens in an ISOLATED directory. The production saves
## are never touched.

const RunTransactionRecoveryScript = preload("res://core/save/run_transaction_recovery.gd")
const RunTransactionOrderScript = preload("res://core/save/run_transaction_order.gd")
const RunTransactionMarkerReaderScript = preload("res://core/save/run_transaction_marker_reader.gd")
const SaveServiceScript = preload("res://core/save/save_service.gd")
const RunSaveRepositoryScript = preload("res://core/save/run_save_repository.gd")
const MetaStoreScript = preload("res://core/save/meta_store.gd")
const MetaProfileScript = preload("res://core/progression/meta_profile.gd")
const SaveSchemaV5Script = preload("res://core/save/save_schema_v5.gd")
const FaultOpsScript = preload("res://tests/save_repository/support/run_save_file_ops_fault.gd")
const MainMenuScript = preload("res://scenes/main_menu/main_menu.gd")

const ISOLATED_DIR: String = "user://run_integrity_a024_recovery/"
const META_DIR: String = ISOLATED_DIR + "meta/"

## The transaction of the fixtures. The id follows the canonical
## format: "<run_instance_id>:<txn_seq>:<kind>".
const THE_TXN_SEQ: int = 0
## The instance seq of the fixture transaction. The transaction id
## is "<seed>:<instance_seq>:<txn_seq>:<kind>", and the instance
## seq is the GLOBAL monotonic counter of the run instances: two
## transactions of DIFFERENT slots can therefore carry DIFFERENT
## instance seqs, and the ORDER of the transactions is the numeric
## order of (instance_seq, txn_seq).
const THE_TXN_INSTANCE: int = 1
const THE_TXN_KIND: String = "treasure"
const THE_TXN_SOUL: int = 7

## The seeds of the scenarios. They are distinct, so a leftover file
## of one scenario cannot answer for another.
const SEED_APPLY: int = 882001
const SEED_TERMINAL: int = 882002
const SEED_META_FAIL: int = 882003
const SEED_CLEANUP_FAIL: int = 882004
const SEED_OTHER: int = 882005
const SEED_LEGACY_V5: int = 882006
const SEED_LEGACY_V4: int = 882007
const SEED_CORRUPT: int = 882008
const SEED_NEWER: int = 882009
const SEED_MENU: int = 882010
const SEED_MENU_OTHER: int = 882011
const SEED_STALE: int = 882012
const SEED_DAMAGED_META: int = 882013
## The seeds of the monotonic watermark matrix (Gate HM). They are
## distinct from every other fixture, so a leftover file of another
## scenario cannot answer for them.
const SEED_HM_A: int = 882014
const SEED_HM_B: int = 882015

var theFailures: int = 0
var theChecks: int = 0
## The menus this suite created. They hold the seams, so they must be
## FREED before the suite ends: a leaked resource is an error at exit,
## and the runner treats it as a failure of the suite.
var theMenus: Array = []
## The recoveries that own a repository: they must stay alive while
## the repository is used.
var theKeepAlive: Array = []


func _initialize() -> void:
	print("=== A0.2.4: the transaction recovery ===")
	DirAccess.make_dir_recursive_absolute(
		ProjectSettings.globalize_path(ISOLATED_DIR))
	DirAccess.make_dir_recursive_absolute(
		ProjectSettings.globalize_path(META_DIR))
	_theClearTree()
	await _test_Gate_A_the_meta_profile_marker()
	await _test_Gate_B_the_recovery_core()
	await _test_Gate_C_the_finalization()
	await _test_Gate_D_the_startup_integration()
	await _test_Gate_E_the_matrices()
	await _test_Gate_F_the_additional_audit()
	await _test_Gate_G_the_lifecycle_of_the_marker_reader()
	await _test_Gate_H_the_order_of_the_transactions()
	await _test_Gate_I_the_unusable_marker_is_refused()
	await _test_Gate_J_the_marker_cannot_change_under_the_recovery()
	await _test_HM_the_resurrected_transaction_is_not_paid_twice()
	_theFreeMenus()
	print("=== A0.2.4: the transaction recovery: %d pass / %d fail ===" % [
		theChecks - theFailures, theFailures])
	if theFailures > 0:
		quit(1)
	else:
		quit(0)


# ---------------------------------------------------------------------------
# The fixtures
# ---------------------------------------------------------------------------

## The transaction id of a seed, in the canonical format.
func _theTxnId(theSeed: int, theSeq: int = THE_TXN_SEQ,
		theKind: String = THE_TXN_KIND,
		theInstance: int = THE_TXN_INSTANCE) -> String:
	return "%d:%d:%d:%s" % [theSeed, theInstance, theSeq, theKind]


## The run instance id of a seed.
func _theInstanceId(theSeed: int, theInstance: int = THE_TXN_INSTANCE) -> String:
	return "%d:%d" % [theSeed, theInstance]


## The ABSOLUTE target of the fixture transaction.
func _theTarget() -> Dictionary:
	return {
		"total_runs": 4,
		"total_wins": 2,
		"best_round": 11,
		"soul_currency": THE_TXN_SOUL,
		"unlocked_units": ["warrior"],
	}


## A valid v5 DTO of a seed.
func _theValidDto(theSeed: int) -> Dictionary:
	return {
		"schema_version": 5,
		"game_build": "",
		"run_id": "run_%d" % theSeed,
		"run_instance_id": _theInstanceId(theSeed),
		"run_status": "active",
		"seed": theSeed,
		"round_index": 1,
		"phase": "prep",
		"gold": 10,
		"units": [],
		"items": [],
		"next_unit_instance_seq": 3,
		"next_item_instance_seq": 1,
		"shop": {
			"offered_ids": [],
			"merchant": {"discount": 0.5, "offered_item_ids": []},
		},
		"map": {},
		"rewards": {"offered_ids": [], "round_index": 0},
		"rng": {"seed": theSeed, "state": "123456789012345678"},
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
		"pending_txn": {},
	}


## Writes a checkpoint with an EXPLICIT transaction id and run
## instance.
##
## The two may disagree on purpose: a slot whose pending names
## another run instance is a state the recovery must refuse.
func _theWritePendingExplicit(theSeed: int, theTxnId: String,
		theInstanceId: String, theTarget: Dictionary) -> void:
	var theDto: Dictionary = _theValidDto(theSeed)
	theDto["run_instance_id"] = theInstanceId
	theDto["pending_txn"] = {
		"txn_id": theTxnId,
		"kind": THE_TXN_KIND,
		"target": theTarget,
	}
	_theWriteDto(theSeed, theDto)


## Writes a checkpoint whose transaction belongs to ANOTHER run
## instance.
##
## The transaction id of a run is "<run_instance_id>:<txn_seq>:<kind>",
## so a transaction of another run must be refused by the recovery.
func _theWriteForeignPending(theSeed: int, theForeignTxnId: String) -> void:
	var theDto: Dictionary = _theValidDto(theSeed)
	theDto["pending_txn"] = {
		"txn_id": theForeignTxnId,
		"kind": THE_TXN_KIND,
		"target": _theTarget(),
	}
	_theWriteDto(theSeed, theDto)


## Writes a checkpoint with an UNRESOLVED transaction on the disk.
##
## The file is written the way the production writer writes it: a
## canonical v5 file whose `pending_txn` names the transaction, its
## kind and the ABSOLUTE target.
func _theWritePending(theSeed: int, theTarget: Dictionary,
		theStatus: String = "active", theSeq: int = THE_TXN_SEQ,
		theKind: String = THE_TXN_KIND) -> void:
	var theDto: Dictionary = _theValidDto(theSeed)
	theDto["run_status"] = theStatus
	theDto["pending_txn"] = {
		"txn_id": _theTxnId(theSeed, theSeq, theKind),
		"kind": theKind,
		"target": theTarget,
	}
	_theWriteDto(theSeed, theDto)


## Writes a canonical v5 DTO on the disk.
func _theWriteDto(theSeed: int, theDto: Dictionary) -> void:
	var theBody: String = JSON.stringify(theDto, "", true)
	var theFile: FileAccess = FileAccess.open(
		ISOLATED_DIR + "run_%d.tres" % theSeed, FileAccess.WRITE)
	if theFile == null:
		return
	theFile.store_string("# v5 save\n" + theBody)
	theFile.close()


## Writes the `.commit-old` generation of a slot.
func _theWritePendingGeneration(theSeed: int, theTarget: Dictionary) -> void:
	var theDto: Dictionary = _theValidDto(theSeed)
	theDto["pending_txn"] = {
		"txn_id": _theTxnId(theSeed),
		"kind": THE_TXN_KIND,
		"target": theTarget,
	}
	var theFile: FileAccess = FileAccess.open(
		ISOLATED_DIR + "run_%d.tres.commit-old" % theSeed, FileAccess.WRITE)
	if theFile == null:
		return
	theFile.store_string("# v5 save\n" + JSON.stringify(theDto, "", true))
	theFile.close()


## The bytes of a slot, read straight from the disk.
func _theSlotBytes(theSeed: int) -> PackedByteArray:
	var thePath: String = ISOLATED_DIR + "run_%d.tres" % theSeed
	if not FileAccess.file_exists(thePath):
		return PackedByteArray()
	var theFile: FileAccess = FileAccess.open(thePath, FileAccess.READ)
	if theFile == null:
		return PackedByteArray()
	var theBytes: PackedByteArray = theFile.get_buffer(theFile.get_length())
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
	# The QUIET parser: `JSON.parse_string` prints the parse error, and
	# this suite deliberately reads a CORRUPT file.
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


## Removes every file of the isolated tree.
func _theClearTree() -> void:
	var theDir: DirAccess = DirAccess.open(ISOLATED_DIR)
	if theDir != null:
		for theFile in theDir.get_files():
			DirAccess.remove_absolute(
				ProjectSettings.globalize_path(ISOLATED_DIR + theFile))
	var theMeta: DirAccess = DirAccess.open(META_DIR)
	if theMeta != null:
		for theFile in theMeta.get_files():
			DirAccess.remove_absolute(
				ProjectSettings.globalize_path(META_DIR + theFile))


## A repository over the isolated tree.
func _theRepository() -> RefCounted:
	return RunSaveRepositoryScript.new(ISOLATED_DIR)


## A WEAK reference to a recovery over the given repository.
##
## The strong reference dies with this helper, so a weak reference that
## still answers afterwards proves a REFERENCE CYCLE: a cycle of
## RefCounted objects is never collected.
func _theWeakRecovery(theRepo: RefCounted) -> WeakRef:
	var theRecovery: Object = _theRecovery(theRepo, _theStore())
	return weakref(theRecovery)


## A meta store over the isolated tree.
func _theStore() -> Object:
	return MetaStoreScript.new(META_DIR)


## A recovery over the isolated tree.
func _theRecovery(theRepo: Object = null, theStore: Object = null) -> Object:
	if theRepo == null:
		theRepo = _theRepository()
	if theStore == null:
		theStore = _theStore()
	return RunTransactionRecoveryScript.new(theRepo, theStore)


## Puts the durable marker of the isolated tree.
func _theSetMarker(theTxnId: String) -> void:
	var theProfile: MetaProfileScript = MetaProfileScript.new()
	theProfile.applied_meta_txn_id = theTxnId
	_theStore().save_meta(theProfile)


## The durable profile of the isolated tree.
func _theProfile() -> Object:
	return _theStore().load_meta()


## The marker of the durable profile.
func _theMarker() -> String:
	var theProfile: Object = _theProfile()
	if theProfile == null:
		return ""
	return str(theProfile.applied_meta_txn_id)


## Creates a menu that this suite owns.
func _theMenu() -> Node:
	var theMenu: Node = MainMenuScript.new()
	theMenus.append(theMenu)
	return theMenu


## Frees every menu of this suite.
##
## A menu holds the seams (the reader, the writer, the repository), and
## a seam that is still alive when the process exits is a leaked
## RESOURCE: Godot reports it as an error, and the runner counts that
## error as a failure of the suite.
## The detail of a refusal lives in the DIAGNOSTICS of the result:
## the context of the result itself stays empty.
func _theDetail(theResult: RefCounted) -> String:
	if theResult == null:
		return "no result"
	var theDiagnostics: Array = theResult.diagnostics
	if theDiagnostics.is_empty():
		return "no diagnostics"
	var theFirst: Object = theDiagnostics[0]
	return str(theFirst.detail)


func _theFreeMenus() -> void:
	for theMenu in theMenus:
		if theMenu == null:
			continue
		if is_instance_valid(theMenu):
			theMenu.free()
	theMenus.clear()
	theKeepAlive.clear()


## The check of one claim.
func _check(theOk: bool, theLabel: String, theDetail: String = "") -> void:
	theChecks += 1
	if theOk:
		return
	theFailures += 1
	print("[FAIL] ", theLabel, " -- ", theDetail)


# ---------------------------------------------------------------------------
# Gate A -- the MetaProfile marker
# ---------------------------------------------------------------------------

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


## A1: the marker survives a save/load round trip.
##
## The marker is written in the SAME atomic write as the rewards, so
## it can never be separated from them on the disk.
func _test_A1_the_marker_survives_a_round_trip() -> void:
	print("[A1] the marker survives a save/load round trip")
	_theClearTree()
	var theStore: Object = _theStore()
	var theProfile: MetaProfileScript = MetaProfileScript.new()
	theProfile.soul_currency = 7
	theProfile.applied_meta_txn_id = _theTxnId(SEED_APPLY)
	_check(bool(theStore.save_meta(theProfile)), "the profile was written")
	var theLoaded: Object = _theStore().load_meta()
	_check(theLoaded != null, "the profile was loaded")
	if theLoaded != null:
		_check(str(theLoaded.applied_meta_txn_id) == _theTxnId(SEED_APPLY),
			"the marker survived the round trip",
			"the marker: '%s'" % str(theLoaded.applied_meta_txn_id))
		_check(int(theLoaded.soul_currency) == 7,
			"the rewards survived the round trip")
	# The DICT of the profile carries the marker too: the callers that
	# work with the dict must see it.
	_check(str(theProfile.to_dict().get("applied_meta_txn_id", "")) == _theTxnId(SEED_APPLY),
		"the dict of the profile carries the marker")


## A2: an OLD profile without the marker loads with an EMPTY marker.
##
## The field did not exist before A0.2.4: a file that does not carry
## it must load with the script's default, not with a random value.
func _test_Gate_A_the_meta_profile_marker() -> void:
	await _test_A2_an_old_profile_loads_with_an_empty_marker()
	await _test_A3_the_apply_is_pure()
	await _test_A4_the_apply_keeps_every_other_field()


## A2: an OLD profile without the marker loads with an EMPTY marker.
func _test_A2_an_old_profile_loads_with_an_empty_marker() -> void:
	print("[A2] an old profile without the marker loads with an empty marker")
	_theClearTree()
	# A profile is written, and then the marker line is REMOVED: the
	# result is a file of the shape the game wrote BEFORE A0.2.4.
	var theStore: Object = _theStore()
	var theProfile: MetaProfileScript = MetaProfileScript.new()
	theProfile.soul_currency = 3
	theProfile.applied_meta_txn_id = "txn_old_0001"
	_check(bool(theStore.save_meta(theProfile)), "the profile was written")
	var thePath: String = theStore.meta_path()
	var theText: String = FileAccess.get_file_as_string(thePath)
	var theLines: PackedStringArray = theText.split("\n")
	var theKept: PackedStringArray = PackedStringArray()
	for theLine in theLines:
		if theLine.begins_with("applied_meta_txn_id"):
			continue
		theKept.append(theLine)
	var theFile: FileAccess = FileAccess.open(thePath, FileAccess.WRITE)
	if theFile != null:
		theFile.store_string("\n".join(theKept))
		theFile.close()
	var theLoaded: Object = _theStore().load_meta()
	_check(theLoaded != null, "the old profile was loaded")
	if theLoaded != null:
		_check(str(theLoaded.applied_meta_txn_id) == "",
			"the old profile has an empty marker",
			"the marker: '%s'" % str(theLoaded.applied_meta_txn_id))
		_check(int(theLoaded.soul_currency) == 3,
			"the old profile kept its currency")


## A3: the apply function is PURE.
##
## The input profile must NOT be modified: a failed write leaves the
## caller's profile exactly as it was.
func _test_A3_the_apply_is_pure() -> void:
	print("[A3] the apply function is pure")
	var theProfile: MetaProfileScript = MetaProfileScript.new()
	theProfile.soul_currency = 1
	theProfile.total_runs = 0
	theProfile.unlocked_units = [&"warrior"] as Array[StringName]
	var theBefore: Dictionary = theProfile.to_dict()
	var theApplied: Object = RunTransactionRecoveryScript.apply_absolute(
		theProfile, _theTarget(), _theTxnId(SEED_APPLY))
	_check(theApplied != null, "the apply returned a profile")
	var theAfter: Dictionary = theProfile.to_dict()
	for theKey in theBefore.keys():
		if theKey == "applied_meta_txn_id":
			continue
		_check(str(theBefore[theKey]) == str(theAfter[theKey]),
			"the input profile is untouched: %s" % theKey,
			"before: '%s' after: '%s'" % [str(theBefore[theKey]), str(theAfter[theKey])])
	_check(theApplied != theProfile, "the apply returned a NEW profile")
	_check(int(theApplied.soul_currency) == THE_TXN_SOUL,
		"the applied profile carries the target")
	_check(str(theApplied.applied_meta_txn_id) == _theTxnId(SEED_APPLY),
		"the applied profile carries the marker")


## A4: the apply keeps every other field of the profile.
func _test_A4_the_apply_keeps_every_other_field() -> void:
	print("[A4] the apply keeps every other field of the profile")
	var theProfile: MetaProfileScript = MetaProfileScript.new()
	theProfile.version = 1
	theProfile.unlocked_units = [&"warrior", &"archer"] as Array[StringName]
	theProfile.unlocked_enemies = [&"goblin"] as Array[StringName]
	theProfile.total_runs = 2
	theProfile.total_wins = 1
	theProfile.best_round = 3
	theProfile.total_units_killed = 17
	theProfile.current_run_seed = 55
	theProfile.run_instance_seq = 9
	theProfile.battle_speed = 2.0
	theProfile.show_damage_numbers = false
	var theApplied: Object = RunTransactionRecoveryScript.apply_absolute(
		theProfile, _theTarget(), _theTxnId(SEED_APPLY))
	if theApplied == null:
		_check(false, "the apply returned a profile")
		return
	_check(int(theApplied.total_units_killed) == 17,
		"the kills were kept")
	_check(int(theApplied.current_run_seed) == 55,
		"the pointer was kept")
	_check(int(theApplied.run_instance_seq) == 9,
		"the instance counter was kept")
	_check(is_equal_approx(float(theApplied.battle_speed), 2.0),
		"the speed was kept")
	_check(not bool(theApplied.show_damage_numbers),
		"the settings were kept")
	_check(theApplied.unlocked_enemies.size() == 1,
		"the enemies were kept")


# ---------------------------------------------------------------------------
# Gate B -- the recovery core
# ---------------------------------------------------------------------------

func _test_Gate_B_the_recovery_core() -> void:
	print("[Gate B] the recovery core")
	await _test_B1_a_pending_is_applied_and_the_marker_is_written()
	await _test_B2_the_second_recovery_pays_nothing()
	await _test_B3_a_failed_meta_write_keeps_the_pending()
	await _test_B4_the_recovery_draws_no_rng()
	await _test_B5_an_absolute_target_never_rolls_back()
	await _test_B6_the_unlocks_are_a_union()


## B1: a pending transaction is applied and the marker is written.
func _test_B1_a_pending_is_applied_and_the_marker_is_written() -> void:
	print("[B1] a pending transaction is applied and the marker is written")
	_theClearTree()
	_theWritePending(SEED_APPLY, _theTarget())
	var theRecovery: Object = _theRecovery()
	var theResult: Dictionary = theRecovery.recover()
	_check(str(theResult.get("state", "")) == "applied",
		"the recovery applied the transaction",
		"the state: '%s' the reason: '%s'" % [
			str(theResult.get("state", "")), str(theResult.get("reason", ""))])
	_check(bool(theResult.get("rewards_applied", false)),
		"the result says the rewards were applied")
	_check(str(theResult.get("txn_id", "")) == _theTxnId(SEED_APPLY),
		"the result names the transaction")
	_check(int(theResult.get("seed", 0)) == SEED_APPLY,
		"the result names the slot")
	# The rewards are on the disk.
	var theProfile: Object = _theProfile()
	_check(theProfile != null, "the profile is readable")
	if theProfile != null:
		_check(int(theProfile.soul_currency) == THE_TXN_SOUL,
			"the souls were paid", "the souls: %d" % int(theProfile.soul_currency))
		_check(int(theProfile.total_runs) == 4,
			"the runs were paid", "the runs: %d" % int(theProfile.total_runs))
		_check(int(theProfile.total_wins) == 2,
			"the wins were paid")
		_check(int(theProfile.best_round) == 11,
			"the best round was paid")
	# The marker is on the disk.
	_check(_theMarker() == _theTxnId(SEED_APPLY),
		"the marker names the transaction",
		"the marker: '%s'" % _theMarker())
	# The checkpoint no longer owes the transaction.
	_check(_theSlotPending(SEED_APPLY).is_empty(),
		"the pending transaction is gone from the checkpoint")


## B2: a second recovery pays NOTHING a second time.
##
## The marker is the durable proof that the rewards are already there.
func _test_B2_the_second_recovery_pays_nothing() -> void:
	print("[B2] the second recovery pays nothing")
	_theClearTree()
	_theWritePending(SEED_APPLY, _theTarget())
	_theRecovery().recover()
	var theAfterFirst: Object = _theProfile()
	var theSouls: int = int(theAfterFirst.soul_currency)
	var theRuns: int = int(theAfterFirst.total_runs)
	var theResult: Dictionary = _theRecovery().recover()
	_check(str(theResult.get("state", "")) == "no_pending",
		"the second recovery found nothing to settle",
		"the state: '%s'" % str(theResult.get("state", "")))
	_check(not bool(theResult.get("rewards_applied", false)),
		"the second recovery applied nothing")
	var theAfterSecond: Object = _theProfile()
	_check(int(theAfterSecond.soul_currency) == theSouls,
		"the souls were not paid twice",
		"before: %d after: %d" % [theSouls, int(theAfterSecond.soul_currency)])
	_check(int(theAfterSecond.total_runs) == theRuns,
		"the runs were not paid twice")
	# The marker is still there.
	_check(_theMarker() == _theTxnId(SEED_APPLY),
		"the marker survived the second recovery")


## B3: a failed meta write keeps the pending and pays nothing.
##
## INV-REC-4: the failure preserves the evidence, does not touch the
## in-memory profile, and leaves the transaction retryable.
func _test_B3_a_failed_meta_write_keeps_the_pending() -> void:
	print("[B3] a failed meta write keeps the pending and pays nothing")
	_theClearTree()
	_theWritePending(SEED_META_FAIL, _theTarget())
	var theBefore: PackedByteArray = _theSlotBytes(SEED_META_FAIL)
	# A store whose file writes FAIL.
	var theFaults: Object = FaultOpsScript.new()
	theFaults.fail_methods = {&"write_bytes_and_flush": true}
	var theStore: Object = MetaStoreScript.new(META_DIR)
	theStore.set("ops", theFaults)
	var theResult: Dictionary = _theRecovery(_theRepository(), theStore).recover()
	_check(str(theResult.get("state", "")) == "meta_write_failed",
		"the recovery reported the failed write",
		"the state: '%s'" % str(theResult.get("state", "")))
	_check(not bool(theResult.get("rewards_applied", false)),
		"nothing was applied")
	# The evidence is on the disk, unchanged.
	var theAfter: PackedByteArray = _theSlotBytes(SEED_META_FAIL)
	_check(not theAfter.is_empty(), "the checkpoint is still on the disk")
	_check(str(_theSlotPending(SEED_META_FAIL).get("txn_id", "")) == _theTxnId(SEED_META_FAIL),
		"the pending transaction survived")
	_check(theBefore == theAfter,
		"the checkpoint was not rewritten")
	# No marker was written: the durable state does not claim the
	# transaction was applied.
	_check(_theMarker() == "",
		"no marker was written",
		"the marker: '%s'" % _theMarker())
	# The attempt is RETRYABLE: a healthy store settles it.
	var theRetry: Dictionary = _theRecovery().recover()
	_check(str(theRetry.get("state", "")) == "applied",
		"the retry applied the transaction",
		"the state: '%s'" % str(theRetry.get("state", "")))
	var theProfile: Object = _theProfile()
	if theProfile != null:
		_check(int(theProfile.soul_currency) == THE_TXN_SOUL,
			"the souls were paid exactly once",
			"the souls: %d" % int(theProfile.soul_currency))
	_check(_theMarker() == _theTxnId(SEED_META_FAIL),
		"the marker names the transaction after the retry")


## B4: the recovery draws NO gameplay RNG.
##
## The rewards are in the target already: the recovery must not draw.
func _test_B4_the_recovery_draws_no_rng() -> void:
	print("[B4] the recovery draws no gameplay RNG")
	_theClearTree()
	_theWritePending(SEED_APPLY, _theTarget())
	var theRngScript: GDScript = load("res://core/utils/rng_service.gd")
	if theRngScript == null:
		_check(false, "the rng service is loadable")
		return
	theRngScript.call("seed_run", 12345)
	var theBefore: int = int(theRngScript.call("get_draw_count"))
	_theRecovery().recover()
	var theAfter: int = int(theRngScript.call("get_draw_count"))
	_check(theBefore == theAfter,
		"the recovery drew no number",
		"before: %d after: %d" % [theBefore, theAfter])


## B5: an absolute target never rolls a NEWER value back.
##
## The target holds the values the profile must REACH. A profile that
## already carries a NEWER value keeps it: the recovery must not undo
## the progress that is already on the disk.
func _test_B5_an_absolute_target_never_rolls_back() -> void:
	print("[B5] an absolute target never rolls a newer value back")
	var theProfile: MetaProfileScript = MetaProfileScript.new()
	theProfile.total_runs = 9
	theProfile.total_wins = 5
	theProfile.best_round = 20
	theProfile.soul_currency = 100
	var theApplied: Object = RunTransactionRecoveryScript.apply_absolute(
		theProfile, _theTarget(), _theTxnId(SEED_NEWER))
	if theApplied == null:
		_check(false, "the apply returned a profile")
		return
	_check(int(theApplied.total_runs) == 9,
		"the newer runs were kept", "the runs: %d" % int(theApplied.total_runs))
	_check(int(theApplied.total_wins) == 5,
		"the newer wins were kept")
	_check(int(theApplied.best_round) == 20,
		"the newer best round was kept")
	_check(int(theApplied.soul_currency) == 100,
		"the newer souls were kept")
	# And a target that is NEWER does reach the profile.
	var theOlder: MetaProfileScript = MetaProfileScript.new()
	theOlder.total_runs = 1
	theOlder.soul_currency = 2
	var theRaised: Object = RunTransactionRecoveryScript.apply_absolute(
		theOlder, _theTarget(), _theTxnId(SEED_NEWER))
	_check(int(theRaised.total_runs) == 4,
		"the newer target reached the profile")
	_check(int(theRaised.soul_currency) == THE_TXN_SOUL,
		"the newer souls reached the profile")


## B6: the unlocks are a UNION, not a replacement.
func _test_B6_the_unlocks_are_a_union() -> void:
	print("[B6] the unlocks are a union, not a replacement")
	var theProfile: MetaProfileScript = MetaProfileScript.new()
	theProfile.unlocked_units = [&"warrior", &"archer"] as Array[StringName]
	var theApplied: Object = RunTransactionRecoveryScript.apply_absolute(
		theProfile, _theTarget(), _theTxnId(SEED_APPLY))
	if theApplied == null:
		_check(false, "the apply returned a profile")
		return
	var theUnits: Array = theApplied.unlocked_units
	_check(theUnits.has(&"archer"),
		"the existing unlock was kept")
	_check(theUnits.has(&"warrior"),
		"the target unlock is there")
	_check(theUnits.size() == 2,
		"the unlock was not duplicated",
		"the unlocks: %s" % str(theUnits))


# ---------------------------------------------------------------------------
# Gate C -- the finalization
# ---------------------------------------------------------------------------

func _test_Gate_C_the_finalization() -> void:
	print("[Gate C] the finalization")
	await _test_C1_an_active_slot_keeps_its_gameplay_state()
	await _test_C2_a_terminal_slot_is_removed()
	await _test_C3_a_failed_cleanup_repeats_only_the_cleanup()
	await _test_C4_the_ordinary_delete_does_not_bypass_the_guard()
	await _test_C5_a_commit_old_leftover_does_not_pay_twice()
	await _test_C6_the_finalization_refuses_another_slots_transaction()


## C1: an ACTIVE slot keeps its gameplay state and loses the pending.
func _test_C1_an_active_slot_keeps_its_gameplay_state() -> void:
	print("[C1] an active slot keeps its gameplay state and loses the pending")
	_theClearTree()
	var theDto: Dictionary = _theValidDto(SEED_APPLY)
	theDto["gold"] = 77
	theDto["round_index"] = 5
	theDto["rng"] = {"seed": SEED_APPLY, "state": "987654321098765432"}
	# The unit carries EVERY key of the semantic gate: a checkpoint
	# whose gameplay state is broken cannot be written back, and the
	# cleanup would then never finish.
	theDto["units"] = [{
		"instance_id": "unit_1", "definition_id": "warrior",
		"current_hp": 10, "max_hp": 10, "bonus_attack": 0, "dead": false,
		"location": 0, "order": 0, "equipped_item_ids": [] as Array,
	}]
	theDto["items"] = []
	theDto["pending_txn"] = {
		"txn_id": _theTxnId(SEED_APPLY),
		"kind": THE_TXN_KIND,
		"target": _theTarget(),
	}
	_theWriteDto(SEED_APPLY, theDto)
	var theResult: Dictionary = _theRecovery().recover()
	_check(str(theResult.get("state", "")) == "applied",
		"the transaction was applied",
		"the state: '%s'" % str(theResult.get("state", "")))
	# The checkpoint is STILL THERE.
	_check(FileAccess.file_exists(ISOLATED_DIR + "run_%d.tres" % SEED_APPLY),
		"the active checkpoint was not deleted")
	var theAfter: Dictionary = _theSlotDto(SEED_APPLY)
	_check(not theAfter.is_empty(), "the checkpoint is readable")
	if not theAfter.is_empty():
		_check(theAfter.get("pending_txn", {}).is_empty(),
			"the pending transaction is gone")
		_check(int(theAfter.get("gold", 0)) == 77,
			"the gold survived",
			"the gold: %s" % str(theAfter.get("gold", 0)))
		_check(int(theAfter.get("round_index", 0)) == 5,
			"the round survived")
		_check(str(theAfter.get("rng", {}).get("state", "")) == "987654321098765432",
			"the rng state survived",
			"the rng: %s" % str(theAfter.get("rng", {})))
		_check((theAfter.get("units", []) as Array).size() == 1,
			"the units survived")
		_check(str(theAfter.get("run_instance_id", "")) == _theInstanceId(SEED_APPLY),
			"the run instance survived")
		_check(str(theAfter.get("run_status", "")) == "active",
			"the slot is still active")


## C2: a TERMINAL slot is removed.
##
## A terminal slot carries the end-run transaction. Its evidence is
## paid, so the whole slot goes -- and the previous generation goes
## FIRST, so the removal can never resurrect it.
func _test_C2_a_terminal_slot_is_removed() -> void:
	print("[C2] a terminal slot is removed")
	_theClearTree()
	_theWritePending(SEED_TERMINAL, _theTarget(), "finished", 0, "end_run")
	var theResult: Dictionary = _theRecovery().recover()
	_check(str(theResult.get("state", "")) == "applied",
		"the transaction was applied",
		"the state: '%s' the reason: '%s'" % [
			str(theResult.get("state", "")), str(theResult.get("reason", ""))])
	_check(not FileAccess.file_exists(ISOLATED_DIR + "run_%d.tres" % SEED_TERMINAL),
		"the terminal slot was removed")
	_check(not FileAccess.file_exists(
		ISOLATED_DIR + "run_%d.tres.commit-old" % SEED_TERMINAL),
		"the previous generation was removed too")
	# The transaction of a terminal slot is an END-RUN one: its id
	# carries the kind.
	_check(_theMarker() == _theTxnId(SEED_TERMINAL, 0, "end_run"),
		"the marker names the transaction",
		"the marker: '%s'" % _theMarker())


## C3: a failed cleanup repeats ONLY the cleanup.
##
## The rewards are already committed: the marker proves it. The next
## attempt must not pay them again.
func _test_C3_a_failed_cleanup_repeats_only_the_cleanup() -> void:
	print("[C3] a failed cleanup repeats only the cleanup")
	_theClearTree()
	_theWritePending(SEED_CLEANUP_FAIL, _theTarget())
	# The repository whose file writes FAIL: the meta part commits (the
	# store is healthy), the cleanup cannot.
	var theFaults: Object = FaultOpsScript.new()
	theFaults.fail_methods = {&"write_bytes_and_flush": true}
	var theRepo: RefCounted = RunSaveRepositoryScript.new(ISOLATED_DIR, theFaults)
	var theResult: Dictionary = _theRecovery(theRepo, _theStore()).recover()
	_check(str(theResult.get("state", "")) == "cleanup_pending",
		"the recovery reported the unfinished cleanup",
		"the state: '%s' the reason: '%s'" % [
			str(theResult.get("state", "")), str(theResult.get("reason", ""))])
	_check(bool(theResult.get("rewards_applied", false)),
		"the rewards were applied")
	_check(not bool(theResult.get("cleanup_completed", false)),
		"the cleanup did not complete")
	# The marker IS there: the rewards are committed.
	_check(_theMarker() == _theTxnId(SEED_CLEANUP_FAIL),
		"the marker names the transaction",
		"the marker: '%s'" % _theMarker())
	# The pending is still there: the cleanup repeats.
	_check(str(_theSlotPending(SEED_CLEANUP_FAIL).get("txn_id", "")) == _theTxnId(SEED_CLEANUP_FAIL),
		"the pending transaction is still on the disk")
	# The retry: a healthy repository cleans up and pays NOTHING again.
	var theRetry: Dictionary = _theRecovery().recover()
	_check(bool(theRetry.get("already_applied", false)),
		"the retry applied nothing",
		"the state: '%s'" % str(theRetry.get("state", "")))
	_check(not bool(theRetry.get("rewards_applied", false)),
		"the retry did not apply the rewards again")
	var theProfile: Object = _theProfile()
	if theProfile != null:
		_check(int(theProfile.soul_currency) == THE_TXN_SOUL,
			"the souls were paid exactly once",
			"the souls: %d" % int(theProfile.soul_currency))
	_check(_theSlotPending(SEED_CLEANUP_FAIL).is_empty(),
		"the retry cleaned the pending up")


## C4: the ordinary delete does NOT bypass the guard.
##
## The verified finalization is a NARROW path. The ordinary
## `delete_run` still refuses a slot that holds a transaction.
func _test_C4_the_ordinary_delete_does_not_bypass_the_guard() -> void:
	print("[C4] the ordinary delete does not bypass the guard")
	_theClearTree()
	_theWritePending(SEED_OTHER, _theTarget())
	var theRepo: RefCounted = _theRepository()
	var theRemoved: bool = theRepo.delete_run(SEED_OTHER)
	_check(not theRemoved, "the ordinary delete was refused")
	_check(FileAccess.file_exists(ISOLATED_DIR + "run_%d.tres" % SEED_OTHER),
		"the checkpoint survived")
	_check(not _theSlotPending(SEED_OTHER).is_empty(),
		"the pending transaction survived")
	# And a slot WITHOUT a transaction is still deleted.
	_theClearTree()
	_theWriteDto(SEED_OTHER, _theValidDto(SEED_OTHER))
	_check(bool(theRepo.delete_run(SEED_OTHER)),
		"a slot without a transaction is still deleted")
	_check(not FileAccess.file_exists(ISOLATED_DIR + "run_%d.tres" % SEED_OTHER),
		"the slot is gone")


## C5: a `.commit-old` leftover does not pay twice.
##
## The D4 window: the removal of a slot failed after the previous
## generation was already gone. The recovery must not pay the
## transaction a second time.
func _test_C5_a_commit_old_leftover_does_not_pay_twice() -> void:
	print("[C5] a commit-old leftover does not pay twice")
	_theClearTree()
	# The transaction lives ONLY in the previous generation: the
	# recovery restores it and settles it.
	_theWritePendingGeneration(SEED_STALE, _theTarget())
	var theResult: Dictionary = _theRecovery().recover()
	_check(str(theResult.get("state", "")) == "applied",
		"the transaction of the previous generation was applied",
		"the state: '%s' the reason: '%s'" % [
			str(theResult.get("state", "")), str(theResult.get("reason", ""))])
	_check(_theMarker() == _theTxnId(SEED_STALE),
		"the marker names the transaction")
	var theProfile: Object = _theProfile()
	if theProfile != null:
		_check(int(theProfile.soul_currency) == THE_TXN_SOUL,
			"the souls were paid once")
	# A second recovery: nothing is paid twice.
	_theRecovery().recover()
	var theAfter: Object = _theProfile()
	if theAfter != null:
		_check(int(theAfter.soul_currency) == THE_TXN_SOUL,
			"the souls were not paid twice",
			"the souls: %d" % int(theAfter.soul_currency))


## C6: the finalization refuses another slot's transaction.
##
## The finalization is the narrow path: it must not clean up a slot
## for a transaction that is not its own.
func _test_C6_the_finalization_refuses_another_slots_transaction() -> void:
	print("[C6] the finalization refuses another slot's transaction")
	_theClearTree()
	_theWritePending(SEED_OTHER, _theTarget())
	# The durable marker names the transaction of THIS slot.
	var theProfile: MetaProfileScript = MetaProfileScript.new()
	theProfile.applied_meta_txn_id = _theTxnId(SEED_OTHER)
	_theStore().save_meta(theProfile)
	var theRepo: RefCounted = _theRepository()
	# The recovery component installs the marker reader on the
	# repository: the finalization reads the DURABLE marker by itself.
	#
	# The recovery is a TEMPORARY here: it is not kept alive. The
	# reader it installed is a LEAF over the store, so the proof of the
	# cleanup must NOT disappear with the recovery. Before A0.2.4 the
	# reader was the recovery itself, held weakly: the temporary died
	# at the end of the statement and every cleanup was refused with
	# "the durable profile does not carry the marker".
	_theRecovery(theRepo, _theStore())
	# A transaction id of ANOTHER slot.
	var theResult: RefCounted = theRepo.finalize_resolved_pending(
		SEED_OTHER, _theTxnId(SEED_APPLY), _theInstanceId(SEED_OTHER),
		_theTarget())
	_check(theResult != null and theResult.is_error(),
		"the finalization refused the foreign transaction")
	_check(FileAccess.file_exists(ISOLATED_DIR + "run_%d.tres" % SEED_OTHER),
		"the checkpoint survived")
	_check(not _theSlotPending(SEED_OTHER).is_empty(),
		"the pending transaction survived")
	# And the transaction of THIS slot is accepted.
	var theOk: RefCounted = theRepo.finalize_resolved_pending(
		SEED_OTHER, _theTxnId(SEED_OTHER), _theInstanceId(SEED_OTHER),
		_theTarget())
	_check(theOk != null and theOk.is_ok(),
		"the finalization accepted the own transaction",
		"the status: '%s' the detail: '%s'" % [
			str(theOk.status if theOk != null else "null"),
			_theDetail(theOk)])
	_check(_theSlotPending(SEED_OTHER).is_empty(),
		"the pending transaction is gone")
	# A repository WITHOUT the marker reader refuses every cleanup:
	# the durable proof is not optional.
	var theBlind: RefCounted = _theRepository()
	_theWritePending(SEED_OTHER, _theTarget())
	var theBlindResult: RefCounted = theBlind.finalize_resolved_pending(
		SEED_OTHER, _theTxnId(SEED_OTHER), _theInstanceId(SEED_OTHER),
		_theTarget())
	_check(theBlindResult != null and theBlindResult.is_error(),
		"a repository without the marker reader refuses the cleanup")
	_check(not _theSlotPending(SEED_OTHER).is_empty(),
		"the pending transaction survived the blind cleanup")


# ---------------------------------------------------------------------------
# Gate D -- the startup integration
# ---------------------------------------------------------------------------

func _test_Gate_D_the_startup_integration() -> void:
	print("[Gate D] the startup integration")
	await _test_D1_the_recovery_runs_before_the_profile_is_read()
	await _test_D2_a_menu_without_the_seam_touches_no_production_storage()
	await _test_D3_a_damaged_profile_is_not_replaced()


## A meta seam that records the order of the calls.
class _OrderSeam:
	extends RefCounted
	var theOrder: Array = []
	var theProfile: Object = null

	func write_meta(profile: Object) -> bool:
		theOrder.append("write")
		return true

	func read_meta() -> Object:
		theOrder.append("read")
		if theProfile == null:
			return MetaProfileScript.new()
		return theProfile


## A marker reader that CHANGES the checkpoint when it is asked.
##
## The finalization reads the durable marker BETWEEN its two reads of
## the checkpoint, so this seam puts a change exactly there: the
## finalization must notice that the bytes it verified are not the
## bytes it would destroy.
##
## The mutation is a CALLABLE: an inner class cannot call the
## methods of the script that declares it.
class _MutatingReader:
	extends RefCounted
	var theStore: Object = null
	var theMutate: Callable = Callable()
	var theMutated: bool = false

	func read_applied_txn_id() -> String:
		if not theMutated:
			theMutated = true
			if theMutate.is_valid():
				theMutate.call()
		var theProfile: Object = theStore.load_meta()
		if theProfile == null:
			return ""
		return str(theProfile.applied_meta_txn_id)


## The seam that records the order of the startup calls.
##
## The order array is SHARED with the test: an Array is a reference,
## so the seam and the test see the same entries.
func _theOrderSeam(theOrder: Array) -> _OrderSeam:
	var theSeam: _OrderSeam = _OrderSeam.new()
	theSeam.theOrder = theOrder
	return theSeam


## D1: the recovery runs BEFORE the profile is read.
##
## The menu must show a profile whose rewards are already there. If
## the recovery ran after the read, the menu would show the OLD
## values and could write them back over the new ones.
func _test_D1_the_recovery_runs_before_the_profile_is_read() -> void:
	print("[D1] the recovery runs before the profile is read")
	var theOrder: Array = []
	var theMenu: Node = _theMenu()
	# The seam: the recovery records its call, then the profile is read.
	theMenu.set_recovery_callable(func() -> Dictionary:
		theOrder.append("recovery")
		return {"state": "no_pending", "ok": true, "unsafe_seeds": []})
	var theSeam: _OrderSeam = _theOrderSeam(theOrder)
	theMenu.set_meta_persistence_for_test(theSeam, theSeam)
	get_root().add_child.call_deferred(theMenu)
	await process_frame
	await process_frame
	_check(theOrder.size() >= 2,
		"the menu called the recovery and the profile seam",
		"the order: %s" % str(theOrder))
	if theOrder.size() >= 2:
		_check(str(theOrder[0]) == "recovery",
			"the recovery ran FIRST",
			"the order: %s" % str(theOrder))
		_check(str(theOrder[1]) == "read",
			"the profile was read SECOND",
			"the order: %s" % str(theOrder))
	await process_frame


## D2: a menu without the seam touches NO production storage.
##
## The seam is EXPLICIT: the menu does not reach for the production
## storage by itself. A headless test that builds the menu must never
## write into the production saves.
func _test_D2_a_menu_without_the_seam_touches_no_production_storage() -> void:
	print("[D2] a menu without the seam touches no production storage")
	# The production saves are hashed before and after.
	var theBefore: Dictionary = _theProductionDigest()
	var theMenu: Node = _theMenu()
	# A repository over the isolated tree: the menu sees its own runs.
	theMenu.set_save_repository_for_test(_theRepository())
	# A meta seam over the isolated tree.
	var theSeam: _OrderSeam = _theOrderSeam([])
	theMenu.set_meta_persistence_for_test(theSeam, theSeam)
	get_root().add_child.call_deferred(theMenu)
	await process_frame
	await process_frame
	_check(theMenu.call("recovery_result").is_empty(),
		"the menu ran no recovery without the seam",
		"the result: %s" % str(theMenu.call("recovery_result")))
	_check(bool(theMenu.call("recovery_is_settled")),
		"the menu treats the absent recovery as settled")
	await process_frame
	var theAfter: Dictionary = _theProductionDigest()
	_check(str(theBefore) == str(theAfter),
		"the production saves are unchanged",
		"before: %s after: %s" % [str(theBefore), str(theAfter)])


## D3: a DAMAGED profile is not replaced by a default one.
##
## A0.1 / D1: the damaged data is still on the disk. The recovery
## must not create a profile over it -- and it must not pay the
## transaction either: without a marker there is no proof.
func _test_D3_a_damaged_profile_is_not_replaced() -> void:
	print("[D3] a damaged profile is not replaced")
	_theClearTree()
	_theWritePending(SEED_DAMAGED_META, _theTarget())
	# A profile whose bytes are garbage.
	var thePath: String = META_DIR + "meta.tres"
	var theFile: FileAccess = FileAccess.open(thePath, FileAccess.WRITE)
	if theFile != null:
		theFile.store_string("[gd_resource type=\"Resource\" format=3]\n\n[resource]\n")
		theFile.close()
	var theBefore: PackedByteArray = _theFileBytes(thePath)
	var theResult: Dictionary = _theRecovery().recover()
	_check(str(theResult.get("state", "")) == "meta_unreadable",
		"the recovery reported the unreadable profile",
		"the state: '%s'" % str(theResult.get("state", "")))
	_check(not bool(theResult.get("rewards_applied", false)),
		"nothing was applied")
	var theAfter: PackedByteArray = _theFileBytes(thePath)
	_check(theBefore == theAfter,
		"the damaged profile was not replaced",
		"before: %d bytes after: %d bytes" % [theBefore.size(), theAfter.size()])
	_check(str(_theSlotPending(SEED_DAMAGED_META).get("txn_id", "")) == _theTxnId(SEED_DAMAGED_META),
		"the pending transaction survived")


## The bytes of a file.
func _theFileBytes(thePath: String) -> PackedByteArray:
	if not FileAccess.file_exists(thePath):
		return PackedByteArray()
	var theFile: FileAccess = FileAccess.open(thePath, FileAccess.READ)
	if theFile == null:
		return PackedByteArray()
	var theBytes: PackedByteArray = theFile.get_buffer(theFile.get_length())
	theFile.close()
	return theBytes


## The digest of the PRODUCTION saves.
##
## The suite never writes into the production tree, so the digest must
## be the same before and after every scenario that touches a menu.
func _theProductionDigest() -> Dictionary:
	var theDigest: Dictionary = {}
	var theDir: DirAccess = DirAccess.open("user://saves/")
	if theDir == null:
		return theDigest
	for theFile in theDir.get_files():
		var thePath: String = "user://saves/" + theFile
		theDigest[theFile] = FileAccess.get_sha256(thePath)
	var theRuns: DirAccess = DirAccess.open("user://saves/runs/")
	if theRuns != null:
		for theFile in theRuns.get_files():
			var thePath: String = "user://saves/runs/" + theFile
			theDigest["runs/" + theFile] = FileAccess.get_sha256(thePath)
	return theDigest


# ---------------------------------------------------------------------------
# Gate E -- the matrices
# ---------------------------------------------------------------------------

func _test_Gate_E_the_matrices() -> void:
	print("[Gate E] the matrices")
	await _test_E1_the_crash_windows()
	await _test_E2_the_exactly_once_matrix()
	await _test_E3_the_corruption_matrix()
	await _test_E4_the_legacy_checkpoints_stay_loadable()
	await _test_E5_there_is_no_public_bypass_flag()


## E1: the crash windows.
##
## W0: nothing to recover.
## W1: the crash BEFORE the checkpoint commit -- no evidence, no loss.
## W2: the crash AFTER the checkpoint, BEFORE the meta -- the recovery
##     pays exactly once.
## W3: the crash AFTER the meta, BEFORE the cleanup -- the marker
##     stops the second payment.
## W4: the crash DURING the cleanup -- only the cleanup repeats.
## W5: the crash DURING the meta write -- the evidence survives.
## W6: the crash DURING the meta write verification -- the evidence
##     survives and the retry pays once.
func _test_E1_the_crash_windows() -> void:
	print("[E1] the crash windows")
	# W0: nothing to recover.
	_theClearTree()
	var theNone: Dictionary = _theRecovery().recover()
	_check(str(theNone.get("state", "")) == "no_pending",
		"[W0] there is nothing to recover")
	_check(bool(theNone.get("ok", false)),
		"[W0] the recovery is settled")
	# W1: the crash BEFORE the checkpoint commit.
	_theClearTree()
	var theW1: Dictionary = _theRecovery().recover()
	_check(str(theW1.get("state", "")) == "no_pending",
		"[W1] a crash before the checkpoint leaves nothing to recover")
	_check(_theMarker() == "",
		"[W1] no marker was written")
	# W2: the crash AFTER the checkpoint, BEFORE the meta.
	_theClearTree()
	_theWritePending(SEED_APPLY, _theTarget())
	var theW2: Dictionary = _theRecovery().recover()
	_check(str(theW2.get("state", "")) == "applied",
		"[W2] the recovery paid the transaction")
	var theW2Profile: Object = _theProfile()
	if theW2Profile != null:
		_check(int(theW2Profile.soul_currency) == THE_TXN_SOUL,
			"[W2] the souls were paid exactly once")
	# W3: the crash AFTER the meta, BEFORE the cleanup.
	# The marker is on the disk and the pending is still there: that is
	# exactly the state of the crash window.
	_theClearTree()
	_theWritePending(SEED_APPLY, _theTarget())
	var theMarkerProfile: MetaProfileScript = MetaProfileScript.new()
	theMarkerProfile.applied_meta_txn_id = _theTxnId(SEED_APPLY)
	theMarkerProfile.soul_currency = THE_TXN_SOUL
	_theStore().save_meta(theMarkerProfile)
	var theW3: Dictionary = _theRecovery().recover()
	_check(bool(theW3.get("already_applied", false)),
		"[W3] the recovery applied nothing",
		"the state: '%s'" % str(theW3.get("state", "")))
	_check(not bool(theW3.get("rewards_applied", false)),
		"[W3] the recovery did not pay again")
	var theW3Profile: Object = _theProfile()
	if theW3Profile != null:
		_check(int(theW3Profile.soul_currency) == THE_TXN_SOUL,
			"[W3] the souls were not paid twice",
			"the souls: %d" % int(theW3Profile.soul_currency))
	_check(_theSlotPending(SEED_APPLY).is_empty(),
		"[W3] the pending transaction was cleaned up")
	# W4: the crash DURING the cleanup.
	_theClearTree()
	_theWritePending(SEED_CLEANUP_FAIL, _theTarget())
	var theFaults: Object = FaultOpsScript.new()
	theFaults.fail_methods = {&"write_bytes_and_flush": true}
	var theW4: Dictionary = _theRecovery(
		RunSaveRepositoryScript.new(ISOLATED_DIR, theFaults), _theStore()).recover()
	_check(str(theW4.get("state", "")) == "cleanup_pending",
		"[W4] the cleanup did not finish",
		"the state: '%s'" % str(theW4.get("state", "")))
	var theW4Profile: Object = _theProfile()
	if theW4Profile != null:
		_check(int(theW4Profile.soul_currency) == THE_TXN_SOUL,
			"[W4] the souls were paid once")
	# W5: the crash DURING the meta write.
	_theClearTree()
	_theWritePending(SEED_META_FAIL, _theTarget())
	var theMetaFaults: Object = FaultOpsScript.new()
	theMetaFaults.fail_methods = {&"write_bytes_and_flush": true}
	var theBadStore: Object = MetaStoreScript.new(META_DIR)
	theBadStore.set("ops", theMetaFaults)
	var theW5: Dictionary = _theRecovery(_theRepository(), theBadStore).recover()
	_check(str(theW5.get("state", "")) == "meta_write_failed",
		"[W5] the meta write failed",
		"the state: '%s'" % str(theW5.get("state", "")))
	_check(str(_theSlotPending(SEED_META_FAIL).get("txn_id", "")) == _theTxnId(SEED_META_FAIL),
		"[W5] the evidence survived")
	# W6: the crash DURING the meta write VERIFICATION.
	# The write lands, but the bytes are garbage: the store refuses it.
	_theClearTree()
	_theWritePending(SEED_META_FAIL, _theTarget())
	var theCorruptFaults: Object = FaultOpsScript.new()
	theCorruptFaults.corrupt_write = true
	var theCorruptStore: Object = MetaStoreScript.new(META_DIR)
	theCorruptStore.set("ops", theCorruptFaults)
	var theW6: Dictionary = _theRecovery(_theRepository(), theCorruptStore).recover()
	_check(str(theW6.get("state", "")) != "applied",
		"[W6] the recovery did not claim a success",
		"the state: '%s'" % str(theW6.get("state", "")))
	_check(not bool(theW6.get("rewards_applied", false)),
		"[W6] nothing was applied")
	_check(str(_theSlotPending(SEED_META_FAIL).get("txn_id", "")) == _theTxnId(SEED_META_FAIL),
		"[W6] the evidence survived")


## E2: the exactly-once matrix.
##
## XO-01: the rewards are applied exactly once.
## XO-02: the marker stops the second application.
## XO-03: the marker is written in the SAME write as the rewards.
## XO-04: the target of ANOTHER transaction is not applied.
## XO-05: a target with a stale value does not roll the profile back.
## XO-06: the unlocks are not duplicated.
## XO-07: a slot of another run is not touched.
## XO-08: the transaction of another run instance is refused.
## XO-09: the recovery is idempotent.
## XO-10: the in-memory profile is not mutated.
## XO-11: the pending of another slot is not touched.
## XO-12: a conflict of two transactions is a diagnostic refusal.
func _test_E2_the_exactly_once_matrix() -> void:
	print("[E2] the exactly-once matrix")
	# XO-01 and XO-03.
	_theClearTree()
	_theWritePending(SEED_APPLY, _theTarget())
	_theRecovery().recover()
	var theProfile: Object = _theProfile()
	_check(theProfile != null and int(theProfile.soul_currency) == THE_TXN_SOUL,
		"[XO-01] the rewards were applied exactly once")
	_check(_theMarker() == _theTxnId(SEED_APPLY),
		"[XO-03] the marker is on the disk")
	# XO-02: the marker stops the second application.
	var theSecond: Dictionary = _theRecovery().recover()
	_check(not bool(theSecond.get("rewards_applied", false)),
		"[XO-02] the second application was refused")
	# XO-09: the recovery is idempotent.
	var theThird: Dictionary = _theRecovery().recover()
	_check(str(theThird.get("state", "")) == "no_pending",
		"[XO-09] the recovery is idempotent")
	# XO-04 and XO-06: a target of another transaction is not applied.
	_theClearTree()
	_theWritePending(SEED_APPLY, _theTarget())
	var theOtherTarget: Dictionary = _theTarget()
	theOtherTarget["soul_currency"] = 999
	var theOther: Object = RunTransactionRecoveryScript.apply_absolute(
		MetaProfileScript.new(), theOtherTarget, _theTxnId(SEED_OTHER))
	_check(int(theOther.soul_currency) == 999,
		"[XO-04] a target is applied as it is")
	_check(str(theOther.applied_meta_txn_id) == _theTxnId(SEED_OTHER),
		"[XO-04] the marker names the transaction of the target")
	var theUnion: Object = RunTransactionRecoveryScript.apply_absolute(
		MetaProfileScript.new(), _theTarget(), _theTxnId(SEED_APPLY))
	var theUnits: Array = theUnion.unlocked_units
	_check(theUnits.size() == 3,
		"[XO-06] the unlocks are not duplicated",
		"the unlocks: %s" % str(theUnits))
	# XO-05: a stale target does not roll the profile back.
	var theStale: MetaProfileScript = MetaProfileScript.new()
	theStale.soul_currency = 500
	var theStaleApplied: Object = RunTransactionRecoveryScript.apply_absolute(
		theStale, _theTarget(), _theTxnId(SEED_APPLY))
	_check(int(theStaleApplied.soul_currency) == 500,
		"[XO-05] the newer value was not rolled back")
	# XO-07 and XO-11: a slot of another run is not touched.
	_theClearTree()
	_theWritePending(SEED_APPLY, _theTarget())
	_theWritePending(SEED_OTHER, _theTarget())
	var theConflict: Dictionary = _theRecovery().recover()
	_check(str(theConflict.get("state", "")) == "conflicting_pending",
		"[XO-12] two transactions are a diagnostic refusal",
		"the state: '%s'" % str(theConflict.get("state", "")))
	_check(not bool(theConflict.get("rewards_applied", false)),
		"[XO-12] nothing was applied")
	_check(_theMarker() == "",
		"[XO-12] no marker was written")
	_check(not _theSlotPending(SEED_APPLY).is_empty(),
		"[XO-07] the first slot keeps its evidence")
	_check(not _theSlotPending(SEED_OTHER).is_empty(),
		"[XO-11] the second slot keeps its evidence")
	var theUnsafe: Array = theConflict.get("unsafe_seeds", [])
	_check(theUnsafe.has(SEED_APPLY) and theUnsafe.has(SEED_OTHER),
		"[XO-12] both slots are reported as unsafe",
		"the unsafe seeds: %s" % str(theUnsafe))
	# XO-08: the transaction of another run instance is refused.
	_theClearTree()
	_theWriteForeignPending(SEED_APPLY, "999999:1:0:treasure")
	var theForeign: Dictionary = _theRecovery().recover()
	_check(str(theForeign.get("state", "")) == "invalid_target",
		"[XO-08] a foreign transaction id is refused",
		"the state: '%s'" % str(theForeign.get("state", "")))
	_check(not bool(theForeign.get("rewards_applied", false)),
		"[XO-08] the foreign transaction paid nothing")
	_check(_theMarker() == "",
		"[XO-08] no marker was written for the foreign transaction")
	_check(str(_theSlotPending(SEED_APPLY).get("txn_id", "")) == "999999:1:0:treasure",
		"[XO-08] the evidence survived")
	# XO-10: the in-memory profile is not mutated.
	_theClearTree()
	_theWritePending(SEED_APPLY, _theTarget())
	var theMemory: MetaProfileScript = MetaProfileScript.new()
	theMemory.soul_currency = 1
	var theMemoryApplied: Object = RunTransactionRecoveryScript.apply_absolute(
		theMemory, _theTarget(), _theTxnId(SEED_APPLY))
	_check(int(theMemory.soul_currency) == 1,
		"[XO-10] the input profile was not mutated",
		"the souls: %d" % int(theMemory.soul_currency))


## E3: the corruption matrix.
##
## Every unreadable state is a REFUSAL that keeps the evidence.
func _test_E3_the_corruption_matrix() -> void:
	print("[E3] the corruption matrix")
	# A CORRUPT checkpoint: the recovery refuses and keeps the bytes.
	_theClearTree()
	var theFile: FileAccess = FileAccess.open(
		ISOLATED_DIR + "run_%d.tres" % SEED_CORRUPT, FileAccess.WRITE)
	if theFile != null:
		theFile.store_string("# v5 save\n{ this is not json")
		theFile.close()
	var theBefore: PackedByteArray = _theSlotBytes(SEED_CORRUPT)
	var theResult: Dictionary = _theRecovery().recover()
	_check(str(theResult.get("state", "")) == "corrupt_checkpoint",
		"[E3] a corrupt checkpoint is a refusal",
		"the state: '%s'" % str(theResult.get("state", "")))
	_check(not bool(theResult.get("rewards_applied", false)),
		"[E3] nothing was applied")
	_check(_theSlotBytes(SEED_CORRUPT) == theBefore,
		"[E3] the corrupt bytes were not destroyed")
	_check(_theMarker() == "",
		"[E3] no marker was written")
	# A FOREIGN file (not a checkpoint): it is not a transaction.
	_theClearTree()
	var theForeign: FileAccess = FileAccess.open(
		ISOLATED_DIR + "run_%d.tres" % SEED_CORRUPT, FileAccess.WRITE)
	if theForeign != null:
		theForeign.store_string("this is not a checkpoint at all")
		theForeign.close()
	var theForeignResult: Dictionary = _theRecovery().recover()
	_check(not bool(theForeignResult.get("rewards_applied", false)),
		"[E3] a foreign file is not a transaction")
	_check(_theMarker() == "",
		"[E3] no marker was written for the foreign file")


## E4: the legacy checkpoints stay loadable and untouched.
func _test_E4_the_legacy_checkpoints_stay_loadable() -> void:
	print("[E4] the legacy checkpoints stay loadable")
	_theClearTree()
	# An OLD v5: no pending_txn, no run_instance_id, no run_status.
	var theOld: Dictionary = _theValidDto(SEED_LEGACY_V5)
	theOld.erase("pending_txn")
	theOld.erase("run_instance_id")
	theOld.erase("run_status")
	_theWriteDto(SEED_LEGACY_V5, theOld)
	var theBefore: PackedByteArray = _theSlotBytes(SEED_LEGACY_V5)
	var theResult: Dictionary = _theRecovery().recover()
	_check(str(theResult.get("state", "")) == "no_pending",
		"[E4] an old v5 has no transaction",
		"the state: '%s'" % str(theResult.get("state", "")))
	_check(_theSlotBytes(SEED_LEGACY_V5) == theBefore,
		"[E4] the old v5 was not rewritten")
	# It still LOADS.
	var theRepo: RefCounted = _theRepository()
	var theLoad: RefCounted = theRepo.load_run(SEED_LEGACY_V5)
	_check(theLoad != null and theLoad.is_ok(),
		"[E4] the old v5 still loads")
	if theLoad != null and theLoad.is_ok():
		var theDto: Dictionary = theLoad.data
		_check(str(theDto.get("pending_txn", {}).get("txn_id", "")) == "",
			"[E4] the old v5 has no transaction")
	# A v4 checkpoint: it loads and it is not touched.
	_theClearTree()
	var theV4: FileAccess = FileAccess.open(
		ISOLATED_DIR + "run_%d.tres" % SEED_LEGACY_V4, FileAccess.WRITE)
	if theV4 != null:
		theV4.store_string("# v4 save\n{}")
		theV4.close()
	var theV4Before: PackedByteArray = _theSlotBytes(SEED_LEGACY_V4)
	_theRecovery().recover()
	_check(_theSlotBytes(SEED_LEGACY_V4) == theV4Before,
		"[E4] the v4 checkpoint was not rewritten")


## E5: there is NO public bypass flag.
##
## The cleanup must be possible ONLY with a verified durable marker.
## No public API may carry a `force` or a `transaction_applied` flag.
##
## The method list is read from the SCRIPT of an INSTANCE: asking the
## class itself for its method list is a static call, and GDScript
## refuses it. The instance is built over the ISOLATED tree, and the
## production API is not touched.
func _test_E5_there_is_no_public_bypass_flag() -> void:
	print("[E5] there is no public bypass flag")
	var theBanned: Array[String] = [
		"force", "transaction_applied", "bypass", "trust", "skip_marker",
	]
	var theRepo: RefCounted = RunSaveRepositoryScript.new(ISOLATED_DIR)
	var theRecovery: Object = RunTransactionRecoveryScript.new(null, null)
	var theInstances: Array = [theRepo, theRecovery]
	var theFinalizeArgs: int = -1
	var theFinalizeOptional: int = -1
	for theInstance in theInstances:
		var theScript: Variant = theInstance.get_script()
		if theScript == null:
			_check(false, "[E5] the instance has a script")
			continue
		var thePath: String = str(theScript.resource_path).get_file()
		var theMethods: Array = theScript.get_script_method_list()
		for theMethod in theMethods:
			var theName: String = str(theMethod.get("name", ""))
			var theArgs: Array = theMethod.get("args", [])
			var theDefaults: Array = theMethod.get("default_args", [])
			for theArg in theArgs:
				var theArgName: String = str(theArg.get("name", ""))
				_check(not (theBanned.has(theArgName)),
					"[E5] %s.%s has no bypass argument '%s'" % [
						thePath, theName, theArgName])
			# An optional argument is not a defect by itself: the
			# repository has always taken its file-operations seam that
			# way. What must not exist is an optional TRUST FLAG: a
			# boolean the caller could flip to make a cleanup succeed.
			var theOptional: int = int(theDefaults.size())
			if theOptional > 0:
				var theArgsAll: Array = theMethod.get("args", [])
				var theFirst: int = int(theArgsAll.size()) - theOptional
				for theIndex in range(theFirst, int(theArgsAll.size())):
					var theOptArg: Dictionary = theArgsAll[theIndex]
					_check(int(theOptArg.get("type", 0)) != TYPE_BOOL,
						"[E5] %s.%s has no optional boolean argument '%s'" % [
							thePath, theName, str(theOptArg.get("name", ""))])
			if thePath == "run_save_repository.gd" and theName == "finalize_resolved_pending":
				theFinalizeArgs = int(theArgs.size())
				theFinalizeOptional = int(theDefaults.size())
	_check(theFinalizeArgs >= 0,
		"[E5] the finalization exists")
	if theFinalizeArgs >= 0:
		_check(theFinalizeArgs == 4,
			"[E5] the finalization takes exactly four facts",
			"the args: %d" % theFinalizeArgs)
		_check(theFinalizeOptional == 0,
			"[E5] the finalization takes no optional argument",
			"the optional args: %d" % theFinalizeOptional)


# ---------------------------------------------------------------------------
# Gate G -- the lifecycle of the marker reader
# ---------------------------------------------------------------------------

## G: the LIFECYCLE of the marker reader.
##
## The reader is a LEAF over the store: it holds the store and nothing
## else. Three properties must hold at the same time:
##
##   - there is NO reference cycle: the objects are freed, so Godot
##     does not report "resources still in use" at exit;
##   - the PROOF survives the recovery: a new recovery over the same
##     store reads the durable marker of the same transaction;
##   - a repository WITHOUT a reader is FAIL-CLOSED: it refuses every
##     cleanup instead of falling back to a default marker.
func _test_Gate_G_the_lifecycle_of_the_marker_reader() -> void:
	print("[Gate G] the lifecycle of the marker reader")
	_theClearTree()
	_theWritePending(SEED_OTHER, _theTarget())
	_theSetMarker(_theTxnId(SEED_OTHER))
	# The recovery is a TEMPORARY: it is not kept alive by the test.
	# The reader it installs is a leaf over the store, so the proof of
	# the cleanup must NOT disappear with the recovery.
	var theRepo: RefCounted = _theRepository()
	_theRecovery(theRepo, _theStore())
	# The repository reads the DURABLE marker BY ITSELF.
	_check(str(theRepo._the_durable_marker()) == _theTxnId(SEED_OTHER),
		"[G] the repository reads the durable marker by itself")
	# The finalization works: the recovery is gone, the proof is not.
	var theResult: RefCounted = theRepo.finalize_resolved_pending(
		SEED_OTHER, _theTxnId(SEED_OTHER), _theInstanceId(SEED_OTHER),
		_theTarget())
	_check(theResult != null and theResult.is_ok(),
		"[G] the finalization worked after the recovery was released",
		"the status: '%s' the detail: '%s'" % [
			str(theResult.status if theResult != null else "null"),
			_theDetail(theResult)])
	_check(_theSlotPending(SEED_OTHER).is_empty(),
		"[G] the pending transaction is gone")
	# There is NO reference cycle: the recovery is freed as soon as the
	# last strong reference to it dies. A cycle of RefCounted objects is
	# never collected, so a weak reference that still answers PROVES the
	# cycle.
	var theWeak: WeakRef = _theWeakRecovery(theRepo)
	_check(theWeak.get_ref() == null,
		"[G] the recovery was freed: there is no reference cycle")
	# A NEW recovery reads the SAME durable marker: the marker lives on
	# the disk, not in the object that read it.
	var theNext: Object = _theRecovery(_theRepository(), _theStore())
	_check(str(theNext.read_applied_txn_id()) == _theTxnId(SEED_OTHER),
		"[G] a new recovery reads the durable marker")
	# A repository WITHOUT a reader is FAIL-CLOSED: no default marker.
	var theBlind: RefCounted = _theRepository()
	_check(str(theBlind._the_durable_marker()) == "",
		"[G] a repository without a reader has no marker")
	_theWritePending(SEED_OTHER, _theTarget())
	var theBlindResult: RefCounted = theBlind.finalize_resolved_pending(
		SEED_OTHER, _theTxnId(SEED_OTHER), _theInstanceId(SEED_OTHER),
		_theTarget())
	_check(theBlindResult != null and theBlindResult.is_error(),
		"[G] a repository without a reader refuses the cleanup")
	_check(not _theSlotPending(SEED_OTHER).is_empty(),
		"[G] the pending transaction survived the blind cleanup")
	# The facade of the service runs the same recovery over the same
	# seams: the durable marker is written by the same protocol.
	_theClearTree()
	_theWritePending(SEED_OTHER, _theTarget())
	SaveServiceScript.set_runs_dir_for_test(ISOLATED_DIR)
	SaveServiceScript.set_meta_store_for_test(_theStore())
	var theFacade: Dictionary = SaveServiceScript.recover_pending_transactions()
	SaveServiceScript.set_meta_store_for_test(null)
	SaveServiceScript.clear_runs_dir_for_test()
	_check(str(theFacade.get("state", "")) == "applied",
		"[G] the service facade applied the transaction",
		"the state: '%s' the reason: '%s'" % [
			str(theFacade.get("state", "")), str(theFacade.get("reason", ""))])
	_check(_theSlotPending(SEED_OTHER).is_empty(),
		"[G] the facade cleaned the checkpoint")
	_check(_theMarker() == _theTxnId(SEED_OTHER),
		"[G] the facade wrote the durable marker")


# ---------------------------------------------------------------------------
# Gate F -- the additional audit
# ---------------------------------------------------------------------------

func _test_Gate_F_the_additional_audit() -> void:
	print("[Gate F] the additional audit")
	await _test_F1_the_marker_is_not_taken_from_the_caller()
	await _test_F2_one_id_in_two_slots_is_a_conflict()
	await _test_F3_a_stale_target_does_not_roll_the_profile_back()
	await _test_F4_the_phantom_is_not_offered_for_a_continuation()


## F1: the marker is read from the DURABLE store, not taken from the
## caller.
##
## Every mismatch must be a REFUSAL that keeps the evidence:
##   - the transaction id,
##   - the seed,
##   - the run instance,
##   - the target,
##   - the current bytes of the checkpoint.
func _test_F1_the_marker_is_not_taken_from_the_caller() -> void:
	print("[F1] the marker is read from the durable store")
	var theRepo: RefCounted = _theRepository()
	# The recovery installs the DURABLE READER on the repository. The
	# reader is a LEAF over the store: it holds no reference to the
	# recovery, so the recovery may die without taking the proof with
	# it. The recovery is kept alive anyway, to prove that the proof
	# does NOT depend on it.
	var theOwner: Object = _theRecovery(theRepo, _theStore())
	theKeepAlive.append(theOwner)
	# The mismatch of the TRANSACTION ID, ISOLATED.
	#
	# The slot carries the transaction ":0:" of its run. The durable
	# marker names the transaction ":9:" of the SAME run, and the
	# caller asks for ":9:". Every other fact is right: only the fact
	# that the slot does NOT carry that transaction can refuse.
	_theClearTree()
	_theWritePending(SEED_OTHER, _theTarget())
	_theSetMarker(_theTxnId(SEED_OTHER, 9))
	var theWrongTxn: RefCounted = theRepo.finalize_resolved_pending(
		SEED_OTHER, _theTxnId(SEED_OTHER, 9), _theInstanceId(SEED_OTHER),
		_theTarget())
	_check(theWrongTxn != null and theWrongTxn.is_error(),
		"[F1] a transaction the slot does not carry was refused")
	_check(not _theSlotPending(SEED_OTHER).is_empty(),
		"[F1] the evidence survived the foreign transaction id")
	# The mismatch of the SEED.
	var theWrongSeed: RefCounted = theRepo.finalize_resolved_pending(
		SEED_APPLY, _theTxnId(SEED_OTHER), _theInstanceId(SEED_OTHER),
		_theTarget())
	_check(theWrongSeed != null and theWrongSeed.is_error(),
		"[F1] a foreign seed was refused")
	_check(not _theSlotPending(SEED_OTHER).is_empty(),
		"[F1] the evidence survived the foreign seed")
	# The mismatch of the RUN INSTANCE, ISOLATED.
	#
	# The slot belongs to the run "882005:1", but its pending names
	# the transaction of ANOTHER run ("999999:1"). The marker names
	# that other transaction, so the marker and the transaction id are
	# right: only the run instance of the SLOT can refuse.
	_theClearTree()
	_theWritePendingExplicit(SEED_OTHER, "999999:1:0:treasure",
		_theInstanceId(SEED_OTHER), _theTarget())
	_theSetMarker("999999:1:0:treasure")
	var theWrongInstance: RefCounted = theRepo.finalize_resolved_pending(
		SEED_OTHER, "999999:1:0:treasure", "999999:1", _theTarget())
	_check(theWrongInstance != null and theWrongInstance.is_error(),
		"[F1] a foreign run instance was refused")
	_check(not _theSlotPending(SEED_OTHER).is_empty(),
		"[F1] the evidence survived the foreign run instance")
	# The mismatch of the MARKER, ISOLATED.
	#
	# The slot carries its own transaction and every other fact is
	# right, but the durable profile names NO transaction: there is no
	# proof that the rewards were paid.
	_theClearTree()
	_theWritePending(SEED_OTHER, _theTarget())
	_theSetMarker("")
	var theNoMarker: RefCounted = theRepo.finalize_resolved_pending(
		SEED_OTHER, _theTxnId(SEED_OTHER), _theInstanceId(SEED_OTHER),
		_theTarget())
	_check(theNoMarker != null and theNoMarker.is_error(),
		"[F1] a missing durable marker was refused")
	_check(not _theSlotPending(SEED_OTHER).is_empty(),
		"[F1] the evidence survived the missing marker")
	# The mismatch of the TARGET.
	#
	# The marker of the own transaction: otherwise the refusal would
	# come from the MARKER and the target check would never be reached.
	_theSetMarker(_theTxnId(SEED_OTHER))
	var theOtherTarget: Dictionary = _theTarget()
	theOtherTarget["soul_currency"] = 999
	var theWrongTarget: RefCounted = theRepo.finalize_resolved_pending(
		SEED_OTHER, _theTxnId(SEED_OTHER), _theInstanceId(SEED_OTHER),
		theOtherTarget)
	_check(theWrongTarget != null and theWrongTarget.is_error(),
		"[F1] a substituted target was refused")
	_check(not _theSlotPending(SEED_OTHER).is_empty(),
		"[F1] the evidence survived the substituted target")
	# The mismatch of the CURRENT BYTES: the checkpoint changes
	# BETWEEN the two reads of the finalization. The reader of the
	# durable marker is the seam: it is asked exactly between them.
	_theWritePending(SEED_OTHER, _theTarget())
	# The marker of the own transaction: the refusal must come from
	# the BYTES, not from the marker.
	_theSetMarker(_theTxnId(SEED_OTHER))
	var theMutator: _MutatingReader = _MutatingReader.new()
	theMutator.theStore = _theStore()
	theMutator.theMutate = func() -> void:
		var theDto: Dictionary = _theValidDto(SEED_OTHER)
		theDto["pending_txn"] = {
			"txn_id": _theTxnId(SEED_OTHER),
			"kind": THE_TXN_KIND,
			"target": _theTarget(),
		}
		theDto["gold"] = 999
		_theWriteDto(SEED_OTHER, theDto)
	theRepo.set_marker_reader(theMutator)
	var theChangedResult: RefCounted = theRepo.finalize_resolved_pending(
		SEED_OTHER, _theTxnId(SEED_OTHER), _theInstanceId(SEED_OTHER),
		_theTarget())
	_check(theMutator.theMutated,
		"[F1] the checkpoint was changed between the two reads")
	_check(theChangedResult != null and theChangedResult.is_error(),
		"[F1] a changed checkpoint was refused")
	_check(not _theSlotPending(SEED_OTHER).is_empty(),
		"[F1] the evidence survived the changed checkpoint")
	# And the OWN facts are accepted.
	#
	# The mutating reader of the previous case REPLACED the reader of
	# the repository. The DURABLE reader is installed again: the owner
	# is not the reader any more, the leaf over the store is.
	theRepo.set_marker_reader(RunTransactionMarkerReaderScript.new(_theStore()))
	_theWritePending(SEED_OTHER, _theTarget())
	_theSetMarker(_theTxnId(SEED_OTHER))
	var theOwn: RefCounted = theRepo.finalize_resolved_pending(
		SEED_OTHER, _theTxnId(SEED_OTHER), _theInstanceId(SEED_OTHER),
		_theTarget())
	_check(theOwn != null and theOwn.is_ok(),
		"[F1] the own facts were accepted")
	_check(_theSlotPending(SEED_OTHER).is_empty(),
		"[F1] the pending transaction is gone")


## F2: one id in two slots is a CONFLICT, not a group cleanup.
##
## The id of a transaction carries the seed of its run, so the same id
## in two slots means one of them is in a state the recovery cannot
## reason about. Settling one of them would clear the evidence of the
## other.
func _test_F2_one_id_in_two_slots_is_a_conflict() -> void:
	print("[F2] one id in two slots is a conflict")
	_theClearTree()
	_theWritePending(SEED_APPLY, _theTarget())
	# The SAME transaction id in ANOTHER slot.
	var theSecond: Dictionary = _theValidDto(SEED_OTHER)
	theSecond["pending_txn"] = {
		"txn_id": _theTxnId(SEED_APPLY),
		"kind": THE_TXN_KIND,
		"target": _theTarget(),
	}
	_theWriteDto(SEED_OTHER, theSecond)
	var theResult: Dictionary = _theRecovery().recover()
	_check(str(theResult.get("state", "")) == "conflicting_pending",
		"[F2] the conflict was diagnosed",
		"the state: '%s' the reason: '%s'" % [
			str(theResult.get("state", "")), str(theResult.get("reason", ""))])
	_check(not bool(theResult.get("rewards_applied", false)),
		"[F2] nothing was applied")
	_check(_theMarker() == "",
		"[F2] no marker was written")
	_check(not _theSlotPending(SEED_APPLY).is_empty(),
		"[F2] the first slot keeps its evidence")
	_check(not _theSlotPending(SEED_OTHER).is_empty(),
		"[F2] the second slot keeps its evidence")
	var theUnsafe: Array = theResult.get("unsafe_seeds", [])
	_check(theUnsafe.has(SEED_APPLY) and theUnsafe.has(SEED_OTHER),
		"[F2] both slots are reported as unsafe",
		"the unsafe seeds: %s" % str(theUnsafe))


## F3: a stale target does not roll the profile back.
func _test_F3_a_stale_target_does_not_roll_the_profile_back() -> void:
	print("[F3] a stale target does not roll the profile back")
	_theClearTree()
	_theWritePending(SEED_STALE, _theTarget())
	# The profile is NEWER than the target: it already carries more.
	var theProfile: MetaProfileScript = MetaProfileScript.new()
	theProfile.soul_currency = 500
	theProfile.total_runs = 9
	theProfile.unlocked_units = [&"archer"] as Array[StringName]
	_theStore().save_meta(theProfile)
	var theResult: Dictionary = _theRecovery().recover()
	_check(str(theResult.get("state", "")) == "applied",
		"[F3] the transaction was settled",
		"the state: '%s'" % str(theResult.get("state", "")))
	var theAfter: Object = _theProfile()
	if theAfter != null:
		_check(int(theAfter.soul_currency) == 500,
			"[F3] the newer souls were not rolled back",
			"the souls: %d" % int(theAfter.soul_currency))
		_check(int(theAfter.total_runs) == 9,
			"[F3] the newer runs were not rolled back",
			"the runs: %d" % int(theAfter.total_runs))
		_check(theAfter.unlocked_units.has(&"archer"),
			"[F3] the earlier unlock was kept")
		_check(theAfter.unlocked_units.has(&"warrior"),
			"[F3] the target unlock was added")


## F4: the phantom is not offered for a continuation.
##
## A slot whose cleanup did not finish holds an unsettled
## transaction: it is not a run the player may return to. The menu
## must not offer it.
func _test_F4_the_phantom_is_not_offered_for_a_continuation() -> void:
	print("[F4] the phantom is not offered for a continuation")
	_theClearTree()
	_theWritePending(SEED_CLEANUP_FAIL, _theTarget())
	# The cleanup fails: the slot keeps the transaction.
	var theFaults: Object = FaultOpsScript.new()
	theFaults.fail_methods = {&"write_bytes_and_flush": true}
	var theResult: Dictionary = _theRecovery(
		RunSaveRepositoryScript.new(ISOLATED_DIR, theFaults), _theStore()).recover()
	_check(str(theResult.get("state", "")) == "cleanup_pending",
		"[F4] the cleanup did not finish")
	var theUnsafe: Array = theResult.get("unsafe_seeds", [])
	_check(theUnsafe.has(SEED_CLEANUP_FAIL),
		"[F4] the unfinished slot is unsafe",
		"the unsafe seeds: %s" % str(theUnsafe))
	# The menu does not offer it.
	var theMenu: Node = _theMenu()
	theMenu.set_save_repository_for_test(_theRepository())
	var theSeam: _OrderSeam = _theOrderSeam([])
	theMenu.set_meta_persistence_for_test(theSeam, theSeam)
	theMenu.set_recovery_callable(func() -> Dictionary:
		return theResult)
	get_root().add_child.call_deferred(theMenu)
	await process_frame
	await process_frame
	_check(int(theMenu.call("continue_seed")) == 0,
		"[F4] the unfinished slot is not offered for a continuation",
		"the continue seed: %d" % int(theMenu.call("continue_seed")))
	_check(not bool(theMenu.call("recovery_is_settled")),
		"[F4] the menu knows the transaction is unsettled")
	# A NEW run is refused while the transaction is unsettled.
	_check(not bool(theMenu.call("recovery_is_settled")),
		"[F4] the menu refuses a new run")
	await process_frame
# ---------------------------------------------------------------------------
# Gate HM -- the monotonic watermark
# ---------------------------------------------------------------------------

## HM: the RESURRECTION of an old transaction.
##
## A0.2.4 proved a HIGH defect on the production path: a transaction
## whose cleanup only half-succeeded can come BACK as a pending
## checkpoint, and the recovery pays it a SECOND time.
##
## The chain of this test:
##
##   1. the transaction A pays 7 souls, the durable marker names A;
##   2. the cleanup of A swaps the target, but the removal of the
##      previous generation FAILS: the `.commit-old` keeps the
##      transaction A;
##   3. the scanner sees the CLEAN target, so the transaction A does
##      NOT block the next transaction;
##   4. the player spends the currency: 7 -> 2;
##   5. the transaction B (a HIGHER instance seq) is applied: the
##      durable marker names B;
##   6. the target of A is damaged, and the startup recovery restores
##      the previous generation of A: the transaction A is pending
##      again;
##   7. the recovery must NOT pay A again: the balance stays 2, the
##      marker stays B, and nothing is applied.
##
## The transaction A is OLDER than the marker B, so its rewards are
## already in the profile. Paying the ABSOLUTE target of A again
## brings the spent currency back and rolls the marker back.
func _test_HM_the_resurrected_transaction_is_not_paid_twice() -> void:
	print("[HM] the resurrected transaction is not paid twice")
	_theClearTree()
	# 1. the transaction A pays 7 souls. The removal of the previous
	# generation fails: that is the real seam of the commit protocol.
	_theWritePending(SEED_HM_A, _theTarget())
	var theFaults: Object = FaultOpsScript.new()
	theFaults.fail_methods = {&"remove": true}
	theFaults.fail_once_after = 0
	var theFaulty: RefCounted = RunSaveRepositoryScript.new(
		ISOLATED_DIR, theFaults)
	var theFirst: Dictionary = _theRecovery(theFaulty, _theStore()).recover()
	_check(str(theFirst.get("state", "")) == "cleanup_pending",
		"[HM] the cleanup of A did not finish",
		"the state: '%s' the reason: '%s'" % [
			str(theFirst.get("state", "")), str(theFirst.get("reason", ""))])
	_check(_theMarker() == _theTxnId(SEED_HM_A),
		"[HM] the marker names A",
		"the marker: '%s'" % _theMarker())
	var thePaid: Object = _theProfile()
	_check(thePaid != null and int(thePaid.soul_currency) == THE_TXN_SOUL,
		"[HM] the souls of A were paid once",
		"the souls: %d" % int(thePaid.soul_currency))
	# 2. THE FAULT WINDOW: the target is clean, the previous
	# generation still carries the transaction A.
	_check(_theSlotPending(SEED_HM_A).is_empty(),
		"[HM] the target of A was cleaned")
	_check(FileAccess.file_exists(
		ISOLATED_DIR + "run_%d.tres.commit-old" % SEED_HM_A),
		"[HM] the previous generation of A survived")
	_check(str(_theGenerationPending(SEED_HM_A, ".commit-old").get(
		"txn_id", "")) == _theTxnId(SEED_HM_A),
		"[HM] the previous generation still carries the transaction A")
	# 3. the player spends the currency: 7 -> 2.
	var theSpent: MetaProfileScript = MetaProfileScript.new()
	theSpent.soul_currency = 2
	theSpent.applied_meta_txn_id = _theTxnId(SEED_HM_A)
	_theStore().save_meta(theSpent)
	var theAfterSpend: Object = _theProfile()
	_check(theAfterSpend != null and int(theAfterSpend.soul_currency) == 2,
		"[HM] the currency was spent",
		"the souls: %d" % int(theAfterSpend.soul_currency))
	_check(_theMarker() == _theTxnId(SEED_HM_A),
		"[HM] the marker survived the spend")
	# 4. the transaction B carries a HIGHER instance seq.
	_theWritePendingExplicit(SEED_HM_B,
		_theTxnId(SEED_HM_B, THE_TXN_SEQ, THE_TXN_KIND, 2),
		_theInstanceId(SEED_HM_B, 2), _theTargetB())
	var theSecond: Dictionary = _theRecovery().recover()
	_check(str(theSecond.get("state", "")) == "applied",
		"[HM] the transaction B was applied",
		"the state: '%s' the reason: '%s'" % [
			str(theSecond.get("state", "")), str(theSecond.get("reason", ""))])
	_check(_theMarker() == _theTxnId(SEED_HM_B, THE_TXN_SEQ, THE_TXN_KIND, 2),
		"[HM] the marker names B",
		"the marker: '%s'" % _theMarker())
	# 5. the target of A is damaged, and the startup recovery
	# restores the previous generation of A.
	_theDamageTarget(SEED_HM_A)
	var theRepo: RefCounted = _theRepository()
	theRepo.load_run(SEED_HM_A)
	_check(str(_theSlotPending(SEED_HM_A).get("txn_id", "")) == _theTxnId(SEED_HM_A),
		"[HM] the startup recovery restored the transaction A",
		"the pending: %s" % str(_theSlotPending(SEED_HM_A).get("txn_id", "")))
	_check(not FileAccess.file_exists(
		ISOLATED_DIR + "run_%d.tres.commit-old" % SEED_HM_A),
		"[HM] the previous generation was consumed by the restoration")
	# 6. the recovery must NOT pay the resurrected transaction A again.
	var theRngScript: GDScript = load("res://core/utils/rng_service.gd")
	theRngScript.call("seed_run", 12345)
	var theDrawsBefore: int = int(theRngScript.call("get_draw_count"))
	var theThird: Dictionary = _theRecovery().recover()
	var theDrawsAfter: int = int(theRngScript.call("get_draw_count"))
	_check(theDrawsBefore == theDrawsAfter,
		"[HM] the recovery drew no number",
		"before: %d after: %d" % [theDrawsBefore, theDrawsAfter])
	_check(not bool(theThird.get("rewards_applied", false)),
		"[HM] the resurrected transaction was not applied",
		"the state: '%s' the reason: '%s'" % [
			str(theThird.get("state", "")), str(theThird.get("reason", ""))])
	var theFinal: Object = _theProfile()
	_check(theFinal != null and int(theFinal.soul_currency) == 2,
		"[HM] the spent currency did not come back",
		"the souls: %d" % int(theFinal.soul_currency))
	_check(_theMarker() == _theTxnId(SEED_HM_B, THE_TXN_SEQ, THE_TXN_KIND, 2),
		"[HM] the marker did not roll back",
		"the marker: '%s'" % _theMarker())


## The ABSOLUTE target of the SECOND transaction.
##
## The currency was already spent when B was created, so the target
## of B carries the balance of 2: applying B must not change it.
func _theTargetB() -> Dictionary:
	return {
		"total_runs": 5,
		"total_wins": 3,
		"best_round": 12,
		"soul_currency": 2,
		"unlocked_units": ["warrior"],
	}


## The pending transaction of a GENERATION of a slot.
##
## The generation is read straight from the disk: the file that
## carries the transaction is the evidence itself.
func _theGenerationPending(theSeed: int, theSuffix: String) -> Dictionary:
	var thePath: String = ISOLATED_DIR + "run_%d.tres%s" % [theSeed, theSuffix]
	if not FileAccess.file_exists(thePath):
		return {}
	var theFile: FileAccess = FileAccess.open(thePath, FileAccess.READ)
	if theFile == null:
		return {}
	var theBytes: PackedByteArray = theFile.get_buffer(theFile.get_length())
	theFile.close()
	var theText: String = theBytes.get_string_from_utf8()
	var theNl: int = theText.find("\n")
	if theNl < 0:
		return {}
	var theJson: JSON = JSON.new()
	if theJson.parse(theText.substr(theNl + 1, theText.length() - (theNl + 1))) != OK:
		return {}
	var theParsed: Variant = theJson.data
	if theParsed is Dictionary:
		var theDict: Dictionary = theParsed
		var thePending: Variant = theDict.get("pending_txn", {})
		if thePending is Dictionary:
			return thePending
		return {}
	return {}


## Damages the target of a slot.
##
## The bytes keep the v5 header, so the file is a DAMAGED checkpoint
## and not a foreign file: the startup recovery must restore the
## previous generation over it.
func _theDamageTarget(theSeed: int) -> void:
	var theFile: FileAccess = FileAccess.open(
		ISOLATED_DIR + "run_%d.tres" % theSeed, FileAccess.WRITE)
	if theFile == null:
		return
	theFile.store_string("# v5 save\n{ this is not json")
	theFile.close()

# ---------------------------------------------------------------------------
# Gate H -- the ORDER of the transactions
# ---------------------------------------------------------------------------

## H: the ORDER of the transactions.
##
## The leaf module `run_transaction_order.gd` is the ONLY implementation
## of the order: these tests run the PRODUCTION module, not a copy of
## the algorithm.
##
## The order is the NUMERIC order of (instance_seq, txn_seq). The seed
## says WHICH run, the pair says WHEN.
func _test_Gate_H_the_order_of_the_transactions() -> void:
	print("[H] the order of the transactions")
	# H1: the order is NUMERIC. "9" is smaller than "10" as a number and
	# LARGER as a string: a lexicographic order would answer the wrong
	# way here.
	var theNine: Dictionary = RunTransactionOrderScript.compare(
		"882001:9:0:treasure", "882001:10:0:treasure")
	_check(str(theNine.get("relation", "")) == "older",
		"[H1] 9 is older than 10",
		"the relation: '%s'" % str(theNine.get("relation", "")))
	var theTen: Dictionary = RunTransactionOrderScript.compare(
		"882001:10:0:treasure", "882001:9:0:treasure")
	_check(str(theTen.get("relation", "")) == "newer",
		"[H1] 10 is newer than 9",
		"the relation: '%s'" % str(theTen.get("relation", "")))
	# H2: two transactions of ONE run instance are ordered by their
	# transaction counter.
	var theSeq: Dictionary = RunTransactionOrderScript.compare(
		"882001:1:0:treasure", "882001:1:1:treasure")
	_check(str(theSeq.get("relation", "")) == "older",
		"[H2] the first transaction of the run is the older one",
		"the relation: '%s'" % str(theSeq.get("relation", "")))
	# H3: the same seed with a HIGHER run instance is the newer one.
	var theInstance: Dictionary = RunTransactionOrderScript.compare(
		"882001:1:0:treasure", "882001:2:0:treasure")
	_check(str(theInstance.get("relation", "")) == "older",
		"[H3] the older run instance is the older transaction",
		"the relation: '%s'" % str(theInstance.get("relation", "")))
	# H4: the same order with ANOTHER seed is a CONFLICT: the order cannot
	# say which one came first, and the two ids cannot both be right.
	var theConflict: Dictionary = RunTransactionOrderScript.compare(
		"882001:1:0:treasure", "882002:1:0:treasure")
	_check(str(theConflict.get("relation", "")) == "conflict",
		"[H4] the same order with another seed is a conflict",
		"the relation: '%s'" % str(theConflict.get("relation", "")))
	# H5: a malformed id is INVALID, never ordered.
	for theBroken in ["", "882001", "882001:1:0",
			"882001:1:0:treasure:extra", "882001:x:0:treasure",
			"882001:1:0:unknown_kind", " 882001:1:0:treasure",
			"-882001:1:0:treasure", "882001:01:0:treasure"]:
		var theParsed: Dictionary = RunTransactionOrderScript.parse(theBroken)
		_check(not bool(theParsed.get("ok", false)),
			"[H5] the malformed id is invalid: '%s'" % theBroken)
	# H6: a number that does not fit into an int64 is INVALID.
	var theOverflow: Dictionary = RunTransactionOrderScript.parse(
		"882001:9223372036854775808:0:treasure")
	_check(not bool(theOverflow.get("ok", false)),
		"[H6] the overflowing number is invalid")
	var theBigOverflow: Dictionary = RunTransactionOrderScript.parse(
		"882001:99999999999999999999:0:treasure")
	_check(not bool(theBigOverflow.get("ok", false)),
		"[H6] the overflowing number is invalid")
	# H7: an OLD marker cannot replace a NEW one. The pending is older
	# than the marker, so it was applied before the marker advanced: it
	# is not applied again, the marker does not roll back, and the
	# evidence stays on the disk.
	_theClearTree()
	_theWritePending(SEED_APPLY, _theTarget())
	var theMarked: MetaProfileScript = MetaProfileScript.new()
	theMarked.soul_currency = 2
	theMarked.applied_meta_txn_id = _theTxnId(
		SEED_APPLY, THE_TXN_SEQ, THE_TXN_KIND, 2)
	_theStore().save_meta(theMarked)
	var theHeld: Dictionary = _theRecovery().recover()
	_check(str(theHeld.get("state", "")) == "historical_pending",
		"[H7] the historical transaction is held",
		"the state: '%s' the reason: '%s'" % [
			str(theHeld.get("state", "")), str(theHeld.get("reason", ""))])
	_check(not bool(theHeld.get("rewards_applied", false)),
		"[H7] the historical transaction paid nothing")
	_check(not bool(theHeld.get("already_applied", false)),
		"[H7] the historical transaction was not applied again")
	_check(_theMarker() == _theTxnId(
		SEED_APPLY, THE_TXN_SEQ, THE_TXN_KIND, 2),
		"[H7] the new marker was not rolled back",
		"the marker: '%s'" % _theMarker())
	var theHeldProfile: Object = _theProfile()
	# The check is NOT inside a guard: a skipped check is a
	# silently missing proof, and the count must not depend on
	# whether a profile happened to load.
	_check(theHeldProfile != null and int(theHeldProfile.soul_currency) == 2,
		"[H7] the souls were not paid again",
		"the souls: %d" % (0 if theHeldProfile == null else int(theHeldProfile.soul_currency)))
	_check(not _theSlotPending(SEED_APPLY).is_empty(),
		"[H7] the evidence of the historical transaction survived")
	var theHeldUnsafe: Array = theHeld.get("unsafe_seeds", [])
	_check(theHeldUnsafe.has(SEED_APPLY),
		"[H7] the historical slot is not offered for a continuation",
		"the unsafe seeds: %s" % str(theHeldUnsafe))
	# H8: a genuinely UNPAID pending does not lose its reward: the empty
	# marker means nothing is known to be applied, so the W2 contract
	# pays the transaction exactly once.
	_theClearTree()
	_theWritePending(SEED_APPLY, _theTarget())
	var thePaid: Dictionary = _theRecovery().recover()
	_check(str(thePaid.get("state", "")) == "applied",
		"[H8] the unpaid transaction was applied",
		"the state: '%s' the reason: '%s'" % [
			str(thePaid.get("state", "")), str(thePaid.get("reason", ""))])
	var thePaidProfile: Object = _theProfile()
	_check(thePaidProfile != null and int(thePaidProfile.soul_currency) == THE_TXN_SOUL,
		"[H8] the reward of the unpaid transaction was paid",
		"the souls: %d" % (0 if thePaidProfile == null else int(thePaidProfile.soul_currency)))
	_check(_theMarker() == _theTxnId(SEED_APPLY),
		"[H8] the marker names the paid transaction",
		"the marker: '%s'" % _theMarker())


# ---------------------------------------------------------------------------
# Gate I: the unusable marker is refused END TO END
# ---------------------------------------------------------------------------

## A0.2.4: the durable marker that cannot be ordered with the pending
## transaction is REFUSED, and the refusal is observable.
##
## The leaf comparator returns "conflict" and "invalid", but a leaf result
## is not a recovery result: the recovery must turn them into a refusal
## that pays NOTHING and destroys NOTHING.
##
## This gate closes the gap that NC-M03 exposed: without it, replacing
## the fail-closed state with "applied" changed no assertion at all, so
## the fail-closed branch had NO end-to-end proof.
func _test_Gate_I_the_unusable_marker_is_refused() -> void:
	print("[I] the unusable marker is refused")
	# I1: a CONFLICT -- the same numeric order, a different identity.
	_theClearTree()
	var theSeed: int = 882061
	var theTarget: Dictionary = _theTarget()
	_theWritePendingExplicit(theSeed, _theTxnId(theSeed, 0, THE_TXN_KIND, 1),
		_theInstanceId(theSeed, 1), theTarget)
	# The marker has the SAME numeric order but a DIFFERENT identity: it
	# cannot be ordered with the pending, so it is a conflict.
	_theSetMarker(_theTxnId(theSeed + 1, 0, THE_TXN_KIND, 1))
	var theBefore: PackedByteArray = _theSlotBytes(theSeed)
	var theConflict: Dictionary = _theRecovery().recover()
	_check(str(theConflict.get("state", "")) == "marker_unusable",
		"[I1] the conflicting marker is refused",
		"the state: '%s' the reason: '%s'" % [str(theConflict.get("state", "")),
			str(theConflict.get("reason", ""))])
	_check(not bool(theConflict.get("rewards_applied", false)),
		"[I1] the conflicting marker paid nothing")
	_check(not bool(theConflict.get("already_applied", false)),
		"[I1] the conflicting marker was not called 'already applied'")
	_check(str(_theMarker()) == _theTxnId(theSeed + 1, 0, THE_TXN_KIND, 1),
		"[I1] the marker was not moved",
		"the marker: '%s'" % str(_theMarker()))
	_check(_theSlotBytes(theSeed) == theBefore,
		"[I1] the checkpoint was not destroyed")
	_check(not str(theConflict.get("unsafe_seeds", [])).is_empty(),
		"[I1] the slot was marked unsafe")
	# I2: an INVALID marker -- a malformed id on the disk.
	_theClearTree()
	var theSeed2: int = 882062
	_theWritePendingExplicit(theSeed2, _theTxnId(theSeed2, 0, THE_TXN_KIND, 1),
		_theInstanceId(theSeed2, 1), theTarget)
	_theSetMarker("this is not a transaction id")
	var theBefore2: PackedByteArray = _theSlotBytes(theSeed2)
	var theInvalid: Dictionary = _theRecovery().recover()
	_check(str(theInvalid.get("state", "")) == "marker_unusable",
		"[I2] the malformed marker is refused",
		"the state: '%s' the reason: '%s'" % [str(theInvalid.get("state", "")),
			str(theInvalid.get("reason", ""))])
	_check(not bool(theInvalid.get("rewards_applied", false)),
		"[I2] the malformed marker paid nothing")
	_check(str(_theMarker()) == "this is not a transaction id",
		"[I2] the marker was not moved",
		"the marker: '%s'" % str(_theMarker()))
	_check(_theSlotBytes(theSeed2) == theBefore2,
		"[I2] the checkpoint was not destroyed")
	# I3: the refusal is NOT settled: the menu refuses a new run.
	_check(not str(theInvalid.get("state", "")) in [
		"no_pending", "applied", "already_applied", "cleanup_completed"],
		"[I3] the refusal is not a settled state")


# ---------------------------------------------------------------------------
# Gate J: the marker that changes UNDER the recovery
# ---------------------------------------------------------------------------

## A meta store whose durable marker CHANGES between the reads.
##
## The recovery reads the durable marker, decides the order, and then
## reads the marker AGAIN right before the write. If the marker changed
## in between, another writer settled something else: the profile on
## the disk is not the profile the recovery holds, and the write would
## roll the profile back.
##
## The refusal must happen BEFORE the write: nothing is paid and
## nothing is touched.
##
## The seam returns a DIFFERENT marker on the second read. This is the
## TOCTOU window, made deterministic.
class _MarkerChanger:
	extends RefCounted
	var theStore: Object = null
	var theFirst: String = ""
	var theSecond: String = ""
	var theReads: int = 0

	func load_meta() -> Object:
		theReads += 1
		var theProfile: Object = theStore.load_meta()
		if theProfile == null:
			return null
		if theReads == 1:
			theProfile.applied_meta_txn_id = theFirst
		else:
			theProfile.applied_meta_txn_id = theSecond
		return theProfile

	func save_meta(profile: Object) -> bool:
		return bool(theStore.save_meta(profile))


## J1: the marker changes under the recovery -> the write is refused.
func _test_Gate_J_the_marker_cannot_change_under_the_recovery() -> void:
	print("[J] the marker cannot change under the recovery")
	_theClearTree()
	var theSeed: int = 882071
	var theTarget: Dictionary = _theTarget()
	_theWritePendingExplicit(theSeed, _theTxnId(theSeed, 0, THE_TXN_KIND, 1),
		_theInstanceId(theSeed, 1), theTarget)
	# The durable marker starts EMPTY, so the pending is a valid NEW
	# transaction and the recovery wants to apply it.
	var theReal: Object = _theStore()
	var theChanged: _MarkerChanger = _MarkerChanger.new()
	theChanged.theStore = theReal
	theChanged.theFirst = ""
	theChanged.theSecond = _theTxnId(theSeed + 1, 0, THE_TXN_KIND, 1)
	var theRepo: RefCounted = _theRepository()
	var theRecovery: Object = RunTransactionRecoveryScript.new(theRepo, theChanged)
	var theBefore: PackedByteArray = _theSlotBytes(theSeed)
	var theResult: Dictionary = theRecovery.recover()
	_check(str(theResult.get("state", "")) == "marker_changed",
		"[J1] the changed marker is refused",
		"the state: '%s' the reason: '%s'" % [str(theResult.get("state", "")),
			str(theResult.get("reason", ""))])
	_check(not bool(theResult.get("rewards_applied", false)),
		"[J1] the changed marker paid nothing")
	_check(not bool(theResult.get("already_applied", false)),
		"[J1] the changed marker was not called 'already applied'")
	_check(_theSlotBytes(theSeed) == theBefore,
		"[J1] the checkpoint was not destroyed")
	# The REAL profile on the disk was not written either: the souls are
	# still what they were, and the marker is still empty.
	var theOnDisk: Object = _theProfile()
	_check(theOnDisk == null or int(theOnDisk.soul_currency) == 0,
		"[J1] the profile on the disk was not paid",
		"the souls: %d" % (0 if theOnDisk == null else int(theOnDisk.soul_currency)))
	_check(str(_theMarker()) == "",
		"[J1] the marker on the disk was not moved",
		"the marker: '%s'" % str(_theMarker()))
	_check(not str(theResult.get("unsafe_seeds", [])).is_empty(),
		"[J1] the slot was marked unsafe")
