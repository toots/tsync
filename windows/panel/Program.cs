using System;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;

namespace Tsync.Panel
{
    /// tsync-panel (windows-panel.md): started by the tray with the pipe on
    /// its standard input and output, or with --grab by the page test.
    static class Program
    {
        [STAThread]
        static int Main(string[] args)
        {
            var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
            app.Resources.MergedDictionaries.Add(new ResourceDictionary
            { Source = new Uri("/tsync-panel;component/Theme.xaml", UriKind.Relative) });
            Theme.Apply(app.Resources);
            var tray = new TrayLink(app.Dispatcher);
            var panel = new PanelView(tray);
            var grab = Argument(args, "--grab");
            var exit = 0;
            if (grab != null)
            {
                app.DispatcherUnhandledException += (_, e) =>
                {
                    Console.Error.WriteLine("tsync-panel: " + e.Exception);
                    exit = 1;
                    e.Handled = true;
                    app.Shutdown();
                };
                Grab(app, panel, grab, Argument(args, "--page"));
            }
            else
            {
                var window = new PanelWindow(panel);
                tray.Toggled += window.Toggle;
                tray.Gone += app.Shutdown;
                SystemEvents();
            }
            app.Run();
            return exit;
        }

        static string Argument(string[] args, string name)
        {
            var at = Array.IndexOf(args, name);
            return at >= 0 && at + 1 < args.Length ? args[at + 1] : null;
        }

        // A mode or accent change repaints the open window.
        static void SystemEvents() =>
            Microsoft.Win32.SystemEvents.UserPreferenceChanged += (_, __) => Theme.Apply(Application.Current.Resources);

        /// Text on the clipboard that is no secret: a username, a report.
        public static void CopyText(string text)
        {
            try { Clipboard.SetText(text ?? ""); }
            catch (ExternalException) { }
        }

        // windows-panel §5: the page off screen, as PNG and as the text it shows.
        // ponytail: the double of the tray answers at once, so a fixed settle
        // time stands for "every reply has arrived".
        static void Grab(Application app, PanelView panel, string file, string page)
        {
            Theme.Opaque(app.Resources);
            panel.Width = PanelWindow.PanelWidth;
            panel.Height = PanelWindow.PanelHeight;
            panel.Refresh();
            var step = 0;
            var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(1000) };
            timer.Tick += (_, __) =>
            {
                step++;
                if (step == 1 && page != null) panel.OpenPage(page);
                if (step < 2) return;
                timer.Stop();
                Render(panel, file);
                app.Shutdown();
            };
            timer.Start();
        }

        static void Render(FrameworkElement view, string file)
        {
            var size = new Size(PanelWindow.PanelWidth, PanelWindow.PanelHeight);
            view.Measure(size);
            view.Arrange(new Rect(size));
            view.UpdateLayout();
            var bitmap = new RenderTargetBitmap((int)size.Width * 2, (int)size.Height * 2, 192, 192, PixelFormats.Pbgra32);
            bitmap.Render(view);
            var png = new PngBitmapEncoder();
            png.Frames.Add(BitmapFrame.Create(bitmap));
            using (var stream = File.Create(file)) png.Save(stream);
            File.WriteAllLines(file + ".txt", Texts(view));
        }

        static System.Collections.Generic.IEnumerable<string> Texts(DependencyObject node)
        {
            if (node is System.Windows.Controls.TextBlock t && !string.IsNullOrWhiteSpace(t.Text) && t.Text.All(c => c < '\uE000' || c > '\uF8FF'))
                yield return t.Text;
            var children = VisualTreeHelper.GetChildrenCount(node);
            for (var i = 0; i < children; i++)
                foreach (var text in Texts(VisualTreeHelper.GetChild(node, i)))
                    yield return text;
        }
    }
}
