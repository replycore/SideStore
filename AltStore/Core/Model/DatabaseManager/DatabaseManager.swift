//
//  DatabaseManager.swift
//  AltStore
//
//  Created by Riley Testut on 5/20/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

import CoreData

import SideSign

extension CFNotificationName
{
    fileprivate static let willMigrateDatabase = CFNotificationName("com.rileytestut.AltStore.WillMigrateDatabase" as CFString)
}

private let ReceivedWillMigrateDatabaseNotification: @convention(c) (CFNotificationCenter?, UnsafeMutableRawPointer?, CFNotificationName?, UnsafeRawPointer?, CFDictionary?) -> Void = { (center, observer, name, object, userInfo) in
    DatabaseManager.shared.receivedWillMigrateDatabaseNotification()
}

public class DatabaseManager: @unchecked Sendable
{
    public static private(set) var shared = DatabaseManager()
    
    public let persistentContainer: PersistentContainer
    
    private let lock = NSLock()
    private var _isStarted = false
    public var isStarted: Bool {
        self.lock.withLock { self._isStarted }
    }
    
    private var startTask: Task<Void, Error>?
    
    private let coordinator = NSFileCoordinator()
    private let coordinatorQueue = OperationQueue()
    
    private var ignoreWillMigrateDatabaseNotification = false

    private init()
    {
        self.persistentContainer = PersistentContainer(name: AppConstants.Database.name, bundle: Bundle(for: DatabaseManager.self))
        self.persistentContainer.preferredMergePolicy = MergePolicy()
        
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), observer, ReceivedWillMigrateDatabaseNotification, CFNotificationName.willMigrateDatabase.rawValue, nil, .deliverImmediately)
    }
    
    public class func deleteDatabase() -> Bool
    {
        // delete existing database and start fresh if required
        do {
            let container = Self.shared.persistentContainer
            
            var databaseStore = container.persistentStoreCoordinator.persistentStores.first
            let databaseStoreURL = databaseStore?.url ?? PersistentContainer.defaultDirectoryURL().appendingPathComponent(AppConstants.Database.fileName)
            
            // Reset the managed object context
            Self.shared.persistentContainer.viewContext.reset()

            // Remove all existing persistent stores
            for store in Self.shared.persistentContainer.persistentStoreCoordinator.persistentStores {
                try? Self.shared.persistentContainer.persistentStoreCoordinator.remove(store)
            }

            // Now destroy the persistent store
            if FileManager.default.fileExists(atPath: databaseStoreURL.path) {
                try Self.shared.persistentContainer.persistentStoreCoordinator.destroyPersistentStore(
                    at: databaseStoreURL,
                    ofType: NSSQLiteStoreType,
                    options: nil
                )
                try? FileManager.default.removeItem(at: databaseStoreURL)
            }
                
            debugLog("\nDatabase Delete: SUCCEEDED\n")
            return true
        } catch {
            debugLog("\nDatabase Delete request FAILED: \(error)\n")
            return false
        }
    }
    
    public class func recreateDatabase() {
        // Try to perform delete if one exists
        _ = Self.deleteDatabase()
        
        // create new instance and load persistence store
        Self.shared = DatabaseManager()
    }

    public func start() async throws
    {
        if self.isStarted { return }
        
        let task = self.lock.withLock {
            if let startTask { return startTask }
            let task = Task<Void, Error>.detached(priority: .userInitiated) { try await self.performStart() }
            self.startTask = task
            return task
        }
        
        do {
            try await task.value
            self.lock.withLock { self._isStarted = true }
        } catch {
            self.lock.withLock { self.startTask = nil }
            throw error
        }
    }


    private func performStart() async throws
    {
        if self.persistentContainer.isMigrationRequired
        {
            // Quit any other running AltStore processes to prevent concurrent database access during and after migration.
            self.ignoreWillMigrateDatabaseNotification = true
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), .willMigrateDatabase, nil, nil, true)
        }

        try await self.persistentContainer.loadPersistentStores()
        try await self.prepareDatabase()
    }

    public func purgeLoggedErrors(before date: Date? = nil) async throws
    {
        try await self.persistentContainer.performBackgroundTask { context in
            let predicate = date.map { NSPredicate(format: "%K <= %@", #keyPath(LoggedError.date), $0 as NSDate) }
            let loggedErrors = LoggedError.all(satisfying: predicate, in: context, requestProperties: [\.returnsObjectsAsFaults: true])
            loggedErrors.forEach { context.delete($0) }
            try context.save()
        }
    }

    
    public func updateFeaturedSortIDs() async
    {
        let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy // DON'T use our custom merge policy, because that one ignores changes to featuredSortID.
        await context.performAsync {
            do
            {
                // Randomize source order
                let fetchRequest = Source.fetchRequest()
                let sources = try context.fetch(fetchRequest)
                
                for source in sources
                {
                    source.featuredSortID = UUID().uuidString
                }
                
                try context.save()
            }
            catch
            {
                debugLog("Failed to update source order. \(error.localizedDescription)")
            }
            
            do
            {
                // Randomize app order
                let fetchRequest = StoreApp.fetchRequest()
                let apps = try context.fetch(fetchRequest)
                
                for app in apps
                {
                    app.featuredSortID = UUID().uuidString
                }
                
                try context.save()
            }
            catch
            {
                debugLog("Failed to update app order. \(error.localizedDescription)")
            }
        }
    }


    public var viewContext: NSManagedObjectContext {
        return self.persistentContainer.viewContext
    }
    
    public func activeAccount(in context: NSManagedObjectContext) -> Account?
    {
        let predicate = NSPredicate(format: "%K == YES", #keyPath(Account.isActiveAccount))
        
        let activeAccount = Account.first(satisfying: predicate, in: context)
        return activeAccount
    }
    
    public func activeTeam(in context: NSManagedObjectContext) -> Team?
    {
        let predicate = NSPredicate(format: "%K == YES", #keyPath(Team.isActiveTeam))
        
        let activeTeam = Team.first(satisfying: predicate, in: context)
        return activeTeam
    }

    private func prepareDatabase() async throws
    {
        guard !Bundle.isAppExtension() else { return }
        
        let context = self.persistentContainer.newBackgroundContext()
        try await context.perform {
            guard let localAppBundle = ALTApplication(fileURL: Bundle.Info.activeBundleURL) else { return }
            
            #if !targetEnvironment(simulator)
            guard localAppBundle.provisioningProfile != nil else {
                throw ALTError(.invalidApp)
            }
            #endif

            // 两端共用的形态判定：当前跑的是哪个形态，由内置源地址
            // 告诉（合体应用里 LiveContainer 的钩子把它改写成合体源），
            // 各形态自己的源就是下面列出的这些。另一形态的源是“外来”的——
            // 它们描述的是错误的构建形态。
            let isCombinedForm = Source.altStoreSourceURL.lastPathComponent == "apps_ss_lc.json"
            let combinedFeedURL = URL(string: "https://github.com/replycore/LiveContainer/releases/download/1.0/apps_ss_lc.json")!
            let liveContainerFeedURL = URL(string: "https://github.com/replycore/LiveContainer/releases/download/nightly/apps_nightly.json")!

            // Ann's fork (2026-12-01): the bundled
            // SideStore's built-in source is now HER
            // combined-build feed — LiveContainer's hook
            // rewrites altStoreSourceURL to the
            // apps_ss_lc.json in her own vaeann/LiveContainer
            // repo — so the source is seeded and kept
            // (further below), and its update button
            // installs her builds. What still has to go is
            // the residue the OLD vaeann feed merged in
            // while the hook pointed at vaeann's repo:
            // the host app's vaeann versions (they fake
            // an "update" to vaeann's build) and its
            // vaeann screenshot, all stamped with the
            // vaeann feed's identifier. Versions and
            // screenshots from her own feed carry her
            // identifier and stay, as do sources she added
            // herself. (Temporary cleanup: it comes out
            // once her database is confirmed clean.)
            let upstreamFeedIdentifier = try? Source.sourceID(from: URL(string: "https://github.com/vaeann/LiveContainer/releases/download/1.0/apps_ss_lc.json")!)
            if let upstreamFeedIdentifier, upstreamFeedIdentifier != Source.altStoreIdentifier
            {
                if let staleSource = Source.first(satisfying: NSPredicate(format: "%K == %@", #keyPath(Source.identifier), upstreamFeedIdentifier), in: context)
                {
                    for app in staleSource.apps
                    {
                        if app.installedApp == nil
                        {
                            context.delete(app)
                        }
                        else
                        {
                            app.source = nil
                        }
                    }
                    context.delete(staleSource)
                }

                if let hostApp = StoreApp.first(satisfying: NSPredicate(format: "%K == %@", #keyPath(StoreApp.bundleIdentifier), StoreApp.altstoreAppID), in: context)
                {
                    let feedVersions = hostApp.versions.filter { $0.sourceID == upstreamFeedIdentifier && $0.version != "0.0.0" }
                    if !feedVersions.isEmpty
                    {
                        var keptVersions = hostApp.versions.filter { !feedVersions.contains($0) }
                        feedVersions.forEach { context.delete($0) }
                        if keptVersions.isEmpty
                        {
                            keptVersions = [AppVersion.makeAppVersion(version: "0.0.0",
                                                                      buildVersion: nil,
                                                                      channel: ReleaseTrackType.stable.description,
                                                                      date: Date.distantPast,
                                                                      downloadURL: AppConstants.Sources.sideStoreWebsite,
                                                                      size: 0,
                                                                      appBundleID: hostApp.bundleIdentifier,
                                                                      sourceID: Source.altStoreIdentifier,
                                                                      in: context)]
                        }
                        try? hostApp.setVersions(keptVersions)
                    }

                    let feedScreenshots = hostApp.allScreenshots.filter { $0.sourceID == upstreamFeedIdentifier }
                    if !feedScreenshots.isEmpty
                    {
                        let keptScreenshots = hostApp.allScreenshots.filter { !feedScreenshots.contains($0) }
                        feedScreenshots.forEach { context.delete($0) }
                        hostApp.setScreenshots(keptScreenshots)
                    }
                }
            }

            // 合体形态下，独立形态的种子源不属于这里：之前以
            // 独立形态跑过（或共享过一个数据库时代）的合体副本，
            // 源列表里可能带着独立形态种下的源——独立的
            // LiveContainer 源（apps_nightly.json），以及还没迁
            // 走的旧上游种子源。按同一条规则，每次启动都清掉它们：
            // 独立形态一跑又会重种，所以一次性的清理不够。只按标
            // 识（归一化后的 URL）匹配；其它源不论种子还是手动添
            // 加的，一律不动。合体源（内置源）与独立 SideStore 源
            // 绝不清理。从被清掉的源装的应用保留记录（脱钩），末
            // 尾的归位会把它们指回合体源的条目。跑在种源和归位之
            // 前，绝不会跟它们打架。
            if isCombinedForm
            {
                let standaloneFeedURLs = [
                    liveContainerFeedURL,
                    URL(string: "https://github.com/vaeann/LiveContainer/releases/download/nightly/apps_nightly.json")!,
                    URL(string: "https://github.com/vaeann/SideStore/releases/download/nightly/apps_sidestore.json")!,
                ]
                for feedURL in standaloneFeedURLs
                {
                    guard let feedIdentifier = try? Source.sourceID(from: feedURL),
                          feedIdentifier != Source.altStoreIdentifier,
                          let standaloneSource = Source.first(satisfying: NSPredicate(format: "%K == %@", #keyPath(Source.identifier), feedIdentifier), in: context)
                    else { continue }

                    debugLog("[DatabaseManager] source cleanup: removing standalone-feed source '\(standaloneSource.name)' (\(feedIdentifier)) from a combined copy.")
                    for app in standaloneSource.apps
                    {
                        if app.installedApp == nil
                        {
                            context.delete(app)
                        }
                        else
                        {
                            app.source = nil
                        }
                    }
                    context.delete(standaloneSource)
                }
            }

            // Seed the built-in source(s) (Ann 2026-12-01).
            // The address tells the two forms apart, and
            // each form only ever sees its own sources:
            // in the combined app, LiveContainer's hook has
            // rewritten altStoreSourceURL to her combined
            // feed (apps_ss_lc.json) and exactly that one
            // source is seeded. Standalone, the default URL
            // is her own SideStore nightly feed — seed it
            // (it updates SideStore itself) plus her
            // LiveContainer nightly feed, which updates the
            // standalone LiveContainer she installs and
            // refreshes with this SideStore.
            var builtInSource: Source?
            if isCombinedForm
            {
                if let source = Source.first(satisfying: NSPredicate(format: "%K == %@", #keyPath(Source.identifier), Source.altStoreIdentifier), in: context)
                {
                    builtInSource = source
                }
                else
                {
                    builtInSource = Source.makeAltStoreSource(in: context)
                }

                // Make sure to always update source URL to be current.
                try! builtInSource?.setSourceURL(Source.altStoreSourceURL)
            }
            else
            {
                // replycore fork: migrate sources still pointing
                // at vaeann's feeds to this repo's feeds, so an
                // existing install does not keep offering vaeann's
                // builds. The identifier is derived from the URL,
                // so an old record would otherwise stay orphaned
                // beside the newly seeded one.
                let migratedFeeds: [(old: URL, new: URL)] = [
                    (URL(string: "https://github.com/vaeann/SideStore/releases/download/nightly/apps_sidestore.json")!, Source.altStoreSourceURL),
                    (URL(string: "https://github.com/vaeann/LiveContainer/releases/download/nightly/apps_nightly.json")!, liveContainerFeedURL),
                ]
                for (oldURL, newURL) in migratedFeeds
                {
                    if let oldID = try? Source.sourceID(from: oldURL),
                       let newID = try? Source.sourceID(from: newURL),
                       oldID != newID,
                       let staleSource = Source.first(satisfying: NSPredicate(format: "%K == %@", #keyPath(Source.identifier), oldID), in: context)
                    {
                        try? staleSource.setSourceURL(newURL)
                    }
                }

                if let source = Source.first(satisfying: NSPredicate(format: "%K == %@", #keyPath(Source.identifier), Source.altStoreIdentifier), in: context)
                {
                    builtInSource = source
                }
                else
                {
                    builtInSource = Source.makeAltStoreSource(in: context, name: "SideStore")
                }

                // Make sure to always update source URL to be current.
                try! builtInSource?.setSourceURL(Source.altStoreSourceURL)

                if let liveContainerSourceID = try? Source.sourceID(from: liveContainerFeedURL),
                   Source.first(satisfying: NSPredicate(format: "%K == %@", #keyPath(Source.identifier), liveContainerSourceID), in: context) == nil
                {
                    let liveContainerSource = Source(context: context)
                    liveContainerSource.name = "LiveContainer"
                    // setSourceURL derives and assigns the
                    // identifier itself (it is private(set)).
                    try! liveContainerSource.setSourceURL(liveContainerFeedURL)
                }
            }
            
            let storeApp: StoreApp
            
            if let app = StoreApp.first(satisfying: NSPredicate(format: "%K == %@", #keyPath(StoreApp.bundleIdentifier), StoreApp.altstoreAppID), in: context)
            {
                storeApp = app
            }
            else
            {
                storeApp = StoreApp.makeAltStoreApp(version: localAppBundle.version, buildVersion: nil, in: context)
            }

            if let builtInSource, storeApp.source == nil
            {
                storeApp.source = builtInSource
            }

            let serialNumber = CertificateManager.shared.getSigningCertificate(at: Bundle.Info.activeBundleURL)?.serialNumber
            
            let installedApp: InstalledApp
            
            if let app = storeApp.installedApp
            {
                installedApp = app
            }
            else
            {
                //TODO: Support build versions.
                // For backwards compatibility reasons, we cannot use localApp's buildVersion as storeBuildVersion,
                // or else the latest update will _always_ be considered new because we don't use buildVersions in our source (yet).
                installedApp = try InstalledApp(
                    resignedAppBundle: localAppBundle,
                    originalBundleIdentifier: StoreApp.altstoreAppID,
                    certificateSerialNumber: serialNumber,
                    storeBuildVersion: nil,
                    context: context
                )
                
                // figure out if the current AltStoreApp is signed with "Use Main Profie" option
                // by checking if the first extension's entitlement's application-identifier matches current one
                repeat {
                    guard let pluginURL = Bundle.main.builtInPlugInsURL else {
                        installedApp.useMainProfile = true
                        break
                    }
                    guard let pluginFolders = try? FileManager.default.contentsOfDirectory(at: pluginURL, includingPropertiesForKeys: nil) else {
                        installedApp.useMainProfile = true
                        break
                    }
                    
                    guard let pluginFolder = pluginFolders.first, let altPluginAppBundle = ALTApplication(fileURL: pluginFolder) else {
                        installedApp.useMainProfile = true
                        break
                    }
                    
                    let entitlements = altPluginAppBundle.entitlements
                    guard let appId = entitlements[ALTEntitlement.applicationIdentifier] as? String else {
                        installedApp.useMainProfile = false
                        debugLog("no ALTEntitlementApplicationIdentifier???")
                        break
                    }
                    
                    if appId.hasSuffix(Bundle.Info.activeBundleIdentifier) {
                        installedApp.useMainProfile = true
                    } else {
                        installedApp.useMainProfile = false
                    }
                    
                    
                } while(false)
                
                installedApp.storeApp = storeApp
                // Persist the release track for newly created self-app entries
                if installedApp.releaseTrack == nil,
                   let trackEntity = storeApp.latestSupportedVersion?.releaseTrack {
                    installedApp.releaseTrack = trackEntity
                }
            }
            
            /* App Extensions */
            var installedExtensions = Set<InstalledExtension>()
            
            for appExtension in localAppBundle.appExtensions
            {
                let resignedBundleID = appExtension.bundleIdentifier
                let originalBundleID = resignedBundleID.replacingOccurrences(of: localAppBundle.bundleIdentifier, with: StoreApp.altstoreAppID)
                
                let installedExtension: InstalledExtension
                
                if let appExtension = installedApp.appExtensions.first(where: { $0.bundleIdentifier == originalBundleID })
                {
                    installedExtension = appExtension
                }
                else
                {
                    installedExtension = try InstalledExtension(resignedAppExtensionBundle: appExtension, originalBundleIdentifier: originalBundleID, context: context)
                }
                
                installedExtension.update(resignedAppExtensionBundle: appExtension)
                
                installedExtensions.insert(installedExtension)
            }
            
            installedApp.appExtensions = installedExtensions
            
            let bundleURL = Bundle.Info.activeBundleURL
            let altstoreAppID = StoreApp.altstoreAppID
            let extensionBundleIDMap = installedExtensions.reduce(into: [String: String]()) { dict, ext in
                dict[ext.resignedBundleIdentifier] = ext.bundleIdentifier
            }
            
            FileManager.default.prepareTemporaryURL { temporaryFileURL in
                do {
                    try FileManager.default.copyItem(at: bundleURL, to: temporaryFileURL)
                    
                    guard let tempAppBundle = ALTApplication(fileURL: temporaryFileURL) else { throw ALTError(.invalidApp) }
                    try tempAppBundle.updateInfoPlist(with: [kCFBundleIdentifierKey as String: altstoreAppID])
                    
                    for appExtension in tempAppBundle.appExtensions {
                        guard let originalBundleID = extensionBundleIDMap[appExtension.bundleIdentifier] else { throw ALTError(.invalidApp) }
                        try appExtension.updateInfoPlist(with: [kCFBundleIdentifierKey as String: originalBundleID])
                    }
                    
                    let (signature, _) = try CacheAppOperation.cachePayload(for: temporaryFileURL)
                    installedApp.appBundleFingerprint = signature
                } catch {
                    debugLog("Failed to cache SideStore app bundle: \(error)")
                }
            }
            
            let cachedRefreshedDate = installedApp.refreshedDate
            let cachedExpirationDate = installedApp.expirationDate
                        
            // Must go after comparing versions to see if we need to update our cached AltStore app bundle.
            self.reconcileSelfFromSelfBinary(installedApp: installedApp, localAppBundle: localAppBundle, serialNumber: serialNumber)
            
            if installedApp.refreshedDate < cachedRefreshedDate
            {
                // Embedded provisioning profile has a creation date older than our refreshed date.
                // This most likely means we've refreshed the app since then, and profile is now outdated,
                // so use cached dates instead (i.e. not the dates updated from provisioning profile).
                
                installedApp.refreshedDate = cachedRefreshedDate
                installedApp.expirationDate = cachedExpirationDate
            }
            
            // Ann's fork (2026-12-03): two-part cleanup for the
            // phantom update card the host app kept showing at
            // launch — it offered the very build already
            // installed, with either a fully populated card or
            // an unconfigured placeholder card, and vanished
            // after a manual refresh.
            //
            // Part 1: duplicate self records. The keeper is the
            // record reconcile just maintained above (the one
            // the host StoreApp's installedApp points at). Any
            // OTHER InstalledApp claiming the same host — same
            // original bundle ID, or filed under the running
            // bundle's resigned ID — is a leftover from an older
            // install era. Nothing reads it except the updates
            // fetch, which scans every record, so the stale one
            // gets to report a phantom update. Log the survey,
            // then delete the extras.
            let hostRecords = InstalledApp.all(satisfying: NSPredicate(format: "%K IN %@ OR %K == %@",
                                                                       #keyPath(InstalledApp.bundleIdentifier), [StoreApp.altstoreAppID, localAppBundle.bundleIdentifier],
                                                                       #keyPath(InstalledApp.resignedBundleIdentifier), localAppBundle.bundleIdentifier),
                                               in: context)
            let extraRecords = hostRecords.filter { $0 != installedApp }
            if !extraRecords.isEmpty
            {
                debugLog("[DatabaseManager] vaeann cleanup: \(hostRecords.count) InstalledApp record(s) claim the host app; deleting \(extraRecords.count) leftover(s):")
                for record in extraRecords
                {
                    debugLog("[DatabaseManager] vaeann cleanup: • bundleID: '\(record.bundleIdentifier)' resigned: '\(record.resignedBundleIdentifier)' version: '\(record.version)' isActive: \(record.isActive) — DELETE")
                    context.delete(record)
                }
            }
            
            // Part 2: the stored hasUpdate flag. The data model
            // still carries hasUpdate as a stored column (an
            // upstream leftover), while the class computes the
            // same-named property live — and nothing writes the
            // column anymore. The updates fetch is a database
            // query, so it reads the stale column rather than
            // the live value the detail page uses. Rewrite the
            // column from the live computation for every record
            // (primitive accessors write the column directly,
            // bypassing the computed property), so the list's
            // first read at launch matches the detail page.
            var correctedFlags = 0
            for record in InstalledApp.all(in: context)
            {
                let stored = (record.primitiveValue(forKey: "hasUpdate") as? NSNumber)?.boolValue ?? false
                let live = record.hasUpdate
                if stored != live
                {
                    debugLog("[DatabaseManager] vaeann cleanup: stored hasUpdate for '\(record.bundleIdentifier)' was \(stored), live value is \(live) — correcting.")
                    record.setPrimitiveValue(NSNumber(value: live), forKey: "hasUpdate")
                    correctedFlags += 1
                }
            }
            if correctedFlags > 0
            {
                debugLog("[DatabaseManager] vaeann cleanup: corrected stored hasUpdate on \(correctedFlags) record(s).")
            }

            // 归位：两个形态共用一个数据库，但一条 InstalledApp
            // 的 storeApp 只能指向一个源的条目——合体源和独立的
            // LiveContainer 源里是同一个 bundle ID
            //（com.kdt.livecontainer），文案和安装包却不同。在另
            // 一个形态下挂上去的记录，就会在详情页显示错形态的
            // 文案、从错形态的安装包取更新（真机上见过：独立的
            // LiveContainer 记录挂着合体条目，哪怕合体源本身已经
            // 从源列表里清掉了）。把这类记录指回本形态自己源里
            // 同 bundle ID 的条目。每次启动都跑——两个形态会交替
            // 用，修一次只会把问题推到另一边——但只碰跨形态残留：
            // 没有条目、条目已脱钩（上面清理留下的）、或条目来自
            // 另一形态自己的源。挂在第三方源上的记录、已经挂在本
            // 形态条目上的记录，原样不动；本形态自己的源里没有对
            // 应条目的残留，保留原样并留日志，绝不强行挂接。跑在
            // 上面清理和种源之后，所以只能指向活下来的源。
            let ownFeedURLs = isCombinedForm ? [Source.altStoreSourceURL] : [Source.altStoreSourceURL, liveContainerFeedURL]
            let foreignFeedURLs = isCombinedForm ? [AppConstants.Sources.replycoreSideStoreFeedURL, liveContainerFeedURL] : [combinedFeedURL]
            let ownSourceIDs = Set(ownFeedURLs.compactMap { try? Source.sourceID(from: $0) })
            let foreignSourceIDs = Set(foreignFeedURLs.compactMap { try? Source.sourceID(from: $0) })

            var ownAppsByBundleID: [String: StoreApp] = [:]
            for source in Source.all(in: context) where ownSourceIDs.contains(source.identifier)
            {
                for app in source.apps where ownAppsByBundleID[app.bundleIdentifier] == nil
                {
                    ownAppsByBundleID[app.bundleIdentifier] = app
                }
            }

            for record in InstalledApp.all(in: context)
            {
                let currentSourceID = record.storeApp?.source?.identifier
                let isCrossFormResidue = record.storeApp == nil || record.storeApp?.source == nil || (currentSourceID != nil && foreignSourceIDs.contains(currentSourceID!))
                guard isCrossFormResidue else { continue }

                guard let target = ownAppsByBundleID[record.bundleIdentifier] else
                {
                    debugLog("[DatabaseManager] source alignment: '\(record.bundleIdentifier)' is attached to cross-form residue, but this form's own sources carry no entry for it — leaving as-is.")
                    continue
                }
                guard record.storeApp !== target else { continue }

                debugLog("[DatabaseManager] source alignment: '\(record.bundleIdentifier)' was attached to \(record.storeApp.map { "'\($0.name)' (source: \($0.source?.identifier ?? "detached"))" } ?? "no entry"); re-attaching to this form's entry '\(target.name)' (source: \(target.source?.identifier ?? "unknown")).")
                record.storeApp = target
            }

            try context.save()
        }
        
        await self.updateFeaturedSortIDs()
    }
    
    private func reconcileSelfFromSelfBinary(installedApp: InstalledApp, localAppBundle: ALTApplication, serialNumber: String?) {
        debugLog("[DatabaseManager] reconcileSelfFromSelfBinary: Started for '\(localAppBundle.name)' (\(localAppBundle.bundleIdentifier)).")
        var binaryCertSerial: String? = nil
        defer {
            debugLog("""
            [DatabaseManager] reconcileSelfFromSelfBinary: Completed
              • name: '\(installedApp.name)'
              • bundleID: '\(installedApp.bundleIdentifier)'
              • version: '\(installedApp.version)'
              • buildVersion: '\(installedApp.buildVersion)'
              • refreshedDate: \(installedApp.refreshedDate)
              • expirationDate: \(installedApp.expirationDate)
              • installCertSerial: '\(installedApp.certificateSerialNumber ?? "nil")'
              • binaryCertSerial: '\(binaryCertSerial ?? "nil")'
              • binaryCertStatus: \(installedApp.certificateStatus)
            
            """)
        }
        
        installedApp.name = localAppBundle.name
        installedApp.resignedBundleIdentifier = localAppBundle.bundleIdentifier
        installedApp.version = localAppBundle.version
        installedApp.buildVersion = localAppBundle.buildVersion
        
        var status: CertificateStatus = .valid(isCrossSigned: false)
        if let binaryCert = CertificateManager.shared.getSigningCertificate(at: localAppBundle.fileURL) {
            binaryCertSerial = binaryCert.serialNumber
            CertificateManager.shared.saveX509Certificate(binaryCert)
            if binaryCert.expiryDate <= Date() {
                status = .expired
            }
        }
        
        let effectiveSerial = binaryCertSerial ?? serialNumber
        installedApp.certificateSerialNumber = effectiveSerial
        
        let activeKeychainSerial = CertificateManager.shared.activeCertificate?.serialNumber
        let isCross = (activeKeychainSerial != nil && !activeKeychainSerial!.isEmpty && effectiveSerial != nil && effectiveSerial != activeKeychainSerial)
        if case .valid = status {
            status = .valid(isCrossSigned: isCross)
        }
        installedApp.certificateStatus = status
        
        if let provisioningProfile = localAppBundle.provisioningProfile {
            installedApp.refreshedDate = provisioningProfile.creationDate
            installedApp.expirationDate = provisioningProfile.expirationDate
        }
    }
    
    fileprivate func receivedWillMigrateDatabaseNotification()
    {
        defer { self.ignoreWillMigrateDatabaseNotification = false }

        // Ignore notifications sent by the current process.
        guard !self.ignoreWillMigrateDatabaseNotification else { return }

        exit(104)
    }
}
