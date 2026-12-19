open Tsync_core

let port p =
  match int_of_string_opt p with
    | Some p when p >= 1 && p <= 65535 -> None
    | _ -> Some "expected 1 to 65535"

let fields =
  Field_spec.
    [
      f ~check:port ~blank:"443 with TLS, else 80" "port" "Port" Int;
      f "bind" "Bind addresses" String;
      f "max_concurrent" "Concurrent data operations" Int;
      f ~check:absolute_path
        ~blank:"no TLS: plain HTTP, on loopback unless bind is set"
        "ssl_certificate" "TLS certificate" Path;
      f ~check:absolute_path ~blank:"no TLS; required with a certificate"
        "ssl_certificate_key" "TLS key" Path;
      f ~secret:true ~check:secret_length "secret" "Shared secret" String;
      f ~default:"false" "shares" "Share links (yes, no, or a backend name)"
        Bool_or_string;
      f ~check:absolute_path ~blank:"the tsync logo" "shareLogo"
        "Share link logo (PNG)" Path;
      f ~default:"false" "readOnly" "Read-only" Bool;
      f ~default:"false" "uploads" "Whole-file uploads" Bool;
      f ~default:"true" "projectCommits" "Project the commits it receives" Bool;
      f "maxEntryCommands" "Changes in one log entry" Int;
      f "max_put_body" "Largest PUT body" Size;
      f "max_bulk_body" "Largest bulk body" Size;
      f "max_body_memory" "Body memory" Size;
      f "idle_timeout" "Idle timeout (s)" Float;
      f "header_timeout" "Header timeout (s)" Float;
      f "keepalive_timeout" "Keep-alive timeout (s)" Float;
      f "max_connections" "Connections" Int;
      f "max_share_responses" "Concurrent share responses" Int;
      f "max_zip_members" "ZIP members" Int;
      f ~check:absolute_path ~blank:"none: site shares are served as folders"
        "sites_root" "Site shares directory" Path;
      f ~check:http_url ~blank:"none; required with a directory" "sites_url"
        "Site shares URL" String;
      f ~check:absolute_path ~blank:"no pushes to iOS clients" "push_key"
        "APNs signing key (.p8)" Path;
      f "push_key_id" "APNs key ID" String;
      f "push_team_id" "Apple team ID" String;
      f "push_topic" "APNs topic (<app id>.pushkit.fileprovider)" String;
    ]

let () =
  Tsync_config.Frontend.register "http-proxy"
    {
      fields;
      wizard =
        Some
          {
            systems = [`Linux; `Macos];
            question = "serve it to other machines over HTTPS";
            asks =
              [
                "port";
                "secret";
                "ssl_certificate";
                "ssl_certificate_key";
                "shares";
              ];
          };
      presenting = None;
      commands_only = None;
      pulled = None;
      group = None;
      commands = [];
    }
