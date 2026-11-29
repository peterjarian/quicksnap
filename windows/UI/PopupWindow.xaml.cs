using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Threading;
using static QuickSnap.Native;

namespace QuickSnap;

/// The floating popup: a compact pill while holding / recording, then a card with a large
/// preview and one AI-edit field.
///
/// It shows at the top-center of the captured screen without taking focus, and hides on its
/// own: 4 s after a screenshot (6 s for a recording), paused while hovered, 1.5 s after the
/// pointer leaves, 8 s once the user has engaged. Never while typing, editing or showing an error.
partial class PopupWindow : Window
{
    private const double MaxWidth_ = 560, MinWidth_ = 400, Inset = 10, MaxPreviewHeight = 340;

    public CaptureSession Session { get; }
    public Action? Dismissed;
    public Action? CropRequested;
    public Action? OpenSettings;
    public Action? OpenSetup;
    public Action? StopRecording;

    private readonly AIStatus ai = AIStatus.Shared;
    private readonly Settings settings = Settings.Shared;
    /// The usable area of the captured screen, in screen pixels.
    private readonly RECT area;
    private readonly DispatcherTimer hideTimer = new();
    private readonly DispatcherTimer recordingTimer = new() { Interval = TimeSpan.FromSeconds(0.25) };
    private nint handle;
    private bool hovering, engaged, fading, userMoved, dismissed, holdRingRunning;
    private int lastEditCount, playerVersion = -1;
    private bool lastCopied;
    private Point? dragStart;
    private Action? fix;

    public PopupWindow(CaptureSession session, RECT area)
    {
        Session = session;
        this.area = area;
        InitializeComponent();
        WindowTools.ExcludeFromCapture(this);
        SourceInitialized += (_, _) =>
        {
            handle = new WindowInteropHelper(this).Handle;
            // A tool window: not in Alt+Tab or the taskbar.
            SetWindowLongPtr(handle, GWL_EXSTYLE, GetWindowLongPtr(handle, GWL_EXSTYLE) | WS_EX_TOOLWINDOW);
        };

        Session.Changed += SessionChanged;
        Session.ReleaseVideo += ReleasePlayer;
        ai.Changed += Render;
        settings.TriggerChanged += RenderSoon;
        GlowPalette.BecameLight += RestartEffects;
        hideTimer.Tick += (_, _) => { hideTimer.Stop(); FadeOut(); };
        recordingTimer.Tick += (_, _) => UpdateRecordingLabel();
        SizeChanged += (_, _) =>
        {
            Reposition();
            Dispatcher.BeginInvoke(DispatcherPriority.Loaded, Reposition); // and once the window has its new size
        };
        Closed += (_, _) => TearDown();

        Root.MouseEnter += (_, _) => SetHovering(true);
        Root.MouseLeave += (_, _) => SetHovering(false);
        PreviewKeyDown += (_, e) => { if (e.Key == Key.Escape) { e.Handled = true; Dismiss(); } };

        CloseButton.Click += (_, _) => Dismiss();
        FailedClose.Click += (_, _) => Dismiss();
        StopButton.Click += (_, _) => StopRecording?.Invoke();
        UndoButton.Click += (_, _) => Session.Undo();
        SubmitButton.Click += (_, _) => Session.SubmitPrompt();
        DismissError.Click += (_, _) => Session.DismissError();
        FixButton.Click += (_, _) => fix?.Invoke();
        SetupButton.Click += (_, _) =>
        {
            // A wrong custom path is fixed in Settings; anything else in setup.
            if (ai.Current.IsBadPath) OpenSettings?.Invoke(); else OpenSetup?.Invoke();
            Dismiss();
        };

        PromptText.TextChanged += (_, _) => Session.Prompt = PromptText.Text;
        PromptText.GotKeyboardFocus += (_, _) => { Engage(); Render(); };
        PromptText.LostKeyboardFocus += (_, _) => Render();
        PromptText.PreviewKeyDown += (_, e) =>
        {
            if (e.Key is not (Key.Enter or Key.Return)) return;
            e.Handled = true;
            Session.SubmitPrompt();
        };

        PreviewArea.MouseLeftButtonDown += PreviewAreaDown;
        PreviewArea.MouseMove += PreviewAreaMove;
        PreviewArea.MouseLeftButtonUp += (_, _) => dragStart = null;
        PreviewArea.ContextMenu = new ContextMenu();
        PreviewArea.ContextMenuOpening += (_, _) => { Engage(); BuildMenu(PreviewArea.ContextMenu); };
        // Dragging the card itself (not the preview or the field) moves the popup.
        CardBody.MouseLeftButtonDown += (_, e) => MoveByDragging(e);
        Pill.MouseLeftButtonDown += (_, e) => MoveByDragging(e);

        Player.MediaEnded += (_, _) => { Player.Position = TimeSpan.Zero; Player.Play(); };
        Player.MediaFailed += (_, _) => Player.Visibility = Visibility.Collapsed; // the first frame stays up instead

        lastEditCount = Session.EditCount;
        Render();
    }

    // MARK: Showing and hiding

    public void Present()
    {
        Opacity = 0;
        // Roughly in place before it exists (WPF wants these in units of the main screen's scale)…
        var system = GetDpiForSystem() / 96.0;
        Left = area.Left / system;
        Top = area.Top / system;
        Show();
        // …and exactly, now that it has a size on the right screen.
        Reposition();
        BeginAnimation(OpacityProperty, new DoubleAnimation(0, 1, TimeSpan.FromSeconds(Timing.FadeIn))
        {
            EasingFunction = new QuadraticEase { EasingMode = EasingMode.EaseOut },
        });
        Slide.BeginAnimation(TranslateTransform.YProperty, new DoubleAnimation(-8, 0, TimeSpan.FromSeconds(Timing.FadeIn))
        {
            EasingFunction = new QuadraticEase { EasingMode = EasingMode.EaseOut },
        });
        ScheduleHide();
    }

    /// Explicit dismissal (Esc, close button, replaced by a new capture).
    public void Dismiss() => Dismiss(Timing.FadeOutDismiss);

    public void MarkInteracted() => Engage();

    private void Dismiss(double duration)
    {
        if (dismissed) return;
        TearDown();
        if (duration <= 0)
        {
            Close();
        }
        else
        {
            var fade = new DoubleAnimation(0, TimeSpan.FromSeconds(duration));
            fade.Completed += (_, _) => Close();
            BeginAnimation(OpacityProperty, fade);
        }
    }

    /// Everything that has to stop when the popup goes away, however it goes (Alt+F4 included).
    private void TearDown()
    {
        if (dismissed) return;
        dismissed = true;
        hideTimer.Stop();
        recordingTimer.Stop();
        StopHoldRing();
        Session.Changed -= SessionChanged;
        Session.ReleaseVideo -= ReleasePlayer;
        ai.Changed -= Render;
        settings.TriggerChanged -= RenderSoon;
        GlowPalette.BecameLight -= RestartEffects;
        ReleasePlayer(); // so an inline video stops playing
        // A recording carries on without its pill; a finished capture is done with.
        if (Session.Phase is CaptureSession.PhaseKind.Ready or CaptureSession.PhaseKind.Failed) Session.Discard();
        Dismissed?.Invoke();
    }

    // MARK: Auto-hide

    private bool Blocked =>
        Session.Phase != CaptureSession.PhaseKind.Ready || Session.Busy || Session.ErrorMessage != null || Session.Prompt.Length > 0;

    private void Engage()
    {
        engaged = true;
        ScheduleHide();
    }

    private void SetHovering(bool h)
    {
        hovering = h;
        if (h) CancelHide();
        else ScheduleHide(engaged ? Timing.AfterEngaged : Timing.LeaveGrace);
    }

    private void SessionChanged()
    {
        if (dismissed) return;
        Render();
        if (Session.EditCount != lastEditCount)
        {
            lastEditCount = Session.EditCount;
            engaged = true;
        }
        if (Blocked) CancelHide();
        else if (!hideTimer.IsEnabled && !fading && !hovering) ScheduleHide();
    }

    private void CancelHide()
    {
        hideTimer.Stop();
        if (!fading) return;
        fading = false;
        BeginAnimation(OpacityProperty, new DoubleAnimation(1, TimeSpan.FromSeconds(0.12)));
    }

    private void ScheduleHide(double? seconds = null)
    {
        CancelHide();
        if (dismissed || Blocked || hovering) return;
        var delay = seconds ?? (engaged ? Timing.AfterEngaged : Session.IsVideo ? Timing.RecordingVisible : Timing.ScreenshotVisible);
        hideTimer.Interval = TimeSpan.FromSeconds(delay);
        hideTimer.Start();
    }

    /// The timed fade is slow enough to catch: hovering during it brings the popup back.
    private void FadeOut()
    {
        if (dismissed) return;
        fading = true;
        var fade = new DoubleAnimation(0, TimeSpan.FromSeconds(Timing.FadeOutTimed))
        {
            EasingFunction = new QuadraticEase { EasingMode = EasingMode.EaseIn },
        };
        fade.Completed += (_, _) =>
        {
            if (!fading) return;
            fading = false;
            Dismiss(0);
        };
        BeginAnimation(OpacityProperty, fade);
    }

    // MARK: Position

    /// Keep the popup pinned to the top-center of the screen as its size changes.
    private void Reposition()
    {
        if (userMoved || handle == 0 || !GetWindowRect(handle, out var frame)) return;
        var scale = VisualTreeHelper.GetDpi(this).DpiScaleY;
        // From the size WPF has just laid out: the window itself may not have caught up with it yet.
        var width = ActualWidth > 0 ? (int)Math.Round(ActualWidth * scale) : frame.Width;
        var x = area.Left + (area.Width - width) / 2;
        var y = area.Top + (int)Math.Round((10 - Root.Margin.Top) * scale);
        if (x == frame.Left && y == frame.Top) return;
        SetWindowPos(handle, 0, x, y, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
    }

    private void MoveByDragging(MouseButtonEventArgs e)
    {
        if (e.Handled || e.ButtonState != MouseButtonState.Pressed) return;
        GetWindowRect(handle, out var before);
        try { DragMove(); } catch (InvalidOperationException) { return; }
        GetWindowRect(handle, out var after);
        if (before.Left != after.Left || before.Top != after.Top) userMoved = true;
    }

    // MARK: What's shown

    private void RenderSoon() => App.OnUI(Render);

    /// The glow found out it's being drawn in software: restart the field's effects in their plain form too.
    private void RestartEffects()
    {
        Orb.Active = false;
        Shimmer.Visibility = Visibility.Collapsed;
        if (PromptBack.BorderBrush is LinearGradientBrush { RelativeTransform: RotateTransform turning })
            turning.BeginAnimation(RotateTransform.AngleProperty, null);
        PromptBack.BorderBrush = null;
        Render();
    }

    private static Visibility Vis(bool visible) => visible ? Visibility.Visible : Visibility.Collapsed;

    private void Render()
    {
        if (dismissed) return;
        var phase = Session.Phase;
        var ready = phase == CaptureSession.PhaseKind.Ready;
        Card.Visibility = Vis(ready);
        Pill.Visibility = Vis(!ready);
        HoldPanel.Visibility = Vis(phase == CaptureSession.PhaseKind.Holding);
        RecordingPanel.Visibility = Vis(phase == CaptureSession.PhaseKind.Recording);
        SavingPanel.Visibility = Vis(phase == CaptureSession.PhaseKind.FinishingRecording);
        FailedPanel.Visibility = Vis(phase == CaptureSession.PhaseKind.Failed);

        if (phase == CaptureSession.PhaseKind.Holding) StartHoldRing(); else StopHoldRing();
        if (phase == CaptureSession.PhaseKind.Recording)
        {
            RecordingHint.Text = $"Tap {settings.Trigger.Chord()} to stop";
            UpdateRecordingLabel();
            recordingTimer.Start();
        }
        else
        {
            recordingTimer.Stop();
        }
        FailedText.Text = Session.ErrorMessage ?? "Something went wrong.";
        if (ready) RenderCard();
    }

    private void RenderCard()
    {
        // The card hugs the preview's fitted width so the screenshot and the
        // prompt field below it share the same left and right edges.
        double width = MaxWidth_, previewWidth = MaxWidth_ - Inset * 2, previewHeight = 200;
        if (Session.Preview is { PixelWidth: > 0, PixelHeight: > 0 } image)
        {
            var aspect = (double)image.PixelWidth / image.PixelHeight;
            var fitted = Math.Min(MaxWidth_ - Inset * 2, MaxPreviewHeight * aspect);
            width = Math.Max(MinWidth_, Math.Round(fitted + Inset * 2));
            previewWidth = Math.Round(fitted);
            previewHeight = Math.Round(Math.Min(MaxPreviewHeight, fitted / aspect));
        }
        CardBody.Width = width;
        PreviewArea.Width = previewWidth;
        PreviewArea.Height = previewHeight;
        var rounded = new RectangleGeometry(new Rect(0, 0, previewWidth, previewHeight), 12, 12);
        PreviewImage.Clip = rounded;
        Player.Clip = rounded;
        PreviewImage.Source = Session.Preview;
        Placeholder.Visibility = Vis(Session.Preview == null);

        if (Session.IsVideo && Session.VideoPath is { } video)
        {
            if (playerVersion != Session.ContentVersion && Session.Preview != null)
            {
                playerVersion = Session.ContentVersion;
                try
                {
                    Player.Source = new Uri(video);
                    Player.Visibility = Visibility.Visible;
                    Player.Play();
                }
                catch { Player.Visibility = Visibility.Collapsed; }
            }
        }
        else if (playerVersion != -1)
        {
            ReleasePlayer();
        }

        var busy = Session.Busy;
        Glow.Visibility = Vis(busy);


        // The AI field, or what's missing for it.
        var state = ai.Current;
        var usable = state.IsUsable || state is AIStatus.State.Checking;
        PromptBox.Visibility = Vis(usable);
        SetupNotice.Visibility = Vis(!usable);
        if (usable)
        {
            if (PromptText.Text != Session.Prompt) PromptText.Text = Session.Prompt;
            Orb.Active = busy;
            PromptText.IsEnabled = !busy;
            PromptText.Opacity = busy ? 0 : 1;
            PromptHint.Text = Session.IsVideo ? "Trim the first 2 seconds…" : "Blur the email addresses…";
            PromptHint.Visibility = Vis(!busy && Session.Prompt.Length == 0);
            Shimmer.Text = Session.LastInstruction.Length == 0 ? "Editing…" : Session.LastInstruction;
            Shimmer.Visibility = Vis(busy);
            UndoButton.Visibility = Vis(Session.CanUndo);
            SubmitButton.Visibility = Vis(Session.Prompt.Length > 0 && !busy);
            if (busy)
            {
                if (PromptBack.BorderBrush is not LinearGradientBrush) PromptBack.BorderBrush = GlowPalette.Brush(90);
                PromptBack.BorderThickness = new Thickness(1.5);
            }
            else
            {
                // Stop the turning border's animation rather than leave it running unseen.
                if (PromptBack.BorderBrush is LinearGradientBrush { RelativeTransform: RotateTransform turning })
                    turning.BeginAnimation(RotateTransform.AngleProperty, null);
                PromptBack.SetResourceReference(Border.BorderBrushProperty, PromptText.IsKeyboardFocused ? "QS.FieldStrokeFocused" : "QS.FieldStroke");
                PromptBack.BorderThickness = new Thickness(1);
            }
        }
        else
        {
            RenderSetupNotice(state);
        }

        // Status under the field.
        var error = !busy ? Session.ErrorMessage : null; // also without AI: a failed save is shown here too
        var message = !busy && usable && error == null ? Session.Message : null;
        ErrorBanner.Visibility = Vis(error != null);
        MessageRow.Visibility = Vis(message != null);
        if (message != null) MessageText.Text = message;
        if (error != null)
        {
            WindowTools.SetMarkup(ErrorText, error);
            var (label, action) = Fix(Session.LastError);
            fix = action;
            FixButton.Content = label;
            FixButton.Visibility = Vis(label != null);
        }

        var copied = Session.Copied && !busy;
        if (copied && !lastCopied) FlashCopied();
        lastCopied = copied;
    }

    private void RenderSetupNotice(AIStatus.State state)
    {
        var p = settings.Provider;
        SetupOrb.Muted = true;
        SetupTitle.Text = state switch
        {
            AIStatus.State.Missing when p.IsACP => $"{p.Name} isn't set up yet",
            AIStatus.State.Missing => $"AI edits need {p.Name}",
            AIStatus.State.BadPath => $"{p.Name} wasn't found where Settings points",
            _ => $"{p.Name} isn't working",
        };
        SetupDetail.Text = state switch
        {
            AIStatus.State.Missing when p.IsACP => "Finish setting it up once and QuickSnap uses your own account.",
            AIStatus.State.Missing => "Install it once and QuickSnap uses your existing login.",
            AIStatus.State.BadPath b => b.Path,
            AIStatus.State.Broken b => b.Message,
            _ => "",
        };
        SetupDetail.Visibility = Vis(SetupDetail.Text.Length > 0);
        SetupButton.Content = state.IsBadPath ? "Settings…" : "Set Up…";
    }

    private (string? Label, Action? Action) Fix(Exception? error)
    {
        if (error is not AIError e) return error == null ? (null, null) : ("Try Again", Session.Retry);
        return e.What switch
        {
            AIError.Kind.PathInvalid => ("Settings…", () => { OpenSettings?.Invoke(); Dismiss(); }),
            AIError.Kind.CliNotFound => ("Set Up…", () => { OpenSetup?.Invoke(); Dismiss(); }),
            AIError.Kind.NotSignedIn when e.Provider?.IsACP == true => ("Sign In…", () => { OpenSetup?.Invoke(); Dismiss(); }),
            AIError.Kind.NotSignedIn => ("Open Terminal", Shell.OpenTerminal),
            _ => ("Try Again", Session.Retry),
        };
    }

    /// "Copied" confirmation that pops in once, then gets out of the way.
    private void FlashCopied()
    {
        var show = new DoubleAnimationUsingKeyFrames();
        show.KeyFrames.Add(new EasingDoubleKeyFrame(1, KeyTime.FromTimeSpan(TimeSpan.FromSeconds(0.25))));
        show.KeyFrames.Add(new DiscreteDoubleKeyFrame(1, KeyTime.FromTimeSpan(TimeSpan.FromSeconds(1.85))));
        show.KeyFrames.Add(new EasingDoubleKeyFrame(0, KeyTime.FromTimeSpan(TimeSpan.FromSeconds(2.15))));
        CopiedToast.BeginAnimation(OpacityProperty, show);
    }

    // MARK: Pill states

    private void StartHoldRing()
    {
        if (holdRingRunning) return;
        holdRingRunning = true;
        CompositionTarget.Rendering += DrawHoldRing;
        DrawHoldRing(null, EventArgs.Empty);
    }

    private void StopHoldRing()
    {
        if (!holdRingRunning) return;
        holdRingRunning = false;
        CompositionTarget.Rendering -= DrawHoldRing;
    }

    /// The ring fills over the second between appearing and the recording starting.
    private void DrawHoldRing(object? sender, EventArgs e)
    {
        var t = (DateTime.Now - Session.Since).TotalSeconds;
        var progress = Math.Clamp((t - Timing.HoldRingDelay) / (Timing.HoldToRecord - Timing.HoldRingDelay), 0, 1);
        const double center = 8, radius = 6.5;
        if (progress >= 0.999)
        {
            HoldArc.Data = new EllipseGeometry(new Point(center, center), radius, radius);
            return;
        }
        var angle = progress * 2 * Math.PI;
        var end = new Point(center + radius * Math.Sin(angle), center - radius * Math.Cos(angle));
        var geometry = new StreamGeometry();
        using (var g = geometry.Open())
        {
            g.BeginFigure(new Point(center, center - radius), isFilled: false, isClosed: false);
            g.ArcTo(end, new Size(radius, radius), 0, isLargeArc: progress > 0.5, SweepDirection.Clockwise, isStroked: true, isSmoothJoin: false);
        }
        HoldArc.Data = geometry;
    }

    private void UpdateRecordingLabel()
    {
        var elapsed = Math.Max((DateTime.Now - Session.Since).TotalSeconds, 0);
        var t = (int)elapsed;
        RecordingTime.Text = $"{t / 60}:{t % 60:00}";
        RecordingDot.Opacity = (int)(elapsed * 2) % 2 == 0 ? 1 : 0.35;
    }

    // MARK: The inline player

    /// Stops the recording playing in the popup and lets go of its file.
    private void ReleasePlayer()
    {
        playerVersion = -1;
        try
        {
            Player.Stop();
            Player.Close();
            Player.Source = null;
        }
        catch { }
        Player.Visibility = Visibility.Collapsed;
    }

    // MARK: The preview: drag out, double-click, menu

    private void PreviewAreaDown(object sender, MouseButtonEventArgs e)
    {
        if (e.OriginalSource is DependencyObject source && IsInside(source, CloseButton)) return;
        e.Handled = true; // not a window drag
        if (!Session.Saved) return;
        if (e.ClickCount == 2)
        {
            dragStart = null;
            Open();
            return;
        }
        dragStart = e.GetPosition(PreviewArea);
    }

    private void PreviewAreaMove(object sender, MouseEventArgs e)
    {
        if (dragStart is not { } start || e.LeftButton != MouseButtonState.Pressed) return;
        var now = e.GetPosition(PreviewArea);
        if (Math.Abs(now.X - start.X) < SystemParameters.MinimumHorizontalDragDistance
            && Math.Abs(now.Y - start.Y) < SystemParameters.MinimumVerticalDragDistance) return;
        dragStart = null;
        if (!Session.Saved) return;
        Engage();
        try
        {
            var data = new DataObject(DataFormats.FileDrop, new[] { Session.FilePath });
            DragDrop.DoDragDrop(PreviewArea, data, DragDropEffects.Copy);
        }
        catch { }
    }

    private static bool IsInside(DependencyObject element, DependencyObject ancestor)
    {
        for (var e = element; e != null; e = e is Visual ? VisualTreeHelper.GetParent(e) : LogicalTreeHelper.GetParent(e))
            if (e == ancestor) return true;
        return false;
    }

    private void Open()
    {
        if (!Session.Saved) return;
        Shell.Open(Session.FilePath);
        Dismiss();
    }

    private void BuildMenu(ContextMenu menu)
    {
        menu.Items.Clear();
        void Add(string title, Action action)
        {
            var item = new MenuItem { Header = title };
            item.Click += (_, _) => action();
            menu.Items.Add(item);
        }
        if (Session.Saved)
        {
            Add("Open", Open);
            Add("Show in File Explorer", () => { Shell.RevealInExplorer(Session.FilePath); Dismiss(); });
        }
        Add("Copy", Session.CopyToClipboard);
        if (!Session.IsVideo && Session.CanEdit) Add("Crop…", () => { Engage(); CropRequested?.Invoke(); });
        if (Session.CanUndo)
        {
            menu.Items.Add(new Separator());
            Add("Undo Edit", Session.Undo);
        }
    }
}
