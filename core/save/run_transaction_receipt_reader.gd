extends RefCounted
## A0.2.5 -- THE DURABLE FACTS OF THE META PROFILE.
##
## The module owns the vocabulary of the two durable ledgers and reads
## them from the disk:
##
##   * the PAYMENT RECEIPTS -- the proof that a transaction was paid;
##   * the COMPLETION LEDGER -- the proof that a run instance reached
##     its terminal checkpoint.
##
## The two proofs are INDEPENDENT. A receipt says "this transaction was
## applied, with this exact target"; a ledger entry says "this run
## instance finished". Neither one proves the other, and neither one may
## be inferred from the other.
##
## The module is a LEAF over the MetaStore: it holds ONLY the store, it
## references neither the recovery nor the repository, and it never
## points back. A reader that pointed back would close a reference
## CYCLE, and a cycle of RefCounted objects is never collected.
##
## The answer is read FROM THE DISK at every call. The recovery asks the
## reader at the LAST moment before it writes, so a fact that was
## written after the check cannot be ignored.
##
## A damaged or missing profile yields NO facts: a proof that cannot be
## read is not a proof.

const MetaProfileScript = preload("res://core/progression/meta_profile.gd")

## The threshold at which the GROWTH of the ledgers is REPORTED.
##
## The threshold is DIAGNOSTIC and only that: it never refuses a write
## and it never drops a record. A cap that refused to record a receipt
## would make a payment unprovable, and an unprovable payment is paid a
## second time -- a size limit must never become a correctness defect.
const MAX_META_RECEIPTS: int = 4096

## The numeric fields of a transaction's target, in the canonical order.
const TARGET_NUMERIC_FIELDS: Array[String] = [
	"total_runs",
	"total_wins",
	"best_round",
	"soul_currency",
]

## The key of the unlock list of a transaction's target.
const TARGET_UNLOCKS_KEY: String = "unlocked_units"

var _meta_store: Object = null


func _init(p_meta_store: Object) -> void:
	_meta_store = p_meta_store


# -----------------------------------------------------------------------------
# The reading side -- the disk is the only source of truth
# -----------------------------------------------------------------------------

## The receipts of the durable profile, as they are on the disk NOW.
##
## The list is empty when the profile does not exist, is damaged, or
## carries no receipts. An unreadable fact is not a fact.
func read_receipts() -> Array:
	var theProfile: Variant = _theProfile()
	if theProfile == null or not (theProfile is MetaProfileScript):
		return []
	var theReceipts: Variant = theProfile.applied_meta_receipts
	if theReceipts is Array:
		return theReceipts
	return []


## The receipt of ONE transaction, as it is on the disk NOW.
##
## An absent transaction yields an EMPTY dictionary -- not a receipt with
## empty fields, which would look like a proof.
func read_receipt(p_txn_id: String) -> Dictionary:
	return find_receipt(read_receipts(), p_txn_id)


## The completion ledger of the durable profile, as it is on the disk NOW.
func read_completed() -> Array:
	var theProfile: Variant = _theProfile()
	if theProfile == null or not (theProfile is MetaProfileScript):
		return []
	var theCompleted: Variant = theProfile.completed_run_instance_ids
	if theCompleted is Array:
		return theCompleted
	return []


## Whether the run instance is on the completion ledger of the disk.
func read_completed_instance(p_run_instance_id: String) -> bool:
	if p_run_instance_id == "":
		return false
	return read_completed().has(p_run_instance_id)


## The durable profile, or null when it cannot be read.
func _theProfile() -> Variant:
	if _meta_store == null:
		return null
	return _meta_store.load_meta()


## The DURABLE FACTS of ONE read of the profile.
##
## Every fact comes from the SAME profile object: the marker, the
## receipt of the transaction and the completion ledger are facts of ONE
## profile, and a decision made of two different profiles decides about
## neither of them.
##
## The result:
##   readable  -- whether the profile could be read AT ALL. A read
##                FAILURE is not the absence of a proof, and the two
##                answers must never be confused.
##   existed   -- whether the profile FILE was on the disk (null when
##                the store cannot say)
##   marker    -- the durable marker of that profile
##   receipt   -- the receipt of the transaction ({} when there is none)
##   receipt_conflict -- matching records disagree on kind or target
##   completed -- whether the run instance is on the completion ledger
##   profile   -- the profile object itself (null when it was unreadable)
##
## The MARKER READER keeps its own independent read: the repository
## proves the marker BY ITSELF before a destructive cleanup, and that
## proof must not depend on this reader.
func read_facts(p_txn_id: String, p_run_instance_id: String) -> Dictionary:
	var theFacts: Dictionary = {
		"readable": false,
		"existed": null,
		"marker": "",
		"receipt": {} as Dictionary,
		"receipt_conflict": false,
		"completed": false,
		"profile": null,
	}
	var theProfile: Variant = _theProfile()
	if theProfile == null or not (theProfile is MetaProfileScript):
		return theFacts
	theFacts["readable"] = true
	theFacts["profile"] = theProfile
	theFacts["marker"] = str(theProfile.applied_meta_txn_id)
	var theReceipts: Variant = theProfile.applied_meta_receipts
	if theReceipts is Array:
		var match_receipt: Dictionary = {}
		for entry in theReceipts:
			if not (entry is Dictionary) or str(entry.get("txn_id", "")) != p_txn_id:
				continue
			if match_receipt.is_empty():
				match_receipt = entry
			elif str(entry.get("kind", "")) != str(match_receipt.get("kind", "")) \
					or str(entry.get("target_digest", "")) != str(match_receipt.get("target_digest", "")):
				theFacts["receipt_conflict"] = true
				break
		theFacts["receipt"] = match_receipt
	var theCompleted: Variant = theProfile.completed_run_instance_ids
	if theCompleted is Array:
		theFacts["completed"] = (theCompleted as Array).has(p_run_instance_id)
	theFacts["existed"] = _theStoreExisted()
	return theFacts


## Whether the profile FILE was on the disk at the last load.
##
## The store knows the difference between a profile that never existed
## and one that was DELETED; a store that cannot answer (a test seam)
## yields an UNKNOWN answer, and an unknown answer never refuses.
func _theStoreExisted() -> Variant:
	if _meta_store == null:
		return null
	if not _meta_store.has_method("profile_existed"):
		return null
	return bool(_meta_store.profile_existed())


# -----------------------------------------------------------------------------
# The vocabulary side -- pure functions, no disk
# -----------------------------------------------------------------------------

## Whether a receipt is a WELL FORMED receipt.
##
## A receipt names the transaction it is about, its kind, and the digest
## of the target it carried. A receipt that is missing one of them is
## not a proof: it cannot be matched and it cannot be verified.
static func is_receipt_valid(p_receipt: Variant) -> bool:
	if not (p_receipt is Dictionary):
		return false
	var theReceipt: Dictionary = p_receipt
	var theTxnId: Variant = theReceipt.get("txn_id", null)
	var theKind: Variant = theReceipt.get("kind", null)
	var theDigest: Variant = theReceipt.get("target_digest", null)
	if not (theTxnId is String) or str(theTxnId) == "":
		return false
	if not (theKind is String) or str(theKind) == "":
		return false
	if not (theDigest is String) or str(theDigest) == "":
		return false
	return true


## The receipt of ONE transaction among a list of receipts.
##
## A transaction that is not in the list yields an EMPTY dictionary.
static func find_receipt(p_receipts: Array, p_txn_id: String) -> Dictionary:
	if p_txn_id == "":
		return {}
	for theEntry in p_receipts:
		if not (theEntry is Dictionary):
			continue
		var theReceipt: Dictionary = theEntry
		if str(theReceipt.get("txn_id", "")) == p_txn_id:
			return theReceipt
	return {}


## The CANONICAL form of a transaction's target.
##
## The canonical form is what the digest is computed over, and it must
## not depend on how the target happened to be represented:
##
##   * the numbers are INTEGERS -- a JSON parser returns them as floats,
##     and a float that equals its round is the same number;
##   * the unlock names are plain STRINGS -- a StringName and a String
##     are the same name;
##   * the unlock names are SORTED and de-duplicated -- the target is
##     applied as a UNION, so the order of the names carries no meaning.
##
## Two targets that mean the same thing therefore have the same digest,
## and two targets that differ in any value do not.
static func canonical_target(p_target: Variant) -> Dictionary:
	var theOut: Dictionary = {}
	if not (p_target is Dictionary):
		return theOut
	var theSource: Dictionary = p_target
	for theKey in TARGET_NUMERIC_FIELDS:
		if not theSource.has(theKey):
			continue
		var theValue: Variant = theSource[theKey]
		if theValue is float:
			if not is_equal_approx(float(theValue), round(theValue)):
				continue
			theValue = int(round(theValue))
		elif not (theValue is int):
			continue
		theOut[theKey] = int(theValue)
	if theSource.has(TARGET_UNLOCKS_KEY):
		var theUnits: Variant = theSource[TARGET_UNLOCKS_KEY]
		var theNames: Array = []
		if theUnits is Array:
			for theUnit in theUnits:
				var theName: String = str(theUnit)
				if theName != "" and not (theName in theNames):
					theNames.append(theName)
		theNames.sort()
		theOut[TARGET_UNLOCKS_KEY] = theNames
	return theOut


## The SHA-256 of the canonical target.
##
## The digest BINDS a receipt to the payment it proves: a resurrected
## pending whose target differs from the receipt's digest is a
## DIFFERENT transaction that happens to share an id -- a fail-closed
## refusal, never a cleanup.
##
## An empty string means the digest could not be computed, and a proof
## with no digest is no proof.
static func target_digest(p_target: Variant) -> String:
	var theCanonical: Dictionary = canonical_target(p_target)
	var theBytes: PackedByteArray = JSON.stringify(theCanonical, "", true).to_utf8_buffer()
	var theContext: HashingContext = HashingContext.new()
	if theContext.start(HashingContext.HASH_SHA256) != OK:
		return ""
	theContext.update(theBytes)
	return theContext.finish().hex_encode()


## The receipt of a transaction: its id, its kind and the digest of the
## target it carried.
static func make_receipt(p_txn_id: String, p_kind: String,
		p_target: Variant) -> Dictionary:
	return {
		"txn_id": p_txn_id,
		"kind": p_kind,
		"target_digest": target_digest(p_target),
	}


## The receipts with ONE MORE receipt appended.
##
## The list is APPEND-ONLY: a receipt is never removed and never
## rewritten. A transaction that already has a receipt keeps the FIRST
## one -- a second receipt for the same id could carry another digest,
## and the first receipt is the one that was committed with the reward.
static func append_receipt(p_receipts: Array, p_receipt: Variant) -> Array:
	var theOut: Array[Dictionary] = [] as Array[Dictionary]
	for theEntry in p_receipts:
		if theEntry is Dictionary:
			theOut.append((theEntry as Dictionary).duplicate(true))
	if not is_receipt_valid(p_receipt):
		return theOut
	var theId: String = str((p_receipt as Dictionary).get("txn_id", ""))
	for theExisting in theOut:
		if str(theExisting.get("txn_id", "")) == theId:
			return theOut
	theOut.append((p_receipt as Dictionary).duplicate(true))
	return theOut


## The completion ledger with ONE MORE instance appended.
##
## The ledger is keyed by the RUN INSTANCE, so a seed reuse never
## aliases an old record, and one instance is listed exactly once.
static func append_completed(p_completed: Array, p_run_instance_id: String) -> Array:
	var theOut: Array[String] = [] as Array[String]
	for theEntry in p_completed:
		theOut.append(str(theEntry))
	if p_run_instance_id == "":
		return theOut
	if theOut.has(p_run_instance_id):
		return theOut
	theOut.append(p_run_instance_id)
	return theOut


## The GROWTH of the two ledgers.
##
## The report is DIAGNOSTIC. It counts, it reports the threshold, and it
## says whether the growth is over it -- but it never refuses and it
## never drops anything:
##
##   receipts     -- how many receipts the profile carries
##   completed    -- how many completion records the profile carries
##   threshold    -- the diagnostic threshold
##   over_threshold -- whether the growth is over it
##   refused      -- ALWAYS false: the threshold never refuses a write
static func growth_report(p_receipts: Array, p_completed: Array) -> Dictionary:
	var theReceipts: int = p_receipts.size()
	var theCompleted: int = p_completed.size()
	return {
		"receipts": theReceipts,
		"completed": theCompleted,
		"threshold": MAX_META_RECEIPTS,
		"over_threshold": theReceipts > MAX_META_RECEIPTS \
			or theCompleted > MAX_META_RECEIPTS,
		"refused": false,
	}
