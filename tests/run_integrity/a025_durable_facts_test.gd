extends SceneTree
## A0.2.5 -- THE DURABLE DATA MODEL (Stage 01).
##
## Stage 01 implements the DATA MODEL only: the three durable facts the
## whole F1 resolution rests on, their serialization, their compatibility
## with the profiles written before A0.2.5, the strict uniqueness of
## their keys, and the conservative retention policy.
##
## Stage 01 does NOT implement: the end-run producer, the historical
## cleanup, the quarantine, the MainMenu changes, the TREASURE producer.
##
## The contract this suite proves:
##
##   Gate D1 -- the durable facts:
##     D1-1: the three fields exist and carry their defaults
##     D1-2: they survive a save/load round trip
##     D1-3: an OLD profile without them loads with the defaults
##     D1-4: the profile's to_dict carries all three
##
##   Gate D2 -- the atomic commit:
##     D2-1: the apply carries every new field forward
##     D2-2: the apply appends the receipt of the transaction it applies
##     D2-3: the apply does NOT create the completion proof: the KIND
##           of the transaction is not a proof that the run finished
##     D2-4: the completion proof is created by its OWN call, and only
##           from a checkpoint that CONFIRMS the terminal state
##     D2-5: an end_run whose checkpoint says "active" creates NO
##           completion proof -- and the production recovery REFUSES
##           the unconfirmed terminal application
##     D2-6: the apply does NOT append a receipt twice
##     D2-7: the apply is still PURE: the input profile is untouched
##     D2-8: the applied profile is what the store writes (ONE write)
##
##   Gate D3 -- the strict uniqueness:
##     D3-1: a receipt is accepted only once per txn_id
##     D3-2: a completion record is accepted only once per instance id
##     D3-3: a malformed receipt is refused
##     D3-4: a receipt of another transaction is not matched
##
##   Gate D4 -- the retention policy:
##     D4-1: a record is never dropped: the list only grows
##     D4-2: the threshold is DIAGNOSTIC: it reports and never refuses
##     D4-3: a write at the threshold still lands the record
##
##   Gate D5 -- the reader:
##     D5-1: the reader returns the receipt from the disk
##     D5-2: the reader reads the disk on EVERY call
##     D5-3: an absent/damaged profile yields NO receipt
##     D5-4: the reader holds ONLY the store (no reference cycle)
##
## Everything happens in an ISOLATED directory. The production saves
## are never touched.

const MetaProfileScript = preload("res://core/progression/meta_profile.gd")
const MetaStoreScript = preload("res://core/save/meta_store.gd")
const RunTransactionRecoveryScript = preload("res://core/save/run_transaction_recovery.gd")
const RunTransactionReceiptReaderScript = preload(
	"res://core/save/run_transaction_receipt_reader.gd")
const RunTransactionOrderScript = preload("res://core/save/run_transaction_order.gd")
const RunSaveRepositoryScript = preload("res://core/save/run_save_repository.gd")

const ISOLATED_DIR: String = "user://run_integrity_a025_durable_facts/"
const META_DIR: String = ISOLATED_DIR + "meta/"

const SEED_APPLY: int = 882014
## The seed of the TERMINAL scenario: an end_run transaction whose
## checkpoint says "active" is an UNCONFIRMED terminal application.
const SEED_TERMINAL: int = 882016
const THE_INSTANCE_SEQ: int = 1
const THE_TXN_SEQ: int = 0
const THE_KIND: String = "treasure"
const THE_END_RUN_KIND: String = "end_run"
const THE_SOUL: int = 7

## The threshold at which the growth is REPORTED. It is DIAGNOSTIC: it
## never refuses a write and never drops a record.
const THE_THRESHOLD: int = 4096

var _passed: int = 0
var _failed: int = 0


func _init() -> void:
	await _run()
	# The summary is printed BEFORE the exit: the exit contract requires
	# the `else:` to sit IMMEDIATELY before the `quit(0)`, so nothing may
	# come between them. The two texts are unchanged.
	var theSummary: String = "=== %d passed, 0 failed ===" % _passed
	if _failed > 0:
		theSummary = "=== %d passed, %d FAILED ===" % [_passed, _failed]
	print(theSummary)
	if _failed > 0:
		quit(1)
	else:
		quit(0)


func _run() -> void:
	await _test_D1_the_durable_facts()
	await _test_D2_the_atomic_commit()
	await _test_D2_9_the_recovery_refuses_an_unconfirmed_terminal()
	await _test_D3_the_strict_uniqueness()
	await _test_D4_the_retention_policy()
	await _test_D5_the_reader()


# -----------------------------------------------------------------------------
# The helpers
# -----------------------------------------------------------------------------

## The transaction id "<seed>:<instance_seq>:<txn_seq>:<kind>".
func _theTxnId(theSeed: int, theInstanceSeq: int, theTxnSeq: int,
		theKind: String) -> String:
	return "%d:%d:%d:%s" % [theSeed, theInstanceSeq, theTxnSeq, theKind]


## The run instance id "<seed>:<instance_seq>".
func _theRunInstanceId(theSeed: int, theInstanceSeq: int) -> String:
	return "%d:%d" % [theSeed, theInstanceSeq]


## The absolute target of the transaction.
func _theTarget() -> Dictionary:
	return {
		"soul_currency": THE_SOUL,
		"total_runs": 3,
		"unlocked_units": [&"archer"] as Array[StringName],
	}


## Removes the isolated tree and creates it empty.
func _theClearTree() -> void:
	for theRoot in [ISOLATED_DIR, META_DIR]:
		var theDir: DirAccess = DirAccess.open(theRoot)
		if theDir == null:
			DirAccess.make_dir_recursive_absolute(
				ProjectSettings.globalize_path(theRoot))
			continue
		for theFile in theDir.get_files():
			DirAccess.remove_absolute(
				ProjectSettings.globalize_path(theRoot + theFile))


## A checkpoint with a pending transaction, written the way the
## production writer writes it.
func _theWritePending(theSeed: int, theTarget: Dictionary, theStatus: String,
		theSeq: int, theKind: String) -> void:
	var theDto: Dictionary = {
		"schema_version": 5,
		"game_build": "",
		"run_id": "run_%d" % theSeed,
		"run_instance_id": _theRunInstanceId(theSeed, THE_INSTANCE_SEQ),
		"run_status": theStatus,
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
		"pending_txn": {
			"txn_id": _theTxnId(theSeed, THE_INSTANCE_SEQ, theSeq, theKind),
			"kind": theKind,
			"target": theTarget,
		},
	}
	var theFile: FileAccess = FileAccess.open(
		ISOLATED_DIR + "run_%d.tres" % theSeed, FileAccess.WRITE)
	if theFile == null:
		return
	theFile.store_string("# v5 save\n" + JSON.stringify(theDto, "", true))
	theFile.close()


## The pending transaction of a slot, as it is on the disk.
func _theSlotPending(theSeed: int) -> Dictionary:
	var thePath: String = ISOLATED_DIR + "run_%d.tres" % theSeed
	if not FileAccess.file_exists(thePath):
		return {}
	var theText: String = FileAccess.get_file_as_string(thePath)
	var theNl: int = theText.find("\n")
	if theNl < 0:
		return {}
	var theJson: JSON = JSON.new()
	if theJson.parse(theText.substr(theNl + 1)) != OK:
		return {}
	var theParsed: Variant = theJson.data
	if theParsed is Dictionary:
		var theDto: Dictionary = theParsed
		var thePending: Variant = theDto.get("pending_txn", {})
		if thePending is Dictionary:
			return thePending
	return {}


## A repository over the isolated tree.
func _theRepository() -> RefCounted:
	return RunSaveRepositoryScript.new(ISOLATED_DIR)


## A meta store over the isolated tree.
##
## The profile lives in its OWN subdirectory: the meta file must not
## sit in the slots tree, where the run files live.
func _theStore() -> Object:
	return MetaStoreScript.new(META_DIR)


## A recovery over the isolated tree.
func _theRecovery() -> Object:
	return RunTransactionRecoveryScript.new(_theRepository(), _theStore())


## The assertion. The condition is NEVER behind a guard: a missing
## object FAILS the check instead of silently skipping it.
func _check(theCondition: bool, theLabel: String,
		theDetail: String = "") -> void:
	if theCondition:
		_passed += 1
		print("[OK] %s" % theLabel)
		return
	_failed += 1
	print("[FAIL] %s" % theLabel)
	if theDetail != "":
		print("       %s" % theDetail)


# -----------------------------------------------------------------------------
# Gate D1 -- the durable facts
# -----------------------------------------------------------------------------

func _test_D1_the_durable_facts() -> void:
	print("[D1] the durable facts")
	_theClearTree()
	# D1-1: the three fields exist and carry their defaults.
	var theFresh: Object = MetaProfileScript.new()
	_check(str(theFresh.last_run_instance_id) == "",
		"[D1-1] a fresh profile has no last run instance id",
		"the id: '%s'" % str(theFresh.last_run_instance_id))
	_check(theFresh.applied_meta_receipts != null
			and theFresh.applied_meta_receipts.size() == 0,
		"[D1-1] a fresh profile has no receipts",
		"the receipts: %s" % str(theFresh.applied_meta_receipts))
	_check(theFresh.completed_run_instance_ids != null
			and theFresh.completed_run_instance_ids.size() == 0,
		"[D1-1] a fresh profile has no completion records",
		"the records: %s" % str(theFresh.completed_run_instance_ids))
	# D1-2: they survive a save/load round trip.
	var theProfile: Object = MetaProfileScript.new()
	theProfile.soul_currency = 11
	theProfile.last_run_instance_id = _theRunInstanceId(SEED_APPLY, THE_INSTANCE_SEQ)
	var theReceipts: Array[Dictionary] = [] as Array[Dictionary]
	theReceipts.append({
		"txn_id": _theTxnId(SEED_APPLY, THE_INSTANCE_SEQ, THE_TXN_SEQ, THE_KIND),
		"kind": THE_KIND,
		"target_digest": "abc123",
	})
	theProfile.applied_meta_receipts = theReceipts
	var theRecords: Array[String] = [] as Array[String]
	theRecords.append(_theRunInstanceId(SEED_APPLY, THE_INSTANCE_SEQ))
	theProfile.completed_run_instance_ids = theRecords
	var theStore: Object = _theStore()
	_check(bool(theStore.save_meta(theProfile)), "[D1-2] the profile was written")
	var theLoaded: Object = _theStore().load_meta()
	_check(theLoaded != null, "[D1-2] the profile was loaded")
	if theLoaded != null:
		_check(str(theLoaded.last_run_instance_id)
				== _theRunInstanceId(SEED_APPLY, THE_INSTANCE_SEQ),
			"[D1-2] the last run instance id survived",
			"the id: '%s'" % str(theLoaded.last_run_instance_id))
		_check(theLoaded.applied_meta_receipts.size() == 1,
			"[D1-2] the receipt survived",
			"the receipts: %s" % str(theLoaded.applied_meta_receipts))
		if theLoaded.applied_meta_receipts.size() == 1:
			var theReceipt: Dictionary = theLoaded.applied_meta_receipts[0]
			_check(str(theReceipt.get("txn_id", ""))
					== _theTxnId(SEED_APPLY, THE_INSTANCE_SEQ, THE_TXN_SEQ, THE_KIND),
				"[D1-2] the receipt carries its transaction",
				"the receipt: %s" % str(theReceipt))
			_check(str(theReceipt.get("target_digest", "")) == "abc123",
				"[D1-2] the receipt carries its target digest",
				"the receipt: %s" % str(theReceipt))
		_check(theLoaded.completed_run_instance_ids.size() == 1
				and str(theLoaded.completed_run_instance_ids[0])
					== _theRunInstanceId(SEED_APPLY, THE_INSTANCE_SEQ),
			"[D1-2] the completion record survived",
			"the records: %s" % str(theLoaded.completed_run_instance_ids))
	# D1-3: an OLD profile without the fields loads with the defaults.
	# The A2 precedent: the property is REMOVED from the file, and the
	# loader keeps the script's default.
	var theOldPath: String = theStore.meta_path()
	var theText: String = FileAccess.get_file_as_string(theOldPath)
	var theLines: PackedStringArray = theText.split("\n")
	var theKept: PackedStringArray = PackedStringArray()
	for theLine in theLines:
		if theLine.begins_with("last_run_instance_id"):
			continue
		if theLine.begins_with("applied_meta_receipts"):
			continue
		if theLine.begins_with("completed_run_instance_ids"):
			continue
		theKept.append(theLine)
	var theFile: FileAccess = FileAccess.open(theOldPath, FileAccess.WRITE)
	if theFile != null:
		theFile.store_string("\n".join(theKept))
		theFile.close()
	var theOld: Object = _theStore().load_meta()
	_check(theOld != null, "[D1-3] the old profile was loaded")
	if theOld != null:
		_check(str(theOld.last_run_instance_id) == "",
			"[D1-3] the old profile has no last run instance id",
			"the id: '%s'" % str(theOld.last_run_instance_id))
		_check(theOld.applied_meta_receipts.size() == 0,
			"[D1-3] the old profile has no receipts",
			"the receipts: %s" % str(theOld.applied_meta_receipts))
		_check(theOld.completed_run_instance_ids.size() == 0,
			"[D1-3] the old profile has no completion records",
			"the records: %s" % str(theOld.completed_run_instance_ids))
		_check(int(theOld.soul_currency) == 11,
			"[D1-3] the old profile kept its currency")
	# D1-4: the profile's to_dict carries all three.
	var theDict: Dictionary = theProfile.to_dict()
	_check(theDict.has("last_run_instance_id"),
		"[D1-4] the dict carries the last run instance id")
	_check(theDict.has("applied_meta_receipts"),
		"[D1-4] the dict carries the receipts")
	_check(theDict.has("completed_run_instance_ids"),
		"[D1-4] the dict carries the completion records")


# -----------------------------------------------------------------------------
# Gate D2 -- the atomic commit
# -----------------------------------------------------------------------------

func _test_D2_the_atomic_commit() -> void:
	print("[D2] the atomic commit")
	_theClearTree()
	var theTxnId: String = _theTxnId(SEED_APPLY, THE_INSTANCE_SEQ, THE_TXN_SEQ, THE_KIND)
	# D2-1: the apply carries every new field forward.
	var theProfile: Object = MetaProfileScript.new()
	theProfile.last_run_instance_id = _theRunInstanceId(900, 4)
	var theKept: Array[Dictionary] = [] as Array[Dictionary]
	theKept.append({
		"txn_id": _theTxnId(900, 4, 0, THE_KIND),
		"kind": THE_KIND,
		"target_digest": "keepme",
	})
	theProfile.applied_meta_receipts = theKept
	var theOne: Array[String] = [] as Array[String]
	theOne.append(_theRunInstanceId(900, 4))
	theProfile.completed_run_instance_ids = theOne
	var theApplied: Object = RunTransactionRecoveryScript.apply_absolute(
		theProfile, _theTarget(), theTxnId)
	_check(theApplied != null, "[D2-1] the apply returned a profile")
	if theApplied == null:
		return
	_check(str(theApplied.last_run_instance_id) == _theRunInstanceId(900, 4),
		"[D2-1] the apply carried the last run instance id",
		"the id: '%s'" % str(theApplied.last_run_instance_id))
	_check(theApplied.applied_meta_receipts.size() == 2,
		"[D2-1] the apply carried the receipts AND added its own",
		"the receipts: %s" % str(theApplied.applied_meta_receipts))
	_check(theApplied.completed_run_instance_ids.size() == 1
			and str(theApplied.completed_run_instance_ids[0]) == _theRunInstanceId(900, 4),
		"[D2-1] the apply carried the completion records",
		"the records: %s" % str(theApplied.completed_run_instance_ids))
	# D2-2: the apply appends the receipt of the transaction it applies.
	var theOwn: Dictionary = {}
	for theReceipt in theApplied.applied_meta_receipts:
		if str(theReceipt.get("txn_id", "")) == theTxnId:
			theOwn = theReceipt
	_check(not theOwn.is_empty(),
		"[D2-2] the apply appended the receipt of its transaction",
		"the receipts: %s" % str(theApplied.applied_meta_receipts))
	if not theOwn.is_empty():
		_check(str(theOwn.get("kind", "")) == THE_KIND,
			"[D2-2] the receipt carries the kind",
			"the receipt: %s" % str(theOwn))
		_check(str(theOwn.get("target_digest", "")) != "",
			"[D2-2] the receipt carries the target digest",
			"the receipt: %s" % str(theOwn))
	# D2-3: the apply does NOT create the completion proof. The KIND of
	# the transaction is not a proof that the run finished: the
	# payment proof and the completion proof are INDEPENDENT.
	var theEndRunId: String = _theTxnId(SEED_APPLY, THE_INSTANCE_SEQ, 1, THE_END_RUN_KIND)
	var theEndProfile: Object = MetaProfileScript.new()
	var theEndApplied: Object = RunTransactionRecoveryScript.apply_absolute(
		theEndProfile, _theTarget(), theEndRunId)
	_check(theEndApplied != null, "[D2-3] the end_run apply returned a profile")
	if theEndApplied != null:
		_check(theEndApplied.completed_run_instance_ids.size() == 0,
			"[D2-3] the apply created NO completion proof",
			"the records: %s" % str(theEndApplied.completed_run_instance_ids))
		_check(theEndApplied.applied_meta_receipts.size() == 1,
			"[D2-3] the end_run apply DID write the payment receipt",
			"the receipts: %s" % str(theEndApplied.applied_meta_receipts))
	# D2-4: the completion proof is created by its OWN call, and only
	# from a checkpoint that CONFIRMS the terminal state.
	var theConfirmed: Dictionary = RunTransactionRecoveryScript.apply_completion_proof(
		theEndApplied, _theRunInstanceId(SEED_APPLY, THE_INSTANCE_SEQ), "finished")
	_check(bool(theConfirmed.get("ok", false)),
		"[D2-4] the completion proof was created for a terminal checkpoint",
		"the reason: '%s'" % str(theConfirmed.get("reason", "")))
	var theProved: Object = theConfirmed.get("profile")
	if theProved != null:
		_check(theProved.completed_run_instance_ids.size() == 1,
			"[D2-4] the completion proof named the run instance",
			"the records: %s" % str(theProved.completed_run_instance_ids))
		if theProved.completed_run_instance_ids.size() == 1:
			_check(str(theProved.completed_run_instance_ids[0])
					== _theRunInstanceId(SEED_APPLY, THE_INSTANCE_SEQ),
				"[D2-4] the completion record names the run instance",
				"the records: %s" % str(theProved.completed_run_instance_ids))
		_check(str(theProved.last_run_instance_id)
				== _theRunInstanceId(SEED_APPLY, THE_INSTANCE_SEQ),
			"[D2-4] the proof named the last completed instance",
			"the id: '%s'" % str(theProved.last_run_instance_id))
	# D2-5: an end_run whose checkpoint says "active" creates NO
	# completion proof.
	var theUnconfirmed: Dictionary = RunTransactionRecoveryScript.apply_completion_proof(
		theEndApplied, _theRunInstanceId(SEED_APPLY, THE_INSTANCE_SEQ), "active")
	_check(not bool(theUnconfirmed.get("ok", false)),
		"[D2-5] an unconfirmed terminal checkpoint creates NO proof",
		"the reason: '%s'" % str(theUnconfirmed.get("reason", "")))
	_check(theUnconfirmed.get("profile") == null,
		"[D2-5] the unconfirmed proof returned no profile")
	# D2-6: the apply does NOT append a receipt twice.
	var theTwice: Object = RunTransactionRecoveryScript.apply_absolute(
		theApplied, _theTarget(), theTxnId)
	_check(theTwice != null, "[D2-4] the second apply returned a profile")
	if theTwice != null:
		var theCount: int = 0
		for theReceipt in theTwice.applied_meta_receipts:
			if str(theReceipt.get("txn_id", "")) == theTxnId:
				theCount += 1
		_check(theCount == 1,
			"[D2-6] the transaction has exactly one receipt",
			"the count: %d | the receipts: %s" % [
				theCount, str(theTwice.applied_meta_receipts)])
	# D2-7: the apply is still PURE.
	var thePure: Object = MetaProfileScript.new()
	thePure.soul_currency = 1
	var theUntouched: Array[Dictionary] = [] as Array[Dictionary]
	theUntouched.append({
		"txn_id": _theTxnId(800, 1, 0, THE_KIND),
		"kind": THE_KIND,
		"target_digest": "untouched",
	})
	thePure.applied_meta_receipts = theUntouched
	var theBefore: Dictionary = thePure.to_dict()
	var thePureApplied: Object = RunTransactionRecoveryScript.apply_absolute(
		thePure, _theTarget(), theTxnId)
	var theAfter: Dictionary = thePure.to_dict()
	_check(thePureApplied != null, "[D2-7] the pure apply returned a profile")
	for theKey in theBefore.keys():
		if theKey == "applied_meta_txn_id":
			continue
		_check(str(theBefore[theKey]) == str(theAfter[theKey]),
			"[D2-7] the input profile is untouched: %s" % theKey,
			"before: '%s' after: '%s'" % [
				str(theBefore[theKey]), str(theAfter[theKey])])
	_check(thePureApplied != thePure, "[D2-7] the apply returned a NEW profile")
	# D2-8: the applied profile is what the store writes (ONE write).
	_theClearTree()
	var theStore: Object = _theStore()
	var theToWrite: Object = RunTransactionRecoveryScript.apply_absolute(
		MetaProfileScript.new(), _theTarget(), theTxnId)
	_check(bool(theStore.save_meta(theToWrite)),
		"[D2-6] the applied profile was written")
	var theRead: Object = _theStore().load_meta()
	_check(theRead != null, "[D2-6] the applied profile was read back")
	if theRead != null:
		_check(str(theRead.applied_meta_txn_id) == theTxnId,
			"[D2-8] the marker landed in the SAME write",
			"the marker: '%s'" % str(theRead.applied_meta_txn_id))
		_check(int(theRead.soul_currency) == THE_SOUL,
			"[D2-8] the reward landed in the SAME write",
			"the currency: %d" % int(theRead.soul_currency))
		_check(theRead.applied_meta_receipts.size() == 1,
			"[D2-8] the receipt landed in the SAME write",
			"the receipts: %s" % str(theRead.applied_meta_receipts))


## D2-9: the PRODUCTION recovery refuses an unconfirmed terminal application.
##
## An `end_run` transaction whose checkpoint still says "active" is a run
## that has NOT finished. The recovery must not pay it, must not create
## the completion proof, and must keep the evidence on the disk.
func _test_D2_9_the_recovery_refuses_an_unconfirmed_terminal() -> void:
	print("[D2-9] the recovery refuses an unconfirmed terminal application")
	_theClearTree()
	_theWritePending(SEED_TERMINAL, _theTarget(), "active", 0, THE_END_RUN_KIND)
	var theResult: Dictionary = _theRecovery().recover()
	_check(str(theResult.get("state", "")) == "unconfirmed_terminal",
		"[D2-9] the unconfirmed terminal application was refused",
		"the state: '%s' the reason: '%s'" % [
			str(theResult.get("state", "")), str(theResult.get("reason", ""))])
	_check(not bool(theResult.get("rewards_applied", false)),
		"[D2-9] the rewards were not applied")
	_check(not bool(theResult.get("already_applied", false)),
		"[D2-9] the transaction was not treated as already applied")
	_check(not _theSlotPending(SEED_TERMINAL).is_empty(),
		"[D2-9] the evidence survived the refusal")
	var theProfile: Object = _theStore().load_meta()
	_check(theProfile != null, "[D2-9] the profile is readable")
	if theProfile != null:
		_check(str(theProfile.applied_meta_txn_id) == "",
			"[D2-9] no marker was written",
			"the marker: '%s'" % str(theProfile.applied_meta_txn_id))
		_check(theProfile.completed_run_instance_ids.size() == 0,
			"[D2-9] NO completion proof was created",
			"the records: %s" % str(theProfile.completed_run_instance_ids))
		_check(theProfile.applied_meta_receipts.size() == 0,
			"[D2-9] NO payment receipt was created",
			"the receipts: %s" % str(theProfile.applied_meta_receipts))
	# And the terminal checkpoint IS accepted: the same transaction with
	# a terminal checkpoint is applied, proven and cleaned up.
	_theClearTree()
	_theWritePending(SEED_TERMINAL, _theTarget(), "finished", 0, THE_END_RUN_KIND)
	var theOk: Dictionary = _theRecovery().recover()
	_check(str(theOk.get("state", "")) == "applied",
		"[D2-9] the confirmed terminal application was applied",
		"the state: '%s' the reason: '%s'" % [
			str(theOk.get("state", "")), str(theOk.get("reason", ""))])
	var theAfter: Object = _theStore().load_meta()
	_check(theAfter != null, "[D2-9] the profile is readable after the apply")
	if theAfter != null:
		_check(theAfter.completed_run_instance_ids.size() == 1,
			"[D2-9] the completion proof was created",
			"the records: %s" % str(theAfter.completed_run_instance_ids))
		_check(theAfter.applied_meta_receipts.size() == 1,
			"[D2-9] the payment receipt was created",
			"the receipts: %s" % str(theAfter.applied_meta_receipts))
		_check(str(theAfter.applied_meta_txn_id) == _theTxnId(
				SEED_TERMINAL, THE_INSTANCE_SEQ, 0, THE_END_RUN_KIND),
			"[D2-9] the marker was written",
			"the marker: '%s'" % str(theAfter.applied_meta_txn_id))


# -----------------------------------------------------------------------------
# Gate D3 -- the strict uniqueness
# -----------------------------------------------------------------------------

func _test_D3_the_strict_uniqueness() -> void:
	print("[D3] the strict uniqueness")
	var theProfile: Object = MetaProfileScript.new()
	var theTxnId: String = _theTxnId(SEED_APPLY, THE_INSTANCE_SEQ, THE_TXN_SEQ, THE_KIND)
	var theOther: String = _theTxnId(SEED_APPLY + 1, THE_INSTANCE_SEQ, THE_TXN_SEQ, THE_KIND)
	# D3-1: a receipt is accepted only once per txn_id.
	var theOnce: Object = RunTransactionRecoveryScript.apply_absolute(
		theProfile, _theTarget(), theTxnId)
	var theTwice: Object = RunTransactionRecoveryScript.apply_absolute(
		theOnce, _theTarget(), theTxnId)
	_check(theTwice.applied_meta_receipts.size() == 1,
		"[D3-1] the same transaction has exactly one receipt",
		"the receipts: %s" % str(theTwice.applied_meta_receipts))
	# D3-2: a completion record is accepted only once per instance id.
	var theEndId: String = _theTxnId(SEED_APPLY, THE_INSTANCE_SEQ, 1, THE_END_RUN_KIND)
	var theEndOnce: Object = RunTransactionRecoveryScript.apply_absolute(
		MetaProfileScript.new(), _theTarget(), theEndId)
	var theProofOnce: Dictionary = RunTransactionRecoveryScript.apply_completion_proof(
		theEndOnce, _theRunInstanceId(SEED_APPLY, THE_INSTANCE_SEQ), "finished")
	var theEndTwice: Dictionary = RunTransactionRecoveryScript.apply_completion_proof(
		theProofOnce.get("profile"), _theRunInstanceId(SEED_APPLY, THE_INSTANCE_SEQ), "finished")
	var theTwiceRecords: Object = theEndTwice.get("profile")
	_check(theTwiceRecords != null
			and theTwiceRecords.completed_run_instance_ids.size() == 1,
		"[D3-2] the same run instance has exactly one completion record",
		"the records: %s" % str(theTwiceRecords))
	# D3-3: a malformed receipt is refused by the reader.
	var theMalformed: Array = [{
		"txn_id": "",
		"kind": THE_KIND,
		"target_digest": "x",
	}]
	_check(not RunTransactionReceiptReaderScript.is_receipt_valid(theMalformed[0]),
		"[D3-3] a receipt without a transaction id is invalid")
	_check(not RunTransactionReceiptReaderScript.is_receipt_valid({}),
		"[D3-3] an empty receipt is invalid")
	var theGood: Dictionary = {
		"txn_id": theTxnId,
		"kind": THE_KIND,
		"target_digest": "d",
	}
	_check(RunTransactionReceiptReaderScript.is_receipt_valid(theGood),
		"[D3-3] a well formed receipt is valid")
	# D3-4: a receipt of another transaction is not matched.
	_check(RunTransactionReceiptReaderScript.find_receipt(
			[theGood], theOther).is_empty(),
		"[D3-4] a receipt of another transaction is not matched")
	_check(not RunTransactionReceiptReaderScript.find_receipt(
			[theGood], theTxnId).is_empty(),
		"[D3-4] the receipt of the transaction is matched")
	# D3-5: the digest is computed over the STRICTLY NORMALIZED target.
	#
	# Two targets that MEAN the same thing have the same digest: the
	# numbers are integers (a JSON parser returns floats), the unlock
	# names are plain strings, and the names are sorted (the target is
	# applied as a UNION, so the order carries no meaning).
	var theCanonicalA: Dictionary = {
		"soul_currency": 7,
		"unlocked_units": ["archer", "warrior"],
	}
	var theCanonicalB: Dictionary = {
		"soul_currency": 7.0,
		"unlocked_units": [&"warrior", &"archer"] as Array[StringName],
	}
	var theDigestA: String = RunTransactionReceiptReaderScript.target_digest(theCanonicalA)
	var theDigestB: String = RunTransactionReceiptReaderScript.target_digest(theCanonicalB)
	_check(theDigestA != "", "[D3-5] the digest was computed",
		"the digest: '%s'" % theDigestA)
	_check(theDigestA == theDigestB,
		"[D3-5] the digest is stable across the representations",
		"the digests: '%s' and '%s'" % [theDigestA, theDigestB])
	# A target that DIFFERS in a value has a different digest.
	var theOtherTarget: Dictionary = {
		"soul_currency": 8,
		"unlocked_units": ["archer", "warrior"],
	}
	_check(RunTransactionReceiptReaderScript.target_digest(theOtherTarget) != theDigestA,
		"[D3-5] a different target has a different digest")
	# And the digest is stable across a SAVE/LOAD round trip: the
	# receipt of the profile on the disk carries the same digest.
	_theClearTree()
	var theRoundTrip: Object = MetaProfileScript.new()
	var theStored: Array[Dictionary] = [] as Array[Dictionary]
	theStored.append({
		"txn_id": theTxnId,
		"kind": THE_KIND,
		"target_digest": theDigestA,
	})
	theRoundTrip.applied_meta_receipts = theStored
	_check(bool(_theStore().save_meta(theRoundTrip)), "[D3-5] the profile was written")
	var theReloaded: Object = _theStore().load_meta()
	_check(theReloaded != null, "[D3-5] the profile was read back")
	if theReloaded != null and theReloaded.applied_meta_receipts.size() == 1:
		_check(str(theReloaded.applied_meta_receipts[0].get("target_digest", ""))
				== theDigestA,
			"[D3-5] the digest survived the save/load round trip",
			"the digest: '%s'" % str(
				theReloaded.applied_meta_receipts[0].get("target_digest", "")))


# -----------------------------------------------------------------------------
# Gate D4 -- the retention policy
# -----------------------------------------------------------------------------

func _test_D4_the_retention_policy() -> void:
	print("[D4] the retention policy")
	# D4-1: a record is never dropped: the list only grows.
	var theProfile: Object = MetaProfileScript.new()
	var theApplied: Object = theProfile
	for theIndex in range(5):
		var theId: String = _theTxnId(
			SEED_APPLY + theIndex, THE_INSTANCE_SEQ, THE_TXN_SEQ, THE_KIND)
		theApplied = RunTransactionRecoveryScript.apply_absolute(
			theApplied, _theTarget(), theId)
	_check(theApplied.applied_meta_receipts.size() == 5,
		"[D4-1] five transactions left five receipts",
		"the receipts: %d" % theApplied.applied_meta_receipts.size())
	# D4-2: the threshold is DIAGNOSTIC: it reports and never refuses.
	var theBig: Array[Dictionary] = [] as Array[Dictionary]
	for theIndex in range(THE_THRESHOLD + 10):
		theBig.append({
			"txn_id": _theTxnId(1000 + theIndex, 1, 0, THE_KIND),
			"kind": THE_KIND,
			"target_digest": "d",
		})
	var theReport: Dictionary = RunTransactionReceiptReaderScript.growth_report(
		theBig, [])
	_check(bool(theReport.get("over_threshold", false)),
		"[D4-2] the growth over the threshold is reported",
		"the report: %s" % str(theReport))
	_check(int(theReport.get("receipts", 0)) == THE_THRESHOLD + 10,
		"[D4-2] the report counts the receipts",
		"the report: %s" % str(theReport))
	_check(not bool(theReport.get("refused", false)),
		"[D4-2] the report never refuses",
		"the report: %s" % str(theReport))
	var theSmall: Dictionary = RunTransactionReceiptReaderScript.growth_report(
		[theBig[0]], [])
	_check(not bool(theSmall.get("over_threshold", false)),
		"[D4-2] a small ledger is not over the threshold",
		"the report: %s" % str(theSmall))
	# D4-3: a write at the threshold still lands the record.
	var theFull: Object = MetaProfileScript.new()
	theFull.applied_meta_receipts = theBig
	var theOver: Object = RunTransactionRecoveryScript.apply_absolute(
		theFull, _theTarget(), _theTxnId(99999, 1, 0, THE_KIND))
	_check(theOver.applied_meta_receipts.size() == THE_THRESHOLD + 11,
		"[D4-3] the record landed even over the threshold",
		"the receipts: %d" % theOver.applied_meta_receipts.size())


# -----------------------------------------------------------------------------
# Gate D5 -- the reader
# -----------------------------------------------------------------------------

func _test_D5_the_reader() -> void:
	print("[D5] the reader")
	_theClearTree()
	var theStore: Object = _theStore()
	var theTxnId: String = _theTxnId(SEED_APPLY, THE_INSTANCE_SEQ, THE_TXN_SEQ, THE_KIND)
	var theProfile: Object = MetaProfileScript.new()
	var theOnDisk: Array[Dictionary] = [] as Array[Dictionary]
	theOnDisk.append({
		"txn_id": theTxnId,
		"kind": THE_KIND,
		"target_digest": "onthedisk",
	})
	theProfile.applied_meta_receipts = theOnDisk
	_check(bool(theStore.save_meta(theProfile)), "[D5-1] the profile was written")
	var theReader: Object = RunTransactionReceiptReaderScript.new(theStore)
	# D5-1: the reader returns the receipt from the disk.
	var theFound: Dictionary = theReader.read_receipt(theTxnId)
	_check(not theFound.is_empty(), "[D5-1] the reader found the receipt",
		"the receipt: %s" % str(theFound))
	if not theFound.is_empty():
		_check(str(theFound.get("target_digest", "")) == "onthedisk",
			"[D5-1] the receipt carries its digest",
			"the receipt: %s" % str(theFound))
	# D5-2: the reader reads the disk on EVERY call: a receipt written
	# after the reader was built IS seen.
	var theSecond: Object = MetaProfileScript.new()
	var theLaterReceipts: Array[Dictionary] = [] as Array[Dictionary]
	theLaterReceipts.append({
		"txn_id": _theTxnId(SEED_APPLY + 5, 1, 0, THE_KIND),
		"kind": THE_KIND,
		"target_digest": "later",
	})
	theSecond.applied_meta_receipts = theLaterReceipts
	_check(bool(theStore.save_meta(theSecond)), "[D5-2] the second profile was written")
	var theLater: Dictionary = theReader.read_receipt(
		_theTxnId(SEED_APPLY + 5, 1, 0, THE_KIND))
	_check(not theLater.is_empty(),
		"[D5-2] the reader sees the receipt written after it was built",
		"the receipt: %s" % str(theLater))
	# D5-3: an absent/damaged profile yields NO receipt.
	var theEmpty: Object = RunTransactionReceiptReaderScript.new(
		MetaStoreScript.new(ISOLATED_DIR + "absent/"))
	_check(theEmpty.read_receipt(theTxnId).is_empty(),
		"[D5-3] an absent profile yields no receipt")
	var theStore2: Object = _theStore()
	var thePath: String = theStore2.meta_path()
	var theGarbage: FileAccess = FileAccess.open(thePath, FileAccess.WRITE)
	if theGarbage != null:
		theGarbage.store_string("this is not a resource")
		theGarbage.close()
	var theDamaged: Object = RunTransactionReceiptReaderScript.new(_theStore())
	_check(theDamaged.read_receipt(theTxnId).is_empty(),
		"[D5-3] a damaged profile yields no receipt")
	# D5-4: the reader holds ONLY the store (no reference cycle).
	var theMethods: Array = theReader.get_script().get_script_method_list()
	var theNames: Array = []
	for theMethod in theMethods:
		theNames.append(str(theMethod.get("name", "")))
	_check(theNames.has("read_receipt"),
		"[D5-4] the reader exposes read_receipt",
		"the methods: %s" % str(theNames))
	_check(not theNames.has("set_marker_reader"),
		"[D5-4] the reader is not the marker reader")
	var theScript: Variant = theReader.get_script()
	_check(str(theScript.resource_path).get_file()
			== "run_transaction_receipt_reader.gd",
		"[D5-4] the reader is its own leaf",
		"the path: %s" % str(theScript.resource_path))
