(* Staged.holds and clash read the recorded name from the start of a
   manifest without decoding its slots, so a manifest cut short after its name
   still answers for that name. *)

open Tsync_core
open Tsync_checkout

let cache_root = Filename.temp_dir "tsync-staged-holds" ""
let staged = Staged.create ~cache_root (Domain_name.v "docs")

let edit name =
  {
    Staged.name;
    size = 8;
    times = { Fs.mtime = 0; created = 0 };
    chunk_size = 4;
    content = Slots [| Zero; Zero |];
    state = Owed;
  }

let place rel body =
  let p = Staged.manifest_path staged rel in
  Fs.mkdir_p (Filename.dirname p);
  Fs.replace p body

let show what rel =
  Printf.printf "%s: holds %b, clash %s, decodes %b\n" what
    (Staged.holds staged rel)
    (Option.value ~default:"-" (Staged.clash staged rel))
    (Staged.edit staged rel <> None)

let cut body = String.sub body 0 (String.length body - 5)

let () =
  let escaped = "q\"\\\xc3\xa9\x01.txt" in
  Staged.write staged "own.txt" (edit "own.txt");
  show "its own edit" "own.txt";
  Staged.write staged escaped (edit escaped);
  show "a name with escapes" escaped;
  place escaped (cut (Staged.encode (edit escaped)));
  show "a name with escapes cut short" escaped;
  place "other.txt" (Staged.encode (edit "Other.txt"));
  show "another name's edit" "other.txt";
  place "torn.txt" (cut (Staged.encode (edit "torn.txt")));
  show "its own edit cut short" "torn.txt";
  place "torn-other.txt" (cut (Staged.encode (edit "Torn-other.txt")));
  show "another name's edit cut short" "torn-other.txt";
  Staged.write staged "dir/inner.txt" (edit "inner.txt");
  show "a folder" "dir";
  show "nothing" "missing.txt";
  Fs.rm_rf cache_root
