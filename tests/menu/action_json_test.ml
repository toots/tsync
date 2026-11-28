(* menu-model §8: every action reads back from its JSON form, which is how the
   Linux tray's Run takes an action from the popup; anything else reads as
   none. *)
open Tsync_menu
module M = Menu_model

let actions : M.action list =
  [
    Nothing;
    Open_folder "photos";
    Reveal { domain = "photos"; rel = "a/b.txt" };
    Set_paused true;
    Set_paused false;
    Show_stats;
    Show_codes;
    Copy_code { domain = "work"; id = "t1" };
    Unlock "work";
    Seen_machines "work";
    Copy_report;
    Show_passwords;
    Copy_password { domain = "work"; id = "l1" };
    Copy_setup_link "photos";
    Quit;
  ]

let action_json action =
  match
    M.entry_to_json
      (M.Item
         {
           label = "";
           enabled = true;
           icon = None;
           checked = None;
           indent = 0;
           action;
           submenu = false;
           children = [];
           vault = None;
         })
  with
    | `Assoc fields -> List.assoc "action" fields
    | _ -> assert false

let () =
  List.iter
    (fun action ->
      let json = action_json action in
      Printf.printf "%s: %s\n"
        (Yojson.Safe.to_string json)
        (if M.action_of_json json = Some action then "read back" else "WRONG"))
    actions;
  List.iter
    (fun text ->
      Printf.printf "%s: %s\n" text
        (match M.action_of_json (Yojson.Safe.from_string text) with
          | None -> "none"
          | Some _ -> "READ"))
    [
      {|{"quit":false}|};
      {|{"copyPassword":{"domain":"work"}}|};
      {|{"setPaused":"yes"}|};
      {|{"unlock":"a","quit":true}|};
      {|{"passwordsGet":"x"}|};
      {|[]|};
    ];
  Printf.printf "%d actions\n" (List.length actions)
