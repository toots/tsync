(** The status menu (spec frontends/menu-model.md): pure functions from what
    owners report to an icon, a tooltip and rows. Every string a status menu
    shows is produced here. *)

type action =
  | Nothing
  | Open_folder of string
  | Reveal of { domain : string; rel : string }
  | Set_paused of bool
  | Show_stats
  | Show_codes
  | Copy_code of { domain : string; id : string }
  | Unlock of string
  | Seen_machines of string  (** acknowledges the domain's new machines *)
  | Copy_report  (** the last [status] and [stats] replies onto the clipboard *)
  | Show_passwords
  | Copy_password of { domain : string; id : string }
  | Copy_setup_link of string
  | Quit

type item = {
  label : string;
  enabled : bool;
  icon : string option;  (** a generic freedesktop name *)
  checked : bool option;  (** present on a checkmark row *)
  indent : int;
  action : action;
  submenu : bool;
  children : entry list;
      (** the rows of a submenu given with the row, unlike the fetched content
          of a [submenu] row *)
  vault : string option;
      (** the domain whose vault a header row names, which a client marks with
          the vault's appearance (vault §8.1) *)
}

and entry =
  | Separator
  | Item of item  (** The status icon (§4.1): one of four images. *)

type state = [ `Idle | `Sync | `Paused | `Error ]

(** The icon's freedesktop name, as the Linux tray and the JSON form give it. *)
val icon_name : state -> string

type t = { icon : state; tooltip : string; entries : entry list }

(** {1 Formatters (§3)} *)

val duration : float -> string option
val time_left : remaining:float -> rate:float -> string
val ellipsis : string -> string
val file_icon : string -> string
val progress_bar : moved:int -> total:int -> string

(** {1 The menu (§2, §4, §5)} *)

(** What the model reads of one [status] reply. *)
type status

(** [None] when the reply's [ok] is not [true]. A field of another type than §2
    states is absent; no reply makes this fail. *)
val status_of_json : Yojson.Safe.t -> status option

(** The domains in configuration order, each with its status or [None] when
    unreachable. [quit] is the label of the quit row, absent for a client whose
    process must keep running. [codes] and [passwords] are the code and password
    domains (§5): with none there is no One-time codes or Passwords row. *)
val render :
  ?quit:string ->
  ?codes:string list ->
  ?passwords:string list ->
  (string * status option) list ->
  t

(** {1 Stats submenu (§6)} *)

(** What the model reads of one process's [stats] reply. *)
type stats

(** [None] when the reply's [ok] is not [true]; total as {!status_of_json}. *)
val stats_of_json : Yojson.Safe.t -> stats option

(** The one row shown until the first answer. *)
val stats_placeholder : entry list

(** The rows for the processes that answered; never empty. [report] (default
    [false]) ends them with the Copy report row. *)
val stats : ?report:bool -> stats list -> entry list

(** {1 Codes submenu (§7)} *)

(** What the model reads of one domain's [totp_list] answer. *)
type codes

(** The reply, or [None] when the owner did not answer; total. *)
val codes_of_json : Yojson.Safe.t option -> codes

val codes_placeholder : entry list

(** The code domains in configuration order with their answers; never empty, and
    no row carries a code. *)
val codes : (string * codes) list -> entry list

(** {1 Passwords submenu (§7.1)} *)

(** What the model reads of one domain's [passwords_list] answer. *)
type passwords

(** The reply, or [None] when the owner did not answer; total. *)
val passwords_of_json : Yojson.Safe.t option -> passwords

val passwords_placeholder : entry list

(** The password domains in configuration order with their answers; never empty,
    and no row carries a password. *)
val passwords : (string * passwords) list -> entry list

(** {1 JSON form (§8)} *)

val entry_to_json : entry -> Yojson.Safe.t

(** The inverse of an entry's [action] field; [None] for anything else. *)
val action_of_json : Yojson.Safe.t -> action option

val to_json : t -> Yojson.Safe.t
