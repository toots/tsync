# Linux popup

`tsync-panel` is the window a click on the tray icon opens ([linux-tray.md §3.5](linux-tray.md#35-toggling-the-popup)).
Everything a user reads or does after that click is here: the Activity screen of
[activity.md](activity.md), the passwords and the one-time codes. It is a Qt Quick program in the
desktop's style (Kirigami, the `org.kde.desktop` controls), so that it reads as part of the panel
the way the panel's own popups do.

The popup never talks to an owner. Everything it shows comes from the tray's view interface
([linux-tray.md §4](linux-tray.md#4-the-view-interface)), and every action goes back through it.
A password or a code never reaches the popup's process: the tray copies it.

---

## 1. The process

`tsync-panel [--at <x>,<y>] [--hidden]`, with `--help`.

1. **Session bus.** None → stderr `tsync-panel: no session bus: <reason>`, exit 1.
2. **Single instance.** If `org.tsync.Panel` has an owner, call its `Toggle(x, y)` with the
   `--at` point (0, 0 without one) and exit 0. A tray that starts the popup while another one is
   starting gets one window.
3. Load the pages, export `Toggle(ii)` on interface `org.tsync.Panel` at `/Panel`, then claim
   `org.tsync.Panel`. The object is exported before the name is claimed: a caller that sees the
   name must find the object.
4. Open the window at the `--at` point (§2), unless `--hidden`.

The process stays after its window closes, so that the next click opens it at once. It exits with
the session.

`Toggle(x, y)`: the window open → close it (§2.2); closed → open it at (x, y).

## 2. The window

`PANEL_WIDTH` by `PANEL_HEIGHT`, with rounded corners and no title bar, in the colours of the
desktop's scheme, light or dark.

### 2.1 Placement

The point is where the icon was clicked; (0, 0) is a host that gave none, read as the bottom right
corner of the primary screen. The screen is the one holding the point.

- **Wayland**: a client cannot place its own window, so the window is a layer surface
  (wlr-layer-shell, through layer-shell-qt), on the `top` layer, with keyboard focus on demand and
  an exclusive zone of 0, which keeps it clear of the panels' own zones. It is anchored to the
  screen's edge nearest the point vertically and horizontally, and its margin along that edge
  centres it on the point, kept on the screen. The surface is set up before the window is first
  shown, as the protocol requires.
- **X11**: a frameless tool window above the others, centred horizontally on the point, below it
  when the point is in the top half of the screen and above it otherwise, kept within the screen's
  available area.

### 2.2 Closing

The window closes on a second click of the icon, on Escape on the first page (Escape on a pushed
page goes back), and when it loses focus. Closing returns it to its first page.

## 3. Sources

While the window is shown, every `status_poll` ([activity.md §5](activity.md#5-parameters)), and
not at all otherwise:

- `State` of the tray: the domains, the icon and the tooltip of the last refresh, and whether
  every domain is paused (the menu's hold switch checked).
- `Ask` of the shown domain's `status` and `stats` (`arg` `frontend`), at the same time; the
  report is built from both under the rules of [activity.md §1](activity.md#1-sources), its
  failure, `stale_after` and `smoothing` included. A domain not shown is not asked.

An `Ask` answered empty, or the tray not answering, is a domain that did not answer.

## 4. Pages

### 4.1 The first page

Top to bottom:

- **Summary**: the tray's icon, `tsync`, and the tooltip's summary (the text after `tsync — `);
  `The tray is not answering` when `State` fails. **Pause all** / **Resume all** runs `SetPaused`.
- **Picker**: with more than one domain, one segment per domain, as
  [activity.md §2](activity.md#2-one-domain) says.
- **The domain** as [activity.md §2](activity.md#2-one-domain) and §4 describe it, scrolled
  within the window:
  - **Pause** / **Resume** beside the badge is the domain's own: `Ask` `pause` with `arg` `on` or
    `off`. **Retry now** is `Ask` `retry`. A refusal is shown under the badge.
  - **Mark as seen** runs `SeenMachines(domain)`.
  - A transfer's row runs `Reveal(domain, rel)` and closes the window.
  - **Passwords** and **One-time codes** open §4.2 for a domain whose `settings.extensions`
    lists `passwords` or `totp`.
  - **Details** opens §4.3.
- **Warnings and errors** as [activity.md §3](activity.md#3-below-the-domain), with **Show all**
  in place.
- **Open folder** runs `OpenFolder(domain)` and closes the window. **Copy setup link** runs
  `CopySetupLink(domain)` and marks itself `Copied` for `COPIED_FEEDBACK` on an empty answer, or
  shows the reason beside it. **Quit tray** runs `Quit`.

With no domain: `No domains` and how to add one; with the tray not answering, its error.

### 4.2 Passwords and one-time codes

One domain's logins (`passwords_list`) or codes (`totp_list`), asked through `Ask` when the page
opens, and again `TYPING_PAUSE` after the search field last changed, with its text as `filter`.

- A row names a login by its title, or its username when it has none, with the username beneath;
  a code by its issuer and account, with the code itself and its seconds left, which turn to a
  warning colour for the last five. Notes and passkeys have no row.
- The list scrolls: it holds every record, however many.
- **A click on a row copies its secret**: `Run` of `CopyPassword(domain, id)` or
  `CopyCode(domain, id)`. An empty answer marks the row `Copied` for `COPIED_FEEDBACK`; a reason
  is shown above the list.
- A login with a username has a button that copies the username, which is not a secret, through
  the popup's own clipboard.
- Codes are asked again when the first shown one runs out.
- Refused `locked`: `Locked` and **Unlock…**, which runs `Unlock(domain)` and asks again when it
  answers. Refused `not_found`: `This domain has no vault`. No answer: `tsync is not answering`.
- No record: `No passwords` or `No codes`; with a filter, `Nothing matches`.

### 4.3 Details

[activity.md §2.6](activity.md#26-details): the settings in force as labelled rows, when the
report was asked, and **Copy report**, which copies both replies as indented JSON through the
popup's clipboard.

## 5. Parameters

| name | recommended | protects |
|---|---|---|
| `PANEL_WIDTH` × `PANEL_HEIGHT` | 24 × 34 grid units of the desktop's style | a page from being wider than a panel's popup, or too short for a domain's sections |
| `TYPING_PAUSE` | 250 ms | the owner from one list request per keystroke |
| `COPIED_FEEDBACK` | 1.5 s | the user from wondering whether the click took |

`status_poll`, `stale_after`, `smoothing` and `shown_errors` are [activity.md §5](activity.md#5-parameters)'s.

## 6. Conformance

[activity.md §6](activity.md#6-conformance) holds, with the popup in place of the app.

- **Pages render.** `tsync-panel --grab <file> [--page passwords|codes|details]` opens beside any
  running popup, renders off screen, saves the window and exits 1 if Qt printed any warning while
  loading or drawing, other than KIconThemes' (`kf.iconthemes`) about icon themes the distribution
  lacks. With a double of the tray's view interface answering fixed replies, each
  page renders without a warning, and its picture is looked at when a page changes.
  **Binding:** no warning on any page.
- **Secrets.** No request the popup sends through `Ask` is one the tray refuses, and no reply it
  receives carries a password ([linux-tray.md §4](linux-tray.md#4-the-view-interface) enforces it).

Not automated: placement beside each named panel, closing on focus loss, and a copy that pastes.
They are checked by hand per desktop, recorded with its name and version.
