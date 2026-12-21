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
##   - EXACTLY-ONCE (preparation side): the preparation is IDEMPOTENT.
##     The prepared transaction is kept, so a repeat of the same run
##     end returns the SAME transaction and draws NOTHING again.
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

## The storage of the operation: the repository, the MetaStore and the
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
	# The COPY of the profile: every reward is computed on it, and the
	# published profile is not touched.
	var theCopy: MetaProfileScript = MetaProfileScript.new()
	_theCopyProfile(p_profile, theCopy)
	# The run is over: there is nothing to continue.
	theCopy.current_run_seed = 0
	# The instance id. A run that never reserved one reserves it NOW,
	# in memory: the counter is committed with the meta write.
	var theInstanceId: String = str(p_state.run_instance_id)
	if theInstanceId == "":
		theCopy.run_instance_seq = int(theCopy.run_instance_seq) + 1
		theInstanceId = "%d:%d" % [int(p_state.seed), int(theCopy.run_instance_seq)]
		p_state.run_instance_id = theInstanceId
	# The key of the preparation: the same run end must find the same
	# prepared transaction and must not draw again.
	var theKey: String = _thePreparationKey(p_won, p_profile, p_state)
	if not _prepared.is_empty() and theKey == _prepared_key:
		return {"ok": true, "prepared": _prepared.duplicate(true), "reused": true}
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
	# The transaction id: "<seed>:<instance_seq>:<txn_seq>:<kind>".
	var theTxnId: String = "%s:%d:%s" % [theInstanceId,
		_theNextTxnSeq(p_profile, theInstanceId), THE_KIND]
	# The RNG continuation AFTER the draw: the checkpoint carries the
	# position the draw left behind, so a resumed run continues exactly
	# where this one stopped.
	var theRng: Dictionary = RngServiceScript.snapshot()
	# The terminal checkpoint, through the CANONICAL mapper. The mapper
	# takes run_status and pending_txn from the v4 DTO, and the v4 DTO
	# carries neither: the terminal fields are stamped AFTER it.
	var thePhase: String = str(
		p_checkpoint.get("wire_phase", SaveSchemaV5Script.PHASE_PREP))
	if not (thePhase in SaveSchemaV5Script.RESUMABLE_PHASES):
		return _theRefusal("the terminal checkpoint needs a resumable wire phase: '%s'"
			% thePhase)
	var theDto: Dictionary = RunCheckpointV5MapperScript.to_v5_dto(
		p_state,
		thePhase,
		p_checkpoint.get("unit_shop", {}) as Dictionary,
		p_checkpoint.get("merchant", {}) as Dictionary,
		p_checkpoint.get("map", {}) as Dictionary,
		p_checkpoint.get("reward", {}) as Dictionary,
		theRng)
	if theDto.is_empty():
		return _theRefusal("the terminal checkpoint could not be built")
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
		return _theRefusal("the terminal checkpoint failed the shape validation")
	var theSemantic: Dictionary = RunDomainSemanticValidatorScript.validate(theDto)
	if not bool(theSemantic.get("success", false)):
		return _theRefusal("the terminal checkpoint failed the semantic validation")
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


## The key of a preparation: what makes two preparations the SAME run
## end. The profile is part of it, because the rewards are computed
## from it: a profile that moved asks for a new preparation.
func _thePreparationKey(p_won: bool, p_profile: Object, p_state: Object) -> String:
	return "%s|%d|%s|%d|%s" % [
		"win" if p_won else "loss",
		int(p_state.seed),
		str(p_state.run_instance_id),
		int(p_state.round_index),
		_theProfileStamp(p_profile),
	]


## The fields of a profile that the rewards are computed from.
func _theProfileStamp(p_profile: Object) -> String:
	if p_profile == null:
		return ""
	var theUnits: Array = []
	for theUnit in p_profile.unlocked_units:
		theUnits.append(str(theUnit))
	return JSON.stringify({
		"total_runs": int(p_profile.total_runs),
		"total_wins": int(p_profile.total_wins),
		"best_round": int(p_profile.best_round),
		"soul_currency": int(p_profile.soul_currency),
		"run_instance_seq": int(p_profile.run_instance_seq),
		"unlocked_units": theUnits,
	})


## The transaction counter INSIDE the run instance.
##
## The counter is the durable one: the receipts of the profile name the
## transactions of this instance that were already paid. The end_run is
## the transaction that follows them, so a constant ONE would break the
## order of the transactions of the same instance.
func _theNextTxnSeq(p_profile: Object, theInstanceId: String) -> int:
	var theSeq: int = 0
	if p_profile == null:
		return theSeq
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
	return theSeq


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
