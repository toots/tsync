(* 07 §5.5 [pools]: a listener's status page is read by the holder of one
   domain's secret, so no pool is named after another domain's host. *)

let () =
  let ends =
    List.map Tsync_http.Client.endpoint
      ["https://one.example/base"; "https://two.example"]
  in
  let self =
    Tsync_status.Self_report.self ~role:"store server" ~serves:["d"] ()
  in
  List.iter
    (fun (p : Tsync_status.Status_report.pool) ->
      Printf.printf "%s: %d slots\n" p.name p.max)
    self.pools;
  ignore (Sys.opaque_identity ends)
