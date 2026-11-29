using System.Diagnostics;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;

namespace QuickSnap;

/// Finds and runs ffmpeg for the AI-edit MCP server's `ffmpeg` tool.
///
/// ffmpeg is never run through a shell. The model only supplies a filtergraph and extra
/// output options; QuickSnap adds the input, the output path and the safety flags, and
/// checks every argument so files stay inside the session folder.
static partial class FFmpeg
{
    public sealed class Failure(string message) : Exception(message);

    // MARK: Locating

    /// An `ffmpeg.exe` next to quicksnap.exe first, then the search path.
    public static string? Locate()
    {
        var bundled = Path.Combine(AppContext.BaseDirectory, "ffmpeg.exe");
        if (File.Exists(bundled)) return bundled;
        return Shell.SearchDirs().Select(d => Path.Combine(d, "ffmpeg.exe")).FirstOrDefault(File.Exists);
    }

    // MARK: Argument checks

    /// Options the model may not pass: we set them, or they read/write files we don't control.
    private static readonly HashSet<string> BannedOptions =
    [
        "-i", "-y", "-n", "-nostdin", "-stdin", "-filter_complex_script", "-filter_script", "-/filter_complex",
        "-attach", "-dump_attachment", "-protocol_whitelist", "-protocol_blacklist", "-safe", "-progress",
        "-vstats_file", "-passlogfile", "-report", "-sdp_file", "-init_hw_device", "-filter_hw_device",
    ];

    /// Protocols that reach outside the session folder (`pipe:1` would write over our MCP stdout).
    [GeneratedRegex(@"(^|[^A-Za-z0-9_])(pipe|fd|tcp|udp|rtp|srtp?|https?|rtmp\w*|ftp|sftp|tls|unix|concatf?|subfile|data|crypto|cache|async|file|gopher|icecast|mmsh|mmst|zmq|ipfs|ipns|smb|libssh|bluray|android_content|tee):", RegexOptions.IgnoreCase)]
    private static partial Regex ProtocolPattern();

    /// A path value that starts at / or ~, e.g. `fontfile=/etc/x` or `'~/x'`.
    [GeneratedRegex(@"(^|[=:'"",;\[\s])\s*[/~]")]
    private static partial Regex AbsolutePattern();

    /// A drive (`C:\x`, `C:/x`, or `C\:/x` as filters write it) or a network path (`\\server\x`).
    [GeneratedRegex(@"(^|[^A-Za-z0-9_])[A-Za-z]\\?:[\\/]|\\\\")]
    private static partial Regex WindowsPathPattern();

    /// A drive without a slash (`C:x` is a file in that drive's current folder), as an argument or quoted / escaped inside a filter.
    [GeneratedRegex(@"^[A-Za-z]:")]
    private static partial Regex DriveArgumentPattern();

    [GeneratedRegex(@"['""][A-Za-z]:|(^|[^A-Za-z0-9_])[A-Za-z]\\:")]
    private static partial Regex DriveInFilterPattern();

    /// Windows' device names, which are "files" in every folder (`NUL`, `CON.png`, `COM1`…).
    [GeneratedRegex(@"(^|[\\/:=])\s*(CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|COM[0-9¹²³]|LPT[0-9¹²³])\s*(\.[^\\/]*)?$", RegexOptions.IgnoreCase)]
    private static partial Regex DeviceNamePattern();

    /// Filters that open files or streams by themselves.
    [GeneratedRegex(@"(^|[^A-Za-z0-9_])a?movie\s*=")]
    private static partial Regex FileFilterPattern();

    /// `filter`: `s` is a filtergraph, where a single backslash is an escape rather than a path.
    public static void Check(string s, bool filter = false)
    {
        if (s.Contains("..")) throw new Failure($"`..` isn't allowed: files must stay in the working folder ({s}).");
        if (s.Contains("://") || ProtocolPattern().IsMatch(s))
            throw new Failure($"URLs and protocols aren't allowed; only the current file is available ({s}).");
        // An argument can itself be a filtergraph (the value of -vf), so those get both sets of checks.
        var rooted = DriveInFilterPattern().IsMatch(s) || (!filter && (s.StartsWith('\\') || DriveArgumentPattern().IsMatch(s) || IsRooted(s)));
        if (AbsolutePattern().IsMatch(s) || WindowsPathPattern().IsMatch(s) || rooted)
            throw new Failure($"Absolute paths aren't allowed ({s}).");
        if (!filter && !s.StartsWith('-') && DeviceNamePattern().IsMatch(s))
            throw new Failure($"Device names aren't allowed ({s}).");
        if (FileFilterPattern().IsMatch(s)) throw new Failure("The movie/amovie filters aren't allowed; there's only one input.");
        if (BannedOptions.Contains(s.ToLowerInvariant()) || s.StartsWith("-/"))
            throw new Failure($"{s} isn't allowed; QuickSnap sets the input, output and these flags itself.");
    }

    private static bool IsRooted(string s)
    {
        try { return Path.IsPathRooted(s); } catch { return true; }
    }

    // MARK: Running

    /// Video encoder settings appended when the model doesn't choose a codec itself.
    public static string[] DefaultVideoCodec(string ffmpeg)
    {
        var encoders = "";
        try { encoders = Run(ffmpeg, ["-hide_banner", "-encoders"], Path.GetTempPath(), timeout: 10, captureStdout: true).Stdout; } catch { }
        if (encoders.Contains(" libx264 "))
            return ["-c:v", "libx264", "-preset", "veryfast", "-crf", "18", "-pix_fmt", "yuv420p"];
        if (encoders.Contains(" libopenh264 "))
            return ["-c:v", "libopenh264", "-b:v", "12M", "-pix_fmt", "yuv420p"];
        // LGPL builds have no libx264; Windows' own H.264 encoder (Media Foundation) is always there.
        return ["-c:v", "h264_mf", "-b:v", "12M", "-pix_fmt", "yuv420p"];
    }

    /// Builds the full argument list (`videoCodec` non-null for video sessions) for one edit: `-i input [-filter_complex filter] args... output`.
    public static List<string> EditArguments(string input, string output, string? filter, IReadOnlyList<string> args, string[]? videoCodec)
    {
        if (filter != null) Check(filter, filter: true);
        foreach (var a in args) Check(a);
        List<string> o = ["-hide_banner", "-nostdin", "-y", "-loglevel", "error", "-protocol_whitelist", "file", "-i", input];
        if (!string.IsNullOrWhiteSpace(filter)) o.AddRange(["-filter_complex", filter]);
        o.AddRange(args);
        var lower = args.Select(a => a.ToLowerInvariant()).ToHashSet();
        if (videoCodec != null)
        {
            if (!lower.Overlaps(["-c", "-codec", "-c:v", "-vcodec", "-codec:v"])) o.AddRange(videoCodec);
            if (!lower.Overlaps(["-c", "-codec", "-c:a", "-acodec", "-codec:a", "-an"])) o.AddRange(["-c:a", "aac"]);
            if (!lower.Contains("-movflags")) o.AddRange(["-movflags", "+faststart"]);
        }
        else if (!lower.Overlaps(["-frames:v", "-vframes", "-frames"]))
        {
            o.AddRange(["-frames:v", "1", "-update", "1"]);
        }
        o.Add(output);
        return o;
    }

    public readonly record struct Result(int Status, string Stderr, string Stdout, bool TimedOut);

    /// Runs ffmpeg directly (no shell) in `cwd`, killing it after `timeout` seconds.
    public static Result Run(string binary, IEnumerable<string> args, string cwd, double timeout = 90, bool captureStdout = false)
    {
        var info = new ProcessStartInfo(binary)
        {
            WorkingDirectory = cwd,
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            // Never let ffmpeg write to our stdout: that's the MCP channel.
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8,
        };
        foreach (var a in args) info.ArgumentList.Add(a);
        var system = Environment.GetFolderPath(Environment.SpecialFolder.System);
        var windows = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
        info.Environment.Clear();
        info.Environment["PATH"] = system;
        info.Environment["SystemRoot"] = windows;
        info.Environment["USERPROFILE"] = cwd;
        info.Environment["TEMP"] = cwd;
        info.Environment["TMP"] = cwd;

        using var p = new Process { StartInfo = info };
        try { p.Start(); } catch (Exception e) { throw new Failure($"Couldn't start ffmpeg: {e.Message}"); }
        p.StandardInput.Close();
        // Both streams are always drained, so ffmpeg never blocks on a full pipe, but only a
        // bounded part is kept: the end of stderr, and the start of stdout when it's wanted.
        var err = Drain(p.StandardError, keepLast: 64 * 1024, keepFirst: 0);
        var stdout = Drain(p.StandardOutput, keepLast: 0, keepFirst: captureStdout ? 1024 * 1024 : 0);
        var timedOut = !p.WaitForExit(TimeSpan.FromSeconds(timeout));
        if (timedOut) Shell.Kill(p);
        var exited = p.WaitForExit(TimeSpan.FromSeconds(10)); // never hang on one that won't die
        Task.WaitAll([err, stdout], TimeSpan.FromSeconds(5));
        return new Result(exited ? p.ExitCode : -1, err.IsCompletedSuccessfully ? err.Result : "",
                          stdout.IsCompletedSuccessfully ? stdout.Result : "", timedOut);
    }

    private static async Task<string> Drain(StreamReader reader, int keepLast, int keepFirst)
    {
        var kept = new StringBuilder();
        var buffer = new char[8192];
        try
        {
            int n;
            while ((n = await reader.ReadAsync(buffer).ConfigureAwait(false)) > 0)
            {
                if (keepFirst > 0)
                {
                    if (kept.Length < keepFirst) kept.Append(buffer, 0, Math.Min(n, keepFirst - kept.Length));
                }
                else if (keepLast > 0)
                {
                    kept.Append(buffer, 0, n);
                    if (kept.Length > keepLast * 2) kept.Remove(0, kept.Length - keepLast);
                }
            }
        }
        catch { }
        return kept.ToString();
    }

    /// The last few meaningful lines of ffmpeg's stderr, for a tool error.
    public static string Tail(string stderr, int lines = 8) =>
        string.Join('\n', stderr.Split('\n').Select(l => l.Trim()).Where(l => l.Length > 0).TakeLast(lines));
}
