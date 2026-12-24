(* A request body a slow peer is still taking is progress for a queue
   (spec durable-queue §8), and a peer that takes nothing more is none. *)

open Tsync_core
module Client = Tsync_http.Client

let p fmt = Printf.printf (fmt ^^ "\n")
let stall_warning = 2.

let kind =
  {
    Dqueue.decode = (fun b -> Some b);
    encode = Fun.id;
    key = (fun b -> Some b);
    note = (fun b _ -> b);
    accepts = (fun _ -> true);
    undecodable = `Discard;
  }

(* Takes [body] in 64 slices, [pause] apart, once [reading], then answers; else
   takes nothing and hangs up after 5 s. *)
let serve listener ~pause ~reading ~body =
  let fd, _ = Unix.accept listener in
  let buffer = Bytes.create 65536 in
  let rec read left =
    if left > 0 then (
      let n = Unix.read fd buffer 0 (min left (Bytes.length buffer)) in
      if n > 0 then read (left - n))
  in
  if reading then (
    for _ = 1 to 64 do
      read (body / 64);
      Thread.delay pause
    done;
    let answer = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n" in
    ignore (Unix.write_substring fd answer 0 (String.length answer));
    Thread.delay 0.5)
  else Thread.delay 5.;
  Unix.close fd

let () =
  Fs.ignore_sigpipe ();
  let dir = Filename.temp_dir "tsync-sending" "" in
  let body = 40 * 1024 * 1024 in
  Rt.run_sync (fun () ->
      let case ?pace ?(pause = 0.1) ?(body = body) name ~reading =
        let listener = Unix.socket PF_INET SOCK_STREAM 0 in
        Unix.bind listener (ADDR_INET (Unix.inet_addr_loopback, 0));
        Unix.listen listener 1;
        let port =
          match Unix.getsockname listener with
            | ADDR_INET (_, port) -> port
            | ADDR_UNIX _ -> assert false
        in
        let server =
          Thread.create (fun () -> serve listener ~pause ~reading ~body) ()
        in
        let endpoint =
          Client.endpoint (Printf.sprintf "http://127.0.0.1:%d" port)
        in
        let ended = Atomic.make None in
        let q =
          Dqueue.create ~stall_warning ~name ~ordered:false kind
            (Dqueue.Records.open_ (Filename.concat dir name))
        in
        Dqueue.start q (fun _ _ ~cancel:_ ->
            Atomic.set ended
              (Some
                 (match
                    Client.request endpoint ?pace ~meth:"PUT"
                      ~body:(Bigstring.create body) "/chunk"
                  with
                   | r -> Printf.sprintf "HTTP %d" r.status
                   | exception Fail.E _ -> "failed")));
        let began = Rt.now () in
        ignore (Dqueue.post q "job");
        let rec watch seen =
          if Atomic.get ended <> None || Rt.now () -. began > 30. then seen
          else (
            Rt.sleep 0.05;
            watch (seen || Dqueue.stalled q <> None))
        in
        let seen = watch false in
        p "%s: %s, longer than the warning delay %b, stalled %b" name
          (Option.value ~default:"never ended" (Atomic.get ended))
          (Rt.now () -. began > 2. *. stall_warning)
          seen;
        Thread.join server;
        Unix.close listener
      in
      case "a slow peer" ~reading:true;
      (* The peer reads at once: the socket would hold the end of this body, and
         the wait for a slower peer's answer is no progress. *)
      case "a slow governor" ~reading:true ~pause:0. ~body:(1024 * 1024)
        ~pace:(fun remaining ->
          Rt.sleep 0.22;
          min remaining 32768);
      case "a peer that takes nothing" ~reading:false);
  Fs.rm_rf dir
