using System.Windows;
using System.Windows.Controls;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using Microsoft.Win32;
using static QuickSnap.Native;

namespace QuickSnap;

/// Ties the app together: the shortcut, captures, the popup, the tray icon and the windows.
sealed class AppController : IDisposable
{
    private readonly Settings settings = Settings.Shared;
    private readonly HotkeyMonitor hotkey = new();
    private readonly CaptureService capture = new();
    private readonly Updater updater = new();
    private readonly Dictionary<string, Window> windows = [];
    private TrayIcon? tray;
    private PopupWindow? popup;
    private DispatcherTimer? ringTimer, recordTimer;
    private int pressID;
    private DateTime pressedAt = DateTime.Now;
    private bool recording, startingRecording, stopRequested, swallowRelease;
    /// The recording in progress. Kept here, not just in the popup: the popup can be closed while it runs.
    private CaptureSession? recordingSession;
    private RECT recordingArea;
    private Task? stopping;
    private bool quitting;
    /// The screenshot taken at press time, shown on release.
    private BitmapSource? pendingShot;
    private RECT pendingArea;
    /// Released before the screenshot finished: show it as soon as it arrives.
    private bool showShotWhenReady;

    public void Start()
    {
        tray = new TrayIcon(MenuItems);
        hotkey.Trigger = settings.Trigger;
        hotkey.OnPress = HandlePress;
        hotkey.OnRelease = HandleRelease;
        settings.TriggerChanged += () => App.OnUI(() => hotkey.Trigger = settings.Trigger);
        if (!hotkey.Start()) Log.Write("The keyboard hook couldn't be installed.");
        capture.RecordingEnded += () => App.OnUI(RequestStop);
        // Windows can drop the keyboard hook across a lock or sleep; put it back afterwards.
        SystemEvents.SessionSwitch += SessionSwitched;
        SystemEvents.PowerModeChanged += PowerModeChanged;
        AIStatus.Shared.Refresh(full: false);
        updater.Found = release =>
        {
            if (tray is not { } icon) return;
            icon.NotificationClicked = () => InstallUpdate(release);
            icon.ShowNotification($"QuickSnap {release.Version} is available", Updater.IsInstalled
                ? "Click to update now, or later from QuickSnap's menu."
                : "Click to download it, or later from QuickSnap's menu.");
        };
        updater.Start();
        if (!settings.ProviderSetupDone) ShowOnboarding();
    }

    public void Dispose()
    {
        SystemEvents.SessionSwitch -= SessionSwitched;
        SystemEvents.PowerModeChanged -= PowerModeChanged;
        tray?.Dispose();
    }

    private void SessionSwitched(object sender, SessionSwitchEventArgs e)
    {
        if (e.Reason is SessionSwitchReason.SessionUnlock or SessionSwitchReason.ConsoleConnect or SessionSwitchReason.RemoteConnect)
            App.OnUI(hotkey.Restart);
    }

    private void PowerModeChanged(object sender, PowerModeChangedEventArgs e)
    {
        if (e.Mode == PowerModes.Resume) App.OnUI(hotkey.Restart);
    }

    // MARK: Shortcut handling
    //
    // Press: take a screenshot right away (so it shows the screen as it was).
    // Release quickly: show it. Keep holding: after 0.3 s a ring appears and fills for a
    // second, then a recording starts. It keeps going after you let go, so your hands are
    // free; tap the shortcut again (or the pill's Stop button) to stop.

    private void HandlePress()
    {
        if (quitting) return;
        if (recording || startingRecording)
        {
            swallowRelease = true;
            RequestStop();
            return;
        }
        var id = ++pressID;
        pressedAt = DateTime.Now;
        pendingShot = null;
        showShotWhenReady = false;
        pendingArea = AreaUnderMouse();
        InvalidateTimers();
        ringTimer = After(Timing.HoldRingDelay, () => ShowHoldRing(id));
        recordTimer = After(Timing.HoldToRecord, () => HoldElapsed(id));
        _ = CaptureShot(id);
    }

    private void HandleRelease()
    {
        InvalidateTimers();
        if (swallowRelease) { swallowRelease = false; return; }
        // A recording that started from this hold keeps running hands-free.
        if (recording || startingRecording) return;
        ShowShot();
    }

    private void RequestStop()
    {
        if (recording) stopping = StopRecording();
        else if (startingRecording) stopRequested = true;
    }

    private static DispatcherTimer After(double seconds, Action action)
    {
        var timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(seconds) };
        timer.Tick += (_, _) => { timer.Stop(); action(); };
        timer.Start();
        return timer;
    }

    private void InvalidateTimers()
    {
        ringTimer?.Stop();
        recordTimer?.Stop();
        ringTimer = recordTimer = null;
    }

    private async Task CaptureShot(int id)
    {
        try
        {
            var target = CaptureService.MakeTarget();
            var image = await CaptureService.Screenshot(target);
            if (id != pressID || recording || startingRecording) return;
            pendingShot = image;
            pendingArea = target.WorkArea;
            if (showShotWhenReady) ShowShot();
        }
        catch (Exception e)
        {
            if (id != pressID) return;
            popup?.Dismiss();
            CaptureFailed(e);
        }
    }

    private void ShowShot()
    {
        if (pendingShot is not { } shot) { showShotWhenReady = true; return; }
        pendingShot = null;
        showShotWhenReady = false;
        Present(new CaptureSession(shot), pendingArea);
    }

    private void ShowHoldRing(int id)
    {
        if (id != pressID || !hotkey.IsDown || recording || startingRecording) return;
        Present(CaptureSession.Holding(pressedAt), pendingArea);
    }

    private void HoldElapsed(int id)
    {
        if (id != pressID || !hotkey.IsDown || recording || startingRecording) return;
        _ = StartRecording();
    }

    private async Task StartRecording()
    {
        startingRecording = true;
        stopRequested = false;
        pendingShot = null;
        showShotWhenReady = false;
        var path = CaptureSession.NewFilePath("Recording", "mp4");
        CaptureSession session;
        if (popup?.Session is { Phase: CaptureSession.PhaseKind.Holding } holding)
        {
            session = holding;
            session.BeginRecording(path);
        }
        else
        {
            session = CaptureSession.RecordingTo(path);
            Present(session, pendingArea);
        }
        recordingSession = session;
        recordingArea = pendingArea;
        try
        {
            var target = CaptureService.MakeTarget();
            await capture.StartRecording(target, path, showCursor: true);
            recording = true;
            startingRecording = false;
            session.SetPhase(CaptureSession.PhaseKind.Recording, DateTime.Now);
            if (tray != null) tray.Recording = true;
            if (stopRequested) await (stopping = StopRecording());
        }
        catch (Exception e)
        {
            startingRecording = false;
            recordingSession = null;
            try { System.IO.File.Delete(path); } catch { } // the empty file that claimed the name
            session.Fail(e);
            if (popup?.Session != session) CaptureFailed(e);
        }
    }

    private async Task StopRecording()
    {
        if (!recording) return;
        recording = false;
        if (tray != null) tray.Recording = false;
        var session = recordingSession;
        recordingSession = null;
        session?.SetPhase(CaptureSession.PhaseKind.FinishingRecording);
        try
        {
            var path = await capture.StopRecording();
            if (session == null) return;
            await session.FinishRecording(path);
            // Its pill was closed while recording: show the result anyway, unless something newer is showing.
            if (popup == null && !quitting) Present(session, recordingArea);
        }
        catch (Exception e)
        {
            session?.Fail(e);
            if (session == null || popup?.Session != session) CaptureFailed(e);
        }
    }

    /// Quits once a recording in progress has been saved. `beforeExit` runs once a recording in progress has been saved, just before the app exits.
    public async void Quit(Action? beforeExit = null)
    {
        if (quitting) return;
        quitting = true;
        InvalidateTimers();
        while (startingRecording)
        {
            stopRequested = true;
            await Task.Delay(50);
        }
        if (recording) stopping = StopRecording();
        if (stopping is { } saving) try { await saving; } catch { }
        try { beforeExit?.Invoke(); }
        catch (Exception e)
        {
            Log.Write($"Before quitting: {e}");
            quitting = false;
            MessageBox.Show(e.Message, "QuickSnap", MessageBoxButton.OK, MessageBoxImage.Warning);
            return;
        }
        Application.Current.Shutdown();
    }

    private static void CaptureFailed(Exception error)
    {
        Log.Write($"Capture failed: {error}");
        MessageBox.Show(error.Message, "Couldn't capture the screen", MessageBoxButton.OK, MessageBoxImage.Warning);
    }

    private static RECT AreaUnderMouse()
    {
        try { return CaptureService.MakeTarget().WorkArea; }
        catch { return new RECT { Left = 0, Top = 0, Right = 1440, Bottom = 900 }; }
    }

    // MARK: Popup

    private void Present(CaptureSession session, RECT area)
    {
        if (popup is { } old)
        {
            old.Dismissed = null;
            old.Dismiss();
        }
        var window = new PopupWindow(session, area);
        window.Dismissed = () => { if (popup == window) popup = null; };
        window.CropRequested = () => ShowCropEditor(session);
        window.OpenSettings = ShowSettings;
        window.OpenSetup = () => ShowProviderSetup(settings.Provider);
        window.StopRecording = RequestStop;
        popup = window;
        window.Present();
    }

    private void ShowCropEditor(CaptureSession session)
    {
        if (session.Preview is not { } image || session.IsVideo) return;
        popup?.MarkInteracted();
        Close("crop");
        var version = session.ContentVersion;
        var window = new CropWindow(image, rect =>
        {
            // Only if it's still the image the selection was drawn on, in the popup that's showing.
            if (rect is { W: > 0.005, H: > 0.005 } r && session.ContentVersion == version && popup?.Session == session) session.Crop(r);
        });
        Track("crop", window);
        WindowTools.BringToFront(window);
    }

    // MARK: Windows

    public void ShowSettings() => ShowWindow("settings", () => new SettingsWindow());

    /// First run: Welcome → AI setup, in one window.
    public void ShowOnboarding() =>
        ShowWindow("setup", () => new SetupWindow(new ProviderSetupModel(settings.Provider.Listed), !settings.WelcomeSeen, () => Close("setup")));

    /// The AI provider setup. `connecting` jumps straight to installing / signing in to that provider.
    public void ShowProviderSetup(AIProvider? connecting)
    {
        Close("setup");
        var model = new ProviderSetupModel((connecting ?? settings.Provider).Listed);
        if (connecting != null) model.Connect();
        ShowWindow("setup", () => new SetupWindow(model, showWelcome: false, () => Close("setup")));
    }

    private void ShowWindow(string key, Func<Window> make)
    {
        if (!windows.TryGetValue(key, out var window))
        {
            window = make();
            Track(key, window);
        }
        WindowTools.BringToFront(window);
    }

    private void Track(string key, Window window)
    {
        windows[key] = window;
        window.Closed += (_, _) => { if (windows.GetValueOrDefault(key) == window) windows.Remove(key); };
    }

    private void Close(string key)
    {
        if (windows.Remove(key, out var window)) window.Close();
    }

    // MARK: Updates

    public async void CheckForUpdates()
    {
        try
        {
            if (await updater.CheckNow() is not { } release)
            {
                MessageBox.Show($"QuickSnap {Updater.Current} is the newest version.", "You're up to date",
                    MessageBoxButton.OK, MessageBoxImage.Information);
                return;
            }
            // A copy that wasn't installed can't update itself: Install opens the release page instead.
            var question = Updater.IsInstalled
                ? "Install it now?\n\nQuickSnap closes while it updates and opens again when it's done."
                : "Open its download page?\n\nThis copy of QuickSnap wasn't installed with its installer, so it can't update itself.";
            var install = MessageBox.Show($"QuickSnap {release.Version} is available; you have {Updater.Current}. {question}",
                "A new version of QuickSnap is available", MessageBoxButton.YesNo, MessageBoxImage.Information);
            if (install == MessageBoxResult.Yes) InstallUpdate(release);
        }
        catch (Exception e)
        {
            Log.Write($"Update check failed: {e}");
            MessageBox.Show($"QuickSnap couldn't check for updates: {e.Message}", "Couldn't check for updates",
                MessageBoxButton.OK, MessageBoxImage.Warning);
        }
    }

    private async void InstallUpdate(Updater.Release release)
    {
        try { await updater.Install(release); }
        catch (Exception e)
        {
            Log.Write($"Update failed: {e}");
            MessageBox.Show($"QuickSnap couldn't install version {release.Version}: {e.Message}", "Couldn't update QuickSnap",
                MessageBoxButton.OK, MessageBoxImage.Warning);
        }
    }

    // MARK: Tray menu

    private IEnumerable<Control> MenuItems()
    {
        if (updater.Installing)
        {
            yield return TrayIcon.Item("Downloading the update…", () => { }, Glyphs.Download, enabled: false);
            yield return new Separator();
        }
        else if (updater.Available is { } release)
        {
            yield return TrayIcon.Item($"Update to QuickSnap {release.Version}", () => InstallUpdate(release), Glyphs.Download);
            yield return new Separator();
        }
        if (recording)
        {
            yield return TrayIcon.Item("Stop Recording", RequestStop, Glyphs.Stop);
        }
        else
        {
            yield return TrayIcon.Item("Take Screenshot", MenuScreenshot, Glyphs.Camera);
        }
        if (hotkey.IsRunning)
            yield return TrayIcon.Item($"Tap {settings.Trigger.Short()} · hold to record", () => { }, enabled: false);
        else
            yield return TrayIcon.Item("The shortcut isn't working · Try Again", hotkey.Restart, Glyphs.Warning);
        yield return new Separator();
        yield return TrayIcon.Item("Open Captures Folder", () => Shell.Open(settings.CapturesFolder), Glyphs.Folder);
        if (!AIStatus.Shared.Current.IsUsable && AIStatus.Shared.Current is not AIStatus.State.Checking)
            yield return TrayIcon.Item("Set Up AI Edits…", () => ShowProviderSetup(null), Glyphs.Sparkle);
        yield return TrayIcon.Item("Settings…", ShowSettings, Glyphs.Settings);
        if (updater.Available == null && !updater.Installing) yield return TrayIcon.Item("Check for Updates…", CheckForUpdates);
        yield return new Separator();
        yield return TrayIcon.Item("Quit QuickSnap", () => Quit());
    }

    private async void MenuScreenshot()
    {
        if (quitting) return;
        var id = ++pressID;
        pendingShot = null;
        showShotWhenReady = true;
        // Let the menu close before capturing.
        await Task.Delay(250);
        await CaptureShot(id);
    }
}
