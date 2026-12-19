type fields = (string * Yojson.Safe.t) list
type target = [ `File of Key.t | `Dir of Folder_id.t ]

type t = {
  domain : Domain_name.t;
  target : target;
  filename : string;
  site : bool;
  pending : bool;
}

let corrupt = "corrupt share manifest"

let fields body =
  match Yojson.Safe.from_string body with
    | `Assoc f -> Some f
    | _ | (exception Yojson.Json_error _) -> None

let str f k =
  match List.assoc_opt k f with Some (`String s) -> Some s | _ -> None

let domain f =
  Option.bind (str f "domain") (fun d ->
      Result.to_option (Domain_name.of_string d))

let target domain f =
  match str f "type" with
    | Some "file" -> (
        match Option.bind (str f "key") Key.of_string with
          | Some k
            when Key.under (Key.manifests domain) k
                 && Key.folder_of_namespace_key domain k <> None ->
              Ok (`File k)
          | _ -> Error corrupt)
    | Some "dir" -> (
        match Option.bind (str f "folderId") Folder_id.of_string with
          | Some id -> Ok (`Dir id)
          | None -> Error corrupt)
    | _ -> Error "unknown share type"

let site target f =
  match (List.assoc_opt "site" f, target) with
    | None, _ -> Ok false
    | Some (`Bool true), `Dir _ -> Ok true
    | _ -> Error corrupt

let filename f = Option.value ~default:"share" (str f "filename")
let pending f = List.assoc_opt "pending" f = Some (`Bool true)

let expires f =
  match List.assoc_opt "expires" f with
    | Some (`Int n) -> Some (float_of_int n)
    | Some (`Float x) -> Some x
    | _ -> None

let decode body =
  let ( let* ) = Option.bind in
  let* f = fields body in
  let* domain = domain f in
  let* target = Result.to_option (target domain f) in
  let* site = Result.to_option (site target f) in
  Some { domain; target; filename = filename f; site; pending = pending f }

let without_pending f = List.filter (fun (k, _) -> k <> "pending") f

let with_pending on body =
  match fields body with
    | None -> body
    | Some f ->
        Yojson.Safe.to_string
          (`Assoc
             (without_pending f @ if on then [("pending", `Bool true)] else []))

let same a b =
  a = b
  ||
    match (fields a, fields b) with
    | Some a, Some b -> without_pending a = without_pending b
    | _ -> false
