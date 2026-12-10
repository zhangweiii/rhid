import AppKit
import Sparkle

final class AppUpdates: NSObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    private let isBusy: () -> Bool
    private var controller: SPUStandardUpdaterController?
    private var deferredPrompt = false
    private var deferredInstall: (() -> Void)?
    private(set) var relaunching = false

    init(isBusy: @escaping () -> Bool) { self.isBusy = isBusy }

    func start() {
        guard Bundle.main.bundleIdentifier == "org.rhid.desktop" else { return }
        controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
        controller?.startUpdater()
    }

    var automaticallyChecks: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? false }
        set { controller?.updater.automaticallyChecksForUpdates = newValue }
    }

    func check() {
        guard !isBusy() else { return }
        controller?.checkForUpdates(nil)
    }

    func resumeIfIdle() {
        guard deferredPrompt || deferredInstall != nil, !isBusy() else { return }
        if let install = deferredInstall {
            deferredInstall = nil
            install()
        } else {
            deferredPrompt = false
            check()
        }
    }

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        !isBusy()
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        deferredPrompt = !handleShowingUpdate
    }

    func standardUserDriverWillFinishUpdateSession() { deferredPrompt = false }

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        Bundle.main.object(forInfoDictionaryKey: "RHIDUpdateChannel") as? String == "beta" ? ["beta"] : []
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard isBusy() else { return false }
        deferredInstall = installHandler
        return true
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) { relaunching = true }
    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        if error != nil {
            relaunching = false
            deferredInstall = nil
        }
    }
}
