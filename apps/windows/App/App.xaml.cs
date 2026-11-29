using System.Windows;
using System.Windows.Threading;

namespace QuickSnap;

partial class App : Application
{
    private AppController? controller;

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        // Windows 11 looks for buttons, menus and fields, following the light / dark setting.
        ThemeMode = ThemeMode.System;
        Theme.Start(this);
        // One misbehaving window shouldn't take the menu-bar app down with it.
        DispatcherUnhandledException += (_, args) =>
        {
            Log.Write($"Unhandled: {args.Exception}");
            args.Handled = true;
        };
        controller = new AppController();
        controller.Start();
    }

    protected override void OnExit(ExitEventArgs e)
    {
        controller?.Dispose();
        base.OnExit(e);
    }

    public static AppController? Controller => (Current as App)?.controller;

    /// Runs `action` on the UI thread, after whatever is happening there now.
    public static void OnUI(Action action)
    {
        var dispatcher = Current?.Dispatcher;
        if (dispatcher == null || dispatcher.HasShutdownStarted) return;
        dispatcher.BeginInvoke(DispatcherPriority.Normal, action);
    }
}
