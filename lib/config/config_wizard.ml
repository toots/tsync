open Tsync_core

type prompt = { label : string; default : string option; secret : bool }
type io = { ask : prompt -> string; say : string -> unit }
type json = Yojson.Safe.t

let default_versioning = "true"
let default_max_cache = "1 GiB"
let fields = function `Assoc l -> l | _ -> []
let get j k = List.assoc_opt k (fields j)

(* Keys keep their place; a new key goes last. *)
let set j k v =
  let l = fields j in
  if List.mem_assoc k l then
    `Assoc (List.map (fun (k', x) -> if k' = k then (k, v) else (k', x)) l)
  else `Assoc (l @ [(k, v)])

let unset j k = `Assoc (List.filter (fun (k', _) -> k' <> k) (fields j))

let show = function
  | `String s -> Some s
  | `Bool b -> Some (string_of_bool b)
  | `Int i -> Some (string_of_int i)
  | `Float f -> Some (Printf.sprintf "%g" f)
  | `List l ->
      Some
        (String.concat ", "
           (List.filter_map (function `String s -> Some s | _ -> None) l))
  | _ -> None

let typed (kind : Field_spec.kind) s : (json, string) result =
  match kind with
    | String | Path -> Ok (`String s)
    | Size -> (
        match Config.parse_size s with
          | Some _ -> Ok (`String s)
          | None -> Error "a size such as 8M or 1.5 GiB")
    | Bool -> (
        match Config.bool_of_string_opt s with
          | Some b -> Ok (`Bool b)
          | None -> Error "answer yes or no")
    | Bool_or_string ->
        Ok
          (match Config.bool_of_string_opt s with
            | Some b -> `Bool b
            | None -> `String s)
    | Int -> (
        match int_of_string_opt s with
          | Some i -> Ok (`Int i)
          | None -> Error "a whole number")
    | Float -> (
        match float_of_string_opt s with
          | Some f -> Ok (`Float f)
          | None -> Error "a number")
    | List ->
        Ok
          (`List
             (List.filter_map
                (fun x ->
                  match String.trim x with "" -> None | x -> Some (`String x))
                (String.split_on_char ',' s)))

(* Blank keeps the current value; a required field without one is asked
   again; a check's refusal is said and asked again. A default the parser
   applies itself stays out of the file; [write_default] writes the wizard's
   own (§5.9) and those the parser requires. A field with no value shows its
   [blank] note: what leaving it so means. *)
let rec field io j ?(secret = false) ?(required = false)
    ?(check = fun _ -> None) ?(write_default = false) ?(reset = false) ?default
    ?blank name label kind =
  let current = Option.bind (get j name) show in
  let shown = if secret && current <> None then Some "(kept)" else current in
  let prompt_label =
    match (current, blank) with
      | None, Some note -> Printf.sprintf "%s (blank: %s)" label note
      | _ -> label
  in
  let answer =
    String.trim
      (io.ask
         {
           label = prompt_label;
           default = (match shown with Some _ -> shown | None -> default);
           secret;
         })
  in
  let value =
    if answer = "" then (
      match (current, default) with
        | Some _, _ -> None
        | None, Some d when write_default -> Some d
        | None, _ -> None)
    else Some answer
  in
  match value with
    | Some "-" when reset -> unset j name
    | None when required && current = None ->
        io.say (label ^ " is required");
        field io j ~secret ~required ~check ~write_default ~reset ?default
          ?blank name label kind
    | None -> j
    | Some v -> (
        match
          Option.fold
            ~none:(typed kind v |> Result.map Option.some)
            ~some:(fun e -> Error e)
            (check v)
        with
          | Ok (Some x) -> set j name x
          | Ok None -> j
          | Error e ->
              io.say (label ^ ": " ^ e);
              field io j ~secret ~required ~check ~write_default ~reset ?default
                ?blank name label kind)

(* 05 §2.1, 07 §5.9: an advanced key is asked about in the advanced mode
   only, where "-" removes it: the value is the main's or the default again. *)
let advanced_field io ~advanced j ?check name label kind =
  if advanced then
    field io j ?check ~reset:true name (label ^ " (-: unset)") kind
  else j

let spec_fields io j (specs : Field_spec.field list) =
  List.fold_left
    (fun j (f : Field_spec.field) ->
      field io j ~secret:f.secret ~required:f.required ~check:f.check
        ?default:f.default ?blank:f.blank f.name f.label f.kind)
    j specs

let choose io ~label ~default options =
  let rec go () =
    let a =
      String.trim
        (io.ask
           {
             label = label ^ " (" ^ String.concat ", " options ^ ")";
             default = Some default;
             secret = false;
           })
    in
    let a = if a = "" then default else a in
    if List.mem a options then a
    else (
      io.say (a ^ " is not one of " ^ String.concat ", " options);
      go ())
  in
  go ()

(* 11 §11: the stores of one backend type in a deployment's outputs, each with
   the backend fields it decides, [None] for a null: there is none. *)
let stores_of_outputs ~btype outputs =
  match Yojson.Safe.from_string outputs with
    | exception Yojson.Json_error _ -> []
    | j ->
        let value name = Option.bind (get j name) (fun o -> get o "value") in
        let strings j =
          List.filter_map
            (function
              | k, `String s -> Some (k, Some s)
              | k, `Null -> Some (k, None)
              | _ -> None)
            (fields j)
        in
        let secrets = Option.value ~default:`Null (value "store_secrets") in
        List.filter_map
          (fun (name, store) ->
            if get store "type" = Some (`String btype) then
              Some
                ( name,
                  List.remove_assoc "type" (strings store)
                  @ strings (Option.value ~default:`Null (get secrets name)) )
            else None)
          (fields (Option.value ~default:`Null (value "stores")))

(* 11 §13: the shell answers 127 for a program it cannot find. *)
let deployment_outputs dir =
  let run cli =
    let cmd =
      Printf.sprintf "%s -chdir=%s output -json 2>/dev/null"
        (Filename.quote cli) (Filename.quote dir)
    in
    let ic = Unix.open_process_in cmd in
    let out =
      match In_channel.input_all ic with
        | out -> out
        | exception e ->
            ignore (Unix.close_process_in ic);
            raise e
    in
    match Unix.close_process_in ic with
      | WEXITED 0 -> `Outputs out
      | WEXITED 127 -> `Not_installed
      | _ -> `Failed
  in
  match Sys.getenv_opt "TSYNC_TF" with
    | Some cli when cli <> "" -> run cli
    | _ -> ( match run "tofu" with `Not_installed -> run "terraform" | r -> r)

(* 11 §11: the store holding the backend's bucket, else the first. *)
let default_store b stores =
  match
    List.find_opt
      (fun (_, filled) ->
        match (List.assoc_opt "bucket" filled, get b "bucket") with
          | Some (Some bucket), Some (`String current) -> bucket = current
          | _ -> false)
      stores
  with
    | Some (name, _) -> name
    | None -> fst (List.hd stores)

(* [None] when no deployment was read. *)
let filled_from_deployment io ~btype b =
  let dir =
    String.trim
      (io.ask
         {
           label = "fill from the deployment in directory (blank to skip)";
           default = None;
           secret = false;
         })
  in
  if dir = "" then None
  else (
    match deployment_outputs dir with
      | `Not_installed ->
          io.say "neither tofu nor terraform is installed";
          None
      | `Failed ->
          io.say "no outputs could be read there";
          None
      | `Outputs outputs -> (
          match stores_of_outputs ~btype outputs with
            | [] ->
                io.say ("that deployment has no " ^ btype ^ " store");
                None
            | [(_, filled)] -> Some filled
            | stores ->
                let default = default_store b stores in
                Some
                  (List.assoc
                     (choose io ~label:"store" ~default (List.map fst stores))
                     stores)))

(* 11 §11: the deployment's fields over the backend's own, a null removing
   one; the changed ones are named, a secret without its value. *)
let from_deployment io (specs : Field_spec.field list) b filled =
  let change (b, changed) (k, v) =
    match List.find_opt (fun (f : Field_spec.field) -> f.name = k) specs with
      | None -> (b, changed)
      | Some f -> (
          let current = get b k in
          let was =
            match Option.bind current show with
              | Some old when not f.secret -> Printf.sprintf " (was %s)" old
              | _ -> ""
          in
          match v with
            | None when current = None -> (b, changed)
            | None -> (unset b k, (f.label ^ " removed" ^ was) :: changed)
            | Some v when current = Some (`String v) -> (b, changed)
            | Some v -> (set b k (`String v), (f.label ^ was) :: changed))
  in
  let b, changed = List.fold_left change (b, []) filled in
  if changed <> [] then
    io.say ("from the deployment: " ^ String.concat ", " (List.rev changed));
  b

let backend io ~advanced ~has_main b =
  let types = List.filter Config.held_here (Tsync_store.Driver.names ()) in
  let fresh = if List.mem "local" types then "local" else List.hd types in
  let btype =
    choose io ~label:"type"
      ~default:(Option.value ~default:fresh (Option.bind (get b "type") show))
      types
  in
  let b = set b "type" (`String btype) in
  let b = field io b ~required:true "name" "backend name" String in
  let cloud = btype <> "local" in
  let b =
    field io b "role" "role (main, replica, backfill, readOnly)"
      ~default:(if cloud && has_main then "replica" else "main")
      ~write_default:true
      ~check:(fun r ->
        if List.mem r ["main"; "replica"; "backfill"; "readOnly"] then None
        else Some "one of main, replica, backfill, readOnly")
      String
  in
  let b =
    if cloud then advanced_field io ~advanced b "link" "link" String else b
  in
  match Tsync_store.Driver.find btype with
    | None -> b
    | Some d ->
        let filled =
          if btype = "s3" || btype = "gcs" then
            filled_from_deployment io ~btype b
          else None
        in
        let b, fields =
          match filled with
            | None -> (b, d.fields)
            | Some filled ->
                let decided = List.map fst filled in
                ( from_deployment io d.fields b filled,
                  List.filter
                    (fun (f : Field_spec.field) ->
                      not (List.mem f.name decided))
                    d.fields )
        in
        spec_fields io b fields

let list_of j k = match get j k with Some (`List l) -> l | _ -> []

(* A pick of the list: [N] or [e N] edits, [r N] removes. *)
let pick ~count s =
  let number n =
    match int_of_string_opt n with
      | Some i when i >= 1 && i <= count -> Some (i - 1)
      | _ -> None
  in
  match List.filter (( <> ) "") (String.split_on_char ' ' s) with
    | [n] | ["e"; n] -> Option.map (fun i -> `Edit i) (number n)
    | ["r"; n] -> Option.map (fun i -> `Remove i) (number n)
    | _ -> None

(* An empty list goes straight to its first item: a domain needs one. *)
let edit_list io ~noun ~describe ~one items =
  let rec loop items =
    List.iteri
      (fun i x -> io.say (Printf.sprintf "  %d. %s" (i + 1) (describe x)))
      items;
    match
      String.trim
        (io.ask
           {
             label =
               Printf.sprintf "%s: a number to edit, [a]dd, [r]emove N, [d]one"
                 noun;
             default = Some "d";
             secret = false;
           })
    with
      | "" | "d" -> items
      | "a" -> loop (items @ [one items (`Assoc [])])
      | s -> (
          match pick ~count:(List.length items) s with
            | Some (`Edit i) ->
                loop
                  (List.mapi
                     (fun k x -> if k = i then one items x else x)
                     items)
            | Some (`Remove i) -> loop (List.filteri (fun k _ -> k <> i) items)
            | None ->
                io.say "a number of the list, a, r N or d";
                loop items)
  in
  loop (if items = [] then [one [] (`Assoc [])] else items)

let rec yes io ~default label =
  match
    Config.bool_of_string_opt
      (match
         String.trim
           (io.ask
              {
                label;
                default = Some (if default then "yes" else "no");
                secret = false;
              })
       with
        | "" -> string_of_bool default
        | a -> a)
  with
    | Some b -> b
    | None ->
        io.say "answer yes or no";
        yes io ~default label

let frontend_type = function
  | `String t -> Some t
  | f -> Option.bind (get f "type") show

(* 07 §5.9: one question per frontend this system offers; an entry of another
   type is kept as it is. A domain with no list yet starts with the presenting
   one; an empty list is a choice. *)
let frontends io ~system listed =
  let current = Option.value ~default:[] listed in
  let offered = Frontend.offered system in
  let kept =
    List.filter
      (fun f ->
        not (List.exists (fun (name, _) -> frontend_type f = Some name) offered))
      current
  in
  let asked =
    List.filter_map
      (fun (name, (fe : Frontend.t)) ->
        let w = Option.get fe.wizard in
        let existing =
          List.find_opt (fun f -> frontend_type f = Some name) current
        in
        let default =
          if listed = None then fe.presenting <> None else existing <> None
        in
        if not (yes io ~default (Printf.sprintf "%s (%s)" w.question name)) then
          None
        else (
          let f =
            match existing with
              | Some (`Assoc _ as f) -> f
              | _ -> `Assoc [("type", `String name)]
          in
          let basic, other =
            List.partition
              (fun (s : Field_spec.field) -> List.mem s.name w.asks)
              fe.fields
          in
          let f = spec_fields io f basic in
          let f =
            if
              other <> []
              && yes io ~default:false (Printf.sprintf "%s: other options" name)
            then spec_fields io f other
            else f
          in
          Some (if fields f = [("type", `String name)] then `String name else f)))
      offered
  in
  kept @ asked

(* 07 §5.9: one question per extension, defaulting to whether it is listed. *)
let extensions io current =
  let listed name =
    List.exists
      (fun e ->
        match e with
          | `String n -> n = name
          | e -> Option.bind (get e "type") show = Some name)
      current
  in
  List.filter_map
    (fun name ->
      if yes io ~default:(listed name) (Printf.sprintf "use %s" name) then
        Some (`String name)
      else None)
    Config.extension_names

let domain io ~advanced ~system d =
  let d = field io d ~required:true "name" "domain name" String in
  let d =
    field io d "versioning" "versioning" ~default:default_versioning
      ~write_default:true Bool
  in
  let d = field io d "readOnly" "read-only" ~default:"false" Bool in
  let d =
    field io d "maxCache" "cache limit" ~default:default_max_cache
      ~write_default:true Size
  in
  let d =
    List.fold_left
      (fun d (name, label, kind, check) ->
        advanced_field io ~advanced d ?check name label kind)
      d
      Field_spec.
        [
          ( "symlinks",
            "symlinks (keep, follow, skip)",
            String,
            Some
              (fun s ->
                if List.mem s ["keep"; "follow"; "skip"; "-"] then None
                else Some "keep, follow or skip") );
          ("chunkSize", "chunk size", Size, None);
          ("cacheChunkSize", "cache chunk size", Size, None);
          ("maxEntryCommands", "changes in one log entry", Int, None);
          ("batchDelay", "seconds before a push", Float, None);
          ("projectWidth", "projection writes at once", Int, None);
          ("projectLease", "projection lease, seconds", Float, None);
          ("projectQuarantine", "projection quarantine, seconds", Float, None);
          ("projectSettle", "projection settle, seconds", Float, None);
        ]
  in
  let backends =
    edit_list io ~noun:"backends"
      ~describe:(fun b ->
        Printf.sprintf "%s (%s, %s)"
          (Option.value ~default:"?" (Option.bind (get b "name") show))
          (Option.value ~default:"?" (Option.bind (get b "type") show))
          (Option.value ~default:"main" (Option.bind (get b "role") show)))
      ~one:(fun others b ->
        let has_main =
          List.exists
            (fun o ->
              o != b
              && Option.bind (get o "role") show <> Some "replica"
              && Option.bind (get o "role") show <> Some "backfill"
              && Option.bind (get o "role") show <> Some "readOnly")
            others
        in
        backend io ~advanced ~has_main b)
      (list_of d "backends")
  in
  let d = set d "backends" (`List backends) in
  let d =
    let listed =
      match get d "frontends" with Some (`List l) -> Some l | _ -> None
    in
    set d "frontends" (`List (frontends io ~system listed))
  in
  (* 07 §5.9: a domain following its main stays so unless one is chosen. *)
    match (get d "extensions", extensions io (list_of d "extensions")) with
    | None, [] -> unset d "extensions"
    | _, chosen -> set d "extensions" (`List chosen)

let links_used j =
  List.concat_map
    (fun d ->
      List.filter_map
        (fun b ->
          match get b "link" with Some (`String l) -> Some l | _ -> None)
        (list_of d "backends"))
    (list_of j "domains")
  |> List.sort_uniq compare

let globals io ~advanced j =
  let j =
    field io j "name" "client name" ~default:(Config.hostname ()) String
  in
  let j = field io j "maxUploads" "uploads at once" ~default:"4" Int in
  let uploads =
    Option.value ~default:"4" (Option.bind (get j "maxUploads") show)
  in
  let j =
    advanced_field io ~advanced j "maxChunkBuffers"
      (Printf.sprintf "chunk buffers (default: %s)" uploads)
      Int
  in
  let j = field io j "maxDownloads" "downloads at once" ~default:"8" Int in
  let uplink = Option.value ~default:(`Assoc []) (get j "uplink") in
  let uplink =
    field io uplink "enabled" "govern uploads to the network's capacity"
      ~default:"true" Bool
  in
  let uplink =
    List.fold_left
      (fun u (name, label, kind) ->
        advanced_field io ~advanced u name label kind)
      uplink
      Field_spec.
        [
          ("headroom", "uplink: share of the measured capacity to use", Float);
          ("targetDelayMs", "uplink: queueing delay to hold, ms", Float);
          ("minRate", "uplink: least bytes per second", Size);
          ("maxRate", "uplink: most bytes per second", Size);
        ]
  in
  let j =
    if fields uplink = [] then unset j "uplink" else set j "uplink" uplink
  in
  let links = Option.value ~default:(`Assoc []) (get j "links") in
  let links =
    List.fold_left
      (fun links l ->
        let s = Option.value ~default:(`Assoc []) (get links l) in
        let s =
          advanced_field io ~advanced s "maxRate"
            (Printf.sprintf "%s: most bytes per second" l)
            Int
        in
        if fields s = [] then links else set links l s)
      links (links_used j)
  in
  let j = if fields links = [] then unset j "links" else set j "links" links in
  field io j "tls"
    ("TLS implementation (" ^ Tsync_http.Transport.impl_names ^ ")")
    ~default:"system"
    ~check:(fun s ->
      if Tsync_http.Transport.tls_impl_of_string s <> None then None
      else Some ("one of " ^ Tsync_http.Transport.impl_names))
    String

let describe_domain d =
  Printf.sprintf "%s: %d backends"
    (Option.value ~default:"?" (Option.bind (get d "name") show))
    (List.length (list_of d "backends"))

let this_system =
  if Fs.is_macos then `Macos else if Sys.win32 then `Windows else `Linux

(* setup-link §6.2: the defaults a new domain gets here, with no question. *)
let joined_domain ?(system = this_system) ~name backends =
  let presenting =
    List.filter_map
      (fun (n, (fe : Frontend.t)) ->
        if fe.presenting <> None then Some (`String n) else None)
      (Frontend.offered system)
  in
  `Assoc
    [
      ("name", `String name);
      ("versioning", Result.get_ok (typed Bool default_versioning));
      ("maxCache", Result.get_ok (typed Size default_max_cache));
      ("backends", `List backends);
      ("frontends", `List presenting);
    ]

let new_config () = `Assoc [("name", `String (Config.hostname ()))]

let edit ?(advanced = false) ?(system = this_system) io start =
  let domain = domain io ~advanced ~system and globals = globals ~advanced in
  let j =
    match start with
      | Some (`Assoc _ as j) -> j
      | Some _ -> Fail.raise_ Fail.Invalid "the config is not a JSON object"
      | None ->
          io.say
            "A new config: first the settings for this machine, then a domain.";
          let j = globals io (`Assoc []) in
          set j "domains" (`List [domain (`Assoc [])])
  in
  let rec loop j =
    let ds = list_of j "domains" in
    io.say "Domains:";
    List.iteri
      (fun i d ->
        io.say (Printf.sprintf "  %d. %s" (i + 1) (describe_domain d)))
      ds;
    match
      String.trim
        (io.ask
           {
             label =
               "a number to edit that domain, [a]dd, [r]emove N, [g]lobals, \
                [w]rite, [q]uit";
             default = None;
             secret = false;
           })
    with
      | "a" -> loop (set j "domains" (`List (ds @ [domain (`Assoc [])])))
      | "g" -> loop (globals io j)
      | "w" -> Some j
      | "q" -> None
      | s -> (
          match pick ~count:(List.length ds) s with
            | Some (`Edit i) ->
                loop
                  (set j "domains"
                     (`List
                        (List.mapi
                           (fun k d -> if k = i then domain d else d)
                           ds)))
            | Some (`Remove i) ->
                loop
                  (set j "domains"
                     (`List (List.filteri (fun k _ -> k <> i) ds)))
            | None ->
                io.say "a number of the list, a, r N, g, w or q";
                loop j)
  in
  loop j

let prepare j =
  let used = links_used j in
  let j =
    match get j "links" with
      | Some (`Assoc l) ->
          let l = List.filter (fun (k, _) -> List.mem k used) l in
          if l = [] then unset j "links" else set j "links" (`Assoc l)
      | _ -> j
  in
  match Config.of_user_json j with
    | _ -> Ok j
    | exception Config.Invalid e -> Error e

(* 07 §5.9, security §10.2: validated, then 0600 from creation and renamed into
   place. *)
let write j =
  match prepare j with
    | Error e -> Error e
    | Ok j ->
        let path = Paths.config_file () in
        let text = Yojson.Safe.pretty_to_string j ^ "\n" in
        Fs.mkdir_p (Filename.dirname path);
        Fs.durable_replace ~perm:0o600 path text;
        Ok (Config.of_string text)
