//
//  VerifyCertificateOperation.swift
//  SideStore
//
//  Created by Magesh K on 1/8/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

@preconcurrency import UIKit
import Foundation
import CoreData
import SideSign

final class VerifyCertificateOperation: BasePipelineOperation<InstallAppOperationContext, Void>, @unchecked Sendable {
    private let willResign: Bool
    
    init(context: InstallAppOperationContext, willResign: Bool = true) throws {
        self.willResign = willResign
        try super.init(context: context)
    }
    
    override func execute(parentProgress: Progress?) async throws {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[VerifyCertificateOperation] execute() started (willResign: \(self.willResign))")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[VerifyCertificateOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        self.setProgress(10)
        
        let team = try await AuthManager.shared.getAuthenticatedTeam()
        
        let bundleID = self.context.targetBundleIdentifier
        let (appName, installedAppSerial, initialStatus) = await self.fetchInstalledAppInitialState(bundleID: bundleID)
        var finalStatus = initialStatus
        
        do {
            // 2. Obtain active portal certificates directly from Apple Developer Portal
            let portalCertificates = try await DeveloperPortalProxy.shared.fetchCertificates(team: team)
            
            self.setProgress(30)
            
            let portalCertificateSerials = Set(portalCertificates.compactMap { $0.serialNumber })
            let signingCertificateSerial = self.context.targetSigningCertificate?.serialNumber
            
            debugLog("""
            [VerifyCertificateOperation] Parameter Accountability for '\(appName)' (\(bundleID)):
              • installedAppSerial           : \(installedAppSerial ?? "nil")
              • overrideCertSerial           : \(self.context.overrideSigningCertificate?.serialNumber ?? "nil")
              • activeCertSerial             : \(self.context.activeSigningCertificate?.serialNumber ?? "nil")
              • targetSigningCertSerial      : \(signingCertificateSerial ?? "nil")
              • portalCertificateSerials (\(portalCertificateSerials.count))  : \(Array(portalCertificateSerials))
              • willResign                   : \(self.willResign)
            """)
            
            if !willResign {
                debugLog("[VerifyCertificateOperation] Running in verification-only mode (!willResign) for '\(appName)'...")
                
                // A refresh is about to re-sign the app with the TARGET
                // certificate (the active / override cert), so that is
                // the certificate whose validity matters — NOT the cert
                // the app was last signed with. The cached old cert can
                // be stale or expired (e.g. the active cert was renewed
                // since the last refresh) while the active cert is valid;
                // validating the old cert would block a refresh that
                // would succeed. Only fail the refresh when the cert it
                // WILL use is revoked/expired. If there is no target
                // certificate at all, skip verification — the signing
                // step will still fail with a meaningful error if
                // signing is genuinely broken.
                if let targetCert = self.context.targetSigningCertificate?.x509 {
                    let result = await validateCertificate(targetCert, portalCertificateSerials: portalCertificateSerials, signingCertificateSerial: signingCertificateSerial)
                    finalStatus = result
                    self.context.targetCertStatus = result
                    try processValidationResult(result, description: "Target signing certificate", appName: appName, team: team)
                } else {
                    debugLog("[VerifyCertificateOperation] No target signing certificate for '\(appName)'; skipping verification.")
                }
                
            } else {
                // resigning branch
                debugLog("[VerifyCertificateOperation] Running in signing mode (resigning) for '\(appName)'...")
                
                let certType = self.context.overrideSigningCertificate != nil ? "Override" : "Active"
                guard let target = self.context.targetSigningCertificate else {
                    throw OperationError.invalidParameters("\(certType) certificate is missing.")
                }
                
                let result = await validateCertificate(target.x509, portalCertificateSerials: portalCertificateSerials, signingCertificateSerial: signingCertificateSerial)
                finalStatus = result
                self.context.targetCertStatus = result
                try processValidationResult(result, description: "Target signing certificate", appName: appName, team: team)
            }
            
            await self.persistStateIfChanged(bundleID: bundleID, status: finalStatus, initialStatus: initialStatus)
            self.setProgress(100)
        } catch {
            await self.persistStateIfChanged(bundleID: bundleID, status: finalStatus, initialStatus: initialStatus)
            throw error
        }
    }

    private func validateCertificate(_ certificate: ALTX509Certificate,
                                     portalCertificateSerials: Set<String>,
                                     signingCertificateSerial: String?) async -> CertificateStatus {
        if portalCheck(certificate, portalCertificateSerials: portalCertificateSerials) 
        {
            let isCrossSigned = (signingCertificateSerial != nil && !signingCertificateSerial!.isEmpty && certificate.serialNumber != signingCertificateSerial)
            debugLog("[VerifyCertificateOperation] validateCertificate: Found in portal (isCrossSigned: \(isCrossSigned)).")
            return .valid(isCrossSigned: isCrossSigned)
        }
        
        debugLog("[VerifyCertificateOperation] validateCertificate: Not in portal active list. Falling back to OCSP check...")
        return await ocspCheck(certificate)
    }

    private func portalCheck(_ certificate: ALTX509Certificate, portalCertificateSerials: Set<String>) -> Bool {
        return portalCertificateSerials.contains(certificate.serialNumber)
    }

    private func ocspCheck(_ certificate: ALTX509Certificate) async -> CertificateStatus {
        do {
            try await OCSPValidator.validate(certificate)
            debugLog("[VerifyCertificateOperation] ocspCheck: Certificate \(certificate.serialNumber) is valid (assuming cross-signed).")
            return .valid(isCrossSigned: true)
        } catch OCSPValidationError.expired {
            debugLog("[VerifyCertificateOperation] ocspCheck: Certificate \(certificate.serialNumber) is EXPIRED.")
            return .expired
        } catch OCSPValidationError.revoked {
            debugLog("[VerifyCertificateOperation] ocspCheck: Certificate \(certificate.serialNumber) is REVOKED.")
            return .revoked
        } catch {
            debugLog("[VerifyCertificateOperation] ocspCheck: OCSP validation error (\(error)). Assuming cross-signed.")
            return .valid(isCrossSigned: true)
        }
    }
    
    private func fetchInstalledAppInitialState(bundleID: String) async -> (name: String, serial: String?, status: CertificateStatus) {
         await DatabaseManager.shared.persistentContainer.performBackgroundTask { context in
             let predicate = NSPredicate(format: "%K == %@", #keyPath(InstalledApp.bundleIdentifier), bundleID)
             if let installedApp = InstalledApp.first(satisfying: predicate, in: context) {
                 // Fall back to the bundle ID when the stored name is empty so
                 // errors and logs name the app instead of showing ''.
                 let displayName = installedApp.name.isEmpty ? bundleID : installedApp.name
                 return (displayName, installedApp.certificateSerialNumber, installedApp.certificateStatus)
             }
             return (bundleID, nil, .valid(isCrossSigned: false))
         }
    }
    
    private func persistStateIfChanged(bundleID: String, status: CertificateStatus, initialStatus: CertificateStatus) async {
        guard status != initialStatus else { return }
        
        if let installedApp = self.context.installedApp {
            installedApp.certificateStatus = status
        }
        
        await DatabaseManager.shared.persistentContainer.performBackgroundTask { context in
            let predicate = NSPredicate(format: "%K == %@", #keyPath(InstalledApp.bundleIdentifier), bundleID)
            guard let installedApp = InstalledApp.first(satisfying: predicate, in: context) else {
                self.debugLog("[VerifyCertificateOperation] persistStateIfChanged: App with bundleID '\(bundleID)' not found in database.")
                return
            }
            
            if installedApp.certificateStatus != status {
                self.debugLog("[VerifyCertificateOperation] State changed in database context for \(installedApp.name). New Status: \(status)")
                installedApp.certificateStatus = status
                do {
                    try context.save()
                    self.debugLog("[VerifyCertificateOperation] Saved background context successfully.")
                } catch {
                    self.debugLog("[VerifyCertificateOperation] Failed to save background context: \(error)")
                }
            }
        }
    }
    
    private func processValidationResult(_ result: CertificateStatus, description: String, appName: String, team: ALTTeam) throws {
        // Check if there is a team ID mismatch with the active certificate
        var activeTeamID: String? = nil
        var isCustomCertActive = false
        
        if let activeCert = CertificateManager.shared.activeCertificate?.certificate,
           let data = activeCert.data {
                let details = parseCertificate(derData: data)
                let belongsToAuthenticatedTeam = details.subject.contains(team.identifier) || details.issuer.contains(team.identifier)
                if !belongsToAuthenticatedTeam {
                    isCustomCertActive = true
                    // Try to extract the team ID of the active cert from its Subject
                    // (It is friendly labeled as "Organizational Unit" in the parsed DN string)
                    if let ouPart = details.subject.components(separatedBy: ", ").first(where: { $0.hasPrefix("Organizational Unit=") }) {
                        activeTeamID = ouPart.replacingOccurrences(of: "Organizational Unit=", with: "")
                    }
                }
            }
        
        switch result {
        case .valid(let isCrossSigned):
            if isCrossSigned {
                debugLog("[VerifyCertificateOperation] \(description) is VALID (cross-signed)")
            } else {
                debugLog("[VerifyCertificateOperation] \(description) is VALID")
            }
        case .revoked:
            debugLog("[VerifyCertificateOperation] \(description) is REVOKED")
            if isCustomCertActive {
                throw OperationError.customCertificateRevoked(
                    appName: appName,
                    activeTeam: activeTeamID ?? "Unknown Custom Team"
                )
            }
            throw OperationError.certificateRevoked(appName: appName)
        case .expired:
            debugLog("[VerifyCertificateOperation] \(description) is EXPIRED")
            if isCustomCertActive {
                throw OperationError.customCertificateExpired(
                    appName: appName,
                    activeTeam: activeTeamID ?? "Unknown Custom Team"
                )
            }
            throw OperationError.certificateExpired(appName: appName)
        }
    }
}
