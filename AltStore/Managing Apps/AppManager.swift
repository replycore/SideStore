//
//  AppManager.swift
//  AltStore
//
//  Created by Riley Testut on 5/29/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

import Foundation
import CoreData
@preconcurrency import UIKit
import SideSign
import UserNotifications
import MobileCoreServices
import Intents
import Combine
import UniformTypeIdentifiers

extension AppManager
{
    static let didFetchSourceNotification = Notification.Name("io.sidestore.AppManager.didFetchSource")
    static let didAddSourceNotification = Notification.Name("io.sidestore.AppManager.didAddSource")
    static let didRemoveSourceNotification = Notification.Name("io.sidestore.AppManager.didRemoveSource")
    static let willInstallAppFromNewSourceNotification = Notification.Name("io.sidestore.AppManager.willInstallAppFromNewSource")
    
    static let expirationWarningNotificationID = "sidestore-expiration-warning"
    static let enableJITResultNotificationID = "sidestore-enable-jit"
}

final class AppManager: ObservableObject, @unchecked Sendable
{
    static let shared = AppManager()

    lazy var pipelineRunner: PipelineRunner = {
        PipelineRunner(
            progress: self, 
            context: self, 
            logger: self, 
            defaultEntitlements: OperationEntitlements.defaultAdditionalEntitlements
        )
    }()

    @Published
    private(set) var updateSourcesResult: Result<Void, Error>? // nil == loading
    
    @Published private var installationProgress = [String: Progress]()
    @Published private var refreshProgress = [String: Progress]()
    private var cancellables: Set<AnyCancellable> = []
    
    private let progressLock = NSLock()
    
    private init() {
        /// Every time refreshProgress is changed, update all InstalledApps in memory
        /// so that app.isRefreshing == refreshProgress.keys.contains(app.bundleID)
        ///
        self.$refreshProgress
            .receive(on: RunLoop.main)
            .map(\.keys)
            .flatMap { (bundleIDs) in
                DatabaseManager.shared.viewContext.registeredObjects.publisher
                    .compactMap { $0 as? InstalledApp }
                    .map { ($0, bundleIDs.contains($0.bundleIdentifier)) }
            }
            .sink { (installedApp, isRefreshing) in
                if installedApp.isRefreshing != isRefreshing {
                    installedApp.isRefreshing = isRefreshing
                }
            }
            .store(in: &self.cancellables)
    }

    func reconcileInstalledApps() async {
        guard !self.isActivelyManagingAnyApp else {
            debugLog("[AppManager] Skipping reconcileInstalledApps: operations in progress")
            return
        }

        let dbBackgroundContext = DatabaseManager.shared.persistentContainer.newBackgroundContext()

        do {
            let (activeBundleIDs, activeSignatures, altStoreApp) = try await dbBackgroundContext.perform {
                let installedApps = InstalledApp.all(in: dbBackgroundContext)
                var altStore: InstalledApp?

                #if !targetEnvironment(simulator)
                let legacyApps = Set(UserDefaults.standard.legacySideloadedApps ?? [])

                for app in installedApps {
                    if app.bundleIdentifier == StoreApp.altstoreAppID {
                        altStore = app
                        continue
                    }

                    guard app.isActive, !self.isActivelyManagingApp(withBundleID: app.bundleIdentifier) else { continue }

                    let isDeclared = UTType(app.installedAppUTI)?.isDeclared ?? false
                    guard !isDeclared, !legacyApps.contains(app.bundleIdentifier) else { continue }

                    CacheResignedMetadataOperation.clearCustomizations(for: app)
                    dbBackgroundContext.delete(app)
                    if var patched = UserDefaults.standard.patchedApps {
                        patched.removeAll { $0 == app.bundleIdentifier }
                        UserDefaults.standard.patchedApps = patched
                    }
                }

                if dbBackgroundContext.hasChanges {
                    try dbBackgroundContext.save()
                }
                #else
                altStore = installedApps.first { $0.bundleIdentifier == StoreApp.altstoreAppID }
                #endif

                let active = installedApps.filter { !$0.isDeleted }
                let ids = Set(active.map(\.resignedBundleIdentifier))
                let sigs = Set(active.compactMap(\.appBundleFingerprint))

                return (ids, sigs, altStore)
            }

            await scheduleExpirationWarning(for: altStoreApp, in: dbBackgroundContext)

            CacheAppOperation.pruneUnusedCaches(activeSignatures: activeSignatures, activeBundleIDs: activeBundleIDs) { [weak self] in
                self?.isActivelyManagingApp(withBundleID: $0) ?? false
            }
        } catch {
            debugLog("[AppManager] Error reconciling installed apps: \(error)")
        }
    }

    private func scheduleExpirationWarning(for altStoreApp: InstalledApp?, in context: NSManagedObjectContext) async {
        #if !targetEnvironment(simulator)
        guard let altStoreApp else { return }
        do {
            let opContext = StandaloneOperationContext(steps: .scheduleExpirationWarningNotification, dbBackgroundContext: context)
            let op = try ScheduleExpirationWarningNotificationOperation(installedApp: altStoreApp, context: opContext)
            try await op.execute()
        } catch {
            debugLog("[AppManager] Failed to schedule expiration notification: \(error)")
        }
        #endif
    }
    


    func appsToDeactivate(for installedApp: InstalledApp) -> [InstalledApp]? {
        guard !UserDefaults.standard.isAppLimitDisabled,
              let activeAppsLimit = UserDefaults.standard.activeAppsLimit
        else { return nil }

        let activeApps = InstalledApp.fetchActiveApps(in: DatabaseManager.shared.viewContext)
            .filter { $0.resignedBundleIdentifier != installedApp.resignedBundleIdentifier }
            .filter { ($0.team?.type ?? .unknown) == .free }
            .sorted { ($0.name, $0.refreshedDate) < ($1.name, $1.refreshedDate) }

        let activeAppsCount = activeApps.map(\.requiredActiveSlots).reduce(0, +)
        let availableActiveApps = max(activeAppsLimit - activeAppsCount, 0)

        guard installedApp.requiredActiveSlots > availableActiveApps else { return nil }
        return activeApps.filter { $0.bundleIdentifier != StoreApp.altstoreAppID }
    }
    
    func clearAppCache(completion: @escaping (Result<Void, Error>) -> Void)
    {
        Task.detached {
            do {
                let dbBackgroundContext = DatabaseManager.shared.persistentContainer.newBackgroundContext()
                let context = StandaloneOperationContext(steps: .clearAppCache, dbBackgroundContext: dbBackgroundContext)
                try await ClearAppCacheOperation(context: context).execute()
                completion(.success(()))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func fetchSource(sourceURL: URL, managedObjectContext: NSManagedObjectContext) async throws -> Source
    {
        try await withCheckedThrowingContinuation { continuation in
            do {
                try fetchSource(sourceURL: sourceURL, managedObjectContext: managedObjectContext) { result in
                    continuation.resume(with: result)
                }
            }catch {
                continuation.resume(throwing: error)
            }
        }
    }
    
    func fetchSources() async throws -> (Set<Source>, NSManagedObjectContext)
    {
        try await withCheckedThrowingContinuation { continuation in
            fetchSources { result in
                continuation.resume(with: result)
            }
        }
    }
    
    func add(@AsyncManaged _ source: Source,
             message: String? = NSLocalizedString("Make sure to only add sources that you trust.", comment: ""),
             presentingViewController: UIViewController) async throws
    {
        let (sourceName, sourceURL) = await $source.perform { ($0.name, $0.sourceURL) }
        
        let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        async let fetchedSource = try await self.fetchSource(sourceURL: sourceURL, managedObjectContext: context) // Fetch source async while showing alert.

        let title = String(format: NSLocalizedString("Would you like to add the source “%@”?", comment: ""), sourceName)
        let action = await UIAlertAction(title: NSLocalizedString("Add Source", comment: ""), style: .default)
        try await presentingViewController.presentConfirmationAlert(title: title, message: message ?? "", primaryAction: action)

        // Wait for fetch to finish before saving context to make
        // sure there isn't already a source with this identifier.
        let sourceExists = try await fetchedSource.isAdded()
        
        // This is just a sanity check, so pass nil for existingSource to keep code simple.
        guard !sourceExists else { throw SourceError.duplicate(source, existingSource: nil) }
        
        try await context.performAsync {
            try context.save()
        }
        
        NotificationCenter.default.post(name: AppManager.didAddSourceNotification, object: source)
    }
    
    func remove(@AsyncManaged _ source: Source, presentingViewController: UIViewController) async throws
    {
        let (sourceName, sourceID) = await $source.perform { ($0.name, $0.identifier) }
        guard sourceID != Source.altStoreIdentifier else {
            throw OperationError.forbidden(failureReason: NSLocalizedString("The default SideStore source cannot be removed.", comment: ""))
        }
        
        let title = String(format: NSLocalizedString("Are you sure you want to remove the source “%@”?", comment: ""), sourceName)
        let message = NSLocalizedString("Any apps you've installed from this source will remain, but they'll no longer receive any app updates.", comment: "")
        let action = await UIAlertAction(title: NSLocalizedString("Remove Source", comment: ""), style: .destructive)
        try await presentingViewController.presentConfirmationAlert(title: title, message: message, primaryAction: action)
        
        let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        try await context.performAsync {
            let predicate = NSPredicate(format: "%K == %@", #keyPath(Source.identifier), sourceID)
            guard let source = Source.first(satisfying: predicate, in: context) else { return } // Doesn't exist == success.
            
            context.delete(source)
            try context.save()
        }
        
        NotificationCenter.default.post(name: AppManager.didRemoveSourceNotification, object: source)
    }
    
    @discardableResult
    func fetchSource(sourceURL: URL,
                     managedObjectContext: NSManagedObjectContext,
                     completionHandler: @escaping (Result<Source, Error>) -> Void) throws -> FetchSourceOperation
    {
        let context = StandaloneOperationContext(steps: [], dbBackgroundContext: managedObjectContext)
        let fetchSourceOperation = try FetchSourceOperation(sourceURL: sourceURL, context: context)
        Task.detached {
            do {
                let source = try await fetchSourceOperation.execute()
                completionHandler(.success(source))
            } catch {
                completionHandler(.failure(error))
            }
        }
        return fetchSourceOperation
    }
    
    func fetchSources(completionHandler: @escaping (Result<(Set<Source>, NSManagedObjectContext), FetchSourcesError>) -> Void)
    {
        Task.detached(priority: .utility) {
            let managedObjectContext = DatabaseManager.shared.persistentContainer.newBackgroundContext()
            
            var sourceData = [(objectID: NSManagedObjectID, sourceURL: URL)]()
            
            managedObjectContext.performAndWait {
                let sources = Source.all(in: managedObjectContext)
                sourceData = sources.map { ($0.objectID, $0.sourceURL) }
            }
            
            guard !sourceData.isEmpty else {
                completionHandler(.failure(.init(OperationError.noSources)))
                return
            }
            
            var taskResults = [(NSManagedObjectID, Result<NSManagedObjectID, Error>)]()
            
            await withTaskGroup(of: (NSManagedObjectID, Result<NSManagedObjectID, Error>).self) { taskGroup in
                for data in sourceData {
                    taskGroup.addTask {
                        do {
                            let context = StandaloneOperationContext(steps: [], dbBackgroundContext: managedObjectContext)
                            let fetchSourceOperation = try FetchSourceOperation(sourceURL: data.sourceURL, context: context)
                            let fetchedSource = try await fetchSourceOperation.execute()
                            return (data.objectID, .success(fetchedSource.objectID)) // objectID is thread-safe
                        } catch {
                            return (data.objectID, .failure(error))
                        }
                    }
                }
                for await result in taskGroup {
                    taskResults.append(result)
                }
            }
            
            
            await managedObjectContext.perform {
                var fetchedSources = Set<Source>()
                var errors = [Source: Error]()
                
                for (objectID, result) in taskResults {
                    let source = managedObjectContext.object(with: objectID) as! Source
                    switch result {
                    case .success(let fetchedObjectID):
                        fetchedSources.insert(managedObjectContext.object(with: fetchedObjectID) as! Source)
                    case .failure(let nsError as NSError):
                        let title = String(format: NSLocalizedString("Unable to Refresh “%@” Source", comment: ""), source.name)
                        let error = nsError.withLocalizedTitle(title)
                        errors[source] = error
                        source.error = error.sanitizedForSerialization()
                    }
                }
                
                do {
                    if managedObjectContext.hasChanges {
                        try managedObjectContext.save()
                    }
                } catch {
                    debugLog("Failed to save managedObjectContext in fetchSources: \(error.localizedDescription)")
                }
                
                if !errors.isEmpty {
                    let sourcesSet = Set(sourceData.compactMap { managedObjectContext.object(with: $0.objectID) as? Source })
                    completionHandler(.failure(.init(sources: sourcesSet, errors: errors, context: managedObjectContext)))
                } else {
                    completionHandler(.success((fetchedSources, managedObjectContext)))
                }
                NotificationCenter.default.post(name: AppManager.didFetchSourceNotification, object: self)
            }
        }
    }
    
    func syncAppIDs(completionHandler: @escaping (Result<Void, Error>) -> Void)
    {
        guard AuthManager.shared.isAuthenticated else {
            debugLog("[AppManager] syncAppIDs: User is unauthenticated. Skipping syncAppIDs.")
            completionHandler(.failure(OperationError.notAuthenticated))
            return
        }
        
        Task.detached(priority: .utility) {
            do {
                let managedObjectContext = self.getValidDbContext()
                let context = StandaloneOperationContext(steps: .syncAppIDs, dbBackgroundContext: managedObjectContext)
                try await AuthManager.shared.getAuthenticatedSession()
                
                let syncAppIDsOperation = try SyncAppIDsOperation(context: context)
                try await syncAppIDsOperation.execute()
                completionHandler(.success(()))
            } catch {
                completionHandler(.failure(error))
            }
        }
    }
    
    @discardableResult
    func updateKnownSources(completionHandler: @escaping (Result<([KnownSource], [KnownSource]), Error>) -> Void) -> UpdateKnownSourcesOperation
    {
        let updateKnownSourcesOperation = UpdateKnownSourcesOperation()
        Task.detached(priority: .utility) {
            do {
                let result = try await updateKnownSourcesOperation.execute()
                completionHandler(.success(result))
            } catch {
                completionHandler(.failure(error))
            }
        }
        return updateKnownSourcesOperation
    }
    
    func updateAllSources(completion: @escaping (Result<Void, Error>) -> Void)
    {
        self.updateSourcesResult = nil
        
        self.fetchSources() { (result) in
            do
            {
                // Check if the result is failure and rethrow
                if case .failure(let error) = result {
                    throw error  // Rethrow the error
                }
                
                do
                {
                    let (_, context) = try result.get()
                    try context.save()
                    
                    DispatchQueue.main.async {
                        self.updateSourcesResult = .success(())
                        completion(.success(()))
                    }
                }
                catch let error as AppManager.FetchSourcesError
                {
                    try error.managedObjectContext?.save()
                    throw error
                }
                catch let mergeError as MergeError
                {
                    guard let sourceID = mergeError.sourceID else { throw mergeError }
                    
                    let sanitizedError = (mergeError as NSError).sanitizedForSerialization()
                    DatabaseManager.shared.persistentContainer.performBackgroundTask { context in
                        do
                        {
                            guard let source = Source.first(satisfying: NSPredicate(format: "%K == %@", #keyPath(Source.identifier), sourceID), in: context) else { return }
                            
                            source.error = sanitizedError
                            try context.save()
                        }
                        catch
                        {
                            debugLog("Failed to assign error \(sanitizedError.localizedErrorCode) to source \(sourceID). \(error.localizedDescription)")
                        }
                    }
                    
                    throw mergeError
                }
            }
            catch var error as NSError
            {
                if error.localizedTitle == nil
                {
                    error = error.withLocalizedTitle(NSLocalizedString("Unable to Refresh Store", comment: ""))
                }
                
                DispatchQueue.main.async {
                    self.updateSourcesResult = .failure(error)
                    completion(.failure(error))
                }
            }
        }
    }

    @discardableResult
    func install(_ target: InstallTarget,
                 presentingViewController: UIViewController? = nil,
                 dbBackgroundContext: NSManagedObjectContext? = nil,
                 context: StandaloneOperationContext? = nil,
                 completionHandler: @escaping (Result<InstalledApp, Error>) -> Void) -> RefreshGroup
    {
        debugLog("[AppManager] install() called for target: \(target)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext(dbBackgroundContext ?? context?.dbBackgroundContext)

        let app = self.resolveApp(for: target)

        // Step progress: show the download steps (准备 → 下载 → 签名 →
        // 安装) in the My Apps progress card, with the app name in the
        // nav-bar pill. The card disappears when the install finishes.
        let stepTaskID = StepProgressCenter.shared.begin(kind: .download, prompt: app.name)

        return self.pipelineRunner.performSingleOperation(
            .install(app),
            handler: pipelineHandler,
            dbContext: dbContext,
            completionHandler: { result in
                StepProgressCenter.shared.finish(stepTaskID)
                if case .success(let installedApp) = result,
                   UserDefaults.standard.isAutoLaunchAppAfterInstallEnabled,
                   installedApp.bundleIdentifier != StoreApp.altstoreAppID {
                    Task { @MainActor in
                        UIApplication.shared.open(installedApp.openAppURL)
                    }
                }
                completionHandler(result)
            }
        )
    }

    private func resolveApp(for target: InstallTarget) -> AppProtocol {
        switch target {
        case .app(let app):
            return app
        case .url(let url):
            if url.isFileURL,
               let packageType = PackageType(url: url),
               let (bundleID, appName) = try? Self.readAppMetadata(from: url, packageType: packageType) {
                return AnyApp(name: appName, bundleIdentifier: bundleID, url: url, storeApp: nil)
            }
            let name = url.deletingPathExtension().lastPathComponent
            return AnyApp(name: name, bundleIdentifier: name, url: url, storeApp: nil)
        }
    }

    private static func readAppMetadata(from url: URL, packageType: PackageType) throws -> (bundleIdentifier: String, name: String) {
        switch packageType {
        case .ipa:
            let reader = try Archive.Reader.open(at: url)
            try reader.goToFirstFile()
            var plistData: Data?
            repeat {
                let filename = try reader.currentFilename()
                let components = filename.components(separatedBy: "/")
                if components.count == 3 && components[0] == "Payload" && components[1].hasSuffix(".app") && components[2] == "Info.plist" {
                    plistData = try reader.readCurrentFile()
                    break
                }
            } while reader.goToNextFile()

            guard let data = plistData else {
                throw OperationError.invalidApp(reason: "Archive missing valid Payload/*.app/Info.plist")
            }
            let parser = try InfoPlistParser(data: data)
            guard let bundleIdentifier = parser.bundleIdentifier, !bundleIdentifier.isEmpty else {
                throw OperationError.invalidApp(reason: "Archive missing valid bundle identifier in Info.plist")
            }
            let appName = parser.displayName ?? parser.bundleName ?? url.deletingPathExtension().lastPathComponent
            return (bundleIdentifier, appName)

        case .app:
            let parser = try InfoPlistParser(bundleURL: url)
            guard let bundleIdentifier = parser.bundleIdentifier, !bundleIdentifier.isEmpty else {
                throw OperationError.invalidApp(reason: "Invalid Info.plist in app directory")
            }
            let appName = parser.displayName ?? parser.bundleName ?? url.lastPathComponent
            return (bundleIdentifier, appName)
        }
    }
    
    @discardableResult
    func update(_ installedApp: InstalledApp,
                to version: AppVersion? = nil,
                presentingViewController: UIViewController?,
                completionHandler: @escaping (Result<InstalledApp, Error>) -> Void) -> Progress
    {
        debugLog("[AppManager] update() called for app: \(installedApp.bundleIdentifier)")
        guard let appVersion = version ?? installedApp.storeApp?.latestSupportedVersion else {
            completionHandler(.failure(OperationError.missingUpdate(appName: installedApp.name)))
            return Progress.discreteProgress(totalUnitCount: 1)
        }
        guard appVersion as AnyObject !== installedApp else {
            completionHandler(.failure(OperationError.invalidParameters("Make sure we never accidentally 'update' to already installed app.")))
            return Progress.discreteProgress(totalUnitCount: 1)
        }
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()

        // Step progress: same download steps as install, with the app
        // name in the nav-bar pill.
        let stepTaskID = StepProgressCenter.shared.begin(kind: .download, prompt: installedApp.name)

        let group = self.pipelineRunner.performSingleOperation(
            .update(appVersion, customBundleIdentifier: installedApp.customBundleIdentifier), 
            handler: pipelineHandler, 
            dbContext: dbContext, 
            completionHandler: { result in
                // Success shows the terminal step; failure leaves the
                // bar at the step where it stopped instead of jumping
                // to all-complete (a failed update used to show all
                // four download steps orange while the toast reported
                // failure).
                switch result {
                case .success: StepProgressCenter.shared.finish(stepTaskID)
                case .failure: StepProgressCenter.shared.fail(stepTaskID)
                }
                completionHandler(result)
            }
        )
        return group.progress
    }
    
    /// Which refresh step sequence the My Apps progress card shows.
    /// Determined from live state, not from the caller's method.
    /// Priority (highest first), matching turnOffDataIfNeeded, where
    /// the Silent guard also comes first: Silent ON always means the
    /// 4-step direct sequence (no toggle ever happens — the workflow
    /// coordinator toggle path, requestToggleAndWait, is never
    /// reached under Silent, because turnOffDataIfNeeded returns at
    /// the Silent guard before the coordinator branch and
    /// turnOnDataIfNeeded has nothing to restore); then a four-step
    /// workflow session owns the data toggle (jumps); then WiFi
    /// needs no toggle; then an override set + reachable refreshes
    /// directly in-app; otherwise the two Shortcuts jumps. The
    /// toggle steps （关数据/开数据） are shown ONLY when a data
    /// toggle will actually happen.
    private func refreshProgressKind() -> StepProgressKind {
        // Silent first: it outranks everything, matching
        // turnOffDataIfNeeded. With Silent ON no data toggle ever
        // happens, so the kind must be direct (4 steps) even when a
        // workflow session is active; returning jumps there would
        // show 关数据/开数据 steps that never execute.
        if CellularRefreshManager.shared.isSilent {
            return .refreshCellularDirect
        }
        if #available(iOS 17.0, tvOS 17.0, *), CellularWorkflowCoordinator.shared.hasActiveSession {
            return .refreshCellularJumps
        }
        if minimuxer.network.isWifiSatisfied {
            return .refreshWiFi
        }
        if CellularRefreshManager.shared.directRefreshOverrideActive {
            return .refreshCellularDirect
        }
        return .refreshCellularJumps
    }

    private func refreshProgressPrompt(for kind: StepProgressKind) -> String {
        switch kind {
        case .refreshWiFi:
            return StepProgressCenter.localized("WiFi Refresh")
        case .download, .refreshCellularDirect, .refreshCellularJumps:
            return StepProgressCenter.localized("Cellular Refreshing")
        }
    }

    @discardableResult
    func refresh(_ installedApps: [InstalledApp],
                 presentingViewController: UIViewController?,
                 dbContext: NSManagedObjectContext? = nil,
                 group: RefreshGroup? = nil,
                 method: RefreshMethod? = nil) -> RefreshGroup
    {
        debugLog("[AppManager] refresh() called for apps: \(installedApps.map { $0.bundleIdentifier })")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        
        let actualGroup: RefreshGroup
        if let group = group {
            actualGroup = group
        } else {
            let context = self.getValidDbContext(dbContext)
            actualGroup = RefreshGroup(dbContext: context)
        }
        actualGroup.refreshMethod = method

        // Step progress: show the refresh steps in the My Apps
        // progress card (准备 → 获取描述文件 → 注入描述文件 → 完成,
        // with 关数据/开数据 around the injection on a jumps refresh).
        // The card disappears when the refresh finishes; a no-op for
        // an empty refresh.
        let stepTaskID: UUID?
        if installedApps.isEmpty {
            stepTaskID = nil
        } else {
            let kind = self.refreshProgressKind()
            stepTaskID = StepProgressCenter.shared.begin(kind: kind, prompt: self.refreshProgressPrompt(for: kind))
        }

        actualGroup.activeTask = Task.detached {
            do {
                try await self.pipelineRunner.perform(installedApps.map { .refresh($0) }, handler: pipelineHandler, group: actualGroup)
                if let stepTaskID = stepTaskID {
                    StepProgressCenter.shared.finish(stepTaskID)
                }
            } catch {
                actualGroup.error = error
                // The pipeline failed before it could record (e.g.
                // minimuxer not ready / preflight). Record the failed
                // refresh here, before reporting it, so the history
                // (and the Apps-tab header) sees it. The success path
                // records inside PipelineRunner.perform instead.
                if let method = actualGroup.refreshMethod {
                    RefreshAttempt.record(method: method, result: .failure(error))
                }
                if let stepTaskID = stepTaskID {
                    StepProgressCenter.shared.finish(stepTaskID)
                }
                let results = Dictionary(uniqueKeysWithValues: installedApps.map { ($0.bundleIdentifier, Result<InstalledApp, Error>.failure(error)) })
                actualGroup.completionHandler?(results)
            }
        }
        
        return actualGroup
    }
    
    func activate(_ installedApp: InstalledApp, presentingViewController: UIViewController?, completionHandler: @escaping (Result<InstalledApp, Error>) -> Void)
    {
        debugLog("[AppManager] activate() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        self.pipelineRunner.performSingleOperation(.activate(installedApp), handler: pipelineHandler, dbContext: dbContext, completionHandler: completionHandler)
    }
    
    func deactivate(_ installedApp: InstalledApp, presentingViewController: UIViewController?, completionHandler: @escaping (Result<InstalledApp, Error>) -> Void)
    {
        debugLog("[AppManager] deactivate() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        self.pipelineRunner.performSingleOperation(.deactivate(installedApp), handler: pipelineHandler, dbContext: dbContext, completionHandler: completionHandler)
    }
    
    func deleteApp(_ installedApp: InstalledApp, presentingViewController: UIViewController?, completionHandler: @escaping (Result<InstalledApp, Error>) -> Void)
    {
        debugLog("[AppManager] deleteApp() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        self.pipelineRunner.performSingleOperation(.deleteApp(installedApp), handler: pipelineHandler, dbContext: dbContext, completionHandler: completionHandler)
    }
    
    @discardableResult
    func reinstall(_ installedApp: InstalledApp,
                  presentingViewController: UIViewController?,
                  completionHandler: @escaping (Result<InstalledApp, Error>) -> Void) -> RefreshGroup
    {
        debugLog("[AppManager] reinstall() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()

        // Step progress: same download steps as install, with the app
        // name in the nav-bar pill.
        let stepTaskID = StepProgressCenter.shared.begin(kind: .download, prompt: installedApp.name)

        return self.pipelineRunner.performSingleOperation(.reinstall(installedApp), handler: pipelineHandler, dbContext: dbContext, completionHandler: { result in
            StepProgressCenter.shared.finish(stepTaskID)
            completionHandler(result)
        })
    }
    
    @discardableResult
    func resign(_ installedApp: InstalledApp,
                alternateIconMode: AlternateIconMode = .preserve,
                presentingViewController: UIViewController?,
                completionHandler: @escaping (Result<InstalledApp, Error>) -> Void) -> RefreshGroup
    {
        debugLog("[AppManager] resign() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        return self.pipelineRunner.performSingleOperation(.resign(installedApp, alternateIconMode: alternateIconMode), handler: pipelineHandler, dbContext: dbContext, completionHandler: completionHandler)
    }
    
    func backup(_ installedApp: InstalledApp, presentingViewController: UIViewController?, completionHandler: @escaping (Result<InstalledApp, Error>) -> Void)
    {
        debugLog("[AppManager] backup() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        self.pipelineRunner.performSingleOperation(.backup(installedApp), handler: pipelineHandler, dbContext: dbContext, completionHandler: completionHandler)
    }
    
    func restore(_ installedApp: InstalledApp, presentingViewController: UIViewController?, completionHandler: @escaping (Result<InstalledApp, Error>) -> Void)
    {
        debugLog("[AppManager] restore() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        self.pipelineRunner.performSingleOperation(.restore(installedApp), handler: pipelineHandler, dbContext: dbContext, completionHandler: completionHandler)
    }
    
    func removeApp(_ installedApp: InstalledApp, presentingViewController: UIViewController? = nil, completionHandler: @escaping (Result<Void, Error>) -> Void)
    {
        debugLog("[AppManager] removeApp() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        self.pipelineRunner.performVoidOperation(.removeApp(installedApp), handler: pipelineHandler, dbContext: dbContext, completionHandler: completionHandler)
    }
    
    func removeDeactivatedApp(_ installedApp: InstalledApp, completionHandler: @escaping (Result<Void, Error>) -> Void)
    {
        self.removeApp(installedApp, completionHandler: completionHandler)
    }
    
    func enableJIT(for installedApp: InstalledApp, completionHandler: @escaping (Result<Void, Error>) -> Void)
    {
        Task.detached {
            debugLog("[AppManager] enableJIT() called for app: \(installedApp.bundleIdentifier)")
            let dbBackgroundContext = DatabaseManager.shared.persistentContainer.newBackgroundContext()
            let context = StandaloneOperationContext(steps: .enableJIT, dbBackgroundContext: dbBackgroundContext)
            do {
                let enableJITOperation = try EnableJITOperation(installedApp: installedApp, context: context)
                do {
                    _ = try await enableJITOperation.execute()
                    completionHandler(.success(()))
                } catch {
                    var appName: String = ""
                    installedApp.managedObjectContext?.performAndWait {
                        appName = installedApp.name
                    }
                    if appName.isEmpty { appName = installedApp.name }
                    let localizedTitle = String(format: NSLocalizedString("Failed to Enable JIT for %@", comment: ""), appName)
                    let mappedError = (error as NSError).withLocalizedTitle(localizedTitle)
                    self.log(error, operation: .enableJIT, app: installedApp)
                    completionHandler(.failure(mappedError))
                }
            } catch {
                completionHandler(.failure(error))
            }
        }
    }

    @discardableResult
    func backgroundRefresh(_ installedApps: [InstalledApp],
                           presentsNotifications: Bool = false,
                           method: RefreshMethod? = nil,
                           completionHandler: @escaping (Result<[String: Result<InstalledApp, Error>], Error>) -> Void) throws -> BackgroundRefreshAppsOperation
    {
        let dbBackgroundContext = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        let context = StandaloneOperationContext(steps: .backgroundRefreshApps, dbBackgroundContext: dbBackgroundContext)
        let backgroundRefreshAppsOperation = try BackgroundRefreshAppsOperation(installedApps: installedApps, context: context)
        backgroundRefreshAppsOperation.refreshMethod = method
        Task.detached {
            do {
                backgroundRefreshAppsOperation.presentsFinishedNotification = presentsNotifications
                
                let result = try await backgroundRefreshAppsOperation.execute()
                completionHandler(.success(result))
            } catch {
                completionHandler(.failure(error))
            }
        }
        return backgroundRefreshAppsOperation
    }
}

enum PackageType: String, CaseIterable, Sendable {
    case ipa
    case app

    init?(url: URL) {
        self.init(rawValue: url.pathExtension.lowercased())
    }
}

extension AppManager {
    enum InstallTarget: @unchecked Sendable, CustomStringConvertible {
        case url(URL)
        case app(AppProtocol)

        var description: String {
            switch self {
            case .url(let url): return "url(\(url.lastPathComponent))"
            case .app(let app): return "app(\(app.bundleIdentifier))"
            }
        }
    }
}
typealias InstallTarget = AppManager.InstallTarget

// MARK: - PipelineRunner Protocol Conformances
extension AppManager: PipelineProgress, PipelineExecutionContext, PipelineErrorLogger {
    
    private func makePipelineHandler(presentingViewController: UIViewController?) -> PipelineExecutionHandler {
        return PipelineHandler(
            isResignActive: presentingViewController is ResignAltStoreViewController,
            presenterProvider: { [weak presentingViewController] in
                presentingViewController?.presentedViewController ?? presentingViewController
            }
        )
    }

    private func getValidDbContext(_ context: NSManagedObjectContext? = nil) -> NSManagedObjectContext {
        context ?? DatabaseManager.shared.persistentContainer.newBackgroundContext()
    }


    

    func installationProgress(for app: AppProtocol) -> Progress?
    {
        return self.progressLock.withLock {
            self.installationProgress[app.bundleIdentifier]
        }
    }
    
    func refreshProgress(for app: AppProtocol) -> Progress?
    {
        return self.progressLock.withLock {
            let bundleID = app.bundleIdentifier
            
            guard let progress = self.refreshProgress[bundleID] ?? self.installationProgress[bundleID] else {
                return nil
            }
            
            guard !progress.isCancelled else {
                self.refreshProgress[bundleID] = nil
                self.installationProgress[bundleID] = nil
                return nil
            }
            
            return progress
        }
    }
    
    func isActivelyManagingApp(withBundleID bundleID: String) -> Bool
    {
        let isActivelyManaging = self.installationProgress.keys.contains(bundleID) || self.refreshProgress.keys.contains(bundleID)
        return isActivelyManaging
    }
    
    var isActivelyManagingAnyApp: Bool
    {
        return self.progressLock.withLock {
            !self.installationProgress.isEmpty || !self.refreshProgress.isEmpty
        }
    }
    
    func progress(for operation: AppOperation) -> Progress?
    {
        // Access outside critical section to avoid deadlock due to `bundleIdentifier` potentially calling performAndWait() on main thread.
        let bundleID = operation.bundleIdentifier
        
        return self.progressLock.withLock {
            switch operation
            {
            case .install, .update, .reinstall: 
                return self.installationProgress[bundleID]
            case .refresh, .activate, .deactivate, .deleteApp, .backup, .restore, .resign, .removeApp, .removeDeactivatedApp: 
                return self.refreshProgress[bundleID]
            }
        }
    }
    
    func set(_ progress: Progress?, for operation: AppOperation)
    {
        // Access outside critical section to avoid deadlock due to `bundleIdentifier` potentially calling performAndWait() on main thread.
        let bundleID = operation.bundleIdentifier
        let operationName = String(describing: operation.loggedErrorOperation)

        self.progressLock.withLock {
            switch operation
            {
            case .install, .update, .reinstall: 
                self.installationProgress[bundleID] = progress
            case .refresh, .activate, .deactivate, .deleteApp, .backup, .restore, .resign, .removeApp, .removeDeactivatedApp: 
                self.refreshProgress[bundleID] = progress
            }
            debugLog("[AppManager] setProgress: \(progress.map { "\($0)" } ?? "nil") for operation: .\(operationName), totalUnitCount: \(progress?.totalUnitCount ?? 0)")
        }
    }
    
    func getMappedError(for operation: AppOperation, error: Error) -> Error {
        var appName: String!
        if let app = operation.app as? (NSManagedObject & AppProtocol) {
            if let context = app.managedObjectContext {
                context.performAndWait {
                    appName = app.name
                }
            } else {
                appName = NSLocalizedString("Unknown App", comment: "")
            }
        } else {
            appName = operation.app.name
        }

        let localizedTitle: String
        switch operation
        {
            case .install:    localizedTitle = String(format: NSLocalizedString("Failed to Install %@",        comment: ""), appName)
            case .reinstall:  localizedTitle = String(format: NSLocalizedString("Failed to Reinstall %@",      comment: ""), appName)
            case .refresh:    localizedTitle = String(format: NSLocalizedString("Failed to Refresh %@",        comment: ""), appName)
            case .update:     localizedTitle = String(format: NSLocalizedString("Failed to Update %@",         comment: ""), appName)
            case .activate:   localizedTitle = String(format: NSLocalizedString("Failed to Activate %@",       comment: ""), appName)
            case .deactivate: localizedTitle = String(format: NSLocalizedString("Failed to Deactivate %@",     comment: ""), appName)
            case .deleteApp:  localizedTitle = String(format: NSLocalizedString("Failed to Deactivate %@",     comment: ""), appName)
            case .backup:     localizedTitle = String(format: NSLocalizedString("Failed to Backup %@",         comment: ""), appName)
            case .restore:    localizedTitle = String(format: NSLocalizedString("Failed to Restore %@ Backup", comment: ""), appName)
            case .resign:     localizedTitle = String(format: NSLocalizedString("Failed to Resign %@",         comment: ""), appName)
            case .removeApp, .removeDeactivatedApp: localizedTitle = String(format: NSLocalizedString("Failed to Remove %@", comment: ""), appName)
        }
        
        let nsError = error as NSError
        let mappedError = nsError.withLocalizedTitle(localizedTitle)
        return mappedError
    }
    
    func log(_ error: Error, operation: LoggedError.Operation, app: AppProtocol)
    {
        switch error
        {
            case is CancellationError: return // Don't log CancellationErrors
            case let nsError as NSError where nsError.domain == CancellationError()._domain: return
            default: break
        }

        // Sanitize NSError on same thread before performing background task.
        let sanitizedError = (error as NSError).sanitizedForSerialization()

        DatabaseManager.shared.persistentContainer.performBackgroundTask { context in
            var app = app
            if let managedApp = app as? NSManagedObject, let tempApp = context.object(with: managedApp.objectID) as? AppProtocol
            {
                app = tempApp
            }

            do
            {
                let loggedError = LoggedError(error: sanitizedError, app: app, operation: operation, context: context)
                debugLog("""
                [AppManager] log() error: \(sanitizedError)
                  • app            : \(app.bundleIdentifier)
                  • operation      : \(operation)
                  • loggedErrorID  : \(loggedError.objectID)
                """)
                if context.hasChanges {
                    try context.save()
                }
            }
            catch let saveError
            {
                debugLog("[SideStore] Failed to log error \(sanitizedError.domain) code \(sanitizedError.code) for \(app.bundleIdentifier): \(saveError)")
            }
        }
    }

}


