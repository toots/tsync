using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using Microsoft.Win32;

namespace Tsync.Panel
{
    abstract class Page
    {
        public abstract UIElement Root { get; }

        /// The tray's state or the shown domain's report changed.
        public virtual void Update() { }
    }

    /// The popup's content (linux-panel §4): the first page and the pages
    /// pushed over it, and the requests of linux-panel §3 that feed them.
    sealed class PanelView : Border
    {
        public readonly TrayLink Tray;
        public object TrayState;
        public string TrayProblem;
        public readonly Dictionary<string, ActivityReport> Reports = new Dictionary<string, ActivityReport>();
        readonly Stack<Page> pages = new Stack<Page>();
        readonly Border host = new Border();
        bool asking;

        /// A page asked the window to close (Open folder, a transfer's reveal).
        public event Action Dismiss;

        public PanelView(TrayLink tray)
        {
            Tray = tray;
            SetResourceReference(BackgroundProperty, "WindowBrush");
            SetResourceReference(TextElement.ForegroundProperty, "TextBrush");
            SetResourceReference(TextElement.FontFamilyProperty, "TextFont");
            Padding = new Thickness(16, 14, 16, 12);
            Child = host;
            Push(new OverviewPage(this));
        }

        public List<string> Domains => Json.List(TrayState, "domains").OfType<string>().ToList();
        public object Menu => Json.Obj(TrayState, "menu");

        const string settingsKey = @"Software\tsync\Panel";

        static string Picked
        {
            get
            {
                using var key = Registry.CurrentUser.OpenSubKey(settingsKey);
                return key?.GetValue("Picked") as string;
            }
            set
            {
                using var key = Registry.CurrentUser.CreateSubKey(settingsKey);
                key?.SetValue("Picked", value);
            }
        }

        public string Shown
        {
            get
            {
                var domains = Domains;
                var picked = Picked;
                return picked != null && domains.Contains(picked) ? picked : domains.FirstOrDefault() ?? "";
            }
        }

        public void Pick(string domain)
        {
            Picked = domain;
            Changed();
            AskReport();
        }

        public void Push(Page page)
        {
            pages.Push(page);
            host.Child = page.Root;
        }

        /// False on the first page, which has nowhere to go back to.
        public bool Back()
        {
            if (pages.Count <= 1) return false;
            pages.Pop();
            host.Child = pages.Peek().Root;
            pages.Peek().Update();
            return true;
        }

        public void Reset()
        {
            while (Back()) { }
        }

        public void Close() => Dismiss?.Invoke();

        public void Action(object action, Action<string> done = null) =>
            Tray.Run(action, outcome =>
            {
                done?.Invoke(outcome);
                Refresh();
            });

        /// activity.md §1: the tray's state, then both replies of the shown
        /// domain, at the same time.
        public void Refresh() =>
            Tray.State((reply, error) =>
            {
                TrayProblem = error;
                if (error == null) TrayState = reply;
                Changed();
                AskReport();
            });

        void AskReport()
        {
            var domain = Shown;
            if (domain == "" || asking) return;
            asking = true;
            object status = null, stats = null;
            var left = 2;
            void Settle()
            {
                if (--left > 0) return;
                asking = false;
                Reports.TryGetValue(domain, out var previous);
                Reports[domain] = ActivityReport.Make(domain, status, stats, previous, DateTime.UtcNow);
                Changed();
            }
            Tray.Ask(domain, Json.Make(("action", "status")), (r, _) => { status = r; Settle(); });
            Tray.Ask(domain, Json.Make(("action", "stats"), ("arg", "frontend")), (r, _) => { stats = r; Settle(); });
        }

        void Changed() => pages.Peek().Update();

        public void OpenPage(string name)
        {
            Reports.TryGetValue(Shown, out var report);
            Push(name == "details" ? (Page)new DetailsPage(this, Shown, report) : new VaultPage(this, Shown, name == "codes"));
        }
    }
}
