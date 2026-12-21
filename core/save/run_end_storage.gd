extends RefCounted
## A0.2.5 (Stage 02.1): the STORAGE of ONE run-end operation.
##
## The end-run transaction needs THREE things that must belong
## together:
##
##   1. the repository that owns the checkpoints,
##   2. the MetaStore that owns the durable MetaProfile,
##   3. the reader of the durable marker, bound to THAT store.
##
## The proof of a committed transaction is the marker's ON THE DISK.
## The repository reads it by ITSELF, through the reader, at the last
## moment before the destructive operation. So the store the marker is
## read from MUST be the store the commit was written to: a reader
## bound to another store would prove nothing, and a commit written
## somewhere else would leave the marker unreadable.
##
## This component makes that pairing STRUCTURAL instead of
## conventional: it holds ONE repository and ONE MetaStore, it binds
## the reader over THAT store, and it writes the profile through THAT
## same store.
##
## The ownership is ONE-DIRECTIONAL and free of cycles:
##
##     RunEndStorage -> Repository -> MarkerReader -> MetaStore
##     RunEndStorage -> MetaStore
##
## Nothing points back: the reader holds ONLY the store, and the
## repository holds the reader. A cycle of RefCounted objects is never
## collected, and Godot reports it as "resources still in use" at exit.
##
## There is deliberately NO global singleton and NO static cache of
## the store or the repository here. The pair belongs to ONE operation
## and dies with it: a cached store would let one operation's reader
## outlive the operation, and the marker it proves would be the marker
## of a DIFFERENT run.

const RunTransactionMarkerReaderScript = preload(
	"res://core/save/run_transaction_marker_reader.gd")

## The repository of the checkpoints.
var repository: Object = null
## The MetaStore of the profile: the durable proof is read from HERE.
var meta_store: Object = null
## The reader of the durable marker, over THIS store.
var marker_reader: Object = null


## Builds the storage of one operation.
##
## The reader is bound HERE, over the store that was handed in, and it
## is installed into the repository: the repository must be able to
## read the durable marker BY ITSELF, because the cleanup is only
## allowed with a marker the repository verified on the disk, never
## with a marker the caller hands in.
func _init(p_repository: Object, p_meta_store: Object) -> void:
	repository = p_repository
	meta_store = p_meta_store
	marker_reader = RunTransactionMarkerReaderScript.new(p_meta_store)
	if repository != null and repository.has_method("set_marker_reader"):
		repository.set_marker_reader(marker_reader)


## Writes the profile through THIS store.
##
## The write and the proof must share one store: a commit written
## somewhere else leaves a marker the reader cannot see, and the
## cleanup would then refuse a transaction that WAS paid. The write
## reports whether the profile is on the disk afterwards.
func write_meta(profile: Object) -> bool:
	if meta_store == null:
		return false
	return bool(meta_store.save_meta(profile))
