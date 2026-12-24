# Command reference

## Commands

Every command takes `-v` (narrate each step), `-q` (no progress) and `--help`. Commands that act on a domain take `-d NAME` / `--domain NAME`.

**Which domain.** With one domain configured, it is that one. With several, pass `--domain`, or set a default:

```bash
tsync default-domain media     # set
tsync default-domain           # print
tsync default-domain --clear
```

`tsync status` always covers every domain.

**Paths inside a domain** are spelled the same way in every command (`ls`, `cache`, `versions`, `share`, `export`, `mirror --path`, `rsync`):

| Spelling | Means |
|---|---|
| `photos/2024/a.jpg` | That path in the domain the command acts on |
| `media:photos/2024/a.jpg` | That path in the domain `media`. `media:` alone is its root. |
| `:photos/2024/a.jpg` | The same as the first, written out. `rsync` needs it to tell a domain path from a local one. |
| `/home/you/tsync/media/photos/2024/a.jpg` | A path under a domain's mount point names that domain (Linux) |

A command acts on one domain: paths naming two, or one that differs from `--domain`, are refused.

**Service**

| Command | Does |
|---|---|
| `tsync status [--json] [--totals [--exact] [--reload]] [-w SECONDS]` | Report on everything tsync runs on this machine. `--totals` adds how much each store holds, estimated from a sample, or counted in full with `--exact`; the count runs in the background, so ask again for its result. |
| `tsync logs [-f] [-n N]` | Show the service log; the last 200 lines by default |
| `tsync stop` | Stop it |
| `tsync start [--mount PATH] [--tls system\|openssl\|native]` | Run in the foreground. `--mount` works with a single domain. |
| `tsync pause`, `tsync resume` | Hold or release every change and every download of a domain |
| `tsync retry` | Run parked work again now |

**Setup**

| Command | Does |
|---|---|
| `tsync config` | Print the domains as read, secrets masked |
| `tsync config --summary` | Each domain's folder, where it is stored and what it brings beside the files, in plain words |
| `tsync config --edit` | Create or change the config through prompts |
| `tsync config --edit --advanced` | The same, also asking about the [advanced settings](tuning.md#advanced-settings); answer `-` to remove one |
| `tsync config share DOMAIN... [--url URL] [--expires DUR]` | Print a [setup link](server.md#from-a-setup-link) for these domains; `--url` is the server's public address, on the server |
| `tsync config share --revoke LINK` | Stop a setup link |
| `tsync config join LINK` | Add the domains of a setup link to this machine |
| `tsync default-domain [NAME] [--clear]` | See above |
| `tsync build-info` | What this binary includes, and where it keeps things |

**Files**

| Command | Does |
|---|---|
| `tsync ls [PATH] [--deleted]` | List a folder and whether each file's content is on this machine; `--deleted` adds deleted files that can be [put back](history.md) |
| `tsync cache --fetch [--keep DUR] PATH…` | Make files or folders available offline |
| `tsync cache --fetch --keep forever PATH…` | Keep them offline until evicted, new and changed files included |
| `tsync cache --evict PATH…` | Make them online only |
| `tsync import DIR [--only GLOB] [--exclude GLOB] [--force-rehash]` | Upload a directory into the domain |
| `tsync import --map FILE [DIR] [--force-rehash]` | Upload the files a map lists, each at its own domain path: one `LOCAL_PATH<TAB>DOMAIN_PATH[<TAB>MTIME_NS<TAB>CREATED_NS]` per line, relative local paths from DIR |
| `tsync rsync SRC DST [--move] [-n]` | Copy or move between a local path and a domain, or within one |
| `tsync export [PATH…] DIR [--source NAME] [-j N]` | Write files from the stores to a directory |
| `tsync share [PATH] [--site] [--expires DUR] [--token HEX]` | Print a public link; `--site` opens a folder's pages as a website ([site shares](sharing.md#site-shares)) |
| `tsync share --revoke TOKEN\|URL` | Stop a link |
| `tsync share --clear-cache` | Delete prepared share downloads |
| `tsync versions [PATH]` | List a file's versions, or every deleted file |
| `tsync versions --revert PATH [--version TS]` | Put a version back |

**Stores**

| Command | Does |
|---|---|
| `tsync sync [--full]` | Pick up other machines' changes and publish this one's now; `--full` reads the store's whole tree |
| `tsync mirror [--source NAME] [--path P \| --skip-chunks]` | Copy from one backend to the others |
| `tsync data-integrity [--detail] [--verify \| --repair [--dry-run] [--source NAME]]` | Report on the tree and the chunks, re-check the chunks, or repair them |
| `tsync void-entry N` | Pass a damaged entry of the change log that no machine can read |
| `tsync expire DATE [--apply]` | Remove history older than `YYYY-MM-DD` |
| `tsync expire DATE --export FILE` | List the versions that would go to FILE, to edit ([choosing the versions](history.md#choosing-the-versions-that-go)) |
| `tsync expire --from FILE [--apply]` | Remove exactly the versions FILE lists |
| `tsync gc [--apply] [--verify] [--budget SECONDS]` | Reclaim unused chunks |
| `tsync gc --expire FILE \| --expire-before DATE [--apply]` | Expire those versions and collect what they free, in one run; without `--apply`, report the space ([choosing the versions](history.md#choosing-the-versions-that-go)) |
| `tsync gc --status \| --abort` | Look at, or abandon, an open run |
| `tsync gc --probe \| --outstanding \| --retry-outstanding` | The delete requests handed to bucket copies |

**Vault** (see [the vault](vault.md))

| Command | Does |
|---|---|
| `tsync vault init [--generate] [--kit FILE] [--stdin]` | Create the domain's vault; prints the secret key once, and with `--kit` writes the emergency kit |
| `tsync vault unlock [--stdin]` | Unlock it on this machine; the first time also asks for the secret key |
| `tsync vault lock [--forget]` | Forget the vault's key here; `--forget` also forgets the secret key |
| `tsync vault passphrase [--generate] [--new-secret-key] [--stdin]` | Change the passphrase, and optionally the secret key |
| `tsync vault kit --output FILE [--stdin]` | The emergency kit, a page to print with the secret key and its QR code; asks for the passphrase |
| `tsync vault rekey [--new-passphrase] [--generate] [--kit FILE] [--stdin]` | A new key and secret key, every record re-encrypted: shuts out every other machine until it has the new secret key |
| `tsync vault machines [--name NAME]` | The machines that joined the vault; `--name` renames this one |
| `tsync vault export --output FILE [--stdin]` | Every record, the vault's keys and its appearance in one file, sealed with the passphrase and this machine's secret key; asks for the passphrase |
| `tsync vault import FILE [--backup-key] [--stdin]` | Put an export into this domain's vault, which must be new and empty; asks for the passphrase and secret key the export was made with, or with `--backup-key` a scheduled backup's backup key |
| `tsync vault backup-key [--kit FILE]` | A new backup key for scheduled backups; shows it once, and with `--kit` writes a page to print |
| `tsync vault status` | Whether it exists, is unlocked here, and this machine is enrolled |
| `tsync vault delete` | Remove the vault and every record in it, after confirming the domain's name |
| `tsync totp add [URI \| --secret S --issuer I --account A]` | Add a two-factor code; `-` reads the link or seed from standard input |
| `tsync totp list [FILTER] [--show-codes]` | The codes' records; their current codes only with `--show-codes` |
| `tsync totp code ID` | One current code |
| `tsync totp import FILE`, `tsync totp export` | From another authenticator's plain-text export; out as `otpauth://` links, after the passphrase |
| `tsync totp rename ID`, `tsync totp remove ID` | Change or remove one record |
| `tsync passwords add --title T [--url SITE]… [--username U] [--password - \| --generate N \| --words N]` | Add a login; `--otpauth`/`--totp` link a two-factor code |
| `tsync passwords generate [--generate N] [--no-symbols] [--words N]` | Print a generated password, saved nowhere |
| `tsync passwords add --note --title T [--notes TEXT] [--field N=V]… [--secret-field N]…` | Add a note, with custom fields |
| `tsync passwords list [--site SITE] [--filter TEXT]` | Logins and passkeys, never a password |
| `tsync passwords get ID` | A login's password alone |
| `tsync passwords edit ID`, `tsync passwords remove ID` | Change or remove a login or passkey |
| `tsync passwords merge [--check] [--totp ID] ID OTHER…`, `tsync passwords merge --suggest [--apply]` | Fold duplicate logins of one account into the first; list likely duplicates |
| `tsync passwords import FILE`, `tsync passwords export` | From a browser's CSV export; out as CSV, after the passphrase |

**macOS only**

| Command | Does |
|---|---|
| `tsync fileprovider reimport` | Have Finder list the domain again |
| `tsync fileprovider reset` | Remove the domain from Finder and add it back |
| `tsync fileprovider purge` | Uninstall |

**Windows only**

| Command | Does |
|---|---|
| `tsync cloudfiles reimport` | Compare the folder with the domain again, changing what differs |
| `tsync cloudfiles reset` | Empty the folder and let it fill again from the domain; refused while it holds a change the domain does not |
| `tsync cloudfiles purge` | Release every folder from Windows and remove the service task and local state, keeping the config and the folders; the uninstaller runs it |

**Exit status.** 0 on success. 1 when something failed or, for `data-integrity`, was found wrong; the reason is one sentence on stderr. 2 when the invocation itself is refused: arguments that contradict each other, paths naming two domains, a command that cannot apply to this domain. 124 for a mistake on the command line.

## The status report

```
tsync on nas — 1 domain, 3 processes, up 11m 11s, load 0.4

Domain media
  settings         versioning on, symlinks keep, chunk 8.0 MiB (default), cache chunk 16.0 MiB
  concurrency      4 uploads, 4 chunk buffers, 8 downloads
  cache            7494 chunks, 9.9 GiB of 10.0 GiB
  Frontend fuse       pid 101  /home/you/tsync/media
  Backend cloud (s3, main)  bucket media-bucket
    link             wan
    reachable        yes (51 ms)
    corrupted        not checked — no verification has run
    traffic          up 0 B (0 B/s), down 92 B (4 B/s)

Processes
  …
Uplinks
  wan        steady, 2.8 MiB/s (measured)
```

Each domain shows its settings, its cache, its frontends and its backends. Then come the processes, the links, any long command in progress under `Jobs`, and the latest warnings.

A healthy report is short. These lines appear only when there is something to say:

| Line | Meaning | What to do |
|---|---|---|
| `PAUSED` | Changes and downloads are held | `tsync resume` |
| `uploads … pending` | Files waiting to upload, and how much | Nothing; it is working |
| `MAIN OFFLINE` | No main answers. Reads use a replica if there is one; edits wait. | Bring the main back |
| `HELD DOWN` | This backend failed repeatedly and is being left alone for the time shown | It is retried on its own |
| `UNREACHABLE` | This backend did not answer, with the reason | Check the network or the credentials |
| `copies … owed` | A replica or backfill is behind by that many objects | Nothing; it catches up |
| `(… parked)` | Work for a copy was set aside after failing for good | Fix the cause, then `tsync retry` |
| `pending … to commit` | Changes made here and not published yet | Nothing; they go within seconds once uploaded |
| `projection` | Who writes this machine's changes to the store's tree: this machine, or the server it reaches its storage through | Nothing |
| `projecting` | Changes committed here are still being written to the store's tree, where a new machine and shares read them | Nothing; it catches up |
| `PARKED` | An upload failed for good, with the error | Fix the cause, then `tsync retry` |
| `CANNOT FOLLOW` | The store holds a change this machine cannot read, with the reason. Nothing is picked up or published until it is dealt with. | Upgrade tsync here; if the entry is damaged, `tsync void-entry N` on any machine |
| `CORRUPTED` | A store found damaged chunks | `tsync data-integrity --repair` |
| `corrupted  not checked` | Nothing verifies this store | See [data integrity](copies.md#data-integrity) |
| `UNREADABLE EDIT` | The unpublished changes to that file cannot be read. What remains of them is kept at the path shown. | Recover what you can from that file, then delete it: the warning ends, and the space is freed at the next start |
| `UNREADABLE JOB` | A copy job for this replica or backfill cannot be read, so the copy may lack something | `tsync mirror`, then delete the file shown |
| `NOT ANSWERING` | A tsync process is not responding | `tsync logs`; restart the service |

## Logs

On Linux and macOS tsync logs to the system, and on Windows to a file. `tsync logs` reads it back either way.

| Platform | Reads | Notes |
|---|---|---|
| Linux | The systemd journal: `journalctl -t tsync` | Needs systemd-journald. Without it, the log is wherever your init system sends the service's stderr. |
| macOS | `~/Library/Logs/tsync-daemon.log` | Nothing rotates this file. |
| Windows | `%LOCALAPPDATA%\tsync\logs\tsync.log` | Nothing rotates this file. The tray logs to `tray.log` beside it. |

On macOS the File Provider extension is started by the system and logs separately:

```bash
log show --last 1h --predicate 'subsystem == "org.feverdreamtv.tsync"'
```

The most recent warnings and errors are also at the end of `tsync status`, and of a server's status page.
