using System.Runtime.InteropServices;
using static QuickSnap.Native;

namespace QuickSnap;

/// Watches modifier keys system-wide and fires when the left AND right
/// Ctrl (or Shift) keys are held at the same time.
/// Uses a low-level keyboard hook that only listens: every key is passed on untouched.
///
/// The hook lives on a thread of its own. Windows calls it through that thread's message loop
/// and quietly removes a hook that answers too slowly, so it can't share the UI thread, which
/// is sometimes busy for a moment (clipboard, files).
sealed class HotkeyMonitor
{
    public volatile TriggerMode Trigger = TriggerMode.Either;
    /// Called on the UI thread.
    public Action OnPress = () => { };
    public Action OnRelease = () => { };

    private volatile bool isDown;
    public bool IsDown => isDown;

    private readonly Lock gate = new();
    private Thread? thread;
    private uint threadID;
    private volatile bool running;
    private LowLevelKeyboardProc? callback; // kept alive for as long as the hook is installed
    // Only touched on the hook thread.
    private readonly Dictionary<int, bool> down = new()
    {
        [VK_LSHIFT] = false, [VK_RSHIFT] = false, [VK_LCONTROL] = false, [VK_RCONTROL] = false,
    };

    public bool IsRunning => running;

    /// Returns false when Windows refused the hook.
    public bool Start()
    {
        lock (gate)
        {
            if (running || thread != null) return running;
            using var ready = new ManualResetEventSlim();
            var installed = false;
            thread = new Thread(() =>
            {
                threadID = GetCurrentThreadId();
                foreach (var key in down.Keys.ToArray()) down[key] = false;
                callback = Callback;
                var hook = SetWindowsHookEx(WH_KEYBOARD_LL, callback, GetModuleHandle(null), 0);
                installed = hook != 0;
                running = installed;
                ready.Set();
                if (!installed) { thread = null; return; }
                while (GetMessage(out _, 0, 0, 0) > 0) { } // until Stop posts WM_QUIT
                UnhookWindowsHookEx(hook);
                running = false;
            })
            { IsBackground = true, Name = "QuickSnap keyboard hook" };
            thread.Start();
            ready.Wait();
            return installed;
        }
    }

    private void Stop()
    {
        lock (gate)
        {
            if (thread is not { } t) return;
            if (running) PostThreadMessage(threadID, WM_QUIT, 0, 0);
            // Still there after a while: leave it be rather than run two hooks over the same state.
            if (!t.Join(TimeSpan.FromSeconds(2))) return;
            thread = null;
            running = false;
        }
    }

    /// Windows can drop a hook across some sleep / lock transitions without telling anyone, so
    /// it's installed afresh at those moments.
    public void Restart()
    {
        Stop();
        if (isDown)
        {
            isDown = false;
            App.OnUI(OnRelease);
        }
        Start();
    }

    private nint Callback(int code, nint wParam, nint lParam)
    {
        if (code >= 0)
        {
            var info = Marshal.PtrToStructure<KBDLLHOOKSTRUCT>(lParam);
            var key = (int)info.VkCode;
            // AltGr arrives as a made-up left Ctrl (scan code 0x21D) followed by right Alt; that's not a Ctrl press.
            if (down.ContainsKey(key) && !(key == VK_LCONTROL && info.ScanCode == 0x21D))
                Handle(key, (int)wParam is WM_KEYDOWN or WM_SYSKEYDOWN);
        }
        return CallNextHookEx(0, code, wParam, lParam);
    }

    private void Handle(int key, bool pressed)
    {
        down[key] = pressed;
        // A release we never saw (lock screen, an elevated window) would leave a key "held" forever;
        // the system knows the real state of every key except the one this event is about.
        foreach (var other in down.Keys.ToArray())
            if (other != key && down[other] && (GetAsyncKeyState(other) & 0x8000) == 0) down[other] = false;

        var bothControl = down[VK_LCONTROL] && down[VK_RCONTROL];
        var bothShift = down[VK_LSHIFT] && down[VK_RSHIFT];
        var active = Trigger switch
        {
            TriggerMode.BothControl => bothControl,
            TriggerMode.BothShift => bothShift,
            _ => bothControl || bothShift,
        };
        if (active == isDown) return;
        isDown = active;
        App.OnUI(active ? OnPress : OnRelease);
    }
}
