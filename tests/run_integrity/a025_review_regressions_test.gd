extends SceneTree
## A0.2.5 (Stage 02.2-A review) -- THE PERMANENT REGRESSION SUITE.
##
## The independent review of PR #1 produced fourteen counterexamples and
## six further defects. Every one of them is reproducible inside the
## project, and this suite is their permanent home: the review probe was
## an EXTERNAL artefact, and an external artefact cannot keep a defect
## fixed.
##
## The fourteen scenarios (the coverage of the independent probe):
##
##   Gate P -- the PRODUCER:
##     P1: a non-resumable wire phase is refused BEFORE any draw
##     P2: a run end without a run instance id is refused, and the live
##         state keeps its identity
##     P3: a malformed run instance id is refused
##     P4: a run instance id of ANOTHER seed is refused
##     P5: a marker-only profile never yields an older transaction id
##     P6: a repeat of the same run end reuses the prepared transaction
##         and spends no RNG
##
##   Gate R -- the RECOVERY:
##     R1: an unpaid pending is applied EXACTLY once
##     R2: the pointer of ANOTHER run survives the settlement
##     R3: an equal marker whose receipt carries another digest is
##         REFUSED (receipt_conflict)
##     R4: an equal marker with a matching receipt but NO completion
##         proof is REFUSED (missing_completion)
##     R5: a treasure transaction on a FINISHED checkpoint is REFUSED
##         (kind_status_conflict)
##     R6: an end-run transaction on an ACTIVE checkpoint is REFUSED
##         (unconfirmed_terminal)
##     R7: a NEWER transaction whose instance already completed is
##         REFUSED (already_completed)
##     R8: an equal marker with a matching receipt and a completion
##         proof pays NOTHING again and only cleans up
##
##   Gate A-F -- the additions of the review:
##     A: the prepared transaction is FROZEN: a profile change after the
##        preparation changes neither the transaction nor the stream
##     B: a refusal AFTER the draw restores the seed, the machine state
##        AND the draw counter
##     C: a meta profile that cannot be read at the commit gate is a
##        CONTROLLED refusal: no reward, no write, no deletion
##     D: a completion ledger that changed before the commit is the one
##        the recovery acts on
##     E: an older pending whose kind contradicts its status is refused
##        by the CONTRADICTION, and the consistent older pending is still
##        HELD (historical_pending)
##     F: the MainMenu blocks a new run and hides the unsafe slot for
##        every new refusal state
##
## Everything happens in an ISOLATED directory. The production saves are
## never touched.

const MetaProfileScript = preload("res://core/progression/meta_profile.gd")
const MetaStoreScript = preload("res://core/save/meta_store.gd")
const RunSaveRepositoryScript = preload("res://core/save/run_save_repository.gd")
const RunEndStorageScript = preload("res://core/save/run_end_storage.gd")
const RunEndProducerScript = preload("res://core/progression/run_end_producer.gd")
const RunTransactionRecoveryScript = preload("res://core/save/run_transaction_recovery.gd")
const RunTransactionOrderScript = preload("res://core/save/run_transaction_order.gd")
const RunDomainStateScript = preload("res://core/progression/run_domain_state.gd")
const RunDomainSemanticValidatorScript = preload(
	"res://core/save/run_domain_semantic_validator.gd")
const RunCheckpointV5MapperScript = preload(
	"res://core/progression/run_checkpoint_v5_mapper.gd")
const RngServiceScript = preload("res://core/utils/rng_service.gd")
const MainMenuScript = preload("res://scenes/main_menu/main_menu.gd")

const ISOLATED_DIR: String = "user://run_integrity_a025_review_regressions/"
const RUNS_DIR: String = ISOLATED_DIR + "runs/"
const META_DIR: String = ISOLATED_DIR + "meta/"

## The instance seq of every fixture. The transaction id is
## "<seed>:<instance_seq>:<txn_seq>:<kind>", and the ORDER of the
## transactions is the numeric order of (instance_seq, txn_seq).
const THE_INSTANCE_SEQ: int = 1
const THE_TXN_SEQ: int = 0
const THE_KIND_END_RUN: String = "end_run"
const THE_KIND_TREASURE: String = "treasure"
const THE_SOUL: int = 7
## The seed of ANOTHER run: its pointer must survive a settlement.
const THE_OTHER_SEED: int = 444

## The seeds of the scenarios. They are distinct, so a leftover file of
## one scenario cannot answer for another.
const SEED_P1: int = 883001
const SEED_P2: int = 883002
const SEED_P3: int = 883003
const SEED_P4: int = 883004
const SEED_P5: int = 883005
const SEED_P6: int = 883006
const SEED_A: int = 883007
const SEED_B: int = 883008
const SEED_R1: int = 883011
const SEED_R2: int = 883012
const SEED_R3: int = 883013
const SEED_R4: int = 883014
const SEED_R5: int = 883015
const SEED_R6: int = 883016
const SEED_R7: int = 883017
const SEED_R8: int = 883018
const SEED_R9: int = 883019
const SEED_R10: int = 883020
const SEED_C: int = 883021
const SEED_D: int = 883022
const SEED_E: int = 883023
const SEED_F: int = 883024

## The RNG seed of the producer scenarios.
const THE_RNG_SEED: int = 70010

var _passed: int = 0
var _failed: int = 0
## The menus this suite created. They hold the seams, so they must be
## FREED before the suite ends: a leaked resource is an error at exit.
var _theMenus: Array = []


func _initialize() -> void:
	await _run()
	_theFreeMenus()
	# The summary is printed BEFORE the exit: the exit contract requires
	# the `else:` to sit IMMEDIATELY before the `quit(0)`, so nothing may
	# come between them.
	print("=== %d passed, %d failed ===" % [_passed, _failed])
	if _failed > 0:
		quit(1)
	else:
		quit(0)


func _run() -> void:
	await _test_P1_the_non_resumable_phase_is_refused_before_any_draw()
	await _test_P2_a_refusal_keeps_the_live_identity()
	await _test_P3_a_malformed_run_instance_id_is_refused()
	await _test_P4_a_run_instance_id_of_another_seed_is_refused()
	await _test_P5_a_marker_only_profile_never_yields_an_older_id()
	await _test_P6_a_repeat_reuses_the_prepared_transaction()
	await _test_R1_the_unpaid_pending_is_applied_exactly_once()
	await _test_R2_the_pointer_of_another_run_survives()
	await _test_R3_the_receipt_of_another_digest_is_refused()
	await _test_R4_the_missing_completion_proof_is_refused()
	await _test_R5_the_finished_treasure_is_refused()
	await _test_R6_the_active_end_run_is_refused()
	await _test_R7_the_already_completed_instance_is_refused()
	await _test_R8_the_paid_transaction_is_not_paid_again()
	_test_R9_foreign_instance_and_transaction()
	_test_R10_terminal_payment_evidence()
	await _test_A_the_prepared_transaction_is_frozen()
	await _test_B_the_post_draw_refusal_restores_the_stream()
	await _test_C_the_unreadable_profile_before_the_commit_is_refused()
	await _test_D_the_ledger_change_before_the_commit_is_seen()
	await _test_E_the_contradictory_historical_pending_is_refused()
	await _test_F_the_menu_blocks_the_new_refusal_states()


# -----------------------------------------------------------------------------
# The helpers
# -----------------------------------------------------------------------------

## The check of one assertion. A failure is REPORTED, never raised: the
## suite runs every scenario, so one defect does not hide the others.
func _check(theCondition: bool, theLabel: String, theDetail: String = "") -> void:
	if theCondition:
		_passed += 1
	else:
		_failed += 1
		print("FAIL: %s%s" % [theLabel,
			"" if theDetail == "" else " -- %s" % theDetail])


## The transaction id of a seed, in the canonical format.
func _theTxnId(theSeed: int, theSeq: int = THE_TXN_SEQ,
		theKind: String = THE_KIND_END_RUN,
		theInstance: int = THE_INSTANCE_SEQ) -> String:
	return "%d:%d:%d:%s" % [theSeed, theInstance, theSeq, theKind]


## The run instance id of a seed.
func _theInstanceId(theSeed: int, theInstance: int = THE_INSTANCE_SEQ) -> String:
	return "%d:%d" % [theSeed, theInstance]


## The ABSOLUTE target of a transaction.
func _theTarget(theSoul: int = THE_SOUL, theRuns: int = 4) -> Dictionary:
	return {
		"total_runs": theRuns,
		"total_wins": 2,
		"best_round": 11,
		"soul_currency": theSoul,
		"unlocked_units": ["archer"],
	}


## A profile with ONE unlocked unit, so the victory draw has candidates.
func _theProfile(theSeed: int) -> MetaProfileScript:
	var theProfile: MetaProfileScript = MetaProfileScript.new()
	theProfile.unlocked_units = [&"warrior"] as Array[StringName]
	theProfile.run_instance_seq = THE_INSTANCE_SEQ
	theProfile.current_run_seed = theSeed
	return theProfile


## The live state of a run.
func _theState(theSeed: int) -> RunDomainState:
	var theState: RunDomainState = RunDomainStateScript.new()
	theState.seed = theSeed
	theState.round_index = 3
	theState.run_instance_id = _theInstanceId(theSeed)
	theState.gold = 10
	return theState


## The checkpoint pieces of the mapper.
func _theParts(thePhase: String = "prep") -> Dictionary:
	return {
		"wire_phase": thePhase,
		"unit_shop": {},
		"merchant": {},
		"map": {},
		"reward": {},
	}


## The storage of one operation, over the isolated tree.
func _theStorage() -> Object:
	return RunEndStorageScript.new(
		RunSaveRepositoryScript.new(RUNS_DIR), MetaStoreScript.new(META_DIR))


## A store over the isolated tree.
func _theStore() -> Object:
	return MetaStoreScript.new(META_DIR)


## Removes every file of the isolated tree.
func _theClearTree() -> void:
	for theRoot in [RUNS_DIR, META_DIR]:
		var theDir: DirAccess = DirAccess.open(theRoot)
		if theDir == null:
			DirAccess.make_dir_recursive_absolute(
				ProjectSettings.globalize_path(theRoot))
			continue
		for theFile in theDir.get_files():
			DirAccess.remove_absolute(
				ProjectSettings.globalize_path(theRoot + theFile))


## A canonical v5 DTO of a seed.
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


## Writes a checkpoint with a pending transaction, the way the
## production writer writes it.
func _theWritePending(theSeed: int, theTxnId: String, theKind: String,
		theTarget: Dictionary, theStatus: String = "finished") -> void:
	var theDto: Dictionary = _theValidDto(theSeed)
	theDto["run_status"] = theStatus
	theDto["pending_txn"] = {
		"txn_id": theTxnId,
		"kind": theKind,
		"target": theTarget,
	}
	_theWriteDto(theSeed, theDto)


## Writes a canonical v5 DTO on the disk.
func _theWriteDto(theSeed: int, theDto: Dictionary) -> void:
	var theFile: FileAccess = FileAccess.open(
		RUNS_DIR + "run_%d.tres" % theSeed, FileAccess.WRITE)
	if theFile == null:
		return
	theFile.store_string("# v5 save\n" + JSON.stringify(theDto, "", true))
	theFile.close()


## The bytes of a slot, read straight from the disk.
func _theSlotBytes(theSeed: int) -> PackedByteArray:
	var thePath: String = RUNS_DIR + "run_%d.tres" % theSeed
	if not FileAccess.file_exists(thePath):
		return PackedByteArray()
	var theFile: FileAccess = FileAccess.open(thePath, FileAccess.READ)
	if theFile == null:
		return PackedByteArray()
	var theBytes: PackedByteArray = theFile.get_buffer(theFile.get_length())
	theFile.close()
	return theBytes


## The bytes of the durable profile, read straight from the disk.
func _theMetaBytes() -> PackedByteArray:
	var thePath: String = META_DIR + "meta.tres"
	if not FileAccess.file_exists(thePath):
		return PackedByteArray()
	var theFile: FileAccess = FileAccess.open(thePath, FileAccess.READ)
	if theFile == null:
		return PackedByteArray()
	var theBytes: PackedByteArray = theFile.get_buffer(theFile.get_length())
	theFile.close()
	return theBytes


## The durable profile of the isolated tree.
func _theProfileOnDisk() -> Object:
	return _theStore().load_meta()


## Puts the durable profile of the isolated tree.
func _thePutProfile(theProfile: MetaProfileScript) -> void:
	_theStore().save_meta(theProfile)


## A profile that carries the durable proof of a PAID transaction: the
## marker names it and the receipt carries the digest of its target.
func _thePaidProfile(theSeed: int, theTxnId: String,
		theTarget: Dictionary) -> MetaProfileScript:
	var theProfile: MetaProfileScript = _theProfile(theSeed)
	return RunTransactionRecoveryScript.apply_absolute(
		theProfile, theTarget, theTxnId)


## The same profile with the COMPLETION proof of the run instance.
func _theCompletedProfile(theSeed: int, theTxnId: String,
		theTarget: Dictionary) -> MetaProfileScript:
	var theProfile: MetaProfileScript = _thePaidProfile(theSeed, theTxnId, theTarget)
	return RunTransactionRecoveryScript.apply_completion_proof(
		theProfile, _theInstanceId(theSeed), "finished").profile


## The recovery over the isolated tree.
func _theRecovery(theStore: Object = null) -> Object:
	if theStore == null:
		theStore = _theStore()
	return RunTransactionRecoveryScript.new(
		RunSaveRepositoryScript.new(RUNS_DIR), theStore)


## Creates a menu that this suite owns.
func _theMenu() -> Node:
	var theMenu: Node = MainMenuScript.new()
	_theMenus.append(theMenu)
	return theMenu


## Frees every menu of this suite.
func _theFreeMenus() -> void:
	for theMenu in _theMenus:
		if theMenu == null:
			continue
		if is_instance_valid(theMenu):
			theMenu.free()
	_theMenus.clear()


# -----------------------------------------------------------------------------
# Gate P -- the producer
# -----------------------------------------------------------------------------

## P1: a non-resumable wire phase is refused BEFORE any draw.
##
## The phase is a DETERMINISTIC precondition, so it is checked before
## the unlock is drawn: a rejected preparation spends no RNG at all.
func _test_P1_the_non_resumable_phase_is_refused_before_any_draw() -> void:
	print("[P1] the non-resumable phase is refused before any draw")
	_theClearTree()
	var theStorage: Object = _theStorage()
	var theProducer: Object = RunEndProducerScript.new(theStorage)
	RngServiceScript.seed_run(THE_RNG_SEED)
	var theBefore: Dictionary = RngServiceScript.snapshot_runtime()
	var theResult: Dictionary = theProducer.prepare(true, _theProfile(SEED_P1),
		_theState(SEED_P1), _theParts("gameover"))
	var theAfter: Dictionary = RngServiceScript.snapshot_runtime()
	_check(not bool(theResult.get("ok", false)),
		"[P1] the non-resumable phase was refused",
		"the reason: '%s'" % str(theResult.get("reason", "")))
	_check(theBefore == theAfter,
		"[P1] the refused preparation left the stream alone",
		"before: %s after: %s" % [str(theBefore), str(theAfter)])
	_check(RngServiceScript.get_draw_count() == 0,
		"[P1] the refused preparation drew nothing",
		"the draw count: %d" % RngServiceScript.get_draw_count())


## P2: a run end without a run instance id is refused, and the live
## state keeps its identity.
##
## The producer REFUSES a malformed identity: it never invents one, and
## it never writes the live state.
func _test_P2_a_refusal_keeps_the_live_identity() -> void:
	print("[P2] a refusal keeps the live identity")
	_theClearTree()
	var theStorage: Object = _theStorage()
	var theProducer: Object = RunEndProducerScript.new(theStorage)
	var theState: RunDomainState = _theState(SEED_P2)
	theState.run_instance_id = ""
	var theProfile: MetaProfileScript = _theProfile(SEED_P2)
	var theResult: Dictionary = theProducer.prepare(false, theProfile,
		theState, _theParts())
	_check(not bool(theResult.get("ok", false)),
		"[P2] the run end without an instance id was refused",
		"the reason: '%s'" % str(theResult.get("reason", "")))
	_check(str(theState.run_instance_id) == "",
		"[P2] the live state kept its identity",
		"the instance id: '%s'" % str(theState.run_instance_id))
	_check(int(theProfile.run_instance_seq) == THE_INSTANCE_SEQ,
		"[P2] the published profile was not touched",
		"the instance seq: %d" % int(theProfile.run_instance_seq))


## P3: a malformed run instance id is refused.
func _test_P3_a_malformed_run_instance_id_is_refused() -> void:
	print("[P3] a malformed run instance id is refused")
	_theClearTree()
	var theStorage: Object = _theStorage()
	for theBroken in ["bogus", "883003", "883003:x:0:end_run"]:
		var theProducer: Object = RunEndProducerScript.new(theStorage)
		var theState: RunDomainState = _theState(SEED_P3)
		theState.run_instance_id = theBroken
		var theResult: Dictionary = theProducer.prepare(false,
			_theProfile(SEED_P3), theState, _theParts())
		_check(not bool(theResult.get("ok", false)),
			"[P3] the malformed instance id was refused: '%s'" % theBroken,
			"the reason: '%s'" % str(theResult.get("reason", "")))


## P4: a run instance id of ANOTHER seed is refused.
func _test_P4_a_run_instance_id_of_another_seed_is_refused() -> void:
	print("[P4] a run instance id of another seed is refused")
	_theClearTree()
	var theStorage: Object = _theStorage()
	var theProducer: Object = RunEndProducerScript.new(theStorage)
	var theState: RunDomainState = _theState(SEED_P4)
	theState.run_instance_id = "9999:%d" % THE_INSTANCE_SEQ
	var theResult: Dictionary = theProducer.prepare(false,
		_theProfile(SEED_P4), theState, _theParts())
	_check(not bool(theResult.get("ok", false)),
		"[P4] the instance id of another seed was refused",
		"the reason: '%s'" % str(theResult.get("reason", "")))


## P5: a marker-only profile never yields an OLDER transaction id.
##
## The durable marker is the watermark of the applied transactions, and
## the new id must be STRICTLY newer than it.
func _test_P5_a_marker_only_profile_never_yields_an_older_id() -> void:
	print("[P5] a marker-only profile never yields an older id")
	_theClearTree()
	var theStorage: Object = _theStorage()
	var theProducer: Object = RunEndProducerScript.new(theStorage)
	var theProfile: MetaProfileScript = _theProfile(SEED_P5)
	var theMarker: String = _theTxnId(SEED_P5, 2, THE_KIND_TREASURE)
	theProfile.applied_meta_txn_id = theMarker
	var theResult: Dictionary = theProducer.prepare(false, theProfile,
		_theState(SEED_P5), _theParts())
	var theNext: String = str(
		(theResult.get("prepared", {}) as Dictionary).get("txn_id", ""))
	_check(bool(theResult.get("ok", false)),
		"[P5] the preparation succeeded",
		"the reason: '%s'" % str(theResult.get("reason", "")))
	var theCompared: Dictionary = RunTransactionOrderScript.compare(
		theNext, theMarker)
	_check(str(theCompared.get("relation", "")) == "newer",
		"[P5] the new id is newer than the durable marker",
		"the marker: '%s' the new id: '%s' the relation: '%s'" % [
			theMarker, theNext, str(theCompared.get("relation", ""))])


## P6: a repeat of the same run end reuses the prepared transaction
## and spends no RNG.
func _test_P6_a_repeat_reuses_the_prepared_transaction() -> void:
	print("[P6] a repeat reuses the prepared transaction")
	_theClearTree()
	var theStorage: Object = _theStorage()
	var theProducer: Object = RunEndProducerScript.new(theStorage)
	RngServiceScript.seed_run(THE_RNG_SEED)
	var theProfile: MetaProfileScript = _theProfile(SEED_P6)
	var theFirst: Dictionary = theProducer.prepare(true, theProfile,
		_theState(SEED_P6), _theParts())
	_check(bool(theFirst.get("ok", false)),
		"[P6] the first preparation succeeded",
		"the reason: '%s'" % str(theFirst.get("reason", "")))
	var theCount: int = RngServiceScript.get_draw_count()
	var theSecond: Dictionary = theProducer.prepare(true, theProfile,
		_theState(SEED_P6), _theParts())
	_check(bool(theSecond.get("ok", false)),
		"[P6] the repeat succeeded")
	_check(bool(theSecond.get("reused", false)),
		"[P6] the repeat reused the prepared transaction")
	_check((theFirst.get("prepared", {}) as Dictionary)
			== (theSecond.get("prepared", {}) as Dictionary),
		"[P6] the prepared transaction is the same")
	_check(RngServiceScript.get_draw_count() == theCount,
		"[P6] the repeat spent no RNG",
		"before: %d after: %d" % [theCount, RngServiceScript.get_draw_count()])


# -----------------------------------------------------------------------------
# Gate R -- the recovery
# -----------------------------------------------------------------------------

## R1: an unpaid pending is applied EXACTLY once.
func _test_R1_the_unpaid_pending_is_applied_exactly_once() -> void:
	print("[R1] the unpaid pending is applied exactly once")
	_theClearTree()
	var theTarget: Dictionary = _theTarget()
	var theTxnId: String = _theTxnId(SEED_R1)
	_theWritePending(SEED_R1, theTxnId, THE_KIND_END_RUN, theTarget)
	_thePutProfile(_theProfile(SEED_R1))
	var theMetaBefore: PackedByteArray = _theMetaBytes()
	var theResult: Dictionary = _theRecovery().recover()
	_check(str(theResult.get("state", "")) == "applied",
		"[R1] the pending was applied",
		"the state: '%s' the reason: '%s'" % [
			str(theResult.get("state", "")), str(theResult.get("reason", ""))])
	_check(bool(theResult.get("rewards_applied", false)),
		"[R1] the rewards were applied")
	_check(not FileAccess.file_exists(RUNS_DIR + "run_%d.tres" % SEED_R1),
		"[R1] the pending checkpoint was cleaned up")
	var theAfter: Object = _theProfileOnDisk()
	_check(theAfter != null and int(theAfter.total_runs) == int(theTarget["total_runs"]),
		"[R1] the target reached the profile",
		"the total runs: %d" % (0 if theAfter == null else int(theAfter.total_runs)))
	_check(theAfter != null and int(theAfter.soul_currency) == THE_SOUL,
		"[R1] the souls reached the profile",
		"the souls: %d" % (0 if theAfter == null else int(theAfter.soul_currency)))
	_check(theAfter != null and int(theAfter.current_run_seed) == 0,
		"[R1] the pointer of the finished run was cleared",
		"the pointer: %d" % (0 if theAfter == null else int(theAfter.current_run_seed)))
	_check(theAfter != null and str(theAfter.applied_meta_txn_id) == theTxnId,
		"[R1] the durable marker names the transaction",
		"the marker: '%s'" % ("" if theAfter == null else str(theAfter.applied_meta_txn_id)))
	_check(theAfter != null
			and (theAfter.completed_run_instance_ids as Array).has(_theInstanceId(SEED_R1)),
		"[R1] the completion proof was committed",
		"the ledger: %s" % ("" if theAfter == null else str(theAfter.completed_run_instance_ids)))
	_check(theAfter != null and (theAfter.applied_meta_receipts as Array).size() == 1,
		"[R1] exactly one receipt was committed",
		"the receipts: %s" % ("" if theAfter == null else str(theAfter.applied_meta_receipts)))
	_check(_theMetaBytes() != theMetaBefore,
		"[R1] the profile on the disk was rewritten")


## R2: the pointer of ANOTHER run survives the settlement.
func _test_R2_the_pointer_of_another_run_survives() -> void:
	print("[R2] the pointer of another run survives")
	_theClearTree()
	var theTarget: Dictionary = _theTarget()
	_theWritePending(SEED_R2, _theTxnId(SEED_R2), THE_KIND_END_RUN, theTarget)
	var theProfile: MetaProfileScript = _theProfile(SEED_R2)
	theProfile.current_run_seed = THE_OTHER_SEED
	_thePutProfile(theProfile)
	var theResult: Dictionary = _theRecovery().recover()
	_check(str(theResult.get("state", "")) == "applied",
		"[R2] the pending was applied",
		"the state: '%s'" % str(theResult.get("state", "")))
	var theAfter: Object = _theProfileOnDisk()
	_check(theAfter != null and int(theAfter.current_run_seed) == THE_OTHER_SEED,
		"[R2] the pointer of the other run survived",
		"the pointer: %d" % (0 if theAfter == null else int(theAfter.current_run_seed)))
	_check(not FileAccess.file_exists(RUNS_DIR + "run_%d.tres" % SEED_R2),
		"[R2] the pending checkpoint was cleaned up")


## R3: an equal marker whose receipt carries ANOTHER digest is
## REFUSED: one transaction cannot have carried two targets.
func _test_R3_the_receipt_of_another_digest_is_refused() -> void:
	print("[R3] the receipt of another digest is refused")
	_theClearTree()
	var thePaid: Dictionary = _theTarget(THE_SOUL, 4)
	var thePending: Dictionary = _theTarget(99, 4)
	var theTxnId: String = _theTxnId(SEED_R3)
	_theWritePending(SEED_R3, theTxnId, THE_KIND_END_RUN, thePending)
	_thePutProfile(_thePaidProfile(SEED_R3, theTxnId, thePaid))
	var theSlotBefore: PackedByteArray = _theSlotBytes(SEED_R3)
	var theMetaBefore: PackedByteArray = _theMetaBytes()
	var theResult: Dictionary = _theRecovery().recover()
	_check(str(theResult.get("state", "")) == "receipt_conflict",
		"[R3] the contradicting receipt was refused",
		"the state: '%s' the reason: '%s'" % [
			str(theResult.get("state", "")), str(theResult.get("reason", ""))])
	_check(not bool(theResult.get("rewards_applied", false)),
		"[R3] the contradiction paid nothing")
	_check(_theSlotBytes(SEED_R3) == theSlotBefore,
		"[R3] the checkpoint was not destroyed")
	_check(_theMetaBytes() == theMetaBefore,
		"[R3] the profile was not overwritten")


## R4: an equal marker with a matching receipt but NO completion proof
## is REFUSED: the receipt is not a completion proof.
func _test_R4_the_missing_completion_proof_is_refused() -> void:
	print("[R4] the missing completion proof is refused")
	_theClearTree()
	var theTarget: Dictionary = _theTarget()
	var theTxnId: String = _theTxnId(SEED_R4)
	_theWritePending(SEED_R4, theTxnId, THE_KIND_END_RUN, theTarget)
	_thePutProfile(_thePaidProfile(SEED_R4, theTxnId, theTarget))
	var theSlotBefore: PackedByteArray = _theSlotBytes(SEED_R4)
	var theMetaBefore: PackedByteArray = _theMetaBytes()
	var theResult: Dictionary = _theRecovery().recover()
	_check(str(theResult.get("state", "")) == "missing_completion",
		"[R4] the terminal cleanup without the proof was refused",
		"the state: '%s' the reason: '%s'" % [
			str(theResult.get("state", "")), str(theResult.get("reason", ""))])
	_check(not bool(theResult.get("rewards_applied", false)),
		"[R4] the refusal paid nothing")
	_check(_theSlotBytes(SEED_R4) == theSlotBefore,
		"[R4] the checkpoint was not destroyed")
	_check(_theMetaBytes() == theMetaBefore,
		"[R4] the profile was not overwritten")


## R5: a treasure transaction on a FINISHED checkpoint is REFUSED.
func _test_R5_the_finished_treasure_is_refused() -> void:
	print("[R5] the finished treasure is refused")
	_theClearTree()
	var theTarget: Dictionary = _theTarget()
	var theTxnId: String = _theTxnId(SEED_R5, THE_TXN_SEQ, THE_KIND_TREASURE)
	_theWritePending(SEED_R5, theTxnId, THE_KIND_TREASURE, theTarget, "finished")
	_thePutProfile(_theProfile(SEED_R5))
	var theSlotBefore: PackedByteArray = _theSlotBytes(SEED_R5)
	var theMetaBefore: PackedByteArray = _theMetaBytes()
	var theResult: Dictionary = _theRecovery().recover()
	_check(str(theResult.get("state", "")) == "kind_status_conflict",
		"[R5] the contradiction was refused",
		"the state: '%s' the reason: '%s'" % [
			str(theResult.get("state", "")), str(theResult.get("reason", ""))])
	_check(not bool(theResult.get("rewards_applied", false)),
		"[R5] the contradiction paid nothing")
	_check(_theSlotBytes(SEED_R5) == theSlotBefore,
		"[R5] the checkpoint was not destroyed")
	_check(_theMetaBytes() == theMetaBefore,
		"[R5] the profile was not overwritten")


## R6: an end-run transaction on an ACTIVE checkpoint is REFUSED: the
## run has not finished, so the terminal claim is not believable.
func _test_R6_the_active_end_run_is_refused() -> void:
	print("[R6] the active end-run is refused")
	_theClearTree()
	var theTarget: Dictionary = _theTarget()
	var theTxnId: String = _theTxnId(SEED_R6)
	_theWritePending(SEED_R6, theTxnId, THE_KIND_END_RUN, theTarget, "active")
	_thePutProfile(_theProfile(SEED_R6))
	var theSlotBefore: PackedByteArray = _theSlotBytes(SEED_R6)
	var theMetaBefore: PackedByteArray = _theMetaBytes()
	var theResult: Dictionary = _theRecovery().recover()
	_check(str(theResult.get("state", "")) == "unconfirmed_terminal",
		"[R6] the unconfirmed terminal was refused",
		"the state: '%s' the reason: '%s'" % [
			str(theResult.get("state", "")), str(theResult.get("reason", ""))])
	_check(not bool(theResult.get("rewards_applied", false)),
		"[R6] the refusal paid nothing")
	_check(_theSlotBytes(SEED_R6) == theSlotBefore,
		"[R6] the checkpoint was not destroyed")
	_check(_theMetaBytes() == theMetaBefore,
		"[R6] the profile was not overwritten")


## R7: a NEWER transaction whose instance ALREADY completed is
## REFUSED: a run that reached its terminal checkpoint cannot reach it
## twice.
func _test_R7_the_already_completed_instance_is_refused() -> void:
	print("[R7] the already completed instance is refused")
	_theClearTree()
	var thePaid: Dictionary = _theTarget(THE_SOUL, 4)
	var thePending: Dictionary = _theTarget(99, 5)
	var thePaidId: String = _theTxnId(SEED_R7, 0)
	var thePendingId: String = _theTxnId(SEED_R7, 1)
	_theWritePending(SEED_R7, thePendingId, THE_KIND_END_RUN, thePending)
	_thePutProfile(_theCompletedProfile(SEED_R7, thePaidId, thePaid))
	var theSlotBefore: PackedByteArray = _theSlotBytes(SEED_R7)
	var theMetaBefore: PackedByteArray = _theMetaBytes()
	var theResult: Dictionary = _theRecovery().recover()
	_check(str(theResult.get("state", "")) == "already_completed",
		"[R7] the second terminal payout was refused",
		"the state: '%s' the reason: '%s'" % [
			str(theResult.get("state", "")), str(theResult.get("reason", ""))])
	_check(not bool(theResult.get("rewards_applied", false)),
		"[R7] the refusal paid nothing")
	_check(_theSlotBytes(SEED_R7) == theSlotBefore,
		"[R7] the checkpoint was not destroyed")
	_check(_theMetaBytes() == theMetaBefore,
		"[R7] the profile was not overwritten")
	var theUnsafe: Array = theResult.get("unsafe_seeds", [])
	_check(theUnsafe.has(SEED_R7),
		"[R7] the slot was marked unsafe",
		"the unsafe seeds: %s" % str(theUnsafe))


## R8: an equal marker with a matching receipt AND a completion proof
## pays NOTHING again and only cleans up.
func _test_R8_the_paid_transaction_is_not_paid_again() -> void:
	print("[R8] the paid transaction is not paid again")
	_theClearTree()
	var theTarget: Dictionary = _theTarget()
	var theTxnId: String = _theTxnId(SEED_R8)
	_theWritePending(SEED_R8, theTxnId, THE_KIND_END_RUN, theTarget)
	_thePutProfile(_theCompletedProfile(SEED_R8, theTxnId, theTarget))
	var theMetaBefore: PackedByteArray = _theMetaBytes()
	var theResult: Dictionary = _theRecovery().recover()
	_check(bool(theResult.get("ok", false)),
		"[R8] the recovery settled the transaction",
		"the state: '%s' the reason: '%s'" % [
			str(theResult.get("state", "")), str(theResult.get("reason", ""))])
	_check(bool(theResult.get("already_applied", false)),
		"[R8] the transaction was already applied")
	_check(not bool(theResult.get("rewards_applied", false)),
		"[R8] the rewards were not applied a second time")
	_check(not FileAccess.file_exists(RUNS_DIR + "run_%d.tres" % SEED_R8),
		"[R8] the pending checkpoint was cleaned up")
	_check(_theMetaBytes() == theMetaBefore,
		"[R8] the profile was not rewritten")


func _expect_preserved(seed_value: int, expected: String, label: String) -> void:
	var slot_before := _theSlotBytes(seed_value)
	var meta_before := _theMetaBytes()
	_check(not slot_before.is_empty() and not meta_before.is_empty(), label + " fixture")
	var result: Dictionary = _theRecovery().recover()
	_check(not result.ok and result.state == expected, label + " refusal", str(result))
	_check(not result.rewards_applied and not result.cleanup_completed, label + " no effects")
	_check(result.unsafe_seeds.has(seed_value), label + " unsafe slot")
	_check(_theSlotBytes(seed_value) == slot_before, label + " checkpoint preserved")
	_check(_theMetaBytes() == meta_before, label + " profile preserved")


func _test_R9_foreign_instance_and_transaction() -> void:
	_theClearTree()
	# Both IDs agree with each other but refer to a different slot.
	var dto := _theValidDto(SEED_R9)
	dto.run_status = "finished"
	dto.run_instance_id = _theInstanceId(THE_OTHER_SEED)
	dto.pending_txn = {
		"txn_id": _theTxnId(THE_OTHER_SEED),
		"kind": THE_KIND_END_RUN,
		"target": _theTarget(),
	}
	_theWriteDto(SEED_R9, dto)
	_thePutProfile(_theProfile(THE_OTHER_SEED))
	_expect_preserved(SEED_R9, "invalid_target", "[R9] foreign seed")


func _test_R10_terminal_payment_evidence() -> void:
	var txn_id := _theTxnId(SEED_R10)
	for mode in ["missing", "conflict_last", "conflict_first"]:
		_theClearTree()
		var profile := _theCompletedProfile(SEED_R10, txn_id, _theTarget())
		profile.current_run_seed = 0
		var target := _theTarget()
		if mode == "missing":
			profile.applied_meta_receipts.clear()
			target = _theTarget(99)
		else:
			var other := _thePaidProfile(SEED_R10, txn_id, _theTarget(99))
			profile.applied_meta_receipts.append(other.applied_meta_receipts[0])
			if mode == "conflict_first":
				profile.applied_meta_receipts.reverse()
		_theWritePending(SEED_R10, txn_id, THE_KIND_END_RUN, target)
		_thePutProfile(profile)
		_expect_preserved(SEED_R10, "receipt_conflict", "[R10] " + mode)


# -----------------------------------------------------------------------------
# Gate A-F -- the additions of the review
# -----------------------------------------------------------------------------

## A: the prepared transaction is FROZEN.
##
## The rewards of a prepared transaction are FIXED: a profile that moved
## after the preparation must not change the transaction, and it must not
## cost a single draw.
func _test_A_the_prepared_transaction_is_frozen() -> void:
	print("[A] the prepared transaction is frozen")
	_theClearTree()
	var theStorage: Object = _theStorage()
	var theProducer: Object = RunEndProducerScript.new(theStorage)
	RngServiceScript.seed_run(THE_RNG_SEED)
	var theProfile: MetaProfileScript = _theProfile(SEED_A)
	var theFirst: Dictionary = theProducer.prepare(true, theProfile,
		_theState(SEED_A), _theParts())
	_check(bool(theFirst.get("ok", false)),
		"[A] the first preparation succeeded",
		"the reason: '%s'" % str(theFirst.get("reason", "")))
	var theSoulBefore: int = int(
		((theFirst.get("prepared", {}) as Dictionary).get("target", {}) as Dictionary)
			.get("soul_currency", -1))
	var theCountBefore: int = RngServiceScript.get_draw_count()
	# The profile MOVES after the preparation.
	theProfile.soul_currency = int(theProfile.soul_currency) + 1
	var theSecond: Dictionary = theProducer.prepare(true, theProfile,
		_theState(SEED_A), _theParts())
	var theSoulAfter: int = int(
		((theSecond.get("prepared", {}) as Dictionary).get("target", {}) as Dictionary)
			.get("soul_currency", -2))
	_check(bool(theSecond.get("ok", false)),
		"[A] the repeat succeeded",
		"the reason: '%s'" % str(theSecond.get("reason", "")))
	_check(theSoulAfter == theSoulBefore,
		"[A] the profile change did not change the frozen reward",
		"before: %d after: %d" % [theSoulBefore, theSoulAfter])
	_check(RngServiceScript.get_draw_count() == theCountBefore,
		"[A] the profile change cost no draw",
		"before: %d after: %d" % [
			theCountBefore, RngServiceScript.get_draw_count()])


## B: a refusal AFTER the draw restores the seed, the machine state AND
## the draw counter.
##
## The confirmed lever: a unit whose current_hp is below the sentinel
## ("-2") makes the semantic validator refuse the terminal checkpoint.
## The refusal happens AFTER the unlock was drawn, so the gameplay
## stream must go back EXACTLY where it was -- and the counter with it.
## The counter is the reason the count starts at a NON-ZERO value: a
## legacy restore would reset it to zero and the check would pass for
## the wrong reason.
func _test_B_the_post_draw_refusal_restores_the_stream() -> void:
	print("[B] the post-draw refusal restores the stream")
	_theClearTree()
	var theStorage: Object = _theStorage()
	# The confirmed lever: the validator refuses this unit.
	var theBad: RunDomainState = _theState(SEED_B)
	var theUnit: RunUnit = theBad.create_unit(&"warrior", 100, 0)
	theUnit.current_hp = -2
	var theDto: Dictionary = RunCheckpointV5MapperScript.to_v5_dto(
		theBad, "prep", {}, {}, {}, {}, RngServiceScript.snapshot())
	var theSemantic: Dictionary = RunDomainSemanticValidatorScript.validate(theDto)
	_check(not bool(theSemantic.get("success", false)),
		"[B] the validator refused the checkpoint")
	var theCodes: Array = []
	for theDiagnostic in theSemantic.get("diagnostics", []):
		theCodes.append(str((theDiagnostic as RefCounted).code))
	_check(theCodes.has("current_hp_below_sentinel"),
		"[B] the validator reported the confirmed diagnostic",
		"the codes: %s" % str(theCodes))
	# The stream starts at a NON-ZERO counter, so the restoration of the
	# counter cannot pass for a reset.
	RngServiceScript.seed_run(THE_RNG_SEED)
	for _i in 3:
		RngServiceScript.randf()
	_check(RngServiceScript.get_draw_count() > 0,
		"[B] the stream started at a non-zero counter",
		"the draw count: %d" % RngServiceScript.get_draw_count())
	# The CONTROL: the same victory on a sound state DRAWS.
	var theControl: Object = RunEndProducerScript.new(theStorage)
	var theControlCount: int = RngServiceScript.get_draw_count()
	var theControlResult: Dictionary = theControl.prepare(true,
		_theProfile(SEED_B), _theState(SEED_B), _theParts())
	_check(bool(theControlResult.get("ok", false)),
		"[B] the sound preparation succeeded",
		"the reason: '%s'" % str(theControlResult.get("reason", "")))
	_check(RngServiceScript.get_draw_count() > theControlCount,
		"[B] the victory really draws",
		"before: %d after: %d" % [
			theControlCount, RngServiceScript.get_draw_count()])
	# The refusal: the same victory on the POISONED state.
	var theBefore: Dictionary = RngServiceScript.snapshot_runtime()
	var theProducer: Object = RunEndProducerScript.new(theStorage)
	var theResult: Dictionary = theProducer.prepare(true, _theProfile(SEED_B),
		theBad, _theParts())
	var theAfter: Dictionary = RngServiceScript.snapshot_runtime()
	_check(not bool(theResult.get("ok", false)),
		"[B] the poisoned preparation was refused",
		"the reason: '%s'" % str(theResult.get("reason", "")))
	_check(str(theResult.get("reason", "")).contains("semantic validation"),
		"[B] the refusal came from the post-draw validation",
		"the reason: '%s'" % str(theResult.get("reason", "")))
	_check(int(theBefore.get("seed", -1)) == int(theAfter.get("seed", -2)),
		"[B] the seed was restored",
		"before: %s after: %s" % [
			str(theBefore.get("seed", "")), str(theAfter.get("seed", ""))])
	_check(int(theBefore.get("state", -1)) == int(theAfter.get("state", -2)),
		"[B] the machine state was restored",
		"before: %s after: %s" % [
			str(theBefore.get("state", "")), str(theAfter.get("state", ""))])
	_check(int(theBefore.get("draw_count", -1)) == int(theAfter.get("draw_count", -2)),
		"[B] the draw counter was restored",
		"before: %s after: %s" % [
			str(theBefore.get("draw_count", "")), str(theAfter.get("draw_count", ""))])
	_check(int(theAfter.get("draw_count", 0)) > 0,
		"[B] the restored counter is still the non-zero one",
		"the draw count: %d" % int(theAfter.get("draw_count", 0)))
	_check(theBefore == theAfter,
		"[B] the whole runtime snapshot was restored",
		"before: %s after: %s" % [str(theBefore), str(theAfter)])


## C: a meta profile that cannot be read at the COMMIT GATE is a
## CONTROLLED refusal: no reward, no write, no deletion.
##
## A read failure is NOT the absence of a proof: an unreadable profile
## must never be treated as a profile without receipts, and it must
## never be overwritten.
func _test_C_the_unreadable_profile_before_the_commit_is_refused() -> void:
	print("[C] the unreadable profile before the commit is refused")
	_theClearTree()
	var theTarget: Dictionary = _theTarget()
	var theTxnId: String = _theTxnId(SEED_C)
	_theWritePending(SEED_C, theTxnId, THE_KIND_END_RUN, theTarget)
	_thePutProfile(_theProfile(SEED_C))
	var theSlotBefore: PackedByteArray = _theSlotBytes(SEED_C)
	var theMetaBefore: PackedByteArray = _theMetaBytes()
	var theSeam: _UnreadableOnSecondRead = _UnreadableOnSecondRead.new()
	theSeam.theStore = _theStore()
	var theResult: Dictionary = _theRecovery(theSeam).recover()
	_check(str(theResult.get("state", "")) == "meta_unreadable",
		"[C] the unreadable profile was refused",
		"the state: '%s' the reason: '%s'" % [
			str(theResult.get("state", "")), str(theResult.get("reason", ""))])
	_check(not bool(theResult.get("rewards_applied", false)),
		"[C] the refusal paid nothing")
	_check(_theSlotBytes(SEED_C) == theSlotBefore,
		"[C] the checkpoint was not destroyed")
	_check(_theMetaBytes() == theMetaBefore,
		"[C] the profile was not overwritten")
	_check(theSeam.theReads >= 2,
		"[C] the refusal happened at the commit gate",
		"the reads: %d" % theSeam.theReads)
	# The profile VANISHED: it was there when the recovery started and
	# it is gone at the commit gate. A profile that never existed and a
	# profile that was DELETED are two different states, and only the
	# store can tell them apart: the recovery must not resurrect a
	# deleted profile with the rewards on it.
	var theVanished: _VanishedProfile = _VanishedProfile.new()
	theVanished.theStore = _theStore()
	var theVanishedResult: Dictionary = _theRecovery(theVanished).recover()
	_check(str(theVanishedResult.get("state", "")) == "meta_unreadable",
		"[C] the vanished profile was refused",
		"the state: '%s' the reason: '%s'" % [
			str(theVanishedResult.get("state", "")),
			str(theVanishedResult.get("reason", ""))])
	_check(not bool(theVanishedResult.get("rewards_applied", false)),
		"[C] the vanished profile paid nothing")
	_check(_theSlotBytes(SEED_C) == theSlotBefore,
		"[C] the vanished profile left the checkpoint alone")


## D: a completion ledger that changed BEFORE the commit is the one the
## recovery acts on.
##
## The durable facts are read ONCE, immediately before the commit, and
## they are read from ONE generation of the profile: a ledger that grew
## under the recovery must be SEEN, or a terminal transaction would be
## paid twice.
func _test_D_the_ledger_change_before_the_commit_is_seen() -> void:
	print("[D] the ledger change before the commit is seen")
	_theClearTree()
	var thePaid: Dictionary = _theTarget(THE_SOUL, 4)
	var thePending: Dictionary = _theTarget(99, 5)
	var thePaidId: String = _theTxnId(SEED_D, 0)
	var thePendingId: String = _theTxnId(SEED_D, 1)
	_theWritePending(SEED_D, thePendingId, THE_KIND_END_RUN, thePending)
	_thePutProfile(_thePaidProfile(SEED_D, thePaidId, thePaid))
	var theSlotBefore: PackedByteArray = _theSlotBytes(SEED_D)
	var theMetaBefore: PackedByteArray = _theMetaBytes()
	var theSeam: _LedgerChangedOnSecondRead = _LedgerChangedOnSecondRead.new()
	theSeam.theStore = _theStore()
	theSeam.theInstanceId = _theInstanceId(SEED_D)
	var theResult: Dictionary = _theRecovery(theSeam).recover()
	_check(str(theResult.get("state", "")) == "already_completed",
		"[D] the grown ledger was seen at the commit gate",
		"the state: '%s' the reason: '%s'" % [
			str(theResult.get("state", "")), str(theResult.get("reason", ""))])
	_check(not bool(theResult.get("rewards_applied", false)),
		"[D] the second terminal payout was refused")
	_check(_theSlotBytes(SEED_D) == theSlotBefore,
		"[D] the checkpoint was not destroyed")
	_check(_theMetaBytes() == theMetaBefore,
		"[D] the profile was not overwritten")


## E: an older pending whose kind contradicts its status is refused by
## the CONTRADICTION, and the consistent older pending is still HELD.
##
## The consistency of the kind and the status is checked BEFORE the
## order of the transactions, so a contradictory checkpoint is reported
## as the contradiction it is -- and a CONSISTENT older pending is
## still held (historical_pending): its rewards are already in the
## profile, the marker is not rolled back and the evidence survives.
func _test_E_the_contradictory_historical_pending_is_refused() -> void:
	print("[E] the contradictory historical pending is refused")
	_theClearTree()
	var theTarget: Dictionary = _theTarget()
	var thePendingId: String = _theTxnId(SEED_E, THE_TXN_SEQ, THE_KIND_TREASURE)
	var theMarkerId: String = _theTxnId(SEED_E, THE_TXN_SEQ, THE_KIND_END_RUN, 2)
	# The contradictory case: an OLDER pending on a FINISHED checkpoint.
	_theWritePending(SEED_E, thePendingId, THE_KIND_TREASURE, theTarget, "finished")
	var theProfile: MetaProfileScript = _theProfile(SEED_E)
	theProfile.soul_currency = 2
	theProfile.applied_meta_txn_id = theMarkerId
	_thePutProfile(theProfile)
	var theSlotBefore: PackedByteArray = _theSlotBytes(SEED_E)
	var theMetaBefore: PackedByteArray = _theMetaBytes()
	var theResult: Dictionary = _theRecovery().recover()
	_check(str(theResult.get("state", "")) == "kind_status_conflict",
		"[E] the contradiction was reported as the contradiction",
		"the state: '%s' the reason: '%s'" % [
			str(theResult.get("state", "")), str(theResult.get("reason", ""))])
	_check(not bool(theResult.get("rewards_applied", false)),
		"[E] the contradiction paid nothing")
	_check(_theSlotBytes(SEED_E) == theSlotBefore,
		"[E] the checkpoint was not destroyed")
	_check(_theMetaBytes() == theMetaBefore,
		"[E] the profile was not overwritten")
	var theAfter: Object = _theProfileOnDisk()
	_check(theAfter != null and str(theAfter.applied_meta_txn_id) == theMarkerId,
		"[E] the marker was not rolled back",
		"the marker: '%s'" % ("" if theAfter == null else str(theAfter.applied_meta_txn_id)))
	# The consistent case: an OLDER pending on an ACTIVE checkpoint is
	# still HELD, with its evidence on the disk.
	_theClearTree()
	_theWritePending(SEED_E, thePendingId, THE_KIND_TREASURE, theTarget, "active")
	var theHeld: MetaProfileScript = _theProfile(SEED_E)
	theHeld.soul_currency = 2
	theHeld.applied_meta_txn_id = theMarkerId
	_thePutProfile(theHeld)
	var theHeldBefore: PackedByteArray = _theSlotBytes(SEED_E)
	var theHeldMeta: PackedByteArray = _theMetaBytes()
	var theHeldResult: Dictionary = _theRecovery().recover()
	_check(str(theHeldResult.get("state", "")) == "historical_pending",
		"[E] the consistent older pending is still held",
		"the state: '%s' the reason: '%s'" % [
			str(theHeldResult.get("state", "")), str(theHeldResult.get("reason", ""))])
	_check(not bool(theHeldResult.get("rewards_applied", false)),
		"[E] the held transaction paid nothing")
	_check(_theSlotBytes(SEED_E) == theHeldBefore,
		"[E] the evidence of the held transaction survived")
	_check(_theMetaBytes() == theHeldMeta,
		"[E] the profile of the held transaction was not rewritten")


## F: the MainMenu blocks a new run and hides the unsafe slot for every
## NEW refusal state.
##
## A slot that still holds an unsettled transaction is not offered for a
## continuation, and a new run is refused while the recovery has not
## settled: the old transaction must be settled first, or the rewards
## would be lost.
func _test_F_the_menu_blocks_the_new_refusal_states() -> void:
	print("[F] the menu blocks the new refusal states")
	_theClearTree()
	var theStates: Array = [
		"kind_status_conflict",
		"unconfirmed_terminal",
		"receipt_conflict",
		"already_completed",
		"missing_completion",
		"marker_changed",
	]
	for theState in theStates:
		var theMenu: Node = _theMenu()
		var theSeam: _MenuSeam = _MenuSeam.new()
		var theProfile: MetaProfileScript = _theProfile(SEED_F)
		theProfile.current_run_seed = SEED_F
		theSeam.theProfile = theProfile
		theMenu.set_save_repository_for_test(RunSaveRepositoryScript.new(RUNS_DIR))
		theMenu.set_meta_persistence_for_test(theSeam, theSeam)
		theMenu.set_recovery_callable(func() -> Dictionary:
			return {
				"state": theState,
				"ok": false,
				"unsafe_seeds": [SEED_F] as Array[int],
			})
		var theRequested: Array = []
		theMenu.connect("run_requested", func(_request: Object) -> void:
			theRequested.append(_request))
		get_root().add_child.call_deferred(theMenu)
		await process_frame
		await process_frame
		_check(not bool(theMenu.call("recovery_is_settled")),
			"[F] the menu knows the '%s' state is unsettled" % theState,
			"the state: '%s'" % theState)
		_check(int(theMenu.call("continue_seed")) == 0,
			"[F] the unsafe slot is not offered for a continuation: '%s'" % theState,
			"the continue seed: %d" % int(theMenu.call("continue_seed")))
		theMenu.call("_on_new_run_pressed")
		await process_frame
		_check(theRequested.is_empty(),
			"[F] the new run was refused: '%s'" % theState,
			"the requests: %s" % str(theRequested))
		await process_frame


# -----------------------------------------------------------------------------
# The seams
# -----------------------------------------------------------------------------

## A store whose profile CANNOT be read from the second read on.
##
## The first read is the profile the recovery starts from; the second
## read is the commit gate, and the gate cannot establish the durable
## facts: a read failure is not the absence of a proof.
class _UnreadableOnSecondRead:
	extends RefCounted
	var theStore: Object = null
	var theReads: int = 0

	func load_meta() -> Object:
		theReads += 1
		if theReads >= 2:
			return null
		return theStore.load_meta()

	func save_meta(profile: Object) -> bool:
		return bool(theStore.save_meta(profile))

	func profile_existed() -> bool:
		return bool(theStore.profile_existed())


## A store whose completion ledger GROWS between the two reads.
##
## The ledger is the proof that the run instance reached its terminal
## checkpoint. It grew under the recovery, so the recovery must see it.
class _LedgerChangedOnSecondRead:
	extends RefCounted
	var theStore: Object = null
	var theInstanceId: String = ""
	var theReads: int = 0

	func load_meta() -> Object:
		theReads += 1
		var theProfile: Object = theStore.load_meta()
		if theProfile == null:
			return null
		if theReads >= 2 and theInstanceId != "":
			var theCompleted: Array[String] = []
			for theEntry in theProfile.completed_run_instance_ids:
				theCompleted.append(str(theEntry))
			if not theCompleted.has(theInstanceId):
				theCompleted.append(theInstanceId)
			theProfile.completed_run_instance_ids = theCompleted
		return theProfile

	func save_meta(profile: Object) -> bool:
		return bool(theStore.save_meta(profile))

	func profile_existed() -> bool:
		return bool(theStore.profile_existed())


## A store whose profile VANISHES between the two reads.
##
## The first read is the profile the recovery starts from; before the
## second read the profile FILE is gone. The store still answers -- a
## missing file is the FIRST RUN, not a failure -- but the profile that
## carried the rewards is no longer there, and the recovery must not
## write a new one over the place it used to be.
class _VanishedProfile:
	extends RefCounted
	var theStore: Object = null
	var theReads: int = 0

	func load_meta() -> Object:
		theReads += 1
		if theReads >= 2:
			# The profile file is deleted under the recovery.
			var thePath: String = META_DIR + "meta.tres"
			if FileAccess.file_exists(thePath):
				DirAccess.remove_absolute(ProjectSettings.globalize_path(thePath))
		return theStore.load_meta()

	func save_meta(profile: Object) -> bool:
		return bool(theStore.save_meta(profile))

	func profile_existed() -> bool:
		return bool(theStore.profile_existed())


## The persistence seam of the menu: the menu reads the profile through
## it, and it never touches the production storage.
class _MenuSeam:
	extends RefCounted
	var theProfile: Object = null

	func write_meta(profile: Object) -> bool:
		return true

	func read_meta() -> Object:
		if theProfile == null:
			return MetaProfileScript.new()
		return theProfile
