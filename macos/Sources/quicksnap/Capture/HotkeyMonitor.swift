import AppKit
import CoreGraphics

/// Watches modifier keys system-wide and fires when the left AND right
/// Command (or Shift) keys are held at the same time.
/// Uses a listen-only CGEventTap, which needs the Input Monitoring permission.
@MainActor
final class HotkeyMonitor {
    var trigger: TriggerMode = .either
    var onPress: () -> Void = {}
    var onRelease: () -> Void = {}
    private(set) var isDown = false
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?

    // Device-dependent modifier bits (IOKit NX_DEVICE*KEYMASK).
    private static let leftShift: UInt64 = 0x02
    private static let rightShift: UInt64 = 0x04
    private static let leftCommand: UInt64 = 0x08
    private static let rightCommand: UInt64 = 0x10

    var isRunning: Bool { tap != nil }

    /// Returns false when the tap can't be created (Input Monitoring not granted yet).
    @discardableResult
    func start() -> Bool {
        if tap != nil { return true }
        // Creating a tap without access makes macOS show its "Keystroke Receiving" alert,
        // so only try once access is actually granted.
        guard CGPreflightListenEventAccess() else { return false }
        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(refcon).takeUnretainedValue()
            let flags = event.flags.rawValue
            MainActor.assumeIsolated {
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let tap = monitor.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                } else {
                    monitor.handle(flags: flags)
                }
            }
            return Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.source = source
        return true
    }

    private func handle(flags: UInt64) {
        let bothCommand = flags & Self.leftCommand != 0 && flags & Self.rightCommand != 0
        let bothShift = flags & Self.leftShift != 0 && flags & Self.rightShift != 0
        let active: Bool
        switch trigger {
        case .bothCommand: active = bothCommand
        case .bothShift: active = bothShift
        case .either: active = bothCommand || bothShift
        }
        if active && !isDown {
            isDown = true
            onPress()
        } else if !active && isDown {
            isDown = false
            onRelease()
        }
    }
}
