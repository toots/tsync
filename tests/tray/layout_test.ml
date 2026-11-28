(* The dbusmenu tree of linux-tray.md §4.3 for rows that bring their own
   submenu: nested ids, clicks that reach them, and no announcement when an
   equal list comes back. *)
open Tsync_menu
open Tsync_tray_lib
module M = Menu_model

let checks = ref 0

let check what ok =
  incr checks;
  Printf.printf "%s: %s\n" (if ok then "ok" else "FAIL") what

let row ?(submenu = false) ?(children = []) ?(action = M.Nothing) label =
  M.Item
    {
      label;
      enabled = true;
      icon = None;
      checked = None;
      indent = 0;
      action;
      submenu;
      children;
      vault = None;
    }

let login n = row ~action:(Copy_password { domain = "work"; id = n }) n
let passwords_row = row ~submenu:true ~action:Show_passwords "Passwords"

let ranges =
  [
    row ~children:[login "a1"; login "a2"] "a – a";
    row ~children:[login "b1"] "b – b";
  ]

let label (r : Layout.row) =
  match r.entry with M.Item i -> i.label | Separator -> "---"

let rec print depth (rows : Layout.row list) =
  List.iter
    (fun (r : Layout.row) ->
      Printf.printf "%s%s\n" (String.make (2 * depth) ' ') (label r);
      print (depth + 1) r.children)
    rows

let () =
  let layout = Layout.create () in
  ignore (Layout.set_menu layout ~now:0. [passwords_row]);
  let announced = Layout.set_children layout Show_passwords ranges in
  print 0 (Layout.rows layout);
  let passwords = List.hd (Layout.rows layout) in
  check "one announcement, against the Passwords row"
    (announced = [passwords.id]);
  let ids = List.map (fun (r : Layout.row) -> r.id) (Layout.all layout) in
  check "every id distinct"
    (List.length (List.sort_uniq compare ids) = List.length ids);
  let a2 = List.find (fun r -> label r = "a2") (Layout.all layout) in
  check "a nested login is found by its id, with its action"
    (match Layout.find layout a2.id with
      | Some
          { entry = M.Item { action = Copy_password { id = "a2"; _ }; _ }; _ }
        ->
          true
      | _ -> false);
  check "the same ranges again announce nothing"
    (Layout.set_children layout Show_passwords ranges = []);
  let changed =
    [List.hd ranges; row ~children:[login "b1"; login "b2"] "b – b"]
  in
  ignore (Layout.set_children layout Show_passwords changed);
  check "an unchanged range keeps its ids"
    (List.exists (fun (r : Layout.row) -> r.id = a2.id) (Layout.all layout));
  Printf.printf "%d checks\n" !checks
