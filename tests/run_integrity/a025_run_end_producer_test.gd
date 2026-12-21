extends SceneTree
## A0.2.5 (Stage 02.2-A): THE PREPARATION of the run-end transaction.
##
## Stage 02.2-A proves the PREPARATION side of the producer:
##
##   - the rewards are computed on an INDEPENDENT copy of the
##     MetaProfile: the published profile is never mutated, and the
##     copy shares no mutable array with its source;
##   - the unlock is drawn ONCE, and ONLY on a victory: a defeat
##     grants no unlock and spends no RNG at all;
##   - the target is ABSOLUTE and carries all five end_run fields;
##   - the transaction id follows the project contract, is stable and
##     distinguishes two run instances of one seed;
##   - the terminal DTO is built by the canonical v5 mapper, stamped
##     with run_status="finished" and the pending transaction, and it
##     passes BOTH validators;
##   - the preparation writes NOTHING to the disk.
##
## The scenarios:
##   P01 -- a victory with an available unlock;
##   P02 -- a defeat: no unlock and no RNG;
##   P03 -- every unit is already unlocked: no fictitious unlock;
##   P04 -- the upper bound of soul_currency;
##   P05 -- the source profile is unchanged;
##   P06 -- no shared mutable arrays;
##   P07 -- the terminal DTO passes both validators;
##   P08 -- the disk round-trip keeps the whole pending transaction;
##   P09 -- the saved RNG snapshot is the post-reward state;
##   P10 -- the reuse of the prepared data spends no RNG;
##   P11 -- the prepared txn_id and target are stable;
##   P12 -- one seed, two instance ids, two transactions.
##
## Everything happens in ISOLATED directories. The production saves are
## never touched.

const MetaProfileScript = preload("res://core/progression/meta_profile.gd")
const MetaStoreScript = preload("res://core/save/meta_store.gd")
const RunSaveRepositoryScript = preload("res://core/save/run_save_repository.gd")
const RunEndStorageScript = preload("res://core/save/run_end_storage.gd")
const RunEndProducerScript = preload("res://core/progression/run_end_producer.gd")
const RunDomainStateScript = preload("res://core/progression/run_domain_state.gd")
const SaveSchemaV5Script = preload("res://core/save/save_schema_v5.gd")
const RunDomainSemanticValidatorScript = preload(
	"res://core/save/run_domain_semantic_validator.gd")
const RunTransactionOrderScript = preload("res://core/save/run_transaction_order.gd")
const RngServiceScript = preload("res://core/utils/rng_service.gd")
const UnitsMetaScript = preload("res://core/data/units_meta.gd")

const ISOLATED_DIR: String = "user://run_integrity_a025_run_end_producer/"

## The kind of the transaction under test.
const THE_KIND: String = "end_run"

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
	await _test_P01_a_victory_with_an_unlock()
	await _test_P02_a_defeat()
	await _test_P03_everything_is_unlocked()
	await _test_P04_the_soul_currency_bound()
	await _test_P05_the_source_profile_is_unchanged()
	await _test_P06_no_shared_mutable_arrays()
	await _test_P07_the_terminal_dto_passes_the_validators()
	await _test_P08_the_disk_round_trip()
	await _test_P09_the_rng_snapshot()
	await _test_P10_the_reuse_spends_no_rng()
	await _test_P11_the_prepared_transaction_is_stable()
	await _test_P12_one_seed_two_instances()


# -----------------------------------------------------------------------------
# The helpers
# -----------------------------------------------------------------------------

## The check of one assertion. A failure is REPORTED, never raised: the
## suite runs every scenario, so one defect does not hide the others.
func _check(theCondition: bool, theLabel: String, theDetail: String = "") -> void:
	if theCondition:
		_passed += 1
	else:
		_failed += 1
		print("FAIL: %s%s" % [theLabel,
			"" if theDetail == "" else " -- %s" % theDetail])


## A FRESH isolated directory. The old content is removed, so a rerun of
## the suite starts from the same state.
func _theFreshDir(theName: String) -> String:
	var theDir: String = ISOLATED_DIR + theName
	_theRemoveTree(theDir)
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(theDir))
	return theDir


## Removes a directory and everything under it.
func _theRemoveTree(thePath: String) -> void:
	var theDir: DirAccess = DirAccess.open(thePath)
	if theDir == null:
		return
	theDir.list_dir_begin()
	var theName: String = theDir.get_next()
	while theName != "":
		if theName != "." and theName != "..":
			var theFull: String = thePath.path_join(theName)
			if DirAccess.dir_exists_absolute(theFull):
				_theRemoveTree(theFull)
			else:
				DirAccess.remove_absolute(theFull)
		theName = theDir.get_next()
	theDir.list_dir_end()
	DirAccess.remove_absolute(thePath)


## The number of files in a directory (0 when it does not exist).
func _theFileCount(thePath: String) -> int:
	var theCount: int = 0
	var theDir: DirAccess = DirAccess.open(thePath)
	if theDir == null:
		return 0
	theDir.list_dir_begin()
	var theName: String = theDir.get_next()
	while theName != "":
		if theName != "." and theName != "..":
			theCount += 1
		theName = theDir.get_next()
	theDir.list_dir_end()
	return theCount


## A meta profile with the given counters and unlocked units.
func _theProfile(theTotalRuns: int, theTotalWins: int, theSoul: int,
		theBestRound: int, theUnits: Array) -> Object:
	var theProfile: MetaProfileScript = MetaProfileScript.new()
	theProfile.total_runs = theTotalRuns
	theProfile.total_wins = theTotalWins
	theProfile.soul_currency = theSoul
	theProfile.best_round = theBestRound
	theProfile.current_run_seed = 4242
	theProfile.run_instance_seq = 3
	var theList: Array[StringName] = [] as Array[StringName]
	for theUnit in theUnits:
		theList.append(StringName(str(theUnit)))
	theProfile.unlocked_units = theList
	return theProfile


## The live state of one run.
func _theState(theSeed: int, theRound: int, theInstance: String) -> Object:
	var theState = RunDomainStateScript.new()
	theState.seed = theSeed
	theState.round_index = theRound
	theState.run_instance_id = theInstance
	theState.gold = 10
	return theState


## The pieces of the checkpoint, as the mapper receives them.
func _theCheckpoint(thePhase: String = "prep") -> Dictionary:
	return {
		"wire_phase": thePhase,
		"unit_shop": {} as Dictionary,
		"merchant": {} as Dictionary,
		"map": {} as Dictionary,
		"reward": {} as Dictionary,
	}


## The producer over ISOLATED storage. The storage carries the
## repository and the MetaStore together, so the durable proof of the
## later stages is read from the very store the commit was written to.
func _theProducer(theName: String) -> Dictionary:
	var theRuns: String = _theFreshDir(theName + "_runs")
	var theMeta: String = _theFreshDir(theName + "_meta")
	var theRepository: RefCounted = RunSaveRepositoryScript.new(theRuns)
	var theStore: Object = MetaStoreScript.new(theMeta)
	var theStorage: Object = RunEndStorageScript.new(theRepository, theStore)
	return {
		"producer": RunEndProducerScript.new(theStorage),
		"runs_dir": theRuns,
		"meta_dir": theMeta,
	}


## Every field of a profile, as plain data: the comparison must not
## depend on the identity of a container.
func _theProfileFields(theProfile: Object) -> Dictionary:
	var theUnits: Array = []
	for theUnit in theProfile.unlocked_units:
		theUnits.append(str(theUnit))
	var theEnemies: Array = []
	for theEnemy in theProfile.unlocked_enemies:
		theEnemies.append(str(theEnemy))
	var theReceipts: Array = []
	for theReceipt in theProfile.applied_meta_receipts:
		theReceipts.append(JSON.stringify(theReceipt))
	var theCompleted: Array = []
	for theInstance in theProfile.completed_run_instance_ids:
		theCompleted.append(str(theInstance))
	return {
		"version": int(theProfile.version),
		"unlocked_units": theUnits,
		"unlocked_enemies": theEnemies,
		"total_runs": int(theProfile.total_runs),
		"total_wins": int(theProfile.total_wins),
		"best_round": int(theProfile.best_round),
		"total_units_killed": int(theProfile.total_units_killed),
		"soul_currency": int(theProfile.soul_currency),
		"current_run_seed": int(theProfile.current_run_seed),
		"run_instance_seq": int(theProfile.run_instance_seq),
		"applied_meta_txn_id": str(theProfile.applied_meta_txn_id),
		"last_run_instance_id": str(theProfile.last_run_instance_id),
		"applied_meta_receipts": theReceipts,
		"completed_run_instance_ids": theCompleted,
		"battle_speed": float(theProfile.battle_speed),
		"show_damage_numbers": bool(theProfile.show_damage_numbers),
	}


## The prepared operation of a successful preparation.
func _thePrepared(theResult: Dictionary) -> Dictionary:
	return theResult.get("prepared", {}) as Dictionary


## The detail of a repository result: the text of its first diagnostic.
func _theDetail(theResult: RefCounted) -> String:
	if theResult == null:
		return ""
	var theDiagnostics: Array = theResult.diagnostics
	if theDiagnostics.is_empty():
		return ""
	var theFirst: Object = theDiagnostics[0]
	return str(theFirst.detail)


# -----------------------------------------------------------------------------
# P01 -- a victory with an available unlock
# -----------------------------------------------------------------------------

func _test_P01_a_victory_with_an_unlock() -> void:
	print("[P01] a victory with an unlock")
	RngServiceScript.seed_run(70001)
	var theProfile: Object = _theProfile(3, 1, 50, 2, [&"warrior", &"archer"])
	var theState: Object = _theState(111, 3, "111:1")
	var theSetup: Dictionary = _theProducer("p01")
	var theProducer: Object = theSetup.get("producer")
	var theResult: Dictionary = theProducer.prepare(
		true, theProfile, theState, _theCheckpoint())
	_check(bool(theResult.get("ok", false)),
		"[P01] the preparation succeeded",
		str(theResult.get("reason", "")))
	if not bool(theResult.get("ok", false)):
		return
	var thePrepared: Dictionary = _thePrepared(theResult)
	_check(thePrepared.get("won", false) == true,
		"[P01] the prepared operation records the victory")
	_check(int(thePrepared.get("seed", 0)) == 111,
		"[P01] the prepared operation carries the seed")
	_check(str(thePrepared.get("run_instance_id", "")) == "111:1",
		"[P01] the prepared operation carries the run instance")
	_check(str(thePrepared.get("kind", "")) == THE_KIND,
		"[P01] the prepared operation carries the kind")
	var theGranted: Array = thePrepared.get("unlocked", []) as Array
	_check(theGranted.size() == 1,
		"[P01] exactly one unlock was granted",
		"the granted: %s" % str(theGranted))
	if theGranted.size() == 1:
		var theId: String = str(theGranted[0])
		_check(theId != "", "[P01] the granted unit has a name")
		_check(UnitsMetaScript.all_ids().has(StringName(theId)),
			"[P01] the granted unit is a real unit",
			"the granted: %s" % theId)
		_check(not (theId in ["warrior", "archer"]),
			"[P01] the granted unit was not unlocked before")
	var theTarget: Dictionary = thePrepared.get("target", {}) as Dictionary
	_check(int(theTarget.get("total_runs", 0)) == 4,
		"[P01] the target counts the run")
	_check(int(theTarget.get("total_wins", 0)) == 2,
		"[P01] the target counts the win")
	_check(int(theTarget.get("best_round", 0)) == 3,
		"[P01] the target carries the best round")
	if theGranted.size() == 1:
		_check((theTarget.get("unlocked_units", []) as Array).has(str(theGranted[0])),
			"[P01] the target carries the granted unlock")
	# The preparation writes NOTHING.
	_check(_theFileCount(str(theSetup.get("runs_dir", ""))) == 0,
		"[P01] the preparation wrote no checkpoint")
	_check(_theFileCount(str(theSetup.get("meta_dir", ""))) == 0,
		"[P01] the preparation wrote no profile")


# -----------------------------------------------------------------------------
# P02 -- a defeat: no unlock and no RNG
# -----------------------------------------------------------------------------

func _test_P02_a_defeat() -> void:
	print("[P02] a defeat")
	RngServiceScript.seed_run(70002)
	var theBefore: int = RngServiceScript.get_draw_count()
	var theProfile: Object = _theProfile(5, 2, 10, 1, [&"warrior"])
	var theState: Object = _theState(222, 5, "222:1")
	var theSetup: Dictionary = _theProducer("p02")
	var theProducer: Object = theSetup.get("producer")
	var theResult: Dictionary = theProducer.prepare(
		false, theProfile, theState, _theCheckpoint())
	_check(bool(theResult.get("ok", false)),
		"[P02] the preparation succeeded",
		str(theResult.get("reason", "")))
	if not bool(theResult.get("ok", false)):
		return
	var thePrepared: Dictionary = _thePrepared(theResult)
	_check((thePrepared.get("unlocked", []) as Array).is_empty(),
		"[P02] a defeat grants no unlock",
		"the granted: %s" % str(thePrepared.get("unlocked", [])))
	var theTarget: Dictionary = thePrepared.get("target", {}) as Dictionary
	_check((theTarget.get("unlocked_units", []) as Array).is_empty(),
		"[P02] the target carries no unlock")
	_check(int(theTarget.get("total_wins", -1)) == 2,
		"[P02] the target does not count a win")
	_check(int(theTarget.get("total_runs", 0)) == 6,
		"[P02] the target counts the run")
	_check(int(theTarget.get("soul_currency", 0)) == 15,
		"[P02] the target counts the souls of the round")
	var theAfter: int = RngServiceScript.get_draw_count()
	_check(theAfter == theBefore,
		"[P02] a defeat spent no RNG on the unlock",
		"the draws: %d -> %d" % [theBefore, theAfter])


# -----------------------------------------------------------------------------
# P03 -- every unit is already unlocked: no fictitious unlock
# -----------------------------------------------------------------------------

func _test_P03_everything_is_unlocked() -> void:
	print("[P03] everything is unlocked")
	RngServiceScript.seed_run(70003)
	var theAll: Array = []
	for theId in UnitsMetaScript.all_ids():
		theAll.append(str(theId))
	var theProfile: Object = _theProfile(1, 1, 0, 1, theAll)
	var theState: Object = _theState(333, 4, "333:1")
	var theSetup: Dictionary = _theProducer("p03")
	var theProducer: Object = theSetup.get("producer")
	var theResult: Dictionary = theProducer.prepare(
		true, theProfile, theState, _theCheckpoint())
	_check(bool(theResult.get("ok", false)),
		"[P03] the preparation succeeded",
		str(theResult.get("reason", "")))
	if not bool(theResult.get("ok", false)):
		return
	var thePrepared: Dictionary = _thePrepared(theResult)
	_check((thePrepared.get("unlocked", []) as Array).is_empty(),
		"[P03] there is no fictitious unlock",
		"the granted: %s" % str(thePrepared.get("unlocked", [])))
	var theTarget: Dictionary = thePrepared.get("target", {}) as Dictionary
	_check((theTarget.get("unlocked_units", []) as Array).is_empty(),
		"[P03] the target carries no unlock")
	_check(int(theTarget.get("total_wins", 0)) == 2,
		"[P03] the win is still counted")
	_check(int(theTarget.get("total_runs", 0)) == 2,
		"[P03] the run is still counted")


# -----------------------------------------------------------------------------
# P04 -- the upper bound of soul_currency
# -----------------------------------------------------------------------------

func _test_P04_the_soul_currency_bound() -> void:
	print("[P04] the soul currency bound")
	RngServiceScript.seed_run(70004)
	var theProfile: Object = _theProfile(1, 0, 99990, 1, [&"warrior"])
	var theState: Object = _theState(444, 20, "444:1")
	var theSetup: Dictionary = _theProducer("p04")
	var theProducer: Object = theSetup.get("producer")
	var theResult: Dictionary = theProducer.prepare(
		false, theProfile, theState, _theCheckpoint())
	_check(bool(theResult.get("ok", false)),
		"[P04] the preparation succeeded",
		str(theResult.get("reason", "")))
	if not bool(theResult.get("ok", false)):
		return
	var theTarget: Dictionary = _thePrepared(theResult).get(
		"target", {}) as Dictionary
	_check(int(theTarget.get("soul_currency", 0)) == 99999,
		"[P04] the souls are capped at the balance bound",
		"the souls: %d" % int(theTarget.get("soul_currency", 0)))
	_check(int(theProfile.soul_currency) == 99990,
		"[P04] the source profile keeps its souls")


# -----------------------------------------------------------------------------
# P05 -- the source profile is unchanged
# -----------------------------------------------------------------------------

func _test_P05_the_source_profile_is_unchanged() -> void:
	print("[P05] the source profile")
	RngServiceScript.seed_run(70005)
	var theProfile: Object = _theProfile(7, 3, 123, 4, [&"warrior", &"archer"])
	var theBefore: String = JSON.stringify(_theProfileFields(theProfile))
	var theState: Object = _theState(555, 6, "555:1")
	var theSetup: Dictionary = _theProducer("p05")
	var theProducer: Object = theSetup.get("producer")
	var theResult: Dictionary = theProducer.prepare(
		true, theProfile, theState, _theCheckpoint())
	_check(bool(theResult.get("ok", false)),
		"[P05] the preparation succeeded",
		str(theResult.get("reason", "")))
	var theAfter: String = JSON.stringify(_theProfileFields(theProfile))
	_check(theBefore == theAfter,
		"[P05] the source profile is unchanged",
		"before: %s / after: %s" % [theBefore, theAfter])


# -----------------------------------------------------------------------------
# P06 -- no shared mutable arrays
# -----------------------------------------------------------------------------

func _test_P06_no_shared_mutable_arrays() -> void:
	print("[P06] no shared mutable arrays")
	RngServiceScript.seed_run(70006)
	var theProfile: Object = _theProfile(2, 1, 40, 1, [&"warrior"])
	var theState: Object = _theState(666, 2, "666:1")
	var theSetup: Dictionary = _theProducer("p06")
	var theProducer: Object = theSetup.get("producer")
	var theResult: Dictionary = theProducer.prepare(
		true, theProfile, theState, _theCheckpoint())
	_check(bool(theResult.get("ok", false)),
		"[P06] the preparation succeeded",
		str(theResult.get("reason", "")))
	if not bool(theResult.get("ok", false)):
		return
	var thePrepared: Dictionary = _thePrepared(theResult)
	var theTarget: Dictionary = thePrepared.get("target", {}) as Dictionary
	var theDto: Dictionary = thePrepared.get("dto", {}) as Dictionary
	# The SOURCE array is mutated AFTER the preparation: the prepared
	# data must not move with it.
	var theUnits: Array[StringName] = theProfile.unlocked_units
	theUnits.append(&"sentinel")
	_check(not ((theTarget.get("unlocked_units", []) as Array) as Array).has("sentinel"),
		"[P06] the target does not share the profile's unlock array")
	_check((theProfile.unlocked_units as Array).has(&"sentinel"),
		"[P06] the profile's own array is still its own")
	_check(((theDto.get("units", []) as Array) as Array).size() == theState.units.size(),
		"[P06] the DTO carries the state's own unit count")
	# The aliasing that matters: the granted unit must be in the COPY
	# only. A copy that shared the profile's array would have granted
	# the unit INTO the published profile.
	var theGranted: Array = thePrepared.get("unlocked", []) as Array
	if theGranted.size() == 1:
		_check(not (theProfile.unlocked_units as Array).has(
				StringName(str(theGranted[0]))),
			"[P06] the granted unit did not reach the published profile",
			"the granted: %s" % str(theGranted[0]))


# -----------------------------------------------------------------------------
# P07 -- the terminal DTO passes both validators
# -----------------------------------------------------------------------------

func _test_P07_the_terminal_dto_passes_the_validators() -> void:
	print("[P07] the terminal DTO")
	RngServiceScript.seed_run(70007)
	var theProfile: Object = _theProfile(1, 0, 10, 1, [&"warrior"])
	var theState: Object = _theState(777, 2, "777:1")
	var theSetup: Dictionary = _theProducer("p07")
	var theProducer: Object = theSetup.get("producer")
	var theResult: Dictionary = theProducer.prepare(
		true, theProfile, theState, _theCheckpoint())
	_check(bool(theResult.get("ok", false)),
		"[P07] the preparation succeeded",
		str(theResult.get("reason", "")))
	if not bool(theResult.get("ok", false)):
		return
	var thePrepared: Dictionary = _thePrepared(theResult)
	var theDto: Dictionary = thePrepared.get("dto", {}) as Dictionary
	_check(not theDto.is_empty(), "[P07] the terminal DTO was built")
	var theShape: Dictionary = SaveSchemaV5Script.validate_shape(theDto)
	_check(bool(theShape.get("success", false)),
		"[P07] the terminal DTO passes the shape validation",
		"the diagnostics: %s" % str(theShape.get("diagnostics", [])))
	var theSemantic: Dictionary = RunDomainSemanticValidatorScript.validate(theDto)
	_check(bool(theSemantic.get("success", false)),
		"[P07] the terminal DTO passes the semantic validation",
		"the diagnostics: %s" % str(theSemantic.get("diagnostics", [])))
	_check(str(theDto.get("run_status", "")) == "finished",
		"[P07] the DTO is terminal",
		"the status: %s" % str(theDto.get("run_status", "")))
	_check(str(theDto.get("phase", "")) in SaveSchemaV5Script.RESUMABLE_PHASES,
		"[P07] the DTO keeps a resumable wire phase",
		"the phase: %s" % str(theDto.get("phase", "")))
	var thePending: Dictionary = theDto.get("pending_txn", {}) as Dictionary
	_check(thePending.size() == 3,
		"[P07] the pending transaction carries exactly three keys",
		"the pending: %s" % str(thePending.keys()))
	_check(thePending.has("txn_id") and thePending.has("kind")
			and thePending.has("target"),
		"[P07] the pending transaction carries the closed key set")
	_check(str(thePending.get("txn_id", "")) == str(thePrepared.get("txn_id", "")),
		"[P07] the pending transaction names the prepared transaction")
	_check(str(thePending.get("kind", "")) == THE_KIND,
		"[P07] the pending transaction is an end_run")
	_check(JSON.stringify(thePending.get("target", {}))
			== JSON.stringify(thePrepared.get("target", {})),
		"[P07] the pending transaction carries the prepared target")


# -----------------------------------------------------------------------------
# P08 -- the disk round-trip keeps the whole pending transaction
# -----------------------------------------------------------------------------

func _test_P08_the_disk_round_trip() -> void:
	print("[P08] the disk round-trip")
	RngServiceScript.seed_run(70008)
	var theProfile: Object = _theProfile(1, 0, 10, 1, [&"warrior"])
	var theState: Object = _theState(888, 3, "888:1")
	var theSetup: Dictionary = _theProducer("p08")
	var theProducer: Object = theSetup.get("producer")
	var theResult: Dictionary = theProducer.prepare(
		true, theProfile, theState, _theCheckpoint())
	_check(bool(theResult.get("ok", false)),
		"[P08] the preparation succeeded",
		str(theResult.get("reason", "")))
	if not bool(theResult.get("ok", false)):
		return
	var thePrepared: Dictionary = _thePrepared(theResult)
	var theDto: Dictionary = thePrepared.get("dto", {}) as Dictionary
	var theSeed: int = int(thePrepared.get("seed", 0))
	# The repository is the ONLY writer here: the isolated one, over
	# the isolated runs directory.
	var theRuns: String = _theFreshDir("p08_slot")
	var theRepository: RefCounted = RunSaveRepositoryScript.new(theRuns)
	var theWritten: RefCounted = theRepository.save_run_v5(theSeed, theDto)
	_check(not theWritten.is_error(),
		"[P08] the terminal checkpoint was written",
		"the detail: %s" % _theDetail(theWritten))
	# The read-back goes through the repository's OWN slot probe: it is
	# the same normalisation the recovery reads the slot with.
	var theSlot: Dictionary = theRepository.slot_state(theSeed)
	_check(bool(theSlot.get("ok", false)),
		"[P08] the terminal checkpoint was read back",
		"the error: %s" % str(theSlot.get("error", "")))
	if not bool(theSlot.get("ok", false)):
		return
	var theBack: Dictionary = theSlot.get("dto", {}) as Dictionary
	_check(str(theBack.get("run_status", "")) == "finished",
		"[P08] the terminal status survived the round-trip",
		"the status: %s" % str(theBack.get("run_status", "")))
	var thePending: Dictionary = theSlot.get("pending", {}) as Dictionary
	_check(str(thePending.get("txn_id", "")) == str(thePrepared.get("txn_id", "")),
		"[P08] the pending txn_id survived the round-trip")
	_check(str(thePending.get("kind", "")) == THE_KIND,
		"[P08] the pending kind survived the round-trip")
	var theTarget: Dictionary = thePending.get("target", {}) as Dictionary
	var theWanted: Dictionary = thePrepared.get("target", {}) as Dictionary
	for theKey in SaveSchemaV5Script.PENDING_TXN_TARGET_KEYS:
		if theKey == "unlocked_units":
			_check((theTarget.get("unlocked_units", []) as Array).size()
					== (theWanted.get("unlocked_units", []) as Array).size(),
				"[P08] the target's unlock list survived the round-trip")
		else:
			_check(int(theTarget.get(theKey, -1)) == int(theWanted.get(theKey, -2)),
				"[P08] the target's %s survived the round-trip" % theKey,
				"the disk: %s / the prepared: %s"
					% [str(theTarget.get(theKey, "")), str(theWanted.get(theKey, ""))])


# -----------------------------------------------------------------------------
# P09 -- the saved RNG snapshot is the post-reward state
# -----------------------------------------------------------------------------

func _test_P09_the_rng_snapshot() -> void:
	print("[P09] the RNG snapshot")
	RngServiceScript.seed_run(70009)
	var theProfile: Object = _theProfile(1, 0, 10, 1, [&"warrior"])
	var theState: Object = _theState(999, 3, "999:1")
	var theSetup: Dictionary = _theProducer("p09")
	var theProducer: Object = theSetup.get("producer")
	var theResult: Dictionary = theProducer.prepare(
		true, theProfile, theState, _theCheckpoint())
	_check(bool(theResult.get("ok", false)),
		"[P09] the preparation succeeded",
		str(theResult.get("reason", "")))
	if not bool(theResult.get("ok", false)):
		return
	var thePrepared: Dictionary = _thePrepared(theResult)
	var theRng: Dictionary = thePrepared.get("rng", {}) as Dictionary
	var theLive: Dictionary = RngServiceScript.snapshot()
	_check(int(theRng.get("seed", -1)) == int(theLive.get("seed", -2)),
		"[P09] the saved seed is the live seed")
	_check(int(theRng.get("state", -1)) == int(theLive.get("state", -2)),
		"[P09] the saved state is the live state",
		"the saved: %s / the live: %s"
			% [str(theRng.get("state", "")), str(theLive.get("state", ""))])
	_check(RngServiceScript.get_draw_count() > 0,
		"[P09] the victory spent RNG on the unlock")
	var theDtoRng: Dictionary = (thePrepared.get("dto", {}) as Dictionary).get(
		"rng", {}) as Dictionary
	_check(str(theDtoRng.get("state", "")) == SaveSchemaV5Script.encode_int64(
			int(theRng.get("state", 0))),
		"[P09] the checkpoint carries the RNG continuation of the draw")


# -----------------------------------------------------------------------------
# P10 -- the reuse of the prepared data spends no RNG
# -----------------------------------------------------------------------------

func _test_P10_the_reuse_spends_no_rng() -> void:
	print("[P10] the reuse")
	RngServiceScript.seed_run(70010)
	var theProfile: Object = _theProfile(1, 0, 10, 1, [&"warrior"])
	var theState: Object = _theState(1010, 3, "1010:1")
	var theSetup: Dictionary = _theProducer("p10")
	var theProducer: Object = theSetup.get("producer")
	var theFirst: Dictionary = theProducer.prepare(
		true, theProfile, theState, _theCheckpoint())
	_check(bool(theFirst.get("ok", false)),
		"[P10] the preparation succeeded",
		str(theFirst.get("reason", "")))
	var theAfterFirst: int = RngServiceScript.get_draw_count()
	var theSecond: Dictionary = theProducer.prepare(
		true, theProfile, theState, _theCheckpoint())
	_check(bool(theSecond.get("ok", false)),
		"[P10] the repeat of the preparation is accepted",
		str(theSecond.get("reason", "")))
	var theAfterSecond: int = RngServiceScript.get_draw_count()
	_check(theAfterSecond == theAfterFirst,
		"[P10] the repeat spent no RNG",
		"the draws: %d -> %d" % [theAfterFirst, theAfterSecond])


# -----------------------------------------------------------------------------
# P11 -- the prepared txn_id and target are stable
# -----------------------------------------------------------------------------

func _test_P11_the_prepared_transaction_is_stable() -> void:
	print("[P11] the stability")
	RngServiceScript.seed_run(70011)
	var theProfile: Object = _theProfile(1, 0, 10, 1, [&"warrior"])
	var theState: Object = _theState(1111, 3, "1111:1")
	var theSetup: Dictionary = _theProducer("p11")
	var theProducer: Object = theSetup.get("producer")
	var theFirst: Dictionary = theProducer.prepare(
		true, theProfile, theState, _theCheckpoint())
	var theSecond: Dictionary = theProducer.prepare(
		true, theProfile, theState, _theCheckpoint())
	_check(bool(theSecond.get("ok", false)),
		"[P11] the repeat of the preparation is accepted",
		str(theSecond.get("reason", "")))
	var theOne: Dictionary = _thePrepared(theFirst)
	var theTwo: Dictionary = _thePrepared(theSecond)
	_check(str(theOne.get("txn_id", "")) == str(theTwo.get("txn_id", "")),
		"[P11] the prepared txn_id is stable",
		"the first: %s / the second: %s"
			% [str(theOne.get("txn_id", "")), str(theTwo.get("txn_id", ""))])
	_check(JSON.stringify(theOne.get("target", {}))
			== JSON.stringify(theTwo.get("target", {})),
		"[P11] the prepared target is stable")
	_check(JSON.stringify(theOne.get("unlocked", []))
			== JSON.stringify(theTwo.get("unlocked", [])),
		"[P11] the prepared unlock result is stable")


# -----------------------------------------------------------------------------
# P12 -- one seed, two instance ids, two transactions
# -----------------------------------------------------------------------------

func _test_P12_one_seed_two_instances() -> void:
	print("[P12] one seed, two instances")
	RngServiceScript.seed_run(70012)
	var theProfileA: Object = _theProfile(1, 0, 10, 1, [&"warrior"])
	var theStateA: Object = _theState(1212, 3, "1212:1")
	var theSetupA: Dictionary = _theProducer("p12_a")
	var theProducerA: Object = theSetupA.get("producer")
	var theFirst: Dictionary = theProducerA.prepare(
		true, theProfileA, theStateA, _theCheckpoint())
	_check(bool(theFirst.get("ok", false)),
		"[P12] the first preparation succeeded",
		str(theFirst.get("reason", "")))
	var theProfileB: Object = _theProfile(1, 0, 10, 1, [&"warrior"])
	var theStateB: Object = _theState(1212, 3, "1212:2")
	var theSetupB: Dictionary = _theProducer("p12_b")
	var theProducerB: Object = theSetupB.get("producer")
	var theSecond: Dictionary = theProducerB.prepare(
		true, theProfileB, theStateB, _theCheckpoint())
	_check(bool(theSecond.get("ok", false)),
		"[P12] the second preparation succeeded",
		str(theSecond.get("reason", "")))
	var theOne: Dictionary = _thePrepared(theFirst)
	var theTwo: Dictionary = _thePrepared(theSecond)
	_check(str(theOne.get("txn_id", "")) != str(theTwo.get("txn_id", "")),
		"[P12] two run instances of one seed have two transactions",
		"the first: %s / the second: %s"
			% [str(theOne.get("txn_id", "")), str(theTwo.get("txn_id", ""))])
	var theParsedA: Dictionary = RunTransactionOrderScript.parse(
		str(theOne.get("txn_id", "")))
	_check(bool(theParsedA.get("ok", false)),
		"[P12] the prepared transaction id is well formed",
		"the reason: %s" % str(theParsedA.get("reason", "")))
	_check(int(theParsedA.get("seed", 0)) == 1212,
		"[P12] the prepared transaction names the seed")
	_check(str(theParsedA.get("kind", "")) == THE_KIND,
		"[P12] the prepared transaction is an end_run")
	_check(RunTransactionOrderScript.belongs_to_run_instance(
			str(theOne.get("txn_id", "")), str(theOne.get("run_instance_id", ""))),
		"[P12] the prepared transaction belongs to its run instance")
	_check(not RunTransactionOrderScript.belongs_to_run_instance(
			str(theOne.get("txn_id", "")), str(theTwo.get("run_instance_id", ""))),
		"[P12] the transaction of one instance is not the other's")
