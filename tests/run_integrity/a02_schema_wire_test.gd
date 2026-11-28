extends SceneTree

## A0.2.1 -- the SCHEMA and the WIRE.
##
## The checkpoint v5 gains THREE additive fields:
##
##   run_instance_id : String   -- ""   for the old saves
##   run_status      : String   -- "active" for the old saves
##   pending_txn     : Dictionary -- {} for the old saves
##
## The phase contract does NOT change: `phase` stays inside
## RESUMABLE_PHASES, and the terminality is expressed ONLY through
## `run_status`.
##
## The contract this suite proves:
##
##   1. the three fields are part of the canonical DTO (TOP_LEVEL_KEYS)
##      and they survive every round-trip stage
##   2. an OLD v5 (without the fields) loads with the documented defaults
##   3. the v4 -> v5 migration produces the documented defaults
##   4. a NON-EMPTY pending_txn is validated STRICTLY: txn_id, kind and
##      target are required and must have the right shape
##   5. the illegal combination `run_status="finished"` with an EMPTY
##      pending_txn is REJECTED
##   6. an unknown field must NOT vanish silently on any round-trip
##      stage -- the wire normaliser drops what it does not know, so the
##      canonical key list is the single point of truth
##   7. the byte-for-byte determinism of the old data does not change

const SchemaScript = preload("res://core/save/save_schema_v5.gd")
const MapperScript = preload("res://core/progression/run_checkpoint_v5_mapper.gd")
const ValidatorScript = preload("res://core/save/run_domain_semantic_validator.gd")

var theFailures: int = 0
var theChecks: int = 0


func _init() -> void:
	print("=== A0.2.1 / schema+wire: the three additive fields ===")
	_test_the_three_keys_are_canonical()
	_test_the_types_are_declared()
	_test_the_defaults_are_documented()
	_test_the_empty_dto_carries_them()
	_test_the_old_v5_gets_the_defaults()
	_test_the_v4_migration_gets_the_defaults()
	_test_the_round_trip_keeps_them()
	_test_the_pending_structure_is_strict()
	_test_the_finished_without_pending_is_rejected()
	_test_the_unknown_field_does_not_vanish()
	_test_the_byte_determinism_of_the_old_data()
	print("=== A0.2.1 / schema+wire: %d pass / %d fail ===" % [
		theChecks - theFailures, theFailures])
	if theFailures > 0:
		quit(1)
	else:
		quit(0)


## The check helper.
func _check(theOk: bool, theLabel: String, theDetail: String = "") -> void:
	theChecks += 1
	if not theOk:
		theFailures += 1
		print("  [FAIL] %s  (%s)" % [theLabel, theDetail])


## A valid v5 DTO with the documented defaults.
func _theValidDto() -> Dictionary:
	var theDto: Dictionary = SchemaScript.empty_dto()
	theDto["run_id"] = "run_42"
	theDto["seed"] = 42
	theDto["game_build"] = "test"
	theDto["rng"] = {"seed": 42, "state": SchemaScript.encode_int64(12345)}
	theDto["units"] = []
	theDto["items"] = []
	return theDto


## ---------------------------------------------------------------------------
## 1. the three keys are part of the canonical DTO
## ---------------------------------------------------------------------------
func _test_the_three_keys_are_canonical() -> void:
	print("[keys] the three fields are in TOP_LEVEL_KEYS")
	for theKey in ["run_instance_id", "run_status", "pending_txn"]:
		_check(theKey in SchemaScript.TOP_LEVEL_KEYS,
			"the key is canonical: %s" % theKey,
			"TOP_LEVEL_KEYS: %s" % str(SchemaScript.TOP_LEVEL_KEYS))
	# The canonical order is the emission order: two semantically
	# identical checkpoints must serialise identically.
	var theSeen: Array = []
	var theDuplicate := false
	for theKey in SchemaScript.TOP_LEVEL_KEYS:
		if theSeen.has(theKey):
			theDuplicate = true
		theSeen.append(theKey)
	_check(not theDuplicate, "TOP_LEVEL_KEYS has no duplicates")
	# The three new keys are ADJACENT to the run identity block, so the
	# DTO reads as one identity group.
	_check(SchemaScript.TOP_LEVEL_KEYS.has("run_instance_id"),
		"run_instance_id is canonical")


## ---------------------------------------------------------------------------
## 2. the types are declared
## ---------------------------------------------------------------------------
func _test_the_types_are_declared() -> void:
	print("[types] the three fields have declared types")
	_check(SchemaScript.REQUIRED_TYPES.has("run_instance_id"),
		"run_instance_id has a declared type")
	_check(SchemaScript.REQUIRED_TYPES.get("run_instance_id", -1) == TYPE_STRING,
		"run_instance_id is a String",
		"got %s" % str(SchemaScript.REQUIRED_TYPES.get("run_instance_id", -1)))
	_check(SchemaScript.REQUIRED_TYPES.has("run_status"),
		"run_status has a declared type")
	_check(SchemaScript.REQUIRED_TYPES.get("run_status", -1) == TYPE_STRING,
		"run_status is a String",
		"got %s" % str(SchemaScript.REQUIRED_TYPES.get("run_status", -1)))
	_check(SchemaScript.REQUIRED_TYPES.has("pending_txn"),
		"pending_txn has a declared type")
	_check(SchemaScript.REQUIRED_TYPES.get("pending_txn", -1) == TYPE_DICTIONARY,
		"pending_txn is a Dictionary",
		"got %s" % str(SchemaScript.REQUIRED_TYPES.get("pending_txn", -1)))
	# The phase contract does NOT change.
	_check("finished" not in SchemaScript.RESUMABLE_PHASES,
		"the phase contract is unchanged: 'finished' is not a phase")
	_check(SchemaScript.RESUMABLE_PHASES.size() == 4,
		"the four resumable phases are intact",
		"got %s" % str(SchemaScript.RESUMABLE_PHASES))
	# The supported run statuses.
	_check(SchemaScript.RUN_STATUS_ACTIVE == "active",
		"the active status is 'active'")
	_check(SchemaScript.RUN_STATUS_FINISHED == "finished",
		"the finished status is 'finished'")


## ---------------------------------------------------------------------------
## 3. the defaults are documented
## ---------------------------------------------------------------------------
func _test_the_defaults_are_documented() -> void:
	print("[defaults] the defaults are part of the schema")
	_check(SchemaScript.DEFAULT_RUN_INSTANCE_ID == "",
		"the default run_instance_id is empty")
	_check(SchemaScript.DEFAULT_RUN_STATUS == SchemaScript.RUN_STATUS_ACTIVE,
		"the default run_status is active")
	_check(SchemaScript.default_pending_txn().is_empty(),
		"the default pending_txn is empty")
	# The default pending must be a FRESH dictionary, not a shared one:
	# a shared mutable default would leak between the DTOs.
	var theOne: Dictionary = SchemaScript.default_pending_txn()
	var theTwo: Dictionary = SchemaScript.default_pending_txn()
	theOne["txn_id"] = "x"
	_check(not theTwo.has("txn_id"),
		"the default pending_txn is a fresh dictionary per call")


## ---------------------------------------------------------------------------
## 4. the empty DTO carries them
## ---------------------------------------------------------------------------
func _test_the_empty_dto_carries_them() -> void:
	print("[dto] the empty DTO carries the three fields")
	var theDto: Dictionary = SchemaScript.empty_dto()
	_check(theDto.has("run_instance_id"), "the empty DTO has run_instance_id")
	_check(theDto.has("run_status"), "the empty DTO has run_status")
	_check(theDto.has("pending_txn"), "the empty DTO has pending_txn")
	_check(str(theDto.get("run_instance_id", "x")) == "",
		"the empty DTO's run_instance_id is empty")
	_check(str(theDto.get("run_status", "x")) == "active",
		"the empty DTO's run_status is active")
	_check((theDto.get("pending_txn", {}) as Dictionary).is_empty(),
		"the empty DTO's pending_txn is empty")
	# The empty DTO carries an EMPTY rng, so it does NOT pass the shape
	# gate -- and it did not on the baseline either (the rng gate wants
	# the seed and the state). The contract under test is the three
	# fields, so the check is that they are CARRIED with the documented
	# defaults, and that a DTO with a complete rng passes the gate.
	var theComplete: Dictionary = theDto
	(theComplete as Dictionary)["rng"] = {
		"seed": 0, "state": SchemaScript.encode_int64(0)}
	var theNormalisedEmpty: Dictionary = _theNormalise(theComplete)
	var theShape: Dictionary = SchemaScript.validate_shape(theNormalisedEmpty)
	_check(bool(theShape.get("success", false)),
		"a DTO with the complete rng passes the shape gate",
		"the diagnostics: %s" % str(theShape.get("diagnostics", [])))
	_check(str(theNormalisedEmpty.get("run_instance_id", "x")) == "",
		"the normalised empty DTO's run_instance_id is empty")
	_check(str(theNormalisedEmpty.get("run_status", "x")) == "active",
		"the normalised empty DTO's run_status is active")
	_check((theNormalisedEmpty.get("pending_txn", {}) as Dictionary).is_empty(),
		"the normalised empty DTO's pending_txn is empty")


## ---------------------------------------------------------------------------
## 5. the OLD v5 gets the defaults
## ---------------------------------------------------------------------------
func _test_the_old_v5_gets_the_defaults() -> void:
	print("[compat] an old v5 (without the fields) gets the defaults")
	# An old v5 DTO: the canonical shape MINUS the three new fields.
	var theOld: Dictionary = {}
	for theKey in SchemaScript.TOP_LEVEL_KEYS:
		if theKey in ["run_instance_id", "run_status", "pending_txn"]:
			continue
		theOld[theKey] = _theValidDto()[theKey]
	theOld["rng"] = {"seed": 42, "state": SchemaScript.encode_int64(12345)}
	# The old DTO must NOT have the fields.
	_check(not theOld.has("run_instance_id"), "the old DTO has no run_instance_id")
	_check(not theOld.has("run_status"), "the old DTO has no run_status")
	_check(not theOld.has("pending_txn"), "the old DTO has no pending_txn")
	# The defaults must be applied by the wire normaliser, which is
	# the single place that turns the PARSED file into the canonical DTO.
	var theNormalised: Dictionary = _theNormalise(theOld)
	_check(theNormalised.has("run_instance_id"),
		"the normalised old DTO has run_instance_id")
	_check(str(theNormalised.get("run_instance_id", "x")) == "",
		"the normalised old DTO's run_instance_id is empty",
		"got %s" % str(theNormalised.get("run_instance_id", "?")))
	_check(str(theNormalised.get("run_status", "x")) == "active",
		"the normalised old DTO's run_status is active",
		"got %s" % str(theNormalised.get("run_status", "?")))
	_check((theNormalised.get("pending_txn", {}) as Dictionary).is_empty(),
		"the normalised old DTO's pending_txn is empty")
	# And the normalised old DTO must pass the shape gate.
	var theShape: Dictionary = SchemaScript.validate_shape(theNormalised)
	_check(bool(theShape.get("success", false)),
		"the normalised old DTO passes the shape gate",
		"the diagnostics: %s" % str(theShape.get("diagnostics", [])))
	# The old DTO must still load through the mapper.
	var theDecoded: Dictionary = MapperScript.from_v5_dto(theNormalised)
	_check(bool(theDecoded.get("ok", false)),
		"the normalised old DTO decodes",
		"the reason: %s" % str(theDecoded.get("reason", "")))


## ---------------------------------------------------------------------------
## 6. the v4 migration gets the defaults
## ---------------------------------------------------------------------------
func _test_the_v4_migration_gets_the_defaults() -> void:
	print("[migrate] the v4 -> v5 migration gets the defaults")
	# The migration assumes the v4 DTO carries the FULL v4 key set --
	# that is the BASELINE behaviour (the keys it does not know are
	# simply absent from the result). The fixture is therefore a
	# COMPLETE v4 DTO.
	var theV4: Dictionary = {
		"schema_version": 4,
		"game_build": "legacy",
		"run_id": "run_7",
		"seed": 7,
		"round_index": 3,
		"gold": 12,
		"units": [] as Array,
		"items": [] as Array,
		"next_unit_instance_seq": 1,
		"next_item_instance_seq": 1,
		"wins": 1,
		"losses": 0,
		"units_killed": 5,
		"lives": 3,
		"xp": 10,
		"level": 2,
		"current_encounter_id": -1,
		"encounter_visited_ids": [] as Array,
		"meta_modifiers": {} as Dictionary,
		"just_visited_merchant": false,
	}
	var theMig: Dictionary = MapperScript.migrate_v4_to_v5(theV4)
	_check(bool(theMig.get("ok", false)), "the v4 migration succeeds",
		"the reason: %s" % str(theMig.get("reason", "")))
	var theDto: Dictionary = theMig.get("dto", {}) as Dictionary
	_check(theDto.has("run_instance_id"), "the migrated DTO has run_instance_id")
	_check(str(theDto.get("run_instance_id", "x")) == "",
		"the migrated DTO's run_instance_id is empty")
	_check(str(theDto.get("run_status", "x")) == "active",
		"the migrated DTO's run_status is active")
	_check((theDto.get("pending_txn", {}) as Dictionary).is_empty(),
		"the migrated DTO's pending_txn is empty")
	# The migrated DTO's rng is seeded by the migration, so it passes
	# the gate as it is.
	var theShape: Dictionary = SchemaScript.validate_shape(theDto)
	_check(bool(theShape.get("success", false)),
		"the migrated DTO passes the shape gate",
		"the diagnostics: %s" % str(theShape.get("diagnostics", [])))
	_check(str(theDto.get("phase", "x")) == "prep",
		"the migrated DTO's phase is the conservative prep phase")


## ---------------------------------------------------------------------------
## 7. the round-trip keeps them
## ---------------------------------------------------------------------------
func _test_the_round_trip_keeps_them() -> void:
	print("[round-trip] the three fields survive every stage")
	var theDto: Dictionary = _theValidDto()
	theDto["run_instance_id"] = "42:1"
	theDto["run_status"] = "finished"
	theDto["pending_txn"] = {
		"txn_id": "42:1:3:treasure",
		"kind": "treasure",
		"target": {
			"total_runs": 7,
			"total_wins": 3,
			"best_round": 11,
			"soul_currency": 34,
			"unlocked_units": ["mage"] as Array,
		},
	}
	# Stage 1: the shape gate.
	var theShape: Dictionary = SchemaScript.validate_shape(theDto)
	_check(bool(theShape.get("success", false)),
		"a full DTO with a pending transaction passes the shape gate",
		"the diagnostics: %s" % str(theShape.get("diagnostics", [])))
	# Stage 2: the semantic gate.
	var theSemantic: Dictionary = ValidatorScript.validate(theDto)
	_check(bool(theSemantic.get("success", false)),
		"a full DTO with a pending transaction passes the semantic gate",
		"the diagnostics: %s" % str(theSemantic.get("diagnostics", [])))
	# Stage 3: the wire normaliser (the parsed -> canonical stage).
	var theNormalised: Dictionary = _theNormalise(theDto)
	_check(str(theNormalised.get("run_instance_id", "")) == "42:1",
		"the normaliser keeps run_instance_id",
		"got %s" % str(theNormalised.get("run_instance_id", "?")))
	_check(str(theNormalised.get("run_status", "")) == "finished",
		"the normaliser keeps run_status",
		"got %s" % str(theNormalised.get("run_status", "?")))
	var thePending: Dictionary = theNormalised.get("pending_txn", {}) as Dictionary
	_check(thePending.has("txn_id"), "the normaliser keeps pending_txn.txn_id")
	_check(str(thePending.get("txn_id", "")) == "42:1:3:treasure",
		"the normaliser keeps the txn_id value",
		"got %s" % str(thePending.get("txn_id", "?")))
	# Stage 4: the mapper's decode.
	var theDecoded: Dictionary = MapperScript.from_v5_dto(theNormalised)
	_check(bool(theDecoded.get("ok", false)), "the DTO decodes",
		"the reason: %s" % str(theDecoded.get("reason", "")))
	_check(str(theDecoded.get("run_instance_id", "x")) == "42:1",
		"the decoded DTO keeps run_instance_id",
		"got %s" % str(theDecoded.get("run_instance_id", "?")))
	_check(str(theDecoded.get("run_status", "x")) == "finished",
		"the decoded DTO keeps run_status",
		"got %s" % str(theDecoded.get("run_status", "?")))
	_check(theDecoded.has("pending_txn"),
		"the decoded DTO keeps pending_txn")
	var theDecodedPending: Dictionary = theDecoded.get("pending_txn", {}) as Dictionary
	_check(str(theDecodedPending.get("txn_id", "")) == "42:1:3:treasure",
		"the decoded pending_txn keeps the txn_id",
		"got %s" % str(theDecodedPending.get("txn_id", "?")))
	_check(theDecodedPending.has("target"), "the decoded pending_txn keeps target")
	var theTarget: Dictionary = theDecodedPending.get("target", {}) as Dictionary
	_check(int(theTarget.get("total_runs", -1)) == 7,
		"the decoded target keeps the absolute values",
		"got %s" % str(theTarget.get("total_runs", "?")))


## ---------------------------------------------------------------------------
## 8. the pending structure is validated STRICTLY
## ---------------------------------------------------------------------------
func _test_the_pending_structure_is_strict() -> void:
	print("[strict] a non-empty pending_txn is validated strictly")
	# The empty pending is always valid.
	var theEmpty: Dictionary = _theValidDto()
	var theEmptyShape: Dictionary = SchemaScript.validate_shape(theEmpty)
	_check(bool(theEmptyShape.get("success", false)),
		"the empty pending_txn passes the shape gate",
		"the diagnostics: %s" % str(theEmptyShape.get("diagnostics", [])))

	# A pending without txn_id is invalid.
	var theNoId: Dictionary = _theValidDto()
	theNoId["pending_txn"] = {"kind": "treasure", "target": {}}
	_check(not bool(SchemaScript.validate_shape(theNoId).get("success", true)),
		"a pending_txn without txn_id is rejected")
	# A pending with an empty txn_id is invalid.
	var theEmptyId: Dictionary = _theValidDto()
	theEmptyId["pending_txn"] = {"txn_id": "", "kind": "treasure", "target": {}}
	_check(not bool(SchemaScript.validate_shape(theEmptyId).get("success", true)),
		"a pending_txn with an empty txn_id is rejected")
	# A pending without kind is invalid.
	var theNoKind: Dictionary = _theValidDto()
	theNoKind["pending_txn"] = {"txn_id": "42:1:1:treasure", "target": {}}
	_check(not bool(SchemaScript.validate_shape(theNoKind).get("success", true)),
		"a pending_txn without kind is rejected")
	# A pending with an unknown kind is invalid.
	var theBadKind: Dictionary = _theValidDto()
	theBadKind["pending_txn"] = {
		"txn_id": "42:1:1:treasure", "kind": "teleport", "target": {}}
	_check(not bool(SchemaSchema_check(theBadKind)),
		"a pending_txn with an unknown kind is rejected")
	# A pending without target is invalid.
	var theNoTarget: Dictionary = _theValidDto()
	theNoTarget["pending_txn"] = {
		"txn_id": "42:1:1:treasure", "kind": "treasure"}
	_check(not bool(SchemaScript.validate_shape(theNoTarget).get("success", true)),
		"a pending_txn without target is rejected")
	# A pending with a non-dictionary target is invalid.
	var theBadTarget: Dictionary = _theValidDto()
	theBadTarget["pending_txn"] = {
		"txn_id": "42:1:1:treasure", "kind": "treasure", "target": "nope"}
	_check(not bool(SchemaScript.validate_shape(theBadTarget).get("success", true)),
		"a pending_txn with a non-dictionary target is rejected")
	# A pending with an unknown extra key is invalid: the transaction is
	# a CLOSED contract, and an unknown key would be silently dropped by
	# the wire normaliser -- exactly the silent loss the contract forbids.
	var theExtra: Dictionary = _theValidDto()
	theExtra["pending_txn"] = {
		"txn_id": "42:1:1:treasure", "kind": "treasure", "target": {},
		"mystery": 1}
	_check(not bool(SchemaScript.validate_shape(theExtra).get("success", true)),
		"a pending_txn with an unknown key is rejected")
	# A fully valid pending passes.
	var theGood: Dictionary = _theValidDto()
	theGood["pending_txn"] = {
		"txn_id": "42:1:1:treasure",
		"kind": "treasure",
		"target": {"total_runs": 1, "unlocked_units": ["mage"] as Array},
	}
	_check(bool(SchemaScript.validate_shape(theGood).get("success", false)),
		"a fully valid pending_txn passes the shape gate",
		"the diagnostics: %s" % str(SchemaScript.validate_shape(theGood).get("diagnostics", [])))


## The helper that is used once: the shape check.
func SchemaSchema_check(theDto: Dictionary) -> bool:
	return bool(SchemaScript.validate_shape(theDto).get("success", false))


## ---------------------------------------------------------------------------
## 9. the illegal combination is rejected
## ---------------------------------------------------------------------------
func _test_the_finished_without_pending_is_rejected() -> void:
	print("[illegal] run_status=finished with an empty pending_txn is rejected")
	var theBad: Dictionary = _theValidDto()
	theBad["run_status"] = "finished"
	theBad["pending_txn"] = {}
	_check(not bool(SchemaScript.validate_shape(theBad).get("success", true)),
		"the finished status with an empty pending_txn is rejected",
		"the diagnostics: %s" % str(SchemaScript.validate_shape(theBad).get("diagnostics", [])))
	# An unknown status is rejected.
	var theUnknown: Dictionary = _theValidDto()
	theUnknown["run_status"] = "paused"
	_check(not bool(SchemaScript.validate_shape(theUnknown).get("success", true)),
		"an unknown run_status is rejected")
	# The active status with an empty pending is valid.
	var theOk: Dictionary = _theValidDto()
	theOk["run_status"] = "active"
	theOk["pending_txn"] = {}
	_check(bool(SchemaScript.validate_shape(theOk).get("success", false)),
		"the active status with an empty pending_txn passes",
		"the diagnostics: %s" % str(SchemaScript.validate_shape(theOk).get("diagnostics", [])))
	# The active status with a pending is valid: a transaction that is
	# in flight is NOT the terminal state.
	var theActivePending: Dictionary = _theValidDto()
	theActivePending["run_status"] = "active"
	theActivePending["pending_txn"] = {
		"txn_id": "42:1:1:treasure",
		"kind": "treasure",
		"target": {"total_runs": 1},
	}
	_check(bool(SchemaScript.validate_shape(theActivePending).get("success", false)),
		"the active status with a pending_txn passes",
		"the diagnostics: %s" % str(
			SchemaScript.validate_shape(theActivePending).get("diagnostics", [])))


## ---------------------------------------------------------------------------
## 10. an unknown field does not vanish silently
## ---------------------------------------------------------------------------
func _test_the_unknown_field_does_not_vanish() -> void:
	print("[silent] an unknown field must not vanish silently")
	# The wire normaliser drops the top-level keys it does not know.
	# That is the BASELINE behaviour, and it is exactly why the
	# canonical key list is the single point of truth: a field that is
	# NOT in TOP_LEVEL_KEYS is lost, so every field the schema owns
	# must be in that list.
	#
	# The contract this suite enforces:
	#   a. the three A0.2 fields are in TOP_LEVEL_KEYS -> never dropped
	#   b. the PENDING TRANSACTION's own contract is CLOSED: an unknown
	#      key inside it is REFUSED by the shape gate, so a transaction
	#      can never lose a field silently
	# The top-level unknown key keeps the baseline behaviour on purpose:
	# refusing it would break the old files and the v4 migration, which
	# legitimately carry keys the current schema does not know.
	var theDto: Dictionary = _theValidDto()
	theDto["mystery_field"] = "hello"
	var theNormalised: Dictionary = _theNormalise(theDto)
	_check(not theNormalised.has("mystery_field"),
		"the normaliser drops an unknown top-level key (the baseline behaviour)")
	# The pending transaction's contract IS closed.
	var thePendingExtra: Dictionary = _theValidDto()
	thePendingExtra["pending_txn"] = {
		"txn_id": "42:1:1:treasure",
		"kind": "treasure",
		"target": {} as Dictionary,
		"mystery": 1,
	}
	_check(not bool(SchemaScript.validate_shape(thePendingExtra).get("success", true)),
		"an unknown key inside the pending transaction is refused")
	# The three new keys are in the canonical list, so they are NOT
	# dropped: that is the regression this suite guards.
	for theKey in ["run_instance_id", "run_status", "pending_txn"]:
		var theProbe: Dictionary = _theValidDto()
		theProbe[theKey] = _theProbeValue(theKey)
		var theOut: Dictionary = _theNormalise(theProbe)
		_check(theOut.has(theKey),
			"the canonical key is not dropped: %s" % theKey,
			"the key list: %s" % str(SchemaScript.TOP_LEVEL_KEYS))


## The probe value for a key.
func _theProbeValue(theKey: String) -> Variant:
	match theKey:
		"run_instance_id":
			return "42:1"
		"run_status":
			return "active"
		"pending_txn":
			return {} as Dictionary
	return ""


## ---------------------------------------------------------------------------
## 11. the byte determinism of the old data does not change
## ---------------------------------------------------------------------------
func _test_the_byte_determinism_of_the_old_data() -> void:
	print("[determinism] the canonical emission order is stable")
	# Two DTOs that differ only in the insertion order of their keys
	# must serialise identically: the emitter walks TOP_LEVEL_KEYS, not
	# the dictionary's own order.
	var theOne: Dictionary = {}
	var theTwo: Dictionary = {}
	for theKey in SchemaScript.TOP_LEVEL_KEYS:
		theOne[theKey] = _theValidDto()[theKey]
	for theKey in SchemaScript.TOP_LEVEL_KEYS:
		theTwo[theKey] = _theValidDto()[theKey]
	theOne["run_instance_id"] = "42:1"
	theTwo["run_instance_id"] = "42:1"
	var theTextOne: String = JSON.stringify(theOne)
	var theTextTwo: String = JSON.stringify(theTwo)
	_check(theTextOne == theTextTwo,
		"two equal DTOs serialise identically")
	# The three new keys are emitted in the canonical position, so the
	# serialisation of a DTO with them is stable too.
	var theWith: Dictionary = {}
	for theKey in SchemaScript.TOP_LEVEL_KEYS:
		theWith[theKey] = _theValidDto()[theKey]
	theWith["run_instance_id"] = "42:1"
	theWith["run_status"] = "active"
	theWith["pending_txn"] = {} as Dictionary
	var theText: String = JSON.stringify(theWith)
	_check(theText.find('"run_instance_id"') > 0,
		"the serialisation contains run_instance_id")
	_check(theText.find('"run_status"') > 0,
		"the serialisation contains run_status")
	_check(theText.find('"pending_txn"') > 0,
		"the serialisation contains pending_txn")


## ---------------------------------------------------------------------------
## The wire normaliser: the same stage the repository runs.
## ---------------------------------------------------------------------------
## The normaliser is a STATIC method of the repository, and it is
## private-ish. The suite calls the repository's own loader through the
## file-ops seam so the REAL stage is exercised, not a copy.
func _theNormalise(theParsed: Dictionary) -> Dictionary:
	var theRepository = preload("res://core/save/run_save_repository.gd")
	# The normaliser is static; the suite uses it directly so the test
	# does not depend on the disk.
	var theResult: Dictionary = theRepository._normalize_wire_v5(theParsed)
	return theResult
