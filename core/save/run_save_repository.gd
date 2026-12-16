class_name RunSaveRepository extends RefCounted
## Production save repository for the v4 run schema. Handles format
## detection, in-memory legacy migration, crash-recoverable commit,
## and immutable legacy backup. Does not depend on Godot autoloads.
##
## The repository is decoupled from `RunController`. The migration
## orchestration is here, not in the controller.
##
## The commit protocol is a single deterministic "crash-recoverable
## same-directory commit":
##   - load_run() and save_run() both call _recover_startup_state()
##     before doing anything else.
##   - After successful recovery, commit-old MUST NOT exist when a
##     new commit begins.
##   - The swap is the only commit path: target -> commit-old, then
##     temp -> target, with rollback on every step.
##   - On a fresh save (no target), the swap collapses to a single
##     rename. There is no previous generation to preserve.

const SaveSchemaV4Script = preload("res://core/save/save_schema_v4.gd")
const SaveSchemaV5Script = preload("res://core/save/save_schema_v5.gd")
const RunDomainSemanticValidatorScript = preload("res://core/save/run_domain_semantic_validator.gd")
const MigratorScript = preload("res://core/save/legacy_save_v1_to_v4_migrator.gd")
const SaveLoadResultScript = preload("res://core/save/save_load_result.gd")
const MigrationDiagnosticScript = preload("res://core/save/migration_diagnostic.gd")
const ProductionFileOps = preload("res://core/save/run_save_file_ops.gd")

const SCHEMA_V4: int = SaveSchemaV4Script.SCHEMA_VERSION
const SCHEMA_V5: int = SaveSchemaV5Script.SCHEMA_VERSION
const SCHEMA_MARKER: String = "# v4 save"
const SCHEMA_MARKER_V5: String = "# v5 save"
const BACKUP_SUFFIX: String = ".legacy-v1.bak"
const COMMIT_OLD_SUFFIX: String = ".commit-old"
const TEMP_SUFFIX: String = ".tmp"
const V4_TEMP_SUFFIX: String = ".v4.tmp"
const BACKUP_TEMP_SUFFIX: String = ".bak.tmp"

const INTEGER_FIELDS: Array[StringName] = [
	&"schema_version", &"seed", &"round_index", &"gold",
	&"next_unit_instance_seq", &"next_item_instance_seq",
	&"wins", &"losses", &"units_killed", &"lives",
	&"xp", &"level", &"current_encounter_id",
]

const UNIT_INTEGER_FIELDS: Array[StringName] = [
	&"current_hp", &"max_hp", &"bonus_attack", &"location", &"order",
]


## Construct a repository bound to a specific directory and the
## filename pattern `run_<seed>.tres`. The base directory is
## normally `user://saves/runs/`, but tests pass an isolated temp
## directory to avoid touching the user's data.
##
## When the optional `p_ops` argument is supplied, that adapter is
## used for every filesystem call; otherwise the production adapter
## is instantiated.
func _init(p_runs_dir: String, p_ops: Variant = null) -> void:
	runs_dir = p_runs_dir
	_save_count = 0
	_load_count = 0
	_migration_count = 0
	if p_ops == null:
		_ops = ProductionFileOps.new()
	else:
		_ops = p_ops

var runs_dir: String = ""
var _save_count: int = 0
var _load_count: int = 0
var _migration_count: int = 0
var _ops: RefCounted = null


# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

## Returns a v4 DTO (Dictionary). On a fresh legacy save the first
## call migrates in memory and persists the v4 file plus a legacy
## backup. Subsequent calls load the v4 file directly.
##
## The repository never throws for expected migration/validation
## failures; every failure is reported through `SaveLoadResult.status`.
func load_run(seed_value: int) -> RefCounted:
	_load_count += 1
	var target: String = _run_path(seed_value)
	var rec: Dictionary = _recover_startup_state(target, seed_value)
	if not rec.ok:
		return _error(rec.error_code, "unknown", rec.detail)
	if not _ops.exists(target):
		# Recovery said OK but there is nothing to read.
		return _error(SaveLoadResultScript.ERROR_V4_LOAD_FAILED, "missing",
			"save file not found after recovery: %s" % target)
	var text: PackedByteArray = _ops.read_bytes(target)
	if text.is_empty():
		return _error(SaveLoadResultScript.ERROR_V4_LOAD_FAILED, "unknown",
			"save file is empty: %s" % target)
	var detect: Dictionary = _detect_format(text)
	match detect.format:
		"v4":
			var parsed: Dictionary = detect.parsed
			# Wire-normalize parsed JSON into canonical GDScript types
			# BEFORE validate_shape runs. validate_shape() asserts
			# canonical types.
			var normalized: Dictionary = _normalize_wire(parsed)
			if normalized.is_empty():
				return _error(SaveLoadResultScript.ERROR_CORRUPT_V4, "corrupt_v4",
					"wire normalization failed: %s" % str(detect))
			return _load_v4_canonical(normalized, target, seed_value)
		"v5":
			var parsed_v5: Dictionary = detect.parsed
			var normalized_v5: Dictionary = _normalize_wire_v5(parsed_v5)
			if normalized_v5.is_empty():
				return _error(SaveLoadResultScript.ERROR_CORRUPT_V4, "corrupt_v5",
					"wire normalization failed: %s" % str(detect))
			return _load_v5_canonical(normalized_v5, target, seed_value)
		"corrupt_v5":
			return _error(SaveLoadResultScript.ERROR_CORRUPT_V4, "corrupt_v5",
				"corrupt v5: %s" % str(detect))
		"corrupt_v4":
			return _error(SaveLoadResultScript.ERROR_CORRUPT_V4, "corrupt_v4",
				"corrupt v4: %s" % str(detect))
		"unsupported_schema":
			return _error(SaveLoadResultScript.ERROR_UNSUPPORTED_SCHEMA, "unsupported_schema",
				"unsupported schema version: %s" % str(detect))
		"legacy_v1_candidate":
			return _load_legacy_and_migrate(target, seed_value)
		_:
			return _error(SaveLoadResultScript.ERROR_UNKNOWN_FORMAT, "unknown",
				"unknown format")


## Persist a v4 DTO atomically. Returns OK on success, ERROR_* on
## failure. After successful recovery, commit-old MUST NOT exist.
## The previous generation is preserved on disk under commit-old
## until the new generation has been post-validated.
func save_run(seed_value: int, v4_data: Dictionary) -> RefCounted:
	return _save_canonical(seed_value, v4_data, "v4")


## Persists a canonical v5 checkpoint DTO atomically.
##
## The v5 path reuses the SAME hardened mechanism as the v4 path: the
## temp write, the temp verification, the atomic commit swap and the
## post-commit validation are the same code. Only the shape
## validation and the file marker differ.
##
## A0.2.3: a slot that holds an UNRESOLVED transaction is not
## overwritten by a checkpoint that drops the transaction. The
## transaction is the only record of what the MetaProfile still owes.
func save_run_v5(seed_value: int, v5_data: Dictionary) -> RefCounted:
	return _save_canonical(seed_value, v5_data, "v5")


## The shared atomic save path for both schema versions.
func _save_canonical(seed_value: int, data: Dictionary, format: String) -> RefCounted:
	# A0.2.3 / INV-PEND-1: a write must not DESTROY or ALTER an
	# unresolved transaction.
	#
	# The transaction lives IN the checkpoint, so the checkpoint IS the
	# evidence. A write that carries no transaction -- or a different
	# one -- over a slot that has one would destroy exactly what the
	# recovery of A0.2.4 needs to apply.
	#
	# The refusal is at the FILE level, so it holds for EVERY caller:
	# the controller, the service facade and a direct repository call.
	# The controller's own guard is the first line; this one is the
	# last.
	#
	# The check runs BEFORE `_recover_startup_state`, because the
	# recovery RENAMES generations: the refusal has to precede every
	# mutation of the disk, not follow it.
	#
	# The probe is FAIL-CLOSED: an unreadable slot is reported as
	# "pending", because a read failure must never become a permission
	# to overwrite. A slot whose state cannot be read may well hold a
	# transaction.
	var thePending: Dictionary = _theKnownPendingOf(seed_value)
	if bool(thePending.get("unreadable", false)):
		# The slot's transaction state is UNKNOWN, so the write is
		# refused: it would destroy bytes that may carry a transaction.
		return _error(SaveLoadResultScript.ERROR_PENDING_UNRESOLVED,
			format, "the slot could not be read: its transaction state is unknown: the write is refused")
	if bool(thePending.get("pending", false)):
		# A write that carries THE SAME transaction is allowed: it
		# preserves the evidence.
		if not _theIncomingKeepsThePending(thePending, data):
			return _error(SaveLoadResultScript.ERROR_PENDING_UNRESOLVED,
				format, "the slot holds an unresolved transaction: the write is refused")
	return _the_atomic_write(seed_value, data, format)


## A0.2.4: the ATOMIC write, shared by the ordinary save and by the
## verified finalization.
##
## The pending guard lives in `_save_canonical` and NOT here: the guard
## is about the CALLER's write, while the verified finalization has its
## own -- and stronger -- proof (the durable marker).
func _the_atomic_write(seed_value: int, data: Dictionary, format: String) -> RefCounted:
	var target: String = _run_path(seed_value)
	var rec: Dictionary = _recover_startup_state(target, seed_value)
	if not rec.ok:
		return _error(rec.error_code, "unknown", rec.detail)
	var seed_pre: RefCounted = _validate_seed_consistency(seed_value, data)
	if seed_pre.is_error():
		return seed_pre
	if format == "v5":
		var shape_v5: Dictionary = SaveSchemaV5Script.validate_shape(data)
		if not bool(shape_v5.get("success", false)):
			var r5: RefCounted = _error(
				SaveLoadResultScript.ERROR_V4_VALIDATION_FAILED, "v5",
				"v5 DTO failed validation before write")
			for d in shape_v5.get("diagnostics", []):
				r5.add_diagnostic(d)
			return r5
		# The semantic gate runs BEFORE the write, exactly like the v4
		# branch. Without it the gate would fire only in
		# _post_commit_validate, i.e. AFTER the atomic swap: on a fresh
		# slot the invalid file would stay on disk under the target and
		# the slot would become unrecoverable.
		var semantic_v5: Dictionary = RunDomainSemanticValidatorScript.validate(data)
		if not bool(semantic_v5.get("success", false)):
			var rs5: RefCounted = _error(
				SaveLoadResultScript.ERROR_V4_VALIDATION_FAILED, "v5",
				"v5 DTO failed the semantic validation before write")
			for d in semantic_v5.get("diagnostics", []):
				rs5.add_diagnostic(d)
			return rs5
	else:
		var v: Dictionary = MigratorScript.validate(data)
		if not bool(v.get("success", false)):
			var r: RefCounted = _error(SaveLoadResultScript.ERROR_V4_VALIDATION_FAILED, "v4",
				"v4 DTO failed validation before write")
			for d in v.get("diagnostics", []):
				r.add_diagnostic(d)
			return r
	var temp: String = target + TEMP_SUFFIX
	var bytes: PackedByteArray = serialize_canonical_bytes(data)
	if not _ops.write_bytes_and_flush(temp, bytes):
		return _error(SaveLoadResultScript.ERROR_TEMP_WRITE_FAILED, format,
			"failed to write temp %s file: %s" % [format, temp])
	if not _verify_temp(temp, bytes):
		_safe_remove(temp)
		return _error(SaveLoadResultScript.ERROR_TEMP_WRITE_FAILED, format,
			"temp %s file failed verification after write" % format)
	if not _commit_verified_temp(temp, target, seed_value):
		return _error(SaveLoadResultScript.ERROR_ATOMIC_REPLACE_FAILED, format,
			"commit swap failed: %s" % target)
	# The counter moves ONLY where the checkpoint actually lands.
	#
	# H-01: the increment used to sit BEFORE the temp write, so a
	# failed save inflated the counter of successful saves. The
	# counter is the observable that the RI-09 and the RI-10 suites
	# use for "no checkpoint was written", so it must move exactly
	# once per COMMITTED checkpoint and never for a failed one.
	#
	# `_commit_verified_temp()` is the whole transaction: the swap, the
	# post-commit validation and the cleanup of the previous
	# generation. A single successful `rename()` is not a committed
	# checkpoint.
	_save_count += 1
	var ok: RefCounted = SaveLoadResultScript.ok()
	ok.source_format = format
	ok.source_path = target
	ok.data = data.duplicate(true)
	return ok


## Backup policy: the legacy backup is created exactly once per
## run file. An existing legacy-v1 backup is never overwritten.
## The repository never auto-repairs or auto-overwrites an immutable
## legacy backup.
func ensure_legacy_backup(legacy_path: String) -> int:
	# Three statuses: BACKUP_OK / BACKUP_INVALID / BACKUP_CONFLICT.
	const BACKUP_OK: int = 0
	const BACKUP_INVALID: int = 1
	const BACKUP_CONFLICT: int = 2
	var backup_path: String = legacy_path + BACKUP_SUFFIX
	if not _ops.exists(backup_path):
		return _create_backup(legacy_path, backup_path)
	return _verify_existing_backup(legacy_path, backup_path)


# ---------------------------------------------------------------------------
# Wire format (single canonical helper)
# ---------------------------------------------------------------------------

## Serializes a canonical DTO to its on-disk byte form.
##
## The marker follows the schema version of the DTO, so a v5
## checkpoint is written with the v5 marker and is detected as v5.
##
## The serialization is BYTE-STABLE: the top-level keys are emitted in
## the canonical schema order, and the nested keys are emitted in
## sorted order. Two semantically identical checkpoints therefore
## serialize identically — the bytes never depend on the Dictionary
## iteration order, the filesystem listing order or an object
## identity.
static func serialize_canonical_bytes(data: Dictionary) -> PackedByteArray:
	# The top-level keys are emitted in the canonical schema order, so
	# the bytes never depend on the Dictionary insertion order.
	var ordered: Dictionary = {}
	for key in canonical_top_level_keys(data):
		ordered[key] = data[key]
	# The map snapshot is canonicalized: the node list is emitted in
	# ascending id order, so the bytes never depend on the insertion
	# order of the nodes.
	if ordered.has("map"):
		ordered["map"] = _canonicalize_map_snapshot(ordered["map"])
	# The NESTED dictionaries are emitted with sorted keys. The top
	# level keeps the schema order, so the nested pass must not touch
	# it.
	var safe: Variant = _to_json_safe_nested(ordered, 0)
	var body: String = JSON.stringify(safe, "", true)
	return (schema_marker_for(data) + "\n" + body).to_utf8_buffer()


## The canonical key order of a top-level DTO.
##
## The schema order is used for a canonical DTO; for anything else the
## keys are sorted, so the bytes stay deterministic.
static func canonical_top_level_keys(data: Dictionary) -> Array:
	var order: Array = []
	if int(data.get("schema_version", 0)) == SCHEMA_V5:
		order = SaveSchemaV5Script.TOP_LEVEL_KEYS
	else:
		order = SaveSchemaV4Script.TOP_LEVEL_KEYS
	var out: Array = []
	for key in order:
		if data.has(key):
			out.append(key)
	# Any key the schema does not know about is appended in sorted
	# order, so an extension cannot break the determinism.
	var extra: Array = []
	for key in data.keys():
		if not (key in out):
			extra.append(key)
	extra.sort()
	for key in extra:
		out.append(key)
	return out


## The file marker of a canonical DTO.
static func schema_marker_for(data: Dictionary) -> String:
	if int(data.get("schema_version", 0)) == SCHEMA_V5:
		return SCHEMA_MARKER_V5
	return SCHEMA_MARKER


static func _to_json_safe(value: Variant) -> Variant:
	return _to_json_safe_nested(value, 1)


## Converts a value into its JSON-safe form.
##
## A nested dictionary is emitted with SORTED keys, so its bytes never
## depend on its insertion order. The top level is exempt: it keeps the
## canonical schema order, which is emitted by the caller.
static func _to_json_safe_nested(value: Variant, depth: int) -> Variant:
	if value is Array:
		var out: Array = []
		for v in value:
			out.append(_to_json_safe_nested(v, depth + 1))
		return out
	if value is Dictionary:
		var d: Dictionary = {}
		var keys: Array = value.keys()
		# The top level (depth 0) keeps the canonical schema order; every
		# nested dictionary uses the sorted order.
		if depth > 0:
			keys.sort()
		for k in keys:
			d[String(k)] = _to_json_safe_nested(value[k], depth + 1)
		return d
	return value


## Canonicalizes the map snapshot before it is serialized.
##
## The node list is emitted in ascending id order and every id list is
## sorted, so two graphs that differ only in their insertion order
## produce the same bytes.
static func _canonicalize_map_snapshot(value: Variant) -> Variant:
	if not (value is Dictionary):
		return value
	var source: Dictionary = value
	# An EMPTY map snapshot means "no map was captured". It must stay
	# empty: a partially filled snapshot would look like a map with a
	# missing field and the restore would reject it.
	if source.is_empty():
		return {} as Dictionary
	var out: Dictionary = {}
	for key in source.keys():
		if key != "nodes":
			out[key] = source[key]
	var raw_nodes: Variant = source.get("nodes", [])
	if not (raw_nodes is Array):
		out["nodes"] = []
		return out
	var nodes: Array = []
	for entry in raw_nodes as Array:
		if not (entry is Dictionary):
			continue
		var d: Dictionary = entry
		nodes.append({
			"id": int(d.get("id", -1)),
			"type": int(d.get("type", 0)),
			"depth": int(d.get("depth", 0)),
			"parent_ids": _sorted_ints(d.get("parent_ids", [])),
			"child_ids": _sorted_ints(d.get("child_ids", [])),
			"visited": bool(d.get("visited", false)),
			"available": bool(d.get("available", false)),
		})
	nodes.sort_custom(func(a, b) -> bool:
		return int((a as Dictionary)["id"]) < int((b as Dictionary)["id"]))
	out["nodes"] = nodes
	return out


## Returns a sorted Array of ints.
static func _sorted_ints(source: Variant) -> Array:
	var out: Array = []
	if not (source is Array):
		return out
	for v in source as Array:
		out.append(int(v))
	out.sort()
	return out


# ---------------------------------------------------------------------------
# Wire normalization
# ---------------------------------------------------------------------------

## Wire-normalises a JSON-parsed v5 checkpoint.
##
## The keys are emitted in the canonical schema order, so the
## normalised Dictionary is byte-stable for the same checkpoint. The
## integer fields are coerced back from the JSON floats.
static func _normalize_wire_v5(parsed: Dictionary) -> Dictionary:
	var out: Dictionary = {}
	for key in SaveSchemaV5Script.TOP_LEVEL_KEYS:
		if parsed.has(key):
			out[key] = parsed[key]
	# A0.2.1: the defaults for an OLD v5 file.
	#
	# The old file has none of the three A0.2 fields. The canonical DTO
	# requires them, so the normaliser -- the single place that turns a
	# PARSED file into the canonical DTO -- applies the documented
	# defaults. Without this the old save would fail the shape gate and
	# stop loading.
	#
	# The default pending transaction is a FRESH dictionary: a shared
	# mutable default would leak the contents of one DTO into another.
	if not out.has("run_instance_id"):
		out["run_instance_id"] = SaveSchemaV5Script.DEFAULT_RUN_INSTANCE_ID
	if not out.has("run_status"):
		out["run_status"] = SaveSchemaV5Script.DEFAULT_RUN_STATUS
	if not out.has("pending_txn"):
		out["pending_txn"] = SaveSchemaV5Script.default_pending_txn()
	for key in SaveSchemaV5Script.INTEGER_FIELDS:
		if out.has(key):
			var r: Dictionary = SaveSchemaV5Script._wire_int(out[key])
			if not r.ok:
				return {}
			out[key] = r.value
	# The PRNG machine state is a lossless decimal string, NOT a JSON
	# number: a double cannot hold the low bits of a 64-bit state.
	if out.has("rng"):
		var rng_value: Variant = out["rng"]
		if not (rng_value is Dictionary):
			return {}
		var rng_out: Dictionary = rng_value as Dictionary
		if rng_out.has("state"):
			var raw_state: Variant = rng_out["state"]
			var decoded_state: Dictionary = SaveSchemaV5Script.decode_int64(raw_state)
			if not bool(decoded_state.get("ok", false)):
				return {}
			rng_out["state"] = SaveSchemaV5Script.encode_int64(
				int(decoded_state.get("value", 0)))
		out["rng"] = rng_out
	# The nested unit integers must be coerced back from the JSON
	# floats, exactly like the v4 normalizer does. Without this the
	# canonical DTO would carry floats in the unit fields, and the
	# strict semantic gate would reject a LEGITIMATE checkpoint.
	if out.has("units"):
		var units_value: Variant = out["units"]
		if not (units_value is Array):
			return {}
		var normalized_units: Array = []
		for u in units_value:
			if not (u is Dictionary):
				return {}
			var nu: Dictionary = (u as Dictionary).duplicate()
			for k in UNIT_INTEGER_FIELDS:
				if nu.has(k):
					var r2: Dictionary = SaveSchemaV5Script._wire_int(nu[k])
					if not bool(r2.get("ok", false)):
						return {}
					nu[k] = r2.get("value", 0)
			normalized_units.append(nu)
		out["units"] = normalized_units
	# A0.2.1: the pending transaction's target holds NUMBERS, and a JSON
	# parser returns them as floats. The wire normalisation coerces them
	# back, exactly like the other integer fields.
	if out.has("pending_txn"):
		var thePendingValue: Variant = out["pending_txn"]
		if not (thePendingValue is Dictionary):
			return {}
		var thePending: Dictionary = thePendingValue
		if thePending.has("target"):
			var theTargetValue: Variant = thePending["target"]
			if not (theTargetValue is Dictionary):
				return {}
			var theTarget: Dictionary = theTargetValue
			for theTargetKey in theTarget.keys():
				if theTargetKey == "unlocked_units":
					continue
				var theTargetItem: Variant = theTarget[theTargetKey]
				if theTargetItem is float and is_equal_approx(
						theTargetItem, round(theTargetItem)):
					theTarget[theTargetKey] = int(round(theTargetItem))
			thePending["target"] = theTarget
		out["pending_txn"] = thePending
	if out.has("encounter_visited_ids"):
		var ids: Variant = out["encounter_visited_ids"]
		if not (ids is Array):
			return {}
		var normalized_ids: Array = []
		for v in (ids as Array):
			var r3: Dictionary = SaveSchemaV5Script._wire_int(v)
			if not bool(r3.get("ok", false)):
				return {}
			normalized_ids.append(r3.get("value", 0))
		out["encounter_visited_ids"] = normalized_ids
	return out


static func _normalize_wire_static(parsed: Dictionary) -> Dictionary:
	# Wire-normalise a JSON-parsed Dictionary. JSON.parse_string
	# returns integral numbers as floats; we coerce integral floats
	# back to ints and reject the rest. See _normalize_wire for the
	# legacy instance-method form which delegates here.
	var out: Dictionary = parsed.duplicate(true)
	for key in SaveSchemaV4Script.TOP_LEVEL_KEYS:
		if parsed.has(key):
			out[key] = parsed[key]
	for key in INTEGER_FIELDS:
		if out.has(key):
			var r: Dictionary = SaveSchemaV4Script._wire_int(out[key])
			if not r.ok:
				return {}
			out[key] = r.value
	if out.has("units"):
		var units_value: Variant = out["units"]
		if not (units_value is Array):
			return {}
		var normalized_units: Array = []
		for u in units_value:
			if not (u is Dictionary):
				return {}
			var nu: Dictionary = (u as Dictionary).duplicate()
			for k in UNIT_INTEGER_FIELDS:
				if nu.has(k):
					var r2: Dictionary = SaveSchemaV4Script._wire_int(nu[k])
					if not r2.ok:
						return {}
					nu[k] = r2.value
			normalized_units.append(nu)
		out["units"] = normalized_units
	if out.has("encounter_visited_ids"):
		var ids: Variant = out["encounter_visited_ids"]
		if not (ids is Array):
			return {}
		var normalized_ids: Array = []
		for v in (ids as Array):
			var r3: Dictionary = SaveSchemaV4Script._wire_int(v)
			if not r3.ok:
				return {}
			normalized_ids.append(r3.value)
		out["encounter_visited_ids"] = normalized_ids
	return out


func _normalize_wire(parsed: Dictionary) -> Dictionary:
	var out: Dictionary = {}
	for key in SaveSchemaV4Script.TOP_LEVEL_KEYS:
		if parsed.has(key):
			out[key] = parsed[key]
	for key in INTEGER_FIELDS:
		if out.has(key):
			var r: Dictionary = SaveSchemaV4Script._wire_int(out[key])
			if not r.ok:
				return {}
			out[key] = r.value
	if out.has("units"):
		var units_value: Variant = out["units"]
		if not (units_value is Array):
			return {}
		var normalized_units: Array = []
		for u in units_value:
			if not (u is Dictionary):
				return {}
			var nu: Dictionary = (u as Dictionary).duplicate()
			for k in UNIT_INTEGER_FIELDS:
				if nu.has(k):
					var r2: Dictionary = SaveSchemaV4Script._wire_int(nu[k])
					if not r2.ok:
						return {}
					nu[k] = r2.value
			normalized_units.append(nu)
		out["units"] = normalized_units
	if out.has("encounter_visited_ids"):
		var ids: Variant = out["encounter_visited_ids"]
		if not (ids is Array):
			return {}
		var normalized_ids: Array = []
		for v in (ids as Array):
			var r3: Dictionary = SaveSchemaV4Script._wire_int(v)
			if not r3.ok:
				return {}
			normalized_ids.append(r3.value)
		out["encounter_visited_ids"] = normalized_ids
	# Opaque dictionaries (shop, map, rewards, meta_modifiers) are not
	# numeric-domain normalized.
	return out


# ---------------------------------------------------------------------------
# Format detection (wire-aware schema_version)
# ---------------------------------------------------------------------------

func _detect_format(text: PackedByteArray) -> Dictionary:
	var s: String = text.get_string_from_utf8()
	if s.begins_with(SCHEMA_MARKER_V5):
		return _detect_canonical(s, SCHEMA_MARKER_V5, "v5")
	if not s.begins_with(SCHEMA_MARKER):
		if s.begins_with("[gd_resource") and _has_legacy_v1_structural_keys(s):
			return {"format": "legacy_v1_candidate"}
		return {"format": "unknown"}
	return _detect_canonical(s, SCHEMA_MARKER, "v4")


## Parses the body of a canonical save file and identifies its schema.
##
## `format` is the expected schema family ("v4" or "v5"); a file
## whose schema_version does not match the marker is reported as
## unsupported, exactly like before.
func _detect_canonical(s: String, marker: String, format: String) -> Dictionary:
	var nl: int = s.find("\n")
	var body: String = s.substr(nl + 1, s.length() - (nl + 1))
	var parsed: Variant = _the_parse_quiet(body)
	if not (parsed is Dictionary):
		return {"format": "corrupt_" + format, "reason": "bad_json"}
	if not parsed.has("schema_version"):
		return {"format": "corrupt_" + format, "reason": "missing_schema_version"}
	var raw_schema: Variant = parsed["schema_version"]
	var schema_result: Dictionary = SaveSchemaV4Script._wire_int(raw_schema)
	if not schema_result.ok:
		return {"format": "corrupt_" + format, "reason": "schema_version_invalid_wire_type"}
	var schema: int = schema_result.value
	var expected: int = SCHEMA_V4 if format == "v4" else SCHEMA_V5
	if schema != expected:
		return {"format": "unsupported_schema", "schema_version": schema}
	return {"format": format, "parsed": parsed}


## Generic tres / legacy line parser. Splits the bytes by newline
## (with allow_empty=false so trailing CR/LF doesn't produce a
## spurious blank line), then for each line looks for an exact
## "key = value" pair. Returns {ok: bool, value: int} so callers
## can compare against an expected integer without substring traps.
## "seed = 9001" must NOT match expected_seed = 90010; the parser
## reads the integer to the first non-digit, ignoring trailing
## digits that follow a non-digit character.
static func _legacy_int_field(s: String, key: String) -> Dictionary:
	for line in s.split("\n", false):
		var stripped: String = line.strip_edges()
		var eq: int = stripped.find("=")
		if eq < 0:
			continue
		if stripped.substr(0, eq).strip_edges() != key:
			continue
		var raw: String = stripped.substr(eq + 1).strip_edges()
		if not raw.is_valid_int():
			return {"ok": false}
		return {"ok": true, "value": int(raw)}
	return {"ok": false}


static func _legacy_has_field(s: String, key: String) -> bool:
	for line in s.split("\n", false):
		var stripped: String = line.strip_edges()
		var eq: int = stripped.find("=")
		if eq < 0:
			continue
		if stripped.substr(0, eq).strip_edges() == key:
			return true
	return false


static func _has_legacy_v1_structural_keys(s: String) -> bool:
	# A tres is a legacy v1 candidate iff:
	#   - begins with [gd_resource
	#   - contains required structural keys
	#   - has exact version = 1 (TYPE_INT, not the substring "version = 10")
	#   - has NO schema_version key
	if not s.begins_with("[gd_resource"):
		return false
	for key in ["player_unit_ids", "unit_states"]:
		if not _legacy_has_field(s, key):
			return false
	var v: Dictionary = _legacy_int_field(s, "version")
	if not bool(v.get("ok", false)) or int(v.get("value", -1)) != 1:
		return false
	if _legacy_has_field(s, "schema_version"):
		return false
	return true


# ---------------------------------------------------------------------------
# v4 load (post-normalization)
# ---------------------------------------------------------------------------

func _load_v4_canonical(parsed: Dictionary, path: String, seed_value: int) -> RefCounted:
	# Seed/run_id consistency check.
	if int(parsed.get("seed", -2)) != seed_value:
		return _error(SaveLoadResultScript.ERROR_V4_VALIDATION_FAILED, "v4",
			"v4 file seed does not match expected seed: file=%s expected=%d" % [parsed.get("seed"), seed_value])
	var expected_run_id: String = "run_%d" % seed_value
	if String(parsed.get("run_id", "")) != expected_run_id:
		return _error(SaveLoadResultScript.ERROR_V4_VALIDATION_FAILED, "v4",
			"v4 file run_id does not match: file=%s expected=%s" % [parsed.get("run_id"), expected_run_id])
	var v: Dictionary = MigratorScript.validate(parsed)
	if not bool(v.get("success", false)):
		var r: RefCounted = _error(SaveLoadResultScript.ERROR_V4_VALIDATION_FAILED, "v4",
			"v4 file failed validation")
		for d in v.get("diagnostics", []):
			r.add_diagnostic(d)
		return r
	var ok: RefCounted = SaveLoadResultScript.ok()
	ok.source_format = "v4"
	ok.source_path = path
	ok.data = parsed.duplicate(true)
	return ok


## Loads and validates a canonical v5 checkpoint.
##
## The v5 path mirrors the v4 path exactly: the seed / run_id
## consistency check and the shape validation happen BEFORE the data
## is handed out, and a failure never returns partial data.
func _load_v5_canonical(parsed: Dictionary, path: String, seed_value: int) -> RefCounted:
	if int(parsed.get("seed", -2)) != seed_value:
		return _error(SaveLoadResultScript.ERROR_V4_VALIDATION_FAILED, "v5",
			"v5 file seed does not match expected seed: file=%s expected=%d" % [parsed.get("seed"), seed_value])
	var expected_run_id: String = "run_%d" % seed_value
	if String(parsed.get("run_id", "")) != expected_run_id:
		return _error(SaveLoadResultScript.ERROR_V4_VALIDATION_FAILED, "v5",
			"v5 file run_id does not match: file=%s expected=%s" % [parsed.get("run_id"), expected_run_id])
	var shape: Dictionary = SaveSchemaV5Script.validate_shape(parsed)
	if not bool(shape.get("success", false)):
		var r: RefCounted = _error(SaveLoadResultScript.ERROR_V4_VALIDATION_FAILED, "v5",
			"v5 file failed validation")
		for d in shape.get("diagnostics", []):
			r.add_diagnostic(d)
		return r
	# The semantic gate runs here too, exactly like on the v4 load
	# path. The repository must not hand out a semantically invalid
	# checkpoint as a valid, loadable save: the mapper gates as a
	# backstop, but every other caller of the public facade would get
	# an unchecked DTO.
	var semantic: Dictionary = RunDomainSemanticValidatorScript.validate(parsed)
	if not bool(semantic.get("success", false)):
		var rs: RefCounted = _error(SaveLoadResultScript.ERROR_V4_VALIDATION_FAILED, "v5",
			"v5 file failed the semantic validation")
		for d in semantic.get("diagnostics", []):
			rs.add_diagnostic(d)
		return rs
	var ok: RefCounted = SaveLoadResultScript.ok()
	ok.source_format = "v5"
	ok.source_path = path
	ok.data = parsed.duplicate(true)
	return ok


# ---------------------------------------------------------------------------
# Legacy v1 load + migrate
# ---------------------------------------------------------------------------

func _load_legacy_and_migrate(legacy_path: String, seed_value: int) -> RefCounted:
	# Step 1: capture bytes before load(); the production loader must
	# not mutate the on-disk legacy file.
	var legacy_bytes_before: PackedByteArray = _ops.read_bytes(legacy_path)
	var legacy_res: Resource = load(legacy_path)
	if legacy_res == null:
		return _error(SaveLoadResultScript.ERROR_LEGACY_LOAD_FAILED, "legacy_v1",
			"failed to load legacy resource: %s" % legacy_path)
	var legacy_bytes_after: PackedByteArray = _ops.read_bytes(legacy_path)
	if legacy_bytes_before != legacy_bytes_after:
		return _error(SaveLoadResultScript.ERROR_CORRUPT_INPUT, "legacy_v1",
			"legacy loader mutated the file; refusing to migrate")
	var mig: Dictionary = MigratorScript.migrate_run(legacy_res)
	if not bool(mig.get("success", false)):
		var r3: RefCounted = _error(SaveLoadResultScript.ERROR_LEGACY_MIGRATION_FAILED, "legacy_v1",
			"migrator returned failure")
		for d in mig.get("diagnostics", []):
			r3.add_diagnostic(d)
		return r3
	var v4_data: Dictionary = mig.get("data", {})
	var v: Dictionary = MigratorScript.validate(v4_data)
	if not bool(v.get("success", false)):
		var r4: RefCounted = _error(SaveLoadResultScript.ERROR_V4_VALIDATION_FAILED, "legacy_v1",
			"migrated v4 DTO failed validation")
		for d in v.get("diagnostics", []):
			r4.add_diagnostic(d)
		return r4
	# Write v4 temp, re-read and re-validate, then ensure backup,
	# then commit swap.
	var v4_temp: String = legacy_path + V4_TEMP_SUFFIX
	var v4_bytes: PackedByteArray = serialize_canonical_bytes(v4_data)
	if not _ops.write_bytes_and_flush(v4_temp, v4_bytes):
		return _error(SaveLoadResultScript.ERROR_TEMP_WRITE_FAILED, "legacy_v1",
			"failed to write v4 temp: %s" % v4_temp)
	var reloaded: Dictionary = _read_dict_text(v4_temp)
	if reloaded.is_empty():
		return _error(SaveLoadResultScript.ERROR_TEMP_RELOAD_FAILED, "legacy_v1",
			"failed to re-read v4 temp: %s" % v4_temp)
	var normalized: Dictionary = _normalize_wire(reloaded)
	if normalized.is_empty():
		return _error(SaveLoadResultScript.ERROR_TEMP_VALIDATION_FAILED, "legacy_v1",
			"re-read v4 temp failed wire normalization")
	var tv: Dictionary = MigratorScript.validate(normalized)
	if not bool(tv.get("success", false)):
		return _error(SaveLoadResultScript.ERROR_TEMP_VALIDATION_FAILED, "legacy_v1",
			"re-read v4 temp failed validation")
	# Immutable legacy backup (always; even on commit failure later
	# the legacy bytes are preserved on disk).
	var backup_status: int = ensure_legacy_backup(legacy_path)
	if backup_status != 0:  # BACKUP_OK == 0
		var code: int = SaveLoadResultScript.ERROR_BACKUP_INVALID
		if backup_status == 2:
			code = SaveLoadResultScript.ERROR_BACKUP_CONFLICT
		return _error(code, "legacy_v1",
			"legacy backup status: %d" % backup_status)
	var backup_path: String = legacy_path + BACKUP_SUFFIX
	# Commit swap: legacy -> commit-old, then v4 temp -> target.
	if not _commit_verified_temp(v4_temp, legacy_path, seed_value):
		_safe_remove(v4_temp)
		return _error(SaveLoadResultScript.ERROR_ATOMIC_REPLACE_FAILED, "legacy_v1",
			"commit swap failed during legacy migration")
	# After successful commit, no commit-old or v4-temp remains.
	var _migration_count_local: int = _migration_count
	_migration_count_local += 1
	_migration_count = _migration_count_local
	var ok: RefCounted = SaveLoadResultScript.ok()
	ok.source_format = "v4"
	ok.source_path = legacy_path
	ok.migrated = true
	ok.backup_path = backup_path
	ok.data = normalized.duplicate(true)
	for d in mig.get("diagnostics", []):
		ok.add_diagnostic(d)
	return ok


# ---------------------------------------------------------------------------
# Backup protocol
# ---------------------------------------------------------------------------

func _create_backup(legacy_path: String, backup_path: String) -> int:
	var tmp: String = backup_path + BACKUP_TEMP_SUFFIX
	var bytes: PackedByteArray = _ops.read_bytes(legacy_path)
	if bytes.is_empty():
		return 1  # BACKUP_INVALID
	if not _ops.write_bytes_and_flush(tmp, bytes):
		return 1
	if _ops.sha256(tmp) != _ops.sha256(legacy_path):
		_safe_remove(tmp)
		return 1
	if not _ops.rename(tmp, backup_path):
		return 1
	return _post_create_verify_backup(legacy_path, backup_path)


func _post_create_verify_backup(legacy_path: String, backup_path: String) -> int:
	var source_sha: String = _ops.sha256(legacy_path)
	var backup_sha: String = _ops.sha256(backup_path)
	if source_sha == "" or backup_sha == "":
		_safe_remove(backup_path)
		return 1
	if source_sha != backup_sha:
		_safe_remove(backup_path)
		return 1
	if not _is_structurally_valid_legacy_v1(backup_path):
		_safe_remove(backup_path)
		return 1
	return 0


func _verify_existing_backup(legacy_path: String, backup_path: String) -> int:
	var backup_sha: String = _ops.sha256(backup_path)
	if backup_sha == "":
		return 1
	var source_sha: String = _ops.sha256(legacy_path)
	if source_sha == "":
		return 1
	if not _is_structurally_valid_legacy_v1(backup_path):
		return 1
	if backup_sha != source_sha:
		return 2  # BACKUP_CONFLICT
	return 0  # BACKUP_OK


## Structural validation for legacy backup paths (`.bak`). Reads
## raw bytes; does not rely on ResourceLoader accepting `.bak`. The
## rules are exactly the detector's rules: a tres is structurally
## valid legacy v1 iff it has [gd_resource], required keys,
## exact version = 1, and no schema_version. One parser, three
## callers.
func _is_structurally_valid_legacy_v1(path: String) -> bool:
	var bytes: PackedByteArray = _ops.read_bytes(path)
	if bytes.is_empty():
		return false
	var s: String = bytes.get_string_from_utf8()
	return _has_legacy_v1_structural_keys(s)


# ---------------------------------------------------------------------------
# Recovery state machine (single entry, used by both load and save)
# ---------------------------------------------------------------------------

func _recover_startup_state(target: String, expected_seed: int) -> Dictionary:
	var commit_old: String = target + COMMIT_OLD_SUFFIX
	var target_present: bool = _ops.exists(target)
	var commit_old_present: bool = _ops.exists(commit_old)

	# 1) target missing + valid commit-old -> restore.
	if not target_present and commit_old_present:
		var v1: Dictionary = _is_valid_recoverable_run(commit_old, expected_seed)
		if v1.valid:
			if not _ops.rename(commit_old, target):
				return {"ok": false, "error_code": SaveLoadResultScript.ERROR_IO,
						"detail": "failed to restore commit-old"}
			return {"ok": true}
		return {"ok": false, "error_code": SaveLoadResultScript.ERROR_BACKUP_INVALID,
				"detail": "stale commit-old is unrecoverable"}

	# 2) target valid + commit-old exists -> target authoritative, remove stale.
	if target_present and commit_old_present:
		var v_target: Dictionary = _is_valid_recoverable_run(target, expected_seed)
		if v_target.valid:
			# The postcondition "commit-old MUST NOT exist" requires a
			# successful remove. If remove fails, do not report a
			# successful recovery.
			if not _ops.remove(commit_old):
				return {"ok": false, "error_code": SaveLoadResultScript.ERROR_IO,
						"detail": "failed to remove stale commit-old"}
			return {"ok": true}
		var v_commit: Dictionary = _is_valid_recoverable_run(commit_old, expected_seed)
		if v_commit.valid:
			# Preserve invalid target for diagnostics.
			var stamp: int = Time.get_ticks_msec()
			var invalid_marker: String = "%s.invalid.%d" % [target, stamp]
			_ops.rename(target, invalid_marker)
			if not _ops.rename(commit_old, target):
				return {"ok": false, "error_code": SaveLoadResultScript.ERROR_IO,
						"detail": "failed to restore commit-old"}
			return {"ok": true}
		# both invalid -> controlled recovery error, destroy nothing.
		return {"ok": false, "error_code": SaveLoadResultScript.ERROR_CORRUPT_INPUT,
				"detail": "both target and commit-old are invalid"}

	# 3) target valid + no commit-old -> recovery says OK; format
	# detection downstream decides what to do with the bytes.
	if target_present and not commit_old_present:
		return {"ok": true}

	# 4) target missing + invalid commit-old -> controlled recovery error.
	if not target_present and commit_old_present:
		return {"ok": false, "error_code": SaveLoadResultScript.ERROR_BACKUP_INVALID,
				"detail": "stale commit-old is unrecoverable"}

	# 5) neither present -> nothing to recover; downstream returns missing.
	return {"ok": true}


## The QUIET JSON parse.
##
## `JSON.parse_string` PRINTS the parse error to the log. A corrupt
## checkpoint is a CONTROLLED refusal in this stage, not a crash, so the
## engine's error line would make a handled refusal look like a failure
## of the whole run -- and it fails every strict suite runner that
## treats an unexpected `ERROR:` line as a suite failure.
##
## The error code is returned instead and the CALLER decides: `null`
## means "not parseable", and every caller of this helper treats that
## as a refusal. The verdict is the only thing that is reported.
func _the_parse_quiet(p_body: String) -> Variant:
	var theJson: JSON = JSON.new()
	if theJson.parse(p_body) != OK:
		return null
	return theJson.data


func _is_valid_recoverable_run(path: String, expected_seed: int) -> Dictionary:
	var bytes: PackedByteArray = _ops.read_bytes(path)
	if bytes.is_empty():
		return {"valid": false}
	var s: String = bytes.get_string_from_utf8()
	# v4 path: run the strict gate. Recoverable means the file is
	# genuinely usable for the slot, not just shape-recognisable.
	if s.begins_with(SCHEMA_MARKER_V5):
		var parsed_v5: Variant = _the_parse_quiet(
			s.substr(SCHEMA_MARKER_V5.length() + 1))
		if not (parsed_v5 is Dictionary):
			return {"valid": false, "reason": "corrupt_v5"}
		var gate_v5: Dictionary = _strictly_valid_v5(parsed_v5, expected_seed)
		if not bool(gate_v5.get("valid", false)):
			return {"valid": false, "reason": "strict_validation_failed"}
		return {"valid": true, "format": "v5"}
	if s.begins_with(SCHEMA_MARKER):
		var parsed_v: Variant = _the_parse_quiet(
			s.substr(SCHEMA_MARKER.length() + 1))
		if not (parsed_v is Dictionary):
			return {"valid": false, "reason": "corrupt_v4"}
		var gate: Dictionary = _strictly_valid_v4(parsed_v, expected_seed)
		if not bool(gate.get("valid", false)):
			return {"valid": false, "reason": "strict_validation_failed"}
		return {"valid": true, "format": "v4"}
		# legacy v1 path: bytes-only structural check. ResourceLoader is
		# NOT invoked here because it caches ext-resources and can mutate
	# unrelated loads later in the same process. The legacy loader
	# performs the actual seed match at load time.
	if _is_structurally_valid_legacy_v1(path):
		# A .tres file is recoverable only if its seed line matches
		# the expected slot. A mismatched-seed legacy file is NOT
		# recoverable for that slot.
		if not _legacy_seed_matches(path, expected_seed):
			return {"valid": false, "reason": "legacy_seed_mismatch"}
		return {"valid": true, "format": "legacy_v1"}
	return {"valid": false}


## Strict gate used by both recovery and post-commit validation:
## validates that the parsed JSON Dictionary is a real, semantically
## correct v4 DTO for the slot. Returns the normalised DTO on
## success so callers don't have to repeat the work.
## Slot-aware strict gate. Validates that the parsed JSON Dictionary
## is a real, semantically correct v4 DTO for the SPECIFIC slot
## identified by expected_seed. Returns the normalised DTO on
## success. Used by both recovery and post-commit validation so
## they cannot disagree.
##
## A file is slot-valid iff:
##   - shape validation passes (SaveSchemaV4.validate_shape)
##   - semantic validation passes (Migrator.validate)
##   - schema_version seed field == expected_seed
##   - run_id field == "run_<expected_seed>"
## The strict gate for a canonical v5 checkpoint.
##
## Mirrors `_strictly_valid_v4`: shape validation, the seed match and
## the canonical run_id. Used by both recovery and post-commit
## validation, so they cannot disagree.
static func _strictly_valid_v5(parsed: Dictionary, expected_seed: int) -> Dictionary:
	var normalised: Dictionary = _normalize_wire_v5(parsed)
	var shape: Dictionary = SaveSchemaV5Script.validate_shape(normalised)
	if not bool(shape.get("success", false)):
		return {"valid": false, "reason": "shape_validation_failed",
			"diagnostics": shape.get("diagnostics", [])}
	# The SEMANTIC gate: the unit and item collections must be
	# consistent. The v4 path has always had it; the v5 path must not
	# be weaker, or a malformed checkpoint would be accepted.
	var semantic: Dictionary = RunDomainSemanticValidatorScript.validate(normalised)
	if not bool(semantic.get("success", false)):
		return {"valid": false, "reason": "semantic_validation_failed",
			"diagnostics": semantic.get("diagnostics", [])}
	var sv: int = int(normalised.get("seed", -2))
	if sv != expected_seed:
		return {"valid": false, "reason": "seed_mismatch",
			"diagnostics": [MigrationDiagnostic.error(
				"seed_mismatch",
				"v5 seed %d does not match slot seed %d" % [sv, expected_seed],
				"seed")]}
	var expected_run_id: String = "run_%d" % expected_seed
	if String(normalised.get("run_id", "")) != expected_run_id:
		return {"valid": false, "reason": "run_id_mismatch",
			"diagnostics": [MigrationDiagnostic.error(
				"run_id_mismatch",
				"v5 run_id %s does not match %s"
					% [normalised.get("run_id"), expected_run_id],
				"run_id")]}
	return {"valid": true, "dto": normalised}


static func _strictly_valid_v4(parsed: Dictionary, expected_seed: int) -> Dictionary:
	var normalised: Dictionary = _normalize_wire_static(parsed)
	var shape: Dictionary = SaveSchemaV4Script.validate_shape(normalised)
	if not bool(shape.get("success", false)):
		return {"valid": false, "reason": "shape_validation_failed",
			"diagnostics": shape.get("diagnostics", [])}
	var mig: Dictionary = MigratorScript.validate(normalised)
	if not bool(mig.get("success", false)):
		return {"valid": false, "reason": "semantic_validation_failed",
			"diagnostics": mig.get("diagnostics", [])}
	var sv: int = int(normalised.get("seed", -2))
	if sv != expected_seed:
		return {"valid": false, "reason": "seed_mismatch",
			"diagnostics": [MigrationDiagnostic.error(
				"seed_mismatch",
				"v4 seed %d does not match slot seed %d" % [sv, expected_seed],
				str(expected_seed))]}
	var expected_run_id: String = "run_%d" % expected_seed
	var actual_run_id: String = String(normalised.get("run_id", ""))
	if actual_run_id != expected_run_id:
		return {"valid": false, "reason": "run_id_mismatch",
			"diagnostics": [MigrationDiagnostic.error(
				"run_id_mismatch",
				"v4 run_id %s does not match expected %s" % [actual_run_id, expected_run_id],
				expected_run_id)]}
	return {"valid": true, "data": normalised}


## Line-aware legacy seed match. A tres file's seed line is plain
## text and can be matched without invoking ResourceLoader. The
## parser reads the integer to the first non-digit so expected
## 9001 does NOT match "seed = 90010".
func _legacy_seed_matches(path: String, expected_seed: int) -> bool:
	var bytes: PackedByteArray = _ops.read_bytes(path)
	if bytes.is_empty():
		return false
	var s: String = bytes.get_string_from_utf8()
	var v: Dictionary = _legacy_int_field(s, "seed")
	return bool(v.get("ok", false)) and int(v.get("value", -1)) == expected_seed


# ---------------------------------------------------------------------------
# Commit protocol
# ---------------------------------------------------------------------------

func _commit_verified_temp(temp: String, target: String, seed_value: int) -> bool:
	var commit_old: String = target + COMMIT_OLD_SUFFIX

	if not _ops.exists(target):
		# Fresh save: no previous generation to preserve.
		if not _ops.rename(temp, target):
			return false
		if not _post_commit_validate(target, seed_value):
			# No previous generation exists, so there is nothing to roll
			# back to: the invalid file stays on disk under the target.
			# The next load_run() surfaces the recovery error for that
			# slot.
			#
			# This is why the v5 SAVE path runs the semantic gate BEFORE
			# the write: without it the invalid bytes would reach the
			# disk first and only be rejected here, after the swap.
			return false
		return true

	# Existing save: previous generation must be preserved.
	if _ops.exists(commit_old):
		# This must be impossible after a successful recovery.
		return false
	if not _ops.rename(target, commit_old):
		return false
	if not _ops.rename(temp, target):
		_ops.rename(commit_old, target)
		return false
	if not _post_commit_validate(target, seed_value):
		var stamp: int = Time.get_ticks_msec()
		_ops.rename(target, "%s.invalid.%d" % [target, stamp])
		_ops.rename(commit_old, target)
		return false
	if _ops.exists(commit_old):
		if not _ops.remove(commit_old):
			# Do not report a clean success while the recovery
			# invariant is violated.
			return false
	return true


func _post_commit_validate(target: String, expected_seed: int) -> bool:
	# Re-read target and verify it is a valid canonical file for the
	# specific slot. The slot-aware strict gate is used (wire
	# normalisation + validate_shape + Migrator.validate + seed +
	# run_id). Anything weaker would let a syntactically valid but
	# semantically broken JSON destroy the previous generation.
	#
	# Both schema versions are accepted: the marker decides which
	# strict gate runs.
	var bytes: PackedByteArray = _ops.read_bytes(target)
	if bytes.is_empty():
		return false
	var s: String = bytes.get_string_from_utf8()
	if s.begins_with(SCHEMA_MARKER_V5):
		var parsed_v5: Variant = _the_parse_quiet(
			s.substr(SCHEMA_MARKER_V5.length() + 1))
		if not (parsed_v5 is Dictionary):
			return false
		var gate_v5: Dictionary = _strictly_valid_v5(parsed_v5, expected_seed)
		return bool(gate_v5.get("valid", false))
	if not s.begins_with(SCHEMA_MARKER):
		return false
	var parsed: Variant = _the_parse_quiet(
		s.substr(SCHEMA_MARKER.length() + 1))
	if not (parsed is Dictionary):
		return false
	var gate: Dictionary = _strictly_valid_v4(parsed, expected_seed)
	return bool(gate.get("valid", false))


func _verify_temp(temp: String, expected_bytes: PackedByteArray) -> bool:
	var bytes: PackedByteArray = _ops.read_bytes(temp)
	if bytes.is_empty():
		return false
	if bytes != expected_bytes:
		return false
	# Re-read also: parse as JSON header to confirm format. Both
	# canonical markers are accepted.
	var s: String = bytes.get_string_from_utf8()
	var marker: String = ""
	if s.begins_with(SCHEMA_MARKER_V5):
		marker = SCHEMA_MARKER_V5
	elif s.begins_with(SCHEMA_MARKER):
		marker = SCHEMA_MARKER
	else:
		return false
	var nl: int = s.find("\n")
	var body: String = s.substr(nl + 1, s.length() - (nl + 1))
	var parsed: Variant = _the_parse_quiet(body)
	return parsed is Dictionary


# ---------------------------------------------------------------------------
# File I/O helpers
# ---------------------------------------------------------------------------

func _run_path(seed_value: int) -> String:
	return runs_dir + "run_%d.tres" % seed_value


## The number of successful writes this repository performed.
##
## It is the observable of the write COUNT: the outcome transaction
## must be ONE write, not two. A REJECTED write is not counted: the
## counter moves only where the checkpoint actually lands.
func get_save_count() -> int:
	return _save_count


## The seeds of the runs that are on the disk in THIS repository.
##
## H-08: the discovery path for the Continue flow. When the meta
## pointer is stale or zero, the committed checkpoint must still be
## findable -- through the SAME seam as the save and the load, so an
## injected repository sees its own runs and the production runs are
## not touched.
func list_saved_seeds() -> Array[int]:
	# R-07: this is the ONLY parser of the `run_<seed>.tres` format.
	# The service delegates to it, so the two parsers cannot drift.
	return list_saved_seeds_in(ProjectSettings.globalize_path(runs_dir))


## The seeds of the run files in the given directory.
##
## R-07: the single owner of the `run_<seed>.tres` format. The
## repository owns the FILE FORMAT and the service owns the PATHS, so
## the parser lives here and the service asks for it -- the service
## already preloads this script, and the reverse dependency would be
## a cycle.
##
## The result is SORTED, so the discovery order is deterministic.
static func list_saved_seeds_in(runs_dir_path: String) -> Array[int]:
	var seeds: Array[int] = []
	var dir: DirAccess = DirAccess.open(runs_dir_path)
	if dir == null:
		return seeds
	for fname in dir.get_files():
		if not fname.begins_with("run_") or not fname.ends_with(".tres"):
			continue
		# run_<seed>.tres -> seed (4 = "run_", .length()-9 = "-X.tres")
		var seed_str: String = fname.substr(4, fname.length() - 9)
		if seed_str.is_valid_int():
			seeds.append(int(seed_str))
	seeds.sort()
	return seeds


## Removes the run file of a finished run.
##
## The repository owns the run files, so the removal belongs here: the
## service façade reaches the production directory, and a test that
## injects a repository over a temporary directory must be able to
## remove the file the same way.
##
## Returns true when the file is gone (including when it was not
## there).
## Whether the slot of the given seed is occupied.
##
## A0.2.2: the check covers the generations the recovery could restore.
## The `.commit-old` is the authoritative generation when the target is
## missing -- the recovery restores it -- so a slot that only has a
## `.commit-old` is NOT free: a new run would write over it and the
## recovery would then restore the OLD generation over the new one.
##
## The temp and the legacy backup are NOT counted: they are not
## authoritative generations and the recovery never restores them.
## The path of the slot of the given seed.
##
## A0.2.2: the service's v1 façade writes through this path, so a test
## that redirects the runs tree gets its own path.
func run_path(seed_value: int) -> String:
	return _run_path(seed_value)


## Whether the slot of the given seed holds a checkpoint.
##
## A0.2.2: the target only -- the auxiliary generations are not
## checkpoints.
func has_run(seed_value: int) -> bool:
	if seed_value == 0:
		return false
	return _ops.exists(_run_path(seed_value))


func slot_is_occupied(seed_value: int) -> bool:
	if seed_value == 0:
		return true
	var path: String = _run_path(seed_value)
	if _ops.exists(path):
		return true
	return _ops.exists(path + COMMIT_OLD_SUFFIX)


## A0.2.3: the UNRESOLVED transaction of a slot, read from the disk.
##
## The probe is READ-ONLY by contract: it never recovers, never
## renames, never removes and never rewrites a generation. A probe
## that "fixed" the checkpoint it inspects would destroy the very
## evidence the guard exists to protect.
##
## The GENERATION AUTHORITY decides what is read, and it is the same
## rule the recovery uses (`_recover_startup_state`):
##
##   the target is VALID   -> the target is authoritative and the
##                            `.commit-old` is STALE (the recovery
##                            removes it): a transaction in the stale
##                            generation must NOT block
##   the target is MISSING -> the `.commit-old` is the RECOVERABLE
##                            generation: a transaction that survives
##                            only there is still unresolved
##   the target is CORRUPT -> the recovery would restore the
##                            `.commit-old`, so it counts too -- and
##                            the corrupt target itself is UNKNOWN
##
## It reports what the persisted bytes carry:
##
##   {"pending": false}          -- the slot carries no transaction
##   {"pending": true, "txn_id": String, "kind": String,
##    "target": Dictionary}      -- an unresolved transaction
##   {"pending": true, "txn_id": "", "kind": "",
##    "target": {}, "unreadable": true}
##                                 -- the slot could NOT be read
##
## The last shape is the FAIL-CLOSED one: an unreadable slot must
## never be reported as "no transaction", because that would turn a
## read failure into a permission to overwrite.
func pending_transaction(seed_value: int) -> Dictionary:
	if seed_value == 0:
		return {"pending": false}
	var path: String = _run_path(seed_value)
	var theCommitOld: String = path + COMMIT_OLD_SUFFIX
	var theTargetExists: bool = _ops.exists(path)
	var theCommitExists: bool = _ops.exists(theCommitOld)
	if not theTargetExists:
		if not theCommitExists:
			# No slot at all: nothing is unresolved.
			return {"pending": false}
		# The target is MISSING: the `.commit-old` is the RECOVERABLE
		# generation, so it decides.
		return _read_pending_of(theCommitOld)
	var theTarget: Dictionary = _read_pending_of(path)
	if not bool(theTarget.get("unreadable", false)):
		# The target is READABLE: it is the authoritative generation
		# and the `.commit-old` is stale (the recovery removes it). A
		# transaction in the stale generation must NOT block -- that
		# would freeze a healthy slot forever.
		return theTarget
	# The target is UNREADABLE. The gameplay layer is CONSERVATIVE:
	# every unknown state blocks, whatever the file layer thinks of
	# it. The gameplay layer decides whether an operation may RUN at
	# all, and an unknown state must not become a permission.
	theTarget["pending"] = true
	# The target is CORRUPT. The recovery would restore the
	# `.commit-old`, so the commit-old decides -- when it is readable.
	if not theCommitExists:
		# No fallback: the state is UNKNOWN, and unknown is not "no
		# transaction".
		return theTarget
	var theCommit: Dictionary = _read_pending_of(theCommitOld)
	if bool(theCommit.get("unreadable", false)):
		# Both generations are unreadable: the state is UNKNOWN.
		return theTarget
	return theCommit


## A0.2.3: the UNRESOLVED transactions of EVERY slot of this repository.
##
## A0.2.3 / INV-PEND-2: at most one unfinished meta transaction may
## exist in the system, so the guard must see the transaction in ANY
## slot -- not only in the slot of the current run.
##
## The scan covers the slots that exist ONLY as a `.commit-old`
## generation: `list_saved_seeds` sees the target files alone, and a
## slot without a target is still a slot on the disk.
##
## The scan is READ-ONLY: it never recovers and never repairs.
func pending_transactions() -> Array:
	var theFound: Array = []
	for theSeed in list_slot_seeds():
		var thePending: Dictionary = pending_transaction(theSeed)
		if bool(thePending.get("pending", false)):
			thePending["seed"] = theSeed
			theFound.append(thePending)
	return theFound


## The seeds of every slot that exists on the disk.
##
## A0.2.3: `list_saved_seeds` sees the TARGET generation alone
## (`run_<seed>.tres`). A slot whose target is missing but whose
## `.commit-old` survives is still a slot -- the recovery would
## restore it -- so the pending scan needs the seeds of BOTH
## generations.
##
## The temp file and the legacy backup are NOT generations of a slot:
## the temp is a scratch write and the backup is an immutable v1
## copy. Neither is authoritative, so neither is counted.
static func list_slot_seeds_in(runs_dir_path: String) -> Array[int]:
	var seeds: Array[int] = []
	var dir: DirAccess = DirAccess.open(runs_dir_path)
	if dir == null:
		return seeds
	for fname in dir.get_files():
		var theSeed: int = _seed_of_slot_file(fname)
		if theSeed >= 0 and not seeds.has(theSeed):
			seeds.append(int(theSeed))
	seeds.sort()
	return seeds


## The instance method of `list_slot_seeds_in`.
func list_slot_seeds() -> Array[int]:
	return list_slot_seeds_in(ProjectSettings.globalize_path(runs_dir))


## The seed of a slot file, or -1 when the file is not a slot.
##
## The recognised forms:
##
##   run_<seed>.tres              -- the target generation
##   run_<seed>.tres.commit-old   -- the recoverable generation
##
## Everything else (the `.tmp`, the legacy `.bak`, a foreign file) is
## NOT a slot generation.
static func _seed_of_slot_file(fname: String) -> int:
	if not fname.begins_with("run_"):
		return -1
	var theStem: String = fname.substr(4)
	if theStem.ends_with(".commit-old"):
		theStem = theStem.substr(0, theStem.length() - ".commit-old".length())
	if not theStem.ends_with(".tres"):
		return -1
	var theNumber: String = theStem.substr(0, theStem.length() - ".tres".length())
	if not theNumber.is_valid_int():
		return -1
	return int(theNumber)


## Reads the pending transaction of ONE generation, without touching it.
##
## The classification of the file is the repository's own: the v5
## marker carries the transaction, the v4 marker and the legacy v1
## format have no such field, and anything else is a CORRUPT file.
##
## The QUIET parser is used on purpose: `JSON.parse_string` PRINTS the
## parse error to the log, and the corrupt-file scenarios are part of
## this stage's contract -- a printed engine error would make them
## look like a failure of the whole run. `JSON.parse` returns the error
## code instead, so the probe stays silent and its verdict is the only
## thing it reports.
func _read_pending_of(path: String) -> Dictionary:
	if not _ops.exists(path):
		return {"pending": false}
	var theBytes: PackedByteArray = _ops.read_bytes(path)
	if theBytes.is_empty():
		# A READ FAILURE (or an empty file): the state is UNKNOWN, and
		# unknown is not "no transaction".
		#
		# The empty bytes could be an interrupted write, so the slot is
		# treated as a CHECKPOINT: it may carry a transaction that the
		# probe cannot see.
		return {"pending": true, "txn_id": "", "kind": "", "target": {},
			"unreadable": true, "checkpoint_like": true}
	var theText: String = theBytes.get_string_from_utf8()
	if not theText.begins_with(SCHEMA_MARKER_V5):
		# The v4 format and the legacy v1 format have no transaction
		# field at all: they carry none.
		if theText.begins_with(SCHEMA_MARKER) or theText.begins_with("[gd_resource"):
			return {"pending": false}
		# An UNKNOWN format: the file was never a checkpoint (or it is
		# a foreign file), so it cannot carry a transaction.
		#
		# It is still UNREADABLE -- the state is unknown -- but it is
		# not CHECKPOINT-LIKE, so the file layer does not treat it as
		# evidence. The D4 contract requires such a slot to stay
		# removable, and A0.2.2's own lifecycle suite writes exactly
		# such bytes.
		return {"pending": true, "txn_id": "", "kind": "", "target": {},
			"unreadable": true, "checkpoint_like": false}
	var theNl: int = theText.find("\n")
	if theNl < 0:
		return {"pending": true, "txn_id": "", "kind": "", "target": {},
			"unreadable": true, "checkpoint_like": true}
	var theBody: String = theText.substr(theNl + 1, theText.length() - (theNl + 1))
	var theJson: JSON = JSON.new()
	if theJson.parse(theBody) != OK:
		# A CORRUPT checkpoint: its state is unknown, and unknown is
		# not "no transaction". It IS checkpoint-like: the marker is
		# there, so the bytes may be a TRUNCATED write that carries a
		# transaction.
		return {"pending": true, "txn_id": "", "kind": "", "target": {},
			"unreadable": true, "checkpoint_like": true}
	var theParsed: Variant = theJson.data
	if not (theParsed is Dictionary):
		return {"pending": true, "txn_id": "", "kind": "", "target": {},
			"unreadable": true, "checkpoint_like": true}
	var theDto: Dictionary = theParsed
	var thePendingValue: Variant = theDto.get("pending_txn", {})
	if not (thePendingValue is Dictionary):
		# A malformed transaction: it is a DAMAGED pending, and a
		# damaged pending must not become a permission to overwrite.
		return {"pending": true, "txn_id": "", "kind": "", "target": {},
			"unreadable": true, "checkpoint_like": true}
	var thePending: Dictionary = thePendingValue
	if thePending.is_empty():
		return {"pending": false}
	return {
		"pending": true,
		"txn_id": str(thePending.get("txn_id", "")),
		"kind": str(thePending.get("kind", "")),
		"target": (thePending.get("target", {}) as Dictionary).duplicate(true),
		# A0.2.3: the IDENTITY of the checkpoint that carries the
		# transaction. A write that keeps the transaction must keep the
		# run it belongs to -- otherwise the evidence would be moved to
		# another run, and the recovery would apply a transaction that
		# belongs to a different checkpoint.
		"checkpoint_seed": int(theDto.get("seed", 0)),
		"checkpoint_run_instance_id": str(theDto.get("run_instance_id", "")),
	}

## A0.2.4: the reader of the DURABLE transaction marker.
##
## The marker lives in the MetaProfile, which the MetaStore owns. The
## repository depends on no other layer, so the reader is INJECTED --
## exactly like the file-operations seam.
##
## The reader's contract is ONE method:
##
##     read_applied_txn_id() -> String
##
## It must answer with the marker as it is ON THE DISK. The repository
## asks it at the LAST moment before it removes a transaction, so a
## marker that was written after the check cannot be ignored.
##
## WITHOUT the reader the finalization is REFUSED: the removal of a
## transaction must never be possible on the word of the caller.
##
## The reader is held STRONGLY, and that is safe because the reader is
## a LEAF: it holds the MetaStore and nothing else. The chain is
##
##     Recovery -> Repository -> MarkerReader -> MetaStore
##
## and no link points back, so no cycle can form. A WEAK reference
## would be the wrong direction here: the reader is the PROOF of the
## cleanup, and a weak reference makes the proof disappear together
## with the recovery that happened to install it. The repository would
## then refuse every cleanup of a recovery it does not own -- a silent
## failure that looks like a corrupted profile.
var _marker_reader: Object = null


## A0.2.4: sets the reader of the durable transaction marker.
##
## The reader MUST NOT reference the repository or the recovery
## component: a strong reference in that direction would close a
## reference cycle, and a cycle of RefCounted objects is never
## collected.
func set_marker_reader(the_reader: Object) -> void:
	_marker_reader = the_reader


## A0.2.4: the durable marker, as the reader reports it.
##
## An absent reader means "no proof" -> an empty marker -> every
## finalization is refused.
func _the_durable_marker() -> String:
	if _marker_reader == null:
		return ""
	if not is_instance_valid(_marker_reader):
		return ""
	if not _marker_reader.has_method("read_applied_txn_id"):
		return ""
	return str(_marker_reader.read_applied_txn_id())


## A0.2.4: the AUTHORITATIVE state of a slot. READ ONLY.
##
## The generation authority is the rule of the pending probe: the
## TARGET when it is readable, the `.commit-old` when the target is
## missing or unreadable. Nothing is renamed, recovered, removed or
## written -- a state that is inspected must survive the inspection.
##
## The result:
##
##   ok              -- the slot was read
##   generation      -- "target" | "commit-old"
##   dto             -- the normalized v5 DTO ({} for a legacy slot)
##   pending         -- the DTO's pending transaction
##   unreadable      -- the slot could not be read at all
##   checkpoint_like -- the bytes are a checkpoint, not a foreign file
##   digest          -- the SHA-256 of the authoritative bytes
##   error           -- why the slot could not be read
func slot_state(p_seed: int) -> Dictionary:
	var theResult: Dictionary = {
		"ok": false,
		"generation": "",
		"dto": {},
		"pending": {},
		"unreadable": false,
		"checkpoint_like": true,
		"digest": "",
		"error": "",
	}
	if p_seed == 0:
		theResult["error"] = "the seed is zero"
		return theResult
	var thePath: String = _run_path(p_seed)
	var theCommitOld: String = thePath + COMMIT_OLD_SUFFIX
	var theAuthoritative: String = ""
	if _ops.exists(thePath):
		if not bool(_read_pending_of(thePath).get("unreadable", false)):
			theAuthoritative = thePath
		elif _ops.exists(theCommitOld) and not bool(
				_read_pending_of(theCommitOld).get("unreadable", false)):
			# The target is unreadable and the previous generation is
			# readable: the previous generation decides, exactly as the
			# pending probe decides.
			theAuthoritative = theCommitOld
		else:
			theResult["unreadable"] = true
			theResult["checkpoint_like"] = bool(
				_read_pending_of(thePath).get("checkpoint_like", true))
			theResult["error"] = "the slot could not be read"
			return theResult
	elif _ops.exists(theCommitOld):
		theAuthoritative = theCommitOld
	else:
		theResult["error"] = "the slot does not exist"
		return theResult
	var theBytes: PackedByteArray = _ops.read_bytes(theAuthoritative)
	if theBytes.is_empty():
		theResult["unreadable"] = true
		theResult["error"] = "the authoritative generation could not be read"
		return theResult
	theResult["digest"] = _ops.sha256(theAuthoritative)
	theResult["generation"] = "target" if theAuthoritative == thePath else "commit-old"
	var theText: String = theBytes.get_string_from_utf8()
	if not theText.begins_with(SCHEMA_MARKER_V5):
		# A v4 or a legacy generation: it carries no transaction, and
		# the recovery has nothing to do with it.
		theResult["ok"] = true
		return theResult
	var theNl: int = theText.find("\n")
	if theNl < 0:
		theResult["unreadable"] = true
		theResult["error"] = "the checkpoint has no body"
		return theResult
	var theJson: JSON = JSON.new()
	if theJson.parse(theText.substr(theNl + 1)) != OK:
		theResult["unreadable"] = true
		theResult["error"] = "the checkpoint could not be parsed"
		return theResult
	var theParsed: Variant = theJson.data
	if not (theParsed is Dictionary):
		theResult["unreadable"] = true
		theResult["error"] = "the checkpoint is not an object"
		return theResult
	var theNormalized: Dictionary = _normalize_wire_v5(theParsed)
	if theNormalized.is_empty():
		theResult["unreadable"] = true
		theResult["error"] = "the checkpoint could not be normalized"
		return theResult
	var theShape: Dictionary = SaveSchemaV5Script.validate_shape(theNormalized)
	if not bool(theShape.get("success", false)):
		theResult["unreadable"] = true
		theResult["error"] = "the checkpoint failed the shape gate"
		return theResult
	# The SEMANTIC gate is deliberately NOT run here. The semantic
	# gate judges the GAMEPLAY state of a checkpoint; the recovery
	# must be able to read the EVIDENCE of an owed transaction even
	# when the gameplay state around it is broken. The cleanup write
	# runs the semantic gate itself, so a broken checkpoint stays
	# pending instead of being silently rewritten.
	theResult["dto"] = theNormalized
	theResult["pending"] = theNormalized.get("pending_txn", {})
	theResult["ok"] = true
	return theResult


## A0.2.4: the VERIFIED finalization of a resolved transaction.
##
## This is NOT a bypass and NOT a flag. The ordinary `delete_run` and
## the ordinary writers keep refusing a slot that holds an unresolved
## transaction -- INV-PEND-1 is untouched.
##
## The caller states WHICH transaction it believes is resolved. The
## repository PROVES it, from the durable state itself:
##
##   1. the authoritative generation carries a pending transaction,
##   2. that transaction is the one the caller named -- the same id,
##      the same run instance, and the id belongs to that instance,
##   3. the DURABLE MetaProfile carries that very id as its marker
##      (the marker is READ through the reader seam, never handed in),
##   4. the authoritative bytes did not change between the inspection
##      and the destructive operation (the digest pins them), and
##   5. the durable marker did not change either.
##
## Only then the cleanup happens:
##
##   - an ACTIVE slot keeps its checkpoint: only the transaction
##     leaves it, and the gameplay state is written back untouched;
##   - a TERMINAL slot is recovery-only, so the whole slot is
##     removed -- the previous generation FIRST, so the removal can
##     never resurrect it.
##
## A refusal destroys nothing and leaves the transaction owed.
func finalize_resolved_pending(p_seed: int, p_txn_id: String,
		p_run_instance_id: String, p_target: Dictionary) -> RefCounted:
	if p_seed == 0:
		return _error(SaveLoadResultScript.ERROR_PENDING_UNRESOLVED,
			"unknown", "the seed is zero")
	if p_txn_id == "":
		return _error(SaveLoadResultScript.ERROR_PENDING_UNRESOLVED,
			"unknown", "the transaction id is empty")
	if p_run_instance_id == "":
		return _error(SaveLoadResultScript.ERROR_PENDING_UNRESOLVED,
			"unknown", "the run instance is empty")
	var theState: Dictionary = slot_state(p_seed)
	if not bool(theState.get("ok", false)):
		return _error(SaveLoadResultScript.ERROR_PENDING_UNRESOLVED,
			"unknown", "the slot could not be read: %s" % str(theState.get("error", "")))
	var theDto: Dictionary = theState.get("dto", {})
	var thePending: Dictionary = theState.get("pending", {})
	if thePending.is_empty():
		return _error(SaveLoadResultScript.ERROR_PENDING_UNRESOLVED,
			"unknown", "the slot carries no transaction")
	if str(thePending.get("txn_id", "")) != p_txn_id:
		return _error(SaveLoadResultScript.ERROR_PENDING_UNRESOLVED,
			"unknown", "the slot carries another transaction")
	if str(theDto.get("run_instance_id", "")) != p_run_instance_id:
		return _error(SaveLoadResultScript.ERROR_PENDING_UNRESOLVED,
			"unknown", "the transaction belongs to another run instance")
	if not p_txn_id.begins_with(p_run_instance_id + ":"):
		return _error(SaveLoadResultScript.ERROR_PENDING_UNRESOLVED,
			"unknown", "the transaction id does not belong to the run instance")
	# The TARGET must be the one that was applied. A substituted target
	# would let the cleanup drop a transaction whose rewards were never
	# paid: the marker proves that the id was applied, not that THESE
	# rewards were.
	#
	# The caller cannot use this to make a cleanup SUCCEED: a target
	# that does not match the disk is a REFUSAL. The check only ever
	# makes the operation stricter.
	if not _theTargetMatches(thePending.get("target", null), p_target):
		return _error(SaveLoadResultScript.ERROR_PENDING_UNRESOLVED,
			"unknown", "the target of the slot is not the target that was applied")
	# The DURABLE marker must name this very transaction.
	if not _the_marker_matches(p_txn_id):
		return _error(SaveLoadResultScript.ERROR_PENDING_UNRESOLVED,
			"unknown", "the durable profile does not carry the marker of this transaction")
	# TOCTOU: the checkpoint and the profile are re-read immediately
	# before the destructive operation.
	var theCheck: Dictionary = slot_state(p_seed)
	if str(theCheck.get("digest", "")) != str(theState.get("digest", "")):
		return _error(SaveLoadResultScript.ERROR_PENDING_UNRESOLVED,
			"unknown", "the checkpoint changed during the finalization")
	if not _the_marker_matches(p_txn_id):
		return _error(SaveLoadResultScript.ERROR_PENDING_UNRESOLVED,
			"unknown", "the durable profile changed during the finalization")
	var theStatus: String = str(theDto.get("run_status",
		SaveSchemaV5Script.DEFAULT_RUN_STATUS))
	if theStatus == SaveSchemaV5Script.RUN_STATUS_FINISHED:
		# A TERMINAL slot: the whole slot goes, and the previous
		# generation goes FIRST -- the recovery restores the
		# `.commit-old` only when the target is MISSING, so removing
		# the target last means a removal can never resurrect it.
		if not _the_remove_slot_generations(_run_path(p_seed)):
			return _error(SaveLoadResultScript.ERROR_IO, "unknown",
				"the terminal slot could not be removed: the cleanup repeats")
		return SaveLoadResultScript.ok()
	# An ACTIVE slot: the transaction leaves it, the gameplay state
	# stays. The write goes through the ATOMIC path, so a crash cannot
	# leave a half-written checkpoint.
	var theCleaned: Dictionary = theDto.duplicate(true)
	theCleaned["pending_txn"] = SaveSchemaV5Script.default_pending_txn()
	return _the_atomic_write(p_seed, theCleaned, "v5")


## Removes the whole slot of a run.
##
## A0.2.3 / INV-PEND-1: the slot of an UNRESOLVED transaction is NOT
## removed. The transaction is the only record of what the MetaProfile
## still owes, so removing the slot would destroy the evidence the
## recovery of A0.2.4 needs.
##
## The removal is a CONTROLLED REFUSAL: nothing is removed and the
## caller gets `false`.
##
func delete_run(seed_value: int) -> bool:
	if seed_value == 0:
		return false
	var path: String = _run_path(seed_value)
	# The probe is READ-ONLY: it never recovers and never repairs.
	#
	# It is FAIL-CLOSED: an unreadable slot may hold a transaction,
	# so it is not removed either.
	var thePending: Dictionary = _theKnownPendingOf(seed_value)
	if bool(thePending.get("unreadable", false)):
		# The slot's transaction state is UNKNOWN, so the slot is not
		# removed: the removal would destroy bytes that may carry a
		# transaction. This is a CONTROLLED refusal: nothing is
		# removed and the caller gets `false`.
		return false
	if bool(thePending.get("pending", false)):
		# A0.2.4 opens this door -- and it can open it VERIFIABLY.
		#
		# The evidence that a transaction was applied lives in the
		# MetaProfile: `applied_meta_txn_id` records the id of the
		# transaction the profile already carries. That field does not
		# exist yet, and A0.2.3 does NOT create it -- so A0.2.3 has NO
		# safe way to open this door, and it does not pretend to.
		#
		# A0.2.2 offered a boolean flag for it. A flag was a BLOCKER:
		# ANY caller could pass `true` and destroy the evidence of a
		# transaction that was never applied -- the exact failure the
		# invariant forbids. The flag is gone, and the door stays shut
		# until the evidence exists.
		return false
	# A0.2.2 / D4: the WHOLE slot is removed, and the TARGET is removed
	# LAST.
	#
	# The `.commit-old` is the authoritative generation when the target
	# is missing -- the recovery path restores it -- so leaving it
	# behind would resurrect the deleted slot on the next load. The
	# temp file and the legacy backup belong to the slot as well.
	#
	# The ORDER is the safety property: the recovery restores the
	# `.commit-old` ONLY when the target is MISSING. While the target is
	# still there, the recovery finds it authoritative and removes the
	# stale `.commit-old` instead. So removing the target last means
	# there is no window in which a deleted slot can come back.
	#
	# A failed removal is a CONTROLLED REFUSAL, and the cleanup STOPS
	# at the first failure.
	#
	# The stop is the safety property: the target is the slot's
	# authoritative generation, and the `.commit-old` is what the
	# recovery restores WHEN THE TARGET IS MISSING. So a failure on any
	# of the auxiliary generations must leave the target in place --
	# otherwise the slot would end up with neither the target nor a
	# removable `.commit-old`, and the recovery could restore a
	# generation the caller believes it deleted.
	#
	# Nothing is declared deleted while a generation remains: the
	# caller gets `false` and the retry finishes the job.
	return _the_remove_slot_generations(path)


## A0.2.4: whether the target on the disk is the target that was
## applied.
##
## The numeric fields are compared as INTEGERS: the wire carries them
## as floats, and an approximate comparison of a currency is not a
## proof. The unlocks are compared as a SET: the order in the list
## carries no meaning.
func _theTargetMatches(theDiskTarget: Variant, theExpected: Dictionary) -> bool:
	if not (theDiskTarget is Dictionary):
		return false
	var theOnDisk: Dictionary = theDiskTarget
	for theKey in ["total_runs", "total_wins", "best_round", "soul_currency"]:
		if not theOnDisk.has(theKey):
			continue
		if not theExpected.has(theKey):
			return false
		var theDiskValue: Variant = theOnDisk[theKey]
		if not (theDiskValue is int):
			return false
		if int(theDiskValue) != int(theExpected[theKey]):
			return false
	var theDiskUnits: Variant = theOnDisk.get("unlocked_units", [])
	var theExpectedUnits: Variant = theExpected.get("unlocked_units", [])
	if (theDiskUnits is Array) != (theExpectedUnits is Array):
		return false
	if theDiskUnits is Array and theExpectedUnits is Array:
		var theDiskSet: Array = []
		for theUnit in theDiskUnits:
			if not theDiskSet.has(str(theUnit)):
				theDiskSet.append(str(theUnit))
		var theExpectedSet: Array = []
		for theUnit in theExpectedUnits:
			if not theExpectedSet.has(str(theUnit)):
				theExpectedSet.append(str(theUnit))
		if theDiskSet.size() != theExpectedSet.size():
			return false
		for theUnit in theDiskSet:
			if not theExpectedSet.has(theUnit):
				return false
	return true


## A0.2.4: whether the DURABLE marker names the transaction.
##
## The decision lives in ONE place, and BOTH checks of the
## finalization ask it: the check before the destructive operation and
## the check after the re-read. Two decisions would be two chances to
## disagree, and the marker is the ONE proof the cleanup needs.
func _the_marker_matches(p_txn_id: String) -> bool:
	return _the_durable_marker() == p_txn_id


## A0.2.4: the removal of every generation of a slot, in the safe
## order.
##
## The previous generation goes BEFORE the target: the recovery
## restores the `.commit-old` only when the target is MISSING, so a
## removal that stops halfway leaves the target in place and can never
## resurrect the slot that was removed.
##
## The removal STOPS at the first failure and destroys nothing else:
## a failed removal is a controlled refusal and the retry finishes the
## job.
func _the_remove_slot_generations(p_path: String) -> bool:
	for candidate in [p_path + BACKUP_SUFFIX, p_path + TEMP_SUFFIX,
			p_path + COMMIT_OLD_SUFFIX, p_path]:
		if not _ops.exists(candidate):
			continue
		if not _ops.remove(candidate):
			# The cleanup STOPS here: the target stays.
			return false
	return true


## The pending transaction of a slot, when it is PROVEN to exist.
##
## A0.2.3: the two layers ask DIFFERENT questions, on purpose.
##
## The GAMEPLAY layer (`pending_transaction()`) is FAIL-CLOSED: an
## unreadable slot is reported as "pending", because a read failure
## must never become a permission to overwrite. That layer decides
## whether an operation may RUN at all.
##
## The FILE layer asks the narrower question: "is there a transaction
## in this slot that this write or this deletion would DESTROY?". An
## UNREADABLE slot has no PROVEN transaction, and the repository's own
## recovery owns such a slot -- so a corrupt checkpoint stays
## repairable here, exactly as it was before A0.2.3. The gameplay
## guard still refuses to touch it.
func _theKnownPendingOf(seed_value: int) -> Dictionary:
	var thePending: Dictionary = pending_transaction(seed_value)
	if bool(thePending.get("unreadable", false)):
		# A0.2.3: the slot's state could NOT be established.
		#
		# The file-level question is "is there a transaction in this
		# slot that this operation would DESTROY?", and an unreadable
		# slot has NO answer to it. An unknown answer must not become
		# permission to destroy.
		#
		# Two cases make the loss real, not theoretical:
		#
		#   - the read FAILED (a transient I/O fault): the bytes on
		#     the disk are intact and they may carry a valid
		#     transaction that this probe simply could not see
		#   - the bytes are TRUNCATED (an interrupted write): the
		#     transaction was just created and the MetaProfile does
		#     not carry it yet, so the bytes themselves are the ONLY
		#     record of what is owed
		#
		# A0.2.4 owns the resolution of such a slot. Until then the
		# file layer refuses to destroy it.
		#
		# The state is reported as "no PROVEN transaction, but
		# UNREADABLE" -- the two branches stay independent: the caller
		# decides what an unknown state means for its own operation.
		#
		# A slot that is NOT checkpoint-like is a FOREIGN file: it was
		# never a checkpoint, so it cannot carry a transaction. The D4
		# contract requires such a slot to stay removable, and
		# A0.2.2's lifecycle suite writes exactly such bytes.
		if not bool(thePending.get("checkpoint_like", true)):
			return {"pending": false}
		return {"pending": false, "txn_id": "", "kind": "", "target": {},
			"unreadable": true}
	return thePending


## Whether the incoming write PRESERVES the persisted transaction.
##
## The evidence survives only when the write carries THE SAME
## transaction IN THE SAME RUN:
##
##   - the same id      -- a different id would SUBSTITUTE it
##   - the same kind    -- a different kind would CHANGE it
##   - the same target  -- a different target would RECOMPUTE it
##   - the same seed    -- a different seed would MOVE it
##   - the same run instance -- a different instance would MOVE it
##
## All of those are forbidden by INV-PEND-1.
func _theIncomingKeepsThePending(thePending: Dictionary, data: Dictionary) -> bool:
	var theIncomingValue: Variant = data.get("pending_txn", {})
	if not (theIncomingValue is Dictionary):
		return false
	var theIncoming: Dictionary = theIncomingValue
	if theIncoming.is_empty():
		return false
	if str(theIncoming.get("txn_id", "")) != str(thePending.get("txn_id", "")):
		return false
	if str(theIncoming.get("kind", "")) != str(thePending.get("kind", "")):
		return false
	if not _theTargetsMatch(thePending.get("target", {}), theIncoming.get("target", {})):
		return false
	# The RUN identity. The persisted checkpoint's own seed and run
	# instance are the authority -- the incoming DTO must agree with
	# them, so the transaction cannot be carried into another run.
	var theSeed: int = int(thePending.get("checkpoint_seed", 0))
	if theSeed != 0 and int(data.get("seed", 0)) != theSeed:
		return false
	var theInstance: String = str(thePending.get("checkpoint_run_instance_id", ""))
	if theInstance != "" and str(data.get("run_instance_id", "")) != theInstance:
		return false
	return true


## Whether two transaction targets are the SAME target.
##
## The numbers are compared with a tolerance, because the persisted
## target went through a JSON round trip (where an int may come back
## as a float), and the unit list is compared as a SET, because the
## order of the unlocked units is not part of the target's meaning.
func _theTargetsMatch(theLeft: Variant, theRight: Variant) -> bool:
	if not (theLeft is Dictionary) or not (theRight is Dictionary):
		return false
	var theL: Dictionary = theLeft
	var theR: Dictionary = theRight
	if theL.size() != theR.size():
		return false
	for theKey in theL.keys():
		if not theR.has(theKey):
			return false
		if not _theValuesMatch(theL[theKey], theR[theKey]):
			return false
	return true


## Whether two values are the SAME value.
##
## The comparison is STRICT about the types: the number 4 and the
## string "4" are NOT the same value. A loose comparison would let a
## write RE-TYPE the target (int -> string) and pass the check, which
## is exactly the substitution the invariant forbids.
##
## The numbers are compared CANONICALLY -- see `_theNumbersMatch`.
## The comparison of two NUMBERS.
##
## There is NO TOLERANCE. A value that is merely CLOSE to the expected
## one is a SUBSTITUTION, not a normalization: 7.00005 is not the
## number 7, and a tolerance would accept it -- and the target's
## values are what the recovery APPLIES to the MetaProfile, so a
## substituted value is a corrupted reward.
##
## The one normalization that IS legitimate is the JSON round trip:
## the persisted target went through JSON, where an int may come back
## as a float (7 -> 7.0). Both forms denote the SAME integral value,
## so two integral numbers are compared as INTEGERS.
##
## A number that is NOT integral (7.5, 7.00005) has no second form:
## it is compared EXACTLY, and a difference of any size refuses the
## write.
func _theNumbersMatch(theLeft: Variant, theRight: Variant) -> bool:
	if theLeft is int and theRight is int:
		# Two integers are compared EXACTLY: the int64 values, not
		# their float projections.
		return theLeft == theRight
	var theLeftFloat: float = float(theLeft)
	var theRightFloat: float = float(theRight)
	var theLeftIsIntegral: bool = theLeftFloat == floor(theLeftFloat)
	var theRightIsIntegral: bool = theRightFloat == floor(theRightFloat)
	if theLeftIsIntegral and theRightIsIntegral:
		# The JSON round trip turns an int into a float (7 -> 7.0), so
		# the two forms of the SAME integral value must match. The
		# comparison is exact, and it stays inside the range where a
		# float carries every integer.
		if absf(theLeftFloat) < 9007199254740992.0 \
				and absf(theRightFloat) < 9007199254740992.0:
			return int(theLeftFloat) == int(theRightFloat)
		return theLeftFloat == theRightFloat
	if theLeftIsIntegral != theRightIsIntegral:
		# 7 and 7.5 are NOT the same value.
		return false
	return theLeftFloat == theRightFloat


func _theValuesMatch(theLeft: Variant, theRight: Variant) -> bool:
	var theLeftIsNumber: bool = theLeft is float or theLeft is int
	var theRightIsNumber: bool = theRight is float or theRight is int
	if theLeftIsNumber or theRightIsNumber:
		if not (theLeftIsNumber and theRightIsNumber):
			return false
		return _theNumbersMatch(theLeft, theRight)
	if theLeft is String or theRight is String:
		if not (theLeft is String and theRight is String):
			return false
		return theLeft == theRight
	if theLeft is bool or theRight is bool:
		if not (theLeft is bool and theRight is bool):
			return false
		return theLeft == theRight
	if theLeft is Array and theRight is Array:
		# The unit list is a SET: the ORDER is not part of the
		# target's meaning, but the MULTIPLICITY is. ["warrior"] and
		# ["warrior", "warrior"] are NOT the same target, and neither
		# is ["warrior"] and ["archer"].
		#
		# The elements are matched ONE TO ONE, so a duplicate on one
		# side cannot be absorbed by the other side's count.
		var theLeftItems: Array = theLeft
		var theRightItems: Array = theRight
		if theLeftItems.size() != theRightItems.size():
			return false
		var theUsed: Array = []
		for theItem in theLeftItems:
			var theMatched: bool = false
			for theIndex in range(theRightItems.size()):
				if theUsed.has(theIndex):
					continue
				if _theValuesMatch(theItem, theRightItems[theIndex]):
					theUsed.append(theIndex)
					theMatched = true
					break
			if not theMatched:
				return false
		return true
	if theLeft is Dictionary and theRight is Dictionary:
		return _theTargetsMatch(theLeft, theRight)
	# Different kinds of value: NOT the same value.
	return false


func _read_dict_text(path: String) -> Dictionary:
	# Bytes-only read. ResourceLoader is not invoked here because
	# it caches ext-resources and can mutate unrelated loads later
	# in the same process. Same file-ops seam as the rest of the
	# repository so the fault adapter can deterministically inject
	# failures here.
	var bytes: PackedByteArray = _ops.read_bytes(path)
	if bytes.is_empty():
		return {}
	var text: String = bytes.get_string_from_utf8()
	var nl: int = text.find("\n")
	if nl < 0:
		return {}
	var body: String = text.substr(nl + 1, text.length() - (nl + 1))
	if body.strip_edges() == "":
		return {}
	var parsed: Variant = _the_parse_quiet(body)
	if not (parsed is Dictionary):
		return {}
	return parsed


# ---------------------------------------------------------------------------
# Misc helpers
# ---------------------------------------------------------------------------

func _validate_seed_consistency(seed_value: int, v4_data: Dictionary) -> RefCounted:
	# Pre-save consistency check: the requested seed must match the
	# DTO seed, and the run_id must be the canonical "run_<seed>"
	# derived from that seed. A mismatch is rejected BEFORE any
	# filesystem mutation. Returning a SaveLoadResult lets the
	# caller short-circuit the save_run() without touching disk.
	var sv: int = int(v4_data.get("seed", -1))
	if sv != seed_value:
		var r: RefCounted = SaveLoadResultScript.error_with(
			SaveLoadResultScript.ERROR_V4_VALIDATION_FAILED,
			"v4",
			"v4 seed %d does not match requested seed %d" % [sv, seed_value])
		r.context = "seed_consistency"
		return r
	var expected_run_id: String = "run_%d" % seed_value
	var actual_run_id: String = String(v4_data.get("run_id", ""))
	if actual_run_id != expected_run_id:
		var r2: RefCounted = SaveLoadResultScript.error_with(
			SaveLoadResultScript.ERROR_V4_VALIDATION_FAILED,
			"v4",
			"v4 run_id %s does not match expected %s" % [actual_run_id, expected_run_id])
		r2.context = "run_id_consistency"
		return r2
	return SaveLoadResultScript.ok()


func _error(code: int, source_format: String, detail: String) -> RefCounted:
	var r: RefCounted = SaveLoadResultScript.error_with(code, source_format, detail)
	r.source_path = ""
	return r


func _safe_remove(path: String) -> void:
	if _ops.exists(path):
		_ops.remove(path)
