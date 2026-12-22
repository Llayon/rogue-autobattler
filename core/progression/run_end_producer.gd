extends RefCounted
## A0.2.5 (Stage 02.2-A): the PREPARATION of the end-run transaction.
##
## The producer owns the terminal transaction of ONE run. This stage
## implements the PREPARATION ONLY: the rewards are computed on an
## independent copy of the MetaProfile, the unlock is drawn ONCE, the
## absolute target is formed, the transaction id is derived by the
## project contract, and the terminal checkpoint DTO is built through
## the canonical v5 mapper and stamped with the pending transaction.
##
## The invariants it implements:
##
##   - PROD-1: the published MetaProfile is NEVER mutated. The rewards
##     are computed on a COPY of the profile, and the copy shares no
##     mutable array with its source.
##   - PROD-2: every RNG draw the producer makes travels with its
##     consequence. The unlock is drawn ONCE, on the copy, and the
##     terminal checkpoint carries BOTH the chosen unlock (in the
##     target) and the RNG continuation (in the checkpoint).
##   - NO IDLE DRAW: the unlock is drawn ONLY on a victory. A defeat
##     grants no unlock and spends no RNG at all.
##   - NO DRAWN REFUSAL: every DETERMINISTIC precondition is checked
##     BEFORE the unlock is drawn, and a refusal AFTER the draw puts
##     the gameplay RNG back where it was. A rejected preparation
##     leaves the random stream exactly as it found it.
##   - FROZEN OPERATION: once a run end is prepared, its transaction
##     is FIXED. A repeat returns the SAME prepared transaction and
##     draws NOTHING again; a request for ANOTHER run end is refused
##     instead of silently replacing the prepared one.
##   - NO DISK: the preparation writes NOTHING. The durable stages (the
##     terminal checkpoint, the meta commit and the verified cleanup)
##     belong to Stage 02.2-B.
##
## The ownership chain is one-directional and free of cycles:
##
##     RunController -> Producer -> RunEndStorage -> Repository
##                                          -> MarkerReader -> MetaStore
##
## The producer NEVER creates a MarkerReader and NEVER binds one: the
## RunEndStorage owns the repository, the MetaStore and the reader of
## the durable marker, and it binds them together. A producer that
## bound its own reader would read the marker of a DIFFERENT store,
## and the proof it would present would prove nothing.
##
## The producer does NOT own a persistence engine of its own: the
## repository owns the checkpoints and the MetaStore owns the profile.
##
## The producer does NOT reserve a run instance id. The reservation
## belongs to the bootstrap of the transaction: it is committed with
## the meta write, and a reservation that nobody commits is a
## fiction. The producer therefore REQUIRES the run instance id that
## the run already carries, and refuses a malformed one.

const MetaProfileScript = preload("res://core/progression/meta_profile.gd")
const RunCheckpointV5MapperScript = preload(
	"res://core/progression/run_checkpoint_v5_mapper.gd")
const RunTransactionOrderScript = preload("res://core/save/run_transaction_order.gd")
const SaveSchemaV5Script = preload("res://core/save/save_schema_v5.gd")
const RunDomainSemanticValidatorScript = preload(
	"res://core/save/run_domain_semantic_validator.gd")
const BalanceScript = preload("res://core/balance.gd")
const UnlockManagerScript = preload("res://core/progression/unlock_manager.gd")
const RngServiceScript = preload("res://core/utils/rng_service.gd")

## The kind of the transaction.
const THE_KIND: String = SaveSchemaV5Script.TXN_KIND_END_RUN

## The storage of the operation: the repository, the MetaStore and
## reader of the durable marker, bound together by the storage itself.
var _storage: Object = null

## The prepared transaction of the current run end. It is kept, so a
## repeat of the same run end reuses it instead of preparing it anew.
var _prepared: Dictionary = {}

## The key of the preparation the prepared transaction belongs to.
var _prepared_key: String = ""


func _init(p_storage: Object) -> void:
	_storage = p_storage


## The storage of the operation.
func storage() -> Object:
	return _storage


## The prepared transaction (a copy), or an empty dictionary.
##
## The copy is DEEP: a caller that mutates the dictionary it received
## cannot reach the prepared operation through it.
func prepared() -> Dictionary:
	if _prepared.is_empty():
		return {} as Dictionary
	return _prepared.duplicate(true)


## The id of the prepared transaction ("" before the preparation).
func txn_id() -> String:
	return str(_prepared.get("txn_id", ""))


## The run instance the prepared transaction belongs to.
func run_instance_id() -> String:
	return str(_prepared.get("run_instance_id", ""))


## The absolute target of the prepared transaction.
func target() -> Dictionary:
	return (_prepared.get("target", {}) as Dictionary).duplicate(true)


## The units the unlock draw granted.
func granted() -> Array:
	return (_prepared.get("unlocked", []) as Array).duplicate()


## Whether the run ended in a victory.
func won() -> bool:
	return bool(_prepared.get("won", false))


## PREPARES the terminal transaction of one run end.
##
## The rewards are computed on an INDEPENDENT copy of the profile:
## the published profile is never touched, and the copy shares no
## mutable array with it. The unlock is drawn ONCE, here, and only on
## a victory.
##
## The checkpoint pieces are the mapper's EXPLICIT inputs, exactly as
## the RunController publishes them:
##   wire_phase, unit_shop, merchant, map, reward
##
## The result:
##   ok       -- whether the preparation succeeded
##   reason   -- why it did not, when it did not
##   prepared -- the prepared transaction (seed, run_instance_id,
##               txn_id, kind, won, target, dto, unlocked, rng)
##   reused   -- whether the prepared transaction was REUSED
func prepare(p_won: bool, p_profile: Object, p_state: Object,
		p_checkpoint: Dictionary) -> Dictionary:
	if _storage == null:
		return _theRefusal("the producer has no storage")
	if p_profile == null or p_state == null:
		return _theRefusal("the run has no profile")
	# The IDENTITY of the run end. It is checked FIRST and it is
	# checked BEFORE anything is drawn: a malformed identity is a
	# refusal, and a refusal never touches the random stream.
	var theInstance: Dictionary = _theRunInstance(p_state)
	if not bool(theInstance.get("ok", false)):
		return _theRefusal(str(theInstance.get("reason", "")))
	var theInstanceId: String = str(theInstance.get("run_instance_id", ""))
	# The key of the preparation: the IDENTITY of the run end.
	#
	# The PROFILE is deliberately NOT part of it. The rewards of a
	# prepared transaction are FIXED: a profile that moved must not make
	# the producer calculate the SAME transaction again with other
	# rewards, and the frozen operation is what the transaction carries.
	var theKey: String = _thePreparationKey(p_won, p_state)
	if not _prepared.is_empty():
		if theKey == _prepared_key:
			return {"ok": true, "prepared": _prepared.duplicate(true), "reused": true}
		# The producer owns ONE run end: a second one is refused, not
		# allowed to replace the prepared transaction.
		return _theRefusal("the producer already holds the prepared transaction of another run end")
	# The wire phase is a DETERMINISTIC precondition, so it is checked
	# BEFORE the draw: a rejected preparation spends no RNG.
	var thePhase: String = str(
		p_checkpoint.get("wire_phase", SaveSchemaV5Script.PHASE_PREP))
	if not (thePhase in SaveSchemaV5Script.RESUMABLE_PHASES):
		return _theRefusal("the terminal checkpoint needs a resumable wire phase: '%s'"
			% thePhase)
	# The transaction id: it is derived from the DURABLE facts, and it
	# must be NEWER than the durable marker.
	var theTransaction: Dictionary = _theTransactionId(p_profile, theInstanceId)
	if not bool(theTransaction.get("ok", false)):
		return _theRefusal(str(theTransaction.get("reason", "")))
	var theTxnId: String = str(theTransaction.get("txn_id", ""))
	# The RNG position BEFORE the draw: a refusal AFTER the draw must
	# leave the gameplay RNG exactly where it was -- the seed, the
	# machine position AND the draw counter.
	#
	# The RUNTIME snapshot carries all three. The legacy one carries
	# the seed and the position only, and its restore restarts the
	# counter at 0: the gameplay sequence would survive, but the
	# stream would not be the stream that was there before the draw.
	var theRngBefore: Dictionary = RngServiceScript.snapshot_runtime()
	# The COPY of the profile: every reward is computed on it, and the
	# published profile is not touched.
	var theCopy: MetaProfileScript = MetaProfileScript.new()
	_theCopyProfile(p_profile, theCopy)
	# The run is over: there is nothing to continue.
	theCopy.current_run_seed = 0
	# The rewards, on the COPY. The legacy rules, unchanged: the run is
	# always counted, the win only on a victory, the best round never
	# goes back, the souls follow the balance.
	var theGranted: Array = []
	theCopy.total_runs = int(theCopy.total_runs) + 1
	if p_won:
		theCopy.total_wins = int(theCopy.total_wins) + 1
		# The unlock draw: ONCE, on the copy, and ONLY on a victory.
		# The stream advances globally, and the checkpoint that follows
		# carries the position it left.
		for _i in BalanceScript.META_UNLOCKS_PER_WIN:
			var theNewId: StringName = UnlockManagerScript.grant_random_unit(
				theCopy, int(p_state.round_index))
			if theNewId != &"":
				theGranted.append(str(theNewId))
	theCopy.best_round = maxi(int(theCopy.best_round), int(p_state.round_index))
	UnlockManagerScript.award_souls(theCopy, int(p_state.round_index))
	# The ABSOLUTE target: the values the meta profile must reach. The
	# unlock list carries the NEW unlocks only: the recovery applies
	# the target as a UNION over the profile's own list.
	var theTarget: Dictionary = {
		"total_runs": int(theCopy.total_runs),
		"total_wins": int(theCopy.total_wins),
		"best_round": int(theCopy.best_round),
		"soul_currency": int(theCopy.soul_currency),
		"unlocked_units": theGranted.duplicate(),
	}
	# The RNG continuation AFTER the draw: the checkpoint carries the
	# position the draw left behind, so a resumed run continues exactly
	# where this one stopped.
	var theRng: Dictionary = RngServiceScript.snapshot()
	# The terminal checkpoint, through the CANONICAL mapper. The mapper
	# takes run_status and pending_txn from the v4 DTO, and the v4 DTO
	# carries neither: the terminal fields are stamped AFTER it.
	var theDto: Dictionary = RunCheckpointV5MapperScript.to_v5_dto(
		p_state,
		thePhase,
		p_checkpoint.get("unit_shop", {}) as Dictionary,
		p_checkpoint.get("merchant", {}) as Dictionary,
		p_checkpoint.get("map", {}) as Dictionary,
		p_checkpoint.get("reward", {}) as Dictionary,
		theRng)
	if theDto.is_empty():
		return _theRefusalAfterDraw("the terminal checkpoint could not be built", theRngBefore)
	theDto["run_status"] = SaveSchemaV5Script.RUN_STATUS_FINISHED
	theDto["pending_txn"] = {
		"txn_id": theTxnId,
		"kind": THE_KIND,
		"target": theTarget.duplicate(true),
	}
	# The FINAL DTO is checked, not the intent: the mapper is allowed
	# to ignore what it does not know, so the shape and the semantics
	# of the DTO that will land are read back from the DTO itself.
	var theShape: Dictionary = SaveSchemaV5Script.validate_shape(theDto)
	if not bool(theShape.get("success", false)):
		return _theRefusalAfterDraw(
			"the terminal checkpoint failed the shape validation", theRngBefore)
	var theSemantic: Dictionary = RunDomainSemanticValidatorScript.validate(theDto)
	if not bool(theSemantic.get("success", false)):
		return _theRefusalAfterDraw(
			"the terminal checkpoint failed the semantic validation", theRngBefore)
	# The prepared transaction. It is kept: a repeat of the same run end
	# returns it and draws nothing again.
	_prepared = {
		"seed": int(p_state.seed),
		"run_instance_id": theInstanceId,
		"txn_id": theTxnId,
		"kind": THE_KIND,
		"won": bool(p_won),
		"target": theTarget.duplicate(true),
		"dto": theDto.duplicate(true),
		"unlocked": theGranted.duplicate(),
		"rng": theRng.duplicate(true),
	}
	_prepared_key = theKey
	return {"ok": true, "prepared": _prepared.duplicate(true), "reused": false}


## The refusal of a preparation: nothing was prepared, nothing was
## drawn, nothing was written.
func _theRefusal(theReason: String) -> Dictionary:
	return {"ok": false, "reason": theReason}


## The refusal of a preparation that ALREADY drew.
##
## The gameplay RNG is put back where it was before the draw: a
## preparation that was refused must leave the random stream exactly
## as it found it, or the next draw of the game would be shifted by a
## transaction that never happened.
func _theRefusalAfterDraw(theReason: String, theRngBefore: Dictionary) -> Dictionary:
	RngServiceScript.restore_runtime(theRngBefore)
	return _theRefusal(theReason)


## The IDENTITY of the run end.
##
## The run instance id is "<seed>:<instance_seq>", and it is read from
## the live state: the producer does not invent one. A run that has no
## instance id yet, or one that carries a malformed id or the id of
## another seed, is REFUSED: the transaction of such a run could not
## be ordered against the transactions of the other runs.
##
## The live state is only READ here. The producer never writes it.
func _theRunInstance(p_state: Object) -> Dictionary:
	var theResult: Dictionary = {
		"ok": false,
		"reason": "",
		"run_instance_id": "",
		"seed": 0,
		"instance_seq": 0,
	}
	var theInstanceId: String = str(p_state.run_instance_id)
	if theInstanceId == "":
		theResult["reason"] = "the run has no run instance id: the bootstrap reserves it"
		return theResult
	# The ORDER contract parses the numbers of an id: the instance id is
	# checked by the SAME code that orders the transactions.
	var theParsed: Dictionary = RunTransactionOrderScript.parse(
		"%s:0:%s" % [theInstanceId, THE_KIND])
	if not bool(theParsed.get("ok", false)):
		theResult["reason"] = "the run instance id is malformed: '%s'" % theInstanceId
		return theResult
	if int(theParsed.get("seed", -1)) != int(p_state.seed):
		theResult["reason"] = "the run instance id names another seed: '%s'" % theInstanceId
		return theResult
	theResult["ok"] = true
	theResult["run_instance_id"] = theInstanceId
	theResult["seed"] = int(theParsed.get("seed", 0))
	theResult["instance_seq"] = int(theParsed.get("instance_seq", 0))
	return theResult


## The key of a preparation: what makes two preparations the SAME run
## end.
##
## The key carries the IDENTITY of the run end and NOT the profile:
## the rewards of a prepared transaction are fixed, and a profile that
## moved must not make the producer calculate the same transaction
## again with other rewards.
func _thePreparationKey(p_won: bool, p_state: Object) -> String:
	return "%s|%d|%s|%d" % [
		"win" if p_won else "loss",
		int(p_state.seed),
		str(p_state.run_instance_id),
		int(p_state.round_index),
	]


## The transaction id of the end_run of THIS run instance.
##
## The counter is DURABLE. The receipts of the profile name the
## transactions of this instance that were already paid, and the
## durable marker names the last applied transaction. The new id must
## be NEWER than both: an id that is older than the marker is a
## HISTORICAL transaction, and the recovery would hold it instead of
## paying it.
##
## The id is validated by the ORDER contract: a malformed id is not a
## transaction.
func _theTransactionId(p_profile: Object, theInstanceId: String) -> Dictionary:
	var theResult: Dictionary = {"ok": false, "reason": "", "txn_id": ""}
	var theSeq: int = 0
	# The receipts of THIS run instance.
	for theReceipt in p_profile.applied_meta_receipts:
		if not (theReceipt is Dictionary):
			continue
		var theId: String = str((theReceipt as Dictionary).get("txn_id", ""))
		if theId == "":
			continue
		if not RunTransactionOrderScript.belongs_to_run_instance(
				theId, theInstanceId):
			continue
		var theParsed: Dictionary = RunTransactionOrderScript.parse(theId)
		if bool(theParsed.get("ok", false)):
			theSeq = maxi(theSeq, int(theParsed.get("txn_seq", 0)) + 1)
	# The DURABLE MARKER names the last applied transaction. It
	# constrains the counter when it belongs to THIS run instance: the
	# marker took a number of that instance's counter, and the next
	# transaction must take the number after it.
	var theMarkerId: String = str(p_profile.applied_meta_txn_id)
	if theMarkerId != "":
		var theMarker: Dictionary = RunTransactionOrderScript.parse(theMarkerId)
		if not bool(theMarker.get("ok", false)):
			theResult["reason"] = "the durable marker is malformed: '%s'" % theMarkerId
			return theResult
		if RunTransactionOrderScript.belongs_to_run_instance(
				theMarkerId, theInstanceId):
			theSeq = maxi(theSeq, int(theMarker.get("txn_seq", 0)) + 1)
	# The counter must not overflow: a number that does not fit into an
	# int64 is not a number the order can be built on, and a wrapped
	# counter would silently REUSE a number of this instance.
	if theSeq >= int(RunTransactionOrderScript.INT64_LIMIT):
		theResult["reason"] = "the transaction counter of the run instance overflows"
		return theResult
	var theTxnId: String = "%s:%d:%s" % [theInstanceId, theSeq, THE_KIND]
	# The id is validated by the ORDER contract, and it must be
	# strictly NEWER than the marker: an id that is older, equal or in
	# conflict with the marker would be a historical transaction, and
	# the recovery would refuse to pay it.
	var theCheck: Dictionary = RunTransactionOrderScript.parse(theTxnId)
	if not bool(theCheck.get("ok", false)):
		theResult["reason"] = "the transaction id is not well formed: '%s'" % theTxnId
		return theResult
	if not RunTransactionOrderScript.belongs_to_run_instance(
			theTxnId, theInstanceId):
		theResult["reason"] = "the transaction id does not belong to the run instance"
		return theResult
	if theMarkerId != "":
		var theRelation: String = str(RunTransactionOrderScript.compare(
			theTxnId, theMarkerId).get("relation",
				RunTransactionOrderScript.RELATION_INVALID))
		if theRelation != RunTransactionOrderScript.RELATION_NEWER:
			theResult["reason"] = "the transaction id is not newer than the durable marker: '%s'" % theMarkerId
			return theResult
	theResult["ok"] = true
	theResult["txn_id"] = theTxnId
	return theResult


## Copies EVERY field of one profile into another.
##
## The typed arrays are rebuilt BY HAND: `Array.duplicate()` does not
## keep the element type on every Godot build, and a profile whose
## array lost its type would not load back. The field list is
## COMPLETE: a field that is missing here would be dropped from every
## copy, and the copy is what the meta commit writes.
static func _theCopyProfile(theSource: Object, theTarget: Object) -> void:
	if theSource == null or theTarget == null:
		return
	theTarget.version = int(theSource.version)
	var theUnits: Array[StringName] = [] as Array[StringName]
	for theUnit in theSource.unlocked_units:
		theUnits.append(StringName(str(theUnit)))
	theTarget.unlocked_units = theUnits
	var theEnemies: Array[StringName] = [] as Array[StringName]
	for theEnemy in theSource.unlocked_enemies:
		theEnemies.append(StringName(str(theEnemy)))
	theTarget.unlocked_enemies = theEnemies
	theTarget.total_runs = int(theSource.total_runs)
	theTarget.total_wins = int(theSource.total_wins)
	theTarget.best_round = int(theSource.best_round)
	theTarget.total_units_killed = int(theSource.total_units_killed)
	theTarget.soul_currency = int(theSource.soul_currency)
	theTarget.current_run_seed = int(theSource.current_run_seed)
	theTarget.run_instance_seq = int(theSource.run_instance_seq)
	theTarget.applied_meta_txn_id = str(theSource.applied_meta_txn_id)
	theTarget.last_run_instance_id = str(theSource.last_run_instance_id)
	var theReceipts: Array[Dictionary] = [] as Array[Dictionary]
	for theReceipt in theSource.applied_meta_receipts:
		theReceipts.append((theReceipt as Dictionary).duplicate(true))
	theTarget.applied_meta_receipts = theReceipts
	var theCompleted: Array[String] = [] as Array[String]
	for theInstance in theSource.completed_run_instance_ids:
		theCompleted.append(str(theInstance))
	theTarget.completed_run_instance_ids = theCompleted
	theTarget.battle_speed = float(theSource.battle_speed)
	theTarget.show_damage_numbers = bool(theSource.show_damage_numbers)
