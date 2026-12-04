//
//  AppBootManager.swift
//  SideStore
//
//  Created by Magesh K on 9/7/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import UIKit
import Minimuxer

public final class AppBootManager: NSObject {
    public static let shared = AppBootManager()
    
    private let lock = NSLock()
    
    /// True once the boot sequence has settled — minimuxer start
    /// attempted, JIT check done — whether it succeeded or failed.
    /// "Settled" means boot was attempted, not that the minimuxer is
    /// perfect; callers still check readiness afterwards. Cleared when
    /// a new boot sequence starts so a waiter never reads a stale
    /// "completed" from a previous boot.
    private var cachedBootCompleted = false
    private var bootCompleted: Bool {
        get { lock.withLock { cachedBootCompleted } }
        set { lock.withLock { cachedBootCompleted = newValue } }
    }
    
    /// Objective-C-visible read of the boot-settled flag, so the
    /// LiveContainer guest host can poll it (e.g. via the generated
    /// Swift header or `NSClassFromString(@"AppBootManager")` +
    /// `AppBootManager.isBootCompleted`). Swift callers use this same
    /// static property: `AppBootManager.isBootCompleted`.
    @objc public static var isBootCompleted: Bool {
        shared.bootCompleted
    }
    
    /// Waits until the boot sequence has settled (see
    /// `isBootCompleted`), up to `timeout` seconds. Returns true if
    /// boot settled in time, false on timeout. Safe to call before
    /// boot finishes, after it finishes, and concurrently from any
    /// task: the flag is lock-guarded and this only polls it, so a
    /// timeout can never leak a continuation or hang the caller. A
    /// false result means "unknown, not failed" — callers should
    /// proceed and let the downstream readiness checks fail fast with
    /// a real error if the minimuxer really is not ready.
    public nonisolated func waitUntilReady(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(max(0, timeout))
        while !AppBootManager.isBootCompleted {
            if Task.isCancelled { return false }
            if Date() >= deadline {
                debugLog("[AppBootManager] waitUntilReady timed out after \(timeout)s; boot has not settled yet.")
                return false
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return true
    }
    
    private var cachedNeedsPairingPrompt = false
    public var needsPairingPrompt: Bool {
        get { lock.withLock { cachedNeedsPairingPrompt } }
        set { lock.withLock { cachedNeedsPairingPrompt = newValue } }
    }
    
    private var cachedNeedsSideJITPrompt = false
    public var needsSideJITPrompt: Bool {
        get { lock.withLock { cachedNeedsSideJITPrompt } }
        set { lock.withLock { cachedNeedsSideJITPrompt = newValue } }
    }
    
    private override init() {
        super.init()
    }
    

    public nonisolated func startMinimuxer(pairingFile: String) async throws {
        debugLog("[AppBootManager] startMinimuxer() entered")
        defer { debugLog("[AppBootManager] startMinimuxer() exited") }
        
        if UserDefaults.standard.enableEMPforWireguard {
            debugLog("[AppBootManager] Starting EMProxy before minimuxer...")
            try await startEMProxy()
        }

        let preferred = PairingFileManager.shared.preferredProtocol
        try await minimuxerStart(pairingFile, preferred: preferred)
        
        // Validate the pairing by trying to fetch the UDID
        do {
            debugLog("[AppBootManager] startMinimuxer(): Minimuxer fetchUDID() based connection starting...")
            let deviceUDID = try await fetchUDID(forceLive: true)
            debugLog("[AppBootManager] startMinimuxer(): Minimuxer fetchUDID() based connection test SUCCEEDED. UDID: \(deviceUDID)")
            self.needsPairingPrompt = false
        } catch {
            if case MinimuxerError.invalidPairing = error {
                debugLog("[AppBootManager] startMinimuxer(): Minimuxer fetchUDID() based connection test FAILED. \(error)")
                self.needsPairingPrompt = true
                throw error
            } else {
                debugLog("[AppBootManager] startMinimuxer(): Minimuxer fetchUDID() based connection test FAILED but PAIRING FILE IS VALID. \(error)")
            }
        }
    }
    
    @MainActor
    public func promptForPairing(on vc: UIViewController) async {
        var isRetry = false
        while true {
            guard let selectedURL = await withCheckedContinuation({ (continuation: CheckedContinuation<URL?, Never>) in
                PairingViewController.shared.presentPairingFileAlert(on: vc, isRetry: isRetry) { selectedURL in
                    debugLog("[AppBootManager] promptForPairing: alert completed with selectedURL: \(selectedURL?.path ?? "nil")")
                    continuation.resume(returning: selectedURL)
                }
            }) else {
                debugLog("[AppBootManager] promptForPairing: user skipped or cancelled pairing prompt")
                break
            }
            
            debugLog("[AppBootManager] promptForPairing: fetching pairing file at selectedURL: \(selectedURL.path)")
            guard let pairingString = PairingFileManager.shared.fetchPairingFile() else {
                debugLog("[AppBootManager] promptForPairing: failed to read saved pairing file from disk")
                isRetry = true
                continue
            }
            
            do {
                try await self.startMinimuxer(pairingFile: pairingString)
                self.needsPairingPrompt = false
                break
            } catch {
                debugLog("[AppBootManager] startMinimuxer failed with pairing file: \(error)")
                let didSwitch = await PairingViewController.shared.handlePotentialProtocolMismatch(
                    on: vc,
                    pairingContent: pairingString
                )
                if didSwitch {
                    do {
                        try await self.startMinimuxer(pairingFile: pairingString)
                        self.needsPairingPrompt = false
                        break
                    } catch {
                        debugLog("[AppBootManager] startMinimuxer retry after protocol switch failed: \(error)")
                    }
                }
                isRetry = true
            }
        }
    }
    
    public nonisolated func performBootSequence() async {
        debugLog("[AppBootManager] performBootSequence() entered")
        // A new boot sequence is starting: clear the settled flag so a
        // waiter never reads a stale "completed" from a previous boot.
        self.bootCompleted = false
        defer {
            // Boot attempted and settled (success or failure — the
            // minimuxer errors are caught inside, so this always runs).
            self.bootCompleted = true
            debugLog("[AppBootManager] performBootSequence() exited")
        }

        // If a previous run died with cellular data off, restore it once.
        // Fire-and-forget: must not block boot, and no-ops when nothing
        // was left off.
        Task { await CellularRefreshManager.shared.restoreDataIfLeftOff() }
        
        async let jitCheck: Void = {
            debugLog("[AppBootManager] performBootSequence(): JIT check starting")
            defer { debugLog("[AppBootManager] performBootSequence(): JIT check completed") }
            if #available(iOS 17, *), !UserDefaults.standard.isSideJITServerEnabled {
                do {
                    try await SideJITManager.shared.isSideJITServerDetected()
                    self.needsSideJITPrompt = true
                } catch {
                    debugLog("[AppBootManager] Cannot find sideJITServer")
                }
            }
            
            if #available(iOS 17, *), UserDefaults.standard.isSideJITServerEnabled {
                await SideJITManager.shared.askForNetwork()
                debugLog("[AppBootManager] SideJITServer Enabled")
            }
        }()
        
        async let minimuxerCheck: Void = {
            debugLog("[AppBootManager] performBootSequence(): Minimuxer check starting")
            defer { debugLog("[AppBootManager] performBootSequence(): Minimuxer check completed") }
            guard let pf = PairingFileManager.shared.fetchPairingFile() else {
                #if !targetEnvironment(simulator)
                self.needsPairingPrompt = true
                #endif
                return
            }

            do {
                try await self.startMinimuxer(pairingFile: pf)
            } catch {
                debugLog("[AppBootManager] Failed to start minimuxer: \(error)")
            }
        }()
        
        _ = await (jitCheck, minimuxerCheck)
    }
}
