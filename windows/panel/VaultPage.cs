using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Threading;

namespace Tsync.Panel
{
    /// linux-panel §4.2: one domain's logins or codes, searched as typed. A
    /// click copies the record's secret through the tray, so no secret reaches
    /// this process.
    sealed class VaultPage : Page
    {
        sealed class Item
        {
            public string Id, Title, Detail, Code;
            public DateTime? Expires;
        }

        readonly PanelView panel;
        readonly string domain;
        readonly bool codes;
        readonly Grid root = new Grid();
        readonly TextBox search;
        readonly ContentControl notice = new ContentControl();
        readonly ScrollViewer scroll = new ScrollViewer { VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Padding = new Thickness(0, 0, 10, 0) };
        readonly DispatcherTimer typing = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(250) };
        readonly DispatcherTimer expiry = new DispatcherTimer();
        readonly DispatcherTimer tick = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
        readonly DispatcherTimer feedback = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(1500) };
        readonly List<(TextBlock label, DateTime expires)> countdowns = new List<(TextBlock, DateTime)>();
        List<Item> items = new List<Item>();
        bool loaded, locked;
        string problem = "", copied = "";

        public override UIElement Root => root;

        public VaultPage(PanelView panel, string domain, bool codes)
        {
            this.panel = panel;
            this.domain = domain;
            this.codes = codes;
            search = Ui.Styled(new TextBox(), "Search");
            search.TextChanged += (_, __) => typing.Start();
            foreach (var height in new[] { GridLength.Auto, GridLength.Auto, GridLength.Auto, new GridLength(1, GridUnitType.Star) })
                root.RowDefinitions.Add(new RowDefinition { Height = height });
            var header = Ui.PageHeader(codes ? "One-time codes" : "Passwords", () => panel.Back());
            search.Margin = new Thickness(0, 10, 0, 0);
            notice.Margin = new Thickness(0, 8, 0, 0);
            scroll.Margin = new Thickness(0, 8, -10, 0);
            var row = 0;
            foreach (var e in new UIElement[] { header, search, notice, scroll })
            {
                Grid.SetRow(e, row++);
                root.Children.Add(e);
            }
            typing.Tick += (_, __) => { typing.Stop(); Load(); };
            expiry.Tick += (_, __) => { expiry.Stop(); Load(); };
            tick.Tick += (_, __) => Countdown();
            feedback.Tick += (_, __) => { feedback.Stop(); copied = ""; Draw(); };
            root.Loaded += (_, __) =>
            {
                search.Focus();
                if (codes) tick.Start();
            };
            root.Unloaded += (_, __) =>
            {
                tick.Stop();
                expiry.Stop();
            };
            Load();
            Draw();
        }

        Item ItemOf(object record, DateTime at)
        {
            if (!(Json.Str(record, "id") is string id)) return null;
            if (!codes && Json.Str(record, "kind") != "login") return null;
            var first = Json.Str(record, codes ? "issuer" : "title") ?? "";
            var second = Json.Str(record, codes ? "account" : "username") ?? "";
            return new Item
            {
                Id = id,
                Title = first != "" ? first : second,
                Detail = first != "" ? second : "",
                Code = codes ? Json.Str(record, "code") ?? "" : "",
                Expires = codes && Json.Has(record, "secondsLeft") ? at.AddSeconds(Json.Num(record, "secondsLeft")) : (DateTime?)null,
            };
        }

        void Load()
        {
            var request = Json.Make(("action", codes ? "totp_list" : "passwords_list"));
            if (search.Text != "") request["filter"] = search.Text;
            panel.Tray.Ask(domain, request, (reply, error) =>
            {
                loaded = true;
                var code = Json.Str(reply, "code");
                var refused = Json.Get(reply, "ok") is bool ok && !ok;
                locked = refused && code == "locked";
                if (reply == null)
                {
                    problem = error ?? "tsync is not answering";
                    items = new List<Item>();
                }
                else if (refused)
                {
                    problem = code == "not_found" ? "This domain has no vault" : code == "locked" ? "" : Json.Str(reply, "error") ?? code ?? "";
                    items = new List<Item>();
                }
                else
                {
                    problem = "";
                    var at = DateTime.UtcNow;
                    items = Json.List(reply, "records").Select(r => ItemOf(r, at)).Where(i => i != null).ToList();
                }
                Schedule();
                Draw();
            });
        }

        // Codes are asked again when the first shown one runs out.
        void Schedule()
        {
            var next = items.Where(i => i.Expires != null).Select(i => i.Expires.Value).DefaultIfEmpty().Min();
            if (next == default) return;
            expiry.Interval = TimeSpan.FromMilliseconds(Math.Max((next - DateTime.UtcNow).TotalMilliseconds, 1000));
            expiry.Start();
        }

        void Copy(Item item, bool username)
        {
            if (username)
            {
                Program.CopyText(item.Detail);
                Acknowledge("user:" + item.Id);
                return;
            }
            var action = Json.Make((codes ? "copyCode" : "copyPassword", Json.Make(("domain", domain), ("id", item.Id))));
            panel.Tray.Run(action, failure =>
            {
                if (failure != "")
                {
                    problem = (codes ? "The code was not copied: " : "The password was not copied: ") + failure;
                    Draw();
                }
                else Acknowledge(item.Id);
            });
        }

        void Acknowledge(string key)
        {
            copied = key;
            feedback.Stop();
            feedback.Start();
            Draw();
        }

        static int SecondsLeft(DateTime expires) => Math.Max((int)Math.Ceiling((expires - DateTime.UtcNow).TotalSeconds), 0);

        void Countdown()
        {
            foreach (var (label, expires) in countdowns)
            {
                var left = SecondsLeft(expires);
                label.Text = left + " s";
                label.SetResourceReference(TextBlock.ForegroundProperty, left <= 5 ? "WarningBrush" : "SubtleBrush");
            }
        }

        void Draw()
        {
            var notices = new List<UIElement>();
            if (locked)
                notices.Add(Ui.InfoRow(Glyphs.Lock, "Locked", trailing: Ui.Button("Unlock…", Glyphs.Unlock,
                    () => panel.Action(Json.Make(("unlock", domain)), _ => Load()))));
            if (problem != "") notices.Add(Ui.InfoRow(Glyphs.Warning, problem, iconBrush: Theme.Brush("WarningBrush")));
            notice.Content = notices.Count == 0 ? null : Ui.Card(Ui.Stack(8, notices.ToArray()));

            countdowns.Clear();
            if (!loaded)
            {
                scroll.Content = Ui.Subtle("Asking…");
                return;
            }
            if (items.Count == 0)
            {
                scroll.Content = locked || problem != "" ? null : Empty();
                return;
            }
            var list = new StackPanel();
            foreach (var item in items) list.Children.Add(Row(item));
            var offset = scroll.VerticalOffset;
            scroll.Content = list;
            scroll.UpdateLayout();
            scroll.ScrollToVerticalOffset(offset);
            Countdown();
            Mouse.Synchronize();
        }

        UIElement Empty()
        {
            var words = Ui.Stack(8, Ui.Icon(codes ? Glyphs.QrCode : Glyphs.Key, 32, "SubtleBrush"),
                Ui.Text(search.Text != "" ? "Nothing matches" : codes ? "No codes" : "No passwords", 14, "SubtleBrush"));
            words.HorizontalAlignment = HorizontalAlignment.Center;
            words.Margin = new Thickness(0, 40, 0, 0);
            return words;
        }

        // ponytail: one control per record, without virtualizing; a vault of
        // many thousands of logins would want an ItemsControl.
        UIElement Row(Item item)
        {
            var done = copied == item.Id;
            var icon = done ? Ui.Icon(Glyphs.Check, 16, "PositiveBrush") : Ui.Icon(codes ? Glyphs.QrCode : Glyphs.Key, 16, "SubtleBrush");
            icon.Width = 20;
            var words = Ui.Stack(1, Ui.Text(item.Title), item.Detail == "" ? null : Ui.Subtle(item.Detail, false));
            words.VerticalAlignment = VerticalAlignment.Center;
            UIElement trailing = null;
            if (done) trailing = Ui.Text("Copied", 14, "PositiveBrush", FontWeights.SemiBold);
            else if (item.Code != "")
            {
                var code = Ui.Text(item.Code, 18, weight: FontWeights.SemiBold);
                code.FontFamily = new System.Windows.Media.FontFamily("Cascadia Mono, Consolas");
                trailing = code;
            }
            TextBlock left = null;
            if (!done && item.Expires is DateTime expires)
            {
                left = Ui.Subtle("", false);
                left.MinWidth = 30;
                left.TextAlignment = TextAlignment.Right;
                left.VerticalAlignment = VerticalAlignment.Center;
                countdowns.Add((left, expires));
            }
            Button user = null;
            if (!codes && item.Detail != "")
            {
                var shown = copied == "user:" + item.Id;
                user = Ui.Button(null, shown ? Glyphs.Check : Glyphs.Person, () => Copy(item, true), "Copy username", subtle: true);
                if (shown) user.SetResourceReference(Control.ForegroundProperty, "PositiveBrush");
            }
            var row = Ui.Row(1, 10, icon, words, trailing, left, user);
            var button = Ui.Styled(new Button { Content = row, HorizontalContentAlignment = HorizontalAlignment.Stretch }, "RowButton");
            button.Margin = new Thickness(0, 0, 0, 2);
            button.ToolTip = codes ? "Copy the code" : "Copy the password";
            button.Click += (_, e) =>
            {
                if (!(e.OriginalSource is Button b && b == user)) Copy(item, false);
            };
            return button;
        }
    }

    /// linux-panel §4.3: the settings in force; the replies only as Copy report.
    sealed class DetailsPage : Page
    {
        readonly Grid root = new Grid();
        readonly DispatcherTimer copied = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(1500) };
        readonly ContentControl body = new ContentControl();
        readonly PanelView panel;
        readonly string domain;
        readonly ActivityReport report;

        public override UIElement Root => root;

        public DetailsPage(PanelView panel, string domain, ActivityReport report)
        {
            this.panel = panel;
            this.domain = domain;
            this.report = report;
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            var header = Ui.PageHeader(domain, () => panel.Back());
            body.Margin = new Thickness(0, 12, 0, 0);
            Grid.SetRow(body, 1);
            root.Children.Add(header);
            root.Children.Add(body);
            copied.Tick += (_, __) => { copied.Stop(); Draw(); };
            Draw();
        }

        static UIElement Field(string label, string value)
        {
            var row = Ui.Row(1, 12, Ui.Text(label, 14, "SubtleBrush"), Ui.Text(value, wrap: true));
            row.ColumnDefinitions[0].SharedSizeGroup = "Label";
            return row;
        }

        void Draw()
        {
            var settings = Json.Obj(report?.Body, "settings");
            var extensions = Json.List(settings, "extensions").OfType<string>().ToList();
            var symlinks = Json.Str(settings, "symlinks");
            var fields = new List<UIElement>
            {
                Field("Versioning", Json.Bool(settings, "versioning") ? "On" : "Off"),
                Field("Read-only", Json.Bool(settings, "readOnly") ? "Yes" : "No"),
                symlinks == null ? null : Field("Symbolic links", char.ToUpper(symlinks[0]) + symlinks.Substring(1)),
                Json.Has(settings, "chunkSize") ? Field("Chunk size", Format.Bytes(Json.Num(settings, "chunkSize"))) : null,
                Field("Extensions", extensions.Count > 0 ? string.Join(", ", extensions) : "None"),
                report?.AnsweredAt is DateTime at ? Field("Asked", Format.Relative(at)) : null,
            };
            var button = Ui.Button(copied.IsEnabled ? "Copied" : "Copy report", copied.IsEnabled ? Glyphs.Check : Glyphs.Copy, () =>
            {
                Program.CopyText(Indented(report?.Raw ?? new Dictionary<string, object>(), 0));
                copied.Start();
                Draw();
            });
            button.HorizontalAlignment = HorizontalAlignment.Left;
            var content = Ui.Stack(18, Ui.Section("Settings in force", Glyphs.Settings, fields.Where(f => f != null).ToArray()), button);
            Grid.SetIsSharedSizeScope(content, true);
            body.Content = content;
        }

        // linux-panel §4.3: both replies as indented JSON.
        static string Indented(object value, int depth)
        {
            var pad = new string(' ', 2 * (depth + 1));
            var close = new string(' ', 2 * depth);
            switch (value)
            {
                case Dictionary<string, object> d when d.Count > 0:
                    return "{\n" + string.Join(",\n", d.Select(kv => pad + Json.Write(kv.Key) + ": " + Indented(kv.Value, depth + 1))) + "\n" + close + "}";
                case object[] a when a.Length > 0:
                    return "[\n" + string.Join(",\n", a.Select(v => pad + Indented(v, depth + 1))) + "\n" + close + "]";
                default:
                    return Json.Write(value);
            }
        }
    }
}
