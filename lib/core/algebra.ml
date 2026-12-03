type place = { parent : Folder_id.t; name : string }

let compare_place a b =
  match Folder_id.compare a.parent b.parent with
    | 0 -> String.compare a.name b.name
    | c -> c

module Places = Map.Make (struct
  type t = place

  let compare = compare_place
end)

module Ids = Map.Make (Folder_id)

type key = [ `File of place | `Folder of Folder_id.t ]

let compare_key (a : key) (b : key) =
  match (a, b) with
    | `File a, `File b -> compare_place a b
    | `Folder a, `Folder b -> Folder_id.compare a b
    | `File _, `Folder _ -> -1
    | `Folder _, `File _ -> 1

module Keys = Set.Make (struct
  type t = key

  let compare = compare_key
end)

type 'f command =
  [ `File of place * 'f option * 'f option
  | `Folder of Folder_id.t * place option * place option ]

let key_of : 'f command -> key = function
  | `File (p, _, _) -> `File p
  | `Folder (i, _, _) -> `Folder i

let is_null ~equal : 'f command -> bool = function
  | `File (_, a, b) -> Option.equal equal a b
  | `Folder (_, a, b) -> a = b

type 'f base = {
  file : place -> 'f option;
  folder : Folder_id.t -> place option;
  folder_at : place -> Folder_id.t option;
  children : Folder_id.t -> key list;
}

(* [under] indexes the changed keys by the parent of their changed place: a
   file key by its own, a folder key while its value is a place. *)
type 'f t = {
  base : 'f base;
  files : 'f option Places.t;
  folders : place option Ids.t;
  at : Folder_id.t list Places.t;
  under : Keys.t Ids.t;
}

let of_base base =
  {
    base;
    files = Places.empty;
    folders = Ids.empty;
    at = Places.empty;
    under = Ids.empty;
  }

let empty =
  of_base
    {
      file = (fun _ -> None);
      folder = (fun _ -> None);
      folder_at = (fun _ -> None);
      children = (fun _ -> []);
    }

let file t p =
  match Places.find_opt p t.files with Some v -> v | None -> t.base.file p

let folder t i =
  match Ids.find_opt i t.folders with Some v -> v | None -> t.base.folder i

let present t i = Folder_id.is_root i || folder t i <> None

let folders_at t p =
  let changed = Option.value ~default:[] (Places.find_opt p t.at) in
  match t.base.folder_at p with
    | Some i when not (Ids.mem i t.folders) -> i :: changed
    | _ -> changed

let occupants t p : key list =
  let folders = List.map (fun i -> `Folder i) (folders_at t p) in
  if file t p <> None then `File p :: folders else folders

let add_under d k under =
  Ids.update d
    (fun ks -> Some (Keys.add k (Option.value ~default:Keys.empty ks)))
    under

let remove_under d k under =
  Ids.update d
    (fun ks ->
      Option.bind ks (fun ks ->
          let ks = Keys.remove k ks in
          if Keys.is_empty ks then None else Some ks))
    under

let set_file t p v =
  {
    t with
    files = Places.add p v t.files;
    under = add_under p.parent (`File p) t.under;
  }

let set_folder t i v =
  let old = Option.join (Ids.find_opt i t.folders) in
  let without =
    match old with
      | Some old ->
          Places.update old
            (fun ids ->
              match List.filter (( <> ) i) (Option.value ~default:[] ids) with
                | [] -> None
                | ids -> Some ids)
            t.at
      | None -> t.at
  in
  let at =
    match v with
      | None -> without
      | Some p ->
          Places.update p
            (fun ids -> Some (i :: Option.value ~default:[] ids))
            without
  in
  let under =
    match old with
      | Some old -> remove_under old.parent (`Folder i) t.under
      | None -> t.under
  in
  let under =
    match v with
      | Some p -> add_under p.parent (`Folder i) under
      | None -> under
  in
  { t with folders = Ids.add i v t.folders; at; under }

let set t : 'f command -> 'f t = function
  | `File (p, _, v) -> set_file t p v
  | `Folder (i, _, v) -> set_folder t i v

let apply t commands = List.fold_left set t commands

let children t d : key list =
  let held : key -> bool = function
    | `File p -> p.parent = d && file t p <> None
    | `Folder i -> (
        match folder t i with Some p -> p.parent = d | None -> false)
  in
  let changed : key -> bool = function
    | `File p -> Places.mem p t.files
    | `Folder i -> Ids.mem i t.folders
  in
  let from_base = List.filter (fun k -> not (changed k)) (t.base.children d) in
  let changed_here =
    match Ids.find_opt d t.under with Some ks -> Keys.elements ks | None -> []
  in
  List.filter held (from_base @ changed_here)

let to_base t =
  {
    file = file t;
    folder = folder t;
    folder_at = (fun p -> List.nth_opt (folders_at t p) 0);
    children = children t;
  }

let place_of t : key -> place option = function
  | `File p -> if file t p <> None then Some p else None
  | `Folder i -> folder t i

(* The members of the cycle reached by following parents from [i]. *)
let cycle_through t i =
  let rec members j = function
    | [] -> []
    | x :: rest -> if x = j then [x] else x :: members j rest
  in
  let rec up seen j =
    if Folder_id.is_root j then None
    else if List.mem j seen then Some (members j seen)
    else (
      match folder t j with None -> None | Some p -> up (j :: seen) p.parent)
  in
  up [] i

type violation =
  | Missing of Folder_id.t
  | Clash of place * key list
  | Cycle of Folder_id.t list

let missing_at t (k : key) =
  match (k, place_of t k) with
    | _, Some p when not (present t p.parent) -> Some (Missing p.parent)
    | `Folder i, None when children t i <> [] -> Some (Missing i)
    | _ -> None

let clash_at t (k : key) =
  match place_of t k with
    | Some p -> (
        match occupants t p with
          | _ :: _ :: _ as keys -> Some (Clash (p, keys))
          | _ -> None)
    | None -> None

let cycle_at t : key -> violation option = function
  | `Folder i -> Option.map (fun ids -> Cycle ids) (cycle_through t i)
  | `File _ -> None

let violation_at t rule k =
  match rule with
    | `R1 -> missing_at t k
    | `R2 -> clash_at t k
    | `R3 -> cycle_at t k

let default_priority = [`R1; `R2; `R3]

let violation ?(priority = default_priority) t keys =
  List.find_map (fun rule -> List.find_map (violation_at t rule) keys) priority

let well_formed t keys =
  match violation t keys with
    | None -> Ok ()
    | Some (Missing d) ->
        Error (Printf.sprintf "W1: folder %s is absent" (Folder_id.to_string d))
    | Some (Clash (p, _)) ->
        Error
          (Printf.sprintf "W2: %s/%s is occupied twice"
             (Folder_id.to_string p.parent)
             p.name)
    | Some (Cycle ids) ->
        Error
          (Printf.sprintf "W3: cycle through %s"
             (String.concat ", " (List.map Folder_id.to_string ids)))

let is_batch r commands =
  well_formed (apply r commands) (List.map key_of commands) = Ok ()

type 'f step =
  [ `Set of 'f command | `Park of Folder_id.t * place option * place ]

let run t steps =
  List.fold_left
    (fun t -> function
      | `Set c -> set t c | `Park (i, _, p) -> set_folder t i (Some p))
    t steps

let is_above t ~ancestor i =
  let rec up j =
    j = ancestor
    || (not (Folder_id.is_root j))
       && match folder t j with Some p -> up p.parent | None -> false
  in
  up i

let applicable t : 'f command -> bool = function
  | `File (_, _, None) -> true
  | `File (p, _, Some _) -> present t p.parent && folders_at t p = []
  | `Folder (i, _, None) -> children t i = []
  | `Folder (i, _, Some p) ->
      present t p.parent
      && file t p = None
      && List.for_all (( = ) i) (folders_at t p)
      && not (is_above t ~ancestor:i p.parent)

(* One pass of [take] over the commands left: the state so far, the folders
   parked, the steps taken in reverse, their count, and the commands that did
   not apply. *)
type 'f pass = {
  state : 'f t;
  parked : Folder_id.t list;
  steps : 'f step list;
  count : int;
  blocked : 'f command list;
}

(* A merge under repair: the tree, the keys it concerns, the files moved
   aside, the folders brought back, the folders merged into another, and the
   local tree with those re-identified. *)
type 'f repairing = {
  tree : 'f t;
  keys : Keys.t;
  moved : (place * place) list;
  back : Folder_id.t list;
  merged_into : (Folder_id.t * Folder_id.t) list;
  start : 'f t;
}

let rec take ?(limit = max_int) ~temp from commands =
  let pending_folder pending i =
    List.exists (fun c -> key_of c = `Folder i) pending
  in
  let to_park t parked pending =
    let free i = (not (List.mem i parked)) && pending_folder pending i in
    let blocker =
      List.find_map
        (function
          | `File (p, _, Some _) | `Folder (_, _, Some p) ->
              List.find_opt free (folders_at t p)
          | _ -> None)
        pending
    in
    match blocker with
      | Some i -> Some i
      | None ->
          List.find_map
            (function
              | `Folder (i, _, _) when free i && folder t i <> None -> Some i
              | _ -> None)
            pending
  in
  let closes parked c =
    match key_of c with `Folder i -> List.mem i parked | `File _ -> false
  in
  (* [parked]: the folders at a temporary place whose command is not set yet. *)
  let rec go t parked all_parked steps count pending =
    let { state = t; parked; steps; count; blocked } =
      List.fold_left
        (fun pass c ->
          if
            (pass.count < limit || closes pass.parked c)
            && applicable pass.state c
          then
            {
              pass with
              state = set pass.state c;
              parked = List.filter (fun i -> key_of c <> `Folder i) pass.parked;
              steps = `Set c :: pass.steps;
              count = pass.count + 1;
            }
          else { pass with blocked = c :: pass.blocked })
        { state = t; parked; steps; count; blocked = [] }
        pending
    in
    let blocked = List.rev blocked in
    let park () =
      if count < limit then to_park t all_parked blocked else None
    in
    if blocked = [] then `Done (List.rev steps, [])
    else if List.length blocked < List.length pending then
      go t parked all_parked steps count blocked
    else (
      match park () with
        | Some i ->
            let p = { parent = Folder_id.root; name = temp i } in
            go (set_folder t i (Some p)) (i :: parked) (i :: all_parked)
              (`Park (i, folder t i, p) :: steps)
              count blocked
        | None when parked = [] -> `Done (List.rev steps, blocked)
        | None -> `Stranded parked)
  in
  match go from [] [] [] 0 commands with
    | `Done result -> result
    | `Stranded parked ->
        let stranded c = closes parked c in
        let steps, left =
          take ~limit ~temp from
            (List.filter (fun c -> not (stranded c)) commands)
        in
        (steps, left @ List.filter stranded commands)

let order ~temp from commands =
  match take ~temp from commands with
    | steps, [] -> steps
    | _ -> failwith "Algebra.order: not a batch"

type 'f merged = {
  n : 'f t;
  start : 'f t;
  local : 'f command list;
  pending : 'f command list;
  asides : (place * place) list;
  restored : Folder_id.t list;
  merged_into : (Folder_id.t * Folder_id.t) list;
}

(* Folder [i] re-identified as [j] where it stands, with what it holds. *)
let reidentify t i j =
  let into (p : place) = { p with parent = j } in
  let t = set_folder t j (folder t i) in
  List.fold_left
    (fun t (k : key) ->
      match k with
        | `File p -> set_file (set_file t (into p) (file t p)) p None
        | `Folder c -> set_folder t c (Option.map into (folder t c)))
    (set_folder t i None) (children t i)

(* The keys of a merge under repair that break each rule. A cycle can run
   through any folder above a key, so the cycle set is rescanned, when asked,
   after a repair writes a folder. *)
type violating = { missing : Keys.t; clash : Keys.t; cycle : Keys.t Lazy.t }

let breaking t rule keys =
  Keys.filter (fun k -> violation_at t rule k <> None) keys

let violating t keys =
  {
    missing = breaking t `R1 keys;
    clash = breaking t `R2 keys;
    cycle = lazy (breaking t `R3 keys);
  }

(* The least key breaking the first rule of [priority] that one breaks: the
   violation a scan of the keys in order finds. *)
let first_violation ~priority t v =
  List.find_map
    (fun rule ->
      let keys =
        match rule with
          | `R1 -> v.missing
          | `R2 -> v.clash
          | `R3 -> Lazy.force v.cycle
      in
      Option.bind (Keys.min_elt_opt keys) (violation_at t rule))
    priority

(* The keys whose R1 or R2 standing a write to [written] can change: those
   keys, the parents and occupants of the places they left or took, and what
   a folder holds when it appears or goes. *)
let affected ~before ~after written =
  let add_all ks acc = List.fold_left (Fun.flip Keys.add) acc ks in
  let around k acc =
    let places = List.filter_map (fun t -> place_of t k) [before; after] in
    let acc =
      List.fold_left
        (fun acc (p : place) ->
          add_all (occupants after p) (Keys.add (`Folder p.parent) acc))
        (Keys.add k acc) places
    in
    match k with
      | `Folder d when present before d <> present after d ->
          add_all (children after d) acc
      | _ -> acc
  in
  Keys.fold around written Keys.empty

let recheck v ~before ~after ~keys written =
  let rechecked =
    Keys.filter (fun k -> Keys.mem k keys) (affected ~before ~after written)
  in
  let update rule broken =
    Keys.fold
      (fun k broken ->
        if violation_at after rule k <> None then Keys.add k broken
        else Keys.remove k broken)
      rechecked broken
  in
  let moves_folder =
    Keys.exists (function `Folder _ -> true | `File _ -> false) written
  in
  {
    missing = update `R1 v.missing;
    clash = update `R2 v.clash;
    cycle = (if moves_folder then lazy (breaking after `R3 keys) else v.cycle);
  }

type rule = [ `R1 | `R2 | `R3 ]

let merge ?priority ~equal ~alike ~join ~aside ~l ~before ~theirs () =
  let l = of_base l in
  let r =
    apply l
      (List.map
         (function
           | `File (p, x, _) -> `File (p, None, x)
           | `Folder (i, x, _) -> `Folder (i, None, x))
         before)
  in
  let m = apply r theirs in
  let same a b = Option.equal equal a b in
  let similar a b = Option.equal alike a b in
  let keys = Keys.of_list (List.map key_of before @ List.map key_of theirs) in
  let fresh ~start n ~is_dir (p : place) =
    let taken name =
      occupants n { p with name } <> [] || occupants start { p with name } <> []
    in
    { p with name = aside ~taken ~is_dir p.name }
  in
  let step1 (n, copies) : key -> _ = function
    | `File p ->
        let rv = file r p and lv = file l p and mv = file m p in
        if same lv rv || same lv mv then (set_file n p mv, copies)
        else if same mv rv then (n, copies)
        else (
          match (lv, mv) with
            | Some l, Some m when alike l m ->
                (set_file n p (Some (join l m)), copies)
            | _ when similar lv rv -> (set_file n p mv, copies)
            | _ when similar mv rv || mv = None -> (n, copies)
            | _ ->
                ( set_file n p mv,
                  if lv = None then copies else (p, lv) :: copies ))
    | `Folder i ->
        let rv = folder r i and lv = folder l i and mv = folder m i in
        if lv = rv || rv <> mv then (set_folder n i mv, copies) else (n, copies)
  in
  let n, copies = Keys.fold (fun k acc -> step1 acc k) keys (l, []) in
  let copied =
    List.fold_left
      (fun acc (p, v) ->
        let p' = fresh ~start:l acc.tree ~is_dir:false p in
        {
          acc with
          tree = set_file acc.tree p' v;
          keys = Keys.add (`File p') acc.keys;
          moved = (p, p') :: acc.moved;
        })
      { tree = n; keys; moved = []; back = []; merged_into = []; start = l }
      (List.rev copies)
  in
  let from_m n : key -> bool = function
    | `File p -> similar (file n p) (file m p)
    | `Folder i -> folder n i = folder m i
  in
  let restore ~start n d =
    match (folder m d, folder r d) with
      | Some p, _ -> p
      | None, Some p when occupants n p = [] && present n p.parent -> p
      | None, rv ->
          let rec up i =
            match folder r i with
              | Some p when present n p.parent -> p.parent
              | Some p -> up p.parent
              | None -> Folder_id.root
          in
          let name =
            match rv with Some p -> p.name | None -> Folder_id.to_string d
          in
          fresh ~start n ~is_dir:true { parent = up d; name }
  in
  (* Every key a repair writes or adds is recorded, for [recheck]. *)
  let written = ref Keys.empty in
  let write k = written := Keys.add k !written in
  let set_file t p v =
    write (`File p);
    set_file t p v
  in
  let set_folder t i v =
    write (`Folder i);
    set_folder t i v
  in
  let add_key k keys =
    write k;
    Keys.add k keys
  in
  (* Definition 8: two folders absent from [R], [j] from [M]. *)
  let created_on_both_sides i j =
    folder r i = None
    && folder m i = None
    && folder r j = None
    && folder l j = None
  in
  let merge_into (acc : _ repairing) i j =
    let start = reidentify acc.start i j in
    let into (p : place) = { p with parent = j } in
    let acc = { acc with start } in
    let acc =
      List.fold_left
        (fun acc (k : key) ->
          match k with
            | `Folder c ->
                {
                  acc with
                  tree =
                    set_folder acc.tree c (Option.map into (folder acc.tree c));
                  keys = add_key k acc.keys;
                }
            | `File p -> (
                let v = file acc.tree p and q = into p in
                let tree = set_file acc.tree p None in
                let keys = add_key (`File q) (add_key k acc.keys) in
                match file tree q with
                  | None -> { acc with tree = set_file tree q v; keys }
                  | Some w when similar (Some w) v ->
                      {
                        acc with
                        tree = set_file tree q (Option.map (join w) v);
                        keys;
                      }
                  | Some _ ->
                      let q' = fresh ~start tree ~is_dir:false q in
                      {
                        acc with
                        tree = set_file tree q' v;
                        keys = add_key (`File q') keys;
                        moved = (q, q') :: acc.moved;
                      }))
        acc (children acc.tree i)
    in
    {
      acc with
      tree = set_folder acc.tree i None;
      keys = add_key (`Folder i) acc.keys;
      merged_into = (i, j) :: acc.merged_into;
    }
  in
  let repair acc = function
    | Missing d ->
        {
          acc with
          tree =
            set_folder acc.tree d (Some (restore ~start:acc.start acc.tree d));
          keys = add_key (`Folder d) acc.keys;
          back = d :: acc.back;
        }
    | Clash (p, occupants) ->
        if not (List.exists (from_m acc.tree) occupants) then
          failwith "Algebra.merge: a place taken twice by local values";
        List.fold_left
          (fun acc (k : key) ->
            let n = acc.tree in
            if from_m n k then acc
            else (
              match k with
                | `File _ ->
                    let p' = fresh ~start:acc.start n ~is_dir:false p in
                    {
                      acc with
                      tree = set_file (set_file n p None) p' (file n p);
                      keys = add_key (`File p') acc.keys;
                      moved = (p, p') :: acc.moved;
                    }
                | `Folder i -> (
                    let into =
                      List.find_map
                        (function
                          | `Folder j
                            when from_m n (`Folder j)
                                 && created_on_both_sides i j ->
                              Some j
                          | _ -> None)
                        occupants
                    in
                    match into with
                      | Some j -> merge_into acc i j
                      | None ->
                          {
                            acc with
                            tree =
                              set_folder n i
                                (Some (fresh ~start:acc.start n ~is_dir:true p));
                          })))
          acc occupants
    | Cycle ids -> (
        let n = acc.tree in
        let local i = folder m i <> None && folder n i <> folder m i in
        match List.sort Folder_id.compare (List.filter local ids) with
          | i :: _ -> { acc with tree = set_folder n i (folder m i) }
          | [] -> failwith "Algebra.merge: a cycle with no local move")
  in
  let priority = Option.value ~default:default_priority priority in
  let rec fix budget acc broken =
    match first_violation ~priority acc.tree broken with
      | None -> acc
      | Some _ when budget = 0 -> failwith "Algebra.merge: repair does not end"
      | Some v ->
          written := Keys.empty;
          let next = repair acc v in
          fix (budget - 1) next
            (recheck broken ~before:acc.tree ~after:next.tree ~keys:next.keys
               !written)
  in
  let { tree = n; keys; moved = asides; back = restored; merged_into; start } =
    fix
      ((10 * Keys.cardinal copied.keys) + 10)
      copied
      (violating copied.tree copied.keys)
  in
  (* A file in a folder absent from a state is ∅ there (W1), which [m] cannot
     tell for a folder whose keys [before] does not name. *)
  let command ~(from : 'f t) : key -> 'f command = function
    | `File p ->
        `File
          (p, (if present from p.parent then file from p else None), file n p)
    | `Folder i -> `Folder (i, folder from i, folder n i)
  in
  let keys = Keys.elements keys in
  {
    n;
    start;
    local =
      List.filter
        (fun c -> not (is_null ~equal c))
        (List.map (command ~from:start) keys);
    pending = List.map (command ~from:m) keys;
    asides = List.rev asides;
    restored = List.rev restored;
    merged_into = List.rev merged_into;
  }
