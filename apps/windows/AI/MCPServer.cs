using System.IO;
using System.Text;
using System.Text.Json.Nodes;
using System.Windows;
using System.Windows.Media.Imaging;
using static QuickSnap.Json;

namespace QuickSnap;

/// `quicksnap --mcp <session-dir> [--ffmpeg <path|none>]`: a stdio MCP server the claude / codex
/// CLI starts for one AI edit. It edits `input.png` (or `input.mp4`) in that folder, writes the
/// latest result to `output.png` / `output.mp4`, and the closing message to `result.json`.
///
/// The model works in "view" coordinates: pixels of the image as it sees it (the long edge
/// scaled to at most `ViewEdge`). QuickSnap's own tools map them to full resolution, so the
/// model only meets real pixels in the raw `ffmpeg` tool.
///
/// All changes go through one `edit` tool that takes the whole job as a list of steps, so a
/// typical edit is a single model turn. Steps name what to change ("the emails"), and QuickSnap
/// finds it when the step runs. Consecutive steps are merged into one ffmpeg pass (QuickSnap
/// builds the command for blur/redact/highlight/crop/trim), which for a recording means one
/// encode however many steps there are. QuickSnap's own code only covers what ffmpeg can't:
/// finding text and faces, showing frames, and drawing arrows and labels.
sealed class MCPServer
{
    public const double ViewEdge = 1280.0;

    private readonly string dir;
    private readonly string? ffmpeg;
    private string[]? videoCodec;
    private BitmapSource? image;
    private readonly List<BitmapSource> imageHistory = [];
    private string? video;
    private readonly List<string> videoHistory = [];
    private VideoOps.Info? videoMeta;
    private Dictionary<int, RectD> textBoxes = []; // view coordinates, from the last find_text
    private int editCount;
    /// Set while an `edit` call runs: the steps not yet handed to ffmpeg.
    private Plan? plan;
    private readonly Stream stdout = Console.OpenStandardOutput();

    /// Steps collected for one ffmpeg pass, and what the file will look like once they've run.
    private sealed class Plan
    {
        /// Filters in order. `{in}` / `{out}` are the pads, `{p}` a prefix for a filter's own labels.
        public List<string> Filters = [];
        /// Full-resolution size after the crops so far.
        public (double W, double H) Size;
        /// The crops so far, as one box in pixels of the file on disk.
        public RectD? Crop;
        /// The part kept by the trims so far, in seconds of the file on disk.
        public double Start;
        public double? End;
        public double PreviewTime;
        /// A crop or a raw ffmpeg step ran earlier in this call, so positions noted before it no longer hold.
        public bool Moved;
    }

    private sealed class ToolError(string message) : Exception(message);

    private bool IsVideo => video != null;

    public MCPServer(string dir, string? ffmpeg)
    {
        this.dir = dir;
        this.ffmpeg = ffmpeg;
        string png = Path.Combine(dir, "input.png"), mp4 = Path.Combine(dir, "input.mp4");
        if (File.Exists(png)) image = ImageOps.Load(png);
        if (image == null && File.Exists(mp4)) video = mp4;
    }

    // MARK: Stdio JSON-RPC loop

    public void Run()
    {
        using var input = new StreamReader(Console.OpenStandardInput(), new UTF8Encoding(false));
        while (input.ReadLine() is { } line)
        {
            if (ParseObject(line) is not { } msg) continue;
            if (msg["id"] is not { } id) continue; // notifications need no reply
            var method = msg["method"].Str() ?? "";
            var p = msg["params"].Obj() ?? [];
            switch (method)
            {
                case "initialize":
                    Reply(id, new JsonObject
                    {
                        ["protocolVersion"] = p["protocolVersion"].Str() ?? "2025-06-18",
                        ["capabilities"] = new JsonObject { ["tools"] = new JsonObject() },
                        ["serverInfo"] = new JsonObject { ["name"] = "quicksnap", ["version"] = "1.0" },
                    });
                    break;
                case "tools/list":
                    Reply(id, new JsonObject { ["tools"] = Tools(IsVideo) });
                    break;
                case "tools/call":
                    Reply(id, Call(p["name"].Str() ?? "", p["arguments"].Obj() ?? []));
                    break;
                case "ping":
                    Reply(id, []);
                    break;
                default:
                    Send(new JsonObject
                    {
                        ["jsonrpc"] = "2.0", ["id"] = id.DeepClone(),
                        ["error"] = new JsonObject { ["code"] = -32601, ["message"] = $"Unknown method {method}" },
                    });
                    break;
            }
        }
    }

    private void Reply(JsonNode id, JsonObject result) =>
        Send(new JsonObject { ["jsonrpc"] = "2.0", ["id"] = id.DeepClone(), ["result"] = result });

    private void Send(JsonObject obj)
    {
        stdout.Write(Encoding.UTF8.GetBytes(Json.Text(obj) + "\n"));
        stdout.Flush();
    }

    // MARK: Tool results

    private JsonObject Call(string name, JsonObject a)
    {
        try
        {
            return new JsonObject { ["content"] = new JsonArray([.. CallTool(name, a)]) };
        }
        catch (Exception e)
        {
            return new JsonObject { ["content"] = new JsonArray(Text(e.Message)), ["isError"] = true };
        }
    }

    private static JsonNode Text(string s) => new JsonObject { ["type"] = "text", ["text"] = s };

    private static JsonNode Jpeg(BitmapSource img) => new JsonObject
    {
        ["type"] = "image", ["data"] = Convert.ToBase64String(ImageOps.Jpeg(img, 0.8)), ["mimeType"] = "image/jpeg",
    };

    // MARK: Coordinates

    public static double ViewScale(double width, double height) => Math.Min(1, ViewEdge / Math.Max(Math.Max(width, height), 1));

    private static double ViewScale(BitmapSource img) => ViewScale(img.PixelWidth, img.PixelHeight);

    /// Full-resolution size of the image or video on disk.
    private (double W, double H) SavedSize()
    {
        if (image != null) return (image.PixelWidth, image.PixelHeight);
        var info = VideoInfo();
        return (info.Width, info.Height);
    }

    /// Full-resolution size as the next step meets it (crops earlier in the same call included).
    private (double W, double H) FullSize() => plan?.Size ?? SavedSize();

    /// Length in seconds as the next step meets it (trims earlier in the same call included).
    private double CurrentDuration()
    {
        var d = VideoInfo().Duration;
        return plan == null ? d : Math.Max((plan.End ?? d) - plan.Start, 0);
    }

    private double CurrentViewScale
    {
        get
        {
            try { var s = FullSize(); return ViewScale(s.W, s.H); } catch { return 1; }
        }
    }

    private (int W, int H) ViewSize()
    {
        var s = FullSize();
        var k = ViewScale(s.W, s.H);
        return ((int)Math.Round(s.W * k), (int)Math.Round(s.H * k));
    }

    /// "2560×1600 (shown to you at 1280×800)": the real size, which only the ffmpeg tool needs.
    private string SizeLine()
    {
        var s = FullSize();
        var (w, h) = ViewSize();
        var real = $"{F(s.W, 0)}×{F(s.H, 0)}";
        return w == (int)s.W && h == (int)s.H ? real : $"{real} (shown to you at {w}×{h})";
    }

    /// View rect -> full-resolution rect.
    private RectD Full(RectD r) => r.Scaled(1 / CurrentViewScale);

    private static string Fmt(RectD r) => $"{{x: {F(r.X, 0)}, y: {F(r.Y, 0)}, w: {F(r.W, 0)}, h: {F(r.H, 0)}}}";

    private static RectD Rect(JsonNode? v)
    {
        if (v.Obj() is { } d && d["x"].Num() is { } x && d["y"].Num() is { } y && d["w"].Num() is { } w && d["h"].Num() is { } h)
            return new RectD(x, y, w, h).Standardized;
        throw new ToolError("A region needs x, y, w and h, in pixels of the image as you see it.");
    }

    /// What a blur / redact / highlight step points at, in view coordinates: text found now
    /// (`match`, `pattern`), faces, `regions`, and `text_ids` from an earlier find_text.
    private List<RectD> Targets(JsonObject a)
    {
        var o = (a["regions"].Arr() ?? []).Select(Rect).ToList();
        foreach (var id in a["text_ids"].Arr() ?? [])
        {
            if (plan?.Moved == true)
                throw new ToolError("text_ids were found before an earlier step in this call moved things; use match or pattern in this step instead.");
            if (id.Num() is not { } n || !textBoxes.TryGetValue((int)n, out var r))
                throw new ToolError($"There's no text id {id?.ToJsonString() ?? "null"}. Ids come from find_text and only last until the next edit; use match or pattern instead.");
            o.Add(r);
        }
        var match = string.IsNullOrWhiteSpace(a["match"].Str()) ? null : a["match"].Str();
        var pattern = a["pattern"].Str();
        var faces = a["faces"].Bool() == true;
        if (match != null || pattern != null || faces)
        {
            var (img, _) = Still(new JsonObject { ["time"] = a["time"].Num() ?? a["from"].Num() ?? 0 });
            if (match != null || pattern != null)
            {
                var found = Recognize(img, match, pattern).Select(m => m.Box).ToList();
                if (found.Count == 0)
                    throw new ToolError($"No text matching {(match != null ? $"“{match}”" : pattern)} was found{(IsVideo ? " at that moment" : "")}.");
                o.AddRange(found);
            }
            if (faces)
            {
                var found = FindFaces(img);
                if (found.Count == 0) throw new ToolError($"No faces were found{(IsVideo ? " at that moment" : "")}.");
                o.AddRange(found);
            }
        }
        if (o.Count == 0) throw new ToolError("Say what to change: match, pattern, faces or regions.");
        return o;
    }

    // MARK: Tools shared by images and videos

    private List<JsonNode> CallTool(string name, JsonObject a)
    {
        switch (name)
        {
            case "find_text":
            {
                var (img, at) = Still(a);
                return [Text(at + FindText(img, a["query"].Str(), a["pattern"].Str()))];
            }
            case "find_faces":
            {
                var (img, at) = Still(a);
                var faces = FindFaces(img).Select(Fmt).ToList();
                return [Text(at + (faces.Count == 0 ? "No faces found." : "Faces (pass these as regions):\n" + string.Join('\n', faces)))];
            }
            case "zoom":
            {
                var (img, at) = Still(a);
                var r = Rect(a["region"]);
                // `img` may already be cropped by this call's earlier steps, so scale by its own size.
                var crop = ImageOps.Crop(img, r.Scaled(1 / ViewScale(img)));
                return [Text(at + $"Close-up of {Fmt(r)}. Positions are still those of the whole {(IsVideo ? "frame" : "image")}."),
                        Jpeg(ImageOps.Resized(crop, 1024))];
            }
            case "frame" when IsVideo:
            {
                var (f, at) = Still(a);
                return [Text(at + "the frame:"), Jpeg(ImageOps.Resized(f, ViewEdge))];
            }
            case "edit":
                return Edit(a);
            case "undo":
                return Undo();
            case "done":
                return [Text(Finish(a))];
            default:
                throw new ToolError($"Unknown tool {name}.");
        }
    }

    /// The image, or for a video the frame at `time` (with a "At 2.0s: " prefix). During an
    /// `edit` call it's what the next step meets: crops and trims earlier in the call applied.
    private (BitmapSource Image, string At) Still(JsonObject a)
    {
        BitmapSource img;
        var at = "";
        if (image != null)
        {
            img = image;
        }
        else
        {
            var t = Math.Min(Math.Max(a["time"].Num() ?? 0, 0), CurrentDuration());
            var real = Math.Min(t + (plan?.Start ?? 0), VideoInfo().Duration);
            img = FrameAt(real) ?? throw new ToolError($"Couldn't read a frame at {F(t, 2)}s.");
            at = $"At {F(t, 2)}s: ";
        }
        if (plan?.Crop is { } crop) img = ImageOps.Crop(img, crop);
        return (img, at);
    }

    private static List<RectD> FindFaces(BitmapSource img)
    {
        var s = ViewScale(img);
        try { return [.. Vision.Faces(img).Select(f => f.Scaled(s))]; }
        catch (Vision.VisionError e) { throw new ToolError(e.Message); }
    }

    /// On-device OCR. With `query` / `pattern`, returns boxes (view coordinates) around just the matches.
    private static List<(string Text, RectD Box)> Recognize(BitmapSource img, string? query, string? pattern)
    {
        var s = ViewScale(img);
        try { return [.. Vision.Recognize(img, query, pattern).Select(m => (m.Text, m.Box.Scaled(s)))]; }
        catch (Vision.VisionError e) { throw new ToolError(e.Message); }
    }

    /// The find_text tool: lists matches with ids that blur / redact / highlight steps accept.
    private string FindText(BitmapSource img, string? query, string? pattern)
    {
        textBoxes = [];
        var lines = new List<string>();
        foreach (var (text, box) in Recognize(img, query, pattern))
        {
            var id = lines.Count + 1;
            textBoxes[id] = box;
            lines.Add($"[{id}] \"{text}\" {Fmt(box)}");
        }
        if (lines.Count == 0) return "No matching text found.";
        const int cap = 300;
        var more = lines.Count > cap ? $"\n… {lines.Count - cap} more; use query or pattern to narrow it down." : "";
        var moves = IsVideo ? " These positions are for this moment only: if the text moves, check other times too." : "";
        return "Found:\n" + string.Join('\n', lines.Take(cap)) + more + "\nPass the ids as text_ids to a blur, redact or highlight step." + moves;
    }

    private string Finish(JsonObject a)
    {
        // Small models sometimes name the argument differently ("summary"…); take any text given.
        var message = a["message"].Str() ?? a.Select(kv => kv.Value.Str()).OfType<string>().FirstOrDefault() ?? "Done.";
        // QuickSnap stops the model as soon as this file appears, so it has to arrive whole.
        WriteAtomically(Path.Combine(dir, "result.json"), Encoding.UTF8.GetBytes(Json.Text(new JsonObject { ["message"] = message })));
        return "Saved. You're finished.";
    }

    private static void WriteAtomically(string path, byte[] data)
    {
        var temp = path + ".tmp";
        File.WriteAllBytes(temp, data);
        File.Move(temp, path, overwrite: true);
    }

    private List<JsonNode> Undo()
    {
        textBoxes = [];
        if (IsVideo)
        {
            if (videoHistory.Count == 0) throw new ToolError("Nothing to undo.");
            var prev = videoHistory[^1];
            PublishVideo(prev, edited: videoHistory.Count > 1);
            videoHistory.RemoveAt(videoHistory.Count - 1);
            video = prev;
            videoMeta = null;
            List<JsonNode> o = [Text($"Undone. The video is now {SizeLine()}, {F(VideoInfo().Duration, 1)}s. First frame:")];
            if (FrameAt(0) is { } f) o.Add(Jpeg(ImageOps.Resized(f, ViewEdge)));
            return o;
        }
        if (imageHistory.Count == 0) throw new ToolError("Nothing to undo.");
        var previous = imageHistory[^1];
        Publish(previous, edited: imageHistory.Count > 1);
        imageHistory.RemoveAt(imageHistory.Count - 1);
        image = previous;
        return [Text($"Undone. The image is now {SizeLine()}."), Jpeg(ImageOps.Resized(previous, ViewEdge))];
    }

    // MARK: ffmpeg

    /// Runs one ffmpeg pass on the current file and makes the result current (not yet published).
    private void FFmpegEdit(string? filter, IReadOnlyList<string> args)
    {
        if (ffmpeg == null)
            throw new ToolError("ffmpeg isn't available, so nothing can be edited. Tell the user QuickSnap couldn't find ffmpeg.");
        editCount++;
        // Each run gets its own folder holding only its input, so whatever ffmpeg is told to write
        // (extra outputs included) can't touch the session's history or outputs.
        var work = Path.Combine(dir, $"run-{editCount}");
        Directory.CreateDirectory(work);
        try
        {
            var ext = IsVideo ? "mp4" : "png";
            var input = Path.Combine(work, $"in.{ext}");
            // A private copy, never a link: ffmpeg may be told to write over it.
            if (video != null) File.Copy(video, input);
            else File.WriteAllBytes(input, ImageOps.Png(image ?? throw new ToolError("Couldn't write the image.")));

            var argv = FFmpeg.EditArguments($"in.{ext}", $"out.{ext}", filter, args,
                                            IsVideo ? videoCodec ??= FFmpeg.DefaultVideoCodec(ffmpeg) : null);
            var r = FFmpeg.Run(ffmpeg, argv, work, timeout: IsVideo ? 120 : 30);
            var o = Path.Combine(work, $"out.{ext}");
            if (r.TimedOut) throw new ToolError("That took too long and was stopped. Try something simpler.");
            if (r.Status != 0 || !File.Exists(o) || new FileInfo(o).Length == 0)
            {
                var tail = FFmpeg.Tail(r.Stderr);
                throw new ToolError("ffmpeg failed:\n" + (tail.Length == 0 ? "no output file" : tail));
            }
            if (!IsVideo)
            {
                // Read into memory: the file is gone once this returns.
                image = ImageOps.Load(o) ?? throw new ToolError("ffmpeg's output isn't a readable image.");
                return;
            }
            var dest = Path.Combine(dir, $"edit-{editCount}.mp4");
            File.Move(o, dest, overwrite: true);
            var previous = (video, videoMeta);
            video = dest;
            videoMeta = null;
            try { VideoInfo(); }
            catch (Exception e)
            {
                (video, videoMeta) = previous;
                throw new ToolError($"The result isn't a readable video: {e.Message}");
            }
        }
        finally
        {
            try { Directory.Delete(work, recursive: true); } catch { }
        }
    }

    // MARK: The edit tool

    /// Runs a list of steps as one edit: all of them, or (if one fails) none.
    private List<JsonNode> Edit(JsonObject a)
    {
        if (a["steps"].Arr() is not { Count: > 0 } steps)
            throw new ToolError("Give the steps to run, e.g. steps: [{op: \"blur\", pattern: \"…\"}].");
        var before = (image, video, videoMeta);
        var notes = new List<string>();
        double previewTime;
        try
        {
            var size = SavedSize();
            plan = new Plan { Size = size };
            for (var i = 0; i < steps.Count; i++)
            {
                var s = steps[i].Obj() ?? [];
                try { notes.Add(Step(s)); }
                catch (Exception e)
                {
                    throw new ToolError($"Step {i + 1} ({s["op"].Str() ?? "no op"}) failed: {e.Message}");
                }
            }
            Flush();
            if (video != null) PublishVideo(video, edited: true);
            else if (image != null) Publish(image, edited: true);
            previewTime = plan?.PreviewTime ?? 0;
        }
        catch (Exception e)
        {
            plan = null;
            (image, video, videoMeta) = before;
            throw new ToolError(e.Message + "\nNothing was changed. Fix the steps and send them all again.");
        }
        plan = null;
        textBoxes = [];
        if (before.video != null) videoHistory.Add(before.video);
        else if (before.image != null) imageHistory.Add(before.image);
        var summary = string.Join(' ', notes);
        if (a["message"].Str() is { } message && !string.IsNullOrWhiteSpace(message))
            return [Text(summary + " " + Finish(new JsonObject { ["message"] = message }))];
        if (image != null)
            return [Text($"{summary} The image is now {SizeLine()}. Here's the result; check it, then call done."),
                    Jpeg(ImageOps.Resized(image, ViewEdge))];
        var info = VideoInfo();
        var t = Math.Min(Math.Max(previewTime, 0), Math.Max(info.Duration - 0.05, 0));
        List<JsonNode> o = [Text($"{summary} The video is now {SizeLine()}, {F(info.Duration, 1)}s. Check this frame at {F(t, 1)}s, then call done.")];
        if (FrameAt(t) is { } f) o.Add(Jpeg(ImageOps.Resized(f, ViewEdge)));
        return o;
    }

    /// Runs the steps collected so far in one ffmpeg pass.
    private void Flush()
    {
        if (plan is not { } p) return;
        List<string> args = [];
        if (p.Start > 0 || p.End != null)
        {
            var end = p.End ?? VideoInfo().Duration;
            args = ["-ss", F(p.Start, 3), "-to", F(end, 3)];
        }
        if (p.Filters.Count == 0 && args.Count == 0) return;
        var parts = new List<string>();
        for (var i = 0; i < p.Filters.Count; i++)
        {
            parts.Add(p.Filters[i].Replace("{in}", i == 0 ? "[0:v]" : $"[s{i}]")
                .Replace("{out}", i == p.Filters.Count - 1 ? "" : $"[s{i + 1}]")
                .Replace("{p}", $"f{i}"));
        }
        plan = null; // FFmpegEdit works on the file on disk
        try
        {
            FFmpegEdit(parts.Count == 0 ? null : string.Join(';', parts), args);
        }
        finally
        {
            (double W, double H) size;
            try { size = SavedSize(); } catch { size = p.Size; }
            plan = new Plan { Size = size, PreviewTime = Math.Max(p.PreviewTime - p.Start, 0), Moved = p.Moved };
        }
    }

    private string Step(JsonObject a)
    {
        var op = a["op"].Str() ?? "";
        switch (op)
        {
            case "blur" or "redact" or "highlight":
                return Mark(op, a);

            case "crop":
            {
                var b = Box(Rect(a["region"]), pad: 0);
                var (ox, oy) = plan?.Crop is { } c ? (c.X, c.Y) : (0, 0);
                plan!.Filters.Add($"{{in}}crop={b.W}:{b.H}:{b.X}:{b.Y}{{out}}");
                plan.Crop = new RectD(ox + b.X, oy + b.Y, b.W, b.H);
                plan.Size = (b.W, b.H);
                plan.Moved = true;
                return "Cropped.";
            }

            case "trim" when IsVideo:
            {
                double d = CurrentDuration(), offset = plan?.Start ?? 0;
                double start = Math.Max(a["start"].Num() ?? 0, 0), end = Math.Min(a["end"].Num() ?? d, d);
                if (!(end - start > 0.05)) throw new ToolError("end has to be after start.");
                plan!.Start = offset + start;
                plan.End = offset + end;
                return $"Kept {F(start, 1)}s to {F(end, 1)}s.";
            }

            case "arrow" when !IsVideo:
            {
                if (a["from"].Obj() is not { } from || a["to"].Obj() is not { } to || from["x"].Num() is not { } fx
                    || from["y"].Num() is not { } fy || to["x"].Num() is not { } tx || to["y"].Num() is not { } ty)
                    throw new ToolError("arrow needs from {x,y} and to {x,y}.");
                Flush();
                var f = 1 / CurrentViewScale;
                image = ImageOps.Arrow(Current(), new Point(fx * f, fy * f), new Point(tx * f, ty * f), ImageOps.NamedColor(a["color"].Str()));
                return "Drew an arrow.";
            }

            case "label" when !IsVideo:
            {
                if (a["text"].Str() is not { } t || a["x"].Num() is not { } x || a["y"].Num() is not { } y)
                    throw new ToolError("label needs text, x, y.");
                Flush();
                var f = 1 / CurrentViewScale;
                image = ImageOps.Label(Current(), t, new Point(x * f, y * f), (a["size"].Num() ?? 18) * f, ImageOps.NamedColor(a["color"].Str()));
                return "Added a label.";
            }

            case "ffmpeg":
            {
                var filter = a["filter"].Str()?.Trim();
                var args = (a["args"].Arr() ?? []).Select(v => v.Str() ?? v?.ToJsonString() ?? "null").ToList();
                if (string.IsNullOrEmpty(filter) && args.Count == 0) throw new ToolError("Give a filter, args, or both.");
                // The model's own command can't be merged with ours: run what's collected, then it.
                Flush();
                plan = null;
                try
                {
                    FFmpegEdit(filter, args);
                }
                finally
                {
                    (double W, double H) size;
                    try { size = SavedSize(); } catch { size = (0, 0); }
                    plan = new Plan { Size = size, PreviewTime = a["preview_time"].Num() ?? 0, Moved = true };
                }
                return "Ran ffmpeg.";
            }

            default:
                var ops = IsVideo ? "blur, redact, highlight, crop, trim, ffmpeg" : "blur, redact, highlight, crop, arrow, label, ffmpeg";
                throw new ToolError($"Unknown op. Use one of: {ops}.");
        }
    }

    /// A view-coordinate box (plus padding) as a full-resolution box with even numbers (needed for yuv420p).
    private (int X, int Y, int W, int H) Box(RectD r, double pad)
    {
        var k = 1 / CurrentViewScale;
        var size = FullSize();
        // Clamp in floating point first, so huge numbers can't overflow int.
        var padded = new RectD((r.X - pad) * k, (r.Y - pad) * k, (r.W + 2 * pad) * k, (r.H + 2 * pad) * k);
        if (padded.W <= 0 || padded.H <= 0 || padded.Intersect(new RectD(0, 0, size.W, size.H)) is not { } f)
            throw new ToolError($"That area is outside the {(IsVideo ? "frame" : "image")}.");
        // Round outward (start down, end up, both to even) so nothing asked for is left uncovered.
        static (int, int) Span(double lo, double hi, int limit)
        {
            int a = (int)Math.Floor(lo) & ~1, b = Math.Min(limit, ((int)Math.Ceiling(hi) + 1) & ~1);
            if (b - a < 2) { a = Math.Max(0, b - 2); b = Math.Min(limit, a + 2); } // one pixel at an odd edge: grow inward
            return (a, b);
        }
        var (x0, x1) = Span(f.X, f.MaxX, (int)size.W);
        var (y0, y1) = Span(f.Y, f.MaxY, (int)size.H);
        return (x0, y0, x1 - x0, y1 - y0);
    }

    /// blur / redact / highlight: builds the ffmpeg filter so the model never has to.
    private string Mark(string name, JsonObject a)
    {
        var k = 1 / CurrentViewScale;
        var pad = a["padding"].Num() ?? (name == "highlight" ? 6 : 4);
        var boxes = Targets(a).Select(t => Box(t, pad)).ToList();

        var duration = IsVideo ? CurrentDuration() : 0;
        var from = Math.Max(a["from"].Num() ?? 0, 0);
        var to = Math.Min(a["to"].Num() ?? duration, duration);
        var whole = !IsVideo || (from <= 0.01 && to >= duration - 0.01);
        if (!whole && !(to > from)) throw new ToolError("`to` has to be after `from`.");
        // ffmpeg's clock is the file's own, so add what earlier trims in this call cut off the front.
        var offset = plan?.Start ?? 0;
        var enable = whole ? "" : $":enable='between(t,{F(from + offset, 3)},{F(to + offset, 3)})'";
        var when = whole ? "" : $" from {F(from, 1)}s to {F(to, 1)}s";

        string filter;
        if (name == "blur")
        {
            // Strong enough that text stays unreadable; weaker blurs leave it legible.
            var n = boxes.Count;
            var parts = new List<string> { $"{{in}}split={n + 1}[{{p}}v0]" + string.Concat(Enumerable.Range(1, n).Select(i => $"[{{p}}c{i}]")) };
            for (var i = 0; i < n; i++)
            {
                var b = boxes[i];
                var sigma = Math.Max(40, Math.Min(b.W, b.H) / 2);
                parts.Add($"[{{p}}c{i + 1}]crop={b.W}:{b.H}:{b.X}:{b.Y},gblur=sigma={sigma}:steps=3[{{p}}b{i + 1}]");
            }
            for (var i = 0; i < n; i++)
            {
                var b = boxes[i];
                var o = i == n - 1 ? "{out}" : $"[{{p}}v{i + 1}]";
                parts.Add($"[{{p}}v{i}][{{p}}b{i + 1}]overlay={b.X}:{b.Y}{enable}{o}");
            }
            filter = string.Join(';', parts);
        }
        else
        {
            var style = name == "redact" ? "color=black:t=fill" : $"color=red:t={Math.Max(3, (int)Math.Round(4 * k))}";
            filter = "{in}" + string.Join(',', boxes.Select(b => $"drawbox=x={b.X}:y={b.Y}:w={b.W}:h={b.H}:{style}{enable}")) + "{out}";
        }
        plan!.Filters.Add(filter);
        if (!whole) plan.PreviewTime = (from + to) / 2 + offset;
        var verb = name switch { "blur" => "Blurred", "redact" => "Covered", _ => "Highlighted" };
        return $"{verb} {boxes.Count} area{(boxes.Count == 1 ? "" : "s")}{when}.";
    }

    // MARK: Image tools

    private BitmapSource Current() => image ?? throw new ToolError("No image loaded.");

    /// Writes output.png (atomically), or removes it when there are no edits.
    private void Publish(BitmapSource img, bool edited)
    {
        var o = Path.Combine(dir, "output.png");
        if (!edited) { File.Delete(o); return; }
        WriteAtomically(o, ImageOps.Png(img));
    }

    // MARK: Video tools

    private VideoOps.Info VideoInfo()
    {
        if (videoMeta is { } known) return known;
        var path = video ?? throw new ToolError("No video loaded.");
        VideoOps.Info info;
        try { info = VideoOps.Wait(() => VideoOps.GetInfo(path)); }
        catch (VideoOps.VideoError e) { throw new ToolError(e.Message); }
        videoMeta = info;
        return info;
    }

    private BitmapSource? FrameAt(double t) => video is { } path ? VideoOps.Wait(() => VideoOps.Frame(path, t)) : null;

    /// Makes output.mp4 a copy of `current` (or removes it when there are no edits), replacing it in one step.
    private void PublishVideo(string current, bool edited)
    {
        var o = Path.Combine(dir, "output.mp4");
        if (!edited) { File.Delete(o); return; }
        var staged = Path.Combine(dir, "output.staged.mp4");
        File.Copy(current, staged, overwrite: true);
        File.Move(staged, o, overwrite: true);
    }

    // MARK: Tool definitions
    //
    // Written for the model: say what each tool is for and when to reach for it, not how it works.

    private static JsonObject Number(string? description = null) =>
        description == null ? new JsonObject { ["type"] = "number" } : new JsonObject { ["type"] = "number", ["description"] = description };

    private static JsonObject String(string? description = null) =>
        description == null ? new JsonObject { ["type"] = "string" } : new JsonObject { ["type"] = "string", ["description"] = description };

    private static JsonArray Names(params string[] names) => new([.. names.Select(n => (JsonNode)n)]);

    private static JsonObject Region() => new()
    {
        ["type"] = "object", ["required"] = Names("x", "y", "w", "h"),
        ["properties"] = new JsonObject { ["x"] = Number(), ["y"] = Number(), ["w"] = Number(), ["h"] = Number() },
        ["description"] = "A box in pixels of the image as you see it, from the top-left corner.",
    };

    private static JsonObject PointSchema() => new()
    {
        ["type"] = "object", ["required"] = Names("x", "y"),
        ["properties"] = new JsonObject { ["x"] = Number(), ["y"] = Number() },
    };

    private static JsonObject ColorProp() => new()
    {
        ["type"] = "string", ["enum"] = Names("red", "yellow", "green", "blue", "orange", "purple", "white", "black"),
        ["description"] = "Default red.",
    };

    private static JsonObject TimeProp() => Number("Seconds into the recording. Default 0.");

    private static JsonObject Tool(string name, string description, JsonObject? props = null, params string[] required) => new()
    {
        ["name"] = name, ["description"] = description,
        ["inputSchema"] = new JsonObject { ["type"] = "object", ["properties"] = props ?? [], ["required"] = Names(required) },
    };

    private static JsonObject DoneTool() => Tool("done",
        "Finish, with one short sentence for the user about what you did, or why you couldn't. "
        + "Not needed after an edit call that had a message.",
        new JsonObject { ["message"] = String() }, "message");

    private static JsonObject UndoTool() => Tool("undo", "Undo the last edit.");

    private static JsonObject FindTextTool(bool video)
    {
        var props = new JsonObject
        {
            ["query"] = String("Words to look for."),
            ["pattern"] = String("A regex, for kinds of text like emails or phone numbers."),
        };
        if (video) props["time"] = TimeProp();
        var what = video ? "Find text in the frame at a moment of the recording" : "Find text in the image";
        return Tool("find_text", what + " and see where it is. Only needed to check what's there before deciding; "
                    + "edit finds text itself. Leave out query and pattern to list all text.", props);
    }

    /// The one tool that changes anything: the whole job as a list of steps.
    private static JsonObject EditTool(bool video)
    {
        var thing = video ? "recording" : "image";
        List<string> ops =
        [
            "blur: make things unreadable, like emails, names or keys.",
            "redact: cover things with solid black boxes.",
            "highlight: draw a red outline around things to point them out.",
        ];
        var props = new JsonObject
        {
            ["match"] = String($"For blur, redact, highlight: words to find in the {thing}, as written there. Every place they appear is used."),
            ["pattern"] = String("For blur, redact, highlight: a regex for a kind of text, like emails or phone numbers."),
            ["faces"] = new JsonObject { ["type"] = "boolean", ["description"] = "For blur, redact, highlight: true to use every face." },
            ["regions"] = new JsonObject { ["type"] = "array", ["items"] = Region(), ["description"] = "For blur, redact, highlight: boxes, for things that aren't text." },
            ["text_ids"] = new JsonObject
            {
                ["type"] = "array", ["items"] = new JsonObject { ["type"] = "integer" },
                ["description"] = "For blur, redact, highlight: ids from an earlier find_text call.",
            },
            ["padding"] = Number("Extra space around each area, in pixels. Optional."),
            ["region"] = Region(),
            ["filter"] = String("For ffmpeg: a filtergraph. The input is [0:v]" + (video ? ", audio [0:a]." : ".")),
            ["args"] = new JsonObject
            {
                ["type"] = "array", ["items"] = String(),
                ["description"] = "For ffmpeg: extra output options, e.g. " + (video ? "[\"-an\"] to drop the sound." : "[\"-vf\", \"transpose=1\"]."),
            },
        };
        if (video)
        {
            ops.AddRange([
                "trim: keep only the part between `start` and `end`, in seconds.",
                "crop: keep only `region` of the frame, for the whole recording.",
            ]);
            props["from"] = Number("For blur, redact, highlight: when it starts, in seconds. Leave out to start at the beginning.");
            props["to"] = Number("For blur, redact, highlight: when it ends, in seconds. Leave out to go to the end.");
            props["time"] = Number("The moment to look for match, pattern or faces. Default: `from`, else 0.");
            props["start"] = Number();
            props["end"] = Number();
            props["preview_time"] = Number("For ffmpeg: which moment of the result to show you.");
        }
        else
        {
            ops.AddRange([
                "arrow: draw an arrow `from` a point `to` a point; `to` is where the tip goes. Optional `color`.",
                "label: write a short `text` with its top-left corner at `x`, `y`. Optional `size` (default 18) and `color`.",
                "crop: keep only `region` of the image.",
            ]);
            props["from"] = PointSchema();
            props["to"] = PointSchema();
            props["text"] = String();
            props["x"] = Number();
            props["y"] = Number();
            props["size"] = Number();
            props["color"] = ColorProp();
        }
        var examples = video
            ? "changing speed (setpts=PTS/2, with -an), resizing (scale=iw/2:-2) or adjusting colours"
            : "rotating (transpose=1 turns it right), flipping, resizing (scale=iw/2:-1) or adjusting colours";
        ops.Add($"ffmpeg: anything else, such as {examples}, with `filter` and/or `args`. Pixel positions in it are the real size, "
                + "not the size you see. GPL-only filters such as boxblur, delogo and eq may be missing: use gblur or avgblur, "
                + "drawbox, and colorlevels, curves or hue instead.");
        props["op"] = new JsonObject
        {
            ["type"] = "string", ["enum"] = Names([.. ops.Select(o => o[..o.IndexOf(':')])]),
            ["description"] = string.Join('\n', ops),
        };

        var moving = video ? " Text is found at one moment (`time`); if it moves or only shows for a while, look first and use `from` and `to`." : "";
        var description =
            $"Change the {thing}. Give every step the job needs, in order, in one call; each step works on the result of the one before. "
            + $"For text, say what to find with `match` or `pattern` and QuickSnap locates it exactly; you don't need find_text first.{moving} "
            + $"Positions are in pixels of the {thing} as you see it; put crop last so they stay that way. "
            + "Add `message` when this call completes the job: the edit is saved and you're finished. "
            + "Leave `message` out only when you need to see the result before deciding what's next. "
            + "If any step fails, nothing is changed and you're told why.";
        return Tool("edit", description, new JsonObject
        {
            ["steps"] = new JsonObject
            {
                ["type"] = "array", ["minItems"] = 1,
                ["items"] = new JsonObject { ["type"] = "object", ["properties"] = props, ["required"] = Names("op") },
            },
            ["message"] = String("One short sentence for the user about what you did. Giving it finishes the job."),
        }, "steps");
    }

    public static JsonArray Tools(bool isVideo)
    {
        JsonObject[] look = isVideo
            ?
            [
                Tool("frame", "Look at the recording at a moment.", new JsonObject { ["time"] = TimeProp() }, "time"),
                FindTextTool(video: true),
                Tool("find_faces", "Find faces in the frame at a moment and get their boxes.", new JsonObject { ["time"] = TimeProp() }),
                Tool("zoom", "Look closer at part of a frame, for small details.", new JsonObject { ["region"] = Region(), ["time"] = TimeProp() }, "region"),
            ]
            :
            [
                FindTextTool(video: false),
                Tool("find_faces", "Find faces in the image and get their boxes."),
                Tool("zoom", "Look closer at part of the image, for small details.", new JsonObject { ["region"] = Region() }, "region"),
            ];
        return new JsonArray([EditTool(isVideo), .. look, UndoTool(), DoneTool()]);
    }

    public static IEnumerable<string> ToolNames(bool isVideo) =>
        Tools(isVideo).Select(t => t!["name"].Str()).OfType<string>();

    /// The system prompt: the job and how to work. The tools explain themselves.
    public static string Instructions(bool isVideo)
    {
        var thing = isVideo ? "screen recording" : "screenshot";
        return $"You edit a {thing} for the user. Make only the changes they ask for. The user is waiting, so do the whole job "
            + $"in a single edit call with a message whenever you can. Only look first (find_text, zoom{(isVideo ? ", frame" : "")}) or "
            + "leave the message out when you can't get it right without seeing more; then check the result, fix or undo "
            + "anything that's off, and call done.";
    }
}
