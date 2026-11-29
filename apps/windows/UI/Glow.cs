using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Effects;
using System.Windows.Shapes;

namespace QuickSnap;

/// The multicolor "AI is working" palette and the turning gradients made from it.
static class GlowPalette
{
    public static readonly Color[] Colors =
    [
        Color.FromRgb(189, 130, 242), // violet
        Color.FromRgb(245, 186, 235), // pink
        Color.FromRgb(140, 158, 255), // blue
        Color.FromRgb(255, 102, 120), // coral
        Color.FromRgb(255, 186, 112), // orange
        Color.FromRgb(199, 135, 255), // purple
        Color.FromRgb(189, 130, 242),
    ];

    /// Without a real GPU (virtual machines, remote sessions) everything is drawn on the CPU, where
    /// blurred, constantly moving light is expensive enough to slow down the edit it decorates.
    /// The effects are then kept plain and slow-ticking. A software "GPU" doesn't announce itself,
    /// so besides WPF's own verdict this is switched on when the full glow turns out to draw slowly
    /// (see `IntelligenceGlow`), and stays on.
    public static bool Light { get; private set; } = RenderCapability.Tier >> 16 == 0;
    /// Raised when `Light` turns on, so effects already running can restart in their plain form.
    public static event Action? BecameLight;

    public static void UseLight()
    {
        if (Light) return;
        Light = true;
        BecameLight?.Invoke();
    }

    public static void Pace(Timeline animation)
    {
        if (Light) Timeline.SetDesiredFrameRate(animation, 10);
    }

    /// A gradient through all the colors. With a `speed` (degrees a second, negative for
    /// anticlockwise) it keeps turning around its center.
    public static LinearGradientBrush Brush(double speed = 0)
    {
        var brush = new LinearGradientBrush { StartPoint = new Point(0, 0), EndPoint = new Point(1, 1) };
        for (var i = 0; i < Colors.Length; i++) brush.GradientStops.Add(new GradientStop(Colors[i], i / (Colors.Length - 1.0)));
        if (speed != 0)
        {
            var turn = new RotateTransform(0, 0.5, 0.5);
            brush.RelativeTransform = turn;
            var spin = new DoubleAnimation
            {
                From = 0, To = speed > 0 ? 360 : -360,
                Duration = TimeSpan.FromSeconds(360 / Math.Abs(speed)), RepeatBehavior = RepeatBehavior.Forever,
            };
            Pace(spin);
            turn.BeginAnimation(RotateTransform.AngleProperty, spin);
        }
        return brush;
    }
}

/// Soft, slowly turning multicolor light along the edges, shown while an AI edit runs.
sealed class IntelligenceGlow : Grid
{
    public double CornerRadius { get; set; } = 12;

    public IntelligenceGlow()
    {
        IsHitTestVisible = false;
        SizeChanged += (_, _) => Clip = new RectangleGeometry(new Rect(RenderSize), CornerRadius, CornerRadius);
        // Built only while shown, so nothing animates behind a hidden glow.
        IsVisibleChanged += (_, _) =>
        {
            Children.Clear();
            CompositionTarget.Rendering -= Measure;
            if (IsVisible) Build();
        };
    }

    private DateTime measuringSince;
    private int frames;

    /// Counts the frames of the first moments of the full glow; too few means it's being drawn in software.
    private void Measure(object? sender, EventArgs e)
    {
        frames++;
        var elapsed = (DateTime.UtcNow - measuringSince).TotalSeconds;
        if (elapsed < 0.6) return;
        CompositionTarget.Rendering -= Measure;
        if (frames / elapsed >= 30 || !IsVisible) return;
        GlowPalette.UseLight();
        Children.Clear();
        Build();
    }

    private void Build()
    {
        CompositionTarget.Rendering -= Measure;
        if (!GlowPalette.Light)
        {
            measuringSince = DateTime.UtcNow;
            frames = 0;
            CompositionTarget.Rendering += Measure;
        }
        var radius = new CornerRadius(CornerRadius);
        Children.Add(new Border { CornerRadius = radius, Background = new SolidColorBrush(Color.FromArgb(31, 0, 0, 0)) });
        if (GlowPalette.Light)
        {
            // No blurred layers: a soft wide band and a crisp edge.
            Children.Add(new Border { CornerRadius = radius, BorderThickness = new Thickness(8), BorderBrush = GlowPalette.Brush(70), Opacity = 0.45 });
            Children.Add(new Border { CornerRadius = radius, BorderThickness = new Thickness(2), BorderBrush = GlowPalette.Brush(70) });
            return;
        }
        // Layers breathe out of phase, like an edge light.
        Children.Add(Layer(radius, 40, 26, 34, 0.55, 0.8, 0));
        Children.Add(Layer(radius, -55, 12, 14, 0.6, 0.9, 1.2));
        Children.Add(Layer(radius, 70, 4, 3, 1, 1, 0));
        Children.Add(Layer(radius, 70, 1.5, 0, 1, 1, 0));
    }

    private static Border Layer(CornerRadius radius, double speed, double width, double blur, double low, double high, double delay)
    {
        var border = new Border
        {
            CornerRadius = radius, BorderThickness = new Thickness(width), BorderBrush = GlowPalette.Brush(speed), Opacity = low,
        };
        if (blur > 0) border.Effect = new BlurEffect { Radius = blur, KernelType = KernelType.Gaussian };
        if (high > low)
        {
            border.BeginAnimation(OpacityProperty, new DoubleAnimation
            {
                From = low, To = high, Duration = TimeSpan.FromSeconds(1.9), BeginTime = TimeSpan.FromSeconds(delay),
                AutoReverse = true, RepeatBehavior = RepeatBehavior.Forever,
                EasingFunction = new SineEase { EasingMode = EasingMode.EaseInOut },
            });
        }
        return border;
    }
}

/// A small living orb in the AI field: calm when idle, swirling while an edit runs.
sealed class AIOrb : Grid
{
    private readonly Ellipse halo = new() { Opacity = 0 };
    private readonly Ellipse body = new();
    private readonly ScaleTransform pulse = new(1, 1);
    private bool active;

    public AIOrb()
    {
        Width = Height = 16;
        RenderTransformOrigin = new Point(0.5, 0.5);
        RenderTransform = pulse;
        halo.RenderTransformOrigin = new Point(0.5, 0.5);
        halo.RenderTransform = new ScaleTransform(1.5, 1.5);
        body.Fill = GlowPalette.Brush();
        Children.Add(halo);
        Children.Add(body);
        Children.Add(new Ellipse
        {
            Fill = new RadialGradientBrush(Color.FromArgb(191, 255, 255, 255), Color.FromArgb(0, 255, 255, 255))
            {
                GradientOrigin = new Point(0.35, 0.3), Center = new Point(0.35, 0.3), RadiusX = 0.6, RadiusY = 0.6,
            },
            Stroke = new SolidColorBrush(Color.FromArgb(89, 255, 255, 255)), StrokeThickness = 0.5,
        });
        IsVisibleChanged += (_, _) => Apply();
    }

    private bool muted;

    /// Gray and faded, for "AI edits aren't set up".
    public bool Muted
    {
        get => muted;
        set { if (muted != value) { muted = value; Opacity = value ? 0.6 : 1; Apply(); } }
    }

    public bool Active
    {
        get => active;
        set { if (active != value) { active = value; Apply(); } }
    }

    private void Apply()
    {
        var run = active && !muted && IsVisible;
        body.Fill = muted
            ? new LinearGradientBrush(Color.FromRgb(0xB8, 0xB8, 0xBC), Color.FromRgb(0x7C, 0x7C, 0x82), 45)
            : GlowPalette.Brush(run ? -120 : 0);
        if (run && GlowPalette.Light)
        {
            halo.Fill = null;
            halo.Effect = null;
            halo.Opacity = 0;
        }
        else if (run)
        {
            halo.Fill = GlowPalette.Brush(160);
            halo.Effect = new BlurEffect { Radius = Width * 0.7 };
            halo.Opacity = 0.9;
            var beat = new DoubleAnimation
            {
                From = 0.94, To = 1.08, Duration = TimeSpan.FromSeconds(0.78), AutoReverse = true,
                RepeatBehavior = RepeatBehavior.Forever, EasingFunction = new SineEase { EasingMode = EasingMode.EaseInOut },
            };
            GlowPalette.Pace(beat);
            pulse.BeginAnimation(ScaleTransform.ScaleXProperty, beat);
            pulse.BeginAnimation(ScaleTransform.ScaleYProperty, beat);
        }
        else
        {
            halo.Fill = null;
            halo.Effect = null;
            halo.Opacity = 0;
            pulse.BeginAnimation(ScaleTransform.ScaleXProperty, null);
            pulse.BeginAnimation(ScaleTransform.ScaleYProperty, null);
        }
    }
}

/// Text with a light sweeping across it, for "working on it".
sealed class ShimmerText : TextBlock
{
    public ShimmerText()
    {
        TextTrimming = TextTrimming.CharacterEllipsis;
        IsVisibleChanged += (_, _) => Foreground = IsVisible ? Sweep() : WindowTools.Resource("QS.TextSecondary");
    }

    private static Brush Sweep()
    {
        var rest = ((SolidColorBrush)WindowTools.Resource("QS.TextSecondary")).Color;
        var slide = new TranslateTransform(-0.75, 0);
        var brush = new LinearGradientBrush { StartPoint = new Point(0, 0.5), EndPoint = new Point(0.7, 0.5), RelativeTransform = slide };
        brush.GradientStops.Add(new GradientStop(rest, 0));
        brush.GradientStops.Add(new GradientStop(GlowPalette.Colors[0], 0.35));
        brush.GradientStops.Add(new GradientStop(GlowPalette.Colors[2], 0.5));
        brush.GradientStops.Add(new GradientStop(GlowPalette.Colors[1], 0.65));
        brush.GradientStops.Add(new GradientStop(rest, 1));
        var sweep = new DoubleAnimation
        {
            From = -0.75, To = 1.1, Duration = TimeSpan.FromSeconds(1.6), RepeatBehavior = RepeatBehavior.Forever,
        };
        GlowPalette.Pace(sweep);
        slide.BeginAnimation(TranslateTransform.XProperty, sweep);
        return brush;
    }
}

/// A turning arc, for "this takes a moment".
sealed class Spinner : Grid
{
    private readonly RotateTransform turn = new(0);

    public Spinner()
    {
        Width = Height = 16;
        var arc = new Path
        {
            Width = 16, Height = 16, StrokeThickness = 2, StrokeStartLineCap = PenLineCap.Round, StrokeEndLineCap = PenLineCap.Round,
            Data = Geometry.Parse("M 8,1 A 7,7 0 1 1 1,8"), RenderTransformOrigin = new Point(0.5, 0.5), RenderTransform = turn,
        };
        arc.SetResourceReference(Shape.StrokeProperty, "QS.TextSecondary");
        Children.Add(arc);
        IsVisibleChanged += (_, _) => turn.BeginAnimation(RotateTransform.AngleProperty, IsVisible
            ? new DoubleAnimation { From = 0, To = 360, Duration = TimeSpan.FromSeconds(0.9), RepeatBehavior = RepeatBehavior.Forever }
            : null);
    }
}
