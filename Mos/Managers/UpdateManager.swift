//
//  UpdateManager.swift
//  Mos
//  Updates management via Sparkle
//

import Cocoa
import Sparkle

final class UpdateManager: NSObject {

    static let shared = UpdateManager()

    #if DEBUG
    private lazy var updater: SPUUpdater? = {
        let driver = DebugUpdateDriver(hostBundle: .main, delegate: nil)
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: self)
        do {
            try updater.start()
            return updater
        } catch {
            driver.showUpdaterError(error, acknowledgement: {})
            return nil
        }
    }()
    #else
    private lazy var updaterController = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: self,
        userDriverDelegate: nil
    )
    private var updater: SPUUpdater? { updaterController.updater }
    #endif

    private override init() {
        super.init()
        NSLog("Module initialized: UpdateManager")
    }
}

extension UpdateManager {

    func scheduleCheckOnAppStartIfNeeded() {
        guard Options.shared.update.checkOnAppStart else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.checkForUpdatesInBackground()
        }
    }

    func checkForUpdates() {
        updater?.checkForUpdates()
    }

    func checkForUpdatesInBackground() {
        updater?.checkForUpdatesInBackground()
    }
}

extension UpdateManager: SPUUpdaterDelegate {

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        Options.shared.update.includingBetaVersion ? ["beta"] : []
    }

    #if DEBUG
    // Automatic downloads bypass the interactive choice handled by DebugUpdateDriver.
    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate item: SUAppcastItem, updateCheck: SPUUpdateCheck) throws {
        if updateCheck == .updatesInBackground && updater.automaticallyDownloadsUpdates &&
            !item.isInformationOnlyUpdate && !item.isMajorUpgrade {
            throw DebugUpdateDriver.installationError
        }
    }
    #endif
}

#if DEBUG
// Both Debug bundle IDs use the public feed. Its archives contain Mos.app, which
// Sparkle cannot match to Mos Debug.app and reports as a generic signing error.
final class DebugUpdateDriver: SPUStandardUserDriver {
    static let installationError = NSError(domain: "com.caldis.Mos.Update", code: 1, userInfo: [
        NSLocalizedDescriptionKey: NSLocalizedString("Mos Debug can’t install this update", comment: "Debug build update alert title"),
        NSLocalizedRecoverySuggestionErrorKey: NSLocalizedString("Open Mos.app to install this update. To update Mos Debug, rebuild it in Xcode.", comment: "How to update the release and development builds of Mos")
    ])

    override func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState,
                                  reply: @escaping (SPUUserUpdateChoice) -> Void) {
        super.showUpdateFound(with: appcastItem, state: state) { [weak self] choice in
            let response = Self.response(to: choice, stage: state.stage)
            reply(response.choice)
            if let error = response.error {
                // Let Sparkle close the release notes window before presenting the alert.
                DispatchQueue.main.async {
                    self?.showUpdaterError(error, acknowledgement: {})
                }
            }
        }
    }

    static func response(to choice: SPUUserUpdateChoice, stage: SPUUserUpdateStage)
        -> (choice: SPUUserUpdateChoice, error: NSError?) {
        guard choice == .install else { return (choice, nil) }
        // Dismissing a staged installation would still install it on quit.
        return (stage == .installing ? .skip : .dismiss, installationError)
    }
}
#endif

