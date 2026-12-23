using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Threading;

namespace Tsync.Panel
{
    /// linux-panel §4.1: the summary, the picker, the shown domain's activity
    /// and warnings, and the footer's buttons.
    sealed class OverviewPage : Page
    {
        readonly PanelView panel;
        readonly Grid root = new Grid();
        readonly ContentControl header = new ContentControl(), picker = new ContentControl(), footer = new ContentControl();
        readonly ScrollViewer scroll = new ScrollViewer { VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Padding = new Thickness(0, 0, 10, 0) };
        string message = "";
        bool allWarnings;
        bool linkAsking;
        string linkProblem;
        readonly DispatcherTimer linkCopied = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(1500) };

        public override UIElement Root => root;

        public OverviewPage(PanelView panel)
        {
            this.panel = panel;
            foreach (var height in new[] { GridLength.Auto, GridLength.Auto, new GridLength(1, GridUnitType.Star), GridLength.Auto, GridLength.Auto })
                root.RowDefinitions.Add(new RowDefinition { Height = height });
            var separator = Ui.Separator();
            separator.Margin = new Thickness(-16, 8, -16, 6);
            picker.Margin = new Thickness(0, 12, 0, 0);
            scroll.Margin = new Thickness(0, 14, -10, 0);
            var place = 0;
            foreach (var e in new UIElement[] { header, picker, scroll, separator, footer }) Grid.SetRow(e, place++);
            foreach (var e in new UIElement[] { header, picker, scroll, separator, footer }) root.Children.Add(e);
            linkCopied.Tick += (_, __) => { linkCopied.Stop(); Update(); };
            Update();
        }

        public override void Update()
        {
            header.Content = Header();
            picker.Content = Picker();
            var offset = scroll.VerticalOffset;
            scroll.Content = Body();
            scroll.UpdateLayout();
            scroll.ScrollToVerticalOffset(offset);
            footer.Content = Footer();
            Mouse.Synchronize();
        }

        UIElement Header()
        {
            var paused = Activity.AllPaused(panel.Menu);
            var summary = panel.TrayProblem != null ? "The tray is not answering"
                : Activity.Summary(Json.Str(panel.Menu, "tooltip"));
            var icon = Json.Str(panel.Menu, "icon") switch
            {
                "tsync-sync-symbolic" => Glyphs.Sync,
                "tsync-paused-symbolic" => Glyphs.Pause,
                "tsync-error-symbolic" => Glyphs.Warning,
                _ => Glyphs.Check,
            };
            var words = Ui.Stack(0, Ui.Text("tsync", 16, weight: FontWeights.SemiBold), Ui.Subtle(summary, false));
            words.VerticalAlignment = VerticalAlignment.Center;
            return Ui.Row(1, 12, Ui.Icon(icon, 24, "AccentBrush"), words,
                panel.Domains.Count > 0
                    ? Ui.Button(paused ? "Resume all" : "Pause all", paused ? Glyphs.Play : Glyphs.Pause,
                        () => panel.Action(Json.Make(("setPaused", !paused))))
                    : null);
        }

        // activity.md §2: a segmented picker of the domains.
        UIElement Picker()
        {
            var domains = panel.Domains;
            if (domains.Count < 2) return null;
            var segments = new UniformGrid { Rows = 1 };
            foreach (var d in domains) segments.Children.Add(Ui.Segment(d, d == panel.Shown, () => panel.Pick(d)));
            var frame = Ui.Card(segments);
            frame.Padding = new Thickness(0);
            return frame;
        }

        UIElement Body()
        {
            if (panel.Domains.Count == 0)
                return Ui.Section(null, null, Ui.InfoRow(Glyphs.Sync,
                    panel.TrayProblem != null ? "The tray is not answering" : "No domains",
                    panel.TrayProblem ?? "Set one up with tsync config."));
            var domain = panel.Shown;
            panel.Reports.TryGetValue(domain, out var report);
            var sections = new ActivitySections(panel, domain, report, message, m => { message = m; Update(); }).Build();
            sections.Add(Warnings(Activity.Warnings(report)));
            return Ui.Stack(18, sections.ToArray());
        }

        // activity.md §3: at most shown_errors, the rest behind Show all.
        UIElement Warnings(List<object> lines)
        {
            const int shown = 5;
            if (lines.Count == 0) return null;
            var rows = (allWarnings ? lines : lines.Take(shown)).Select(line =>
            {
                var error = Json.Str(line, "level") == "err";
                return Ui.InfoRow(error ? Glyphs.Error : Glyphs.Warning, Json.Str(line, "message"),
                    Format.Relative(Format.FromUnix(Json.Num(line, "t"))),
                    Theme.Brush(error ? "NegativeBrush" : "WarningBrush"), small: true);
            }).ToList();
            if (lines.Count > shown)
                rows.Add(Ui.Button(allWarnings ? "Show fewer" : $"Show all {lines.Count}", null, () =>
                {
                    allWarnings = !allWarnings;
                    Update();
                }, subtle: true));
            return Ui.Section("Warnings and errors", Glyphs.Warning, rows.ToArray());
        }

        UIElement Footer()
        {
            var domain = panel.Shown;
            if (domain == "")
                return Ui.Row(0, 4, new Border(), Quit());
            var open = Ui.Button("Open folder", Glyphs.Folder, () =>
            {
                panel.Action(Json.Make(("openFolder", domain)));
                panel.Close();
            }, subtle: true);
            var link = Ui.Button(linkCopied.IsEnabled ? "Copied" : linkAsking ? "Making a link…" : "Copy setup link",
                linkCopied.IsEnabled ? Glyphs.Check : Glyphs.Share, () => CopySetupLink(domain),
                linkProblem ?? "A link that sets this domain up on another machine. Anyone with it can reach the domain until it expires.",
                subtle: true);
            link.IsEnabled = !linkAsking;
            if (linkProblem != null) link.SetResourceReference(Control.ForegroundProperty, "NegativeBrush");
            return Ui.Row(2, 2, open, link, new Border(), Quit());
        }

        void CopySetupLink(string domain)
        {
            linkProblem = null;
            linkAsking = true;
            Update();
            panel.Action(Json.Make(("copySetupLink", domain)), failure =>
            {
                linkAsking = false;
                if (failure != "") linkProblem = "The setup link was not copied: " + failure;
                else linkCopied.Start();
                Update();
            });
        }

        Button Quit() => Ui.Button(null, Glyphs.Quit, () => panel.Action(Json.Make(("quit", true))),
            "Quit the tsync tray; syncing goes on", subtle: true);
    }

    /// activity.md §2: one domain, top to bottom Vault, State, Transfers, This
    /// device, Problems, Stores, Details; §4 when it does not answer.
    sealed class ActivitySections
    {
        readonly PanelView panel;
        readonly string domain;
        readonly ActivityReport report;
        readonly string message;
        readonly Action<string> said;
        readonly Dictionary<string, object> status, body;

        public ActivitySections(PanelView panel, string domain, ActivityReport report, string message, Action<string> said)
        {
            this.panel = panel;
            this.domain = domain;
            this.report = report;
            this.message = message;
            this.said = said;
            status = report?.Status;
            body = report?.Body;
        }

        void Act(object request) =>
            panel.Tray.Ask(domain, request, (reply, error) =>
            {
                said(error ?? (Json.Get(reply, "ok") is bool ok && !ok ? Json.Str(reply, "error") ?? Json.Str(reply, "code") ?? "" : ""));
                panel.Refresh();
            });

        public List<UIElement> Build()
        {
            if (report == null || !report.Answered)
                return new List<UIElement> { NotAnswering() };
            return new List<UIElement> { Vault(), State(), Transfers(), Device(), Problems(), StoreList(), Details() }
                .Where(e => e != null).ToList();
        }

        UIElement NotAnswering()
        {
            if (report?.Failure == null)
                return Ui.Section(null, null, Ui.InfoRow(Glyphs.Sync, "Asking " + domain + "…"));
            return Ui.Section(null, null, Ui.InfoRow(Glyphs.Warning, "Not answering: " + report.Failure,
                report.AnsweredAt is DateTime at ? "Last answered " + Format.Relative(at) : null, Theme.Brush("WarningBrush")));
        }

        List<string> Extensions => Json.List(Json.Obj(body, "settings"), "extensions").OfType<string>().ToList();

        // §2.7
        UIElement Vault()
        {
            var machines = Json.List(status, "newMachines").OfType<string>().ToList();
            var extensions = Extensions;
            var rows = new List<UIElement>();
            rows.AddRange(machines.Select(m => Ui.InfoRow(Glyphs.Laptop, m + " can now unlock this vault")));
            if (machines.Count > 0)
            {
                var seen = Ui.Button("Mark as seen", Glyphs.Check, () => panel.Action(Json.Make(("seenMachines", domain))));
                seen.HorizontalAlignment = HorizontalAlignment.Left;
                rows.Add(seen);
            }
            if (extensions.Contains("passwords"))
                rows.Add(Ui.InfoRow(Glyphs.Key, "Passwords", onClick: () => panel.Push(new VaultPage(panel, domain, false))));
            if (extensions.Contains("totp"))
                rows.Add(Ui.InfoRow(Glyphs.QrCode, "One-time codes", onClick: () => panel.Push(new VaultPage(panel, domain, true))));
            return rows.Count == 0 ? null : Ui.Section("Vault", Glyphs.Shield, rows.ToArray());
        }

        // §2.1
        UIElement State()
        {
            var state = DomainState.Of(status, body);
            var paused = Json.Bool(status, "paused");
            var rows = new List<UIElement>
            {
                Ui.Row(1, 8, Ui.Badge(state), new Border(),
                    Ui.Button(paused ? "Resume" : "Pause", paused ? Glyphs.Play : Glyphs.Pause,
                        () => Act(Json.Make(("action", "pause"), ("arg", paused ? "off" : "on"))))),
            };
            if (state.Sentence != "") rows.Add(Ui.Subtle(state.Sentence));
            if (message != "") rows.Add(Ui.Text(message, 12, "NegativeBrush", wrap: true));
            return Ui.Section(null, null, rows.ToArray());
        }

        // §2.2
        UIElement Transfers()
        {
            var rows = new List<UIElement>();
            void Add(object t, bool up)
            {
                var rel = Json.Str(t, "rel");
                var size = Json.Num(t, "size");
                var bytes = Json.Num(t, "bytes");
                var rate = Json.Num(t, "rate");
                var name = Ui.InfoRow(up ? Glyphs.Upload : Glyphs.Download, Json.Str(t, "name"),
                    onClick: rel == null ? (Action)null : () =>
                    {
                        panel.Action(Json.Make(("reveal", Json.Make(("domain", domain), ("rel", rel)))));
                        panel.Close();
                    }, chevron: false);
                rows.Add(size > 0
                    ? Ui.Stack(4, name, Ui.Bar(bytes, size),
                        Ui.Subtle($"{Format.Bytes(bytes)} of {Format.Bytes(size)}" + (rate > 0 ? " · " + Format.Rate(rate) : "")))
                    : name);
            }
            foreach (var t in Json.List(status, "uploading")) Add(t, true);
            foreach (var t in Json.List(status, "downloading")) Add(t, false);
            var waiting = Math.Max(Json.Num(status, "pendingUploads") - Json.List(status, "uploading").Count, 0);
            if (waiting > 0)
                rows.Add(Ui.Subtle($"{waiting} more waiting"
                    + (Json.Num(status, "pendingBytes") > 0 ? ", " + Format.Bytes(Json.Num(status, "pendingBytes")) + " to send" : "")));
            if (rows.Count == 0 && Json.Num(status, "pendingDownloads") == 0)
                rows.Add(Ui.InfoRow(Glyphs.Check, "Nothing to transfer"));
            return Ui.Section("Transfers", Glyphs.Transfers, rows.ToArray());
        }

        // §2.5
        UIElement Device()
        {
            var cache = Json.Obj(body, "cache");
            var bytes = Json.Num(cache, "bytes");
            var max = Json.Num(cache, "maxCache");
            var rows = new List<UIElement>
            {
                Ui.Meter("Cache", Glyphs.Disk, max > 0 ? $"{Format.Bytes(bytes)} of {Format.Bytes(max)}" : Format.Bytes(bytes), bytes, max),
            };
            var pinned = Json.Num(cache, "pinnedBytes");
            if (pinned > 0) rows.Add(Ui.InfoRow(Glyphs.Pin, Format.Bytes(pinned) + " kept offline", small: true));
            var usage = Json.Obj(report.Process, "process");
            var ram = Json.Num(usage, "privateBytes", Json.Num(usage, "anonymousBytes"));
            if (ram > 0) rows.Add(Ui.InfoRow(Glyphs.Memory, "The service uses " + Format.Bytes(ram) + " of memory", small: true));
            return Ui.Section("This device", Glyphs.Laptop, rows.ToArray());
        }

        // §2.3
        UIElement Problems()
        {
            var queues = Json.Obj(body, "queues");
            var parked = Json.Num(queues, "parked");
            var troubled = Json.List(body, "backends").Where(Stores.Problem).ToList();
            var rows = new List<UIElement>();
            var warning = Theme.Brush("WarningBrush");
            if (parked > 0)
                rows.Add(Ui.InfoRow(Glyphs.Retry, Format.Count(parked, "upload") + " waiting to be retried",
                    Json.Str(queues, "lastError"), warning,
                    trailing: Ui.Button("Retry now", null, () => Act(Json.Make(("action", "retry"))))));
            foreach (var edit in Json.List(body, "setAside"))
                rows.Add(Ui.InfoRow(Glyphs.Archive, Json.Str(edit, "file") + ": unpublished changes cannot be read",
                    "What remains is at " + Json.Str(edit, "path") + ". Deleting that file ends this warning.", warning));
            foreach (var store in troubled)
                rows.Add(Ui.InfoRow(Glyphs.Disconnect, Json.Str(store, "name"),
                    Stores.Damaged(store) > 0 && !Stores.Down(store) && !Stores.Unreachable(store)
                        ? Format.Count(Stores.Damaged(store), "damaged chunk") : Stores.Connection(store), warning));
            if (rows.Count == 0) rows.Add(Ui.InfoRow(Glyphs.Check, "No problems", iconBrush: Theme.Brush("PositiveBrush")));
            return Ui.Section("Problems", Glyphs.Problems, rows.ToArray());
        }

        // §2.4
        UIElement StoreList()
        {
            var stores = Json.List(body, "backends");
            if (stores.Count == 0) return null;
            var rows = new List<UIElement>();
            foreach (var store in stores)
            {
                if (rows.Count > 0) rows.Add(Ui.Separator());
                var problem = Stores.Problem(store);
                var name = Json.Str(store, "name");
                var role = Json.Str(store, "role");
                var lines = new List<UIElement>
                {
                    Ui.Row(0, 8, Ui.Text(name, weight: FontWeights.SemiBold),
                        role != null && role != name ? Ui.Subtle(char.ToUpper(role[0]) + role.Substring(1), false) : null,
                        problem ? Ui.Icon(Glyphs.Warning, 14, "WarningBrush") : Ui.Icon(Glyphs.Check, 14, "PositiveBrush")),
                    Ui.Text(Stores.Connection(store), 12, Stores.Down(store) || Stores.Unreachable(store) ? "NegativeBrush" : "SubtleBrush", wrap: true),
                };
                var disk = Json.Obj(store, "disk");
                var total = Json.Num(disk, "totalBytes");
                var free = Json.Num(disk, "freeBytes");
                if (total > 0)
                    lines.Add(Ui.Meter("Space", Glyphs.Disk, $"{Format.Bytes(free)} free of {Format.Bytes(total)}", total - free, total));
                var copies = Json.Obj(store, "copies");
                if (Json.Num(copies, "owed") > 0)
                    lines.Add(Ui.Subtle($"{Json.Num(copies, "owed")} to copy"
                        + (Json.Num(copies, "jobsPerSec") > 0 ? $", {Json.Num(copies, "jobsPerSec"):0.0}/s" : "")));
                var job = Json.Obj(copies, "current");
                if (Json.Num(job, "chunks") > 0) lines.Add(Ui.Bar(Json.Num(job, "checked"), Json.Num(job, "chunks")));
                if (Stores.Damaged(store) > 0)
                    lines.Add(Ui.Text(Format.Count(Stores.Damaged(store), "damaged chunk")
                        + (Json.Bool(Json.Obj(store, "corrupted"), "truncated") ? " or more" : ""), 12, "NegativeBrush"));
                rows.Add(Ui.Stack(4, lines.ToArray()));
            }
            return Ui.Section("Stores", Glyphs.Server, rows.ToArray());
        }

        // §2.6
        UIElement Details() =>
            Ui.Section(null, null, Ui.InfoRow(Glyphs.Info, "Details", onClick: () => panel.Push(new DetailsPage(panel, domain, report))));
    }
}
