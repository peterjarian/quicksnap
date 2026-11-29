using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows.Media.Imaging;
using Windows.Foundation.Metadata;
using Windows.Graphics.Capture;
using Windows.Graphics.DirectX;
using Windows.Graphics.DirectX.Direct3D11;
using Windows.Media.Core;
using Windows.Media.MediaProperties;
using Windows.Media.Transcoding;
using WinRT;
using static QuickSnap.Native;

namespace QuickSnap;

/// Full-screen screenshots and screen recordings of the display under the mouse.
/// QuickSnap's own windows are left out (see `WindowTools.ExcludeFromCapture`).
sealed class CaptureService
{
    /// A display: its handle, and its full and usable (minus taskbar) areas in screen pixels.
    public sealed record Target(nint Monitor, RECT Bounds, RECT WorkArea);

    public sealed class CaptureError(string message) : Exception(message);

    private ScreenRecorder? recorder;
    private string? recordingPath;

    public static Target MakeTarget()
    {
        GetCursorPos(out var mouse);
        var monitor = MonitorFromPoint(mouse, MONITOR_DEFAULTTONEAREST);
        var info = new MONITORINFO { Size = Marshal.SizeOf<MONITORINFO>() };
        if (monitor == 0 || !GetMonitorInfo(monitor, ref info) || info.Monitor.Width <= 0 || info.Monitor.Height <= 0)
            throw new CaptureError("Couldn't find the display to capture.");
        return new Target(monitor, info.Monitor, info.Work);
    }

    /// The display's pixels as they are right now, without the mouse pointer.
    public static Task<BitmapSource> Screenshot(Target target) => Task.Run(() =>
    {
        int width = target.Bounds.Width, height = target.Bounds.Height;
        nint screen = GetDC(0), memory = 0, bitmap = 0, previous = 0;
        try
        {
            memory = CreateCompatibleDC(screen);
            var header = new BITMAPINFOHEADER
            {
                Size = Marshal.SizeOf<BITMAPINFOHEADER>(), Width = width, Height = -height, // top-down rows
                Planes = 1, BitCount = 32,
            };
            bitmap = CreateDIBSection(screen, ref header, 0, out var bits, 0, 0);
            if (memory == 0 || bitmap == 0 || bits == 0) throw new CaptureError("Couldn't read the screen.");
            previous = SelectObject(memory, bitmap);
            if (!BitBlt(memory, 0, 0, width, height, screen, target.Bounds.Left, target.Bounds.Top, SRCCOPY | CAPTUREBLT))
                throw new CaptureError("Couldn't read the screen.");
            GdiFlush(); // drawing must be finished before the pixels are read directly
            var pixels = new byte[width * height * 4];
            Marshal.Copy(bits, pixels, 0, pixels.Length);
            for (var i = 3; i < pixels.Length; i += 4) pixels[i] = 255; // GDI leaves the alpha channel empty
            return ImageOps.FromPixels(pixels, width, height);
        }
        finally
        {
            if (previous != 0) SelectObject(memory, previous);
            if (bitmap != 0) DeleteObject(bitmap);
            if (memory != 0) DeleteDC(memory);
            ReleaseDC(0, screen);
        }
    });

    // MARK: Recording

    public bool IsRecording => recorder != null;
    /// The recording stopped by itself (its display went away or changed size); what's recorded so far can still be saved.
    public event Action? RecordingEnded;

    public async Task StartRecording(Target target, string path, bool showCursor)
    {
        var r = new ScreenRecorder();
        r.Ended += () => { if (recorder == r) RecordingEnded?.Invoke(); };
        // Registered before it starts, so an "ended" during startup isn't missed.
        recorder = r;
        recordingPath = path;
        try { await r.Start(target, path, showCursor); }
        catch
        {
            if (recorder == r) { recorder = null; recordingPath = null; }
            throw;
        }
    }

    public async Task<string> StopRecording()
    {
        if (recorder is not { } r || recordingPath is not { } path) throw new CaptureError("No recording in progress.");
        recorder = null;
        recordingPath = null;
        await r.Stop();
        return path;
    }
}

/// Records one display to an H.264 .mp4: Windows.Graphics.Capture supplies the frames and
/// Media Foundation (through MediaTranscoder) encodes them, on the GPU where there is one.
sealed class ScreenRecorder
{
    /// At most this many frames a second, like the macOS app.
    private const double MinFrameInterval = 1.0 / 60;
    /// With nothing moving on screen no new frames arrive; the last one is repeated this often
    /// so the video keeps its real length.
    private const double IdleFrameInterval = 0.1;

    /// A captured frame the encoder may still be reading. The frame pool takes its texture back
    /// when it's disposed, so that waits until every sample made from it has been processed.
    private sealed class Held(Direct3D11CaptureFrame frame)
    {
        public readonly Direct3D11CaptureFrame Frame = frame;
        public int Samples;
        public bool Retired;
    }

    private readonly Lock gate = new();
    /// Set when a frame is waiting in `newest` (or when stopping).
    private readonly AutoResetEvent arrived = new(false);
    private readonly Stopwatch clock = new();
    private IDirect3DDevice? device;
    private GraphicsCaptureItem? item;
    private Direct3D11CaptureFramePool? pool;
    private GraphicsCaptureSession? session;
    private Stream? file;
    private string? path;
    private Windows.Foundation.IAsyncActionWithProgress<double>? operation;
    private Task? transcode;
    private Direct3D11CaptureFrame? newest;
    private Held? current;
    private TimeSpan lastStamp = TimeSpan.MinValue;
    private volatile bool stopping;
    private bool finalSent, anySent, endedRaised;
    private Exception? failure;

    /// Raised once (on any thread) when the recording can't go on: the display was disconnected
    /// or changed size, or the encoder gave up. `Stop` still saves what there is.
    public event Action? Ended;

    public async Task Start(CaptureService.Target target, string path, bool showCursor)
    {
        if (!GraphicsCaptureSession.IsSupported())
            throw new CaptureService.CaptureError("Screen recording needs Windows 10 version 2004 or later.");
        this.path = path;
        try
        {
            device = CreateDevice();
            item = CreateItem(target.Monitor);
            var size = item.Size;
            if (size.Width <= 0 || size.Height <= 0) throw new CaptureService.CaptureError("Couldn't find the display to capture.");

            // Cap at 4K-ish on the long edge to keep files small and encoding smooth.
            var scale = Math.Min(1, 3840.0 / Math.Max(size.Width, size.Height));
            uint width = (uint)(size.Width * scale) & ~1u, height = (uint)(size.Height * scale) & ~1u;

            var input = VideoEncodingProperties.CreateUncompressed(MediaEncodingSubtypes.Bgra8, (uint)size.Width, (uint)size.Height);
            var source = new MediaStreamSource(new VideoStreamDescriptor(input)) { BufferTime = TimeSpan.Zero };
            source.Starting += (_, e) => e.Request.SetActualStartPosition(TimeSpan.Zero);
            source.SampleRequested += (_, e) => e.Request.Sample = NextSample();

            var profile = new MediaEncodingProfile();
            profile.Container.Subtype = "MPEG4";
            profile.Video.Subtype = "H264";
            profile.Video.Width = width;
            profile.Video.Height = height;
            profile.Video.Bitrate = (uint)Math.Clamp(width * height * 4.0, 6e6, 40e6);
            profile.Video.FrameRate.Numerator = 60;
            profile.Video.FrameRate.Denominator = 1;
            profile.Video.PixelAspectRatio.Numerator = 1;
            profile.Video.PixelAspectRatio.Denominator = 1;

            file = new FileStream(path, FileMode.Create, FileAccess.ReadWrite, FileShare.Read);
            var transcoder = new MediaTranscoder { HardwareAccelerationEnabled = true };
            var prepared = await transcoder.PrepareMediaStreamSourceTranscodeAsync(source, file.AsRandomAccessStream(), profile);
            if (!prepared.CanTranscode)
                throw new CaptureService.CaptureError($"Windows can't encode the recording ({prepared.FailureReason}).");

            // The display going away, or changing size (the frames would be clipped or padded), ends the recording.
            item.Closed += (_, _) => End();
            pool = Direct3D11CaptureFramePool.CreateFreeThreaded(device, DirectXPixelFormat.B8G8R8A8UIntNormalized, 6, size);
            pool.FrameArrived += (p, _) =>
            {
                Direct3D11CaptureFrame? frame = null;
                try { frame = p.TryGetNextFrame(); } catch { }
                if (frame == null) return;
                var resized = false;
                try { resized = frame.ContentSize.Width != size.Width || frame.ContentSize.Height != size.Height; } catch { }
                Direct3D11CaptureFrame? skipped;
                lock (gate)
                {
                    if (stopping || resized) { skipped = frame; }
                    else { skipped = newest; newest = frame; }
                }
                skipped?.Dispose(); // the encoder didn't get to it in time
                if (resized) End(); else arrived.Set();
            };
            session = pool.CreateCaptureSession(item);
            const string type = "Windows.Graphics.Capture.GraphicsCaptureSession";
            try { if (ApiInformation.IsPropertyPresent(type, "IsCursorCaptureEnabled")) session.IsCursorCaptureEnabled = showCursor; } catch { }
            // Windows 11 can leave out the yellow border around what's being captured.
            try { if (ApiInformation.IsPropertyPresent(type, "IsBorderRequired")) session.IsBorderRequired = false; } catch { }
            session.StartCapture();
            clock.Start();
            operation = prepared.TranscodeAsync();
            transcode = operation.AsTask();
            // The encoder finishing on its own (an error, usually) also ends the recording.
            _ = transcode.ContinueWith(_ => { if (!stopping) End(); }, TaskScheduler.Default);
        }
        catch (Exception e)
        {
            CleanUp();
            try { File.Delete(path); } catch { }
            if (e is CaptureService.CaptureError) throw;
            throw new CaptureService.CaptureError($"Couldn't start recording: {e.Message}");
        }
    }

    private void End()
    {
        lock (gate)
        {
            if (endedRaised || stopping) return;
            endedRaised = true;
        }
        Ended?.Invoke();
    }

    /// Finishes the file. Throws if nothing usable was recorded; the file is then removed.
    public async Task Stop()
    {
        stopping = true;
        arrived.Set();
        try { session?.Dispose(); } catch { }
        session = null;
        Exception? error = null;
        try
        {
            // The encoder finishes the file once it's handed the end of the stream. A long 4K
            // recording can take a while to drain, but it mustn't hang forever either.
            if (transcode != null)
            {
                if (await Task.WhenAny(transcode, Task.Delay(TimeSpan.FromSeconds(60))) != transcode)
                {
                    try { operation?.Cancel(); } catch { }
                    await Task.WhenAny(transcode, Task.Delay(3000));
                    throw new TimeoutException("the encoder didn't finish");
                }
                await transcode;
            }
            if (failure != null) throw failure;
            if (!anySent) throw new InvalidOperationException("nothing was recorded");
        }
        catch (Exception e)
        {
            error = e;
        }
        CleanUp();
        if (error == null) return;
        try { if (path != null) File.Delete(path); } catch { }
        throw new CaptureService.CaptureError($"Couldn't save the recording: {error.Message}");
    }

    /// Called by the encoder whenever it's ready for the next frame; null ends the video.
    private MediaStreamSample? NextSample()
    {
        try
        {
            while (true)
            {
                Direct3D11CaptureFrame? frame;
                lock (gate) { frame = newest; newest = null; }
                if (stopping)
                {
                    // One last frame, stamped now, so the video runs up to the moment of stopping:
                    // a frame that was still waiting, else a copy of the previous one.
                    if (finalSent) { frame?.Dispose(); return null; }
                    finalSent = true;
                    if (frame != null) { Retire(current); current = new Held(frame); }
                    return current == null ? null : Sample(current);
                }
                var sinceLast = lastStamp == TimeSpan.MinValue ? double.MaxValue : (clock.Elapsed - lastStamp).TotalSeconds;
                if (frame != null)
                {
                    if (sinceLast < MinFrameInterval) Thread.Sleep(TimeSpan.FromSeconds(MinFrameInterval - sinceLast));
                    Retire(current);
                    current = new Held(frame);
                    return Sample(current);
                }
                if (current != null && sinceLast >= IdleFrameInterval) return Sample(current);
                arrived.WaitOne(TimeSpan.FromSeconds(current == null ? 1 : Math.Max(IdleFrameInterval - sinceLast, 0.005)));
            }
        }
        catch (Exception e)
        {
            // Ending the stream is all that can be done from here; Stop reports why.
            failure ??= e;
            End();
            return null;
        }
    }

    private MediaStreamSample Sample(Held held)
    {
        var stamp = clock.Elapsed;
        if (stamp <= lastStamp) stamp = lastStamp + TimeSpan.FromTicks(1);
        var sample = MediaStreamSample.CreateFromDirect3D11Surface(held.Frame.Surface, stamp);
        lastStamp = stamp;
        anySent = true;
        lock (gate) held.Samples++;
        sample.Processed += (_, _) =>
        {
            bool dispose;
            lock (gate) dispose = --held.Samples == 0 && held.Retired;
            if (dispose) held.Frame.Dispose();
        };
        return sample;
    }

    private void Retire(Held? held)
    {
        if (held == null) return;
        bool dispose;
        lock (gate)
        {
            held.Retired = true;
            dispose = held.Samples == 0;
        }
        if (dispose) held.Frame.Dispose();
    }

    private void CleanUp()
    {
        stopping = true;
        try { session?.Dispose(); } catch { }
        try { pool?.Dispose(); } catch { }
        Direct3D11CaptureFrame? pending;
        lock (gate) { pending = newest; newest = null; }
        try { pending?.Dispose(); } catch { }
        try { current?.Frame.Dispose(); } catch { }
        current = null;
        try { file?.Dispose(); } catch { }
        try { device?.Dispose(); } catch { }
        session = null;
        pool = null;
        item = null;
        file = null;
        device = null;
    }

    // MARK: Direct3D and capture plumbing

    /// A Direct3D device for the capture and the encoder to share: the GPU, or Windows' software one.
    private static IDirect3DDevice CreateDevice()
    {
        var hr = D3D11CreateDevice(0, D3D_DRIVER_TYPE_HARDWARE, 0, D3D11_CREATE_DEVICE_BGRA_SUPPORT, 0, 0, D3D11_SDK_VERSION,
                                   out var d3d, out _, out var context);
        if (hr < 0)
        {
            hr = D3D11CreateDevice(0, D3D_DRIVER_TYPE_WARP, 0, D3D11_CREATE_DEVICE_BGRA_SUPPORT, 0, 0, D3D11_SDK_VERSION,
                                   out d3d, out _, out context);
        }
        Marshal.ThrowExceptionForHR(hr);
        nint dxgi = 0, inspectable = 0;
        try
        {
            // Capture and encoder use the device from different threads.
            if (Marshal.GetObjectForIUnknown(d3d) is ID3D10Multithread multithread) multithread.SetMultithreadProtected(1);
            Marshal.ThrowExceptionForHR(Marshal.QueryInterface(d3d, in IID_IDXGIDevice, out dxgi));
            Marshal.ThrowExceptionForHR(CreateDirect3D11DeviceFromDXGIDevice(dxgi, out inspectable));
            return MarshalInterface<IDirect3DDevice>.FromAbi(inspectable);
        }
        finally
        {
            if (inspectable != 0) Marshal.Release(inspectable);
            if (dxgi != 0) Marshal.Release(dxgi);
            if (context != 0) Marshal.Release(context);
            Marshal.Release(d3d);
        }
    }

    private static GraphicsCaptureItem CreateItem(nint monitor)
    {
        var interop = GraphicsCaptureItem.As<IGraphicsCaptureItemInterop>();
        var pointer = interop.CreateForMonitor(monitor, in IID_IGraphicsCaptureItem);
        try { return GraphicsCaptureItem.FromAbi(pointer); }
        finally { Marshal.Release(pointer); }
    }
}
