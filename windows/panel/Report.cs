using System;
using System.Collections.Generic;
using System.Linq;

namespace Tsync.Panel
{
    /// activity.md §1: one domain's [status] and [stats] replies, parsed and
    /// held still between answers.
    sealed class ActivityReport
    {
        public Dictionary<string, object> Status;
        public Dictionary<string, object> Body;
        public object Process;
        public object Raw;
        public string Failure;
        public DateTime? AnsweredAt;

        public bool Answered => Status != null && Body != null;

        static readonly TimeSpan staleAfter = TimeSpan.FromSeconds(10);
        const double smoothing = 0.3;

        static string Failed(object reply) =>
            reply == null ? "no answer"
            : Json.Get(reply, "ok") is bool ok && !ok ? (Json.Str(reply, "error") ?? Json.Str(reply, "code") ?? "no answer")
            : null;

        // A failure shows only once the last answer is [staleAfter] old.
        static ActivityReport OrStill(ActivityReport report, ActivityReport previous, DateTime now) =>
            previous?.Status != null && previous.AnsweredAt is DateTime at && now - at < staleAfter ? previous : report;

        public static ActivityReport Make(string domain, object status, object stats, ActivityReport previous, DateTime now)
        {
            var problem = Failed(status) ?? Failed(stats);
            if (problem != null)
                return OrStill(new ActivityReport { Failure = problem, AnsweredAt = previous?.AnsweredAt }, previous, now);
            var body = Json.List(stats, "domains").OfType<Dictionary<string, object>>()
                .FirstOrDefault(d => Json.Str(d, "name") == domain);
            if (body == null || Json.Bool(body, "unanswered"))
                return OrStill(new ActivityReport { Failure = "no process reported it", AnsweredAt = previous?.AnsweredAt }, previous, now);
            var report = new ActivityReport
            {
                Status = status as Dictionary<string, object>,
                Body = body,
                Process = Json.Get(stats, "self"),
                Raw = Json.Make(("status", status), ("stats", stats)),
                AnsweredAt = now,
            };
            if (previous?.Status != null) Smooth(report, previous);
            return report;
        }

        static double? Average(object next, object old)
        {
            double? n = next is IConvertible c ? Convert.ToDouble(c) : (double?)null;
            double? o = old is IConvertible d ? Convert.ToDouble(d) : (double?)null;
            return n is double x && o is double y ? y + smoothing * (x - y) : n;
        }

        static string Key(object t) => Json.Str(t, "rel") ?? Json.Str(t, "name") ?? "";

        static void Smooth(ActivityReport report, ActivityReport previous)
        {
            foreach (var list in new[] { "uploading", "downloading" })
                foreach (var t in Json.List(report.Status, list).OfType<Dictionary<string, object>>())
                {
                    var old = Json.List(previous.Status, list).FirstOrDefault(o => Key(o) == Key(t));
                    if (old != null && Average(Json.Get(t, "rate"), Json.Get(old, "rate")) is double r) t["rate"] = r;
                }
            foreach (var store in Json.List(report.Body, "backends").OfType<Dictionary<string, object>>())
            {
                var old = Json.List(previous.Body, "backends").FirstOrDefault(o => Json.Str(o, "name") == Json.Str(store, "name"));
                if (old == null) continue;
                if (Json.Obj(store, "reach") is Dictionary<string, object> reach && Json.Obj(old, "reach") is Dictionary<string, object> was
                    && Average(Json.Get(reach, "latencyMs"), Json.Get(was, "latencyMs")) is double l)
                    reach["latencyMs"] = l;
                if (Json.Obj(store, "copies") is Dictionary<string, object> copies && Json.Obj(old, "copies") is Dictionary<string, object> before
                    && Average(Json.Get(copies, "jobsPerSec"), Json.Get(before, "jobsPerSec")) is double j)
                    copies["jobsPerSec"] = j;
            }
        }
    }

    enum Tone { Positive, Active, Warning, Failure }

    sealed class DomainState
    {
        public string Badge, Sentence, Glyph;
        public Tone Tone;

        // activity.md §2.1: the first state that holds.
        public static DomainState Of(object status, object body)
        {
            var uploads = (int)Json.Num(status, "pendingUploads");
            var downloads = (int)Json.Num(status, "pendingDownloads");
            var sync = Json.Obj(body, "sync");
            if (Json.Bool(status, "paused"))
                return new DomainState { Badge = "Paused", Sentence = "Changes stay on this device until you resume.", Tone = Tone.Warning, Glyph = Glyphs.Pause };
            var failing = Json.Str(status, "failing") ?? Json.Str(sync, "failing");
            if (!string.IsNullOrEmpty(failing))
                return new DomainState { Badge = "Not syncing", Sentence = failing + ". Retried until it works.", Tone = Tone.Failure, Glyph = Glyphs.Error };
            if (Json.Obj(sync, "cannotFollow") is Dictionary<string, object> stuck)
                return new DomainState
                {
                    Badge = "Not syncing",
                    Sentence = $"Can't follow change {Json.Num(stuck, "entry")}: {Json.Str(stuck, "reason")}. Retried until it works.",
                    Tone = Tone.Failure,
                    Glyph = Glyphs.Error,
                };
            if (Json.Bool(body, "mainOffline"))
                return new DomainState { Badge = "Store offline", Sentence = "Opening files and uploading wait for the main store.", Tone = Tone.Warning, Glyph = Glyphs.Offline };
            if (Json.Bool(status, "readOnly"))
                return new DomainState { Badge = "Read-only", Sentence = "This domain can't be changed from this device.", Tone = Tone.Warning, Glyph = Glyphs.Lock };
            if (uploads + downloads + Json.Num(sync, "pending") > 0)
            {
                var parts = new List<string>();
                if (uploads > 0) parts.Add(uploads + " to upload");
                if (downloads > 0) parts.Add(downloads + " to download");
                return new DomainState { Badge = "Syncing", Sentence = string.Join(", ", parts), Tone = Tone.Active, Glyph = Glyphs.Sync };
            }
            return new DomainState { Badge = "Up to date", Sentence = "", Tone = Tone.Positive, Glyph = Glyphs.Check };
        }
    }

    static class Stores
    {
        public static bool Down(object s) => Json.Str(Json.Obj(s, "health"), "state") == "down";
        public static bool Unreachable(object s) => Json.Get(Json.Obj(s, "reach"), "reachable") is bool r && !r;

        public static int Damaged(object s) =>
            Json.Bool(Json.Obj(s, "corrupted"), "checked") ? (int)Json.Num(Json.Obj(s, "corrupted"), "chunks") : 0;

        public static bool Problem(object s) => Down(s) || Unreachable(s) || Damaged(s) > 0;

        public static string Connection(object s)
        {
            var health = Json.Obj(s, "health");
            var reach = Json.Obj(s, "reach");
            if (Down(s))
                return $"Paused after {Json.Num(health, "failures")} failures, for {Format.Duration(Json.Num(health, "heldForSeconds"))}: {Json.Str(health, "reason")}";
            if (Unreachable(s)) return "Unreachable: " + Json.Str(reach, "error");
            var latency = Json.Num(reach, "latencyMs");
            return latency >= 1 ? $"Connected, {Math.Round(latency)} ms" : "Connected";
        }
    }

    static class Activity
    {
        // activity.md §3: the process's warnings and errors, newest first, once each.
        public static List<object> Warnings(ActivityReport report)
        {
            var seen = new HashSet<string>();
            return Json.List(report?.Process, "recentErrors")
                .Where(l => Json.Str(l, "level") == "warn" || Json.Str(l, "level") == "err")
                .Where(l => seen.Add(Json.Num(l, "t") + " " + Json.Str(l, "message")))
                .OrderByDescending(l => Json.Num(l, "t"))
                .ToList();
        }

        // menu-model §4: the tooltip is "tsync — <summary>".
        public static string Summary(string tooltip)
        {
            tooltip ??= "";
            var at = tooltip.IndexOf(" — ", StringComparison.Ordinal);
            return at >= 0 ? tooltip.Substring(at + 3) : tooltip;
        }

        // menu-model §5: the switch row is checked while everything is paused.
        public static bool AllPaused(object menu) =>
            Json.List(menu, "entries").Any(e => Json.Get(e, "checked") is bool c && c && Json.Has(Json.Obj(e, "action"), "setPaused"));
    }

    static class Format
    {
        static readonly string[] units = { "KiB", "MiB", "GiB", "TiB", "PiB" };

        // menu-model §3: 1024-based, one decimal.
        public static string Bytes(double n)
        {
            if (n < 1024) return $"{Math.Max(0, Math.Round(n))} bytes";
            var unit = -1;
            while (n >= 1024 && unit < units.Length - 1)
            {
                n /= 1024;
                unit++;
            }
            return $"{n:0.0} {units[unit]}";
        }

        public static string Count(double n, string noun) => $"{n} {noun}{(n == 1 ? "" : "s")}";

        public static string Rate(double bytesPerSecond) => Bytes(bytesPerSecond) + "/s";

        public static string Duration(double seconds)
        {
            var s = (long)Math.Max(0, Math.Round(seconds));
            if (s < 60) return $"{s} s";
            var m = s / 60;
            if (m < 60) return $"{m} min" + (s % 60 != 0 ? $" {s % 60} s" : "");
            var h = m / 60;
            if (h < 24) return $"{h} h" + (m % 60 != 0 ? $" {m % 60} min" : "");
            return $"{h / 24} d" + (h % 24 != 0 ? $" {h % 24} h" : "");
        }

        public static string Relative(DateTime when)
        {
            var s = (long)Math.Round((DateTime.UtcNow - when).TotalSeconds);
            if (s < 10) return "just now";
            if (s < 60) return $"{s} s ago";
            if (s < 3600) return $"{s / 60} min ago";
            if (s < 86400) return $"{s / 3600} h ago";
            return $"{s / 86400} d ago";
        }

        public static DateTime FromUnix(double seconds) => DateTimeOffset.FromUnixTimeMilliseconds((long)(seconds * 1000)).UtcDateTime;
    }
}
