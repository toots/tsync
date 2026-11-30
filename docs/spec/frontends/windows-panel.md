# Windows popup

`tsync-panel.exe` is the window a left click on the tray icon opens ([cloud-files §15](cloud-files.md#15-tray)).
It shows what the Linux popup shows ([linux-panel.md](linux-panel.md)): the Activity screen of
[activity.md](activity.md), the passwords and the one-time codes. It is a WPF program on the .NET
Framework 4.8 that every supported Windows ships, drawn as a Windows 11 flyout: rounded corners,
the system's acrylic backdrop, Segoe UI Variable and Segoe Fluent Icons, in the system's light or
dark mode and accent colour. On Windows 10 the backdrop is a solid colour and the icons are Segoe
MDL2 Assets.

The popup never talks to an owner. Everything it shows comes from the tray, and every action goes
back through it. A password, a code or a setup link never reaches the popup's process: the tray
copies it.

---

## 1. The process and its pipe

The tray starts `tsync-panel.exe`, from its own folder, at the first left click, with the child's
standard input and output as the pipe between them; the process stays after its window closes, so
that the next click opens it at once. When it exits, the next click starts it again. Without the
program, a left click raises the notification `The panel is not installed; right-click the icon
for the menu.`; the right click's menu is always there.

Each side writes one JSON object per line, UTF-8.

| from | line | meaning |
|---|---|---|
| tray | `{"toggle": true}` | the icon was clicked (§2.2) |
| popup | `{"id": n, "state": true}` | [linux-tray §4](linux-tray.md#4-the-view-interface)'s `State` |
| popup | `{"id": n, "ask": {"domain": d, "request": {…}}}` | its `Ask` |
| popup | `{"id": n, "run": <action>}` | its `Run` |
| tray | `{"id": n, "reply": …}` or `{"id": n, "error": "<reason>"}` | the answer to request `n` |

`reply` is `State`'s object, `Ask`'s owner reply (`null` for no answer), or `Run`'s text. The
tray relays exactly what [linux-tray §4](linux-tray.md#4-the-view-interface) relays, refusing the
rest as an `error`; the rules are the tray core's, one for both trays. The tray answers each
request on its own, so a slow owner delays only its own answer. The popup's standard input closing
is the tray gone: the popup exits.

## 2. The window

`PANEL_WIDTH` by `PANEL_HEIGHT`, no title bar, not in the taskbar or in Alt+Tab, above other
windows.

### 2.1 Placement

On the monitor holding the pointer at the click, against its work area: centred horizontally on
the pointer, kept `PANEL_MARGIN` inside the work area, at its bottom when the pointer is in the
monitor's lower half and at its top otherwise. It slides in by `PANEL_MARGIN` and fades in, in
`PANEL_REVEAL`.

### 2.2 Closing

`{"toggle": true}` closes an open window and opens a closed one, except within
`TOGGLE_GUARD` of its closing by losing focus: the click on the icon that took the focus closed
it, and must not open it again. The window closes when it loses focus, and on Escape on the first
page (Escape on a pushed page goes back). Closing returns it to its first page.

## 3. Sources and pages

[linux-panel §3 and §4](linux-panel.md#3-sources) hold, with the pipe's requests in place of the
bus's calls: the same requests while the window is shown and none otherwise, the same pages, rows,
buttons and sentences. Copies of a username and of a report go through the popup's own clipboard;
every other copy is the tray's `Run`.

## 4. Parameters

| name | recommended | protects |
|---|---|---|
| `PANEL_WIDTH` × `PANEL_HEIGHT` | 380 × 600 DIPs | a page from being wider than a flyout, or too short for a domain's sections |
| `PANEL_MARGIN` | 12 DIPs | the window from touching the taskbar or the screen's edge |
| `PANEL_REVEAL` | 150 ms | the window from appearing without a sign of where it came from |
| `TOGGLE_GUARD` | 300 ms | the click that closed the window from opening it again |

`TYPING_PAUSE` and `COPIED_FEEDBACK` are [linux-panel §5](linux-panel.md#5-parameters)'s;
`status_poll`, `stale_after`, `smoothing` and `shown_errors` are
[activity.md §5](activity.md#5-parameters)'s.

## 5. Conformance

- **Pages render.** `tsync-panel --grab <file> [--page passwords|codes|details]`, run by a double
  of the tray answering [linux-panel](linux-panel.md)'s fixtures over the pipe, renders the page
  off screen, saves it as PNG and the text it shows beside it as `<file>.txt`, and exits 1 on any
  exception. Each page renders, its text holds what the fixtures put on it, and its picture is
  looked at when a page changes. **Binding:** every page renders and shows its fixtures' rows.
- **Secrets.** No request the popup sends is one the tray refuses, and no reply it receives
  carries a password; the tray core enforces it.

Not automated: placement on each taskbar edge, the backdrop, closing on focus loss, and a copy
that pastes. They are checked by hand per Windows release, recorded with its build.
