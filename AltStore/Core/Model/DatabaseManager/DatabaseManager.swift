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

    /// Ann's fork: clear-all backing for the refresh attempts
    /// page, mirroring purgeLoggedErrors above.
    public func purgeRefreshAttempts() async throws
    {
        try await self.persistentContainer.performBackgroundTask { context in
            let refreshAttempts = RefreshAttempt.all(satisfying: nil, in: context, requestProperties: [\.returnsObjectsAsFaults: true])
            refreshAttempts.forEach { context.delete($0) }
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
            
            // Shared form facts for Ann's cleanups, the
            // seeding below, and the attachment alignment at
            // the end of this function: which form is running
            // is told by the built-in source address
            // (LiveContainer's hook rewrites it to the
            // combined feed in the combined app), and each
            // form's own feeds are the ones named here. The
            // OTHER form's feeds are "foreign" — their
            // entries describe the wrong build flavour.
            let isCombinedForm = Source.altStoreSourceURL.lastPathComponent == "apps_ss_lc.json"
            let combinedFeedURL = URL(string: "https://github.com/vaeann/LiveContainer/releases/download/1.0/apps_ss_lc.json")!
            let liveContainerFeedURL = URL(string: "https://github.com/vaeann/LiveContainer/releases/download/nightly/apps_nightly.json")!

            // Ann's fork (2026-12-01): the bundled
            // SideStore's built-in source is now HER
            // combined-build feed — LiveContainer's hook
            // rewrites altStoreSourceURL to the
            // apps_ss_lc.json in her own vaeann/LiveContainer
            // repo — so the source is seeded and kept
            // (further below), and its update button
            // installs her builds. What still has to go is
            // the residue the OLD upstream feed merged in
            // while the hook pointed at upstream's repo:
            // the host app's upstream versions (they fake
            // an "update" to upstream's build) and its
            // upstream screenshot, all stamped with the
            // upstream feed's identifier. Versions and
            // screenshots from her own feed carry her
            // identifier and stay, as do sources she added
            // herself. (Temporary cleanup: it comes out
            // once her database is confirmed clean.)
            let upstreamFeedIdentifier = try? Source.sourceID(from: URL(string: "https://github.com/LiveContainer/LiveContainer/releases/download/1.0/apps_ss_lc.json")!)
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

            // One-time cleanup (Ann 2026-12-03): standalone
            // copies that previously ran as (or shared a
            // database era with) the combined app can carry
            // the combined feed's source (vaeann/LiveContainer
            // 1.0 apps_ss_lc.json) in their source list. Per
            // Ann's rule — each form only ever sees its own
            // sources — remove exactly that source, once, in
            // standalone form only. Matching is by identifier,
            // and a source's identifier IS its normalized URL,
            // so a source Ann added herself with the identical
            // URL is indistinguishable from the seeded one and
            // would be removed too; any other source, seeded or
            // manual, is left untouched. Apps installed from
            // the combined source keep their records (detached),
            // matching the upstream-residue cleanup above.
            if !isCombinedForm,
               !UserDefaults.standard.bool(forKey: "vaeann.standaloneCombinedSourceCleanupV1Done")
            {
                if let combinedFeedIdentifier = try? Source.sourceID(from: combinedFeedURL),
                   combinedFeedIdentifier != Source.altStoreIdentifier,
                   let combinedSource = Source.first(satisfying: NSPredicate(format: "%K == %@", #keyPath(Source.identifier), combinedFeedIdentifier), in: context)
                {
                    debugLog("[DatabaseManager] vaeann cleanup: removing combined-feed source '\(combinedSource.name)' (\(combinedFeedIdentifier)) from a standalone copy.")
                    for app in combinedSource.apps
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
                    context.delete(combinedSource)
                }

                UserDefaults.standard.set(true, forKey: "vaeann.standaloneCombinedSourceCleanupV1Done")
            }

            // Mirror of the cleanup above (Ann 2026-12-03):
            // combined copies that previously ran as (or
            // shared a database era with) the standalone app
            // can carry the standalone form's two seeded
            // sources — her SideStore nightly feed
            // (apps_sidestore.json) and her LiveContainer
            // nightly feed (apps_nightly.json) — in their
            // source list. Per the same rule, remove exactly
            // those two sources in combined form. Unlike the
            // standalone direction this is NOT one-time: Ann
            // switches between forms, and a standalone run
            // re-seeds both sources into the shared database,
            // so a combined launch has to be able to remove
            // them again. Matching is by identifier (the
            // normalized URL), so a source Ann added herself
            // with an identical URL is indistinguishable from
            // the seeded one and would be removed too — the
            // same caveat as the standalone direction; every
            // other source, seeded or manual, is left
            // untouched. Apps installed from a removed source
            // keep their records (detached); the alignment at
            // the end of this function re-points them at the
            // combined feed's entries. Runs before the
            // seeding and the alignment below, so it can
            // never fight either.
            if isCombinedForm
            {
                let standaloneFeedURLs = [AppConstants.Sources.vaeannSideStoreFeedURL, liveContainerFeedURL]
                for feedURL in standaloneFeedURLs
                {
                    guard let feedIdentifier = try? Source.sourceID(from: feedURL),
                          feedIdentifier != Source.altStoreIdentifier,
                          let standaloneSource = Source.first(satisfying: NSPredicate(format: "%K == %@", #keyPath(Source.identifier), feedIdentifier), in: context)
                    else { continue }

                    debugLog("[DatabaseManager] vaeann cleanup: removing standalone-feed source '\(standaloneSource.name)' (\(feedIdentifier)) from a combined copy.")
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

            // Attachment alignment (Ann 2026-12-03, companion
            // to the source cleanup from 7d7102f4): the two
            // forms share one database, but an InstalledApp's
            // storeApp can point at only ONE source's entry —
            // and the combined feed and the standalone LC feed
            // carry the same bundle ID (com.kdt.livecontainer)
            // with different copy and different packages. A
            // record attached while the other form was running
            // therefore shows the wrong form's description on
            // its detail page and draws its updates from the
            // wrong form's package (seen on device: the
            // standalone LC record wearing the combined entry,
            // even after the combined source itself was already
            // cleaned off the source list). Re-point such
            // records at THIS form's own entry for the same
            // bundle ID. This runs at every launch — Ann
            // switches between forms, so a one-time fix would
            // only move the problem to the other side — but it
            // touches only cross-form residue: records with no
            // entry, a detached entry (a cleanup above removed
            // its source), or an entry from the other form's
            // own feed. Records attached to third-party sources
            // and records already attached to this form's entry
            // are left exactly as they are, and when nothing is
            // misaligned this block writes nothing. Residue
            // with no entry in this form's own sources is kept
            // as-is and logged, never force-attached. Runs
            // after both cleanups and the seeding above, so it
            // can only ever point at sources that survive.
            let ownFeedURLs = isCombinedForm ? [Source.altStoreSourceURL] : [Source.altStoreSourceURL, liveContainerFeedURL]
            let foreignFeedURLs = isCombinedForm ? [AppConstants.Sources.vaeannSideStoreFeedURL, liveContainerFeedURL] : [combinedFeedURL]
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
                    debugLog("[DatabaseManager] vaeann alignment: '\(record.bundleIdentifier)' is attached to cross-form residue, but this form's own sources carry no entry for it — leaving as-is.")
                    continue
                }
                guard record.storeApp !== target else { continue }

                debugLog("[DatabaseManager] vaeann alignment: '\(record.bundleIdentifier)' was attached to \(record.storeApp.map { "'\($0.name)' (source: \($0.source?.identifier ?? "detached"))" } ?? "no entry"); re-attaching to this form's entry '\(target.name)' (source: \(target.source?.identifier ?? "unknown")).")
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
