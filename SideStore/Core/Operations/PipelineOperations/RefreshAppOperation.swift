//
//  RefreshAppOperation.swift
//  AltStore
//
//  Created by Riley Testut on 2/27/20.
//  Copyright © 2020 Riley Testut. All rights reserved.
//

import Foundation
import CoreData
import SideSign
import Minimuxer

final class RefreshAppOperation: BasePipelineOperation<InstallAppOperationContext, InstalledApp>, @unchecked Sendable {
    
    override func execute(parentProgress: Progress?) async throws -> InstalledApp {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[RefreshAppOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[RefreshAppOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        
        guard let profiles = self.context.provisioningProfiles else {
            throw OperationError.invalidParameters("RefreshAppOperation.execute: self.context.provisioningProfiles is nil")
        }
        
        // Refresh only installs profile data and updates the DB
        // record — it never touches the .app binary, so it must not
        // require the .app to be staged at fileURL. The DB record's
        // name is enough for the error message below.
        let appName: String
        if let installedApp = self.context.installedApp, !installedApp.name.isEmpty {
            appName = installedApp.name
        } else {
            appName = self.context.targetBundleIdentifier
        }
        self.setProgress(10)
        
        if self.context.isCellularRefreshGroup {
            debugLog("[RefreshAppOperation] Queueing \(self.context.bundleIdentifier) into batch profile injection (isCellularRefreshGroup = true)")
            self.context.sharedContext.addPendingProfileBatch(PendingProfileBatch(
                bundleID: self.context.bundleIdentifier,
                profiles: profiles.values.map { $0.data },
                app: self.context.installedApp,
                certStatus: self.context.targetCertStatus
            ))
            self.setProgress(85)
            guard let app = self.context.installedApp else {
                throw OperationError.invalidParameters("RefreshAppOperation: context.installedApp is nil")
            }
            return app
        }
        
        do {
            await CellularRefreshManager.shared.turnOffDataIfNeeded()
            // Fresh re-probe right before the install: the data toggle
            // above is skipped when the direct loopback override is
            // active (and its waitForMinimuxerReady with it), and
            // ensureMinimuxerReady() is a no-op while Cellular Refresh
            // is on, so without this the install can launch on a stale
            // overrideTunnelPeerReachable. isLoopbackReady refreshes
            // the endpoint and re-tests the device connection (loopback
            // only, no network check), retrying a flaky probe for up
            // to 2 s; if the peer is still unreachable, fail fast
            // instead of attempting the install. Same check as
            // InjectBatchProfilesOperation.
            guard await CellularRefreshManager.shared.isLoopbackReady(timeout: 2.0) else {
                throw OperationError.invalidVPN(reason: "Loopback endpoint 10.7.0.1 is not reachable. Loon loopback may have dropped; check that Loon is connected and the loopback plugin is enabled, then retry. The pairing daemon may not be listening in cellular-only state; turning Wi-Fi on once and off again can wake it.")
            }
            // Step progress: profile injection is starting (a jumps
            // refresh shows 注入描述文件). A no-op unless the current
            // task is a jumps refresh.
            StepProgressCenter.shared.noteProfileInjectionStarted()
            try await self.installProfilesWithSingleRetry(profiles)
            // Restore data left off by a previous run when Silent is ON:
            // this run never turns data off itself, but a previous
            // non-silent run may have died with data off (persisted
            // flag). includePersisted stays false off Silent, so the
            // non-Silent path is unchanged; the restore runs after the
            // install, so it cannot race the batch's own turn-off.
            await CellularRefreshManager.shared.turnOnDataIfNeeded(includePersisted: CellularRefreshManager.shared.isSilent)
        } catch {
            await CellularRefreshManager.shared.turnOnDataIfNeeded(includePersisted: CellularRefreshManager.shared.isSilent)
            throw error
        }
        
        self.setProgress(80)
        let dbContext = self.context.dbBackgroundContext
        
        let installedApp = try await dbContext.perform {
            try self.updateInstalledApp(appName: appName, profiles: profiles, in: dbContext)
        }
        
        self.setProgress(100)
        return installedApp
    }
    
    /// Installing the profiles is the first step that talks to the
    /// device after the data toggle, and the endpoint record can
    /// still be missing at that moment — the toggle path's own
    /// readiness wait only gets 2s and its result is ignored (seen
    /// on device: the wait timed out, the install failed instantly
    /// with MinimuxerError.profileInstall and an empty reason, and
    /// the endpoint reappeared ~1s later; a manual re-run succeeded).
    /// On that one error, wait for the endpoint to actually become
    /// ready (up to 5s) and install the same in-hand profiles once
    /// more. Any other error, a readiness wait that still times out,
    /// or a failed retry all propagate unchanged.
    private func installProfilesWithSingleRetry(_ profiles: [String: ALTProvisioningProfile]) async throws
    {
        do {
            for p in profiles {
                try await installProvisioningProfiles(p.value.data)
            }
        } catch let error as MinimuxerError {
            guard case .profileInstall(_) = error else { throw error }
            debugLog("[RefreshAppOperation] Profile install hit a not-ready endpoint (\(error)); waiting for readiness, then retrying once...")
            guard await CellularRefreshManager.shared.waitForMinimuxerReady(timeout: 5.0) else {
                debugLog("[RefreshAppOperation] Endpoint still not ready after the retry wait; keeping the original failure.")
                throw error
            }
            for p in profiles {
                try await installProvisioningProfiles(p.value.data)
            }
            debugLog("[RefreshAppOperation] Profile install succeeded on the retry.")
        }
    }

    private func updateInstalledApp(appName: String, profiles: [String: ALTProvisioningProfile], in dbContext: NSManagedObjectContext) throws -> InstalledApp {
        self.setProgress(self.progress.completedUnitCount + 1)
        
        guard let mainApp = self.context.installedApp,
              let installedApp = dbContext.object(with: mainApp.objectID) as? InstalledApp else {
            throw OperationError.invalidParameters("Could not find installed database record for '\(appName)'")
        }
        installedApp.update(provisioningProfile: profiles.values.first!)
        installedApp.cacheProvisioningProfiles(Array(profiles.values))
        
        if let certStatus = self.context.targetCertStatus {
            installedApp.certificateStatus = certStatus
        }

        for installedExtension in installedApp.appExtensions {
            guard let provisioningProfile = profiles[installedExtension.bundleIdentifier] else { continue }
            installedExtension.update(provisioningProfile: provisioningProfile)
        }
        return installedApp
    }
}
