using System.Diagnostics;
using System.Formats.Tar;
using System.IO;
using System.IO.Compression;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using System.Threading.Channels;

namespace QuickSnap;

/// The command that starts an ACP agent (it then speaks JSON-RPC over stdio).
/// `Version`: the installed version, for binary agents (may be older than the registry's).
/// `Root`: the install folder a downloaded agent has to stay inside, launchers included.
/// `NpxFolder`: for an npx agent in QuickSnap's own cache, the folder npx installs it in. While
/// this launch runs, setup leaves that folder alone (`NpxActivity`).
sealed record ACPLaunch(string Executable, IReadOnlyList<string> Args, IReadOnlyDictionary<string, string> Env, string? Version = null, string? Root = null, string? NpxFolder = null);

// MARK: Installing and launching registry agents

static class ACPInstaller
{
    public static string AgentsDir => Path.Combine(ACPRegistry.SupportDir, "Agents");
    /// npm's cache for agents that run with npx.
    public static string NpmCache => Path.Combine(ACPRegistry.SupportDir, "npm-cache");

    /// Registry ids and versions become folder names, so they must be one plain path component.
    public static bool IsSafeComponent(string s) =>
        s.Length > 0 && s != "." && s != ".." && !s.Contains("..") && !s.EndsWith('.')
        && s.All(c => char.IsAsciiLetterOrDigit(c) || "._-+".Contains(c));

    private static string? AgentDir(ACPAgent a) => IsSafeComponent(a.Id) ? Path.Combine(AgentsDir, a.Id) : null;

    public static string? InstallDir(ACPAgent a) =>
        AgentDir(a) is { } dir && IsSafeComponent(a.Version) ? Path.Combine(dir, a.Version) : null;

    /// `cmd` inside `dir`, or null if it would point outside it (`..`, absolute paths, links out).
    private static string? Command(string cmd, string dir)
    {
        var c = cmd.Replace('/', '\\');
        if (c.StartsWith(".\\")) c = c[2..];
        if (c.Length == 0 || Path.IsPathRooted(c) || c.Contains(':')) return null;
        var root = Path.GetFullPath(dir) + Path.DirectorySeparatorChar;
        var full = Path.GetFullPath(Path.Combine(root, c));
        if (!full.StartsWith(root, StringComparison.OrdinalIgnoreCase)) return null;
        // A link or junction on the way could still lead outside.
        for (var p = full; p.Length > root.Length; p = Path.GetDirectoryName(p)!)
        {
            try { if (new FileInfo(p).LinkTarget != null) return null; } catch { return null; }
        }
        return full;
    }

    /// What an install recorded about how to start it, so a newer registry version
    /// doesn't make an already-installed agent look missing.
    private sealed record Installed(string Cmd, List<string> Args, Dictionary<string, string> Env);

    private const string LaunchFile = ".quicksnap-launch.json";

    /// The tool a package agent needs (`npx` / `uvx`), or null for binaries.
    public static string? Runner(ACPAgent a) => a.RunMethod switch
    {
        ACPAgent.Method.Npx => "npx",
        ACPAgent.Method.Uvx => "uvx",
        _ => null,
    };

    /// Ready to launch without a download (binary already installed, or npx/uvx on PATH).
    public static bool IsInstalled(ACPAgent a)
    {
        try { Launch(a); return true; } catch { return false; }
    }

    public static ACPLaunch Launch(ACPAgent a)
    {
        switch (a.RunMethod)
        {
            case ACPAgent.Method.Binary:
                // The registry's current version, else any version installed earlier.
                var candidates = new List<string>();
                if (InstallDir(a) is { } current) candidates.Add(current);
                if (AgentDir(a) is { } root && Directory.Exists(root))
                {
                    candidates.AddRange(new DirectoryInfo(root).GetDirectories()
                        .Where(d => !d.Name.StartsWith('.'))
                        .OrderByDescending(d => d.LastWriteTimeUtc)
                        .Select(d => d.FullName));
                }
                foreach (var dir in candidates)
                {
                    try
                    {
                        var info = JsonSerializer.Deserialize<Installed>(File.ReadAllText(Path.Combine(dir, LaunchFile)));
                        if (info != null && Command(info.Cmd, dir) is { } bin && Shell.IsRunnable(bin))
                            return new ACPLaunch(bin, info.Args ?? [], info.Env ?? [], Path.GetFileName(dir), Root: dir);
                    }
                    catch { }
                }
                throw new AIError(AIError.Kind.CliNotFound, AIProvider.Acp(a.Id));
            case ACPAgent.Method.Npx n:
                var npx = Shell.Which("npx") ?? throw new AIError(AIError.Kind.CliNotFound, AIProvider.Acp(a.Id));
                // A cache of QuickSnap's own (unless the agent picks one): nothing else installs
                // there, so setup can safely clear a download that was cut off.
                var download = NpxDownload.For(n.Package);
                var env = new Dictionary<string, string>(n.Package.Env ?? [], StringComparer.OrdinalIgnoreCase);
                if (download.Owned) env["npm_config_cache"] = NpmCache;
                return new ACPLaunch(npx, ["-y", n.Package.Name, .. n.Package.Args ?? []], env,
                                     NpxFolder: download.Owned ? download.Folder : null);
            case ACPAgent.Method.Uvx u:
                var uvx = Shell.Which("uvx") ?? throw new AIError(AIError.Kind.CliNotFound, AIProvider.Acp(a.Id));
                return new ACPLaunch(uvx, [u.Package.Name, .. u.Package.Args ?? []], u.Package.Env ?? []);
            default:
                throw AIError.Failed($"{a.Name} doesn't support Windows.");
        }
    }

    /// Downloads, verifies and unpacks a binary agent. Package agents need no install step.
    /// The new version is checked in a staging folder first; older versions are only removed
    /// once it's in place.
    public static async Task Install(ACPAgent a, Action<double> progress, CancellationToken cancel)
    {
        if (a.RunMethod is not ACPAgent.Method.Binary { Target: var t }) return;
        if (!Uri.TryCreate(t.Archive, UriKind.Absolute, out var url) || url.Scheme != "https")
            throw AIError.Failed($"Bad download link for {a.Name}.");
        var dest = InstallDir(a) ?? throw AIError.Failed($"{a.Name} has an invalid registry entry.");
        Directory.CreateDirectory(AgentsDir);
        var staging = Path.Combine(AgentsDir, $".staging-{Guid.NewGuid():N}");
        Directory.CreateDirectory(staging);
        try
        {
            var archive = Path.Combine(staging, "download");
            await Download(url, archive, progress, cancel);
            cancel.ThrowIfCancellationRequested();

            if (t.Sha256?.ToLowerInvariant() is { } expected)
            {
                await using var file = File.OpenRead(archive);
                var actual = Convert.ToHexStringLower(await SHA256.HashDataAsync(file, cancel));
                if (actual != expected) throw AIError.Failed($"{a.Name}'s download didn't match its checksum.");
            }

            var o = Path.Combine(staging, "out");
            Directory.CreateDirectory(o);
            var name = Path.GetFileName(url.AbsolutePath).ToLowerInvariant();
            try
            {
                // Both refuse entries that would land outside the folder.
                if (name.EndsWith(".zip")) ZipFile.ExtractToDirectory(archive, o);
                else if (name.EndsWith(".tar.gz") || name.EndsWith(".tgz"))
                {
                    await using var file = File.OpenRead(archive);
                    await using var gzip = new GZipStream(file, CompressionMode.Decompress);
                    await TarFile.ExtractToDirectoryAsync(gzip, o, overwriteFiles: true, cancel);
                }
                else if (name.EndsWith(".tar"))
                    await TarFile.ExtractToDirectoryAsync(archive, o, overwriteFiles: true, cancel);
                else if (new[] { ".tar.bz2", ".tbz2", ".tar.xz", ".txz" }.Any(name.EndsWith))
                    await Unpack(archive, o, cancel);
                else
                {
                    var target = Command(t.Cmd, o) ?? throw AIError.Failed($"{a.Name} has an invalid registry entry.");
                    Directory.CreateDirectory(Path.GetDirectoryName(target)!);
                    File.Move(archive, target);
                }
            }
            catch (Exception e) when (e is InvalidDataException or IOException or UnauthorizedAccessException)
            {
                throw AIError.Failed("Couldn't unpack the download.");
            }

            var bin = Command(t.Cmd, o);
            if (bin == null || !File.Exists(bin)) throw AIError.Failed($"{a.Name}'s download doesn't contain {t.Cmd}.");
            if (!Shell.IsRunnable(bin)) throw AIError.Failed($"{a.Name}'s download doesn't contain a program at {t.Cmd}.");
            var info = new Installed(t.Cmd, t.Args ?? [], t.Env ?? []);
            await File.WriteAllTextAsync(Path.Combine(o, LaunchFile), JsonSerializer.Serialize(info), cancel);
            cancel.ThrowIfCancellationRequested();

            Directory.CreateDirectory(Path.GetDirectoryName(dest)!);
            if (Directory.Exists(dest)) Directory.Delete(dest, recursive: true);
            Directory.Move(o, dest);
            foreach (var old in Directory.GetDirectories(Path.GetDirectoryName(dest)!))
            {
                if (Path.GetFileName(old) == Path.GetFileName(dest)) continue;
                try { Directory.Delete(old, recursive: true); } catch { }
            }
        }
        finally
        {
            try { Directory.Delete(staging, recursive: true); } catch { }
        }
    }

    public static void Uninstall(ACPAgent a)
    {
        try { if (AgentDir(a) is { } dir) Directory.Delete(dir, recursive: true); } catch { }
    }

    private static async Task Download(Uri url, string dest, Action<double> progress, CancellationToken cancel)
    {
        using var response = await ACPRegistry.Http.GetAsync(url, HttpCompletionOption.ResponseHeadersRead, cancel);
        if ((int)response.StatusCode != 200) throw AIError.Failed($"Download failed (HTTP {(int)response.StatusCode}).");
        var expected = response.Content.Headers.ContentLength ?? 0;
        await using var input = await response.Content.ReadAsStreamAsync(cancel);
        await using var output = File.Create(dest);
        var buffer = new byte[1 << 16];
        long written = 0;
        int n;
        while ((n = await input.ReadAsync(buffer, cancel)) > 0)
        {
            await output.WriteAsync(buffer.AsMemory(0, n), cancel);
            written += n;
            if (expected > 0) progress((double)written / expected);
        }
    }

    /// Windows' own tar (bsdtar), for the formats .NET can't read. It refuses absolute paths and `..` entries.
    private static async Task Unpack(string archive, string dest, CancellationToken cancel)
    {
        var tar = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "tar.exe");
        var info = new ProcessStartInfo(tar) { UseShellExecute = false, CreateNoWindow = true };
        foreach (var a in new[] { "-xf", archive, "-C", dest }) info.ArgumentList.Add(a);
        using var p = Process.Start(info) ?? throw AIError.Failed("Couldn't unpack the download.");
        try { await p.WaitForExitAsync(cancel); } catch { Shell.Kill(p); throw; }
        if (p.ExitCode != 0) throw AIError.Failed("Couldn't unpack the download.");
    }
}

// MARK: JSON-RPC connection

/// One running ACP agent process, talking newline-delimited JSON-RPC 2.0 over stdio.
sealed class ACPConnection : IDisposable
{
    public sealed class RPCError(int code, string message) : Exception(message)
    {
        public int Code { get; } = code;
        public bool IsAuthRequired => Code == -32000 || Message.Contains("auth", StringComparison.OrdinalIgnoreCase);
    }

    public sealed class Timeout : Exception;

    private readonly Process process;
    private readonly Lock gate = new();
    /// Writes go through one queue, so a stalled agent never blocks the caller.
    private readonly Channel<(byte[] Data, int? Request)> writes = Channel.CreateUnbounded<(byte[], int?)>();
    private readonly Dictionary<int, TaskCompletionSource<JsonObject>> pending = [];
    private readonly StringBuilder stderrTail = new();
    private int nextID = 1;
    private string? closedReason;

    /// Notifications from the agent (`session/update`), on a background thread.
    public Action<string, JsonObject>? OnNotification;
    /// Requests from the agent (`session/request_permission`…). Return the result, or null for "method not found".
    public Func<string, JsonObject, JsonObject?>? OnRequest;

    public ACPConnection(ACPLaunch launch, string cwd)
    {
        if (launch.NpxFolder is { } npxFolder) NpxActivity.Begin(npxFolder);
        try
        {
            var info = Shell.StartInfo(launch.Executable, launch.Args, cwd, launch.Root);
            foreach (var (k, v) in launch.Env) info.Environment[k] = v;
            info.StandardInputEncoding = new UTF8Encoding(false);
            process = Process.Start(info) ?? throw new InvalidOperationException("no process");
        }
        catch (Exception e)
        {
            if (launch.NpxFolder is { } f) NpxActivity.End(f);
            throw AIError.Failed($"Couldn't start {launch.Executable}: {e.Message}");
        }
        if (launch.NpxFolder is { } folder)
        {
            var started = process;
            _ = Task.Run(async () =>
            {
                try { await started.WaitForExitAsync(); } catch { }
                finally { NpxActivity.End(folder); }
            });
        }
        _ = Task.Run(ReadLoop);
        _ = Task.Run(ErrorLoop);
        _ = Task.Run(WriteLoop);
    }

    public void Dispose() => Close();

    private int closed;

    public void Close()
    {
        if (Interlocked.Exchange(ref closed, 1) != 0) return;
        ShutDown("was stopped");
        writes.Writer.TryComplete();
        Shell.Kill(process);
        // Release the process and its pipes once it's really gone (the loops end with it).
        _ = Task.Run(() =>
        {
            try { if (process.WaitForExit(30000)) process.Dispose(); } catch { }
        });
    }

    /// The last few lines the agent wrote to stderr, for error messages.
    public string StderrSummary
    {
        get
        {
            string text;
            lock (gate) text = stderrTail.ToString();
            return string.Join(' ', text.Split('\n', StringSplitOptions.RemoveEmptyEntries).TakeLast(3)).Trim();
        }
    }

    /// Sends a request and waits for its reply. Throws `Timeout`, `OperationCanceledException` if
    /// cancelled, or `RPCError` (including when the agent goes away).
    public async Task<JsonObject> Request(string method, JsonObject parameters, double timeout, CancellationToken cancel = default)
    {
        var tcs = new TaskCompletionSource<JsonObject>(TaskCreationOptions.RunContinuationsAsynchronously);
        int id;
        lock (gate)
        {
            if (closedReason != null) throw new RPCError(-1, $"The agent {closedReason}.");
            id = nextID++;
            pending[id] = tcs;
        }
        Send(new JsonObject { ["jsonrpc"] = "2.0", ["id"] = id, ["method"] = method, ["params"] = parameters }, request: id);
        try
        {
            return await tcs.Task.WaitAsync(TimeSpan.FromSeconds(timeout), cancel);
        }
        catch (TimeoutException)
        {
            throw new Timeout();
        }
        finally
        {
            // Timed out or cancelled: a late reply is ignored, and an unsent request is dropped.
            lock (gate) pending.Remove(id);
        }
    }

    public void Notify(string method, JsonObject parameters) =>
        Send(new JsonObject { ["jsonrpc"] = "2.0", ["method"] = method, ["params"] = parameters });

    /// `request`: the id of a request; it's dropped if it was cancelled or timed out before its turn.
    private void Send(JsonObject obj, int? request = null) =>
        writes.Writer.TryWrite((Encoding.UTF8.GetBytes(Json.Text(obj) + "\n"), request));

    private async Task WriteLoop()
    {
        var stdin = process.StandardInput.BaseStream;
        await foreach (var (data, request) in writes.Reader.ReadAllAsync())
        {
            if (request is { } id)
            {
                lock (gate) if (!pending.ContainsKey(id)) continue;
            }
            try
            {
                await stdin.WriteAsync(data);
                await stdin.FlushAsync();
            }
            catch { } // the agent is gone; the read loop reports it
        }
    }

    private async Task ErrorLoop()
    {
        var buffer = new char[4096];
        try
        {
            int n;
            while ((n = await process.StandardError.ReadAsync(buffer)) > 0)
            {
                lock (gate)
                {
                    stderrTail.Append(buffer, 0, n);
                    if (stderrTail.Length > 8192) stderrTail.Remove(0, stderrTail.Length - 4096);
                }
            }
        }
        catch { }
    }

    private async Task ReadLoop()
    {
        try
        {
            while (await process.StandardOutput.ReadLineAsync() is { } line) Handle(line);
        }
        catch { }
        // Replies it wrote just before exiting have been handled; fail whatever is still waiting.
        var exited = false;
        try { exited = process.WaitForExit(500); } catch { }
        ShutDown(exited ? $"exited (code {process.ExitCode})" : "closed its connection");
    }

    /// Marks the connection closed and fails every waiting request; later requests fail at once.
    private void ShutDown(string why)
    {
        TaskCompletionSource<JsonObject>[] all;
        lock (gate)
        {
            closedReason ??= why;
            all = [.. pending.Values];
            pending.Clear();
        }
        if (all.Length == 0) return;
        Thread.Sleep(100); // let stderr drain so the error says why
        var tail = StderrSummary;
        var message = $"The agent {why}" + (tail.Length == 0 ? "." : $": {tail}");
        foreach (var tcs in all) tcs.TrySetException(new RPCError(-1, message));
    }

    private void Handle(string line)
    {
        if (Environment.GetEnvironmentVariable("QUICKSNAP_ACP_DEBUG") != null)
            Console.Error.WriteLine("ACP <- " + (line.Length > 600 ? line[..600] : line));
        if (Json.ParseObject(line) is not { } msg) return;
        var parameters = msg["params"].Obj() ?? [];
        if (msg["method"].Str() is { } method)
        {
            if (msg["id"] is { } requestID)
            {
                var reply = new JsonObject { ["jsonrpc"] = "2.0", ["id"] = requestID.DeepClone() };
                if (OnRequest?.Invoke(method, parameters) is { } result) reply["result"] = result;
                else reply["error"] = new JsonObject { ["code"] = -32601, ["message"] = $"Method not found: {method}" };
                Send(reply);
            }
            else
            {
                OnNotification?.Invoke(method, parameters);
            }
            return;
        }
        if (msg["id"].Num() is not { } number) return;
        TaskCompletionSource<JsonObject>? tcs;
        lock (gate) pending.Remove((int)number, out tcs);
        if (tcs == null) return;
        if (msg["error"].Obj() is { } err)
        {
            var message = err["message"].Str() ?? "Unknown error";
            if ((err["data"].Obj()?["details"].Str() ?? err["data"].Str()) is { } details) message += $" ({details})";
            tcs.TrySetException(new RPCError((int)(err["code"].Num() ?? 0), message));
        }
        else
        {
            tcs.TrySetResult(msg["result"].Obj() ?? []);
        }
    }
}

// MARK: Setup checks, sign-in and edits

static partial class ACPSession
{
    public sealed record ModelOption(string Id, string Name);

    /// `Type`: "agent" (the agent signs in itself, e.g. in the browser) or "terminal".
    public sealed record AuthMethod(string Id, string Name, string? Description, string Type,
                                    IReadOnlyList<string> Args, IReadOnlyDictionary<string, string> Env);

    public abstract record ProbeResult
    {
        public sealed record Ready(IReadOnlyList<ModelOption> Models, string? Current, string? Version) : ProbeResult;
        public sealed record NeedsAuth(IReadOnlyList<AuthMethod> Methods) : ProbeResult;
        public sealed record Failed(string Message) : ProbeResult;
    }

    private static JsonObject InitializeParams() => new()
    {
        ["protocolVersion"] = 1,
        ["clientCapabilities"] = new JsonObject
        {
            ["fs"] = new JsonObject { ["readTextFile"] = false, ["writeTextFile"] = false },
            ["terminal"] = false,
            ["auth"] = new JsonObject { ["terminal"] = true }, // sign-in methods that run in a terminal are supported
        },
        ["clientInfo"] = new JsonObject { ["name"] = "quicksnap", ["title"] = "QuickSnap", ["version"] = Program.Version },
    };

    private static List<AuthMethod> AuthMethods(JsonObject initResult)
    {
        var list = new List<AuthMethod>();
        foreach (var node in initResult["authMethods"].Arr() ?? [])
        {
            if (node.Obj() is not { } m || m["id"].Str() is not { } id) continue;
            var meta = m["_meta"].Obj()?["terminal-auth"].Obj();
            list.Add(new AuthMethod(id, m["name"].Str() ?? id, m["description"].Str(),
                                    m["type"].Str() ?? (meta != null ? "terminal" : "agent"),
                                    m["args"] is JsonArray ? [.. m["args"].Strings()] : [.. (meta?["args"]).Strings()],
                                    m["env"] is JsonObject ? m["env"].StringMap() : (meta?["env"]).StringMap()));
        }
        return list;
    }

    /// Models the agent offers, from `configOptions` (category "model") or the older `models` field.
    private static (List<ModelOption> Options, string? Current, string? ConfigID) Models(JsonObject session)
    {
        static ModelOption? Option(JsonNode? d) =>
            d.Obj() is { } o && o["value"].Str() is { } v ? new ModelOption(v, o["name"].Str() ?? v) : null;

        foreach (var node in session["configOptions"].Arr() ?? [])
        {
            if (node.Obj() is not { } opt || opt["category"].Str() != "model") continue;
            var list = new List<ModelOption>();
            foreach (var o in opt["options"].Arr() ?? [])
            {
                if (o.Obj()?["options"].Arr() is { } group) list.AddRange(group.Select(Option).OfType<ModelOption>());
                else if (Option(o) is { } m) list.Add(m);
            }
            return (list, opt["currentValue"].Str(), opt["id"].Str());
        }
        if (session["models"].Obj() is { } models)
        {
            var list = new List<ModelOption>();
            foreach (var node in models["availableModels"].Arr() ?? [])
                if (node.Obj() is { } d && d["modelId"].Str() is { } id) list.Add(new ModelOption(id, d["name"].Str() ?? id));
            return (list, models["currentModelId"].Str(), null);
        }
        return ([], null, null);
    }

    private static string ProbeDir()
    {
        var dir = Path.Combine(Path.GetTempPath(), "quicksnap", "acp-probe");
        Directory.CreateDirectory(dir);
        return dir;
    }

    /// Starts the agent and opens a throwaway session, to tell whether it's installed and signed in.
    /// `startTimeout`: how long the agent may take to answer at all (longer while npx downloads it).
    public static async Task<ProbeResult> Probe(ACPAgent agent, CancellationToken cancel, double startTimeout = 240)
    {
        var dir = ProbeDir();
        ACPConnection conn;
        try { conn = new ACPConnection(ACPInstaller.Launch(agent), dir); }
        catch (Exception e) { return new ProbeResult.Failed(e.Message); }
        using (conn)
        {
            try
            {
                // Generous: npx/uvx may download the package on first run.
                var initResult = await conn.Request("initialize", InitializeParams(), startTimeout, cancel);
                var version = initResult["agentInfo"].Obj()?["version"].Str();
                var auth = AuthMethods(initResult);
                try
                {
                    var session = await conn.Request("session/new", new JsonObject { ["cwd"] = dir, ["mcpServers"] = new JsonArray() }, 90, cancel);
                    var m = Models(session);
                    return new ProbeResult.Ready(m.Options, m.Current, version);
                }
                catch (ACPConnection.RPCError e) when (e.IsAuthRequired && auth.Count > 0)
                {
                    return new ProbeResult.NeedsAuth(auth);
                }
            }
            catch (ACPConnection.Timeout)
            {
                return new ProbeResult.Failed($"{agent.Name} didn't answer in time.");
            }
            catch (OperationCanceledException)
            {
                throw;
            }
            catch (Exception e)
            {
                return new ProbeResult.Failed(e.Message);
            }
        }
    }

    /// Starts a sign-in. "terminal" methods open a terminal window and return right away; "agent"
    /// methods let the agent run its own flow (usually a browser) and return when it's done.
    public static async Task Authenticate(ACPAgent agent, AuthMethod method, CancellationToken cancel)
    {
        var launch = ACPInstaller.Launch(agent);
        cancel.ThrowIfCancellationRequested();
        if (method.Type == "terminal")
        {
            OpenInTerminal(launch, method.Args, method.Env, agent.Name);
            return;
        }
        using var conn = new ACPConnection(launch, ProbeDir());
        await conn.Request("initialize", InitializeParams(), 240, cancel);
        await conn.Request("authenticate", new JsonObject { ["methodId"] = method.Id }, 600, cancel);
    }

    [GeneratedRegex("^[A-Za-z_][A-Za-z0-9_]*$")]
    private static partial Regex ValidName();

    /// Reads the launch record QuickSnap wrote next to it and runs it. The script itself is always
    /// the same text: nothing from an agent is ever made part of PowerShell source.
    private const string SignInScript = """
        param([string]$Record)
        $launch = Get-Content -Raw -Encoding UTF8 -LiteralPath $Record | ConvertFrom-Json
        Remove-Item -LiteralPath $Record -ErrorAction SilentlyContinue
        Clear-Host
        Write-Host $launch.banner
        Write-Host ''
        foreach ($variable in $launch.env) { Set-Item -LiteralPath ('Env:' + $variable.name) -Value ([string]$variable.value) }
        $arguments = @($launch.args | ForEach-Object { [string]$_ })
        & ([string]$launch.exe) @arguments
        $status = $LASTEXITCODE
        Write-Host ''
        if ($status -eq 0) { Write-Host 'Signed in. You can close this window.' } else { Write-Host "Sign-in didn't finish (exit $status)." }
        """;

    /// Terminal auth, per the ACP spec: the agent's usual command with the method's args
    /// appended and its env applied, run interactively in a PowerShell window. The exit status is shown.
    private static void OpenInTerminal(ACPLaunch launch, IReadOnlyList<string> args, IReadOnlyDictionary<string, string> env, string title)
    {
        // Variable names come from the agent: only plain identifiers, and never ones that
        // change which program runs, what it loads or which certificates it trusts.
        string[] risky =
        [
            "PATH", "PATHEXT", "COMSPEC", "PSMODULEPATH", "NODE_OPTIONS", "NODE_PATH", "PYTHONPATH", "PYTHONHOME",
            "SSL_CERT_FILE", "SSL_CERT_DIR", "NODE_EXTRA_CA_CERTS", "REQUESTS_CA_BUNDLE", "CURL_CA_BUNDLE",
            "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY",
        ];
        var merged = new Dictionary<string, string>(launch.Env, StringComparer.OrdinalIgnoreCase);
        foreach (var (k, v) in env) merged[k] = v;
        var variables = new JsonArray { new JsonObject { ["name"] = "PATH", ["value"] = Shell.SearchPath() } };
        foreach (var (k, v) in merged.OrderBy(kv => kv.Key, StringComparer.Ordinal))
        {
            if (ValidName().IsMatch(k) && !risky.Contains(k, StringComparer.OrdinalIgnoreCase))
                variables.Add(new JsonObject { ["name"] = k, ["value"] = v });
        }
        // Started through the same resolution as everywhere else, so .cmd launchers never see cmd.exe.
        var (exe, prefix) = Shell.Resolve(launch.Executable, launch.Root);
        string[] words = [.. prefix, .. launch.Args, .. args];
        var record = new JsonObject
        {
            ["banner"] = $"Signing in to {title} for QuickSnap. When it's done, return to QuickSnap and press Check Again.",
            ["exe"] = exe,
            ["args"] = new JsonArray([.. words.Select(w => (JsonNode)w)]),
            ["env"] = variables,
        };
        var name = Path.Combine(Path.GetTempPath(), $"quicksnap-signin-{Guid.NewGuid().ToString("N")[..8]}");
        var bom = new UTF8Encoding(encoderShouldEmitUTF8Identifier: true); // Windows PowerShell reads scripts as ANSI without one
        File.WriteAllText(name + ".json", Json.Text(record), new UTF8Encoding(false));
        File.WriteAllText(name + ".ps1", SignInScript, bom);
        var info = new ProcessStartInfo("powershell.exe") { UseShellExecute = true };
        foreach (var a in new[] { "-NoLogo", "-NoExit", "-ExecutionPolicy", "Bypass", "-File", name + ".ps1", name + ".json" }) info.ArgumentList.Add(a);
        Process.Start(info);
    }

    /// One AI edit through an ACP agent: QuickSnap's MCP server is passed to the session,
    /// tool permissions are granted for QuickSnap's tools only, and the reply text is returned.
    public static async Task<string> Edit(ACPAgent agent, string model, string text, IReadOnlyList<byte[]> jpegs,
                                          string server, IReadOnlyList<string> serverArgs, string dir)
    {
        var provider = AIProvider.Acp(agent.Id);
        using var conn = new ACPConnection(ACPInstaller.Launch(agent), dir);

        var reply = new Reply();
        conn.OnNotification = (method, p) =>
        {
            if (method != "session/update" || p["update"].Obj() is not { } u || u["sessionUpdate"].Str() != "agent_message_chunk"
                || u["content"].Obj() is not { } c || c["type"].Str() != "text" || c["text"].Str() is not { } t) return;
            reply.Append(t, u["messageId"].Str());
        };
        conn.OnRequest = (method, p) =>
            method == "session/request_permission" ? new JsonObject { ["outcome"] = PermissionOutcome(p) } : null;

        try
        {
            var initResult = await conn.Request("initialize", InitializeParams(), 120);
            var images = initResult["agentCapabilities"].Obj()?["promptCapabilities"].Obj()?["image"].Bool() == true;

            var mcp = new JsonObject
            {
                ["name"] = "quicksnap", ["command"] = server,
                ["args"] = new JsonArray([.. serverArgs.Select(a => (JsonNode)a)]), ["env"] = new JsonArray(),
            };
            JsonObject session;
            try
            {
                session = await conn.Request("session/new", new JsonObject { ["cwd"] = dir, ["mcpServers"] = new JsonArray(mcp) }, 60);
            }
            catch (ACPConnection.RPCError e) when (e.IsAuthRequired)
            {
                throw new AIError(AIError.Kind.NotSignedIn, provider);
            }
            var sessionID = session["sessionId"].Str() ?? throw AIError.Failed($"{agent.Name} didn't start a session.");

            var m = Models(session);
            if (model.Length > 0 && model != m.Current)
            {
                // An explicit model choice must take effect; don't quietly edit with another one.
                const string pick = "Pick another model in Settings → AI edits.";
                if (m.ConfigID == null && m.Options.Count == 0)
                    throw AIError.Failed($"{agent.Name} doesn't let QuickSnap choose a model. Set the model to Agent default in Settings → AI edits.");
                if (m.Options.Count > 0 && !m.Options.Any(o => o.Id == model))
                    throw AIError.Failed($"{agent.Name} doesn't offer “{model}” anymore. {pick}");
                try
                {
                    if (m.ConfigID is { } configID)
                        await conn.Request("session/set_config_option", new JsonObject { ["sessionId"] = sessionID, ["configId"] = configID, ["value"] = model }, 20);
                    else
                        await conn.Request("session/set_model", new JsonObject { ["sessionId"] = sessionID, ["modelId"] = model }, 20);
                }
                catch (ACPConnection.RPCError e)
                {
                    throw AIError.Failed($"{agent.Name} couldn't switch to “{model}”: {e.Message}. {pick}");
                }
            }

            var prompt = new JsonArray();
            var body = text;
            if (images)
            {
                foreach (var jpeg in jpegs)
                    prompt.Add(new JsonObject { ["type"] = "image", ["mimeType"] = "image/jpeg", ["data"] = Convert.ToBase64String(jpeg) });
            }
            else
            {
                body += "\n\n(Images aren't attached. Use the quicksnap zoom or frame tools to look at the content first.)";
            }
            prompt.Add(new JsonObject { ["type"] = "text", ["text"] = body });

            // The edit is finished once result.json is written; don't wait for the agent's closing words.
            var finished = AIEditor.FinishedFile(dir);
            using var stopWatching = new CancellationTokenSource();
            var watcher = Task.Run(async () =>
            {
                while (!stopWatching.IsCancellationRequested)
                {
                    if (File.Exists(finished))
                    {
                        conn.Notify("session/cancel", new JsonObject { ["sessionId"] = sessionID });
                        await Task.Delay(50); // give the cancel a moment to go out
                        conn.Close();
                        return;
                    }
                    await Task.Delay(20);
                }
            });
            try
            {
                var result = await conn.Request("session/prompt", new JsonObject { ["sessionId"] = sessionID, ["prompt"] = prompt }, 150);
                var edited = new[] { "output.png", "output.mp4", "result.json" }.Any(f => File.Exists(Path.Combine(dir, f)));
                switch (result["stopReason"].Str())
                {
                    case "refusal":
                        throw AIError.Failed($"{agent.Name} declined the edit.");
                    case "max_tokens" or "max_turn_requests" or "cancelled":
                        if (edited) break; // it got somewhere; keep what it did
                        throw AIError.Failed($"{agent.Name} stopped before finishing the edit. Try again, or ask for less at once.");
                }
            }
            catch (ACPConnection.Timeout)
            {
                conn.Notify("session/cancel", new JsonObject { ["sessionId"] = sessionID });
                throw new AIError(AIError.Kind.TimedOut);
            }
            catch (ACPConnection.RPCError) when (File.Exists(finished))
            {
                return ""; // we closed it ourselves; the edit's message is in result.json
            }
            finally
            {
                stopWatching.Cancel();
            }
            return reply.Text;
        }
        catch (ACPConnection.RPCError e)
        {
            if (e.IsAuthRequired) throw new AIError(AIError.Kind.NotSignedIn, provider);
            throw AIError.Failed($"{agent.Name}: {e.Message}");
        }
        catch (ACPConnection.Timeout)
        {
            throw AIError.Failed($"{agent.Name} didn't answer in time.");
        }
    }

    private static readonly HashSet<string> OurTools =
        [.. MCPServer.ToolNames(isVideo: false), .. MCPServer.ToolNames(isVideo: true)];

    /// A whole tool identity, nothing else around it: "mcp__quicksnap__blur", "quicksnap__blur",
    /// "quicksnap: blur", "quicksnap.blur", "quicksnap/blur".
    [GeneratedRegex(@"^(?:mcp__)?quicksnap(?:__|\.|/|: ?)([a-z_]+)$")]
    private static partial Regex ToolPattern();

    private static bool OurIdentity(string s) =>
        ToolPattern().Match(s.Trim()) is { Success: true } m && OurTools.Contains(m.Groups[1].Value);

    /// Whether a permission request is for one of QuickSnap's own MCP tools. Identities must
    /// match exactly (a path that happens to contain "quicksnap/crop" doesn't count), and every
    /// explicit tool name the agent gives must agree.
    public static bool IsQuickSnapTool(JsonObject call)
    {
        // QuickSnap's tools never edit files, run commands or fetch, whatever they're called.
        if (new[] { "edit", "delete", "move", "execute", "fetch" }.Contains(call["kind"].Str() ?? "")) return false;
        var names = new[] { call["name"].Str(), call["toolName"].Str() }.OfType<string>().ToList();
        foreach (var (_, value) in call["_meta"].Obj() ?? [])
        {
            if (value.Obj() is not { } d) continue;
            names.AddRange(new[] { d["toolName"].Str(), d["name"].Str() }.OfType<string>());
        }
        if (names.Count > 0) return names.All(OurIdentity);
        // No explicit name: fall back to the title, which then has to be exactly one of ours.
        return call["title"].Str() is { } title && OurIdentity(title);
    }

    /// Allow QuickSnap's own tools, once. Everything else is refused: the agent has no business
    /// reading or writing files, running commands or fetching during an edit.
    private static JsonObject PermissionOutcome(JsonObject p)
    {
        var options = (p["options"].Arr() ?? []).Select(o => o.Obj()).OfType<JsonObject>().ToList();
        var call = p["toolCall"].Obj() ?? [];
        string? Pick(params string[] kinds)
        {
            foreach (var k in kinds)
                if (options.FirstOrDefault(o => o["kind"].Str() == k) is { } o) return o["optionId"].Str();
            return null;
        }
        var id = IsQuickSnapTool(call) ? Pick("allow_once") : Pick("reject_once", "reject_always");
        return id == null
            ? new JsonObject { ["outcome"] = "cancelled" }
            : new JsonObject { ["outcome"] = "selected", ["optionId"] = id };
    }

    /// The agent's last message (earlier ones are thinking out loud between tool calls).
    private sealed class Reply
    {
        private readonly Lock gate = new();
        private readonly StringBuilder parts = new();
        private string? messageID;

        public void Append(string s, string? message)
        {
            lock (gate)
            {
                if (message != null && message != messageID) { messageID = message; parts.Clear(); }
                parts.Append(s);
            }
        }

        public string Text { get { lock (gate) return parts.ToString(); } }
    }
}
