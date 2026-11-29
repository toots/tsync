using System;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Shell;

namespace Tsync.Panel
{
    /// windows-panel §2: a flyout over the notification area, toggled by the
    /// tray and closed when it loses focus.
    sealed class PanelWindow : Window
    {
        public const double PanelWidth = 380, PanelHeight = 600;
        const double margin = 12;
        static readonly TimeSpan reveal = TimeSpan.FromMilliseconds(150);
        static readonly TimeSpan toggleGuard = TimeSpan.FromMilliseconds(300);

        readonly PanelView panel;
        readonly DispatcherTimerPoll poll;
        DateTime hiddenAt = DateTime.MinValue;
        readonly TranslateTransform slide = new TranslateTransform();

        public PanelWindow(PanelView panel)
        {
            this.panel = panel;
            Width = PanelWidth;
            Height = PanelHeight;
            WindowStyle = WindowStyle.None;
            ResizeMode = ResizeMode.NoResize;
            ShowInTaskbar = false;
            Topmost = true;
            Title = "tsync";
            Background = Brushes.Transparent;
            WindowChrome.SetWindowChrome(this, new WindowChrome
            {
                CaptionHeight = 0,
                GlassFrameThickness = new Thickness(-1),
                ResizeBorderThickness = new Thickness(0),
                UseAeroCaptionButtons = false,
            });
            panel.RenderTransform = slide;
            Content = panel;
            poll = new DispatcherTimerPoll(panel.Refresh);
            panel.Dismiss += Close_;
            Deactivated += (_, __) => Close_();
            KeyDown += (_, e) =>
            {
                if (e.Key == Key.Escape && !panel.Back()) Close_();
            };
            SourceInitialized += (_, __) => Decorate();
        }

        public void Toggle()
        {
            if (IsVisible) Close_();
            else if (DateTime.UtcNow - hiddenAt >= toggleGuard) Open();
        }

        void Close_()
        {
            if (!IsVisible) return;
            hiddenAt = DateTime.UtcNow;
            poll.Stop();
            Hide();
            panel.Reset();
        }

        void Open()
        {
            var bottom = Place();
            Show();
            Activate();
            SetForegroundWindow(new WindowInteropHelper(this).Handle);
            panel.Opacity = 0;
            slide.Y = bottom ? margin : -margin;
            var ease = new CubicEase { EasingMode = EasingMode.EaseOut };
            panel.BeginAnimation(OpacityProperty, new DoubleAnimation(1, reveal) { EasingFunction = ease });
            slide.BeginAnimation(TranslateTransform.YProperty, new DoubleAnimation(0, reveal) { EasingFunction = ease });
            poll.Start();
        }

        // §2.1: the pointer's monitor, centred on it, at the work area's edge
        // nearest it vertically. True when that edge is the bottom.
        bool Place()
        {
            GetCursorPos(out var at);
            var monitor = MonitorFromPoint(at, 2);
            var info = new MonitorInfo { Size = Marshal.SizeOf<MonitorInfo>() };
            GetMonitorInfo(monitor, ref info);
            var helper = new WindowInteropHelper(this);
            helper.EnsureHandle();
            var scale = GetDpiForWindow(helper.Handle) / 96.0;
            if (scale <= 0) scale = 1;
            double left = info.Work.Left / scale, top = info.Work.Top / scale, right = info.Work.Right / scale, down = info.Work.Bottom / scale;
            var bottom = at.Y > (info.Monitor.Top + info.Monitor.Bottom) / 2;
            Left = Math.Min(Math.Max(at.X / scale - PanelWidth / 2, left + margin), right - PanelWidth - margin);
            Top = bottom ? down - PanelHeight - margin : top + margin;
            return bottom;
        }

        // windows-panel.md: rounded corners, the system backdrop, the system's
        // mode, and no Alt+Tab entry.
        void Decorate()
        {
            var hwnd = new WindowInteropHelper(this).Handle;
            var round = 2;
            DwmSetWindowAttribute(hwnd, 33, ref round, sizeof(int));
            var dark = Theme.Dark ? 1 : 0;
            DwmSetWindowAttribute(hwnd, 20, ref dark, sizeof(int));
            if (Theme.Backdrop)
            {
                HwndSource.FromHwnd(hwnd).CompositionTarget.BackgroundColor = Colors.Transparent;
                var acrylic = 3;
                DwmSetWindowAttribute(hwnd, 38, ref acrylic, sizeof(int));
            }
            var style = GetWindowLong(hwnd, -20);
            SetWindowLong(hwnd, -20, style | 0x80);
        }

        [StructLayout(LayoutKind.Sequential)]
        struct Point { public int X, Y; }

        [StructLayout(LayoutKind.Sequential)]
        struct Rect { public int Left, Top, Right, Bottom; }

        [StructLayout(LayoutKind.Sequential)]
        struct MonitorInfo
        {
            public int Size;
            public Rect Monitor, Work;
            public int Flags;
        }

        [DllImport("user32.dll")] static extern bool GetCursorPos(out Point point);
        [DllImport("user32.dll")] static extern IntPtr MonitorFromPoint(Point point, int flags);
        [DllImport("user32.dll")] static extern bool GetMonitorInfo(IntPtr monitor, ref MonitorInfo info);
        [DllImport("user32.dll")] static extern uint GetDpiForWindow(IntPtr hwnd);
        [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr hwnd);
        [DllImport("user32.dll")] static extern int GetWindowLong(IntPtr hwnd, int index);
        [DllImport("user32.dll")] static extern int SetWindowLong(IntPtr hwnd, int index, int value);
        [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);
    }

    /// activity.md §5: every status_poll while shown, and not at all otherwise.
    sealed class DispatcherTimerPoll
    {
        readonly System.Windows.Threading.DispatcherTimer timer =
            new System.Windows.Threading.DispatcherTimer { Interval = TimeSpan.FromSeconds(2) };
        readonly Action refresh;

        public DispatcherTimerPoll(Action refresh)
        {
            this.refresh = refresh;
            timer.Tick += (_, __) => refresh();
        }

        public void Start()
        {
            refresh();
            timer.Start();
        }

        public void Stop() => timer.Stop();
    }
}
