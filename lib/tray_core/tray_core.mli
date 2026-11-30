(** A tray's work apart from drawing it (linux-tray.md §5–§6, cloud-files.md
    §15): the platform creates it with what it draws and runs {!poll} in a
    fiber; the menu's openings call {!opened} and its clicks {!run_action}, and
    the process ends when {!finished} resolves. The platform's functions are
    called from fibers, never while a lock of this module is held. *)

open Tsync_menu

type platform = {
  menu : Menu_model.t -> unit;  (** the icon, tooltip and rows of a refresh *)
  children : Menu_model.action -> Menu_model.entry list -> unit;
      (** the rows of the submenu row with that action: stats, codes or
          passwords *)
  marks : ((string * string) list -> unit) option;
      (** the vault marks of the code domains, by domain (vault §8.1); [None]
          for a menu that draws none, so none is fetched *)
  notify : string -> string -> unit;  (** a summary and a body *)
  copy : string -> (unit, string) result;
      (** a one-time code onto the clipboard, never logged nor kept *)
  show : folder:bool -> string -> unit;
      (** a folder opened, or a file's folder with the file selected *)
  ask_secret : title:string -> string -> string option;
      (** a hidden entry; [None] when the user cancels *)
  can_ask : unit -> (unit, string) result;
  code_domains : string list -> string list;
      (** of the domains listing totp or passwords, those whose secrets it can
          copy *)
}

type t

(** [quit] labels the quit row. *)
val create : quit:string -> platform -> t

(** Refreshes now, then every [poll_interval], for as long as the process. *)
val poll : t -> unit

(** At an opening of the menu: the stats, codes and passwords rows, debounced.
*)
val opened : t -> unit

val run_action : t -> Menu_model.action -> unit

(** {1 The view interface (linux-tray §4)}

    What a popup drawn by another process reads and does through the tray: the
    Linux tray serves it on D-Bus, the Windows tray on its popup's pipe.
    {!view_requests} are the owner requests a view may relay; none answers a
    secret. *)

val view_requests : string list

(** [{"menu", "domains"}]: [menu] as last drawn, the configured domains in
    configuration order. *)
val view_state : t -> Menu_model.t option -> Yojson.Safe.t

(** One request to the named domain's owner, checked at once and sent when the
    returned function runs, which waits on the owner; it answers [None] for no
    answer or no such domain. [Error `Denied] for a request not in
    {!view_requests}, [Error `Invalid] for one that is not a JSON object. *)
val view_ask :
  t ->
  string ->
  Yojson.Safe.t ->
  (unit -> Yojson.Safe.t option, [ `Denied | `Invalid ]) result

(** Runs an action of menu-model §8's JSON form once it is done: [Ok ""], or for
    a copy that failed [Ok reason], with no notice, the view showing the outcome
    itself. [Error ()] for JSON that is no action. *)
val view_run : t -> Yojson.Safe.t -> (string, unit) result

(** Resolved with the exit status when the menu's Quit is chosen. *)
val finished : t -> int Tsync_core.Rt.Promise.t
