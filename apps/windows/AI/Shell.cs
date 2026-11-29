using System.Diagnostics;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using Microsoft.Win32;

namespace QuickSnap;

/// Finding and starting other programs (the agent CLIs, node, ffmpeg) without a shell.
static partial class Shell
{
    /// Folders to look for programs in. Read fresh from the registry each time, so a CLI
    /// installed after QuickSnap started is found without a restart.
    public static IReadOnlyList<string> SearchDirs()
    {
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        var local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        var roaming = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        var programs = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
        string[] fallback =
        [
            Path.Combine(home, ".local", "bin"), Path.Combine(roaming, "npm"), Path.Combine(programs, "nodejs"),
            Path.Combine(home, ".bun", "bin"), Path.Combine(local, "Microsoft", "WinGet", "Links"),
            Path.Combine(home, "scoop", "shims"), Path.Combine(home, ".cargo", "bin"),
        ];
        var all = new List<string>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var list in new[] { RegistryPath(machine: false), RegistryPath(machine: true),
                     Environment.GetEnvironmentVariable("PATH") ?? "", string.Join(';', fallback) })
        {
            foreach (var raw in list.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
            {
                var dir = raw.Trim('"');
                if (dir.Length > 0 && seen.Add(dir)) all.Add(dir);
            }
        }
        return all;
    }

    /// The same folders as one PATH value, for the programs we start.
    public static string SearchPath() => string.Join(';', SearchDirs());

    /// The user's or the machine's PATH as Windows has it stored, which is newer than the one this process started with.
    private static string RegistryPath(bool machine)
    {
        try
        {
            using var key = machine
                ? Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Control\Session Manager\Environment")
                : Registry.CurrentUser.OpenSubKey("Environment");
            return key?.GetValue("Path") as string ?? ""; // expands %VARIABLES% by default
        }
        catch { return ""; }
    }

    private static readonly string[] Extensions = [".exe", ".cmd", ".bat"];

    /// Finds a program by name: a real .exe first, then a .cmd / .bat launcher, per folder.
    public static string? Which(string name)
    {
        foreach (var dir in SearchDirs())
        {
            foreach (var ext in Extensions)
            {
                string path;
                try { path = Path.Combine(dir, name + ext); } catch { continue; }
                if (File.Exists(path)) return path;
            }
        }
        return null;
    }

    /// Whether `path` is something we can start: an existing .exe, .cmd or .bat.
    public static bool IsRunnable(string path)
    {
        try { return File.Exists(path) && Extensions.Contains(Path.GetExtension(path), StringComparer.OrdinalIgnoreCase); }
        catch { return false; }
    }

    /// "~" and %VARIABLES% in a path the user typed.
    public static string Expand(string path)
    {
        var p = Environment.ExpandEnvironmentVariables(path.Trim().Trim('"'));
        if (p == "~" || p.StartsWith("~/") || p.StartsWith("~\\"))
            p = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile) + p[1..];
        return p;
    }

    /// The home folder shown as "~", for display.
    public static string Tilde(string path)
    {
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        return path.StartsWith(home, StringComparison.OrdinalIgnoreCase) ? "~" + path[home.Length..] : path;
    }

    // MARK: Starting

    /// A start configuration for `program` with `args`, with pipes for all three streams,
    /// no window, the full search path, and no trace of an enclosing Claude Code session.
    ///
    /// .cmd / .bat launchers (how npm installs `codex`, `npx`…) are never run through cmd.exe:
    /// it re-parses the command line, so a prompt containing `&` or `"` would be cut up or run as
    /// commands. The launcher is read instead and the node script it points at is started directly.
    /// `within`: a folder the program and whatever its launcher points at must stay inside (an agent's install folder).
    public static ProcessStartInfo StartInfo(string program, IEnumerable<string> args, string cwd, string? within = null)
    {
        var (exe, prefix) = Resolve(program, within);
        var info = new ProcessStartInfo(exe)
        {
            WorkingDirectory = cwd,
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8,
        };
        foreach (var a in prefix) info.ArgumentList.Add(a);
        foreach (var a in args) info.ArgumentList.Add(a);
        info.Environment["PATH"] = SearchPath();
        // Don't look like a nested Claude Code session if launched from one.
        info.Environment.Remove("CLAUDECODE");
        info.Environment.Remove("CLAUDE_CODE_ENTRYPOINT");
        return info;
    }

    /// The real program behind `program`, and the arguments that have to come first.
    public static (string Exe, string[] Prefix) Resolve(string program, string? within = null)
    {
        if (within != null && !IsInside(program, within))
            throw new InvalidOperationException($"{Path.GetFileName(program)} is outside its install folder.");
        var ext = Path.GetExtension(program);
        if (!ext.Equals(".cmd", StringComparison.OrdinalIgnoreCase) && !ext.Equals(".bat", StringComparison.OrdinalIgnoreCase))
            return (program, []);

        var dir = Path.GetDirectoryName(Path.GetFullPath(program))!;
        var name = Path.GetFileNameWithoutExtension(program).ToLowerInvariant();
        var besideNode = Path.Combine(dir, "node.exe");
        string? Node() => File.Exists(besideNode) && (within == null || IsInside(besideNode, within)) ? besideNode : WhichExe("node");

        // node's own npm / npx launchers.
        if (name is "npx" or "npm")
        {
            var cli = Path.Combine(dir, "node_modules", "npm", "bin", $"{name}-cli.js");
            if (within == null && File.Exists(cli) && Node() is { } node) return (node, [cli]);
        }

        // Launchers npm writes for a package's commands: `"%dp0%\node_modules\pkg\bin\cli.js" %*`.
        string text;
        try { text = File.ReadAllText(program); } catch { text = ""; }
        foreach (var m in ShimTarget().Matches(text).Reverse())
        {
            var target = Path.GetFullPath(Path.Combine(dir, m.Groups[1].Value));
            if (!File.Exists(target) || Path.GetFileName(target).Equals("node.exe", StringComparison.OrdinalIgnoreCase)) continue;
            if (within != null && !IsInside(target, within)) continue;
            if (target.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) return (target, []);
            if (Node() is { } node) return (node, [target]);
        }
        throw new InvalidOperationException(
            $"QuickSnap can't start {Path.GetFileName(program)} directly. Point it at the program's .exe instead.");
    }

    /// Whether `path` is inside `folder`, with no link or junction on the way that could lead out of it.
    public static bool IsInside(string path, string folder)
    {
        try
        {
            var root = Path.TrimEndingDirectorySeparator(Path.GetFullPath(folder)) + Path.DirectorySeparatorChar;
            var full = Path.GetFullPath(path);
            if (!full.StartsWith(root, StringComparison.OrdinalIgnoreCase)) return false;
            for (var p = full; p.Length > root.Length; p = Path.GetDirectoryName(p)!)
                if (File.GetAttributes(p).HasFlag(FileAttributes.ReparsePoint)) return false;
            return true;
        }
        catch { return false; }
    }

    private static string? WhichExe(string name) =>
        SearchDirs().Select(d => Path.Combine(d, name + ".exe")).FirstOrDefault(File.Exists);

    [GeneratedRegex(@"""%(?:~dp0|dp0%)\\([^""%]+\.(?:js|cjs|mjs|exe))""", RegexOptions.IgnoreCase)]
    private static partial Regex ShimTarget();

    /// Stops a process and everything it started (the CLIs are often node launching the real program).
    public static void Kill(Process p)
    {
        try { if (!p.HasExited) p.Kill(entireProcessTree: true); } catch { }
    }

    public static void OpenURL(string url)
    {
        if (!url.StartsWith("https://", StringComparison.OrdinalIgnoreCase) && !url.StartsWith("http://", StringComparison.OrdinalIgnoreCase)) return;
        try { Process.Start(new ProcessStartInfo(url) { UseShellExecute = true }); } catch { }
    }

    /// Opens a file or folder with whatever Windows opens it with.
    public static void Open(string path)
    {
        try { Process.Start(new ProcessStartInfo(path) { UseShellExecute = true }); } catch { }
    }

    public static void RevealInExplorer(string path)
    {
        try
        {
            var info = new ProcessStartInfo("explorer.exe") { UseShellExecute = false };
            info.Arguments = $"/select,\"{path}\""; // explorer wants exactly this form
            Process.Start(info);
        }
        catch { }
    }

    public static void OpenTerminal()
    {
        try
        {
            var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            Process.Start(new ProcessStartInfo("powershell.exe") { UseShellExecute = true, WorkingDirectory = home });
        }
        catch { }
    }
}
