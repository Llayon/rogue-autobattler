extends SceneTree

## A0.2.2 -- PART A: the SLOT LIFECYCLE.
##
## D4: `SaveService.delete_run()` removed ONLY the target file, while
## `RunSaveRepository.delete_run()` removed the whole slot. The
## production path therefore left the `.commit-old` behind, and the
## repository's own recovery path ("target missing + valid commit-old
## -> restore") RESURRECTED the deleted slot on the next load.
##
## The contract this suite proves:
##
##   1. ONE removal mechanism: the service delegates to the repository
##   2. the target is removed LAST, so the `.commit-old` can never be
##      restored while the target is gone
##   3. a failed removal is a CONTROLLED REFUSAL: the slot is not
##      declared deleted while generations remain
##   4. the cleanup is REPEATABLE: a retry after an I/O error finishes
##      the job
##   5. after a successful cleanup the slot is GONE and the `.commit-old`
##      does not resurrect it
##   6. a failure on EVERY remove leaves the slot detectable

const RunSaveRepositoryScript = preload("res://core/save/run_save_repository.gd")
const SaveServiceScript = preload("res://core/save/save_service.gd")
const FaultOpsScript = preload(
	"res://tests/save_repository/support/run_save_file_ops_fault.gd")

const ISOLATED_DIR: String = "user://run_integrity_a022_slot/"

var theFailures: int = 0
var theChecks: int = 0


func _init() -> void:
	print("=== A0.2.2 / A: the slot lifecycle ===")
	DirAccess.make_dir_recursive_absolute(
		ProjectSettings.globalize_path(ISOLATED_DIR))
	_test_the_service_delegates_to_the_repository()
	_test_the_whole_slot_is_removed()
	_test_the_target_is_removed_last()
	_test_a_failed_removal_is_a_refusal()
	_test_the_cleanup_is_repeatable()
	_test_the_commit_old_does_not_resurrect_the_slot()
	_test_a_failure_on_every_remove_leaves_the_slot_detectable()
	_test_the_commit_old_failure_keeps_the_target()
	print("=== A0.2.2 / A: the slot lifecycle: %d pass / %d fail ===" % [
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


## A repository over an isolated directory with the given ops.
func _theRepo(theOps: Object = null) -> Object:
	if theOps != null:
		return RunSaveRepositoryScript.new(ISOLATED_DIR, theOps)
	return RunSaveRepositoryScript.new(ISOLATED_DIR)


## The four generations of a slot.
func _theSlotFiles(theSeed: int) -> Dictionary:
	var theBase: String = ISOLATED_DIR + "run_%d.tres" % theSeed
	return {
		"target": theBase,
		"commit_old": theBase + ".commit-old",
		"temp": theBase + ".tmp",
		"backup": theBase + ".legacy-v1.bak",
	}


## Creates all four generations of a slot.
func _theMakeSlot(theSeed: int) -> Dictionary:
	var theFiles: Dictionary = _theSlotFiles(theSeed)
	for theKey in theFiles:
		var f: FileAccess = FileAccess.open(
			theFiles[theKey], FileAccess.WRITE)
		f.store_string("the generation %s" % theKey)
		f.close()
	return theFiles


## Removes every file of the slot.
func _theClearSlot(theSeed: int) -> void:
	var theFiles: Dictionary = _theSlotFiles(theSeed)
	for theKey in theFiles:
		if FileAccess.file_exists(theFiles[theKey]):
			DirAccess.remove_absolute(
				ProjectSettings.globalize_path(theFiles[theKey]))


## ---------------------------------------------------------------------------
## 1. ONE removal mechanism
## ---------------------------------------------------------------------------
func _test_the_service_delegates_to_the_repository() -> void:
	print("[one] the service delegates to the repository")
	# The service's delete_run must go through the repository, so the
	# production path and the test path are the SAME code.
	var theSource: String = FileAccess.get_file_as_string(
		"res://core/save/save_service.gd")
	_check(theSource.find("_run_repository().delete_run") >= 0
			or theSource.find("repository.delete_run") >= 0,
		"the service's delete_run goes through the repository",
		"the service must not remove the files itself")
	# And the service's own single-file removal is GONE.
	_check(theSource.find("dir.remove(path.get_file())") < 0,
		"the service no longer removes the single target file",
		"the single-file removal is the D4 defect")


## ---------------------------------------------------------------------------
## 2. the whole slot is removed
## ---------------------------------------------------------------------------
func _test_the_whole_slot_is_removed() -> void:
	print("[whole] the whole slot is removed")
	var theSeed: int = 700001
	_theClearSlot(theSeed)
	_theMakeSlot(theSeed)
	var theRepo: Object = _theRepo()
	var theRemoved: bool = theRepo.delete_run(theSeed)
	_check(theRemoved, "the removal succeeds")
	var theFiles: Dictionary = _theSlotFiles(theSeed)
	for theKey in theFiles:
		_check(not FileAccess.file_exists(theFiles[theKey]),
			"the generation is gone: %s" % theKey)


## ---------------------------------------------------------------------------
## 3. the target is removed LAST
## ---------------------------------------------------------------------------
func _test_the_target_is_removed_last() -> void:
	print("[order] the target is removed last")
	var theSeed: int = 700002
	_theClearSlot(theSeed)
	_theMakeSlot(theSeed)
	# The fault seam counts the remove calls: the N-th one fails.
	# With the target LAST, failing the FIRST remove leaves the target
	# on the disk -- and then the `.commit-old` can NOT be restored,
	# because the recovery only restores when the target is MISSING.
	for theFailAt in [0, 1, 2]:
		_theClearSlot(theSeed)
		_theMakeSlot(theSeed)
		var theOps = FaultOpsScript.new()
		theOps.fail_methods[&"remove"] = true
		theOps.fail_after = theFailAt
		var theRepo: Object = _theRepo(theOps)
		var theRemoved: bool = theRepo.delete_run(theSeed)
		_check(not theRemoved,
			"the removal fails when the %d-th remove fails" % theFailAt)
		var theFiles: Dictionary = _theSlotFiles(theSeed)
		var theTargetExists: bool = FileAccess.file_exists(theFiles["target"])
		if theFailAt < 3:
			# The target was not reached yet: it MUST still be there.
			_check(theTargetExists,
				"the target survives when the %d-th remove fails" % theFailAt,
				"the target must be removed LAST")
		# The critical property: as long as the target is there, the
		# commit-old can NOT be restored over it.
		#
		# The probe is the TARGET'S BYTES: the recovery restores the
		# commit-old only when the target is MISSING, so a present
		# target must keep its own bytes. (The fixture's bytes are not
		# a valid checkpoint, so the LOAD may fail -- that is a
		# different question. The restoration is what matters here.)
		if theTargetExists:
			var theBytes: PackedByteArray = FileAccess.get_file_as_bytes(
				theFiles["target"])
			var theText: String = theBytes.get_string_from_utf8()
			_check(theText.find("the generation target") >= 0,
				"the target keeps its own bytes: the commit-old was not restored over it",
				"the target's bytes: %s" % theText.substr(0, 60))


## ---------------------------------------------------------------------------
## 4. a failed removal is a CONTROLLED REFUSAL
## ---------------------------------------------------------------------------
func _test_a_failed_removal_is_a_refusal() -> void:
	print("[refusal] a failed removal is a controlled refusal")
	var theSeed: int = 700003
	_theClearSlot(theSeed)
	_theMakeSlot(theSeed)
	var theOps = FaultOpsScript.new()
	theOps.fail_methods[&"remove"] = true
	theOps.fail_after = 0
	var theRepo: Object = _theRepo(theOps)
	var theRemoved: bool = theRepo.delete_run(theSeed)
	_check(not theRemoved, "the removal reports a failure")
	# The generations that could not be removed are STILL THERE: the
	# removal must not claim a deletion it did not perform.
	var theFiles: Dictionary = _theSlotFiles(theSeed)
	var theTargetExists: bool = FileAccess.file_exists(theFiles["target"])
	var theCommitExists: bool = FileAccess.file_exists(theFiles["commit_old"])
	_check(theTargetExists or theCommitExists,
		"the slot's generations are still on the disk after a refusal",
		"the target: %s, the commit-old: %s" % [theTargetExists, theCommitExists])
	# The slot must still be DETECTABLE: the controller's stale-pointer
	# handling depends on it.
	_check(theRepo.list_saved_seeds().has(theSeed),
		"the slot is still detectable after a refusal",
		"the seeds: %s" % str(theRepo.list_saved_seeds()))


## ---------------------------------------------------------------------------
## 5. the cleanup is REPEATABLE
## ---------------------------------------------------------------------------
func _test_the_cleanup_is_repeatable() -> void:
	print("[repeat] the cleanup is repeatable after an I/O error")
	var theSeed: int = 700004
	_theClearSlot(theSeed)
	_theMakeSlot(theSeed)
	# The first attempt fails on the FIRST remove.
	var theFailing = FaultOpsScript.new()
	theFailing.fail_methods[&"remove"] = true
	theFailing.fail_after = 0
	var theFailingRepo: Object = _theRepo(theFailing)
	_check(not theFailingRepo.delete_run(theSeed),
		"the first removal fails")
	# The retry -- with a HEALTHY ops -- finishes the job.
	var theHealthyRepo: Object = _theRepo()
	var theRemoved: bool = theHealthyRepo.delete_run(theSeed)
	_check(theRemoved, "the retry succeeds")
	var theFiles: Dictionary = _theSlotFiles(theSeed)
	for theKey in theFiles:
		_check(not FileAccess.file_exists(theFiles[theKey]),
			"the retry removed the generation: %s" % theKey)
	# And the slot is really gone.
	_check(not theHealthyRepo.list_saved_seeds().has(theSeed),
		"the slot is gone after the retry")


## ---------------------------------------------------------------------------
## 6. the commit-old does not resurrect the slot
## ---------------------------------------------------------------------------
func _test_the_commit_old_does_not_resurrect_the_slot() -> void:
	print("[resurrect] the commit-old does not resurrect the deleted slot")
	var theSeed: int = 700005
	_theClearSlot(theSeed)
	_theMakeSlot(theSeed)
	var theRepo: Object = _theRepo()
	var theRemoved: bool = theRepo.delete_run(theSeed)
	_check(theRemoved, "the removal succeeds")
	# The load must NOT resurrect anything.
	var theLoaded: RefCounted = theRepo.load_run(theSeed)
	_check(theLoaded == null or not theLoaded.is_ok(),
		"the load does not resurrect the deleted slot")
	# The slot is not in the discovery list.
	_check(not theRepo.list_saved_seeds().has(theSeed),
		"the slot is not discoverable")
	var theSeeds: Array = theRepo.list_saved_seeds()
	_check(not theSeeds.has(theSeed), "the slot is not in the seed list")


## ---------------------------------------------------------------------------
## 7. a failure on EVERY remove leaves the slot detectable
## ---------------------------------------------------------------------------
func _test_a_failure_on_every_remove_leaves_the_slot_detectable() -> void:
	print("[detect] a failure on every remove leaves the slot detectable")
	var theSeed: int = 700006
	_theClearSlot(theSeed)
	_theMakeSlot(theSeed)
	var theOps = FaultOpsScript.new()
	theOps.fail_methods[&"remove"] = true
	theOps.fail_after = 0
	var theRepo: Object = _theRepo(theOps)
	var theRemoved: bool = theRepo.delete_run(theSeed)
	_check(not theRemoved, "the removal reports a failure")
	# Every generation is still there: nothing was deleted, so nothing
	# may be claimed.
	var theFiles: Dictionary = _theSlotFiles(theSeed)
	for theKey in theFiles:
		_check(FileAccess.file_exists(theFiles[theKey]),
			"the generation survived the failed removal: %s" % theKey)
	# And the cleanup after the fault is healed removes them all.
	var theHealthyRepo: Object = _theRepo()
	_check(theHealthyRepo.delete_run(theSeed),
		"the healed cleanup succeeds")
	for theKey in theFiles:
		_check(not FileAccess.file_exists(theFiles[theKey]),
			"the healed cleanup removed the generation: %s" % theKey)


## ---------------------------------------------------------------------------
## 8. the commit-old failure keeps the target
## ---------------------------------------------------------------------------
## A0.2.2: the cleanup STOPS at the first failure.
##
## The scenario: the removal of the `.commit-old` fails. The target
## MUST stay on the disk -- it is the slot's authoritative generation,
## and the `.commit-old` is exactly what the recovery restores WHEN THE
## TARGET IS MISSING. Deleting the target after a failed `.commit-old`
## removal would leave the slot with neither the target nor a removable
## `.commit-old`.
##
## After the error is lifted, the retry succeeds and the slot does not
## come back.
func _test_the_commit_old_failure_keeps_the_target() -> void:
	print("[commit-old] the commit-old failure keeps the target")
	var theSeed: int = 700007
	_theClearSlot(theSeed)
	_theMakeSlot(theSeed)
	var theFiles: Dictionary = _theSlotFiles(theSeed)
	# The fault seam fails the remove of the COMMIT-OLD. The order is
	# .backup, .tmp, .commit-old, target -- so the third remove fails.
	# The ONCE mode: exactly the third remove (the commit-old) fails
	# and the later one -- the TARGET -- would succeed. So the
	# fail-fast contract is observable: without it, the target would
	# be deleted.
	var theOps = FaultOpsScript.new()
	theOps.fail_methods[&"remove"] = true
	theOps.fail_once_after = 2
	var theRepo: Object = _theRepo(theOps)
	var theRemoved: bool = theRepo.delete_run(theSeed)
	_check(not theRemoved, "the removal reports the failure")
	# The TARGET must still be there.
	_check(FileAccess.file_exists(theFiles["target"]),
		"the target survives a failed commit-old removal",
		"the target must not be deleted after the cleanup stopped")
	# And the commit-old is still there (the removal failed).
	_check(FileAccess.file_exists(theFiles["commit_old"]),
		"the commit-old survives its failed removal")
	# The target keeps its own bytes: the commit-old was not restored.
	var theBytes: PackedByteArray = FileAccess.get_file_as_bytes(
		theFiles["target"])
	_check(theBytes.get_string_from_utf8().find("the generation target") >= 0,
		"the target keeps its own bytes")
	# After the error is lifted, the retry succeeds.
	var theHealthyRepo: Object = _theRepo()
	_check(theHealthyRepo.delete_run(theSeed), "the retry succeeds")
	for theKey in theFiles:
		_check(not FileAccess.file_exists(theFiles[theKey]),
			"the retry removed the generation: %s" % theKey)
	# And the slot does not come back.
	var theLoaded: RefCounted = theHealthyRepo.load_run(theSeed)
	_check(theLoaded == null or not theLoaded.is_ok(),
		"the slot does not come back after the successful retry")
	_check(not theHealthyRepo.list_saved_seeds().has(theSeed),
		"the slot is not discoverable after the successful retry")
