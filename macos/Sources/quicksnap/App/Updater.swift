import AppKit
import Sparkle

/// In-app updates, with Sparkle (https://sparkle-project.org).
///
/// Sparkle checks once a day for a newer version in the feed named by SUFeedURL in Info.plist: the
/// appcast.xml that release-macos.yml attaches to every macOS release. GitHub's
/// releases/latest/download/appcast.xml always serves the newest one, because macOS releases are
/// the ones marked as latest. Sparkle only installs updates signed with the private key that
/// matches SUPublicEDKey, and that are signed by the same Developer ID as the running app.
///
/// Debug builds ("QuickSnap Dev") have no feed, which turns updates off: they must never replace
/// themselves with a release.
///
/// To try an update locally, point a Release build at another feed:
///     defaults write dev.quicksnap.app UpdateFeedURL http://127.0.0.1:8000/appcast.xml
@MainActor
final class Updater: NSObject, SPUUpdaterDelegate, @preconcurrency SPUStandardUserDriverDelegate {
    static let shared = Updater()

    /// A version Sparkle found during a background check but didn't show, because QuickSnap
    /// wasn't in front. The menu bar menu offers it until it's been looked at.
    private(set) var pendingVersion: String?

    private var controller: SPUStandardUpdaterController?

    var isEnabled: Bool { controller != nil }

    func start() {
        let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String ?? ""
        guard !feed.isEmpty || Self.feedOverride != nil else { return }
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)
    }

    func checkForUpdates() {
        guard let controller else { return }
        NSApp.activate()
        controller.checkForUpdates(nil)
    }

    nonisolated private static var feedOverride: String? {
        UserDefaults.standard.string(forKey: "UpdateFeedURL").flatMap { $0.isEmpty ? nil : $0 }
    }

    // MARK: SPUUpdaterDelegate

    nonisolated func feedURLString(for updater: SPUUpdater) -> String? { Self.feedOverride }

    // MARK: SPUStandardUserDriverDelegate
    //
    // QuickSnap lives in the menu bar, so an update window that pops up on its own would land
    // behind whatever you're doing. Sparkle's "gentle reminders": a scheduled check only shows its
    // window when QuickSnap has focus anyway (right after launch); otherwise the menu says an update
    // is ready, and choosing it shows Sparkle's window.

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        immediateFocus
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        if !state.userInitiated, !handleShowingUpdate { pendingVersion = update.displayVersionString }
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        pendingVersion = nil
    }

    func standardUserDriverWillFinishUpdateSession() {
        pendingVersion = nil
    }
}
