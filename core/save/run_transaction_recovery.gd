extends RefCounted
## A0.2.4: the RECOVERY of an unfinished meta transaction.
##
## The component is the only place where the meta rewards of an
## unfinished transaction are applied. The pipeline is:
##
##     DISCOVER -> VALIDATE -> CHECK MARKER -> APPLY ABSOLUTE TARGET
##              -> DURABLE META COMMIT -> VERIFIED CLEANUP
##
## The invariants:
##
##   - EXACTLY-ONCE: the durable marker `applied_meta_txn_id` names
##     the transaction whose meta part the profile already carries. A
##     transaction whose id equals the marker is NOT applied again.
##   - DURABLE BEFORE CLEANUP: the pending checkpoint is cleaned only
##     after the meta write is committed and verified.
##   - NO RNG: the recovery never draws. It uses the target that the
##     transaction already fixed on the disk.
##   - NO BYPASS: the cleanup is possible only with a verified durable
##     marker. There is no caller-controlled flag.
##   - NO LOSS: a failure keeps the pending checkpoint, leaves the
##     caller's profile untouched, and stays retryable.
##   - NO FOREIGN SLOT: only the slot that carries the verified
##     transaction is touched.
##
## The component owns NO persistence of its own: it drives the
## MetaStore (the meta part) and the RunSaveRepository (the checkpoint
## part). There is no second persistence engine.
##
## The A0.2.4 / A0.2.5 contract: the phantom sweep of the plan (the
## removal of a slot whose run was finished but whose deletion was
## interrupted) needs `MetaProfile.last_run_instance_id`, which is
## A0.2.5. A0.2.4 therefore NEVER removes a slot that does not carry
## the transaction it has just verified -- a phantom can neither be
## created nor removed by this component.

const SaveSchemaV5Script = preload("res://core/save/save_schema_v5.gd")
const RunTransactionOrderScript = preload("res://core/save/run_transaction_order.gd")
const MetaProfileScript = preload("res://core/progression/meta_profile.gd")
const RunTransactionReceiptReaderScript = preload(
	"res://core/save/run_transaction_receipt_reader.gd")
const RunTransactionMarkerReaderScript = preload(
	"res://core/save/run_transaction_marker_reader.gd")

## The states of a recovery. They are EXCLUSIVE: every recovery ends
## in exactly one of them.
##
##   no_pending        -- there is nothing to settle
##   applied           -- the target was applied and committed here
##   already_applied   -- the marker said the rewards are already there
##   cleanup_completed -- the pending checkpoint is gone
##   cleanup_pending   -- the rewards are committed, the cleanup is not
##   corrupt_checkpoint-- a slot could not be read: the state is unknown
##   meta_unreadable   -- the meta profile is damaged and NOT replaced
##   meta_write_failed -- the meta write failed: the slot is untouched
##   conflicting_pending-- several different transactions are pending
##   invalid_target    -- the pending transaction is not usable
##   historical_pending-- the pending is OLDER than the durable marker:
##                         it was applied before the marker advanced,
##                         so it is NOT applied again and the evidence
##                         stays on the disk
##   marker_unusable   -- the durable marker and the transaction cannot
##                         be ordered: the recovery refuses
##   marker_changed    -- the durable marker changed under the recovery:
##                         nothing was written
const STATE_NO_PENDING: String = "no_pending"
const STATE_APPLIED: String = "applied"
const STATE_ALREADY_APPLIED: String = "already_applied"
const STATE_CLEANUP_COMPLETED: String = "cleanup_completed"
const STATE_CLEANUP_PENDING: String = "cleanup_pending"
const STATE_CORRUPT_CHECKPOINT: String = "corrupt_checkpoint"
const STATE_META_UNREADABLE: String = "meta_unreadable"
const STATE_META_WRITE_FAILED: String = "meta_write_failed"
const STATE_CONFLICTING_PENDING: String = "conflicting_pending"
const STATE_INVALID_TARGET: String = "invalid_target"
const STATE_HISTORICAL_PENDING: String = "historical_pending"
const STATE_MARKER_UNUSABLE: String = "marker_unusable"
const STATE_MARKER_CHANGED: String = "marker_changed"
const STATE_UNCONFIRMED_TERMINAL: String = "unconfirmed_terminal"
const STATE_RECEIPT_CONFLICT: String = "receipt_conflict"
##   unconfirmed_terminal-- an end-run transaction whose checkpoint does
##                         NOT confirm the terminal state: the run may
##                         still be running, so the completion proof may
##                         not be created and the transaction may not be
##                         applied. The evidence stays on the disk
##   receipt_conflict   -- the durable receipt of the transaction does
##                         not agree with the pending one: the payment
##                         is already proven (or the target was
##                         substituted), so nothing is applied and
##                         nothing is destroyed
##   already_completed  -- the run instance of the transaction ALREADY
##                         completed: a second terminal transaction
##                         under a newer id would pay it twice
##   missing_completion -- an end-run cleanup without the durable proof
##                         that the run completed: the payment receipt
##                         is NOT a completion proof, and a pending
##                         checkpoint may not supply one
##   kind_status_conflict -- the kind of the transaction contradicts
##                         the status of the checkpoint: a finished run
##                         does not carry a treasure, and an active run
##                         does not carry an end-run
const STATE_ALREADY_COMPLETED: String = "already_completed"
const STATE_MISSING_COMPLETION: String = "missing_completion"
const STATE_KIND_STATUS_CONFLICT: String = "kind_status_conflict"
const STATE_NOT_CONFIGURED: String = "not_configured"

## The states in which the transaction is SETTLED: the rewards are
## committed and the checkpoint no longer owes anything.
const SETTLED_STATES: Array[String] = [
	STATE_NO_PENDING,
	STATE_APPLIED,
	STATE_ALREADY_APPLIED,
	STATE_CLEANUP_COMPLETED,
]

## The target fields that hold an ABSOLUTE value.
const TARGET_NUMERIC_FIELDS: Array[String] = [
	"total_runs",
	"total_wins",
	"best_round",
	"soul_currency",
]

## The repository owns the checkpoints, the store owns the profile.
## The component needs both: the checkpoint carries the transaction,
## the profile carries the marker.
##
## The ownership is ONE-DIRECTIONAL:
##
##     Recovery -> Repository -> MarkerReader -> MetaStore
##
## The component holds the repository, the repository holds the reader,
## and the reader holds the store. NO link points back, so there is no
## reference cycle: a cycle of RefCounted objects is never collected,
## and Godot reports it as "resources still in use" at exit.
##
## The component is NOT the reader itself. A reader that held the
## component would have to be held weakly by the repository, and then
## the proof of the cleanup would disappear with the component that
## happened to install it -- the repository would refuse every cleanup
## it does not own, and the refusal would look like a corrupted
## profile. The reader is a separate LEAF over the store.
var _repository: RefCounted = null
var _meta_store: Object = null
var _marker_reader: Object = null
## A0.2.5: the reader of the DURABLE receipts and of the completion
## ledger. It is a LEAF over the store, exactly like the marker reader:
## it holds the store and nothing else, so it can never close a
## reference cycle.
var _receipt_reader: Object = null


func _init(p_repository: RefCounted, p_meta_store: Object) -> void:
	_repository = p_repository
	_meta_store = p_meta_store
	# The reader of the DURABLE marker: a leaf over the store.
	_marker_reader = RunTransactionMarkerReaderScript.new(p_meta_store)
	_receipt_reader = RunTransactionReceiptReaderScript.new(p_meta_store)
	if _repository != null and _repository.has_method("set_marker_reader"):
		# The repository must be able to read the DURABLE marker by
		# itself: the cleanup is only allowed with a marker the
		# repository verified on the disk, never with a marker the
		# caller hands in.
		_repository.set_marker_reader(_marker_reader)


## The DURABLE marker, read from the disk.
##
## The answer comes from the reader, which reads the store at every
## call: a marker that was written after the check cannot be ignored.
## A damaged or missing profile yields NO marker: a proof that cannot
## be read is not a proof.
func read_applied_txn_id() -> String:
	if _marker_reader == null:
		return ""
	return str(_marker_reader.read_applied_txn_id())


## Runs the whole pipeline.
##
## The result:
##
##   state            -- one of the STATE_* constants
##   ok              -- the transaction is settled (no state is owed)
##   rewards_applied -- the rewards were applied by THIS recovery
##   already_applied -- the marker said the rewards were already there
##   cleanup_completed -- the pending checkpoint is gone
##   cleanup_pending -- the rewards are committed, the cleanup is not
##   txn_id          -- the transaction that was handled
##   kind            -- the kind of that transaction
##   seed            -- the slot that carried it
##   run_instance_id -- the run instance that owned it
##   unsafe_seeds    -- the slots that must NOT be continued
##   reason          -- why the recovery stopped, when it did
##   profile         -- the profile after the recovery (null on failure)
func recover() -> Dictionary:
	var theResult: Dictionary = _theEmptyResult()
	if _repository == null or _meta_store == null:
		theResult["state"] = STATE_NOT_CONFIGURED
		theResult["reason"] = "the recovery has no storage"
		return theResult
	# 1. the profile. A damaged profile is NOT a default one: the
	# recovery must not create a profile over the data on the disk.
	var theProfile: Variant = _meta_store.load_meta()
	# A0.2.5 (review C/D): whether the profile FILE was on the disk.
	# The store tells a profile that NEVER existed from one that was
	# DELETED, and the recovery needs the difference: a profile that
	# vanishes under the recovery is not a fresh start.
	var theProfileExisted: Variant = null
	if _meta_store != null and _meta_store.has_method("profile_existed"):
		theProfileExisted = bool(_meta_store.profile_existed())
	if theProfile == null or not (theProfile is MetaProfileScript):
		theResult["state"] = STATE_META_UNREADABLE
		theResult["reason"] = "the meta profile could not be loaded"
		return theResult
	# 2. the discovery: the unfinished transactions of every slot. The
	# scan is READ-ONLY: it never recovers and never repairs.
	var thePendings: Array = _thePendingTransactions()
	var theDistinct: Array = []
	var theUnknown: Array = []
	var theOwners: Dictionary = {}
	for theEntry in thePendings:
		if not bool(theEntry.get("pending", false)):
			continue
		if bool(theEntry.get("unreadable", false)):
			if bool(theEntry.get("checkpoint_like", true)):
				# A checkpoint that could NOT be read: its transaction is
				# unknown, and unknown is not "no transaction".
				theUnknown.append(int(theEntry.get("seed", 0)))
			continue
		var theTxnId: String = str(theEntry.get("txn_id", ""))
		if theTxnId == "":
			theUnknown.append(int(theEntry.get("seed", 0)))
			continue
		if not theDistinct.has(theTxnId):
			theDistinct.append(theTxnId)
		# A0.2.4: the id of a transaction is "<seed>:<instance_seq>:<
		# txn_seq>:<kind>", so the SEED is part of it. The SAME id in two
		# slots is therefore impossible for two different runs, and a
		# slot that carries it is a slot whose state cannot be trusted:
		# settling one of them would clear the evidence of the other.
		var theSlotsOf: Array = theOwners.get(theTxnId, [])
		theSlotsOf.append(int(theEntry.get("seed", 0)))
		theOwners[theTxnId] = theSlotsOf
	# The slots whose state is UNKNOWN. Their evidence is PRESERVED:
	# they are not touched, and they are not offered for a
	# continuation. They do NOT block a VALID pending: the canonical
	# algorithm says "an invalid slot: continue, do not touch it", and
	# the exactly-once marker keeps the two transactions apart even if
	# the unreadable slot turns out to hold the same one.
	for theSeed in theUnknown:
		theResult["unsafe_seeds"].append(int(theSeed))
	if theDistinct.is_empty():
		if not theUnknown.is_empty():
			# Nothing could be settled: the state of a slot is unknown.
			theResult["state"] = STATE_CORRUPT_CHECKPOINT
			theResult["reason"] = "a checkpoint could not be read: its transaction is unknown"
			return theResult
		theResult["state"] = STATE_NO_PENDING
		theResult["ok"] = true
		return theResult
	if theDistinct.size() > 1:
		# INV-REC-6: at most ONE transaction may be unfinished. The
		# marker holds one id, so two transactions would overwrite each
		# other's protection. The recovery refuses and keeps the
		# evidence of BOTH.
		theResult["state"] = STATE_CONFLICTING_PENDING
		theResult["reason"] = "several different transactions are pending: %s" % str(theDistinct)
		for theEntry in thePendings:
			theResult["unsafe_seeds"].append(int(theEntry.get("seed", 0)))
		return theResult
	for theTxnId in theDistinct:
		var theOwnersOf: Array = theOwners.get(theTxnId, [])
		if theOwnersOf.size() > 1:
			# ONE id in TWO slots: the same transaction cannot belong to
			# two runs, so one of the slots is in a state the recovery
			# cannot reason about. Settling one of them would clear the
			# evidence of the other.
			theResult["state"] = STATE_CONFLICTING_PENDING
			theResult["reason"] = "the transaction %s is in several slots: %s" % [
				theTxnId, str(theOwnersOf)]
			for theOwner in theOwnersOf:
				theResult["unsafe_seeds"].append(int(theOwner))
			return theResult
	# 3. the transaction to settle.
	var theTxnId: String = str(theDistinct[0])
	var theSeed: int = 0
	var theFound: Dictionary = {}
	for theEntry in thePendings:
		if str(theEntry.get("txn_id", "")) == theTxnId:
			theSeed = int(theEntry.get("seed", 0))
			theFound = theEntry
			break
	if theSeed == 0:
		theResult["state"] = STATE_INVALID_TARGET
		theResult["reason"] = "the pending transaction has no slot"
		return theResult
	# 4. the authoritative state of that slot. The DTO is the NORMALISED
	# one: the numbers of the target are exact integers, not floats.
	var theState: Dictionary = _theSlotState(theSeed)
	if not bool(theState.get("ok", false)):
		theResult["state"] = STATE_CORRUPT_CHECKPOINT
		theResult["reason"] = "the slot of the transaction could not be read"
		theResult["unsafe_seeds"].append(theSeed)
		return theResult
	var theDto: Dictionary = theState.get("dto", {})
	var thePending: Dictionary = theDto.get("pending_txn", {})
	if thePending.is_empty():
		theResult["state"] = STATE_INVALID_TARGET
		theResult["reason"] = "the slot carries no transaction"
		theResult["unsafe_seeds"].append(theSeed)
		return theResult
	var theRunInstanceId: String = str(theDto.get("run_instance_id", ""))
	if theRunInstanceId == "":
		theResult["state"] = STATE_INVALID_TARGET
		theResult["reason"] = "the slot has no run instance id"
		theResult["unsafe_seeds"].append(theSeed)
		return theResult
	# The transaction must BELONG to this run instance: the id of a
	# transaction is "<run_instance_id>:<txn_seq>:<kind>".
	if not theTxnId.begins_with(theRunInstanceId + ":"):
		theResult["state"] = STATE_INVALID_TARGET
		theResult["reason"] = "the transaction does not belong to the run instance"
		theResult["unsafe_seeds"].append(theSeed)
		return theResult
	var theKind: String = str(thePending.get("kind", ""))
	if not (theKind in SaveSchemaV5Script.TXN_KINDS):
		theResult["state"] = STATE_INVALID_TARGET
		theResult["reason"] = "the transaction declares an unknown kind"
		theResult["unsafe_seeds"].append(theSeed)
		return theResult
	# A0.2.4: the id must be STRICTLY well formed, and it must name
	# THIS run instance -- the seed and the instance of the id must be
	# the seed and the instance of the run. A malformed id is not a
	# transaction, a transaction of another run is not this one, and an
	# id whose kind differs from the declared one is a contradiction.
	# The ORDER of the transactions needs these numbers, so a broken id
	# is refused BEFORE anything is read as an order.
	var theParsedId: Dictionary = RunTransactionOrderScript.parse(theTxnId)
	if not bool(theParsedId.get("ok", false)):
		theResult["state"] = STATE_INVALID_TARGET
		theResult["reason"] = "the transaction id is malformed: %s" % str(theParsedId.get("reason", ""))
		theResult["unsafe_seeds"].append(theSeed)
		return theResult
	# The IDs can agree with each other while naming a different save slot.
	if int(theParsedId.seed) != theSeed or int(theDto.get("seed", 0)) != theSeed \
			or str(thePending.get("txn_id", "")) != theTxnId:
		theResult["state"] = STATE_INVALID_TARGET
		theResult["reason"] = "the checkpoint and transaction do not identify the same slot"
		theResult["unsafe_seeds"].append(theSeed)
		return theResult
	if not RunTransactionOrderScript.belongs_to_run_instance(
			theTxnId, theRunInstanceId):
		theResult["state"] = STATE_INVALID_TARGET
		theResult["reason"] = "the transaction id names another run instance"
		theResult["unsafe_seeds"].append(theSeed)
		return theResult
	if str(theParsedId.get("kind", "")) != theKind:
		theResult["state"] = STATE_INVALID_TARGET
		theResult["reason"] = "the transaction id names another kind"
		theResult["unsafe_seeds"].append(theSeed)
		return theResult
	var theTargetCheck: Dictionary = _theTargetIsValid(thePending.get("target", null))
	if not bool(theTargetCheck.get("ok", false)):
		theResult["state"] = STATE_INVALID_TARGET
		theResult["reason"] = str(theTargetCheck.get("reason", ""))
		theResult["unsafe_seeds"].append(theSeed)
		return theResult
	var theTarget: Dictionary = theTargetCheck.get("target", {})
	theResult["txn_id"] = theTxnId
	theResult["kind"] = theKind
	theResult["seed"] = theSeed
	theResult["run_instance_id"] = theRunInstanceId
	# 5. A0.2.5 (review R04): the CONSISTENCY of the kind and the
	# status.
	#
	# A finished run does not carry a TREASURE transaction: a treasure
	# is claimed DURING a run, and a checkpoint that says the run is
	# over cannot owe one. An active run does not carry an END-RUN
	# transaction: the run has not finished, so the terminal claim is
	# not believable.
	#
	# The check is HERE and not inside a branch below, because the
	# EQUAL branch must not bypass it: the equal branch cleans the slot
	# up, and a cleanup on a contradictory checkpoint destroys the
	# evidence of a contradiction.
	var theRunStatus: String = str(theDto.get("run_status", ""))
	if theKind == SaveSchemaV5Script.TXN_KIND_END_RUN \
			and theRunStatus != SaveSchemaV5Script.RUN_STATUS_FINISHED:
		theResult["state"] = STATE_UNCONFIRMED_TERMINAL
		theResult["reason"] = "the end-run transaction is not confirmed by a terminal checkpoint"
		theResult["unsafe_seeds"].append(theSeed)
		return theResult
	if theKind == SaveSchemaV5Script.TXN_KIND_TREASURE \
			and theRunStatus == SaveSchemaV5Script.RUN_STATUS_FINISHED:
		theResult["state"] = STATE_KIND_STATUS_CONFLICT
		theResult["reason"] = "a finished checkpoint cannot carry a treasure transaction"
		theResult["unsafe_seeds"].append(theSeed)
		return theResult
	# 6. the DURABLE marker and the ORDER of the transactions.
	#
	# The marker is the WATERMARK of the applied transactions: it names
	# the last transaction whose meta part the profile carries. The
	# transactions are ORDERED by the NUMERIC pair (instance_seq,
	# txn_seq) -- never by the order of the strings, and never by the
	# seed: the seed says WHICH run, the pair says WHEN.
	#
	#   equal    -- the marker names THIS transaction: the rewards are
	#               already there (the crash window W3).
	#   older    -- the pending is HISTORICAL: the watermark advanced
	#               PAST it. Its rewards are in the profile already,
	#               so applying it again would pay them TWICE.
	#   newer    -- the pending is the next one: it was never applied.
	#   conflict -- the same order, two different ids: the order cannot
	#               say which came first, and the ids cannot both be
	#               right.
	#   invalid  -- the marker is not an id at all: a proof that cannot
	#               be read is not a proof.
	#
	# WHY "older => already applied" IS SAFE (the proof the fix rests
	# on):
	#
	#   P1. The marker advances only by APPLYING a transaction: it is
	#       written in the SAME atomic write as the rewards.
	#   P2. The pending of a slot becomes INVISIBLE to the guard
	#       (INV-PEND-2) only through its OWN cleanup, and the cleanup
	#       happens only after the meta write was committed.
	#   P3. The guard blocks the creation of any NEWER transaction
	#       while a pending exists, so a NEWER marker cannot appear
	#       while an OLDER transaction is still unpaid -- EXCEPT through
	#       the defect this fix closes, where the pending hid in a
	#       previous generation and the scanner did not see it.
	#
	#   => a marker NEWER than the pending means the pending was
	#      applied before the marker advanced past it. Its rewards are
	#      in the profile, and applying the target again would pay them
	#      a second time.
	#
	# The EMPTY marker is a contract of its own: nothing is known to be
	# applied, so the pending is NOT proven paid and the W2 contract
	# applies it. A transaction is never classified as paid without a
	# proof that says so.
	var theMarkerId: String = str(theProfile.applied_meta_txn_id)
	var theOrder: String = ""
	var theOrderReason: String = ""
	if theMarkerId == "":
		theOrder = "empty"
	else:
		var theCompared: Dictionary = RunTransactionOrderScript.compare(
			theTxnId, theMarkerId)
		theOrder = str(theCompared.get("relation",
			RunTransactionOrderScript.RELATION_INVALID))
		theOrderReason = str(theCompared.get("reason", ""))
	if theOrder == RunTransactionOrderScript.RELATION_OLDER:
		# HISTORICAL: the rewards are already in the profile. The
		# target is NOT applied, the currency is NOT raised, the
		# unlocks are NOT touched, the marker is NOT rolled back and
		# the RNG is NOT drawn. The evidence stays on the disk: a
		# historical transaction is cleaned only with a durable proof,
		# and the numeric order alone is not that proof.
		theResult["state"] = STATE_HISTORICAL_PENDING
		theResult["reason"] = "the pending transaction is older than the durable marker: it was applied before the marker advanced"
		theResult["unsafe_seeds"].append(theSeed)
		return theResult
	if theOrder == RunTransactionOrderScript.RELATION_CONFLICT \
			or theOrder == RunTransactionOrderScript.RELATION_INVALID:
		# The marker and the transaction cannot be ordered: the
		# recovery refuses. Nothing is paid and nothing is destroyed.
		theResult["state"] = STATE_MARKER_UNUSABLE
		theResult["reason"] = "the durable marker and the transaction cannot be ordered: %s" % theOrderReason
		theResult["unsafe_seeds"].append(theSeed)
		return theResult
	# 7. A0.2.5 (review C/D): the DURABLE FACTS of the profile, read
	# ONCE and from ONE generation of it.
	#
	# The marker, the payment receipt and the completion ledger are
	# facts of the SAME profile. Three separate reads observe three
	# different generations, and a decision made of three generations
	# decides about none of them.
	#
	# The read happens at the LAST moment before the commit: a fact
	# that was written after the read cannot be ignored.
	var theFacts: Dictionary = {}
	if _receipt_reader != null:
		theFacts = _receipt_reader.read_facts(theTxnId, theRunInstanceId)
	# The read FAILED: the durable facts could not be established. A
	# read failure is NOT the absence of a proof -- an unreadable
	# profile must not be treated as a profile without receipts, and the
	# profile that could not be read must not be overwritten.
	if not bool(theFacts.get("readable", false)):
		theResult["state"] = STATE_META_UNREADABLE
		theResult["reason"] = "the durable profile could not be read"
		theResult["unsafe_seeds"].append(theSeed)
		return theResult
	# The profile VANISHED: it was there when the recovery started and
	# it is gone now. The decision was made on a profile that does not
	# exist any more, and writing a new one would resurrect a deleted
	# profile with the rewards on it.
	var theExistedNow: Variant = theFacts.get("existed", null)
	if (theProfileExisted is bool) and (theExistedNow is bool) \
			and bool(theProfileExisted) and not bool(theExistedNow):
		theResult["state"] = STATE_META_UNREADABLE
		theResult["reason"] = "the durable profile disappeared during the recovery"
		theResult["unsafe_seeds"].append(theSeed)
		return theResult
	# The MARKER must not have moved: the order of the transactions was
	# decided on the marker of the profile that was read at the start.
	# A marker that names another transaction now means that another
	# writer settled something else, and the write would roll the
	# profile back.
	var theDurableMarker: String = str(theFacts.get("marker", ""))
	if theDurableMarker != theMarkerId:
		theResult["state"] = STATE_MARKER_CHANGED
		theResult["reason"] = "the durable marker changed during the recovery"
		theResult["unsafe_seeds"].append(theSeed)
		return theResult
	if theFacts.get("receipt_conflict", false):
		theResult["state"] = STATE_RECEIPT_CONFLICT
		theResult["reason"] = "the durable receipts for this transaction disagree"
		theResult["unsafe_seeds"].append(theSeed)
		return theResult
	# 6. the equal and the newer execution.
	if theOrder == RunTransactionOrderScript.RELATION_EQUAL:
		# The rewards are already there (the crash window W3): the
		# recovery applies nothing and only cleans up.
		#
		# A0.2.5 (review R02): the DURABLE RECEIPT is read BEFORE the
		# cleanup is authorized. The marker names the transaction, and
		# the receipt names WHAT was paid: the exact transaction, its
		# kind and the canonical digest of its target. A receipt that
		# disagrees with the pending is a CONTRADICTION: one
		# transaction cannot have carried two targets, so the pending
		# is not the transaction the marker names. A contradiction
		# NEVER authorizes a cleanup: the checkpoint evidence and the
		# profile bytes stay exactly as they are.
		var theEqualReceipt: Dictionary = theFacts.get("receipt", {})
		# A completed run does not identify the paid target. Legacy treasure
		# checkpoints may still have only a marker.
		if theKind == SaveSchemaV5Script.TXN_KIND_END_RUN and theEqualReceipt.is_empty():
			theResult["state"] = STATE_RECEIPT_CONFLICT
			theResult["reason"] = "the terminal marker has no matching payment receipt"
			theResult["unsafe_seeds"].append(theSeed)
			return theResult
		if not theEqualReceipt.is_empty():
			var theEqualDigest: String = RunTransactionReceiptReaderScript.target_digest(
				theTarget)
			if str(theEqualReceipt.get("kind", "")) != theKind:
				theResult["state"] = STATE_RECEIPT_CONFLICT
				theResult["reason"] = "the durable receipt of the transaction carries another kind"
				theResult["unsafe_seeds"].append(theSeed)
				return theResult
			if str(theEqualReceipt.get("target_digest", "")) != theEqualDigest:
				theResult["state"] = STATE_RECEIPT_CONFLICT
				theResult["reason"] = "the durable receipt of the transaction carries another digest"
				theResult["unsafe_seeds"].append(theSeed)
				return theResult
		# A0.2.5 (review R03): an END-RUN cleanup needs the durable
		# proof that the run COMPLETED.
		#
		# The payment receipt and the completion proof are INDEPENDENT:
		# a receipt says the transaction was PAID, the ledger says the
		# run FINISHED. The receipt of an end-run therefore does NOT
		# prove that the run finished, and the pending checkpoint may
		# NOT supply the missing proof: in this branch the checkpoint
		# is the very thing under suspicion.
		#
		# A terminal cleanup without the durable proof is REFUSED
		# through a controlled state: the evidence stays on the disk
		# and the slot is not continued.
		if theKind == SaveSchemaV5Script.TXN_KIND_END_RUN \
				and not bool(theFacts.get("completed", false)):
			theResult["state"] = STATE_MISSING_COMPLETION
			theResult["reason"] = "the end-run cleanup has no durable proof that the run completed"
			theResult["unsafe_seeds"].append(theSeed)
			return theResult
		theResult["already_applied"] = true
	else:
		# A0.2.5 (review R01): a run instance that ALREADY completed
		# must not receive a SECOND terminal payout under a newer
		# transaction id.
		#
		# The order of the transactions alone cannot say it: a newer id
		# is a NEWER TRANSACTION, and a run that already reached its
		# terminal checkpoint cannot reach it twice. The DURABLE
		# COMPLETION LEDGER says it, and it is read from the disk.
		#
		# The refusal is total: nothing is applied, no proof is
		# created, the checkpoint evidence stays on the disk, and the
		# profile bytes stay exactly as they are.
		if theKind == SaveSchemaV5Script.TXN_KIND_END_RUN \
				and bool(theFacts.get("completed", false)):
			theResult["state"] = STATE_ALREADY_COMPLETED
			theResult["reason"] = "the run instance already completed: the transaction is not applied again"
			theResult["unsafe_seeds"].append(theSeed)
			return theResult
		# 7. the PURE application of the absolute target. The caller's
		# profile is NOT modified: a new profile is built, so a failed
		# write leaves the in-memory profile untouched.
		#
		# The applied profile carries the PAYMENT PROOF of the
		# transaction: its receipt, with the digest of the exact target
		# that was applied.
		# A0.2.5 (review C/D): the base is the profile that was JUST
		# read. The write must never carry an OLD copy of the profile
		# over a newer one: everything the newer copy carries -- the
		# receipts, the ledger, the currency -- would be rolled back.
		var theFreshProfile: MetaProfileScript = theFacts.get("profile", null) as MetaProfileScript
		var theApplied: MetaProfileScript = apply_absolute(
			theFreshProfile, theTarget, theTxnId)
		# 8. A0.2.5: the COMPLETION PROOF. It is a SEPARATE fact from the
		# payment proof, and it is created only from a checkpoint that
		# CONFIRMS the terminal state. It joins the SAME write: a
		# completion proof without the reward it belongs to would be a
		# proof of nothing.
		if theKind == SaveSchemaV5Script.TXN_KIND_END_RUN:
			var theProof: Dictionary = apply_completion_proof(
				theApplied, theRunInstanceId, theRunStatus)
			if not bool(theProof.get("ok", false)):
				theResult["state"] = STATE_UNCONFIRMED_TERMINAL
				theResult["reason"] = str(theProof.get("reason", ""))
				theResult["unsafe_seeds"].append(theSeed)
				return theResult
			theApplied = theProof.get("profile")
		# A0.2.5 (review R05): the pointer to the ACTIVE run.
		#
		# The transaction that is settled here is a TERMINAL one: the
		# run is over, so the pointer that names it must not survive
		# the settlement. The pointer is cleared in the SAME atomic
		# commit as the rewards -- a profile that still names the
		# finished run would offer it for a continuation.
		#
		# The pointer of ANOTHER run is NOT cleared: the pointer names
		# a seed, and a different seed is a different run whose
		# pointer must survive this settlement untouched.
		if theKind == SaveSchemaV5Script.TXN_KIND_END_RUN \
				and int(theApplied.current_run_seed) == int(theParsedId.get("seed", -1)):
			theApplied.current_run_seed = 0
		# 9. A0.2.5: the DURABLE RECEIPTS of this transaction, read at
		# the LAST moment.
		#
		# A receipt with ANOTHER digest is a CONTRADICTION: one
		# transaction cannot have carried two targets, so the profile on
		# the disk and the pending disagree about what was paid. The
		# recovery refuses and the receipt is NOT overwritten.
		#
		# A receipt with the SAME digest proves that the payment was
		# already made: the rewards must NOT be applied a second time.
		var theDurableReceipt: Dictionary = theFacts.get("receipt", {})
		if not theDurableReceipt.is_empty():
			var theDigest: String = RunTransactionReceiptReaderScript.target_digest(theTarget)
			if str(theDurableReceipt.get("target_digest", "")) != theDigest:
				theResult["state"] = STATE_RECEIPT_CONFLICT
				theResult["reason"] = "the durable receipt of the transaction carries another digest"
				theResult["unsafe_seeds"].append(theSeed)
				return theResult
			# The payment is already proven: it is NOT applied again,
			# and the profile is NOT rewritten. The cleanup that follows
			# is the only thing left, and it is the repository's own
			# decision: it refuses unless the durable marker names the
			# transaction.
			theResult["already_applied"] = true
			theResult["reason"] = "the durable receipt already proves the payment"
			theApplied = null
			# A0.2.5 (review R03): the cleanup of an end-run needs the
			# durable proof that the run COMPLETED, and this branch
			# writes NOTHING: the proof cannot be created here, and a
			# receipt is not a proof of completion. The cleanup is
			# refused, and the evidence stays on the disk.
			if theKind == SaveSchemaV5Script.TXN_KIND_END_RUN \
					and not bool(theFacts.get("completed", false)):
				theResult["state"] = STATE_MISSING_COMPLETION
				theResult["reason"] = "the end-run cleanup has no durable proof that the run completed"
				theResult["already_applied"] = false
				theResult["unsafe_seeds"].append(theSeed)
				return theResult
		# 10. the DURABLE commit of the meta part. The marker, the
		# rewards, the receipt and the completion proof land in ONE
		# atomic write, so they can never be separated on the disk.
		#
		# TOCTOU: the durable marker is read AGAIN right before the
		# write. A marker that changed in the meantime means another
		# writer settled something else, and this profile is not the
		# profile on the disk: the write would roll the profile back.
		# The refusal happens BEFORE the write: nothing is paid and
		# nothing is touched.
		if theApplied != null and not bool(_meta_store.save_meta(theApplied)):
			# The write failed: the slot keeps the pending transaction,
			# the rewards are NOT applied, and the next start repeats.
			theResult["state"] = STATE_META_WRITE_FAILED
			theResult["reason"] = "the meta profile could not be written"
			theResult["unsafe_seeds"].append(theSeed)
			return theResult
		theResult["rewards_applied"] = theApplied != null
		if theApplied != null:
			theResult["profile"] = theApplied
	# 8. the checkpoint must not have changed SINCE the check of step
	# 4. A checkpoint that was written in the meantime belongs to a
	# different state, and the cleanup would drop a transaction whose
	# rewards were never paid.
	var theRecheck: Dictionary = _theSlotState(theSeed)
	if not bool(theRecheck.get("ok", false)):
		theResult["state"] = STATE_CLEANUP_PENDING
		theResult["cleanup_pending"] = true
		theResult["reason"] = "the checkpoint could not be read again"
		theResult["unsafe_seeds"].append(theSeed)
		return theResult
	if str(theRecheck.get("digest", "")) != str(theState.get("digest", "")):
		theResult["state"] = STATE_CLEANUP_PENDING
		theResult["cleanup_pending"] = true
		theResult["reason"] = "the checkpoint changed during the recovery"
		theResult["unsafe_seeds"].append(theSeed)
		return theResult
	# 9. the VERIFIED cleanup. The repository proves the durable
	# marker by itself; the caller cannot talk it out of the proof.
	var theCleanup: RefCounted = _theFinalize(
		theSeed, theTxnId, theRunInstanceId, theTarget)
	if theCleanup == null or theCleanup.is_error():
		# The rewards are committed, the cleanup is not: the next start
		# repeats the cleanup and applies NOTHING again.
		theResult["state"] = STATE_CLEANUP_PENDING
		theResult["cleanup_pending"] = true
		theResult["reason"] = "the pending checkpoint could not be cleaned"
		theResult["unsafe_seeds"].append(theSeed)
		return theResult
	theResult["cleanup_completed"] = true
	theResult["ok"] = true
	if bool(theResult.get("rewards_applied", false)):
		theResult["state"] = STATE_APPLIED
	else:
		theResult["state"] = STATE_CLEANUP_COMPLETED
	return theResult


## The unfinished transactions of every slot.
func _thePendingTransactions() -> Array:
	if _repository == null or not _repository.has_method("pending_transactions"):
		return [] as Array
	var theFound: Variant = _repository.pending_transactions()
	if theFound is Array:
		return theFound
	return [] as Array


## The authoritative state of a slot.
func _theSlotState(theSeed: int) -> Dictionary:
	if _repository == null or not _repository.has_method("slot_state"):
		return {"ok": false, "error": "the repository has no slot state"}
	var theState: Variant = _repository.slot_state(theSeed)
	if theState is Dictionary:
		return theState
	return {"ok": false, "error": "the repository returned no slot state"}


## The verified cleanup of the pending checkpoint.
func _theFinalize(theSeed: int, theTxnId: String,
		theRunInstanceId: String, theTarget: Dictionary) -> RefCounted:
	if _repository == null or not _repository.has_method("finalize_resolved_pending"):
		return null
	var theResult: Variant = _repository.finalize_resolved_pending(
		theSeed, theTxnId, theRunInstanceId, theTarget)
	if theResult is RefCounted:
		return theResult
	return null


## The validation of the target.
##
## The target holds ABSOLUTE values, so the numbers must be exact
## integers: a float, a string or a negative value is a broken
## transaction, not a reward. The check happens BEFORE any write.
func _theTargetIsValid(theTarget: Variant) -> Dictionary:
	var theResult: Dictionary = {"ok": false, "reason": "", "target": {}}
	if not (theTarget is Dictionary):
		theResult["reason"] = "the target is not a dictionary"
		return theResult
	var theSource: Dictionary = theTarget
	for theKey in theSource.keys():
		if not (theKey in SaveSchemaV5Script.PENDING_TXN_TARGET_KEYS):
			theResult["reason"] = "the target has an unknown key: %s" % str(theKey)
			return theResult
	var theClean: Dictionary = {}
	for theKey in TARGET_NUMERIC_FIELDS:
		if not theSource.has(theKey):
			continue
		var theValue: Variant = theSource[theKey]
		if not (theValue is int):
			theResult["reason"] = "the target value is not an integer: %s" % theKey
			return theResult
		if int(theValue) < 0:
			theResult["reason"] = "the target value is negative: %s" % theKey
			return theResult
		theClean[theKey] = int(theValue)
	if theSource.has("unlocked_units"):
		var theUnits: Variant = theSource["unlocked_units"]
		if not (theUnits is Array):
			theResult["reason"] = "the target unlocks are not a list"
			return theResult
		var theNames: Array[StringName] = [] as Array[StringName]
		for theUnit in theUnits:
			if not (theUnit is String) and not (theUnit is StringName):
				theResult["reason"] = "a target unlock is not a name"
				return theResult
			var theName: StringName = StringName(str(theUnit))
			if str(theName) == "":
				theResult["reason"] = "a target unlock is empty"
				return theResult
			if not theNames.has(theName):
				theNames.append(theName)
		theClean["unlocked_units"] = theNames
	theResult["ok"] = true
	theResult["target"] = theClean
	return theResult


## The PURE application of the absolute target -- the PAYMENT proof.
##
## The input profile is NOT modified: the values are written into a
## NEW profile, so a failed commit leaves the caller's profile exactly
## as it was.
##
## The numeric fields are ABSOLUTE, and a value that is NEWER than the
## target is never rolled back: the recovery must not undo the
## progress that the profile carries. The unlocks are a UNION: the
## list is never replaced, the already chosen ids are simply kept.
##
## A0.2.5: the applied profile also carries the PAYMENT RECEIPT of the
## transaction. The receipt is the durable proof that THIS transaction
## was applied with THIS exact target: the watermark proves only the
## LAST transaction, and an older one can be resurrected from an old
## generation.
##
## The receipt is written here, in the SAME object as the reward and
## the marker, so the three land in ONE atomic write and can never be
## separated on the disk.
##
## What this function does NOT do: it does NOT create the COMPLETION
## proof. The completion proof says that a run instance REACHED ITS
## TERMINAL CHECKPOINT, and the kind of the transaction is not a proof
## of that -- the checkpoint itself is. The two proofs are independent:
## a receipt proves a PAYMENT, the ledger proves a COMPLETION.
static func apply_absolute(theProfile: MetaProfileScript,
		theTarget: Dictionary, theTxnId: String) -> MetaProfileScript:
	var theApplied: MetaProfileScript = MetaProfileScript.new()
	theApplied.version = theProfile.version
	# The typed arrays are rebuilt BY HAND: `Array.duplicate()` does
	# not keep the element type on every Godot build, and a profile
	# whose array lost its type would not load back.
	var theUnits: Array[StringName] = [] as Array[StringName]
	for theUnit in theProfile.unlocked_units:
		theUnits.append(StringName(str(theUnit)))
	theApplied.unlocked_units = theUnits
	var theEnemies: Array[StringName] = [] as Array[StringName]
	for theEnemy in theProfile.unlocked_enemies:
		theEnemies.append(StringName(str(theEnemy)))
	theApplied.unlocked_enemies = theEnemies
	theApplied.total_runs = theProfile.total_runs
	theApplied.total_wins = theProfile.total_wins
	theApplied.best_round = theProfile.best_round
	theApplied.total_units_killed = theProfile.total_units_killed
	theApplied.soul_currency = theProfile.soul_currency
	theApplied.current_run_seed = theProfile.current_run_seed
	theApplied.run_instance_seq = theProfile.run_instance_seq
	theApplied.applied_meta_txn_id = theProfile.applied_meta_txn_id
	# A0.2.5: the durable facts are carried forward, and the typed
	# arrays are rebuilt BY HAND for the same reason as above.
	theApplied.last_run_instance_id = theProfile.last_run_instance_id
	var theReceipts: Array[Dictionary] = [] as Array[Dictionary]
	for theReceipt in theProfile.applied_meta_receipts:
		theReceipts.append(theReceipt.duplicate(true))
	theApplied.applied_meta_receipts = theReceipts
	var theCompleted: Array[String] = [] as Array[String]
	for theInstance in theProfile.completed_run_instance_ids:
		theCompleted.append(str(theInstance))
	theApplied.completed_run_instance_ids = theCompleted
	theApplied.battle_speed = theProfile.battle_speed
	theApplied.show_damage_numbers = theProfile.show_damage_numbers
	for theKey in TARGET_NUMERIC_FIELDS:
		if not theTarget.has(theKey):
			continue
		theApplied.set(theKey, maxi(int(theApplied.get(theKey)), int(theTarget[theKey])))
	var theUnlocks: Array = theTarget.get("unlocked_units", [])
	if theUnlocks is Array:
		for theUnit in theUnlocks:
			var theName: StringName = StringName(str(theUnit))
			if not theApplied.unlocked_units.has(theName):
				theApplied.unlocked_units.append(theName)
	theApplied.applied_meta_txn_id = theTxnId
	# A0.2.5: the PAYMENT RECEIPT of this transaction joins the SAME
	# object as the reward and the marker.
	#
	# The kind is taken from the transaction id, so the receipt cannot
	# claim a kind the transaction does not carry. A transaction whose
	# id carries no kind gets NO receipt: a receipt of an unknown
	# transaction is not a proof.
	var theKind: String = ""
	var theParsed: Dictionary = RunTransactionOrderScript.parse(theTxnId)
	if bool(theParsed.get("ok", false)):
		theKind = str(theParsed.get("kind", ""))
	if theKind != "":
		theApplied.applied_meta_receipts = RunTransactionReceiptReaderScript.append_receipt(
			theApplied.applied_meta_receipts,
			RunTransactionReceiptReaderScript.make_receipt(theTxnId, theKind, theTarget))
	return theApplied


## A0.2.5: the COMPLETION PROOF of a run instance.
##
## The completion proof says that a run instance REACHED ITS TERMINAL
## CHECKPOINT. It is INDEPENDENT of the payment proof: a receipt says
## the transaction was PAID, the ledger says the run FINISHED.
##
## The proof is created ONLY from a checkpoint whose terminal state was
## VERIFIED -- the kind of the transaction is NOT a proof. A pending
## whose kind is "end_run" but whose checkpoint still says "active" is
## a run that has NOT finished, and its completion is NOT proven.
##
## The function is PURE: it returns a NEW profile and does not modify
## the input, exactly like the apply.
##
## The result says what happened:
##   ok        -- the proof was created
##   reason    -- why it was not, when it was not
##   profile   -- the profile WITH the proof (only when ok)
static func apply_completion_proof(theProfile: MetaProfileScript,
		theRunInstanceId: String, theRunStatus: String) -> Dictionary:
	var theResult: Dictionary = {"ok": false, "reason": "", "profile": null}
	if theProfile == null:
		theResult["reason"] = "the profile is null"
		return theResult
	if theRunInstanceId == "":
		theResult["reason"] = "the run instance id is empty"
		return theResult
	if theRunStatus != SaveSchemaV5Script.RUN_STATUS_FINISHED:
		# The checkpoint does not confirm the terminal state: the proof
		# is NOT created, and the caller must NOT write one. The KIND of
		# the transaction is not a proof that the run finished.
		theResult["reason"] = "the checkpoint does not confirm the terminal state"
		return theResult
	var theApplied: MetaProfileScript = MetaProfileScript.new()
	theApplied.version = theProfile.version
	var theUnits: Array[StringName] = [] as Array[StringName]
	for theUnit in theProfile.unlocked_units:
		theUnits.append(StringName(str(theUnit)))
	theApplied.unlocked_units = theUnits
	var theEnemies: Array[StringName] = [] as Array[StringName]
	for theEnemy in theProfile.unlocked_enemies:
		theEnemies.append(StringName(str(theEnemy)))
	theApplied.unlocked_enemies = theEnemies
	theApplied.total_runs = theProfile.total_runs
	theApplied.total_wins = theProfile.total_wins
	theApplied.best_round = theProfile.best_round
	theApplied.total_units_killed = theProfile.total_units_killed
	theApplied.soul_currency = theProfile.soul_currency
	theApplied.current_run_seed = theProfile.current_run_seed
	theApplied.run_instance_seq = theProfile.run_instance_seq
	theApplied.applied_meta_txn_id = theProfile.applied_meta_txn_id
	theApplied.last_run_instance_id = theProfile.last_run_instance_id
	var theReceipts: Array[Dictionary] = [] as Array[Dictionary]
	for theReceipt in theProfile.applied_meta_receipts:
		theReceipts.append(theReceipt.duplicate(true))
	theApplied.applied_meta_receipts = theReceipts
	var theCompleted: Array[String] = [] as Array[String]
	for theInstance in theProfile.completed_run_instance_ids:
		theCompleted.append(str(theInstance))
	theApplied.completed_run_instance_ids = theCompleted
	theApplied.battle_speed = theProfile.battle_speed
	theApplied.show_damage_numbers = theProfile.show_damage_numbers
	# The ledger is APPEND-ONLY and keyed by the RUN INSTANCE: a seed
	# reuse never aliases an old record, and one instance is listed
	# exactly once.
	theApplied.completed_run_instance_ids = RunTransactionReceiptReaderScript.append_completed(
		theApplied.completed_run_instance_ids, theRunInstanceId)
	# The LAST completed instance is the one the proof is about.
	theApplied.last_run_instance_id = theRunInstanceId
	theResult["ok"] = true
	theResult["profile"] = theApplied
	return theResult


## The empty result.
func _theEmptyResult() -> Dictionary:
	return {
		"state": STATE_NO_PENDING,
		"ok": false,
		"rewards_applied": false,
		"already_applied": false,
		"cleanup_completed": false,
		"cleanup_pending": false,
		"txn_id": "",
		"kind": "",
		"seed": 0,
		"run_instance_id": "",
		"unsafe_seeds": [] as Array,
		"reason": "",
		"profile": null,
	}
