using System;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;

namespace Tsync.Panel
{
    /// The few shapes every page is made of, after the Windows 11 Settings
    /// cards. Colours are resource references, so a mode change repaints them.
    static class Ui
    {
        public static TextBlock Text(string text, double size = 14, string brush = "TextBrush",
            FontWeight? weight = null, bool wrap = false)
        {
            var t = new TextBlock { Text = text ?? "", FontSize = size, FontWeight = weight ?? FontWeights.Normal };
            // The text colour is inherited, so that a button's state can change it.
            if (brush != "TextBrush") t.SetResourceReference(TextBlock.ForegroundProperty, brush);
            if (wrap)
            {
                t.TextWrapping = TextWrapping.Wrap;
                t.TextTrimming = TextTrimming.None;
            }
            return t;
        }

        public static TextBlock Subtle(string text, bool wrap = true) => Text(text, 12, "SubtleBrush", wrap: wrap);

        public static TextBlock Icon(string glyph, double size = 16, string brush = "TextBrush")
        {
            var t = Text(glyph, size, brush);
            t.SetResourceReference(TextBlock.FontFamilyProperty, "IconFont");
            t.VerticalAlignment = VerticalAlignment.Center;
            t.TextTrimming = TextTrimming.None;
            return t;
        }

        public static TextBlock Icon(string glyph, Brush brush, double size = 16)
        {
            var t = Icon(glyph, size);
            t.Foreground = brush;
            return t;
        }

        /// Children one under the other, [spacing] apart.
        public static StackPanel Stack(double spacing, params UIElement[] children)
        {
            var s = new StackPanel();
            foreach (var c in children)
            {
                if (c == null) continue;
                if (s.Children.Count > 0 && c is FrameworkElement f)
                    f.Margin = new Thickness(f.Margin.Left, f.Margin.Top + spacing, f.Margin.Right, f.Margin.Bottom);
                s.Children.Add(c);
            }
            return s;
        }

        /// Children side by side; the one at [fill] takes the room left.
        public static Grid Row(int fill, double spacing, params UIElement[] children)
        {
            var g = new Grid();
            var column = 0;
            foreach (var c in children)
            {
                if (c == null) continue;
                g.ColumnDefinitions.Add(new ColumnDefinition
                { Width = column == fill ? new GridLength(1, GridUnitType.Star) : GridLength.Auto });
                if (column > 0 && c is FrameworkElement f) f.Margin = new Thickness(spacing, f.Margin.Top, f.Margin.Right, f.Margin.Bottom);
                Grid.SetColumn(c, column++);
                g.Children.Add(c);
            }
            return g;
        }

        public static Border Card(UIElement content)
        {
            var b = new Border { CornerRadius = new CornerRadius(6), BorderThickness = new Thickness(1), Padding = new Thickness(12, 10, 12, 10), Child = content };
            b.SetResourceReference(Border.BackgroundProperty, "CardBrush");
            b.SetResourceReference(Border.BorderBrushProperty, "StrokeBrush");
            return b;
        }

        /// A titled card; no title draws the card alone.
        public static UIElement Section(string title, string glyph, params UIElement[] rows)
        {
            var card = Card(Stack(10, rows));
            if (title == null) return card;
            var header = Row(1, 8, Icon(glyph, 14, "SubtleBrush"), Text(title, 14, weight: FontWeights.SemiBold));
            header.Margin = new Thickness(2, 0, 0, 6);
            return Stack(0, header, card);
        }

        public static T Styled<T>(T control, string style) where T : FrameworkElement
        {
            control.SetResourceReference(FrameworkElement.StyleProperty, style);
            return control;
        }

        static UIElement Label(string text, string glyph, double size = 14)
        {
            if (glyph == null) return Text(text, size);
            if (string.IsNullOrEmpty(text)) return Icon(glyph, 16);
            return Row(1, 8, Icon(glyph, 14), Text(text, size));
        }

        public static Button Button(string text, string glyph, Action onClick, string tooltip = null, bool subtle = false)
        {
            var b = Styled(new Button { Content = Label(text, glyph) }, subtle ? "SubtleButton" : "PanelButton");
            b.Click += (_, __) => onClick();
            if (tooltip != null) b.ToolTip = tooltip;
            return b;
        }

        /// A row: icon, text, a detail under it, then [trailing]; clickable
        /// with a chevron when [onClick] is given and [chevron].
        public static UIElement InfoRow(string glyph, string text, string detail = null, Brush iconBrush = null,
            Action onClick = null, bool chevron = true, UIElement trailing = null, bool small = false)
        {
            var icon = iconBrush != null ? Icon(glyph, iconBrush, small ? 14 : 16) : Icon(glyph, small ? 14 : 16, "SubtleBrush");
            icon.Width = 20;
            icon.TextAlignment = TextAlignment.Center;
            var words = Stack(1, Text(text, small ? 12 : 14, wrap: !small), string.IsNullOrEmpty(detail) ? null : Subtle(detail));
            words.VerticalAlignment = VerticalAlignment.Center;
            var row = Row(1, 10, icon, words, trailing,
                onClick != null && chevron ? Icon(Glyphs.Chevron, 10, "SubtleBrush") : null);
            if (onClick == null) return row;
            var button = Styled(new Button { Content = row, HorizontalContentAlignment = HorizontalAlignment.Stretch }, "RowButton");
            button.Click += (_, __) => onClick();
            return button;
        }

        public static ProgressBar Bar(double value, double total) =>
            new ProgressBar { Minimum = 0, Maximum = Math.Max(total, 1), Value = Math.Min(Math.Max(value, 0), Math.Max(total, 1)) };

        /// activity.md §2.5: a gauge with its words above it.
        public static UIElement Meter(string label, string glyph, string value, double used, double total)
        {
            var words = Row(1, 8, Icon(glyph, 14, "SubtleBrush"), Text(label), Subtle(value, false));
            return total > 0 ? Stack(6, words, Bar(used, total)) : (UIElement)words;
        }

        public static UIElement Badge(DomainState state)
        {
            var tone = Theme.Of(state.Tone);
            var fill = tone is SolidColorBrush s ? new SolidColorBrush(Color.FromArgb(0x26, s.Color.R, s.Color.G, s.Color.B)) : null;
            var words = Text(state.Badge, 13, weight: FontWeights.SemiBold);
            words.Foreground = tone;
            return new Border
            {
                CornerRadius = new CornerRadius(12),
                Background = fill,
                Padding = new Thickness(10, 3, 12, 4),
                HorizontalAlignment = HorizontalAlignment.Left,
                VerticalAlignment = VerticalAlignment.Center,
                Child = Row(1, 6, Icon(state.Glyph, tone, 12), words),
            };
        }

        public static Border Separator()
        {
            var b = new Border { Height = 1 };
            b.SetResourceReference(Border.BackgroundProperty, "StrokeBrush");
            return b;
        }

        /// A page's title with Back (linux-panel §4: every pushed page has it).
        public static UIElement PageHeader(string title, Action back) =>
            Row(1, 4, Button(null, Glyphs.Back, back, "Back", subtle: true), Text(title, 20, weight: FontWeights.SemiBold));

        public static ToggleButton Segment(string text, bool on, Action pick)
        {
            var t = Styled(new ToggleButton { Content = Text(text, 13), IsChecked = on }, "Segment");
            t.Click += (_, __) => pick();
            return t;
        }
    }
}
