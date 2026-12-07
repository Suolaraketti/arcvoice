#if os(iOS)
import BackgroundTasks
import Foundation

/// Asks iOS for time on the charger to render audio ahead.
///
/// The app only runs in the background while it is playing. A phone left
/// charging overnight with the book paused would prepare nothing, so the app
/// asks for a processing task that needs external power. iOS runs those when
/// the phone is plugged in and idle, for a few minutes at a time, and decides
/// when: there is no promise of how often.
enum BackgroundPreparation {

    /// Also listed under BGTaskSchedulerPermittedIdentifiers in Info.plist.
    static let identifier = "com.kaczmarowski.arcvoice.prepare"

    /// Must be called before the app finishes launching.
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            // Ask again now, so a night on the charger gets more than one turn.
            schedule()
            let work = Task { @MainActor in
                await AppModel.shared.prepareAheadInBackground()
                task.setTaskCompleted(success: !Task.isCancelled)
            }
            task.expirationHandler = { work.cancel() }
        }
    }

    /// Called when the app leaves the screen.
    static func schedule() {
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresExternalPower = true
        request.requiresNetworkConnectivity = false
        // Fails in the Simulator, which has no background tasks. Nothing to do.
        try? BGTaskScheduler.shared.submit(request)
    }
}
#endif
