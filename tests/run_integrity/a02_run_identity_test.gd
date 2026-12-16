extends SceneTree

## A0.2.2 -- PART B: the RUN IDENTITY.
##
## The run's identity is `run_instance_id` = "<seed>:<instance_seq>".
##
## `run_id` is NOT an instance id: it is `"run_<seed>"` and the slot
## is `run_<seed>.tres`, so the SAME seed maps to the SAME slot. A new
## run with a reused seed would overwrite the old one, and the two runs
## would be indistinguishable -- their transaction ids would collide.
##
## The contract this suite proves:
##
##   1. the MetaProfile carries a durable `run_instance_seq`
##   2. the counter is reserved ATOMICALLY before the first checkpoint
##      of a new run
##   3. a MetaProfile write failure does NOT start the run, does NOT
##      touch the existing runtime and does NOT overwrite any file
##   4. an OCCUPIED seed is refused -- including the generations that
##      the recovery could restore
##   5. two runs with the SAME seed get DIFFERENT instance ids
##   6. the identity SURVIVES a resume: resume -> save -> reload keeps
##      the same `run_instance_id` (it must not fall back to "")
##   7. an OLD save with `run_instance_id == ""` stays readable and is
##      NOT silently given a new identity

const RunControllerScript = preload("res://core/progression/run_controller.gd")
const SaveServiceScript = preload("res://core/save/save_service.gd")
const MetaStoreScript = preload("res://core/save/meta_store.gd")
const RunSaveRepositoryScript = preload("res://core/save/run_save_repository.gd")
const MetaProfileScript = preload("res://core/progression/meta_profile.gd")
const SaveSchemaV5Script = preload("res://core/save/save_schema_v5.gd")
const MapperScript = preload("res://core/progression/run_checkpoint_v5_mapper.gd")
const V5Mapper = preload("res://core/progression/run_checkpoint_v5_mapper.gd")

const ISOLATED_DIR: String = "user://run_integrity_a022_id/"

var theFailures: int = 0
var theChecks: int = 0


func _initialize() -> void:
	print("=== A0.2.2 / B: the run identity ===")
	DirAccess.make_dir_recursive_absolute(
		ProjectSettings.globalize_path(ISOLATED_DIR))
	_theClearTree()
	# The controller's _ready() loads the profile through the SERVICE,
	# so the meta store must point at the isolated tree. Without this
	# the test writes the instance counter into the PRODUCTION
	# meta.tres -- the developer's own profile.
	SaveServiceScript.set_meta_store_for_test(
		MetaStoreScript.new(ISOLATED_DIR + "meta/"))
	_test_the_profile_carries_the_counter()
	await _test_the_counter_is_reserved_before_the_first_checkpoint()
	await _test_a_meta_failure_does_not_start_the_run()
	await _test_an_occupied_seed_is_refused()
	await _test_two_runs_with_the_same_seed_differ()
	await _test_the_identity_survives_a_resume()
	await _test_an_old_save_stays_readable()
	print("=== A0.2.2 / B: the run identity: %d pass / %d fail ===" % [
		theChecks - theFailures, theFailures])
	# The seam is released, so a later suite gets the production paths.
	SaveServiceScript.set_meta_store_for_test(null)
	if theFailures > 0:
		quit(1)
		return
	quit(0)


## The check helper.
func _check(theOk: bool, theLabel: String, theDetail: String = "") -> void:
	theChecks += 1
	if not theOk:
		theFailures += 1
		print("  [FAIL] %s  (%s)" % [theLabel, theDetail])


## Removes every file of the isolated tree.
##
## The tree is SHARED between the suites that use the same prefix, so
## the leftovers of a previous run would make the occupancy check
## refuse every seed. The suite owns its tree: it clears it at the
## start and leaves nothing behind.
func _theClearTree() -> void:
	var theDir: DirAccess = DirAccess.open(ISOLATED_DIR)
	if theDir == null:
		return
	for theFile in theDir.get_files():
		DirAccess.remove_absolute(
			ProjectSettings.globalize_path(ISOLATED_DIR + theFile))


## A meta writer that records what it wrote and can fail.
class _MetaWriter:
	extends RefCounted
	var theFails: bool = false
	var theWrites: int = 0
	var theLast: Object = null

	func write_meta(profile: Object) -> bool:
		theWrites += 1
		if theFails:
			return false
		theLast = profile
		return true

	func read_meta() -> Object:
		return theLast


## A controller wired to the isolated tree.
func _theController(theMetaWriter: Object) -> Node:
	var theCtrl: Node = RunControllerScript.new()
	theCtrl.set("save_repository", RunSaveRepositoryScript.new(ISOLATED_DIR))
	theCtrl.set("meta_writer", theMetaWriter)
	theCtrl.set("profile", MetaProfileScript.new())
	get_root().add_child(theCtrl)
	return theCtrl


## The instance id of a live controller.
func _theInstanceId(theCtrl: Object) -> String:
	if theCtrl.has_method("run_instance_id"):
		return str(theCtrl.run_instance_id())
	var theValue: Variant = theCtrl.get("run_instance_id")
	if theValue == null:
		return ""
	return str(theValue)


## The DTO of a slot, read straight from the disk.
func _theSlotDto(theSeed: int) -> Dictionary:
	var thePath: String = ISOLATED_DIR + "run_%d.tres" % theSeed
	if not FileAccess.file_exists(thePath):
		return {}
	var theBytes: PackedByteArray = FileAccess.get_file_as_bytes(thePath)
	var theNl: int = theBytes.get_string_from_utf8().find("\n")
	if theNl < 0:
		return {}
	var theParsed: Variant = JSON.parse_string(
		theBytes.get_string_from_utf8().substr(theNl + 1))
	if theParsed is Dictionary:
		return theParsed
	return {}


## ---------------------------------------------------------------------------
## 1. the profile carries the counter
## ---------------------------------------------------------------------------
func _test_the_profile_carries_the_counter() -> void:
	print("[profile] the MetaProfile carries a durable run_instance_seq")
	var theProfile: MetaProfileScript = MetaProfileScript.new()
	_check(theProfile.get("run_instance_seq") == 0,
		"a fresh profile's run_instance_seq is 0",
		"got %s" % str(theProfile.get("run_instance_seq")))
	# The counter is a plain field, so the MetaStore's serialisation
	# carries it without any extra work.
	var theDict: Dictionary = theProfile.to_dict()
	_check(theDict.has("run_instance_seq"),
		"the profile's dict carries the counter",
		"the keys: %s" % str(theDict.keys()))


## ---------------------------------------------------------------------------
## 2. the counter is reserved before the first checkpoint
## ---------------------------------------------------------------------------
func _test_the_counter_is_reserved_before_the_first_checkpoint() -> void:
	print("[reserve] the counter is reserved before the first checkpoint")
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	# The reservation happens when the run starts: the counter is
	# incremented and the MetaProfile is written BEFORE the first
	# checkpoint of the new run.
	theCtrl.start_run(770001)
	await process_frame
	_check(theMeta.theWrites >= 1,
		"the MetaProfile was written when the run started",
		"the writes: %d" % theMeta.theWrites)
	_check(int(theMeta.theLast.get("run_instance_seq")) >= 1,
		"the counter was incremented before the first checkpoint",
		"the counter: %s" % str(theMeta.theLast.get("run_instance_seq")))
	var theInstance: String = _theInstanceId(theCtrl)
	_check(theInstance != "", "the run got an instance id",
		"the instance id: '%s'" % theInstance)
	_check(theInstance.begins_with("770001:"),
		"the instance id carries the seed",
		"the instance id: '%s'" % theInstance)
	# The checkpoint on the disk carries the same instance id.
	var theDto: Dictionary = _theSlotDto(770001)
	_check(not theDto.is_empty(), "the first checkpoint was written")
	_check(str(theDto.get("run_instance_id", "")) == theInstance,
		"the checkpoint carries the instance id",
		"the checkpoint: '%s', the run: '%s'" % [
			str(theDto.get("run_instance_id", "")), theInstance])
	theCtrl.queue_free()
	await process_frame


## ---------------------------------------------------------------------------
## 3. a MetaProfile failure does NOT start the run
## ---------------------------------------------------------------------------
func _test_a_meta_failure_does_not_start_the_run() -> void:
	print("[failure] a MetaProfile failure does not start the run")
	var theMeta: _MetaWriter = _MetaWriter.new()
	theMeta.theFails = true
	var theCtrl: Node = _theController(theMeta)
	# The runtime before the attempt.
	var theStateBefore: Object = theCtrl.get("state")
	var theGoldBefore: int = -1
	if theStateBefore != null:
		theGoldBefore = int(theStateBefore.gold)
	theCtrl.start_run(770002)
	await process_frame
	# The reservation must have FAILED: the run does not start.
	var theStateAfter: Object = theCtrl.get("state")
	var theSeedAfter: int = -1
	if theStateAfter != null:
		theSeedAfter = int(theStateAfter.seed)
	_check(theSeedAfter != 770002,
		"the run did not start when the MetaProfile write failed",
		"the seed: %d" % theSeedAfter)
	_check(_theInstanceId(theCtrl) == "",
		"no instance id was assigned when the reservation failed",
		"the instance id: '%s'" % _theInstanceId(theCtrl))
	# No checkpoint was written for that seed.
	_check(_theSlotDto(770002).is_empty(),
		"no checkpoint was written when the reservation failed")
	# A0.2.4 / NC-A6: the IN-MEMORY counter must be rolled back too.
	#
	# The reservation increments the counter in memory FIRST and writes
	# the new value. When the write fails, the profile in memory must be
	# restored: a failed reservation has to leave NO trace, otherwise the
	# next reservation counts on a counter that was never durable and the
	# instance ids skip a number for ever.
	var theProfile: Object = theCtrl.get("profile")
	# The check is NOT inside a guard: a skipped check would make
	# the NC-A6 control vacuous.
	_check(theProfile != null and int(theProfile.run_instance_seq) == 0,
		"the in-memory counter was rolled back when the write failed",
		"the in-memory counter: %d" % (0 if theProfile == null else int(theProfile.run_instance_seq)))
	# And the existing runtime was not touched: the controller's state
	# is unchanged (no gold was spent, no run was created).
	if theGoldBefore >= 0 and theStateAfter != null:
		_check(int(theStateAfter.gold) == theGoldBefore,
			"the existing runtime was not modified",
			"the gold: %d, it was %d" % [int(theStateAfter.gold), theGoldBefore])
	theCtrl.queue_free()
	await process_frame


## ---------------------------------------------------------------------------
## 4. an occupied seed is refused
## ---------------------------------------------------------------------------
func _test_an_occupied_seed_is_refused() -> void:
	print("[occupied] the active run's slot is refused")
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	theCtrl.start_run(770003)
	await process_frame
	_check(not _theSlotDto(770003).is_empty(),
		"the first run occupies the slot")
	# The SECOND run with the SAME seed must be refused: the slot
	# belongs to the ACTIVE run, and overwriting it would destroy the
	# player's resumable run.
	theCtrl.start_run(770003)
	await process_frame
	_check(int(theCtrl.get("state").seed) == 770003,
		"the refused run did not replace the live state",
		"the seed: %s" % str(theCtrl.get("state").seed))
	# The slot must still hold the FIRST run's checkpoint: the refused
	# attempt must not have overwritten it.
	var theDto: Dictionary = _theSlotDto(770003)
	_check(str(theDto.get("run_instance_id", "")) == "770003:1",
		"the occupied slot was not overwritten",
		"the instance id: '%s'" % str(theDto.get("run_instance_id", "")))
	# The INSTANCE id must not have been re-issued either: the second
	# attempt did not create a new instance.
	_check(_theInstanceId(theCtrl) == "770003:1",
		"the instance id was not re-issued for the refused run",
		"the instance id: '%s'" % _theInstanceId(theCtrl))
	# A DIFFERENT seed is NOT occupied: the other slots are free, and
	# the new run replaces them.
	theCtrl.start_run(770099)
	await process_frame
	_check(int(theCtrl.get("state").seed) == 770099,
		"a different seed starts a new run",
		"the seed: %s" % str(theCtrl.get("state").seed))
	theCtrl.queue_free()
	await process_frame


## ---------------------------------------------------------------------------
## 5. two runs with the same seed get DIFFERENT instance ids
## ---------------------------------------------------------------------------
func _test_two_runs_with_the_same_seed_differ() -> void:
	print("[distinct] two runs with the same seed get different instances")
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	# The first run.
	theCtrl.start_run(770004)
	await process_frame
	var theFirst: String = _theInstanceId(theCtrl)
	_check(theFirst != "", "the first run got an instance id")
	# The run is finished and its slot is freed: the second run with
	# the SAME seed is a NEW instance.
	theCtrl.get("_end_run").call(false)
	await process_frame
	# The slot must be free now.
	_check(_theSlotDto(770004).is_empty(),
		"the finished run's slot was released")
	# The second run with the same seed.
	theCtrl.start_run(770004)
	await process_frame
	var theSecond: String = _theInstanceId(theCtrl)
	_check(theSecond != "", "the second run got an instance id")
	_check(theSecond != theFirst,
		"the two runs have different instance ids",
		"the first: '%s', the second: '%s'" % [theFirst, theSecond])
	theCtrl.queue_free()
	await process_frame


## ---------------------------------------------------------------------------
## 6. the identity survives a resume
## ---------------------------------------------------------------------------
func _test_the_identity_survives_a_resume() -> void:
	print("[resume] the identity survives resume -> save -> reload")
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	theCtrl.start_run(770005)
	await process_frame
	var theOriginal: String = _theInstanceId(theCtrl)
	_check(theOriginal != "", "the run got an instance id")
	# A NEW controller resumes the run: the identity must come back.
	var theSecond: Node = _theController(_MetaWriter.new())
	var theResumed: bool = theSecond.resume_run(770005)
	await process_frame
	_check(theResumed, "the run resumed")
	_check(_theInstanceId(theSecond) == theOriginal,
		"the resumed run keeps the instance id",
		"the resumed: '%s', the original: '%s'" % [
			_theInstanceId(theSecond), theOriginal])
	# The resumed run saves: the checkpoint must still carry the
	# identity -- it must NOT fall back to "".
	theSecond.save_now()
	await process_frame
	var theDto: Dictionary = _theSlotDto(770005)
	_check(str(theDto.get("run_instance_id", "")) == theOriginal,
		"the saved checkpoint keeps the instance id",
		"the checkpoint: '%s', the original: '%s'" % [
			str(theDto.get("run_instance_id", "")), theOriginal])
	# And a RELOAD (a third controller) reads it back.
	var theThird: Node = _theController(_MetaWriter.new())
	var theReloaded: bool = theThird.resume_run(770005)
	await process_frame
	_check(theReloaded, "the reloaded run resumed")
	_check(_theInstanceId(theThird) == theOriginal,
		"the reloaded run keeps the instance id",
		"the reloaded: '%s', the original: '%s'" % [
			_theInstanceId(theThird), theOriginal])
	theCtrl.queue_free()
	theSecond.queue_free()
	theThird.queue_free()
	await process_frame


## ---------------------------------------------------------------------------
## 7. an OLD save stays readable
## ---------------------------------------------------------------------------
func _test_an_old_save_stays_readable() -> void:
	print("[old] an old save with an empty instance id stays readable")
	# A checkpoint with `run_instance_id: ""` -- the shape an OLD save
	# has after the A0.2.1 defaults.
	var theDto: Dictionary = SaveSchemaV5Script.empty_dto()
	theDto["run_id"] = "run_770006"
	theDto["seed"] = 770006
	theDto["game_build"] = "old"
	theDto["rng"] = {"seed": 770006, "state": SaveSchemaV5Script.encode_int64(7)}
	theDto["run_instance_id"] = ""
	theDto["run_status"] = "active"
	theDto["pending_txn"] = {}
	# It must pass the shape gate.
	var theShape: Dictionary = SaveSchemaV5Script.validate_shape(theDto)
	_check(bool(theShape.get("success", false)),
		"the old DTO passes the shape gate",
		"the diagnostics: %s" % str(theShape.get("diagnostics", [])))
	# It must be written and read back.
	var theRepo: Object = RunSaveRepositoryScript.new(ISOLATED_DIR)
	var theWritten: RefCounted = theRepo.save_run_v5(770006, theDto)
	_check(theWritten != null and theWritten.is_ok(),
		"the old DTO is written")
	var theLoaded: RefCounted = theRepo.load_run(770006)
	_check(theLoaded != null and theLoaded.is_ok(),
		"the old DTO is read back")
	var theDecoded: Dictionary = RunCheckpointV5Mapper.from_v5_dto(
		theLoaded.data as Dictionary)
	_check(bool(theDecoded.get("ok", false)),
		"the old DTO decodes")
	# The identity must NOT be silently invented: an old save has no
	# instance, and assigning one would change the meaning of the
	# resume.
	_check(str(theDecoded.get("run_instance_id", "x")) == "",
		"the old save keeps the empty instance id",
		"the instance id: '%s'" % str(theDecoded.get("run_instance_id", "?")))
	# And the resumed run must not silently take a NEW identity either:
	# the empty id means "this save has no instance".
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	var theResumed: bool = theCtrl.resume_run(770006)
	await process_frame
	_check(theResumed, "the old save resumes")
	_check(_theInstanceId(theCtrl) == "",
		"the resumed old save keeps the empty instance id",
		"the instance id: '%s'" % _theInstanceId(theCtrl))
	theCtrl.queue_free()
	await process_frame


## ---------------------------------------------------------------------------
## the existing checkpoint is never overwritten
## ---------------------------------------------------------------------------
## A0.2.2: the slot is occupied INDEPENDENTLY of the profile's pointer.
##
## The scenario: a checkpoint exists on the disk, and the profile points
## at ANOTHER seed (or at 0). The slot must still be occupied -- the
## checkpoint is a run that could be resumed, and overwriting it would
## destroy that run SILENTLY.
##
## The original bytes must survive the refused attempt.
func _test_an_existing_checkpoint_is_never_overwritten() -> void:
	print("[occupied] an existing checkpoint is never overwritten")
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	# A run that leaves a checkpoint behind.
	theCtrl.start_run(770201)
	await process_frame
	_check(not _theSlotDto(770201).is_empty(),
		"the first run wrote a checkpoint")
	var thePath: String = ISOLATED_DIR + "run_770201.tres"
	var theBytesBefore: PackedByteArray = FileAccess.get_file_as_bytes(thePath)
	_check(theBytesBefore.size() > 0, "the checkpoint has bytes")
	# The profile points at ANOTHER seed: the slot is still occupied.
	theCtrl.get("profile").current_run_seed = 770202
	theCtrl.start_run(770201)
	await process_frame
	# The refused attempt must not have replaced the checkpoint.
	var theBytesAfter: PackedByteArray = FileAccess.get_file_as_bytes(thePath)
	_check(theBytesAfter == theBytesBefore,
		"the existing checkpoint's bytes are unchanged",
		"the bytes: %d vs %d" % [theBytesBefore.size(), theBytesAfter.size()])
	# And the instance id of the stored run is still the FIRST one.
	var theDto: Dictionary = _theSlotDto(770201)
	_check(str(theDto.get("run_instance_id", "")) == "770201:1",
		"the stored run is still the first instance",
		"the instance id: '%s'" % str(theDto.get("run_instance_id", "")))
	# The profile pointing at 0 does not free the slot either.
	theCtrl.get("profile").current_run_seed = 0
	theCtrl.start_run(770201)
	await process_frame
	var theBytesAfterZero: PackedByteArray = FileAccess.get_file_as_bytes(thePath)
	_check(theBytesAfterZero == theBytesBefore,
		"a profile without a current seed does not free the slot")
	theCtrl.queue_free()
	await process_frame


## ---------------------------------------------------------------------------
## a finished run frees its seed
## ---------------------------------------------------------------------------
## A0.2.2: the protection is not permanent. When the run is FINISHED and
## its whole slot is deleted, the seed becomes usable again -- otherwise
## a player could never replay a seed.
func _test_a_finished_run_frees_its_seed() -> void:
	print("[occupied] a finished run frees its seed")
	var theMeta: _MetaWriter = _MetaWriter.new()
	var theCtrl: Node = _theController(theMeta)
	theCtrl.start_run(770203)
	await process_frame
	_check(not _theSlotDto(770203).is_empty(), "the run wrote a checkpoint")
	# The slot is occupied: the refused attempt keeps the first run.
	theCtrl.start_run(770203)
	await process_frame
	_check(str(_theSlotDto(770203).get("run_instance_id", "")) == "770203:1",
		"the occupied slot was not overwritten")
	# The run finishes: the whole slot is deleted.
	var theRepo: Object = RunSaveRepositoryScript.new(ISOLATED_DIR)
	_check(theRepo.delete_run(770203), "the slot is deleted")
	_check(_theSlotDto(770203).is_empty(), "the slot is empty")
	# Now the seed is usable again -- and it is a NEW instance.
	theCtrl.start_run(770203)
	await process_frame
	var theDto: Dictionary = _theSlotDto(770203)
	_check(str(theDto.get("run_instance_id", "")) == "770203:2",
		"the reused seed gets a new instance id",
		"the instance id: '%s'" % str(theDto.get("run_instance_id", "")))
	theCtrl.queue_free()
	await process_frame
