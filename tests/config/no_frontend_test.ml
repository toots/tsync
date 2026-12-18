(* A domain with no frontend (spec 05 §2.1, 07 §2.4): accepted when stated,
   owned by a process of its own, and kept as it is by the wizard. *)

open Tsync_config

let p fmt = Printf.printf fmt

let config frontends =
  Printf.sprintf
    {|{"name":"laptop","domains":[{"name":"Files","versioning":true,"extensions":[],"backends":[{"type":"local","name":"disk","role":"main","path":"/srv/d"}]%s}]}|}
    frontends

let parsed what frontends =
  match Config.of_string (config frontends) with
    | { domains = [d]; _ } as c ->
        p "%s: %d frontends\n" what (List.length d.frontends);
        Some c
    | _ -> failwith "one domain expected"
    | exception Config.Invalid e ->
        p "%s: refused: %s\n" what e;
        None

let processes c =
  List.iter
    (fun (c : Tsync_supervisor.Supervisor.child) ->
      p "runs: %s\n" (String.concat " " c.args))
    (Tsync_supervisor.Supervisor.assign c)

(* Blank answers keep or default; the menu edits the only domain, then writes. *)
let edited what frontends =
  let menu = ref ["1"; "w"] and backends = ref ["d"] in
  let next q =
    match !q with
      | a :: rest ->
          q := rest;
          a
      | [] -> failwith "the script ran out"
  in
  let io =
    {
      Config_wizard.ask =
        (fun pr ->
          if String.starts_with ~prefix:"backends:" pr.label then next backends
          else if String.ends_with ~suffix:"[q]uit" pr.label then next menu
          else "");
      say = ignore;
    }
  in
  match
    Config_wizard.edit io (Some (Yojson.Safe.from_string (config frontends)))
  with
    | None -> failwith "the wizard quit"
    | Some j ->
        let open Yojson.Safe.Util in
        let listed =
          j |> member "domains" |> index 0 |> member "frontends" |> to_list
        in
        p "%s: %s\n" what (if listed = [] then "none" else "presented")

let () =
  p "== the config\n";
  Option.iter processes (parsed "an empty list" {|,"frontends":[]|});
  ignore (parsed "no list" "");
  ignore (parsed "not a list" {|,"frontends":"fuse"|});
  p "\n== the wizard, every question left blank\n";
  edited "none stays none" {|,"frontends":[]|};
  edited "unset takes the default" "";
  edited "a malformed list takes the default" {|,"frontends":"fuse"|}
