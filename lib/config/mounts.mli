(** Mount discovery (spec frontends/linux-desktop.md §2, §3): where a domain is
    asked to be mounted, and which configured domains the kernel mount table
    lists as mounted now. *)

(** The folder the domain is shown at: its [fuse] frontend's [mountPoint]
    without trailing slashes, else its {!sync_root} when it has a [cloud_files]
    frontend; [None] with neither. *)
val configured : Config.domain -> string option

(** The folder a domain presents through Cloud Files (cloud-files §6):
    [syncRoot], else [%USERPROFILE%\tsync\<domain>]. *)
val sync_root : Config.domain -> string

(** The configured domain whose mount point holds [path], with the rest of the
    path: the mount point itself or a prefix of it followed by [/], the longest
    when several hold it (dolphin §2). Lexical: it asks no filesystem. *)
val holding : Config.t -> string -> (Config.domain * string) option

(** Whether [path] is in a folder this domain is shown at, or holds one: its
    {!configured} folder and its File Provider folder when there is one. Folders
    are compared by identity; a last component that is a link is not followed.
    [rsync --move] asks it of a local side, which would name the domain's own
    files. *)
val shows : Config.domain -> string -> bool

(** A mount point as the mount table writes it, decoded (§3.2). *)
val decode : string -> string

(** [(canonical mount point, owner socket)] for every configured domain mounted
    now, read from the config and from [table] (the kernel's, by default) at
    each call. Total: any failure is the empty list. It connects to nothing. *)
val mount_points : ?table:string -> unit -> (string * string) list
