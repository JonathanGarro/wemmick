import Foundation
import Sparkle

// updates through sparkle. once a day it reads the appcast attached to the latest github
// release, downloads a newer dmg in the background, checks it against the release signing key,
// and installs it when the app quits. it sends nothing about the mac or the library
@MainActor @Observable
final class Updates: NSObject, SPUStandardUserDriverDelegate, SPUUpdaterDelegate {
    // the version in the app's Info.plist. swift run has none, so it never checks
    let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    // a newer version found with installing left to the user, shown under the sidebar until
    // they look at it
    var available: String?
    var automaticChecks = false
    var automaticInstalls = false

    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    // whether a recording is going, which an update's relaunch waits for
    @ObservationIgnored var recording: () -> Bool = { false }
    @ObservationIgnored private var postponedRelaunch: (() -> Void)?
    private var updater: SPUUpdater? { controller?.updater }

    override init() {
        super.init()
        guard current != nil else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)
        self.controller = controller
        // checking was switched off before sparkle, and that carries over once
        if UserDefaults.standard.object(forKey: Prefs.checkUpdates) as? Bool == false {
            controller.updater.automaticallyChecksForUpdates = false
        }
        UserDefaults.standard.removeObject(forKey: Prefs.checkUpdates)
        automaticChecks = controller.updater.automaticallyChecksForUpdates
        automaticInstalls = controller.updater.automaticallyDownloadsUpdates
    }

    // sparkle's own window, saying it's up to date or offering the update
    func check() {
        controller?.checkForUpdates(nil)
    }

    func setAutomaticChecks(_ on: Bool) {
        updater?.automaticallyChecksForUpdates = on
        automaticChecks = on
    }

    func setAutomaticInstalls(_ on: Bool) {
        updater?.automaticallyDownloadsUpdates = on
        automaticInstalls = on
    }

    // with automatic installs off, an update found on the daily check shows under the sidebar
    // rather than opening a window over whatever the user is doing

    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        false
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        guard !handleShowingUpdate else { return }
        let version = update.displayVersionString
        MainActor.assumeIsolated { available = version }
    }

    nonisolated func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        MainActor.assumeIsolated { available = nil }
    }

    // installing now relaunches the app, which would cut a recording off, so it waits for the
    // recording to stop
    nonisolated func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                             untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        MainActor.assumeIsolated {
            guard recording() else { return false }
            Server.log("waiting for the recording to stop before installing \(item.displayVersionString)")
            postponedRelaunch = installHandler
            return true
        }
    }

    // called when a recording stops
    func recordingStopped() {
        guard let relaunch = postponedRelaunch else { return }
        postponedRelaunch = nil
        relaunch()
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        MainActor.assumeIsolated { available = nil }
    }
}
