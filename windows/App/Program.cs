using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;

namespace QuickSnap;

static class Program
{
    public static string Version =>
        typeof(Program).Assembly.GetName().Version is { } v ? $"{v.Major}.{v.Minor}.{v.Build}" : "dev";

    [STAThread]
    static int Main(string[] args)
    {
        // MCP server the claude / codex CLI starts for an AI edit (see MCPServer):
        //   quicksnap --mcp <session-dir> [--ffmpeg <path|none>]   (without --ffmpeg it's looked up)
        if (args.Length >= 2 && args[0] == "--mcp")
        {
            // Numbers go into ffmpeg commands and tool results: never the user's decimal comma.
            CultureInfo.DefaultThreadCurrentCulture = CultureInfo.InvariantCulture;
            CultureInfo.CurrentCulture = CultureInfo.InvariantCulture;
            var ffmpeg = FFmpeg.Locate();
            var i = Array.IndexOf(args, "--ffmpeg");
            if (i >= 0 && i + 1 < args.Length) ffmpeg = args[i + 1] == "none" ? null : args[i + 1];
            new MCPServer(args[1], ffmpeg).Run();
            return 0;
        }

        // Headless AI edit, for testing without the UI:
        //   quicksnap --edit <in.png|in.mp4> "<instruction>" <out> [claude|codex|acp:<registry-id>] [model]
        if (args.Length >= 4 && args[0] == "--edit")
        {
            AttachToParentConsole();
            var settings = Settings.Shared;
            var provider = args.Length >= 5 ? AIProvider.Parse(args[4]) ?? AIProvider.Claude : settings.Provider;
            var model = args.Length >= 6 ? args[5] : settings.ModelFor(provider);
            var watch = Stopwatch.StartNew();
            var failed = false;
            try
            {
                var r = Task.Run(() => AIEditor.Edit(args[2], Path.GetFullPath(args[1]), provider, model, settings.PathOverrideFor(provider)))
                    .GetAwaiter().GetResult();
                if (r.Output != null) File.Copy(r.Output, Path.GetFullPath(args[3]), overwrite: true);
                Console.WriteLine($"message: {r.Message}");
                Console.WriteLine($"output: {(r.Output == null ? "unchanged" : Path.GetFullPath(args[3]))}");
                r.CleanUp();
            }
            catch (Exception e)
            {
                Console.WriteLine($"error: {e.Message}");
                failed = true;
            }
            Console.WriteLine(FormattableString.Invariant($"took {watch.Elapsed.TotalSeconds:F1}s via {provider.Name} · {model}"));
            return failed ? 1 : 0;
        }

        // Headless ACP agent setup, for testing: quicksnap --acp-setup <registry-id>
        // Exit status: 0 ready, 1 install or connection failed, 2 installed but needs sign-in.
        if (args.Length >= 2 && args[0] == "--acp-setup")
        {
            AttachToParentConsole();
            var agent = ACPRegistry.Lookup(args[1]);
            if (agent == null) { Console.WriteLine($"unknown agent {args[1]}"); return 1; }
            return Task.Run(async () =>
            {
                if (!ACPInstaller.IsInstalled(agent))
                {
                    Console.WriteLine($"installing {agent.Name} {agent.Version}…");
                    try { await ACPInstaller.Install(agent, _ => { }, CancellationToken.None); }
                    catch (Exception e) { Console.WriteLine($"install failed: {e.Message}"); return 1; }
                }
                switch (await ACPSession.Probe(agent, CancellationToken.None))
                {
                    case ACPSession.ProbeResult.Ready r:
                        Console.WriteLine($"ready {r.Version ?? "?"}; models: {string.Join(", ", r.Models.Select(m => m.Id))}; current: {r.Current ?? "-"}");
                        return 0;
                    case ACPSession.ProbeResult.NeedsAuth n:
                        Console.WriteLine("needs sign-in: " + string.Join(", ", n.Methods.Select(m => $"{m.Id} ({m.Type})")));
                        return 2;
                    case ACPSession.ProbeResult.Failed f:
                        Console.WriteLine($"failed: {f.Message}");
                        return 1;
                }
                return 1;
            }).GetAwaiter().GetResult();
        }

        WindowTools.ShowInCaptures = args.Contains("--show-in-captures");
        // One QuickSnap per user session. Starting it again asks the running one to show its
        // settings, which is what people expect from an app that lives in the notification area.
        using var single = new Mutex(true, @"Local\dev.quicksnap.app", out var first);
        using var open = new EventWaitHandle(false, EventResetMode.AutoReset, @"Local\dev.quicksnap.app.open");
        if (!first)
        {
            open.Set();
            return 0;
        }
        new Thread(() =>
        {
            while (open.WaitOne()) App.OnUI(() => App.Controller?.ShowSettings());
        })
        { IsBackground = true, Name = "QuickSnap second launch" }.Start();
        var app = new App();
        app.InitializeComponent();
        return app.Run();
    }

    /// A windowed program has no console of its own; borrow the terminal it was started from.
    private static void AttachToParentConsole()
    {
        // Output sent to a file or pipe stays there. With no output at all (how a windowed program
        // starts from a terminal), use that terminal.
        if (GetFileType(GetStdHandle(-11)) != 0) return;
        if (!AttachConsole(-1)) return;
        Console.SetOut(new StreamWriter(Console.OpenStandardOutput()) { AutoFlush = true });
    }

    [DllImport("kernel32.dll")]
    private static extern bool AttachConsole(int processId);

    [DllImport("kernel32.dll")]
    private static extern nint GetStdHandle(int which);

    [DllImport("kernel32.dll")]
    private static extern uint GetFileType(nint handle);
}
