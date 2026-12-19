open Tsync_core
open Tsync_store

(* The signature, then IHDR, the first chunk: its length, name, width and
   height. *)
let header = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR"

let is_png b =
  String.length b >= String.length header + 8
  && String.starts_with ~prefix:header b

let wide_enough b =
  let least = Int32.of_int Share_preview.min_side in
  String.get_int32_be b 16 >= least && String.get_int32_be b 20 >= least

let load ~domain path =
  let invalid why =
    raise
      (Tsync_config.Config.Invalid
         (Printf.sprintf "http-proxy for %s: shareLogo %s: %s"
            (Domain_name.to_string domain)
            path why))
  in
  match Unix.stat path with
    | exception Unix.Unix_error (e, _, _) -> invalid (Unix.error_message e)
    | { st_kind = S_REG; st_size; _ } when st_size <= Share_preview.max_bytes
      -> (
        match Fs.read_file path with
          | b when not (is_png b) -> invalid "not a PNG image"
          | b when not (wide_enough b) ->
              invalid
                (Printf.sprintf "less than %d pixels wide or high"
                   Share_preview.min_side)
          | b -> b
          | exception Fail.E f -> invalid f.reason
          | exception Unix.Unix_error (e, _, _) ->
              invalid (Unix.error_message e))
    | { st_kind = S_REG; _ } ->
        invalid (Printf.sprintf "larger than %d bytes" Share_preview.max_bytes)
    | _ -> invalid "not a file"

let settle (store : Store.t) domain logo =
  let key = Key.share_logo domain in
  let held = Option.map Bigstring.to_string (store.get_opt key) in
  let log what =
    Log.info "http-proxy for %s: share logo %s %s"
      (Domain_name.to_string domain)
      what store.name
  in
  if held <> logo then (
    match logo with
      | Some b ->
          store.put key (Bigstring.of_string b);
          log (if held = None then "copied to" else "replaced on")
      | None ->
          ignore (store.delete key);
          log "deleted from")

let keep_copy ?(retry = 60.) store domain logo =
  let rec attempt ~first =
    match settle store domain logo with
      | () -> ()
      | exception Fail.E f ->
          (if first then Log.warn else Log.debug)
            "http-proxy for %s: share logo not copied to %s yet: %s"
            (Domain_name.to_string domain)
            store.name f.reason;
          Stop.sleep retry;
          attempt ~first:false
  in
  try attempt ~first:true with Stop.Stopping -> ()
