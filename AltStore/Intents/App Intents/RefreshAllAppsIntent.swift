//
//  RefreshAllAppsIntent.swift
//  AltStore
//
//  Created by Riley Testut on 8/18/23.
//  Copyright © 2023 Riley Testut. All rights reserved.
//

import AppIntents
import Minimuxer

// Shouldn't conform types we don't own to protocols we don't own, so make custom
// NSError subclass that conforms to CustomLocalizedStringResourceConvertible instead.
//
// Would prefer to just conform ALTLocalizedError to CustomLocalizedStringResourceConvertible,
// but that can't be done without raising minimum version for ALTLocalizedError to iOS 16 :/
@available(iOS 16, tvOS 16, *)
class IntentError: NSError, CustomLocalizedStringResourceConvertible, @unchecked Sendable
{
    var localizedStringResource: LocalizedStringResource {
        return "\(self.localizedDescription)"
    }
    
    init(_ error: some Error)
    {
        let serializedError = (error as NSError).sanitizedForSerialization()
        super.init(domain: serializedError.domain, code: serializedError.code, userInfo: serializedError.userInfo)
    }
    
    required init?(coder: NSCoder)
    {
        super.init(coder: coder)
    }
}

@available(iOS 17.0, tvOS 17.0, *)
struct InstallIPAIntent: AppIntent, ProgressReportingIntent
{
    static var title: LocalizedStringResource = "Install IPA"
    static var description = IntentDescription("Installs an IPA file with SideStore.")
    static var openAppWhenRun = false

    @Parameter(title: "IPA File")
    var ipaFile: IntentFile

    static var parameterSummary: some ParameterSummary {
        Summary("Install \(\.$ipaFile)")
    }

    init()
    {
        self.progress.completedUnitCount = 0
        self.progress.totalUnitCount = 1
    }

    func perform() async throws -> some IntentResult
    {
        do
        {
            try await DatabaseManager.shared.start()

            let temporaryDirectory = FileManager.default.uniqueTemporaryURL()
            defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

            try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)

            let ipaURL = temporaryDirectory.appendingPathComponent("App.ipa")
            try self.ipaFile.data.write(to: ipaURL)

            let intentProgress = self.progress
            _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<InstalledApp, Error>) in
                let group = AppManager.shared.install(.url(ipaURL)) { result in
                    continuation.resume(with: result)
                }
                intentProgress.addChild(group.progress, withPendingUnitCount: 1)
            }

            return .result()
        }
        catch
        {
            let intentError = IntentError(error)
            throw intentError
        }
    }
}


@available(iOS 17.0, tvOS 17.0, *)
extension RefreshAllAppsIntent
{
    private actor OperationActor
    {
        private(set) var operation: BackgroundRefreshAppsOperation?
        
        func set(_ operation: BackgroundRefreshAppsOperation?)
        {
            self.operation = operation
        }
    }
}

@available(iOS 17.0, tvOS 17.0, *)
struct RefreshAllAppsIntent: AppIntent, CustomIntentMigratedAppIntent, PredictableIntent, ProgressReportingIntent, ForegroundContinuableIntent
{
    static let intentClassName = "RefreshAllIntent"
    
    static var title: LocalizedStringResource = "Refresh All Apps"
    static var description = IntentDescription("Refreshes your sideloaded apps to prevent them from expiring.")
    
    static var parameterSummary: some ParameterSummary {
        Summary("Refresh All Apps")
    }
    
    static var predictionConfiguration: some IntentPredictionConfiguration {
        IntentPrediction {
            DisplayRepresentation(
                title: "Refresh All Apps",
                subtitle: ""
            )
        }
    }
    
    let presentsNotifications: Bool
    
    private let operationActor = OperationActor()
    
    init(presentsNotifications: Bool)
    {
        self.presentsNotifications = presentsNotifications
        
        self.progress.completedUnitCount = 0
        self.progress.totalUnitCount = 1
    }
    
    init()
    {
        // Arm the finished notification from the start, so a refresh
        // that completes within the ~20s early-return deadline still
        // posts the completion notification (success count + earliest
        // expiry, subject to the master renewal-notification switch
        // and modes in RenewalNotificationPolicy). Previously this was
        // false and only the timeout branch armed it, so a fast
        // Shortcuts refresh showed only the dialog and never notified.
        // The widget intent already constructs with true.
        self.init(presentsNotifications: true)
    }
    
    func perform() async throws -> some IntentResult & ProvidesDialog
    {
        do
        {
            // The clock starts at intent invocation, before the boot
            // gate, so the boot wait and the refresh share one deadline.
            let start = ContinuousClock.now

            // Wait briefly for the boot sequence to settle (at most 5s).
            // If it has not settled, proceed anyway and let the
            // downstream readiness checks fail fast with a real error.
            let bootReady = await AppBootManager.shared.waitUntilReady(timeout: 5)
            if !bootReady
            {
                debugLog("[RefreshAllAppsIntent] Boot has not settled after 5s; proceeding anyway.")
            }

            // Shared absolute deadline from intent start: the guest must
            // return by ~20s no matter how long boot took, so a 5s boot
            // wait leaves only ~15s before the early return.
            let isGuest = Self.isLiveContainerGuest
            let deadline: ContinuousClock.Instant = start + .seconds(isGuest ? 20 : 27)

            let finishedInTime = try await withThrowingTaskGroup(of: Bool.self) { taskGroup in
                taskGroup.addTask {
                    try await self.refreshAllApps()
                    return true
                }

                taskGroup.addTask {
                    try await Task.sleep(until: deadline)
                    throw OperationError.timedOut
                }

                do
                {
                    for try await finished in taskGroup.prefix(1)
                    {
                        // We only care about the first child task to complete.
                        taskGroup.cancelAll()
                        return finished
                    }
                }
                catch OperationError.timedOut
                {
                    // We took too long to finish and return the final result,
                    // so we'll now present a normal notification when finished.
                    let operation = await self.operationActor.operation
                    operation?.presentsFinishedNotification = true

                    // A guest hosted inside another app can never come to the
                    // foreground on its own, so the request would suspend forever
                    // there; skip it and return the background result instead.
                    // The armed finished notification reports the real outcome.
                    if !isGuest
                    {
                        try await self.requestToContinueInForeground()
                    }
                }

                return false
            }

            if finishedInTime
            {
                return .result(dialog: "All apps have been refreshed.")
            }

            if isGuest
            {
                // The refresh is still running in the background; do not
                // claim it finished. The armed notification reports the
                // real outcome when it completes.
                return .result(dialog: "Refresh continues in the background.")
            }

            return .result(dialog: "All apps have been refreshed.")
        }
        catch
        {
            let intentError = IntentError(error)
            throw intentError
        }
    }

    /// True when this intent runs inside a guest app hosted by another
    /// app (LiveProcess). The host sets LC_HOME_PATH for the guest
    /// process; a standalone app does not have it.
    private static var isLiveContainerGuest: Bool {
        ProcessInfo.processInfo.environment["LC_HOME_PATH"] != nil
    }
}

@available(iOS 17.0, tvOS 17.0, *)
private extension RefreshAllAppsIntent
{
    func refreshAllApps() async throws
    {
        try await DatabaseManager.shared.start()
        
        let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        let installedApps = await context.perform { InstalledApp.fetchAppsForRefreshingAll(in: context) }
        
        // Snapshot the network now: the pipeline records this refresh
        // with the method (see PipelineRunner.perform). Without it the
        // group method is nil and no RefreshAttempt is recorded at all,
        // so a Shortcuts refresh leaves no history entry even when it
        // succeeds. Dropped by the .45 official restore; the legacy
        // handler, AppDelegate and the cellular coordinator all pass it.
        let method = RefreshMethod.intentMethod(isWifiSatisfied: minimuxer.network.isWifiSatisfied)
        
        try await withCheckedThrowingContinuation { continuation in
            let operation = try? AppManager.shared.backgroundRefresh(installedApps, presentsNotifications: self.presentsNotifications, method: method) { (result) in
                do
                {
                    let results = try result.get()
                    
                    for (_, result) in results
                    {
                        guard case let .failure(error) = result else { continue }
                        throw error
                    }
                    
                    continuation.resume()
                }
                catch OperationError.noInstalledApps
                {
                    continuation.resume()
                }
                catch
                {
                    continuation.resume(throwing: error)
                }
            }
            
            guard let operation else {
                debugLog("[RefreshAllAppsIntent] backgroundRefresh instance is nil")
                return 
            }
            
            operation.ignoresServerNotFoundError = false
            
            self.progress.addChild(operation.progress, withPendingUnitCount: 1)
            
            Task {
                await self.operationActor.set(operation)
            }
        }
    }
}
