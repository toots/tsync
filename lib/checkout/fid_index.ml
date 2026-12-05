open Tsync_core

(* The base file: a magic, the entry count on 8 bytes, then one 40-byte record
   per entry sorted by id (the 32-digit id, its path's offset and length on 4
   bytes each, little-endian), then the paths. *)
let magic = "TSFIDX1\n"
let id_length = 32
let record = id_length + 8
let header = String.length magic + 8

type base = { map : Bigstring.t; count : int }

type t = {
  base : base option;
  delta : (string, string option) Hashtbl.t;
      (** an id's path since the base was written, [None] when it went *)
}

let create () = { base = None; delta = Hashtbl.create 4096 }
let byte m i = Char.code (Bigarray.Array1.unsafe_get m i)

let le m off n =
  let rec go i acc =
    if i < 0 then acc else go (i - 1) ((acc lsl 8) lor byte m (off + i))
  in
  go (n - 1) 0

(* Windows cannot remove a mapped file, so it reads the base into memory. *)
let read_base path =
  if Sys.win32 then Bigstring.of_string (Fs.read_file path)
  else Fs.map_file path

let record_at i = header + (i * record)

(* Every path inside the file and after the records, so no lookup reads past
   the mapping. *)
let valid { map; count } =
  let length = Bigstring.length map in
  let strings = header + (count * record) in
  let rec paths_fit i =
    i = count
    ||
    let off = record_at i + id_length in
    let start = le map off 4 and len = le map (off + 4) 4 in
    start >= strings && start + len <= length && paths_fit (i + 1)
  in
  count >= 0 && count <= (length - header) / record && paths_fit 0

let map path =
  match read_base path with
    | exception _ -> None
    | m when Bigstring.length m < header -> None
    | m when Bigstring.to_string ~off:0 ~len:(String.length magic) m <> magic ->
        None
    | m ->
        let b = { map = m; count = le m (String.length magic) 8 } in
        if valid b then Some { base = Some b; delta = Hashtbl.create 64 }
        else None

let compare_at b id i =
  let off = record_at i in
  let rec go k =
    if k = id_length then 0
    else (
      let c =
        Char.compare id.[k] (Bigarray.Array1.unsafe_get b.map (off + k))
      in
      if c <> 0 then c else go (k + 1))
  in
  go 0

let id_at b i = Bigstring.to_string ~off:(record_at i) ~len:id_length b.map

let path_at b i =
  let off = record_at i + id_length in
  Bigstring.to_string ~off:(le b.map off 4) ~len:(le b.map (off + 4) 4) b.map

let base_find b id =
  if String.length id <> id_length then None
  else (
    let rec search lo hi =
      if lo >= hi then None
      else (
        let mid = (lo + hi) / 2 in
        match compare_at b id mid with
          | 0 -> Some (path_at b mid)
          | c when c < 0 -> search lo mid
          | _ -> search (mid + 1) hi)
    in
    search 0 b.count)

let find t id =
  match Hashtbl.find_opt t.delta id with
    | Some p -> p
    | None -> Option.bind t.base (fun b -> base_find b id)

let set t id path =
  if String.length id = id_length then Hashtbl.replace t.delta id (Some path)

let remove t id ~path =
  if find t id = Some path then Hashtbl.replace t.delta id None

(* The base's entries no change overrides, in id order. *)
let iter_base t f =
  Option.iter
    (fun b ->
      for i = 0 to b.count - 1 do
        let id = id_at b i in
        if not (Hashtbl.mem t.delta id) then f id (path_at b i)
      done)
    t.base

let move_subtree t ~src ~dst =
  let under = ref [] in
  let note id p =
    if Names.is_under ~dir:src p then under := (id, p) :: !under
  in
  Hashtbl.iter (fun id p -> Option.iter (note id) p) t.delta;
  iter_base t note;
  List.iter
    (fun (id, p) ->
      Hashtbl.replace t.delta id
        (Option.map
           (fun dst ->
             dst
             ^ String.sub p (String.length src)
                 (String.length p - String.length src))
           dst))
    !under

let changes t = Hashtbl.length t.delta
let base_entries t = match t.base with Some b -> b.count | None -> 0

(* Every entry in id order: the base merged with the changes, which are few. *)
let iter_sorted t f =
  let added =
    Hashtbl.fold
      (fun id p acc -> match p with Some p -> (id, p) :: acc | None -> acc)
      t.delta []
    |> List.sort (fun (a, _) (b, _) -> String.compare a b)
  in
  let pending = ref added in
  let rec flush_below id =
    match !pending with
      | (a, p) :: rest when id = None || String.compare a (Option.get id) < 0 ->
          f a p;
          pending := rest;
          flush_below id
      | _ -> ()
  in
  iter_base t (fun id p ->
      flush_below (Some id);
      f id p);
  flush_below None

let put_le buf v n =
  for i = 0 to n - 1 do
    Buffer.add_char buf (Char.chr ((v lsr (8 * i)) land 0xff))
  done

let write_temp ?sync t ~dir =
  let count = ref 0 and paths = ref 0 in
  iter_sorted t (fun _ p ->
      incr count;
      paths := !paths + String.length p);
  let strings = header + (!count * record) in
  if strings + !paths > 0xffff_ffff then
    Fail.raise_ Fail.Local "the file-id index passes 4 GiB";
  let tmp =
    Fs.write_temp_with ?sync dir (fun fd ->
        let buf = Buffer.create 65536 in
        let flush () =
          Fs.write_all fd (Buffer.contents buf);
          Buffer.clear buf
        in
        let add f =
          f buf;
          if Buffer.length buf >= 65536 then flush ()
        in
        add (fun b ->
            Buffer.add_string b magic;
            put_le b !count 8);
        let off = ref strings in
        iter_sorted t (fun id p ->
            add (fun b ->
                Buffer.add_string b id;
                put_le b !off 4;
                put_le b (String.length p) 4);
            off := !off + String.length p);
        iter_sorted t (fun _ p -> add (fun b -> Buffer.add_string b p));
        flush ())
  in
  tmp

let write t path =
  let dir = Filename.dirname path in
  let tmp = write_temp t ~dir in
  (try Fs.rename tmp path
   with e ->
     Fs.unlink_quiet tmp;
     raise e);
  Fs.fsync_dir dir
