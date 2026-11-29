using System;
using System.Windows;
using System.Windows.Media;
using Microsoft.Win32;

namespace Tsync.Panel
{
    /// windows-panel.md: the system's light or dark mode and accent, as the
    /// brushes Theme.xaml names.
    static class Theme
    {
        public static bool Dark { get; private set; }

        /// Windows 11 22H2 is the first build with the system backdrops.
        public static bool Backdrop => Environment.OSVersion.Version.Build >= 22621;

        static Color Argb(uint v) => Color.FromArgb((byte)(v >> 24), (byte)(v >> 16), (byte)(v >> 8), (byte)v);

        static bool AppsUseDark()
        {
            using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
            return key?.GetValue("AppsUseLightTheme") is int light && light == 0;
        }

        // The accent as the Start menu draws it, stored as ABGR.
        static Color? SystemAccent()
        {
            using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Explorer\Accent");
            if (!(key?.GetValue("AccentColorMenu") is int abgr)) return null;
            var v = unchecked((uint)abgr);
            return Color.FromRgb((byte)v, (byte)(v >> 8), (byte)(v >> 16));
        }

        static Color Lighten(Color c, double by) =>
            Color.FromRgb((byte)(c.R + (255 - c.R) * by), (byte)(c.G + (255 - c.G) * by), (byte)(c.B + (255 - c.B) * by));

        public static void Apply(ResourceDictionary r)
        {
            Dark = AppsUseDark();
            var accent = SystemAccent() is Color a ? (Dark ? Lighten(a, 0.45) : a) : Argb(Dark ? 0xFF60CDFF : 0xFF005FB8);
            void Set(string key, uint argb) => r[key] = Frozen(new SolidColorBrush(Argb(argb)));
            r["AccentBrush"] = Frozen(new SolidColorBrush(accent));
            if (Dark)
            {
                Set("WindowBrush", Backdrop ? 0x00000000 : 0xFF202020);
                Set("FlyoutBrush", 0xFF2C2C2C);
                Set("CardBrush", 0x0DFFFFFF);
                Set("StrokeBrush", 0x18FFFFFF);
                Set("TextBrush", 0xFFFFFFFF);
                Set("SubtleBrush", 0xC5FFFFFF);
                Set("ControlBrush", 0x0FFFFFFF);
                Set("ControlHoverBrush", 0x15FFFFFF);
                Set("ControlPressedBrush", 0x08FFFFFF);
                Set("TrackBrush", 0x8BFFFFFF);
                Set("OnAccentBrush", 0xFF000000);
                Set("PositiveBrush", 0xFF6CCB5F);
                Set("WarningBrush", 0xFFFCE100);
                Set("NegativeBrush", 0xFFFF99A4);
            }
            else
            {
                Set("WindowBrush", Backdrop ? 0x00000000 : 0xFFF3F3F3);
                Set("FlyoutBrush", 0xFFF9F9F9);
                Set("CardBrush", 0xB3FFFFFF);
                Set("StrokeBrush", 0x0F000000);
                Set("TextBrush", 0xE4000000);
                Set("SubtleBrush", 0x9E000000);
                Set("ControlBrush", 0xB3FFFFFF);
                Set("ControlHoverBrush", 0x80F9F9F9);
                Set("ControlPressedBrush", 0x4DF9F9F9);
                Set("TrackBrush", 0x72000000);
                Set("OnAccentBrush", 0xFFFFFFFF);
                Set("PositiveBrush", 0xFF0F7B0F);
                Set("WarningBrush", 0xFF9D5D00);
                Set("NegativeBrush", 0xFFC42B1C);
            }
        }

        /// The off-screen rendering of the page test has no backdrop behind it.
        public static void Opaque(ResourceDictionary r) =>
            r["WindowBrush"] = Frozen(new SolidColorBrush(Argb(Dark ? 0xFF202020 : 0xFFF3F3F3)));

        static Brush Frozen(Brush b)
        {
            b.Freeze();
            return b;
        }

        public static Brush Brush(string key) => (Brush)Application.Current.Resources[key];

        public static Brush Of(Tone tone) => Brush(tone switch
        {
            Tone.Positive => "PositiveBrush",
            Tone.Active => "AccentBrush",
            Tone.Warning => "WarningBrush",
            _ => "NegativeBrush",
        });
    }

    /// Segoe Fluent Icons code points, which Segoe MDL2 Assets shares.
    static class Glyphs
    {
        public const string
            Check = "\uE73E", Sync = "\uE895", Pause = "\uE769", Play = "\uE768",
            Error = "\uEA39", Warning = "\uE7BA", Offline = "\uE7BA", Lock = "\uE72E",
            Unlock = "\uE785", Folder = "\uE838", Share = "\uE72D", Upload = "\uE898",
            Download = "\uE896", Shield = "\uEA18", Key = "\uE8D7", QrCode = "\uED14",
            Laptop = "\uE7F8", Disk = "\uEDA2", Pin = "\uE718", Memory = "\uE9D9",
            Retry = "\uE72C", Archive = "\uE7B8", Server = "\uE839", Disconnect = "\uE7BA",
            Info = "\uE946", Back = "\uE72B", Copy = "\uE8C8", Person = "\uE77B",
            Chevron = "\uE76C", Quit = "\uE7E8", Settings = "\uE713", Transfers = "\uE8AB",
            Problems = "\uE7BA";
    }
}
