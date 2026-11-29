using System.Diagnostics;
using System.IO;
using System.Net.Http;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace QuickSnap;

/// In-app updates.
///
/// Windows releases are GitHub Releases tagged windows-vX.Y.Z (release-windows.yml). A while after
/// launch, and then once a day, this asks GitHub for the newest one. When it's newer than this
/// build, the tray icon says so once and the tray menu offers it. Installing downloads that
/// release's QuickSnap-Setup-<arch>.exe, checks it against the release's SHA256SUMS, runs it
/// silently and quits: the installer replaces the files and starts QuickSnap again.
///
/// Only installed copies update themselves. One run from the zip (no uninstaller next to it)
/// opens the release page instead.
///
/// To try an update, point the app at another list of releases (the shape of GitHub's
/// /repos/{owner}/{repo}/releases response): set QUICKSNAP_UPDATE_FEED to its URL.
sealed partial class Updater
{
    public sealed record Release(Version Version, string Page, string Setup, string? Checksums);

    private const string ReleasesUrl = "https://api.github.com/repos/peterjarian/quicksnap/releases?per_page=30";
    private static readonly TimeSpan FirstCheck = TimeSpan.FromMinutes(1), Interval = TimeSpan.FromHours(24);

    private static readonly HttpClient Http = MakeClient();
    private readonly System.Windows.Threading.DispatcherTimer timer = new();

    /// A newer release than this build, once a check found one.
    public Release? Available { get; private set; }
    public bool Installing { get; private set; }

    /// Called on the UI thread when a background check finds a version it hasn't announced yet.
    public Action<Release>? Found;

    public static Version Current =>
        typeof(Updater).Assembly.GetName().Version is { } v ? new Version(v.Major, v.Minor, Math.Max(v.Build, 0)) : new Version(0, 0, 0);

    /// Installed by the installer, rather than unzipped somewhere: only then can it update itself.
    public static bool IsInstalled => File.Exists(Path.Combine(AppContext.BaseDirectory, "unins000.exe"));

    private static string Arch => RuntimeInformation.ProcessArchitecture == Architecture.Arm64 ? "arm64" : "x64";

    public void Start()
    {
        timer.Interval = FirstCheck;
        timer.Tick += async (_, _) =>
        {
            if (timer.Interval == FirstCheck && !Installing) DeleteDownloads();
            timer.Interval = Interval;
            var announced = Available?.Version;
            await Check();
            if (Available is { } r && r.Version != announced) Found?.Invoke(r);
        };
        timer.Start();
    }

    /// Asks GitHub for the newest Windows release. Returns it when it's newer than this build,
    /// null when this is the newest; throws when GitHub can't be reached.
    public async Task<Release?> CheckNow()
    {
        var releases = await Fetch();
        Available = Newest(releases) is { } r && r.Version > Current ? r : null;
        return Available;
    }

    private async Task Check()
    {
        try { await CheckNow(); }
        catch (Exception e) { Log.Write($"Update check failed: {e.Message}"); }
    }

    private static async Task<JsonArray> Fetch()
    {
        var url = Environment.GetEnvironmentVariable("QUICKSNAP_UPDATE_FEED") is { Length: > 0 } feed ? feed : ReleasesUrl;
        var text = await Http.GetStringAsync(url);
        return JsonNode.Parse(text) as JsonArray ?? throw new InvalidDataException("The list of releases isn't a JSON array.");
    }

    /// The newest published windows-vX.Y.Z release that has an installer for this architecture.
    private static Release? Newest(JsonArray releases)
    {
        Release? newest = null;
        foreach (var node in releases)
        {
            if (node.Obj() is not { } r || r["draft"].Bool() == true || r["prerelease"].Bool() == true) continue;
            if (TagVersion().Match(r["tag_name"].Str() ?? "") is not { Success: true } m) continue;
            var version = new Version(int.Parse(m.Groups[1].Value), int.Parse(m.Groups[2].Value), int.Parse(m.Groups[3].Value));
            if (newest != null && version <= newest.Version) continue;
            string? setup = null, sums = null;
            foreach (var a in r["assets"].Arr() ?? [])
            {
                var name = a?["name"].Str();
                var link = a?["browser_download_url"].Str();
                if (name == $"QuickSnap-Setup-{Arch}.exe") setup = link;
                else if (name == "SHA256SUMS") sums = link;
            }
            if (setup == null) continue;
            newest = new Release(version, r["html_url"].Str() ?? $"https://github.com/peterjarian/quicksnap/releases/tag/{m.Value}", setup, sums);
        }
        return newest;
    }

    [GeneratedRegex(@"^windows-v(\d+)\.(\d+)\.(\d+)$")]
    private static partial Regex TagVersion();

    /// Downloads the installer, checks it, starts it and quits. Copies that weren't installed
    /// open the release page instead. Errors are thrown, for the caller to show.
    public async Task Install(Release release)
    {
        if (!IsInstalled)
        {
            Shell.OpenURL(release.Page);
            return;
        }
        if (Installing) return;
        Installing = true;
        try
        {
            var dir = DownloadsFolder;
            Directory.CreateDirectory(dir);
            var setup = Path.Combine(dir, $"QuickSnap-Setup-{Arch}-{release.Version}.exe");
            await Download(release.Setup, setup);
            await Verify(release, setup);
            Log.Write($"Installing QuickSnap {release.Version} from {setup}");
            // Quits first (saving a recording in progress), then starts the installer. /VERYSILENT:
            // no wizard. Its [Run] entry starts the new version when it's done.
            App.Controller?.Quit(() =>
                Process.Start(new ProcessStartInfo(setup, "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-") { UseShellExecute = false }));
        }
        finally
        {
            Installing = false;
        }
    }

    private static string DownloadsFolder => Path.Combine(Path.GetTempPath(), "QuickSnap Update");

    /// The installer of an update that has been installed by now (it's about 50 MB). Not right at
    /// launch: the installer that just started this copy may still be running from there.
    private static void DeleteDownloads()
    {
        try { if (Directory.Exists(DownloadsFolder)) Directory.Delete(DownloadsFolder, recursive: true); }
        catch (Exception e) { Log.Write($"Couldn't delete old update downloads: {e.Message}"); }
    }

    private static async Task Download(string url, string path)
    {
        using var response = await Http.GetAsync(url, HttpCompletionOption.ResponseHeadersRead);
        response.EnsureSuccessStatusCode();
        await using var file = File.Create(path);
        await response.Content.CopyToAsync(file);
    }

    /// Against the release's SHA256SUMS, so a broken or swapped download never runs.
    private static async Task Verify(Release release, string path)
    {
        if (release.Checksums == null) throw new InvalidDataException("The release has no checksums to check the download against.");
        var sums = await Http.GetStringAsync(release.Checksums);
        var name = Path.GetFileName(new Uri(release.Setup).LocalPath);
        var expected = sums.Split('\n')
            .Select(line => line.Trim().Split((char[])[' ', '*'], 2, StringSplitOptions.RemoveEmptyEntries))
            .FirstOrDefault(p => p.Length == 2 && p[1].Trim().TrimStart('*') == name)?[0];
        if (expected == null) throw new InvalidDataException($"The release's checksums don't list {name}.");
        await using var file = File.OpenRead(path);
        var actual = Convert.ToHexStringLower(await SHA256.HashDataAsync(file));
        if (!string.Equals(actual, expected, StringComparison.OrdinalIgnoreCase))
        {
            file.Close();
            File.Delete(path);
            throw new InvalidDataException("The download didn't match its checksum.");
        }
    }

    private static HttpClient MakeClient()
    {
        var client = new HttpClient { Timeout = TimeSpan.FromMinutes(10) };
        // GitHub's API refuses requests without a User-Agent.
        client.DefaultRequestHeaders.UserAgent.ParseAdd($"QuickSnap/{Current}");
        return client;
    }
}
