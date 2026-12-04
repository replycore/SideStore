//
//  FetchProvisioningProfilesOperation.swift
//  AltStore
//
//  Created by Riley Testut on 2/27/20.
//  Copyright © 2020 Riley Testut. All rights reserved.
//

import Foundation
import SideSign
import CoreData

/// The app identity a provisioning-profile fetch needs: bundle ID,
/// display name, entitlements and extensions. Refresh never re-signs
/// the .app binary, so the .app on disk is only a convenient source
/// for that identity — not a requirement. When the .app is not staged
/// at the fileURL the DB record expects (LiveContainer guest apps
/// live in LiveContainer's own Applications folder, and an app
/// installed by another signer was never staged by SideStore at all),
/// the identity is resolved from the InstalledApp DB record instead
/// of failing the whole refresh. Entitlements are the one thing the
/// DB does not carry; when they are unknown (`hasEntitlements ==
/// false`) the portal features/groups update is skipped and the App
/// ID keeps the configuration it got at install time.
/// @unchecked Sendable: a value type that is never mutated after
/// construction; the entitlements dictionary is only ever read, so
/// concurrent reads from the extension task group are safe.
private struct ProfileFetchTarget: @unchecked Sendable {
    let bundleIdentifier: String
    let name: String
    let entitlements: [String: Any]
    let isAltStoreApp: Bool
    let extensions: [ProfileFetchTarget]
    /// False when built from the DB record: entitlements are unknown.
    let hasEntitlements: Bool

    init(bundleIdentifier: String, name: String, entitlements: [String: Any],
         isAltStoreApp: Bool, extensions: [ProfileFetchTarget], hasEntitlements: Bool) {
        self.bundleIdentifier = bundleIdentifier
        self.name = name
        self.entitlements = entitlements
        self.isAltStoreApp = isAltStoreApp
        self.extensions = extensions
        self.hasEntitlements = hasEntitlements
    }

    init(from appBundle: ALTApplication) {
        self.bundleIdentifier = appBundle.bundleIdentifier
        self.name = appBundle.name
        self.entitlements = appBundle.entitlements
        self.isAltStoreApp = appBundle.isAltStoreApp
        self.extensions = appBundle.appExtensions.map { ProfileFetchTarget(from: $0) }
        self.hasEntitlements = true
    }

    /// Returns nil when the DB record has no usable (original) bundle
    /// identifier — such a record is stale and the caller must fail
    /// that app individually instead of treating it as refreshable.
    init?(from installedApp: InstalledApp) {
        guard !installedApp.bundleIdentifier.isEmpty else { return nil }
        self.bundleIdentifier = installedApp.bundleIdentifier
        self.name = installedApp.name.isEmpty ? installedApp.bundleIdentifier : installedApp.name
        self.entitlements = [:]
        self.isAltStoreApp = false
        self.extensions = installedApp.appExtensions.compactMap { ext in
            guard !ext.bundleIdentifier.isEmpty else { return nil }
            return ProfileFetchTarget(
                bundleIdentifier: ext.bundleIdentifier,
                name: ext.name.isEmpty ? ext.bundleIdentifier : ext.name,
                entitlements: [:],
                isAltStoreApp: false,
                extensions: [],
                hasEntitlements: false
            )
        }
        self.hasEntitlements = false
    }
}

class FetchProvisioningProfilesOperation: BasePipelineOperation<InstallAppOperationContext, [String: ALTProvisioningProfile]>, @unchecked Sendable {
    
    override func execute(parentProgress: Progress?) async throws -> [String: ALTProvisioningProfile] {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[FetchProvisioningProfilesOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[FetchProvisioningProfilesOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        if let error = self.context.error {
            self.debugLog("[FetchProvisioningProfiles] Context has pre-existing error: \(error.localizedDescription)")
            throw error
        }

        // Resolve the profile-fetch identity from the on-disk .app
        // when it is staged, or from the InstalledApp DB record when
        // it is not. The .app is not needed to fetch a profile (the
        // refresh only installs profile data and updates the DB), so
        // a missing staged .app must not block the refresh — guest
        // apps and apps installed by another signer never have one
        // at fileURL.
        let fetchTarget: ProfileFetchTarget
        if let targetAppBundle = self.context.targetAppBundle {
            fetchTarget = ProfileFetchTarget(from: targetAppBundle)
        } else if let installedApp = self.context.installedApp {
            // The InstalledApp object belongs to the caller's context
            // (in the Shortcuts intent: a one-off background context
            // created by RefreshAllAppsIntent; in-app: the view
            // context). Its properties must not be read from the
            // pipeline's threads — firing the to-many appExtensions
            // relationship off-queue is a Core Data concurrency
            // violation, and in the intent context that is exactly
            // where this fallback runs. Re-fetch the record in this
            // operation's own dbBackgroundContext and build the
            // target from that object on its own queue, the same
            // pattern RefreshAppOperation.updateInstalledApp uses.
            // The fallback is then pure DB + portal: no disk .app,
            // no main-app-only state.
            let dbContext = self.context.dbBackgroundContext
            // 只把 objectID 带进闭包（NSManagedObjectID 是线程安全的），
            // 不带托管对象本身。
            let installedAppObjectID = installedApp.objectID
            let target: ProfileFetchTarget? = await dbContext.perform {
                guard let record = dbContext.object(with: installedAppObjectID) as? InstalledApp else { return nil }
                return ProfileFetchTarget(from: record)
            }
            guard let target else {
                throw OperationError.invalidParameters("FetchProvisioningProfilesOperation: installed app record for '\(self.context.targetBundleIdentifier)' has no usable bundle identifier.")
            }
            self.debugLog("[FetchProvisioningProfiles] No .app staged at fileURL for \(target.bundleIdentifier); resolving profile-fetch identity from the database record.")
            fetchTarget = target
        } else {
            self.debugLog("[FetchProvisioningProfiles] Target app bundle missing in context.")
            throw OperationError.invalidParameters("FetchProvisioningProfilesOperation: context.targetAppBundle is nil")
        }

        let effectiveBundleId = self.context.targetBundleIdentifier

        let appExtensions = fetchTarget.extensions

        if let overrideProfile = self.context.overrideProvisioningProfile {
            self.debugLog("[FetchProvisioningProfiles] Using override provisioning profile '\(overrideProfile.name)' (\(overrideProfile.uuid)) for \(effectiveBundleId)")
            var profiles = [effectiveBundleId: overrideProfile]
            if !self.context.useMainProfile, !appExtensions.isEmpty {
                for appExtension in appExtensions {
                    let updatedExtensionBundleId = appExtension.bundleIdentifier.replacingOccurrences(of: fetchTarget.bundleIdentifier, with: effectiveBundleId)
                    profiles[updatedExtensionBundleId] = overrideProfile
                }
            }
            self.setProgress(100)
            self.debugLog("[FetchProvisioningProfiles] Total override profiles prepared: \(profiles.count) -> keys: \(Array(profiles.keys))")
            return profiles
        }

        let team = try await AuthManager.shared.getAuthenticatedTeam()
        self.debugLog("[FetchProvisioningProfiles] Executing for app \(fetchTarget.bundleIdentifier), targetBundleID: \(effectiveBundleId), team: \(team.identifier), useMainProfile: \(self.context.useMainProfile)")
        
        self.setProgress(10)

        self.debugLog("[FetchProvisioningProfiles] Preparing main provisioning profile for \(fetchTarget.bundleIdentifier)...")
        let profile = try await self.provisionAndFetchProfile(for: fetchTarget, parentTarget: nil, team: team)
        self.debugLog("[FetchProvisioningProfiles] Main profile prepared successfully for \(effectiveBundleId), expiration: \(String(describing: profile.expirationDate))")
        
        var profiles = [effectiveBundleId: profile]
        
        guard !self.context.useMainProfile, !appExtensions.isEmpty else {
            self.setProgress(100)
            self.debugLog("[FetchProvisioningProfiles] Total profiles prepared: \(profiles.count) -> keys: \(Array(profiles.keys))")
            return profiles
        }
        
        self.setProgress(50)
        self.debugLog("[FetchProvisioningProfiles] Preparing profiles for \(appExtensions.count) app extensions...")
        try await withThrowingTaskGroup(of: (String, ALTProvisioningProfile).self) { group in
            for appExtension in appExtensions {
                group.addTask {
                    self.verboseLog("[FetchProvisioningProfiles] Preparing extension profile for \(appExtension.bundleIdentifier)...")
                    let extProfile = try await self.provisionAndFetchProfile(for: appExtension, parentTarget: fetchTarget, team: team)
                    // Use customized bundle ID if applicable
                    let updatedExtensionBundleId = appExtension.bundleIdentifier.replacingOccurrences(of: fetchTarget.bundleIdentifier, with: effectiveBundleId)
                    self.verboseLog("[FetchProvisioningProfiles] Extension profile prepared for \(updatedExtensionBundleId)")
                    return (updatedExtensionBundleId, extProfile)
                }
            }
            
            var completedCount = 0
            let totalExtensions = appExtensions.count
            let startProgress = self.progress.completedUnitCount
            let endProgress: Int64 = 100
            let range = endProgress - startProgress
            
            for try await (bundleId, extProfile) in group {
                profiles[bundleId] = extProfile
                self.debugLog("[FetchProvisioningProfiles] Added profile for extension bundle ID: \(bundleId)")
                completedCount += 1
                if range > 0 {
                    let percent = startProgress + Int64(Double(completedCount) / Double(totalExtensions) * Double(range))
                    self.setProgress(percent)
                }
            }
        }
        
        self.debugLog("[FetchProvisioningProfiles] Total profiles prepared: \(profiles.count) -> keys: \(Array(profiles.keys))")
        return profiles
    }


    private func getPreferredBundleID(for fetchTarget: ProfileFetchTarget, team: ALTTeam) async -> String? {
        // Capture only the bundle ID string for the background closure;
        // the whole target (which holds [String: Any] entitlements) is
        // not Sendable.
        let fetchTargetBundleID = fetchTarget.bundleIdentifier
        return await DatabaseManager.shared.persistentContainer.performBackgroundTask { [weak self] (context) -> String? in
            guard let self else { return nil }
            let target = self.context.targetBundleIdentifier
            let predicate = NSPredicate(
                format: "(%K == %@) OR (%K == %@)",
                #keyPath(InstalledApp.customBundleIdentifier), target,
                #keyPath(InstalledApp.resignedBundleIdentifier), target
            )
            guard let installedApp = InstalledApp.first(satisfying: predicate, in: context) else {
                self.verboseLog("[FetchProvisioningProfiles] No existing InstalledApp found for target: \(target)")
                return nil
            }
            
            // Teams match if installedApp.team has same identifier as team (or team is nil)
            // AND installedApp.resignedBundleIdentifier actually contains the team's identifier.
            let teamsMatch = (installedApp.team?.identifier == team.identifier || installedApp.team == nil)
                             && installedApp.resignedBundleIdentifier.contains(team.identifier)
            
            self.verboseLog("[FetchProvisioningProfiles] preferredBundleID check: app=\(fetchTargetBundleID), installedResignedID=\(installedApp.resignedBundleIdentifier), installedTeam=\(installedApp.team?.identifier ?? "nil"), targetTeam=\(team.identifier), teamsMatch=\(teamsMatch)")

            // TODO: @mahee96: Try to keep the debug build and release build operations similar, refactor later with proper reasoning
            //                 for now, restricted it to debug on simulator only
            #if DEBUG && targetEnvironment(simulator)

            let result = teamsMatch ? installedApp.resignedBundleIdentifier : nil
            self.debugLog("[FetchProvisioningProfiles] preferredBundleID result (DEBUG simulator): \(result ?? "nil")")
            return result

            #else
            
            let result = teamsMatch ? installedApp.resignedBundleIdentifier : nil
            self.debugLog("[FetchProvisioningProfiles] preferredBundleID result: \(result ?? "nil")")
            return result
            
            #endif
        }
    }
    
    private func provisionAndFetchProfile(for target: ProfileFetchTarget,
                                          parentTarget: ProfileFetchTarget?,
                                          team: ALTTeam) async throws -> ALTProvisioningProfile {
        let parentID: String
        if let preferredBundleID = await self.getPreferredBundleID(for: target, team: team) {
            parentID = preferredBundleID
        } else if self.context.appendTeamID {
            parentID = "\(self.context.targetBundleIdentifier).\(team.identifier)"
        } else {
            parentID = self.context.targetBundleIdentifier
        }

        let bundleID: String
        if let parentTarget = parentTarget {
            guard target.bundleIdentifier.hasPrefix(parentTarget.bundleIdentifier + ".") else {
                throw OperationError.invalidApp(reason: "Extension bundle ID '\(target.bundleIdentifier)' does not start with parent bundle ID '\(parentTarget.bundleIdentifier)'.")
            }
            let suffix = String(target.bundleIdentifier.dropFirst(parentTarget.bundleIdentifier.count))
            bundleID = parentID + suffix
            self.debugLog("[FetchProvisioningProfiles] Extension bundleID with suffix: \(bundleID)")
        } else {
            bundleID = parentID
            self.debugLog("[FetchProvisioningProfiles] App bundleID: \(bundleID)")
        }
        
        let preferredName: String
        
        if let parentTarget = parentTarget {
            preferredName = parentTarget.name + " " + target.name
        } else {
            preferredName = target.name
        }
        
        self.debugLog("[FetchProvisioningProfiles] Registering App ID with name '\(preferredName)' and bundleID '\(bundleID)'...")
        let appID = try await self.registerAppID(for: target, name: preferredName, bundleIdentifier: bundleID, team: team)
        self.debugLog("[FetchProvisioningProfiles] App ID registered successfully: \(appID.bundleIdentifier) (\(appID.identifier))")
        
        // When the identity came from the DB record (no .app on disk),
        // entitlements are unknown, so the portal features/groups are
        // left as they are — the App ID was configured at install time
        // and the profile download only needs the App ID to exist.
        // Rewriting features from empty entitlements would drop the
        // app's non-mandatory features, so skip the update entirely.
        let groupAppID: ALTAppID
        if target.hasEntitlements {
            self.debugLog("[FetchProvisioningProfiles] Updating features for App ID \(appID.bundleIdentifier)...")
            let updatedAppID = try await self.updateFeatures(for: appID, target: target, team: team)
            
            self.debugLog("[FetchProvisioningProfiles] Updating app groups for App ID \(updatedAppID.bundleIdentifier)...")
            groupAppID = try await self.updateAppGroups(for: updatedAppID, target: target, team: team)
        } else {
            self.debugLog("[FetchProvisioningProfiles] No entitlements available for \(target.bundleIdentifier); skipping portal features/groups update.")
            groupAppID = appID
        }
        
        self.debugLog("[FetchProvisioningProfiles] Fetching provisioning profile from Apple for App ID \(groupAppID.bundleIdentifier)...")
        let profile = try await DeveloperPortalProxy.shared.downloadProvisioningProfile(for: groupAppID, deviceType: DeveloperPortalProxy.currentDeviceType, team: team)
        self.debugLog("[FetchProvisioningProfiles] Provisioning profile fetched for \(groupAppID.bundleIdentifier) (Name: \(profile.name), Expiration: \(String(describing: profile.expirationDate)))")
        return profile
    }
}


private extension FetchProvisioningProfilesOperation{
        
    func registerAppID(for target: ProfileFetchTarget,
                               name: String,
                               bundleIdentifier: String,
                               team: ALTTeam) async throws -> ALTAppID {
        let appIDs = try await TaskChainCoalescer.shared.coalesce(key: "fetch_app_ids_\(team.identifier)") {
            if let cachedAppIDs = self.context.sharedContext.appIDs {
                self.debugLog("[FetchProvisioningProfiles] Using cached App IDs from shared context.")
                return cachedAppIDs
            }
            self.debugLog("[FetchProvisioningProfiles] Fetching existing App IDs from Apple for team \(team.identifier)...")
            let fetchedAppIDs = try await DeveloperPortalProxy.shared.fetchAppIDs(for: team)
            self.context.sharedContext.appIDs = fetchedAppIDs
            self.verboseLog("[FetchProvisioningProfiles] Found \(fetchedAppIDs.count) existing App IDs on portal for team \(team.identifier): \(fetchedAppIDs.map { $0.bundleIdentifier })")
            return fetchedAppIDs
        }
        
        if let appID = appIDs.first(where: { $0.bundleIdentifier.lowercased() == bundleIdentifier.lowercased() }) {
            self.debugLog("[FetchProvisioningProfiles] Found existing App ID on portal: \(appID.bundleIdentifier)")
            return appID
        } else {
            // Defense in depth: the computed bundleIdentifier can be
            // wrong when the pipeline was handed a stale record, even
            // though the App ID already exists on the portal under the
            // record's exact resigned ID. Before spending a quota slot
            // on addAppID, try the InstalledApp record's own
            // identifiers against the portal list and reuse on a
            // match.
            for candidate in await self.recordBundleIDCandidates(for: target) {
                if let appID = appIDs.first(where: { $0.bundleIdentifier.lowercased() == candidate.lowercased() }) {
                    self.debugLog("[FetchProvisioningProfiles] Reusing existing App ID on portal via record fallback: \(appID.bundleIdentifier) (computed key '\(bundleIdentifier)' missed)")
                    return appID
                }
            }

            let requiredAppIDs = 1 + target.extensions.count
            let availableAppIDs = max(0, Team.maximumFreeAppIDs - appIDs.count)
            self.verboseLog("[FetchProvisioningProfiles] App ID not found on portal for '\(bundleIdentifier)'. Required: \(requiredAppIDs), Available: \(availableAppIDs) (teamType: \(team.type))")
            
            let sortedExpirationDates = appIDs.compactMap { $0.expirationDate }.sorted(by: { $0 < $1 })
            
            // Quota guard: when no App ID slot is free, creating one
            // can only fail at Apple's portal with a bare 9120. Fail
            // fast locally and name the earliest expiry so the user
            // knows when to retry, instead of spending a portal
            // round-trip on a request Apple will reject.
            if availableAppIDs == 0 {
                let message: String
                if let earliestExpiry = sortedExpirationDates.first {
                    let formatter = DateFormatter()
                    formatter.dateStyle = .medium
                    formatter.timeStyle = .none
                    message = "Your maximum App ID limit has been reached (10 App IDs per 7 days). The next App ID slot frees on \(formatter.string(from: earliestExpiry)). Please try again after that date."
                } else {
                    message = "Your maximum App ID limit has been reached (10 App IDs per 7 days). Please try again after an App ID expires."
                }
                throw OperationError.invalidParameters(message)
            }
            
            let appIDName = self.sanitizeAppIDName(name: name, bundleIdentifier: bundleIdentifier)
            
            self.debugLog("[FetchProvisioningProfiles] Calling DeveloperPortalProxy.shared.addAppID with name '\(appIDName)' and identifier '\(bundleIdentifier)'...")
            let appID = try await DeveloperPortalProxy.shared.addAppID(name: appIDName, bundleIdentifier: bundleIdentifier, team: team)
            self.context.sharedContext.appendAppID(appID)
            self.debugLog("[FetchProvisioningProfiles] Successfully registered new App ID '\(appID.bundleIdentifier)' on Apple portal.")
            return appID
        }
    }
    
    /// Bundle-ID candidates from the InstalledApp record itself, for
    /// the registerAppID reuse fallback: the record's exact
    /// resignedBundleIdentifier, its plain bundleIdentifier, and —
    /// for an extension target — the resigned parent ID plus the
    /// extension suffix. The record is re-fetched by objectID in the
    /// operation's dbBackgroundContext (same pattern as the
    /// profile-fetch identity fallback), so a stale caller object
    /// can't poison the lookup; only the objectID and the target's
    /// bundle-ID string cross into the closure.
    private func recordBundleIDCandidates(for target: ProfileFetchTarget) async -> [String] {
        guard let installedApp = self.context.installedApp else { return [] }
        let installedAppObjectID = installedApp.objectID
        let targetBundleID = target.bundleIdentifier
        let dbContext = self.context.dbBackgroundContext
        return await dbContext.perform {
            // existingObject (not object(with:)): a record deleted by
            // another process throws instead of handing back a fault
            // that would crash on first property access.
            guard let object = try? dbContext.existingObject(with: installedAppObjectID),
                  let record = object as? InstalledApp else { return [] }
            var ids: [String] = []
            if !record.resignedBundleIdentifier.isEmpty {
                ids.append(record.resignedBundleIdentifier)
            }
            if !record.bundleIdentifier.isEmpty {
                ids.append(record.bundleIdentifier)
            }
            if targetBundleID.hasPrefix(record.bundleIdentifier + "."),
               !record.resignedBundleIdentifier.isEmpty {
                let suffix = String(targetBundleID.dropFirst(record.bundleIdentifier.count))
                ids.append(record.resignedBundleIdentifier + suffix)
            }
            return ids
        }
    }
    
    func updateFeatures(for appID: ALTAppID, target: ProfileFetchTarget, team: ALTTeam) async throws -> ALTAppID {
        let bundleID = target.bundleIdentifier
        var entitlements = self.context.customEntitlementsByBundleID[bundleID]
            ?? target.entitlements
        for (key, value) in context.additionalEntitlements {
            entitlements[key] = value
        }
        
        guard let allowedFeatures = team.type.allowedFeatures else {
            throw OperationError.invalidParameters("Cannot update features for unknown team type.")
        }
        
        var targetFeatures: [ALTFeature: String] = [:]
        var droppedFeatures: Set<ALTFeature> = []
        
        // Filter applicable features
        for (key, value) in entitlements {
            guard let feature = ALTFeature(entitlement: ALTEntitlement(rawValue: key)) else { 
                continue 
            }
            let isEnabled = (value as? [Any])?.isEmpty == false || (value as? Bool) ?? true
            
            if allowedFeatures.contains(feature) {
                targetFeatures[feature] = isEnabled ? "true" : "false"
            } else {
                droppedFeatures.insert(feature)
            }
        }
        
        // Force apply mandatory features
        for feature in AppConstants.mandatoryFeatures {
            if allowedFeatures.contains(feature) {
                targetFeatures[feature] = "true"
            } else {
                droppedFeatures.insert(feature)
            }
        }
        
        if !droppedFeatures.isEmpty {
            let bulleted = droppedFeatures.map { "  • \($0.rawValue)" }.joined(separator: "\n")
            self.debugLog("[FetchProvisioningProfiles] Dropped non-applicable features for team type \(team.type):\n\(bulleted)")
        }
        
        // check if we really need to make a update on portal
        let currentFeatures = appID.features
        let needsUpdate = targetFeatures.contains { feature, targetValue in
            // if not available yet assume feature = off
            let currentValue = currentFeatures[feature] ?? "false"
            return currentValue != targetValue
        }
        guard needsUpdate else { 
            self.debugLog("[FetchProvisioningProfiles] Features for App ID \(appID.bundleIdentifier) are already satisfied. Skipping portal update.")
            return appID 
        }
        
        // set for requesting and send request
        var appID = appID
        appID.features = targetFeatures
        
        do {
            let updated = try await DeveloperPortalProxy.shared.updateAppID(appID, team: team)
            self.verboseLog("[FetchProvisioningProfiles] Updated features for App ID \(updated.bundleIdentifier).")
            return updated
        } catch {
            self.debugLog("[FetchProvisioningProfiles] Failed to update features for App ID \(appID.bundleIdentifier). \(error.localizedDescription)")
            throw error
        }
    }
    
    func updateAppGroups(for appID: ALTAppID, target: ProfileFetchTarget, team: ALTTeam) async throws -> ALTAppID {
        let bundleID = target.bundleIdentifier
        var entitlements = self.context.customEntitlementsByBundleID[bundleID]
            ?? target.entitlements
        for (key, value) in self.context.additionalEntitlements {
            entitlements[key] = value
        }
                
        guard var applicationGroups = entitlements[ALTEntitlement.appGroups.rawValue] as? [String], !applicationGroups.isEmpty else {
            verboseLog("[FetchProvisioningProfiles] App ID \(appID.bundleIdentifier) has no app groups, skipping assignment.")
            // Assigning an App ID to an empty app group array fails,
            // so just do nothing if there are no app groups.
            return appID
        }
        
        for group in applicationGroups {
            if group.contains("$(APP_GROUP_IDENTIFIER)") {
                self.debugLog("[FetchProvisioningProfiles] Error: Application group contains raw placeholder '$(APP_GROUP_IDENTIFIER)': \(group)")
                throw OperationError.invalidParameters("Application group '\(group)' contains raw placeholder '$(APP_GROUP_IDENTIFIER)'.")
            }
        }
        
        if target.isAltStoreApp {
            verboseLog("[FetchProvisioningProfiles] Application groups before modifying for SideStore: \(applicationGroups)")
            
            // Remove app groups that contain AltStore since they can be problematic (cause SideStore to expire early)
            for (index, group) in applicationGroups.enumerated() {
                if group.contains("AltStore") {
                    verboseLog("[FetchProvisioningProfiles] Removing application group: \(group)")
                    applicationGroups.remove(at: index)
                }
            }
            
            // Make sure we add .AltWidget for the widget
            var altStoreAppGroupID = Bundle.baseAltStoreAppGroupID
            for (_, group) in applicationGroups.enumerated() {
                if group.contains("AltWidget") {
                    altStoreAppGroupID += ".AltWidget"
                    break
                }
            }
            
            // Potentially updating app groups for this specific AltStore.
            // Find the (unique) AltStore app group, then replace it
            // with the correct "base" app group ID.
            // Otherwise, we may append a duplicate team identifier to the end.
            if let index = applicationGroups.firstIndex(where: { $0.contains(Bundle.baseAltStoreAppGroupID) }) {
                applicationGroups[index] = altStoreAppGroupID
            } else {
                applicationGroups.append(altStoreAppGroupID)
            }
        }
        verboseLog("[FetchProvisioningProfiles] Application groups: \(applicationGroups)")
        
        var seenGroupIDs = Set<String>()
        
        do {
            let appGroups = try await TaskChainCoalescer.shared.coalesce(key: "fetch_app_groups_\(team.identifier)") {
                if let cachedGroups = self.context.sharedContext.appGroups {
                    self.debugLog("[FetchProvisioningProfiles] Using cached App Groups from shared context.")
                    return cachedGroups
                }
                self.debugLog("[FetchProvisioningProfiles] Fetching existing App Groups from Apple for team \(team.identifier)...")
                let fetched = try await DeveloperPortalProxy.shared.fetchAppGroups(for: team)
                self.context.sharedContext.appGroups = fetched
                self.verboseLog("[FetchProvisioningProfiles] Found \(fetched.count) existing App Groups on portal for team \(team.identifier): \(fetched.map { $0.groupIdentifier })")
                return fetched
            }
            self.verboseLog("[FetchProvisioningProfiles] Active App Groups for team \(team.identifier): \(appGroups.map { $0.groupIdentifier })")
            
            var groups = [ALTAppGroup]()
            
            for groupIdentifier in applicationGroups {
                let adjustedGroupIdentifier = try await self.adjustedGroupIdentifier(for: groupIdentifier, appID: appID, target: target, team: team)
                guard seenGroupIDs.insert(adjustedGroupIdentifier).inserted else { continue }
                
                let group: ALTAppGroup
                if let existing = self.context.sharedContext.appGroups?.first(where: { $0.groupIdentifier == adjustedGroupIdentifier }) {
                    group = existing
                } else {
                    // Not all characters are allowed in group names, so we replace periods with spaces (like Apple does).
                    let name = "SideStore " + groupIdentifier.replacingOccurrences(of: ".", with: " ")
                    do {
                        group = try await TaskChainCoalescer.shared.coalesce(key: "add_app_group_\(adjustedGroupIdentifier)") {
                            // skip add if already added into shared by other tasks
                            if let existing = self.context.sharedContext.appGroups?.first(where: { $0.groupIdentifier == adjustedGroupIdentifier }) {
                                return existing
                            }
                            let newGroup = try await DeveloperPortalProxy.shared.addAppGroup(name: name, groupIdentifier: adjustedGroupIdentifier, team: team)
                            self.context.sharedContext.appendAppGroup(newGroup)
                            self.verboseLog("[FetchProvisioningProfiles] Created new App Group \(newGroup.groupIdentifier).")
                            return newGroup
                        }
                    } catch {
                        self.debugLog("[FetchProvisioningProfiles] Failed to create new App Group \(adjustedGroupIdentifier). \(error.localizedDescription)")
                        throw error
                    }
                }
                groups.append(group)
            }
            
            try await DeveloperPortalProxy.shared.assignAppID(appID, to: Array(groups), team: team)
            let groupIDs = groups.map { $0.groupIdentifier }
            self.debugLog("[FetchProvisioningProfiles] Assigned App ID \(appID.bundleIdentifier) to App Groups \(groupIDs.description).")
            
            return appID
        } catch {
            let groupIDs = Array(seenGroupIDs.isEmpty ? Set(applicationGroups.map { $0 + "." + team.identifier }) : seenGroupIDs)
            self.debugLog("[FetchProvisioningProfiles] Failed to assign/create App Groups \(groupIDs) for App ID \(appID.bundleIdentifier): \(error.localizedDescription)")
            throw error
        }
    }

    func adjustedGroupIdentifier(for groupIdentifier: String, appID: ALTAppID, target: ProfileFetchTarget, team: ALTTeam) async throws -> String {
        // Currently Build.xconfig for debug appends suffix as TEAMID already
        #if DEBUG
        if groupIdentifier.contains(Bundle.baseAltStoreAppGroupID) && groupIdentifier.contains(team.identifier) {
            return groupIdentifier
        }
        #endif

        let rawGroupID = groupIdentifier.hasPrefix("group.") ? String(groupIdentifier.dropFirst("group.".count)) : groupIdentifier
        let targetBundleID = target.bundleIdentifier
        let contextTargetBundleID = self.context.targetBundleIdentifier
        
        let matchesBundleID = rawGroupID.caseInsensitiveCompare(targetBundleID) == .orderedSame ||
                              rawGroupID.caseInsensitiveCompare(contextTargetBundleID) == .orderedSame
        let isExactCaseMatch = rawGroupID == targetBundleID || rawGroupID == contextTargetBundleID

        if matchesBundleID && !isExactCaseMatch {
            let correctedGroup = "group." + appID.bundleIdentifier
            let originalGroupWithTeam = groupIdentifier + "." + team.identifier
            
            if UserDefaults.standard.autoFixAppGroupIDs {
                return correctedGroup
            } else {
                let decision = try await self.context.handler.userCustomizationHandler.resolveAppGroupMismatch(
                    originalGroup: originalGroupWithTeam,
                    correctedGroup: correctedGroup
                )
                switch decision {
                case .correctAndProceed(let group):
                    return group
                case .keepOriginal(let group):
                    return group
                }
            }
        }

        return groupIdentifier + "." + team.identifier
    }
}

private extension FetchProvisioningProfilesOperation {
    func sanitizeAppIDName(name: String, bundleIdentifier: String) -> String {
        let sanitizedName = self.sanitizeToAscii(name)
        if !sanitizedName.isEmpty {
            return sanitizedName
        }

        return self.sanitizeToAscii(bundleIdentifier)
    }

    func sanitizeToAscii(_ string: String) -> String {
        let romanized = string.applyingTransform(.toLatin, reverse: false) ?? string

        let asciiConverted: String
        if let icuTransliterated = romanized.applyingTransform(StringTransform("Latin-ASCII"), reverse: false) {
            asciiConverted = icuTransliterated
        } else if let lossyData = romanized.data(using: .ascii, allowLossyConversion: true),
                  let lossyString = String(data: lossyData, encoding: .ascii) {
            asciiConverted = lossyString
        } else {
            asciiConverted = romanized
        }

        var result = ""
        result.reserveCapacity(min(asciiConverted.utf8.count, 50))
        var lastWasSpace = true

        for scalar in asciiConverted.unicodeScalars {
            if result.count >= 50 { break }

            if (scalar.value >= 0x30 && scalar.value <= 0x39) ||
               (scalar.value >= 0x41 && scalar.value <= 0x5A) ||
               (scalar.value >= 0x61 && scalar.value <= 0x7A) {
                result.unicodeScalars.append(scalar)
                lastWasSpace = false
            } else if !lastWasSpace {
                result.append(" ")
                lastWasSpace = true
            }
        }

        if lastWasSpace, !result.isEmpty {
            result.removeLast()
        }

        return result
    }
}
