(* The copy of a domain's logo a share function answers with (spec http-proxy
   §A4.6), on a store that counts its writes and fails on demand. *)

open Tsync_core
open Tsync_store
module Logo = Tsync_http_proxy.Share_logo

let p fmt = Printf.printf (fmt ^^ "\n")
let d = Domain_name.v "photos"

let root =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "tsync-share-logo-copy-%d" (Unix.getpid ()))

let () =
  Atomic.set Log.min_level Info;
  Atomic.set Log.sink (fun level line -> p "  %s: %s" (Log.name level) line);
  Fs.rm_rf root;
  Rt.run_sync (fun () ->
      let puts = ref 0 and deletes = ref 0 and failures = ref 0 in
      let inner = Local.create ~name:"cloud" (Filename.concat root "store") in
      let store =
        {
          inner with
          put =
            (fun ?mode k b ->
              if !failures > 0 then (
                decr failures;
                Fail.raise_ Fail.Unreachable "no route to the bucket");
              incr puts;
              inner.put ?mode k b);
          delete =
            (fun k ->
              incr deletes;
              inner.delete k);
        }
      in
      let copy what logo =
        Logo.keep_copy ~retry:0.01 store d logo;
        p "%s: holds %s, %d puts, %d deletes" what
          (match inner.get_opt (Key.share_logo d) with
            | Some b -> Bigstring.to_string b
            | None -> "nothing")
          !puts !deletes
      in
      p "%s" (Key.to_string (Key.share_logo d));
      copy "never set" None;
      copy "set" (Some "one");
      copy "started again" (Some "one");
      copy "changed" (Some "two");
      failures := 3;
      copy "changed, three failures" (Some "three");
      p "failures left: %d" !failures;
      copy "unset" None;
      copy "started again" None);
  Fs.rm_rf root
