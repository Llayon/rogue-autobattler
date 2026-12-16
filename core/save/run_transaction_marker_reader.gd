extends RefCounted
## A0.2.4: the reader of the DURABLE transaction marker.
##
## The reader is the LEAF of the recovery chain:
##
##     Recovery -> Repository -> MarkerReader -> MetaStore
##
## It holds ONLY the MetaStore. It must not reference the repository and
## it must not reference the recovery component: a reader that pointed
## back would close a reference CYCLE, and a cycle of RefCounted
## objects is never collected.
##
## The answer is read FROM THE DISK at every call. The repository asks
## the reader at the LAST moment before it removes a transaction, so a
## marker that was written after the check cannot be ignored.
##
## A damaged or missing profile yields NO marker: a proof that cannot
## be read is not a proof.

const MetaProfileScript = preload("res://core/progression/meta_profile.gd")

var _meta_store: Object = null


func _init(p_meta_store: Object) -> void:
	_meta_store = p_meta_store


## The marker of the durable profile, as it is on the disk NOW.
func read_applied_txn_id() -> String:
	if _meta_store == null:
		return ""
	var theProfile: Variant = _meta_store.load_meta()
	if theProfile == null or not (theProfile is MetaProfileScript):
		return ""
	return str(theProfile.applied_meta_txn_id)
