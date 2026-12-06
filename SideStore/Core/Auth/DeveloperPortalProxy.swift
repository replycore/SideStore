//
//  DeveloperPortalProxy.swift
//  SideStore
//
//  Created by Magesh K on 2026-06-29.
//  Copyright © 2026 SideStore. All rights reserved.
//

@preconcurrency import UIKit
import SideSign

public class DeveloperPortalProxy {
    public static let shared: DeveloperPortalProxy = DeveloperPortalProxyWithAuth()
    
    public static var currentDeviceType: ALTDeviceType {
        #if os(tvOS)
        return .tv
        #elseif os(visionOS)
        return .vision
        #elseif os(watchOS)
        return .watch
        #else
        return UIDevice.current.userInterfaceIdiom == .pad ? .ipad : .iphone
        #endif
    }
    
    fileprivate init() {}
    
    private func getSession() async throws -> ALTAppleAPISession {
        try await AuthManager.shared.getAuthenticatedSession()
    }

    /// Transient Apple "session expired" rejections are not a dead
    /// session. Apple's developer API answers "Your session has
    /// expired. Please log in." — which SideSign surfaces as
    /// ServerError.underlyingError(code: -1, message: detail) — whenever
    /// a request's auth does not validate, and that happens transiently
    /// when the Anisette one-time password is stale: the same session
    /// works moments later with fresh Anisette data (2026-12-05, and
    /// the 3.8.15.92 in-app beta update that failed on it). A single
    /// such rejection must not fail a whole update. Retry the session
    /// fetch + portal call a bounded number of times, with a FRESH
    /// Anisette fetch each attempt: SideSign caches remote Anisette
    /// data for 30 s, so the cache is cleared before retrying —
    /// otherwise the retry would reuse the same stale one-time
    /// password and fail identically. A genuinely expired session
    /// (revoked token) fails every attempt and is still thrown
    /// unchanged, so the retry cannot mask a real expiry. Only
    /// transient failures are retried; hard auth/quota errors
    /// (wrong credentials, 9120, …) throw immediately. The retry is
    /// in this shared proxy, so refresh benefits from the same
    /// transient tolerance — the success path is untouched, and only
    /// would-be failures get another chance.
    private func retryTransientSessionError<T>(_ operation: () async throws -> T) async throws -> T {
        var attempt = 1
        while true {
            do {
                return try await operation()
            } catch {
                guard Self.isTransientSessionError(error), attempt < 3 else {
                    throw error
                }
                debugLog("[DeveloperPortalProxy] Transient session error on attempt \(attempt)/3, retrying with fresh Anisette data: \(error.localizedDescription)")
                // Force a fresh Anisette fetch on the next attempt —
                // without this the 30 s remote cache would hand back
                // the same stale one-time password.
                SideSign.AnisetteDataManager.shared.clearCache()
                attempt += 1
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                try Task.checkCancellation()
            }
        }
    }

    private static func isTransientSessionError(_ error: Error) -> Bool {
        // Apple's "session expired" rejection of a stale Anisette
        // one-time password (SideSign: ServerError.underlyingError
        // code -1, message is Apple's detail string).
        if let serverError = error as? SideSign.ServerError,
           case .underlyingError(let code, let message) = serverError,
           code == -1,
           message.localizedCaseInsensitiveContains("session has expired") {
            return true
        }
        // The Anisette fetch itself failed (remote server hiccup) —
        // also transient; the next attempt re-fetches.
        if error is SideSign.AnisetteError { return true }
        // Plain network transient (timeout, dropped connection).
        if error is URLError { return true }
        return false
    }

    private func getTeam(_ team: ALTTeam? = nil) async throws -> ALTTeam {
        if let team { return team }
        return try await AuthManager.shared.getAuthenticatedTeam()
    }
    
    public func fetchTeams(for account: ALTAccount) async throws -> [ALTTeam] {
        let session = try await self.getSession()
        return try await ALTAppleAPI.shared.fetchTeams(for: account, session: session)
    }
    
    public func fetchCertificates(team: ALTTeam? = nil) async throws -> [ALTX509Certificate] {
        // Wrapped: VerifyCertificateOperation (refresh pipeline step 2)
        // calls this BEFORE the profile fetch, so an unwrapped
        // fetchCertificates let one transient "session has expired"
        // rejection kill a whole refresh before the retry-protected
        // fetchAppIDs/downloadProvisioningProfile ever ran (2026-12-06
        // 20:22, two in-app refresh failures on 0.7.0.83).
        return try await self.retryTransientSessionError {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.fetchCertificates(for: team, session: session)
        }
    }
    
    @discardableResult
    public func createCertificate(machineName: String, type: CertificateType = .development, team: ALTTeam? = nil) async throws -> ALTCertificate {
        let session = try await self.getSession()
        let team = try await self.getTeam(team)
        return try await ALTAppleAPI.shared.addCertificate(machineName: machineName, type: type, to: team, session: session)
    }
    
    @discardableResult
    public func revokeCertificate(_ certificate: ALTX509Certificate, team: ALTTeam? = nil) async throws -> Bool {
        let session = try await self.getSession()
        let team = try await self.getTeam(team)
        return try await ALTAppleAPI.shared.revokeCertificate(certificate, for: team, session: session)
    }
    
    public func fetchDevices(for team: ALTTeam? = nil, types: ALTDeviceType = .all) async throws -> [ALTDevice] {
        let session = try await self.getSession()
        let team = try await self.getTeam(team)
        return try await ALTAppleAPI.shared.fetchDevices(for: team, types: types, session: session)
    }
    
    @discardableResult
    public func registerDevice(name: String, identifier: String, type: ALTDeviceType = DeveloperPortalProxy.currentDeviceType, team: ALTTeam? = nil) async throws -> ALTDevice {
        let session = try await self.getSession()
        let team = try await self.getTeam(team)
        return try await ALTAppleAPI.shared.registerDevice(name: name, identifier: identifier, type: type, team: team, session: session)
    }

    @discardableResult
    public func updateDevice(_ device: ALTDevice, team: ALTTeam? = nil) async throws -> ALTDevice {
        let session = try await self.getSession()
        let team = try await self.getTeam(team)
        return try await ALTAppleAPI.shared.updateDevice(device, team: team, session: session)
    }

    @discardableResult
    public func disableDevice(_ device: ALTDevice, team: ALTTeam? = nil) async throws -> ALTDevice {
        let session = try await self.getSession()
        let team = try await self.getTeam(team)
        return try await ALTAppleAPI.shared.disableDevice(device, team: team, session: session)
    }

    @discardableResult
    public func deleteDevice(_ device: ALTDevice, team: ALTTeam? = nil) async throws -> Bool {
        let session = try await self.getSession()
        let team = try await self.getTeam(team)
        return try await ALTAppleAPI.shared.deleteDevice(device, team: team, session: session)
    }

    public func fetchAppIDs(team: ALTTeam? = nil) async throws -> [ALTAppID] {
        return try await self.retryTransientSessionError {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.fetchAppIDs(for: team, session: session)
        }
    }

    public func fetchAppIDs(for team: ALTTeam) async throws -> [ALTAppID] {
        try await self.fetchAppIDs(team: team)
    }

    @discardableResult
    public func addAppID(name: String, bundleIdentifier: String, team: ALTTeam? = nil) async throws -> ALTAppID {
        let session = try await self.getSession()
        let team = try await self.getTeam(team)
        return try await ALTAppleAPI.shared.addAppID(withName: name, bundleIdentifier: bundleIdentifier, team: team, session: session)
    }

    @discardableResult
    public func updateAppID(_ appID: ALTAppID, team: ALTTeam? = nil) async throws -> ALTAppID {
        let session = try await self.getSession()
        let team = try await self.getTeam(team)
        return try await ALTAppleAPI.shared.updateAppID(appID, team: team, session: session)
    }

    @discardableResult
    public func deleteAppID(_ appID: ALTAppID, team: ALTTeam? = nil) async throws -> Bool {
        let session = try await self.getSession()
        let team = try await self.getTeam(team)
        return try await ALTAppleAPI.shared.deleteAppID(appID, for: team, session: session)
    }

    @discardableResult
    public func deleteAppID(_ appID: ALTAppID, for team: ALTTeam) async throws -> Bool {
        try await self.deleteAppID(appID, team: team)
    }

    public func fetchAppGroups(team: ALTTeam? = nil) async throws -> [ALTAppGroup] {
        // Wrapped: same transient session tolerance — updateAppGroups
        // on the refresh path (when entitlements are known) calls this
        // after the profile fetch, and the same stale-OTP rejection
        // would otherwise fail the refresh outright.
        return try await self.retryTransientSessionError {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.fetchAppGroups(for: team, session: session)
        }
    }

    public func fetchAppGroups(for team: ALTTeam) async throws -> [ALTAppGroup] {
        try await self.fetchAppGroups(team: team)
    }

    @discardableResult
    public func addAppGroup(name: String, groupIdentifier: String, team: ALTTeam? = nil) async throws -> ALTAppGroup {
        let session = try await self.getSession()
        let team = try await self.getTeam(team)
        return try await ALTAppleAPI.shared.addAppGroup(name: name, groupIdentifier: groupIdentifier, team: team, session: session)
    }

    @discardableResult
    public func updateAppGroup(_ group: ALTAppGroup, team: ALTTeam? = nil) async throws -> ALTAppGroup {
        let session = try await self.getSession()
        let team = try await self.getTeam(team)
        return try await ALTAppleAPI.shared.updateAppGroup(group, team: team, session: session)
    }

    @discardableResult
    public func assignAppID(_ appID: ALTAppID, to groups: [ALTAppGroup], team: ALTTeam? = nil) async throws -> ALTAppID {
        let session = try await self.getSession()
        let team = try await self.getTeam(team)
        return try await ALTAppleAPI.shared.assign(appID, to: groups, team: team, session: session)
    }

    @discardableResult
    public func assign(_ appID: ALTAppID, to groups: [ALTAppGroup], team: ALTTeam? = nil) async throws -> ALTAppID {
        try await self.assignAppID(appID, to: groups, team: team)
    }

    @discardableResult
    public func deleteAppGroup(_ group: ALTAppGroup, team: ALTTeam? = nil) async throws -> Bool {
        let session = try await self.getSession()
        let team = try await self.getTeam(team)
        return try await ALTAppleAPI.shared.deleteAppGroup(group, team: team, session: session)
    }

    public func listProvisioningProfiles(includeTeamProfiles: Bool = true, team: ALTTeam? = nil) async throws -> [ALTListedProvisioningProfile] {
        let session = try await self.getSession()
        let team = try await self.getTeam(team)
        return try await ALTAppleAPI.shared.listProvisioningProfiles(includeTeamProfiles: includeTeamProfiles, for: team, session: session)
    }

    public func downloadProvisioningProfile(for appID: ALTAppID, isTeamProfile: Bool = true, deviceType: ALTDeviceType = DeveloperPortalProxy.currentDeviceType, team: ALTTeam? = nil) async throws -> ALTProvisioningProfile {
        return try await self.retryTransientSessionError {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.downloadProvisioningProfile(for: appID, isTeamProfile: isTeamProfile, deviceType: deviceType, team: team, session: session)
        }
    }

    public func downloadProvisioningProfile(for appID: ALTAppID, isTeamProfile: Bool = true, type: ALTProfileType, team: ALTTeam? = nil) async throws -> ALTProvisioningProfile {
        let session = try await self.getSession()
        let team = try await self.getTeam(team)
        return try await ALTAppleAPI.shared.downloadProvisioningProfile(for: appID, isTeamProfile: isTeamProfile, type: type, team: team, session: session)
    }

    public func downloadProvisioningProfile(profileID: String, team: ALTTeam? = nil) async throws -> ALTProvisioningProfile {
        let session = try await self.getSession()
        let team = try await self.getTeam(team)
        return try await ALTAppleAPI.shared.downloadProvisioningProfile(profileID: profileID, team: team, session: session)
    }

    public func createProvisioningProfile(name: String, appID: ALTAppID, certificateIDs: [String], deviceIDs: [String], team: ALTTeam? = nil) async throws -> ALTProvisioningProfile {
        let session = try await self.getSession()
        let team = try await self.getTeam(team)
        #if os(tvOS)
        let subPlatform: String? = "tvOS"
        #else
        let subPlatform: String? = nil
        #endif
        return try await ALTAppleAPI.shared.createProvisioningProfile(name: name, appID: appID, certificateIDs: certificateIDs, deviceIDs: deviceIDs, subPlatform: subPlatform, team: team, session: session)
    }

    public func createProvisioningProfile(name: String, appID: ALTAppID, certificateIDs: [String], deviceIDs: [String] = [], type: ALTProfileType, team: ALTTeam? = nil) async throws -> ALTProvisioningProfile {
        let session = try await self.getSession()
        let team = try await self.getTeam(team)
        return try await ALTAppleAPI.shared.createProvisioningProfile(name: name, appID: appID, certificateIDs: certificateIDs, deviceIDs: deviceIDs, type: type, team: team, session: session)
    }

    public func updateProvisioningProfile(profileID: String, name: String, appIDId: String, certificateIDs: [String], deviceIDs: [String], team: ALTTeam? = nil) async throws -> ALTProvisioningProfile {
        let session = try await self.getSession()
        let team = try await self.getTeam(team)
        #if os(tvOS)
        let subPlatform: String? = "tvOS"
        #else
        let subPlatform: String? = nil
        #endif
        return try await ALTAppleAPI.shared.updateProvisioningProfile(profileID: profileID, name: name, appIDId: appIDId, certificateIDs: certificateIDs, deviceIDs: deviceIDs, subPlatform: subPlatform, team: team, session: session)
    }

    public func updateProvisioningProfile(profileID: String, name: String, appIDId: String, certificateIDs: [String], deviceIDs: [String] = [], type: ALTProfileType, team: ALTTeam? = nil) async throws -> ALTProvisioningProfile {
        let session = try await self.getSession()
        let team = try await self.getTeam(team)
        return try await ALTAppleAPI.shared.updateProvisioningProfile(profileID: profileID, name: name, appIDId: appIDId, certificateIDs: certificateIDs, deviceIDs: deviceIDs, type: type, team: team, session: session)
    }

    @discardableResult
    public func deleteProvisioningProfile(profileID: String, team: ALTTeam? = nil) async throws -> Bool {
        let session = try await self.getSession()
        let team = try await self.getTeam(team)
        return try await ALTAppleAPI.shared.deleteProvisioningProfile(profileID: profileID, team: team, session: session)
    }
}

class DeveloperPortalProxyWithAuth: DeveloperPortalProxy {
    fileprivate override init() {
        super.init()
    }

    func fetchAccount(session: ALTAppleAPISession) async throws -> ALTAccount {
        try await ALTAppleAPI.shared.fetchAccount(session: session)
    }

    func signIn(appleID: String, 
                password: String, 
                anisetteData: ALTAnisetteData, 
                xcodeVersion: String, 
                machinePassword: String? = nil,
                accountRepairHandler: DeveloperPortal.AccountRepairHandler = DeveloperPortal.defaultAccountRepairHandler,
                verificationHandler: DeveloperPortal.VerificationHandler?) async throws -> (ALTAccount, ALTAppleAPISession) 
    {
        let authSession = try await ALTAppleAPI.shared.authenticate(
            appleID: appleID,
            password: password,
            anisetteData: anisetteData,
            xcodeVersion: xcodeVersion,
            machinePassword: machinePassword,
            accountRepairHandler: accountRepairHandler,
            verificationHandler: verificationHandler
        )
        return (authSession.account, authSession.session)
    }
}
