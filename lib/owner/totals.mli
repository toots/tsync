(** What a store holds of a domain, counted behind the status report (spec 07
    §5.5). [Report] keeps one value per store and precision, and calls {!ask}
    for each report that wants totals. *)

type t

val create : unit -> t

(** The last count. Starts a count when there is none or on [reload], one at a
    time; not [exact], it lists one chunk shard in 64 and scales, unless the
    store is small enough to count in one listing. The reply is [exact] when
    nothing in it is estimated. *)
val ask :
  t ->
  Tsync_store.Store.t ->
  Tsync_core.Domain_name.t ->
  exact:bool ->
  reload:bool ->
  Tsync_status.Status_report.totals
