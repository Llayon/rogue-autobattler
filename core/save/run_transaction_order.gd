extends RefCounted
## A0.2.4: the ORDER of the meta transactions.
##
## The id of a transaction is
##
##     "<seed>:<instance_seq>:<txn_seq>:<kind>"
##
## and the ORDER of two transactions is the NUMERIC order of
##
##     (instance_seq, txn_seq)
##
## `instance_seq` is the durable counter of the run instances (it lives
## in the MetaProfile and only ever grows) and `txn_seq` is the counter
## inside one run instance, so the pair is the order in which the
## transactions were created.
##
## The comparison is NEVER lexicographic: "9" is SMALLER than "10" as a
## number and LARGER as a string, and the order of two transactions must
## not depend on how the ids happen to be spelled.
##
## The module is a LEAF: it reads nothing and holds nothing. It says
## which of two ids is the older one. It does NOT say whether a
## transaction was PAID -- only the durable marker can say that.
##
## The results:
##
##   equal    -- the two ids are the same transaction
##   older    -- the left id is the older one
##   newer    -- the left id is the newer one
##   conflict -- the same order, two different ids: the ids cannot both
##               be right, and the order cannot say which came first
##   invalid  -- one of the ids is malformed
##
## A malformed id is NEVER ordered: an id that cannot be read is not a
## proof of anything.

const SaveSchemaV5Script = preload("res://core/save/save_schema_v5.gd")

const RELATION_EQUAL: String = "equal"
const RELATION_OLDER: String = "older"
const RELATION_NEWER: String = "newer"
const RELATION_CONFLICT: String = "conflict"
const RELATION_INVALID: String = "invalid"

## The largest int64. A number above it does not fit and is INVALID.
const INT64_LIMIT: String = "9223372036854775807"


## Parses "<seed>:<instance_seq>:<txn_seq>:<kind>".
##
## The result:
##   ok     -- the id is well formed
##   reason -- why it is not (when it is not)
##   seed   -- the seed of the run
##   instance_seq -- the counter of the run instances
##   txn_seq -- the counter inside the run instance
##   kind   -- the kind of the transaction
static func parse(p_txn_id: String) -> Dictionary:
	var theResult: Dictionary = {
		"ok": false,
		"reason": "",
		"seed": 0,
		"instance_seq": 0,
		"txn_seq": 0,
		"kind": "",
	}
	if p_txn_id == "":
		theResult["reason"] = "the transaction id is empty"
		return theResult
	var theParts: PackedStringArray = p_txn_id.split(":")
	if theParts.size() != 4:
		theResult["reason"] = "the transaction id does not have four parts"
		return theResult
	var theSeed: Dictionary = _theNumber(theParts[0])
	if not bool(theSeed.get("ok", false)):
		theResult["reason"] = "the seed of the transaction is not a number: %s" % str(theSeed.get("reason", ""))
		return theResult
	var theInstance: Dictionary = _theNumber(theParts[1])
	if not bool(theInstance.get("ok", false)):
		theResult["reason"] = "the run instance of the transaction is not a number: %s" % str(theInstance.get("reason", ""))
		return theResult
	var theSeq: Dictionary = _theNumber(theParts[2])
	if not bool(theSeq.get("ok", false)):
		theResult["reason"] = "the transaction counter is not a number: %s" % str(theSeq.get("reason", ""))
		return theResult
	var theKind: String = theParts[3]
	if not (theKind in SaveSchemaV5Script.TXN_KINDS):
		theResult["reason"] = "the transaction declares an unknown kind: %s" % theKind
		return theResult
	theResult["ok"] = true
	theResult["seed"] = int(theSeed.get("value", 0))
	theResult["instance_seq"] = int(theInstance.get("value", 0))
	theResult["txn_seq"] = int(theSeq.get("value", 0))
	theResult["kind"] = theKind
	return theResult


## Compares two transaction ids by the NUMERIC order of
## (instance_seq, txn_seq).
##
## The result:
##   relation -- one of the RELATION_* constants
##   reason   -- why the ids cannot be ordered (when they cannot)
static func compare(p_left: String, p_right: String) -> Dictionary:
	var theResult: Dictionary = {"relation": RELATION_INVALID, "reason": ""}
	var theLeft: Dictionary = parse(p_left)
	if not bool(theLeft.get("ok", false)):
		theResult["reason"] = "the left id is malformed: %s" % str(theLeft.get("reason", ""))
		return theResult
	var theRight: Dictionary = parse(p_right)
	if not bool(theRight.get("ok", false)):
		theResult["reason"] = "the right id is malformed: %s" % str(theRight.get("reason", ""))
		return theResult
	if p_left == p_right:
		theResult["relation"] = RELATION_EQUAL
		return theResult
	var theLeftInstance: int = int(theLeft.get("instance_seq", 0))
	var theRightInstance: int = int(theRight.get("instance_seq", 0))
	if theLeftInstance != theRightInstance:
		theResult["relation"] = RELATION_OLDER if theLeftInstance < theRightInstance else RELATION_NEWER
		return theResult
	var theLeftSeq: int = int(theLeft.get("txn_seq", 0))
	var theRightSeq: int = int(theRight.get("txn_seq", 0))
	if theLeftSeq == theRightSeq:
		# The same order, two different ids: the same run instance, the
		# same counter, but a different seed or a different kind. The
		# order cannot say which one came first, and the two ids
		# cannot both be right.
		theResult["relation"] = RELATION_CONFLICT
		theResult["reason"] = "the two transactions have the same order but different ids"
		return theResult
	theResult["relation"] = RELATION_OLDER if theLeftSeq < theRightSeq else RELATION_NEWER
	return theResult


## Whether the transaction id belongs to the run instance.
##
## The run instance id is "<seed>:<instance_seq>" and the transaction id
## is "<seed>:<instance_seq>:<txn_seq>:<kind>", so the id of a
## transaction of ANOTHER run instance can never pass here.
static func belongs_to_run_instance(p_txn_id: String, p_run_instance_id: String) -> bool:
	var theParsed: Dictionary = parse(p_txn_id)
	if not bool(theParsed.get("ok", false)):
		return false
	if p_run_instance_id == "":
		return false
	var theParts: PackedStringArray = p_run_instance_id.split(":")
	if theParts.size() != 2:
		return false
	var theSeed: Dictionary = _theNumber(theParts[0])
	var theInstance: Dictionary = _theNumber(theParts[1])
	if not bool(theSeed.get("ok", false)) or not bool(theInstance.get("ok", false)):
		return false
	if int(theParsed.get("seed", -1)) != int(theSeed.get("value", -2)):
		return false
	return int(theParsed.get("instance_seq", -1)) == int(theInstance.get("value", -2))


## A DECIMAL number that fits into an int64.
##
## The strictness: no sign, no whitespace, no leading zeros and no
## overflow. A number that does not fit is not a number the order can
## be built on.
static func _theNumber(p_text: String) -> Dictionary:
	var theResult: Dictionary = {"ok": false, "reason": "", "value": 0}
	if p_text == "":
		theResult["reason"] = "the number is empty"
		return theResult
	for theIndex in p_text.length():
		if not (p_text[theIndex] in "0123456789"):
			theResult["reason"] = "the number is not a decimal digit string"
			return theResult
	if p_text.length() > 1 and p_text[0] == "0":
		theResult["reason"] = "the number has a leading zero"
		return theResult
	if p_text.length() > INT64_LIMIT.length():
		theResult["reason"] = "the number does not fit into an int64"
		return theResult
	if p_text.length() == INT64_LIMIT.length():
		for theIndex in p_text.length():
			var theDigit: int = int(p_text[theIndex])
			var theLimit: int = int(INT64_LIMIT[theIndex])
			if theDigit < theLimit:
				break
			if theDigit > theLimit:
				theResult["reason"] = "the number does not fit into an int64"
				return theResult
	theResult["ok"] = true
	theResult["value"] = p_text.to_int()
	return theResult
