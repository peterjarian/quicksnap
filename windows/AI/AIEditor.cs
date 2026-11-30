using System.Diagnostics;
using System.IO;
using System.Text;
using System.Text.Json.Nodes;
using static QuickSnap.Json;

namespace QuickSnap;

sealed class AIError : Exception
{
    public enum Kind { CliNotFound, PathInvalid, NotSignedIn, Failed, BadOutput, TimedOut }

    public Kind What { get; }
    public AIProvider? Provider { get; }
    /// The path, for `PathInvalid`.
    public string? Path { get; }

    public AIError(Kind what, AIProvider? provider = null, string? path = null, string? message = null)
        : base(message ?? Describe(what, provider, path))
    {
        What = what;
        Provider = provider;
        Path = path;
    }

    public static AIError Failed(string message) => new(Kind.Failed, message: message);

    private static string Describe(Kind what, AIProvider? p, string? path) => what switch
    {
        Kind.CliNotFound when p!.IsACP => $"AI edits need {p.Name}, which isn't set up yet.",
        Kind.CliNotFound => $"AI edits need {p!.Name}, which isn't installed.",
        Kind.PathInvalid => $"Nothing runnable at {path}.",
        Kind.NotSignedIn when p!.IsACP => $"{p.Name} isn't signed in. Open AI setup to sign in.",
        Kind.NotSignedIn => $"{p!.Name} isn't signed in. Run `{p.BinaryName}` in a terminal once to sign in.",
        Kind.BadOutput => "The AI's answer didn't make sense. Try rephrasing.",
        Kind.TimedOut => "The AI took over 2.5 minutes and was stopped. Try again.",
        _ => "The edit failed.",
    };
}

/// Runs a natural-language edit through the user's own `claude` / `codex` CLI or an ACP
/// agent from the registry (their existing login, no API key), which edits with QuickSnap's MCP tools.
static class AIEditor
{
    /// `Output`: the edited file, or null if the model made no changes.
    public sealed record EditResult(string? Output, string Message, string Folder)
    {
        /// Removes the edit's temporary folder once the output has been taken.
        public void CleanUp()
        {
            try { Directory.Delete(Folder, recursive: true); } catch { }
        }
    }

    // MARK: Entry point

    /// Lets the model edit `input` (a .png or .mp4) through QuickSnap's own MCP tools,
    /// run by the user's `claude` or `codex` CLI.
    public static async Task<EditResult> Edit(string instruction, string input, AIProvider provider, string model, string pathOverride)
    {
        string binary = "";
        ACPAgent? acpAgent = null;
        if (provider.AcpID is { } id)
        {
            acpAgent = ACPRegistry.Lookup(id) ?? throw new AIError(AIError.Kind.CliNotFound, provider);
            ACPInstaller.Launch(acpAgent); // fails now if it isn't set up
        }
        else
        {
            binary = ResolveBinary(provider, pathOverride);
        }
        var isVideo = !Path.GetExtension(input).Equals(".png", StringComparison.OrdinalIgnoreCase);
        var dir = ScratchDirectory();
        try
        {
            File.Copy(input, Path.Combine(dir, isVideo ? "input.mp4" : "input.png"));

            // What the model sees first: the image (or a few frames) at "view" size.
            List<byte[]> jpegs;
            double width, height;
            string description;
            if (isVideo)
            {
                var info = await VideoOps.GetInfo(input).ConfigureAwait(false);
                (width, height) = (info.Width, info.Height);
                var frames = await VideoOps.SampleFrames(input, info.Duration).ConfigureAwait(false);
                jpegs = [.. frames.Select(f => ImageOps.Jpeg(ImageOps.Resized(f.Image, MCPServer.ViewEdge), 0.8))];
                description = $"Screen recording, {F(info.Duration, 1)}s. Frames attached, in order, at {string.Join(", ", frames.Select(f => F(f.Time, 1) + "s"))}.";
            }
            else
            {
                var img = ImageOps.Load(input) ?? throw AIError.Failed("Couldn't read the image.");
                (width, height) = (img.PixelWidth, img.PixelHeight);
                jpegs = [ImageOps.Jpeg(ImageOps.Resized(img, MCPServer.ViewEdge), 0.8)];
                description = "Screenshot.";
            }
            var k = MCPServer.ViewScale(width, height);
            description += $" Shown to you at {F(Math.Round(width * k), 0)}×{F(Math.Round(height * k), 0)}.\nInstruction: {instruction}";
            // Every edit runs on ffmpeg, so stop here (before starting the model) if it's missing.
            var ffmpeg = FFmpeg.Locate()
                ?? throw AIError.Failed("AI edits need ffmpeg, which QuickSnap couldn't find. Install it with `winget install ffmpeg`.");
            var system = MCPServer.Instructions(isVideo);
            var server = Environment.ProcessPath ?? throw AIError.Failed("QuickSnap couldn't find its own program file.");
            // The MCP server gets the ffmpeg we found, so both use the same binary.
            string[] serverArgs = ["--mcp", dir, "--ffmpeg", ffmpeg];

            string finalText;
            if (provider == AIProvider.Claude)
                finalText = await RunClaude(binary, model, system, description, jpegs, server, serverArgs, dir).ConfigureAwait(false);
            else if (provider == AIProvider.Codex)
                finalText = await RunCodex(binary, model, system + "\n\n" + description, jpegs, server, serverArgs, dir).ConfigureAwait(false);
            else
                // ACP has no system prompt, so the instructions lead the user message.
                finalText = await ACPSession.Edit(acpAgent!, model, system + "\n\n" + description, jpegs, server, serverArgs, dir).ConfigureAwait(false);

            var o = Path.Combine(dir, isVideo ? "output.mp4" : "output.png");
            var message = finalText.Trim();
            try
            {
                if (ParseObject(File.ReadAllText(FinishedFile(dir)))?["message"].Str() is { } m) message = m;
            }
            catch { }
            if (message.Length == 0) message = "Done.";
            return new EditResult(File.Exists(o) ? o : null, message, dir);
        }
        catch
        {
            try { Directory.Delete(dir, recursive: true); } catch { }
            throw;
        }
    }

    private static async Task<string> RunClaude(string binary, string model, string system, string text, IReadOnlyList<byte[]> jpegs,
                                                string server, string[] serverArgs, string dir)
    {
        var content = new JsonArray();
        foreach (var jpeg in jpegs)
        {
            content.Add(new JsonObject
            {
                ["type"] = "image",
                ["source"] = new JsonObject { ["type"] = "base64", ["media_type"] = "image/jpeg", ["data"] = Convert.ToBase64String(jpeg) },
            });
        }
        content.Add(new JsonObject { ["type"] = "text", ["text"] = text });
        var message = new JsonObject { ["type"] = "user", ["message"] = new JsonObject { ["role"] = "user", ["content"] = content } };
        var stdin = Encoding.UTF8.GetBytes(Json.Text(message) + "\n");
        var mcp = new JsonObject
        {
            ["mcpServers"] = new JsonObject
            {
                ["quicksnap"] = new JsonObject { ["command"] = server, ["args"] = new JsonArray([.. serverArgs.Select(a => (JsonNode)a)]) },
            },
        };
        string[] args =
        [
            "-p", "--model", model,
            "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            "--tools", "", "--strict-mcp-config", "--mcp-config", Json.Text(mcp),
            "--allowedTools", "mcp__quicksnap",
            "--no-session-persistence",
            "--system-prompt", system,
        ];
        var result = await Run(binary, args, stdin, dir, stopWhen: FinishedFile(dir)).ConfigureAwait(false);
        if (result.StoppedEarly) return ""; // the edit's message is in result.json
        string? lastError = null;
        foreach (var line in result.Stdout.Split('\n'))
        {
            if (ParseObject(line) is not { } obj || obj["type"].Str() != "result") continue;
            if (obj["is_error"].Bool() == true)
            {
                lastError = obj["result"].Str() ?? "Claude returned an error.";
                continue;
            }
            return obj["result"].Str() ?? "";
        }
        throw Classify(AIProvider.Claude, lastError ?? FailureText("claude", result));
    }

    private static async Task<string> RunCodex(string binary, string model, string text, IReadOnlyList<byte[]> jpegs,
                                               string server, string[] serverArgs, string dir)
    {
        var outPath = Path.Combine(dir, "last-message.txt");
        static string Toml(string s) => "\"" + s.Replace("\\", "\\\\").Replace("\"", "\\\"") + "\"";
        List<string> args =
        [
            "exec", "--ephemeral", "--skip-git-repo-check", "--ignore-user-config", "-s", "read-only",
            "-m", model, "-c", "model_reasoning_effort=\"low\"",
            "-c", $"mcp_servers.quicksnap.command={Toml(server)}",
            "-c", $"mcp_servers.quicksnap.args=[{string.Join(", ", serverArgs.Select(Toml))}]",
            "-c", "mcp_servers.quicksnap.default_tools_approval_mode=\"approve\"",
            "-o", outPath,
        ];
        for (var i = 0; i < jpegs.Count; i++)
        {
            var path = Path.Combine(dir, $"view{i}.jpg");
            await File.WriteAllBytesAsync(path, jpegs[i]).ConfigureAwait(false);
            args.AddRange(["-i", path]);
        }
        // `-i` takes multiple values, so end option parsing before the prompt.
        args.AddRange(["--", text]);
        var result = await Run(binary, args, null, dir, stopWhen: FinishedFile(dir)).ConfigureAwait(false);
        try { return await File.ReadAllTextAsync(outPath).ConfigureAwait(false); } catch { }
        if (File.Exists(FinishedFile(dir))) return "";
        throw Classify(AIProvider.Codex, FailureText("codex", result));
    }

    /// The MCP server writes this when the model finishes an edit. Whatever the model says after
    /// that is never shown, so the CLI is stopped as soon as it appears instead of waiting a turn or two.
    public static string FinishedFile(string dir) => Path.Combine(dir, "result.json");

    /// Turns raw CLI failure text into a specific error where we can recognize it.
    private static AIError Classify(AIProvider p, string text)
    {
        var t = text.ToLowerInvariant();
        string[] auth = ["/login", "log in", "logged in", "not authenticated", "authentication", "unauthorized", "invalid api key", "401"];
        return auth.Any(t.Contains) ? new AIError(AIError.Kind.NotSignedIn, p) : AIError.Failed(text);
    }

    private static string FailureText(string name, ProcessResult r)
    {
        var tail = string.Join(' ', r.Stderr.Trim().Split('\n').Select(l => l.Trim()).Where(l => l.Length > 0).TakeLast(3));
        return $"{name} failed (exit {r.Status})" + (tail.Length == 0 ? "." : $": {tail}");
    }

    private static string ScratchDirectory()
    {
        var path = Path.Combine(Path.GetTempPath(), "quicksnap", $"ai-{Guid.NewGuid():N}");
        Directory.CreateDirectory(path);
        return path;
    }

    // MARK: Finding the CLIs

    public static string ResolveBinary(AIProvider provider, string pathOverride)
    {
        var custom = Shell.Expand(pathOverride);
        if (custom.Length > 0)
            return Shell.IsRunnable(custom) ? custom : throw new AIError(AIError.Kind.PathInvalid, path: custom);
        return Shell.Which(provider.BinaryName) ?? throw new AIError(AIError.Kind.CliNotFound, provider);
    }

    /// `--version` output, to confirm the binary actually runs.
    public static async Task<string> Version(string binary)
    {
        var dir = ScratchDirectory();
        try
        {
            var r = await Run(binary, ["--version"], null, dir, timeout: 15).ConfigureAwait(false);
            if (r.Status != 0) throw AIError.Failed(FailureText(Path.GetFileName(binary), r));
            var v = r.Stdout.Trim();
            return v.Split('\n').FirstOrDefault()?.Trim() ?? v;
        }
        finally
        {
            try { Directory.Delete(dir, recursive: true); } catch { }
        }
    }

    // MARK: Process

    /// `StoppedEarly`: stopped by us because `stopWhen` appeared, not by its own exit.
    public sealed record ProcessResult(string Stdout, string Stderr, int Status, bool StoppedEarly);

    /// `stopWhen`: a file whose appearance means the work is done; the process is then stopped.
    /// `env`: variables to set on top of QuickSnap's own.
    public static async Task<ProcessResult> Run(string binary, IEnumerable<string> args, byte[]? stdin, string cwd,
                                                double timeout = 150, string? stopWhen = null,
                                                IReadOnlyDictionary<string, string>? env = null)
    {
        Process p;
        try
        {
            var info = Shell.StartInfo(binary, args, cwd);
            foreach (var (k, v) in env ?? new Dictionary<string, string>()) info.Environment[k] = v;
            p = Process.Start(info) ?? throw new InvalidOperationException("no process");
        }
        catch (Exception e)
        {
            throw AIError.Failed($"Couldn't start {binary}: {e.Message}");
        }
        using (p)
        {
            var feed = Task.Run(async () =>
            {
                try
                {
                    if (stdin != null) await p.StandardInput.BaseStream.WriteAsync(stdin);
                    p.StandardInput.Close();
                }
                catch { } // it exited before reading everything
            });
            var stdout = p.StandardOutput.ReadToEndAsync();
            var stderr = p.StandardError.ReadToEndAsync();
            var exit = p.WaitForExitAsync();

            var watch = Stopwatch.StartNew();
            bool timedOut = false, stoppedEarly = false;
            while (!exit.IsCompleted)
            {
                if (stopWhen != null && File.Exists(stopWhen)) { stoppedEarly = true; break; }
                if (watch.Elapsed.TotalSeconds > timeout) { timedOut = true; break; }
                await Task.WhenAny(exit, Task.Delay(20)).ConfigureAwait(false);
            }
            if (stoppedEarly || timedOut) Shell.Kill(p);
            // The pipes close once the whole process tree is gone; don't hang on a straggler.
            await Task.WhenAny(Task.WhenAll(exit, stdout, stderr, feed), Task.Delay(3000)).ConfigureAwait(false);
            if (timedOut && !stoppedEarly) throw new AIError(AIError.Kind.TimedOut);
            return new ProcessResult(stdout.IsCompletedSuccessfully ? stdout.Result : "",
                                     stderr.IsCompletedSuccessfully ? stderr.Result : "",
                                     exit.IsCompletedSuccessfully ? p.ExitCode : -1, stoppedEarly);
        }
    }
}
