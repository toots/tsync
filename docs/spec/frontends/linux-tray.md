# Linux tray

`tsync-tray` is a standalone process that shows the state of every configured domain as one icon
in the desktop's notification area. It draws no window: it exports a **StatusNotifierItem** on the
D-Bus session bus, which the desktop's panel (the *host*) draws, and a click on it opens the
popup, `tsync-panel` ([linux-panel.md](linux-panel.md)), which draws everything a user reads and
does after that click. The tray is the popup's only way to the owners: it exports the
**view interface** (§4) the popup reads and acts through. The icon and tooltip are
[menu-model.md](menu-model.md)'s; shared rules (roles, mount points, the request transport,
packaging, autostart, icons) are in [linux-desktop.md](linux-desktop.md).

Hosts differ, and the protocols leave defaults open. The rules below that look redundant (two
interface names, properties sent though they hold a default, every activation method handled) each
exist because some host needs them. The panels of KDE Plasma, XFCE, Cinnamon and LXQt draw
StatusNotifier items; GNOME Shell needs an extension to.

---

## 1. Command line and exit

`tsync-tray [-v|--verbose]`, with `--help` and `--version`. It logs warnings by default and debug
lines with `--verbose` ([07 §5.7](../07-daemon-cli.md#57-logging)). A command-line error exits 1.

| end | message | exit |
|---|---|---|
| `Run` of `Quit` | — | 0 |
| the session bus closes | — | 0 |
| another tray is running | stdout `tsync-tray is already running` | 0 |
| no session bus | stderr `tsync-tray: no session bus: the tray needs a running desktop session` | 1 |
| the bus connection fails | stderr `tsync-tray: no session bus: <reason>` | 1 |
| the item's name cannot be claimed | stderr `tsync-tray: cannot claim <name>` | 1 |

Quitting the tray stops no owner.

## 2. Startup

In order:

1. **Bus address.** If `DBUS_SESSION_BUS_ADDRESS` is unset or empty: use
   `unix:path=$XDG_RUNTIME_DIR/bus` when `XDG_RUNTIME_DIR` is set and that socket exists; else
   fail (no session bus). The tray MUST NOT let a bus be started for it: a bus library left to
   guess launches a private one, which under a remote shell is a bus no panel is on, and the tray
   then runs forever drawn nowhere.
2. **Connect.** A dropped connection ends the tray through the table of §1, never through the bus
   library ending the process by itself.
3. **Single instance.** Request the bus name `org.tsync.Tray` **without queueing**. Not the owner
   → print `tsync-tray is already running`, exit 0. Two trays would draw two icons and act on one
   hold switch; a second tray that queued would take over silently when the first exits.
4. **Export** the item at `/StatusNotifierItem` (§3) and the view interface at `/Tray` (§4).
   Calls are answered from here on (§5.1). Until the first refresh, `State` has no menu.
5. **Item name.** Request `org.kde.StatusNotifierItem-<pid>-1` without queueing. Failure is fatal.
   The objects MUST be exported before the name is requested: a name on the bus whose objects do
   not answer yet refuses the first call of whoever saw the name appear.
6. **Register** with the watcher (§3.1), and ask whether a host is registered. If none is, warn
   once: `tray: no StatusNotifier host is running, so nothing will draw the icon; on GNOME this
   needs the AppIndicator extension`. The tray keeps running.
7. Refresh (§5.2), then serve.

The bus names `org.tsync.Tray` and `org.kde.StatusNotifierItem-<pid>-1` and the two object paths
are compatibility surface.

## 3. StatusNotifierItem

### 3.1 Registration

- Watcher: bus name `org.kde.StatusNotifierWatcher`, path `/StatusNotifierWatcher`, interface
  `org.kde.StatusNotifierWatcher`.
- Register by calling `RegisterStatusNotifierItem(s)` with the item's bus name. A failure is not
  an error: at login the tray may start before the watcher.
- A host is present when the watcher's property `IsStatusNotifierHostRegistered` reads true; any
  error or other shape is "no".
- The tray watches the watcher's name. **Each time the name gets a new owner**, the tray MUST
  register again and then emit `NewIcon` and `NewToolTip`. A panel that restarts forgets its
  items; without this the icon disappears until the tray restarts, or returns showing what it
  said at login.
- Calls to the watcher are bounded by `WATCHER_TIMEOUT` and are subject to §5.1.

### 3.2 Calls answered at the item path

The item answers identically on **`org.kde.StatusNotifierItem`** and
**`org.freedesktop.StatusNotifierItem`**: hosts disagree on the name.

| call | answer |
|---|---|
| `Properties.Get(iface, name)`, iface one of the two | the property; unknown name → error `UnknownProperty` |
| `Properties.GetAll(iface)`, iface one of the two | every property |
| `Properties.Get` or `GetAll` on another interface | error `UnknownInterface` |
| `Properties.Set` | error `PropertyReadOnly` |
| `Introspectable.Introspect` | a document declaring what this table answers |
| `org.freedesktop.DBus.Peer` calls | as the D-Bus specification defines them |
| `Activate(ii)`, `SecondaryActivate(ii)`, `ContextMenu(ii)` | an empty reply; then the popup is toggled (§3.5) |
| `Scroll(is)` | an empty reply; nothing is done |
| another member of an item interface | error `UnknownMethod` |
| another interface | error `UnknownInterface` |

- **Every method call that expects a reply MUST get a reply or an error**, on these paths and on
  any other path of the tray's connection (`UnknownMethod` there). An unanswered call holds its
  caller for the caller's full timeout, tens of seconds of a panel that looks wedged; and the
  calls that go unanswered are the ones nobody thought of.
- A call with no interface in its header is legal; it is dispatched by its member name among the
  interfaces of the object.
- Every click opens the same popup: there is no menu, and a host that offers a context menu on
  the secondary button calls `ContextMenu`, which the popup answers as well.

### 3.3 Properties

| name | type | value |
|---|---|---|
| `Category` | `s` | `ApplicationStatus` |
| `Id` | `s` | `tsync` |
| `Title` | `s` | `tsync` |
| `Status` | `s` | `Active`, always |
| `WindowId` | `i` | 0 |
| `IconName` | `s` | the model's icon name |
| `IconPixmap` | `a(iiay)` | empty |
| `OverlayIconName` | `s` | empty |
| `AttentionIconName` | `s` | empty |
| `AttentionMovieName` | `s` | empty |
| `ToolTip` | `(sa(iiay)ss)` | `("", [], <the model's tooltip>, "")` |
| `ItemIsMenu` | `b` | false |

- `Status` is never `NeedsAttention`: the icon already says what is wrong, and some hosts animate
  attention.
- `IconPixmap` is present and empty rather than absent: some hosts read it unconditionally.
- `ItemIsMenu` is false and there is no `Menu` property: a host given a menu draws it instead of
  calling the item, and every click must reach the popup.
- Before the first refresh: icon `tsync-idle-symbolic`, tooltip `tsync`.

### 3.4 Signals

`NewIcon` when the icon name changes and `NewToolTip` when the tooltip changes, neither with
arguments, each emitted on both item interfaces. Nothing is emitted while the value is unchanged:
a host re-reads every property on each signal, and the values are recomputed at every poll.

### 3.5 Toggling the popup

The activation's two integers are where the click was, in global coordinates (0, 0 from a host
that gives none). The tray calls `Toggle(ii)` with them on `org.tsync.Panel`, path `/Panel`,
interface `org.tsync.Panel`, under `WATCHER_TIMEOUT`. When that fails (no such name), it starts
the popup program with `--at <x>,<y>`: `tsync-panel` on the `PATH`, or the program named by
`TSYNC_PANEL` when that is set and not empty. The child is reaped when it exits and MUST NOT be
left as a zombie. Both run outside the work that answers the bus (§5.1).

A popup that is already running toggles itself, and a second popup started at the same moment
hands the click to the first and exits ([linux-panel.md §1](linux-panel.md#1-the-process)).

## 4. The view interface

Interface `org.tsync.Tray` at `/Tray`, on the tray's own connection (bus name `org.tsync.Tray`).
Every member takes and returns text; JSON where it says so.

| member | answer |
|---|---|
| `State() → s` | `{"menu": <the menu of the last refresh in menu-model.md §8's JSON form, or null>, "domains": [<the configured domains' names in config order>]}` |
| `Ask(s domain, s request) → s` | the owner's reply to `request`, a JSON object, as text; empty for no answer or an unknown domain |
| `Run(s action) → s` | runs an action of menu-model.md §8's JSON form (§6); empty once done, else the reason a copy failed |

- **`Ask` relays only** `status`, `stats`, `pause`, `retry`, `passwords_list` and `totp_list`, by
  the request's `action`; `setup_link` is not among them, the link being a secret. Anything else, or a request that is not a JSON object, is the error
  `AccessDenied` (`InvalidArgs` for text that is not JSON). A secret never crosses the bus: a
  password or a code reaches the clipboard through `Run`, which the tray carries out itself. One
  `Ask` is answered under `TRAY_PAUSE_DEADLINE`.
- **`Run`** answers once the action has run. `CopyPassword`, `CopyCode` (§6.5) and `CopySetupLink` (§6.7) answer the
  reason they failed, and raise no notification either way: the popup shows the outcome. Every
  other action answers empty, with its own notices (§6).
- `Ask` and `Run` wait on an owner or a helper; they MUST NOT delay any other call (§5.1).

## 5. Polling

### 5.1 The bus is always served

The tray MUST answer every bus call within `BUS_ANSWER_BOUND`, whatever any owner, the file
manager or the watcher is doing. No request the tray makes (to an owner, to the watcher, to the
file manager, to the popup) may delay a reply to its host or to the popup.

How the tray achieves this is its own business. What a host observes is the bound.

### 5.2 Refresh

Every `TRAY_POLL_INTERVAL`, and at once after a hold switch (§6.2):

1. **Domains.** The configured domains, in config order, each with its owner socket and its
   configured mount point ([linux-desktop.md §2](linux-desktop.md#2-where-a-domain-is-mounted)).
   - A change to the config MUST be reflected within two poll intervals, with no restart: a
     domain added by the config editor appears by itself.
   - A config that is missing, unreadable, not JSON or refused by validation is **no domains**,
     for whatever reason it fails. The tray warns once per distinct reason, keeps running, and
     shows the domains once the config is repaired.
2. **Poll.** Send `status` to every domain's owner **at the same time**, each under
   `TRAY_STATUS_DEADLINE`. No answer or a refusal makes that domain unreachable. A refresh costs
   at most one deadline, however many domains there are and however many are silent.
3. **Render** with the menu model, quit label `Quit tsync tray`.
4. Set the item's icon and tooltip (§3.4), and keep the menu for `State` (§4).

A refresh that is still waiting when the next is due is not started twice.

## 6. Actions

### 6.1 What the popup asks

The popup asks `status`, `stats` and the vault lists itself, through `Ask` (§4), and only while it
is shown ([linux-panel.md §3](linux-panel.md#3-sources)). The tray polls nothing more for it.

### 6.2 Pause syncing

`SetPaused(p)`:

1. Send `pause` with `arg` `on` or `off` to every domain's owner at the same time, each under
   `TRAY_PAUSE_DEADLINE`. A refusal or no answer is logged as a warning naming the domain and the
   reason; the others still go.
2. When every request has ended, refresh.

The tray changes nothing locally: the checkmark shows what the owners report at the next poll,
never what was asked. A domain that was not answering at the click is not held; when it answers
again it reports its own state, and the switch then reads unchecked
([menu-model.md §2](menu-model.md#2-input-one-status-per-domain)).

### 6.3 Open folder, reveal file

- `OpenFolder(domain)`: show the domain's mount point, the one the owner reported at the last
  poll, else the configured one. A domain with neither, or an unknown domain → nothing.
- `Reveal(domain, rel)`: show `<mount point>/<rel>` selected in its folder. **A file is never
  opened**: launching the application for its type could read a body that is still being written,
  or fetch one that is not local.

### 6.4 Quit

Leave. The owners keep running.

### 6.5 One-time codes

The tray is not a Wayland client, so it copies through `wl-copy` (wl-clipboard), which is, and
asks for a passphrase through `kdialog`, whose password dialog has the show-in-clear control of
[security-model §10.6](../algorithms/security-model.md#106-vault-keys-and-passphrases). Neither
helper ever receives a secret in its arguments, which other processes can list.

- **Without `WAYLAND_DISPLAY` or `wl-copy`** on the `PATH`, the tray warns once why, and a copy
  fails with that reason.
- **`CopyCode(domain, id)`** asks the owner `totp_code`, then runs
  `wl-copy --sensitive --type text/plain` with the code on its standard input, which offers
  `x-kde-passwordManagerHint` = `secret` beside the text so Klipper keeps no history of it. The
  tray waits for `wl-copy` to return, which it does once it serves the clipboard. The code is not
  cleared on a timer, never logged and not kept. A refusal, or `wl-copy` failing, is the reason
  `Run` answers; nothing is copied.
- **`Unlock(domain)`** asks `vault_status`, then runs `kdialog --password` naming the domain, and
  reads the passphrase from its standard output; on a machine not enrolled
  ([vault §6](../extensions/vault.md#6-unlocking-and-the-keystore)), a second one for the secret
  key. A dialog closed without OK sends nothing. It sends `vault_unlock` without the `secretKey`
  member when that answer is empty. `denied` or `invalid` opens the dialogs again with the
  owner's sentence above the prompt; success ends, and the popup's next list shows the domain's
  records. A status that fails, or no `kdialog` on the `PATH`, is a notification saying to run
  `tsync vault unlock`. The answers are dropped once the request is sent, never logged.
- These run outside the work that answers the bus (§5.1), one unlock at a time: an unlock asked
  while a dialog is open does nothing.

### 6.6 Passwords

**`CopyPassword(domain, id)`** asks the owner `passwords_get` for that record and copies its
`password` as `CopyCode` copies a code (§6.5); nothing else of the reply is kept.

### 6.7 Setup link

**`CopySetupLink(domain)`** asks the owner `setup_link` and copies its `url` as `CopyCode` copies
a code (§6.5); success and refusal are notified as [menu-model §1](menu-model.md#1-output) says.

## 7. Showing a path in the file manager

1. Build the URI: `file://` followed by the path, where every byte outside
   `A–Z a–z 0–9 - _ . ~ /` is written `%XX` in upper-case hexadecimal.
2. Call `org.freedesktop.FileManager1` at `/org/freedesktop/FileManager1`: `ShowFolders(as, s)`
   for a folder, `ShowItems(as, s)` for a file, with `[uri]` and an empty startup id, under
   `FILE_MANAGER_TIMEOUT`.
3. On any error (no such service, a timeout): run `xdg-open <folder>`, where `<folder>` is the
   folder itself or the file's parent directory, since that helper cannot select a file. The child
   is not waited for and MUST NOT be left as a zombie.

## 8. Failure behaviour, summarised

| situation | outcome |
|---|---|
| an owner socket is absent, refuses or is silent | that domain's row reads `Not answering`; the others are unaffected |
| every owner is silent | the error icon, `Daemon not running`, the hold switch disabled |
| the config is missing or bad | no domains, the error icon, `No domains configured`, one warning; repaired without a restart |
| the panel is not running at start | registration fails quietly; done when the watcher appears |
| the panel restarts | registered again, with the current icon and tooltip |
| no host draws items | one warning; the tray keeps running |
| no popup program | a click does nothing; the tray logs why |
| an owner refuses a pause | a warning; the checkmark shows what the owners report |
| the session bus closes | exit 0 |
| a second tray is started | it says so and exits 0 |
| no Wayland session or no `wl-copy` | one warning; a copy fails with that reason |
| a copy refused, or `wl-copy` failing | the reason, answered to the popup; nothing copied |
| an unlock refused, or `kdialog` failing | a notification with the reason |

## 9. Conformance

The tray is tested as a process on a private session bus, with a scripted host. It MUST NOT need a
desktop.

Where a rule is about order (a reply is not delayed by an owner, every owner is asked before any
is given up on), the suite asserts the order of events as its doubles record them: when a request
reached an owner, when the tray hung up on it, when a reply reached the host. It does not time
them: a duration measured on a machine that runs other work fails without the tray being wrong.
Durations are asserted only where the rule is itself a duration (a held layout, a debounce), with
the margin the suite names.

**Doubles:** a private session bus; a scripted host that plays the watcher and sends any call;
owners that answer scripted replies, and the three owners of
[linux-desktop.md §6.5](linux-desktop.md#65-the-wedged-owner); a file-manager service that
records calls, and none; a config as a file; `wl-copy` and `kdialog` doubles recording their
arguments and standard input; a popup double recording its arguments, and a popup service that
records `Toggle`.

- **Every call is answered.** Every method of the item and of the view interface, with good and
  bad arguments, an unknown member, a known member on an unknown interface, a call with no
  interface header and a call to an unknown path each get a reply or an error. **Binding:** that
  each is answered, and the error name where §3.2 or §4 gives one.
- **The bus is served while owners are silent.** With one owner that accepts and never answers,
  during a poll, an `Ask` and a hold switch, `State` and `Properties.GetAll` are answered while
  the tray's request to that owner is still outstanding: the reply reaches the caller before the
  owner sees the tray hang up. The same holds with a file manager that does not answer: the reply
  comes before the fallback helper runs. **Binding:** that order. The figure of
  `BUS_ANSWER_BOUND` is checked by hand on a panel.
- **One silent owner costs one deadline.** With N domains of which one is silent, the others'
  entries in `State` are current after one `TRAY_STATUS_DEADLINE`, for N = 2 and N = 20, and with
  every owner silent. **Binding:** every owner has received its request before the tray hangs up
  on any; the silent domain reads `Not answering`.
- **What `Ask` relays.** `status` reaches the named owner and its reply comes back as text;
  `passwords_get`, `totp_code` and `vault_unlock` are refused `AccessDenied` and reach no owner;
  a silent owner and an unknown domain answer empty.
- **The popup.** An activation with no popup running starts the popup double with `--at x,y`;
  with a popup service on the bus, the activation calls its `Toggle(x, y)` and starts nothing.
  The item has `ItemIsMenu` false and no `Menu` property.
- **Hold switch.** With one owner refusing `pause`, `State` after `Run` of `SetPaused` shows what
  the owners report; with one owner silent, the others are held and the click costs one deadline:
  every owner has received the request before the tray hangs up on the silent one.
- **Mount point.** With an owner reporting a mount point the config does not name, `OpenFolder`
  and `Reveal` name the reported one. With that owner silent, the configured one.
- **Reveal.** `Reveal` calls `ShowItems` with the percent-encoded URI of the file; with no
  file-manager service, the helper is run on the parent folder. No call opens the file.
  **Binding:** the method, the URI, the helper's argument.
- **Panel lifecycle.** Started before the watcher, the tray registers when the watcher appears.
  When the watcher's name changes owner, the tray registers again and emits `NewIcon` and
  `NewToolTip`. With no host, it runs and warns once.
- **Signals only on change.** Two refreshes with the same status emit no `NewIcon` and no
  `NewToolTip`.
- **Session.** With no bus address and no session socket, the tray exits 1 with the message of
  §1 and no bus process was started. With the socket present, it uses it. When the bus closes, it
  exits 0. A second tray prints its line and exits 0, and one item remains on the bus.
- **Config.** Started with no config, with a file that is not JSON, and with JSON that fails
  validation, the tray runs and `State` shows `No domains configured`; after each is repaired, the
  domains appear within two poll intervals. A config rewritten twice in quick succession ends
  with the second content shown.
- **Quit.** After `Run` of `Quit` the process has exited 0 and every owner still answers.
- **Copies.** With a `wl-copy` double on the `PATH`: `Run` of `CopyCode` and of `CopyPassword` run
  it with `--sensitive` and the owner's secret on standard input, its output to `/dev/null` since
  the child it leaves serving the clipboard keeps what it inherits; no argument holds the secret,
  and `Run` answers empty. With no `WAYLAND_DISPLAY`, or no `wl-copy`, `Run` answers the reason.
- **Unlock.** With a `kdialog` double answering a passphrase: `Run` of `Unlock` sends
  `vault_unlock` with it, and no helper's arguments hold it; a `denied` reply runs the double
  again with the owner's sentence; a double that exits 1 sends nothing. With no `kdialog`, it is
  a notification.

**Incidental throughout:** log wording, the introspection document's text, the order of
properties in a reply.

Not automated: what each named panel draws. That each draws the icon and delivers a primary and
a secondary click to the item is checked by hand per panel, and the result is recorded with the
panel's name and version.

## 10. Parameters

| name | recommended | protects |
|---|---|---|
| `TRAY_POLL_INTERVAL` | 3 s | the owners from a client that asks without rest; the icon from being stale |
| `TRAY_STATUS_DEADLINE` | 1.5 s, < the poll interval | the display from one silent owner: its row must say so within a poll |
| `TRAY_STATS_DEADLINE` | 4 s | a copy or an unlock from an owner that never answers |
| `TRAY_PAUSE_DEADLINE` | 5 s | the switch and every `Ask` from a request that never settles; long enough for the owner to make the state durable |
| `BUS_ANSWER_BOUND` | 100 ms | the panel from a tray that looks wedged |
| `FILE_MANAGER_TIMEOUT` | 5 s | a click from a file manager that does not answer, before the fallback runs |
| `WATCHER_TIMEOUT` | 5 s | registration from a watcher that does not answer |
