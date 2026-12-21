extends SceneTree
## A0.2.5 (Stage 02.1): THE DURABLE MARKER WIRING.
##
## Stage 02.1 proves the PRODUCTION PATH of the durable marker
## verification that the end-run producer will rely on:
##
##   - the proof of a meta commit is read from the PERSISTED store the
##     commit was written to, through the repository's OWN marker
##     reader -- never from the live MetaProfile, never from a writer's
##     own claim, never from a caller-provided marker;
##   - the ONLY destructive path for a confirmed terminal transaction is
##     the repository's verified finalization;
##   - a refusal destroys nothing: the checkpoint and the pending
##     transaction it carries survive.
##
## The scenarios:
##   M1 -- the happy path: the marker is written, the verified cleanup
##        removes the terminal slot;
##   M2 -- no marker: the cleanup refuses, the checkpoint survives;
##   M3 -- the meta write fails: the marker is not confirmed, the
##        cleanup refuses, the checkpoint survives;
##   M4 -- the marker changes between the two repository checks: the
##        cleanup refuses, the checkpoint survives;
##   M5 -- a memory-only writer claims success: there is no durable
##        proof, so the cleanup refuses;
##   M6 -- the production factory over the isolated SaveService
##        overrides passes the SAME repository check as the direct
##        isolated path;
##   M7 -- the write and the read go through DIFFERENT MetaStore
##        instances over one directory: the marker survives a recreated
##        store AND a recreated repository (a process restart);
##   M8 -- the writer and the reader use DIFFERENT directories: the
##        cleanup refuses.
##
## Everything happens in ISOLATED directories. The production saves are
## never touched.

const MetaProfileScript = preload("res://core/progression/meta_profile.gd")
const MetaStoreScript = preload("res://core/save/meta_store.gd")
const RunTransactionRecoveryScript = preload("res://core/save/run_transaction_recovery.gd")
const RunSaveRepositoryScript = preload("res://core/save/run_save_repository.gd")
const RunEndStorageScript = preload("res://core/save/run_end_storage.gd")
const RunSaveFileOpsFaultScript = preload(
	"res://tests/save_repository/support/run_save_file_ops_fault.gd")

const ISOLATED_DIR: String = "user://run_integrity_a025_end_run_txn/"

const THE_KIND: String = "end_run"
const THE_INSTANCE_SEQ: int = 1
const THE_TXN_SEQ: int = 0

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
	await _test_M1_the_happy_path()
	await _test_M2_no_marker()
	await _test_M3_the_meta_write_fails()
	await _test_M4_the_marker_changes_between_the_checks()
	await _test_M5_the_memory_only_writer()
	await _test_M6_the_production_factory()
	await _test_M7_the_restart()
	await _test_M8_the_other_directory()
	# The test overrides MUST NOT leak past this suite: the production
	# pair is built again, and it must not be the isolated one.
	SaveService.set_meta_store_for_test(null)
	SaveService.clear_runs_dir_for_test()
	var theProduction = SaveService.run_end_storage()
	_check(str(theProduction.repository.get("runs_dir"))
			!= ISOLATED_DIR + "m6_runs/",
		"[ISO] the repository override is cleared")
	_check(str(theProduction.meta_store.get("meta_dir"))
			!= ISOLATED_DIR + "m6_meta/",
		"[ISO] the meta store override is cleared")
	# There is NO global cache of the pair: two calls build two
	# DIFFERENT stores, so one operation's reader can never outlive the
	# operation and prove a DIFFERENT run's marker.
	var theFirst = SaveService.run_end_storage()
	var theSecond = SaveService.run_end_storage()
	_check(theFirst.meta_store != theSecond.meta_store,
		"[ISO] the meta store is not cached globally")
	_check(theFirst.repository != theSecond.repository,
		"[ISO] the repository is not cached globally")


# -----------------------------------------------------------------------------
# The helpers
# -----------------------------------------------------------------------------

## The transaction id "<seed>:<instance_seq>:<txn_seq>:<kind>".
func _theTxnId(theSeed: int, theSeq: int) -> String:
	return "%d:%d:%d:%s" % [theSeed, THE_INSTANCE_SEQ, theSeq, THE_KIND]


## The run instance id "<seed>:<instance_seq>".
func _theInstanceId(theSeed: int) -> String:
	return "%d:%d" % [theSeed, THE_INSTANCE_SEQ]


## The ABSOLUTE target the meta profile must reach.
func _theTarget() -> Dictionary:
	return {
		"total_runs": 3,
		"total_wins": 1,
		"best_round": 2,
		"soul_currency": 5,
		"unlocked_units": [&"archer"] as Array[StringName],
	}


## A fresh, empty directory under the isolated tree.
func _theFreshDir(theName: String) -> String:
	var theDir: String = ISOLATED_DIR + theName + "/"
	_theClearDir(theDir)
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(theDir))
	return theDir


## Removes the files of a directory tree and leaves it empty.
func _theClearDir(theDir: String) -> void:
	var theAbs: String = ProjectSettings.globalize_path(theDir)
	if not DirAccess.dir_exists_absolute(theAbs):
		return
	var theHandle: DirAccess = DirAccess.open(theDir)
	if theHandle == null:
		return
	for theFile in theHandle.get_files():
		DirAccess.remove_absolute(ProjectSettings.globalize_path(theDir + theFile))
	for theSub in theHandle.get_directories():
		_theClearDir(theDir + theSub + "/")


## The terminal checkpoint of a run: the state says "finished" and the
## pending transaction carries the rewards the meta profile still owes.
func _theTerminalDto(theSeed: int, theTarget: Dictionary) -> Dictionary:
	return {
		"schema_version": 5,
		"game_build": "",
		"run_id": "run_%d" % theSeed,
		"run_instance_id": _theInstanceId(theSeed),
		"run_status": "finished",
		"seed": theSeed,
		"round_index": 3,
		"phase": "prep",
		"gold": 10,
		"units": [] as Array,
		"items": [] as Array,
		"next_unit_instance_seq": 1,
		"next_item_instance_seq": 1,
		"shop": {
			"offered_ids": [] as Array,
			"merchant": {"discount": 0.5, "offered_item_ids": [] as Array},
		},
		"map": {} as Dictionary,
		"rewards": {"offered_ids": [] as Array, "round_index": 0},
		"rng": {"seed": theSeed, "state": "123456789012345678"},
		"wins": 0,
		"losses": 0,
		"units_killed": 0,
		"lives": 1,
		"xp": 0,
		"level": 1,
		"current_encounter_id": -1,
		"encounter_visited_ids": [] as Array,
		"meta_modifiers": {} as Dictionary,
		"just_visited_merchant": false,
		"pending_txn": {
			"txn_id": _theTxnId(theSeed, THE_TXN_SEQ),
			"kind": THE_KIND,
			"target": theTarget,
		},
	}


## The profile the producer commits: the rewards, the marker, the
## receipt and the completion ledger, exactly as the Stage 01 proof
## contract builds them.
func _theCommittedProfile(theSeed: int, theTarget: Dictionary) -> Object:
	var theBase: Object = MetaProfileScript.new()
	var theApplied: Object = RunTransactionRecoveryScript.apply_absolute(
		theBase, theTarget, _theTxnId(theSeed, THE_TXN_SEQ))
	var theProof: Dictionary = RunTransactionRecoveryScript.apply_completion_proof(
		theApplied, _theInstanceId(theSeed), "finished")
	if not bool(theProof.get("ok", false)):
		return null
	return theProof.get("profile", null)


## The details of a refused operation, as one text.
func _theDetail(theResult: RefCounted) -> String:
	var theText: String = ""
	if theResult == null:
		return theText
	var theDiagnostics: Array = theResult.diagnostics
	if theDiagnostics.is_empty():
		return theText
	var theFirst: Object = theDiagnostics[0]
	return str(theFirst.detail)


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
# The store whose marker changes between two reads
# -----------------------------------------------------------------------------

## A meta store whose profile CHANGES on the disk after the first read.
##
## The change is REAL: the file on the disk is rewritten with another
## profile, so the second read sees another marker. The repository
## re-reads the marker immediately before the destructive operation, and
## the change must be caught there.
class _ChangingStore extends RefCounted:
	var theStore: Object = null
	var theReads: int = 0
	var theOtherProfile: Object = null

	func load_meta() -> Object:
		var theProfile: Object = theStore.load_meta()
		theReads += 1
		if theReads == 1 and theOtherProfile != null:
			# The durable state changes AFTER this read: the next read
			# of the marker sees another transaction.
			theStore.save_meta(theOtherProfile)
		return theProfile

	func save_meta(theProfile: Object) -> bool:
		return bool(theStore.save_meta(theProfile))

	func meta_path() -> String:
		return str(theStore.meta_path())


## A writer that keeps the profile in MEMORY and reports success.
##
## It is the legacy shape of a meta writer: the call says "written",
## but there is no durable byte anywhere. The repository must not
## believe it.
class _MemoryWriter extends RefCounted:
	var theWrites: int = 0
	var theProfile: Object = null

	func write_meta(theProfile: Object) -> bool:
		theWrites += 1
		self.theProfile = theProfile
		return true


# -----------------------------------------------------------------------------
# M1 -- the happy path
# -----------------------------------------------------------------------------

func _test_M1_the_happy_path() -> void:
	print("[M1] the happy path")
	var theSeed: int = 880201
	var theRunsDir: String = _theFreshDir("m1_runs")
	var theMetaDir: String = _theFreshDir("m1_meta")
	var theTarget: Dictionary = _theTarget()
	var theStore: Object = MetaStoreScript.new(theMetaDir)
	var theRepository: RefCounted = RunSaveRepositoryScript.new(theRunsDir)
	# The terminal checkpoint lands FIRST: it carries the evidence of
	# what the meta profile owes.
	var theWritten: RefCounted = theRepository.save_run_v5(
		theSeed, _theTerminalDto(theSeed, theTarget))
	_check(not theWritten.is_error(),
		"[M1] the terminal checkpoint was written",
		"the diagnostics: %s" % str(theWritten.diagnostics))
	# The storage binds the marker reader over the store the commit
	# goes to.
	var theStorage = RunEndStorageScript.new(theRepository, theStore)
	_check(theStorage != null, "[M1] the storage was built")
	_check(theStorage.marker_reader != null,
		"[M1] the storage carries a marker reader")
	# The meta commit: the rewards, the marker and the receipt land in
	# ONE write into the store.
	var theCommitted: Object = _theCommittedProfile(theSeed, theTarget)
	_check(theCommitted != null, "[M1] the committed profile was built")
	_check(bool(theStorage.write_meta(theCommitted)),
		"[M1] the meta profile was written")
	# The verified cleanup: the repository proves the durable marker BY
	# ITSELF and removes the terminal slot.
	var theResult: RefCounted = theRepository.finalize_resolved_pending(
		theSeed, _theTxnId(theSeed, THE_TXN_SEQ),
		_theInstanceId(theSeed), theTarget)
	_check(not theResult.is_error(),
		"[M1] the verified cleanup succeeded",
		"the detail: %s" % _theDetail(theResult))
	_check(not FileAccess.file_exists(theRepository.run_path(theSeed)),
		"[M1] the terminal slot was removed")
	var thePending: Dictionary = theRepository.pending_transaction(theSeed)
	_check(not bool(thePending.get("pending", false)),
		"[M1] the pending transaction is gone")


# -----------------------------------------------------------------------------
# M2 -- no marker
# -----------------------------------------------------------------------------

func _test_M2_no_marker() -> void:
	print("[M2] no marker")
	var theSeed: int = 880202
	var theRunsDir: String = _theFreshDir("m2_runs")
	var theMetaDir: String = _theFreshDir("m2_meta")
	var theTarget: Dictionary = _theTarget()
	var theStore: Object = MetaStoreScript.new(theMetaDir)
	var theRepository: RefCounted = RunSaveRepositoryScript.new(theRunsDir)
	var theWritten: RefCounted = theRepository.save_run_v5(
		theSeed, _theTerminalDto(theSeed, theTarget))
	_check(not theWritten.is_error(), "[M2] the terminal checkpoint was written")
	# NO meta write at all: the store holds no marker.
	var theStorage = RunEndStorageScript.new(theRepository, theStore)
	var theResult: RefCounted = theRepository.finalize_resolved_pending(
		theSeed, _theTxnId(theSeed, THE_TXN_SEQ),
		_theInstanceId(theSeed), theTarget)
	_check(theResult.is_error(),
		"[M2] the cleanup refused without a durable marker",
		"the detail: %s" % _theDetail(theResult))
	_check(_theDetail(theResult).contains("marker"),
		"[M2] the refusal names the missing marker",
		"the detail: %s" % _theDetail(theResult))
	_check(FileAccess.file_exists(theRepository.run_path(theSeed)),
		"[M2] the checkpoint survived")
	var thePending: Dictionary = theRepository.pending_transaction(theSeed)
	_check(bool(thePending.get("pending", false)),
		"[M2] the pending transaction survived")
	_check(str(thePending.get("txn_id", "")) == _theTxnId(theSeed, THE_TXN_SEQ),
		"[M2] the pending transaction is the same one")


# -----------------------------------------------------------------------------
# M3 -- the meta write fails
# -----------------------------------------------------------------------------

func _test_M3_the_meta_write_fails() -> void:
	print("[M3] the meta write fails")
	var theSeed: int = 880203
	var theRunsDir: String = _theFreshDir("m3_runs")
	var theMetaDir: String = _theFreshDir("m3_meta")
	var theTarget: Dictionary = _theTarget()
	var theStore: Object = MetaStoreScript.new(theMetaDir)
	# The write of the profile fails: the bytes never land.
	var theFault: Object = RunSaveFileOpsFaultScript.new()
	theFault.fail_methods = {&"write_bytes_and_flush": true}
	theStore.ops = theFault
	var theRepository: RefCounted = RunSaveRepositoryScript.new(theRunsDir)
	var theWritten: RefCounted = theRepository.save_run_v5(
		theSeed, _theTerminalDto(theSeed, theTarget))
	_check(not theWritten.is_error(), "[M3] the terminal checkpoint was written")
	var theStorage = RunEndStorageScript.new(theRepository, theStore)
	var theCommitted: Object = _theCommittedProfile(theSeed, theTarget)
	_check(not bool(theStorage.write_meta(theCommitted)),
		"[M3] the meta write failed")
	_check(not FileAccess.file_exists(theStore.meta_path()),
		"[M3] no profile landed on the disk")
	var theResult: RefCounted = theRepository.finalize_resolved_pending(
		theSeed, _theTxnId(theSeed, THE_TXN_SEQ),
		_theInstanceId(theSeed), theTarget)
	_check(theResult.is_error(),
		"[M3] the cleanup refused without a confirmed marker",
		"the detail: %s" % _theDetail(theResult))
	_check(FileAccess.file_exists(theRepository.run_path(theSeed)),
		"[M3] the checkpoint survived")
	var thePending: Dictionary = theRepository.pending_transaction(theSeed)
	_check(bool(thePending.get("pending", false)),
		"[M3] the pending transaction survived")


# -----------------------------------------------------------------------------
# M4 -- the marker changes between the two repository checks
# -----------------------------------------------------------------------------

func _test_M4_the_marker_changes_between_the_checks() -> void:
	print("[M4] the marker changes between the two checks")
	var theSeed: int = 880204
	var theRunsDir: String = _theFreshDir("m4_runs")
	var theMetaDir: String = _theFreshDir("m4_meta")
	var theTarget: Dictionary = _theTarget()
	var theRepository: RefCounted = RunSaveRepositoryScript.new(theRunsDir)
	var theWritten: RefCounted = theRepository.save_run_v5(
		theSeed, _theTerminalDto(theSeed, theTarget))
	_check(not theWritten.is_error(), "[M4] the terminal checkpoint was written")
	# The store holds the RIGHT marker first, and another one later.
	var theRealStore: Object = MetaStoreScript.new(theMetaDir)
	var theStore = _ChangingStore.new()
	theStore.theStore = theRealStore
	theStore.theOtherProfile = _theCommittedProfile(
		theSeed + 1, theTarget)
	var theCommitted: Object = _theCommittedProfile(theSeed, theTarget)
	_check(bool(theRealStore.save_meta(theCommitted)),
		"[M4] the first profile was written")
	var theStorage = RunEndStorageScript.new(theRepository, theStore)
	var theResult: RefCounted = theRepository.finalize_resolved_pending(
		theSeed, _theTxnId(theSeed, THE_TXN_SEQ),
		_theInstanceId(theSeed), theTarget)
	_check(theResult.is_error(),
		"[M4] the cleanup refused after the marker changed",
		"the detail: %s" % _theDetail(theResult))
	_check(_theDetail(theResult).contains("changed during the finalization"),
		"[M4] the refusal came from the SECOND check",
		"the detail: %s" % _theDetail(theResult))
	_check(not _theDetail(theResult).contains("does not carry the marker"),
		"[M4] the FIRST check passed",
		"the detail: %s" % _theDetail(theResult))
	_check(FileAccess.file_exists(theRepository.run_path(theSeed)),
		"[M4] the checkpoint survived")
	var thePending: Dictionary = theRepository.pending_transaction(theSeed)
	_check(bool(thePending.get("pending", false)),
		"[M4] the pending transaction survived")


# -----------------------------------------------------------------------------
# M5 -- the memory-only writer
# -----------------------------------------------------------------------------

func _test_M5_the_memory_only_writer() -> void:
	print("[M5] the memory-only writer")
	var theSeed: int = 880205
	var theRunsDir: String = _theFreshDir("m5_runs")
	var theMetaDir: String = _theFreshDir("m5_meta")
	var theTarget: Dictionary = _theTarget()
	var theStore: Object = MetaStoreScript.new(theMetaDir)
	var theRepository: RefCounted = RunSaveRepositoryScript.new(theRunsDir)
	var theWritten: RefCounted = theRepository.save_run_v5(
		theSeed, _theTerminalDto(theSeed, theTarget))
	_check(not theWritten.is_error(), "[M5] the terminal checkpoint was written")
	# The writer says "written" and keeps the profile in memory.
	var theWriter: Object = _MemoryWriter.new()
	var theCommitted: Object = _theCommittedProfile(theSeed, theTarget)
	_check(bool(theWriter.write_meta(theCommitted)),
		"[M5] the memory-only writer reported success")
	_check(theWriter.theWrites == 1, "[M5] the writer was called once")
	_check(not FileAccess.file_exists(theStore.meta_path()),
		"[M5] the writer left no durable byte")
	var theStorage = RunEndStorageScript.new(theRepository, theStore)
	var theResult: RefCounted = theRepository.finalize_resolved_pending(
		theSeed, _theTxnId(theSeed, THE_TXN_SEQ),
		_theInstanceId(theSeed), theTarget)
	_check(theResult.is_error(),
		"[M5] the cleanup refused the unproven claim",
		"the detail: %s" % _theDetail(theResult))
	_check(FileAccess.file_exists(theRepository.run_path(theSeed)),
		"[M5] the checkpoint survived")


# -----------------------------------------------------------------------------
# M6 -- the production factory over the isolated overrides
# -----------------------------------------------------------------------------

func _test_M6_the_production_factory() -> void:
	print("[M6] the production factory")
	var theSeed: int = 880206
	var theRunsDir: String = _theFreshDir("m6_runs")
	var theMetaDir: String = _theFreshDir("m6_meta")
	var theTarget: Dictionary = _theTarget()
	var theStore: Object = MetaStoreScript.new(theMetaDir)
	# The SAME isolated seams the rest of the service uses.
	SaveService.set_meta_store_for_test(theStore)
	SaveService.set_runs_dir_for_test(theRunsDir)
	var theStorage = SaveService.run_end_storage()
	_check(theStorage != null, "[M6] the production factory built a storage")
	_check(theStorage.meta_store == theStore,
		"[M6] the storage uses the overridden store")
	_check(theStorage.repository.get("runs_dir") == theRunsDir,
		"[M6] the storage uses the overridden repository")
	_check(theStorage.marker_reader != null,
		"[M6] the storage carries a marker reader")
	# The very same repository check as the direct isolated path.
	var theWritten: RefCounted = theStorage.repository.save_run_v5(
		theSeed, _theTerminalDto(theSeed, theTarget))
	_check(not theWritten.is_error(),
		"[M6] the terminal checkpoint was written")
	var theCommitted: Object = _theCommittedProfile(theSeed, theTarget)
	_check(bool(theStorage.write_meta(theCommitted)),
		"[M6] the meta profile was written")
	var theResult: RefCounted = theStorage.repository.finalize_resolved_pending(
		theSeed, _theTxnId(theSeed, THE_TXN_SEQ),
		_theInstanceId(theSeed), theTarget)
	_check(not theResult.is_error(),
		"[M6] the verified cleanup succeeded",
		"the detail: %s" % _theDetail(theResult))
	_check(not FileAccess.file_exists(
		theStorage.repository.run_path(theSeed)),
		"[M6] the terminal slot was removed")
	# The overrides are cleared: they must not leak into another suite.
	SaveService.set_meta_store_for_test(null)
	SaveService.clear_runs_dir_for_test()
	# The overrides are cleared HERE, so no later scenario can see them.
	SaveService.set_meta_store_for_test(null)
	SaveService.clear_runs_dir_for_test()
	var theAfter = SaveService.run_end_storage()
	_check(theAfter.meta_store != theStore,
		"[M6] the meta store override does not leak")
	_check(str(theAfter.repository.get("runs_dir")) != theRunsDir,
		"[M6] the repository override does not leak")


# -----------------------------------------------------------------------------
# M7 -- the restart
# -----------------------------------------------------------------------------

func _test_M7_the_restart() -> void:
	print("[M7] the restart")
	var theSeed: int = 880207
	var theRunsDir: String = _theFreshDir("m7_runs")
	var theMetaDir: String = _theFreshDir("m7_meta")
	var theTarget: Dictionary = _theTarget()
	var theWriterStore: Object = MetaStoreScript.new(theMetaDir)
	var theRepository: RefCounted = RunSaveRepositoryScript.new(theRunsDir)
	var theWritten: RefCounted = theRepository.save_run_v5(
		theSeed, _theTerminalDto(theSeed, theTarget))
	_check(not theWritten.is_error(), "[M7] the terminal checkpoint was written")
	var theCommitted: Object = _theCommittedProfile(theSeed, theTarget)
	_check(bool(theWriterStore.save_meta(theCommitted)),
		"[M7] the profile was written by the FIRST store")
	# A SECOND store over the SAME directory: the marker is on the disk,
	# so it is visible to an instance that never wrote it.
	var theReaderStore: Object = MetaStoreScript.new(theMetaDir)
	var theReader: Object = RunEndStorageScript.new(theRepository, theReaderStore).marker_reader
	_check(str(theReader.read_applied_txn_id()) == _theTxnId(theSeed, THE_TXN_SEQ),
		"[M7] the second store sees the durable marker",
		"the marker: %s" % str(theReader.read_applied_txn_id()))
	# The RESTART: a new store AND a new repository over the same
	# directories. The proof must still be there.
	var theRestartStore: Object = MetaStoreScript.new(theMetaDir)
	var theRestartRepository: RefCounted = RunSaveRepositoryScript.new(theRunsDir)
	var theStorage = RunEndStorageScript.new(theRestartRepository, theRestartStore)
	var theResult: RefCounted = theRestartRepository.finalize_resolved_pending(
		theSeed, _theTxnId(theSeed, THE_TXN_SEQ),
		_theInstanceId(theSeed), theTarget)
	_check(not theResult.is_error(),
		"[M7] the restarted cleanup succeeded",
		"the detail: %s" % _theDetail(theResult))
	_check(not FileAccess.file_exists(theRestartRepository.run_path(theSeed)),
		"[M7] the terminal slot was removed after the restart")


# -----------------------------------------------------------------------------
# M8 -- the writer and the reader use different directories
# -----------------------------------------------------------------------------

func _test_M8_the_other_directory() -> void:
	print("[M8] the other directory")
	var theSeed: int = 880208
	var theRunsDir: String = _theFreshDir("m8_runs")
	var theWriterDir: String = _theFreshDir("m8_writer")
	var theReaderDir: String = _theFreshDir("m8_reader")
	var theTarget: Dictionary = _theTarget()
	var theWriterStore: Object = MetaStoreScript.new(theWriterDir)
	var theReaderStore: Object = MetaStoreScript.new(theReaderDir)
	var theRepository: RefCounted = RunSaveRepositoryScript.new(theRunsDir)
	var theWritten: RefCounted = theRepository.save_run_v5(
		theSeed, _theTerminalDto(theSeed, theTarget))
	_check(not theWritten.is_error(), "[M8] the terminal checkpoint was written")
	var theCommitted: Object = _theCommittedProfile(theSeed, theTarget)
	_check(bool(theWriterStore.save_meta(theCommitted)),
		"[M8] the profile was written into the writer directory")
	# The READER points at another directory: there is no marker there.
	var theStorage = RunEndStorageScript.new(theRepository, theReaderStore)
	var theResult: RefCounted = theRepository.finalize_resolved_pending(
		theSeed, _theTxnId(theSeed, THE_TXN_SEQ),
		_theInstanceId(theSeed), theTarget)
	_check(theResult.is_error(),
		"[M8] the cleanup refused: the reader has no marker",
		"the detail: %s" % _theDetail(theResult))
	_check(_theDetail(theResult).contains("marker"),
		"[M8] the refusal names the missing marker",
		"the detail: %s" % _theDetail(theResult))
	_check(FileAccess.file_exists(theRepository.run_path(theSeed)),
		"[M8] the checkpoint survived")
