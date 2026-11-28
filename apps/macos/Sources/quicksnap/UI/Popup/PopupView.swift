import AppKit
import AVKit
import SwiftUI

struct PopupActions {
    var close: () -> Void
    var crop: () -> Void
    var open: () -> Void
    var reveal: () -> Void
    var openSettings: () -> Void
    /// Opens the AI provider setup (install, sign in).
    var openSetup: () -> Void
    var stopRecording: () -> Void
    var hover: (Bool) -> Void
    /// The user started working with the popup (focused the AI field, used a menu…).
    var engaged: () -> Void
}

/// The floating popup: a compact pill while holding / recording, then a card with a
/// large preview and one AI-edit field.
struct PopupView: View {
    @ObservedObject var session: CaptureSession
    @ObservedObject var ai = AIStatus.shared
    @ObservedObject var settings = Settings.shared
    let actions: PopupActions

    var body: some View {
        Group {
            switch session.phase {
            case .holding(let since): Pill { HoldRing(since: since) }
            case .recording(let since): Pill { RecordingLabel(since: since, trigger: settings.trigger, stop: actions.stopRecording) }
            case .finishingRecording: Pill { SavingLabel() }
            case .failed: Pill { FailedLabel(message: session.errorMessage, close: actions.close) }
            case .ready: CaptureCard(session: session, ai: ai, actions: actions)
            }
        }
        .onHover { actions.hover($0) }
    }
}

// MARK: Card

private struct CaptureCard: View {
    @ObservedObject var session: CaptureSession
    @ObservedObject var ai: AIStatus
    let actions: PopupActions
    @FocusState private var focused: Bool

    static let maxWidth: CGFloat = 560
    static let minWidth: CGFloat = 400
    static let inset: CGFloat = 10
    static let maxPreviewHeight: CGFloat = 340

    /// The card hugs the preview's fitted width so the screenshot and the
    /// prompt field below it share the same left and right edges.
    private var width: CGFloat {
        guard let size = session.preview?.size, size.width > 0, size.height > 0 else { return Self.maxWidth }
        let fitted = min(Self.maxWidth - Self.inset * 2, Self.maxPreviewHeight * size.width / size.height)
        return max(Self.minWidth, (fitted + Self.inset * 2).rounded())
    }

    var body: some View {
        VStack(spacing: 10) {
            preview
            if ai.state.isUsable || ai.state == .checking {
                promptField
                status
            } else {
                SetupNotice(state: ai.state, provider: Settings.shared.provider,
                            // A wrong custom path is fixed in Settings; anything else in setup.
                            fix: { if case .badPath = ai.state { actions.openSettings() } else { actions.openSetup() } })
            }
        }
        .padding(Self.inset)
        .frame(width: width)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.14)))
        .onChange(of: focused) { _, f in if f { actions.engaged() } }
    }

    // MARK: Preview

    private var preview: some View {
        ZStack {
            if session.isVideo, let url = session.videoURL, let img = session.preview {
                InlinePlayer(url: url)
                    .id(session.contentVersion)
                    .aspectRatio(img.size, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.black.opacity(0.25)))
                    .frame(maxWidth: .infinity, maxHeight: Self.maxPreviewHeight)
            } else if let img = session.preview {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.black.opacity(0.25)))
                    .overlay {
                        FileDragArea(url: { session.fileURL }, dragImage: { session.preview },
                                     onDoubleClick: actions.open, menu: { menuActions })
                    }
                    .frame(maxWidth: .infinity, maxHeight: Self.maxPreviewHeight)
                    .help("Drag into any app · double-click to open")
            } else {
                RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.black.opacity(0.25)).frame(height: 200)
            }
            if session.busy {
                IntelligenceGlow(cornerRadius: 12)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.45), value: session.busy)
        .overlay(alignment: .topTrailing) { CloseButton(action: actions.close).padding(10) }
        .overlay(alignment: .bottom) { CopiedToast(copied: session.copied && !session.busy).padding(12) }
    }

    private var menuActions: [FileDragArea.MenuAction] {
        var items: [FileDragArea.MenuAction] = [
            .init(title: "Open", action: actions.open),
            .init(title: "Show in Finder", action: actions.reveal),
            .init(title: "Copy", action: session.copyToClipboard),
        ]
        if !session.isVideo { items.append(.init(title: "Crop…", action: actions.crop)) }
        if session.canUndo { items += [.separator, .init(title: "Undo Edit", action: session.undo)] }
        return items
    }

    // MARK: AI field

    private var promptField: some View {
        HStack(spacing: 10) {
            AIOrb(active: session.busy, size: 16)
            ZStack(alignment: .leading) {
                TextField(session.isVideo ? "Trim the first 2 seconds…" : "Blur the email addresses…",
                          text: $session.prompt)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($focused)
                    .focusEffectDisabled()
                    .disabled(session.busy)
                    .onSubmit { session.submitPrompt() }
                    .opacity(session.busy ? 0 : 1)
                if session.busy {
                    ShimmerText(text: session.lastInstructionText.isEmpty ? "Editing…" : session.lastInstructionText)
                        .font(.system(size: 14))
                        .lineLimit(1)
                        .transition(.opacity)
                }
            }
            if session.canUndo {
                Button { session.undo() } label: {
                    Image(systemName: "arrow.uturn.backward")
                }
                .buttonStyle(.borderless)
                .help("Undo last edit")
            }
            if !session.prompt.isEmpty && !session.busy {
                SubmitButton(action: session.submitPrompt)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(.background.opacity(0.55), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
            if session.busy {
                GlowStroke(cornerRadius: 11, lineWidth: 1.5)
            } else {
                shape.strokeBorder(.primary.opacity(focused ? 0.16 : 0.08), lineWidth: 1)
            }
        }
        .animation(.easeInOut(duration: 0.3), value: session.busy)
        .animation(.snappy(duration: 0.2), value: session.prompt.isEmpty)
    }

    @ViewBuilder private var status: some View {
        if session.busy {
            EmptyView()
        } else if let error = session.errorMessage {
            ErrorBanner(message: error, fix: fix(for: session.lastError), dismiss: session.dismissError)
        } else if let message = session.message {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text(message).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
            }
            .font(.callout)
            .padding(.horizontal, 4)
        }
    }

    private func fix(for error: Error?) -> (String, () -> Void)? {
        switch error as? AIEditor.AIError {
        case .pathInvalid: return ("Settings…", actions.openSettings)
        case .cliNotFound: return ("Set Up…", actions.openSetup)
        case .notSignedIn(let p) where p.isACP: return ("Sign In…", actions.openSetup)
        case .notSignedIn: return ("Open Terminal", { Self.openTerminal() })
        case .timedOut, .failed, .badOutput: return ("Try Again", session.retry)
        case nil: return nil
        }
    }

    static func openTerminal() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
            NSWorkspace.shared.openApplication(at: url, configuration: .init())
        }
    }
}

// MARK: Pieces

/// A round glass close button, like Quick Look's.
private struct CloseButton: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.primary)
                .frame(width: 28, height: 28)
                .glass(in: Circle())
                .scaleEffect(hovering ? 1.08 : 1)
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(.snappy(duration: 0.15)) { hovering = h } }
        .help("Close (esc)")
        .environment(\.colorScheme, .dark)
    }
}

/// "Copied" confirmation that pops in once, then gets out of the way.
private struct CopiedToast: View {
    let copied: Bool
    @State private var visible = false
    @State private var bounce = 0

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.white, .green)
                .symbolEffect(.bounce, value: bounce)
            Text("Copied to clipboard")
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.primary)
        .padding(.horizontal, 12)
        .frame(height: 30)
        .glass(in: Capsule())
        .environment(\.colorScheme, .dark)
        .opacity(visible ? 1 : 0)
        .offset(y: visible ? 0 : 6)
        .scaleEffect(visible ? 1 : 0.96)
        .allowsHitTesting(false)
        .onAppear { if copied { flash() } }
        .onChange(of: copied) { _, c in if c { flash() } }
    }

    private func flash() {
        withAnimation(.snappy(duration: 0.25)) { visible = true }
        bounce += 1
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            withAnimation(.easeIn(duration: 0.3)) { visible = false }
        }
    }
}

extension View {
    /// Liquid Glass where available, frosted material before that.
    @ViewBuilder func glass<S: Shape>(in shape: S) -> some View {
        if #available(macOS 26, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
                .overlay(shape.stroke(.white.opacity(0.18), lineWidth: 0.5))
        }
    }
}

/// Round Liquid Glass send button shown once there's a prompt (↩ also submits).
private struct SubmitButton: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.up")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.primary)
                .frame(width: 26, height: 26)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .submitGlass()
        .scaleEffect(hovering ? 1.06 : 1)
        .onHover { h in withAnimation(.snappy(duration: 0.15)) { hovering = h } }
        .help("Apply edit (↩)")
    }
}

private extension View {
    @ViewBuilder func submitGlass() -> some View {
        if #available(macOS 26, *) {
            self.glassEffect(.regular.interactive(), in: Circle())
        } else {
            self.glass(in: Circle())
        }
    }
}

private struct ErrorBanner: View {
    let message: String
    let fix: (String, () -> Void)?
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(.init(message)).font(.callout).lineLimit(3).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let fix { Button(fix.0, action: fix.1).controlSize(.small) }
            Button(action: dismiss) { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)) }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// Shown instead of the AI field when the chosen CLI can't be used.
private struct SetupNotice: View {
    let state: AIStatus.State
    let provider: AIProvider
    let fix: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            AIOrb(active: false, size: 16).saturation(0).opacity(0.6)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(state.isBadPath ? "Settings…" : "Set Up…", action: fix).controlSize(.small)
        }
        .padding(.horizontal, 12)
        .frame(height: 46)
        .background(.background.opacity(0.35), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    private var title: String {
        switch state {
        case .missing where provider.isACP: return "\(provider.name) isn't set up yet"
        case .missing: return "AI edits need \(provider.name)"
        case .badPath: return "\(provider.name) wasn't found where Settings points"
        default: return "\(provider.name) isn't working"
        }
    }

    private var detail: String {
        switch state {
        case .missing where provider.isACP: return "Finish setting it up once and QuickSnap uses your own account."
        case .missing: return "Install it once and QuickSnap uses your existing login."
        case .badPath(let p): return p
        case .broken(let m): return m
        default: return ""
        }
    }
}

// MARK: Pill states

private struct Pill<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        content
            .font(.system(size: 13, weight: .medium))
            .padding(.horizontal, 14)
            .frame(height: 36)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.14)))
            .fixedSize()
    }
}

private struct HoldRing: View {
    let since: Date

    var body: some View {
        TimelineView(.animation) { ctx in
            let t = ctx.date.timeIntervalSince(since)
            let progress = min(1, max(0, (t - Timing.holdRingDelay) / (Timing.holdToRecord - Timing.holdRingDelay)))
            HStack(spacing: 8) {
                ZStack {
                    Circle().stroke(.primary.opacity(0.15), lineWidth: 3)
                    Circle().trim(from: 0, to: progress)
                        .stroke(.red, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 16, height: 16)
                Text("Keep holding to record").contentTransition(.opacity)
            }
        }
    }
}

private struct RecordingLabel: View {
    let since: Date
    let trigger: TriggerMode
    let stop: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            TimelineView(.periodic(from: since, by: 0.5)) { ctx in
                let t = Int(ctx.date.timeIntervalSince(since))
                HStack(spacing: 8) {
                    Circle().fill(.red).frame(width: 9, height: 9)
                        .opacity(Int(ctx.date.timeIntervalSince(since) * 2) % 2 == 0 ? 1 : 0.35)
                    Text(String(format: "%d:%02d", t / 60, t % 60)).monospacedDigit()
                }
            }
            Text("Tap \(trigger.chord) to stop").foregroundStyle(.secondary)
            Button(action: stop) {
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2).fill(.white).frame(width: 8, height: 8)
                    Text("Stop")
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(.red, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.trailing, -6)
        }
    }
}

private struct SavingLabel: View {
    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Saving recording…")
        }
    }
}

private struct FailedLabel: View {
    let message: String?
    let close: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(message ?? "Something went wrong.").lineLimit(2)
            Button(action: close) { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)) }
                .buttonStyle(.borderless)
        }
    }
}

// MARK: Apple Intelligence–style glow

/// Soft, slowly turning multicolor light along the edges, shown while an AI edit runs.
struct IntelligenceGlow: View {
    let cornerRadius: CGFloat

    static let colors: [Color] = [
        Color(red: 0.74, green: 0.51, blue: 0.95), // violet
        Color(red: 0.96, green: 0.73, blue: 0.92), // pink
        Color(red: 0.55, green: 0.62, blue: 1.00), // blue
        Color(red: 1.00, green: 0.40, blue: 0.47), // coral
        Color(red: 1.00, green: 0.73, blue: 0.44), // orange
        Color(red: 0.78, green: 0.53, blue: 1.00), // purple
        Color(red: 0.74, green: 0.51, blue: 0.95),
    ]

    static var gradient: LinearGradient {
        LinearGradient(colors: Array(colors.prefix(4)), startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    static func angular(at date: Date, speed: Double = 50) -> AngularGradient {
        let deg = (date.timeIntervalSinceReferenceDate * speed).truncatingRemainder(dividingBy: 360)
        return AngularGradient(colors: colors, center: .center, angle: .degrees(deg))
    }

    var body: some View {
        TimelineView(.animation) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            // Layers breathe out of phase, like Siri's edge light.
            let breathe = { (offset: Double) in 0.5 + 0.5 * sin(t * 1.6 + offset) }
            ZStack {
                shape.fill(.black.opacity(0.12))
                shape.strokeBorder(Self.angular(at: ctx.date, speed: 40), lineWidth: 26)
                    .blur(radius: 22).opacity(0.55 + 0.25 * breathe(0))
                shape.strokeBorder(Self.angular(at: ctx.date, speed: -55), lineWidth: 12)
                    .blur(radius: 9).opacity(0.6 + 0.3 * breathe(2))
                shape.strokeBorder(Self.angular(at: ctx.date, speed: 70), lineWidth: 4)
                    .blur(radius: 2)
                shape.strokeBorder(Self.angular(at: ctx.date, speed: 70), lineWidth: 1.5)
            }
            .clipShape(shape)
        }
    }
}

/// A turning multicolor border.
private struct GlowStroke: View {
    let cornerRadius: CGFloat
    let lineWidth: CGFloat
    var body: some View {
        TimelineView(.animation) { ctx in
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(IntelligenceGlow.angular(at: ctx.date, speed: 90), lineWidth: lineWidth)
        }
    }
}

/// Text with a light sweeping across it, for "working on it".
private struct ShimmerText: View {
    let text: String

    var body: some View {
        TimelineView(.animation) { ctx in
            let phase = (ctx.date.timeIntervalSinceReferenceDate / 1.6).truncatingRemainder(dividingBy: 1)
            let x = -0.4 + phase * 1.8
            Text(text)
                .foregroundStyle(.secondary)
                .overlay {
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0),
                            .init(color: IntelligenceGlow.colors[0], location: 0.35),
                            .init(color: IntelligenceGlow.colors[2], location: 0.5),
                            .init(color: IntelligenceGlow.colors[1], location: 0.65),
                            .init(color: .clear, location: 1),
                        ],
                        startPoint: UnitPoint(x: x - 0.35, y: 0.5),
                        endPoint: UnitPoint(x: x + 0.35, y: 0.5)
                    )
                    .mask(Text(text))
                }
        }
    }
}

/// A small living orb in the AI field: calm when idle, swirling while an edit runs.
struct AIOrb: View {
    let active: Bool
    let size: CGFloat

    var body: some View {
        TimelineView(.animation(paused: !active)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            let pulse = active ? 1 + 0.08 * sin(t * 4) : 1
            ZStack {
                Circle()
                    .fill(IntelligenceGlow.angular(at: ctx.date, speed: active ? 160 : 0))
                    .blur(radius: active ? size * 0.35 : 0)
                    .opacity(active ? 0.9 : 0)
                    .scaleEffect(1.5)
                Circle()
                    .fill(IntelligenceGlow.angular(at: ctx.date, speed: active ? -120 : 0))
                    .overlay(
                        Circle().fill(RadialGradient(colors: [.white.opacity(0.75), .clear],
                                                     center: UnitPoint(x: 0.35, y: 0.3), startRadius: 0, endRadius: size * 0.6))
                    )
                    .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 0.5))
            }
            .frame(width: size, height: size)
            .scaleEffect(pulse)
        }
        .animation(.easeInOut(duration: 0.4), value: active)
    }
}

/// Plays a recording right in the popup: muted, looping, controls on hover.
private struct InlinePlayer: NSViewRepresentable {
    let url: URL

    final class Coordinator {
        var looper: AVPlayerLooper?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let item = AVPlayerItem(url: url)
        let player = AVQueuePlayer()
        player.isMuted = true
        context.coordinator.looper = AVPlayerLooper(player: player, templateItem: item)
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = true
        view.videoGravity = .resizeAspect
        view.allowsVideoFrameAnalysis = false
        player.play()
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {}

    static func dismantleNSView(_ view: AVPlayerView, coordinator: Coordinator) {
        view.player?.pause()
        coordinator.looper?.disableLooping()
        view.player = nil
    }
}
