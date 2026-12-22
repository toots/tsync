(* The file: the packed keys, sorted and distinct, then for each 16-bit prefix
   the index of its first key, and the count, on 4 little-endian bytes each.
   Keys are hashes, so a prefix holds about count / 65536 of them. *)
type t = { file : Bigstring.t; count : int }

external get64 : Bigstring.t -> int -> int64 = "%caml_bigstring_get64"

let width = Chunk_set.width
let prefixes = 65536
let table_length = 4 * (prefixes + 1)
let slices = 16
let byte file at = Char.code file.{at}
let prefix_of packed = Bytes.get_uint16_be packed 0

(* A buffered writer to [fd], and its flush. *)
let writer fd =
  let buf = Buffer.create 65536 in
  let flush () =
    Fs.write_all fd (Buffer.contents buf);
    Buffer.clear buf
  in
  let add bytes =
    Buffer.add_bytes buf bytes;
    if Buffer.length buf >= 65536 then flush ()
  in
  (add, flush)

let through_temp dir write =
  let tmp = Fs.write_temp_with ~sync:false dir write in
  Fun.protect
    ~finally:(fun () -> Fs.unlink_quiet tmp)
    (fun () -> Fs.map_removable tmp)

(* ponytail: a slice is a fixed sixteenth, about 40k keys for 600k chunks; more
   slices, or a merge sort, if a domain reaches tens of millions. *)
let sorted_slice raw slice =
  let keys = ref [] in
  for i = 0 to (Bigstring.length raw / width) - 1 do
    let at = i * width in
    if byte raw at lsr 4 = slice then (
      let packed = Bytes.create width in
      Bigstring.blit_to_bytes raw at packed 0 width;
      keys := packed :: !keys)
  done;
  List.sort_uniq Bytes.compare !keys

let write_sorted raw fd =
  let add, flush = writer fd in
  let table = Bytes.create table_length in
  let set_start prefix index =
    Bytes.set_int32_le table (4 * prefix) (Int32.of_int index)
  in
  let count = ref 0 and next_prefix = ref 0 in
  let start_prefixes_to last =
    while !next_prefix <= last do
      set_start !next_prefix !count;
      incr next_prefix
    done
  in
  for slice = 0 to slices - 1 do
    Stop.check ();
    List.iter
      (fun packed ->
        start_prefixes_to (prefix_of packed);
        add packed;
        incr count)
      (sorted_slice raw slice)
  done;
  start_prefixes_to prefixes;
  add table;
  flush ()

let build ~dir iter =
  let raw =
    through_temp dir (fun fd ->
        let add, flush = writer fd in
        iter (fun ck -> add (Chunk_set.pack ck));
        flush ())
  in
  let file = through_temp dir (write_sorted raw) in
  { file; count = (Bigstring.length file - table_length) / width }

let start t prefix =
  let at = (t.count * width) + (4 * prefix) in
  byte t.file at
  lor (byte t.file (at + 1) lsl 8)
  lor (byte t.file (at + 2) lsl 16)
  lor (byte t.file (at + 3) lsl 24)

let mem t ck =
  let packed = Chunk_set.pack ck in
  let prefix = prefix_of packed in
  let high = Bytes.get_int64_ne packed 0
  and low = Bytes.get_int64_ne packed 8 in
  let last = start t (prefix + 1) in
  let rec search i =
    i < last
    && (Int64.equal (get64 t.file (i * width)) high
        && Int64.equal (get64 t.file ((i * width) + 8)) low
       || search (i + 1))
  in
  search (start t prefix)

let cardinal t = t.count
