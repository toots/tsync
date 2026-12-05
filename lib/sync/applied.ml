open Tsync_core

type t = { dir : string; m : Mutex.t; mutable head : Feed_key.t option }

let open_ dir = { dir; m = Mutex.create (); head = None }

(* [YYYY-MM.log]: name order is time order. *)
let shards t =
  List.sort compare
    (List.filter
       (fun n -> String.length n = 11 && String.ends_with ~suffix:".log" n)
       (Fs.readdir t.dir))

type op = { op : Op.t; fid : string option }

let fid_of = function
  | `Assoc f -> (
      match List.assoc_opt "fid" f with
        | Some (`String id) when Names.valid_file_id id -> Some id
        | _ -> None)
  | _ -> None

let op_to_json ?fid op =
  match (Op.to_json op, fid) with
    | `Assoc f, Some id -> `Assoc (f @ [("fid", `String id)])
    | j, _ -> j

(* A line with no tab, a key that does not parse or a second field that is not
   an array is a torn record, dropped. *)
let parse_line l =
  match String.index_opt l '\t' with
    | None -> None
    | Some i -> (
        match Feed_key.parse (String.sub l 0 i) with
          | None -> None
          | Some k -> (
              match
                Yojson.Safe.from_string
                  (String.sub l (i + 1) (String.length l - i - 1))
              with
                | `List l ->
                    Some
                      ( k,
                        List.filter_map
                          (fun j ->
                            match Op.of_json j with
                              | Some op -> Some { op; fid = fid_of j }
                              | None | (exception Op.Bad _) -> None)
                          l )
                | _ -> None
                | exception _ -> None))

(* One line at a time: a camera backup grows the month's shard by a line per
   photo, and the iOS extension reads it on every page of the feed. *)
let fold_shard t shard f acc =
  Option.value ~default:acc
    (Fs.fold_lines_opt
       (Filename.concat t.dir shard)
       (fun acc l -> Option.fold ~none:acc ~some:(f acc) (parse_line l))
       acc)

let fold t f acc =
  List.fold_left (fun acc shard -> fold_shard t shard f acc) acc (shards t)

let load t =
  let head = fold t (fun _ (k, _) -> Some k) None in
  Mutex.protect t.m (fun () -> t.head <- head)

let head t = Mutex.protect t.m (fun () -> t.head)

let current_shard () =
  let tm = Unix.gmtime (Unix.gettimeofday ()) in
  Printf.sprintf "%04d-%02d.log" (tm.tm_year + 1900) (tm.tm_mon + 1)

(* The newline leads, so a record torn by a crash is closed by the next
   append and only that record is lost. *)
let note ?(fids = []) t k ops =
  Mutex.protect t.m (fun () ->
      Fs.mkdir_p t.dir;
      Fs.append_durable
        (Filename.concat t.dir (current_shard ()))
        ("\n" ^ Feed_key.to_string k ^ "\t"
        ^ Yojson.Safe.to_string
            (`List
               (List.mapi
                  (fun i op -> op_to_json ?fid:(List.assoc_opt i fids) op)
                  ops)));
      t.head <- Some k)

type page = { entries : (Feed_key.t * op list) list; more : bool }

(* Positions are line order, the earliest line of a key being its position. *)
let since t anchor limit =
  let seen = Hashtbl.create 64 in
  let found = ref (Option.is_none anchor) and page = ref [] and taken = ref 0 in
  let exception Page_full in
  let more =
    try
      fold t
        (fun () (k, ops) ->
          if not (Hashtbl.mem seen k) then (
            Hashtbl.replace seen k ();
            if not !found then
              found := Option.equal Feed_key.equal anchor (Some k)
            else if !taken < limit then (
              page := (k, ops) :: !page;
              incr taken)
            else raise Page_full))
        ();
      false
    with Page_full -> true
  in
  if !found then `Page { entries = List.rev !page; more } else `Stale

(* 03 §2.9: a shard goes only when it is not the newest, every key
   in it is older than [keep], and it comes before the shard holding [hold]'s
   entry. *)
let prune ?(hold = `Nothing) ?(before_drop = ignore) t ~now ~keep =
  let all = shards t in
  let newest = List.fold_left max "" all in
  let held_from =
    match hold with
      | `Nothing -> None
      | `Everything -> Some ""
      | `From k ->
          List.find_opt
            (fun shard ->
              fold_shard t shard
                (fun held (k', _) -> held || Feed_key.equal k k')
                false)
            all
  in
  List.fold_left
    (fun removed shard ->
      let held = match held_from with Some h -> shard >= h | None -> false in
      if shard = newest || held then removed
      else if
        fold_shard t shard
          (fun old (k, _) ->
            old && Int64.to_float (Feed_key.ms k) /. 1000. < now -. keep)
          true
      then (
        before_drop ();
        ignore (Fs.release (Filename.concat t.dir shard));
        removed + 1)
      else removed)
    0 all
