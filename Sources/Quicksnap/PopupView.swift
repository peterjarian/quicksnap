import AppKit
import SwiftUI

struct PopupActions {
    var close: () -> Void
    var crop: () -> Void
    var open: () -> Void
    var reveal: () -> Void
    var interacted: () -> Void
}

struct PopupView: View {
    @ObservedObject var session: CaptureSession
    @ObservedObject var settings = Settings.shared
    let actions: PopupActions
    @FocusState private var promptFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            preview
            switch session.phase {
            case .holding(let since): HoldHint(since: since, delay: settings.holdDelay)
            case .recording(let since): RecordingBadge(since: since)
            case .finishingRecording: Label("Saving recording…", systemImage: "hourglass").font(.callout)
            case .failed: errorText
            case .ready: editor
            }
        }
        .padding(12)
        .frame(width: 380)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.12)))
        .onHover { if $0 { actions.interacted() } }
        .onChange(of: promptFocused) { _, focused in if focused { actions.interacted() } }
    }

    @ViewBuilder private var preview: some View {
        ZStack {
            if let img = session.preview {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: 210)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay {
                        if session.isVideo {
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 40))
                                .foregroundStyle(.white, .black.opacity(0.45))
                        }
                    }
                    .onTapGesture(count: 2) { actions.open() }
                    .onDrag { NSItemProvider(contentsOf: session.fileURL) ?? NSItemProvider() }
                    .help("Double-click to open · drag into any app")
            } else {
                RoundedRectangle(cornerRadius: 10).fill(.black.opacity(0.25)).frame(height: 120)
                    .overlay { Image(systemName: "record.circle").font(.largeTitle).foregroundStyle(.red) }
            }
            if session.busy {
                RoundedRectangle(cornerRadius: 10).fill(.black.opacity(0.35))
                ProgressView().controlSize(.large)
            }
        }
    }

    @ViewBuilder private var editor: some View {
        HStack(spacing: 6) {
            if session.copied {
                Label("Copied", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            }
            Text(session.info).foregroundStyle(.secondary)
            Spacer()
            iconButton("arrow.uturn.backward", "Undo", disabled: !session.canUndo) { session.undo() }
            iconButton("crop", "Crop manually", disabled: session.busy) { actions.crop() }
            iconButton("doc.on.doc", "Copy again", disabled: session.busy) { session.copyToClipboard() }
            iconButton("folder", "Show in Finder") { actions.reveal() }
            iconButton("xmark", "Close (esc)") { actions.close() }
        }
        .font(.callout)
        .labelStyle(.titleAndIcon)

        if let error = session.errorMessage {
            Text(error).font(.callout).foregroundStyle(.red).lineLimit(4).textSelection(.enabled)
        } else if let message = session.message {
            Text(message).font(.callout).foregroundStyle(.secondary).lineLimit(3)
        }

        HStack(spacing: 8) {
            Image(systemName: "sparkles").foregroundStyle(.tint)
            TextField(session.isVideo ? "Trim the first 2s, crop to the browser…" : "Crop to the browser, blur the emails…",
                      text: $session.prompt)
                .textFieldStyle(.plain)
                .focused($promptFocused)
                .disabled(session.busy)
                .onSubmit { session.submitPrompt() }
            Menu {
                Picker("Model", selection: $settings.provider) {
                    ForEach(AIProvider.allCases) { p in
                        Text("\(p.name) · \(p == .claude ? settings.claudeModel : settings.codexModel)").tag(p)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Text(settings.provider.name).font(.caption)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private var errorText: some View {
        HStack {
            Text(session.errorMessage ?? "Something went wrong.").font(.callout).foregroundStyle(.red)
            Spacer()
            iconButton("xmark", "Close") { actions.close() }
        }
    }

    private func iconButton(_ symbol: String, _ help: String, disabled: Bool = false, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 20, height: 20) }
            .buttonStyle(.borderless)
            .disabled(disabled)
            .help(help)
    }
}

private struct HoldHint: View {
    let since: Date
    let delay: Double

    var body: some View {
        TimelineView(.animation) { ctx in
            let progress = min(1, ctx.date.timeIntervalSince(since) / max(delay, 0.05))
            VStack(alignment: .leading, spacing: 6) {
                Label("Keep holding to record video", systemImage: "record.circle").font(.callout)
                ProgressView(value: progress).tint(.red)
            }
        }
    }
}

private struct RecordingBadge: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: since, by: 0.25)) { ctx in
            let t = Int(ctx.date.timeIntervalSince(since))
            HStack {
                Circle().fill(.red).frame(width: 10, height: 10)
                    .opacity(t % 2 == 0 ? 1 : 0.4)
                Text(String(format: "Recording %d:%02d", t / 60, t % 60)).font(.callout.monospacedDigit())
                Spacer()
                Text("release to stop").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
