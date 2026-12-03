//
//  CellularRefreshManager.swift
//  SideStore
//
//  Created by Magesh K on 4/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import UIKit
import Minimuxer

public final class CellularRefreshManager: @unchecked Sendable {
    public static let shared = CellularRefreshManager()

    private let lock = NSLock()
    private var cachedDidTurnOffData = false
    private var didTurnOffData: Bool {
        get { lock.withLock { cachedDidTurnOffData } }
        set { lock.withLock { cachedDidTurnOffData = newValue } }
    }

    /// Persisted mirror of didTurnOffData (UserDefaults, survives restarts).
    /// Set whenever data is turned off for a cellular refresh, cleared only
    /// when it is restored. If a run dies with data off, the in-memory flag
    /// is lost but this one remains, so the next launch / next Begin can
    /// recover instead of leaving data off forever.
    private var persistedDataTurnedOff: Bool {
        get { UserDefaults.standard.cellularRefreshDataTurnedOff }
        set { UserDefaults.standard.cellularRefreshDataTurnedOff = newValue }
    }

    /// Best-effort recovery: if a previous run died with cellular data off,
    /// turn it back on once. Safe to call at launch or before Begin; no-ops
    /// when nothing was left off.
    @discardableResult
    public func restoreDataIfLeftOff() async -> Bool {
        guard persistedDataTurnedOff else { return false }
        debugLog("[CellularRefreshManager] Previous run left cellular data off; restoring once.")
        return await turnOnDataIfNeeded()
    }

    /// Loopback-only readiness probe (no network check): is the minimuxer
    /// endpoint reachable over the loopback right now? Used to fail fast
    /// before installing profiles when Loon / the loopback has dropped.
    public func isLoopbackReady(timeout: TimeInterval = 2.0) async -> Bool {
        return await waitForMinimuxerReady(timeout: timeout)
    }

    private init() {}

    public var isSupported: Bool {
        #if os(tvOS)
        return false
        #else
        return true
        #endif
    }

    public var isEnabled: Bool {
        return UserDefaults.standard.isCellularRefreshEnabled
    }

    public var isCellularMode: Bool {
        guard isSupported && isEnabled else { return false }
        return !minimuxer.network.isWifiSatisfied
    }

    public func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.isCellularRefreshEnabled = enabled
    }

    public var isSilent: Bool {
        return UserDefaults.standard.isCellularRefreshSilent
    }

    public func setSilent(_ silent: Bool) {
        UserDefaults.standard.isCellularRefreshSilent = silent
    }

    public static func sanitizeShortcutName(_ name: String, fallback: String = "") -> String {
        var sanitized = name.components(separatedBy: .controlCharacters).joined()
        sanitized = sanitized.replacingOccurrences(of: "\n", with: "")
        sanitized = sanitized.replacingOccurrences(of: "\r", with: "")
        sanitized = sanitized.replacingOccurrences(of: "/", with: "")
        sanitized = sanitized.replacingOccurrences(of: ":", with: "")
        sanitized = sanitized.trimmingCharacters(in: .whitespacesAndNewlines)
        if sanitized.count > 100 {
            sanitized = String(sanitized.prefix(100)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return sanitized.isEmpty ? fallback : sanitized
    }

    public var turnOffDataShortcutName: String {
        let raw = UserDefaults.standard.turnOffDataShortcutName
        return Self.sanitizeShortcutName(raw, fallback: AppConstants.Shortcuts.defaultTurnOffDataShortcutName)
    }

    public var turnOnDataShortcutName: String {
        let raw = UserDefaults.standard.turnOnDataShortcutName
        return Self.sanitizeShortcutName(raw, fallback: AppConstants.Shortcuts.defaultTurnOnDataShortcutName)
    }

    public func setTurnOffDataShortcutName(_ name: String) {
        let sanitized = Self.sanitizeShortcutName(name, fallback: AppConstants.Shortcuts.defaultTurnOffDataShortcutName)
        UserDefaults.standard.turnOffDataShortcutName = sanitized
    }

    public func setTurnOnDataShortcutName(_ name: String) {
        let sanitized = Self.sanitizeShortcutName(name, fallback: AppConstants.Shortcuts.defaultTurnOnDataShortcutName)
        UserDefaults.standard.turnOnDataShortcutName = sanitized
    }

    public func shortcutURL(for name: String, fallback: String) -> URL {
        let sanitized = Self.sanitizeShortcutName(name, fallback: fallback)
        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = "run-shortcut"
        components.queryItems = [URLQueryItem(name: "name", value: sanitized)]
        return components.url ?? URL(string: "shortcuts://run-shortcut?name=\(fallback)")!
    }

    @MainActor
    private func openShortcut(url: URL) async -> Bool {
        debugLog("[CellularRefreshManager] Opening shortcut URL: \(url.absoluteString)")
        let success = await UIApplication.shared.open(url)
        debugLog("[CellularRefreshManager] Shortcut URL open completed with success: \(success)")
        return success
    }

    @discardableResult
    private func turnOffData() async -> Bool {
        let name = turnOffDataShortcutName
        let url = shortcutURL(for: name, fallback: AppConstants.Shortcuts.defaultTurnOffDataShortcutName)
        debugLog("[CellularRefreshManager] Executing TurnOffData shortcut '\(name)' (URL: \(url.absoluteString))...")
        let success = await openShortcut(url: url)
        debugLog("[CellularRefreshManager] TurnOffData shortcut finished execution.")
        return success
    }

    @discardableResult
    private func turnOnData() async -> Bool {
        let name = turnOnDataShortcutName
        let url = shortcutURL(for: name, fallback: AppConstants.Shortcuts.defaultTurnOnDataShortcutName)
        debugLog("[CellularRefreshManager] Executing turnOnData shortcut '\(name)' (URL: \(url.absoluteString))...")
        let success = await openShortcut(url: url)
        debugLog("[CellularRefreshManager] turnOnData shortcut finished execution.")
        return success
    }

    public var turnOffDataBaseDelayOverride: TimeInterval? {
        guard let value = UserDefaults.standard.object(forKey: "turnOffDataBaseDelayOverride") as? Double else {
            return nil
        }
        return max(0, value)
    }

    public var turnOnDataBaseDelayOverride: TimeInterval? {
        guard let value = UserDefaults.standard.object(forKey: "turnOnDataBaseDelayOverride") as? Double else {
            return nil
        }
        return max(0, value)
    }

    public func setTurnOffDataBaseDelayOverride(_ delay: TimeInterval?) {
        if let delay = delay {
            UserDefaults.standard.set(max(0, delay), forKey: "turnOffDataBaseDelayOverride")
        } else {
            UserDefaults.standard.removeObject(forKey: "turnOffDataBaseDelayOverride")
        }
    }

    public func setTurnOnDataBaseDelayOverride(_ delay: TimeInterval?) {
        if let delay = delay {
            UserDefaults.standard.set(max(0, delay), forKey: "turnOnDataBaseDelayOverride")
        } else {
            UserDefaults.standard.removeObject(forKey: "turnOnDataBaseDelayOverride")
        }
    }

    public func resetToDefaults() {
        setTurnOffDataShortcutName(AppConstants.Shortcuts.defaultTurnOffDataShortcutName)
        setTurnOnDataShortcutName(AppConstants.Shortcuts.defaultTurnOnDataShortcutName)
        setTurnOffDataBaseDelayOverride(nil)
        setTurnOnDataBaseDelayOverride(nil)
    }

    private func sleep(baseDelay: TimeInterval, addOnDelay: TimeInterval = 0) async {
        let totalDelay = baseDelay + addOnDelay
        guard totalDelay > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(totalDelay * 1_000_000_000))
    }

    private func waitForMinimuxerReady(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        debugLog("[CellularRefreshManager] Waiting for minimuxer endpoint to become ready (timeout: \(timeout)s)...")
        while Date() < deadline {
            await minimuxer.network.refreshEndpoint()
            if case .success(true) = await minimuxer.core.isReady(withNetworkCheck: false) {
                debugLog("[CellularRefreshManager] Minimuxer is ready.")
                return true
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        debugLog("[CellularRefreshManager] Timed out waiting for minimuxer to become ready.")
        return false
    }

    // public apis
    @discardableResult
    public func turnOffDataIfNeeded(addOnDelay: TimeInterval = 0) async -> Bool {
        guard isSupported && isEnabled else { return false }
        guard !didTurnOffData else { return false }

        // Silent mode: never open the Shortcuts app to toggle data.
        // The refresh runs directly over the loopback/VPN with data left on.
        guard !isSilent else {
            debugLog("[CellularRefreshManager] Silent cellular mode, skipping turnOff shortcut.")
            return false
        }

        // If Wi-Fi is active, skip running cellular toggle shortcuts
        guard !minimuxer.network.isWifiSatisfied else {
            debugLog("[CellularRefreshManager] Wi-Fi is active, skipping turnOff shortcut.")
            return false
        }

        // 工作流模式（阶段 2）：有进行中的工作流会话时，不打开链接喊
        // 快捷指令，改为向协调员登记期望（关）并挂起，等工头用「下一步」
        // 确认。等不到确认就回退到下面原有的打开链接办法，绝不无限等；
        // 没有会话时行为与旧版完全一致。
        if #available(iOS 17.0, tvOS 17.0, *), CellularWorkflowCoordinator.shared.hasActiveSession
        {
            let outcome = await CellularWorkflowCoordinator.shared.requestToggleAndWait(desired: false)
            switch outcome
            {
            case .confirmed:
                didTurnOffData = true
                persistedDataTurnedOff = true
                let effectiveBaseDelay = turnOffDataBaseDelayOverride ?? AppConstants.Shortcuts.defaultTurnOffDataBaseDelay
                await sleep(baseDelay: effectiveBaseDelay, addOnDelay: addOnDelay)
                _ = await waitForMinimuxerReady(timeout: 2.0)
                return true

            case .cancelled:
                // 任务被取消：不假装关成功，直接返回。管线自身的取消
                // 检查会把流程带回 PipelineRunner 的收尾路径，
                // 那里还会再调一次 turnOnDataIfNeeded 恢复数据。
                debugLog("[CellularRefreshManager] Workflow turn-off wait cancelled, returning without toggling.")
                return false

            case .timedOut:
                // 工作流模式下确认超时，不再回退到打开链接：锁屏/后台运
                // 行打不开 Shortcuts，注定失败，还会把真正的超时原因
                // 藏起来。直接返回失败，让调用方看到明确的错误。
                debugLog("[CellularRefreshManager] ERROR: Workflow turn-off confirmation timed out after 180s; NOT falling back to shortcut URL while a workflow session is active (locked/background run cannot open it). Returning failure.")
                return false

            case .noSession:
                break
            }
        }

        let success = await turnOffData()
        if success {
            didTurnOffData = true
            persistedDataTurnedOff = true
            let effectiveBaseDelay = turnOffDataBaseDelayOverride ?? AppConstants.Shortcuts.defaultTurnOffDataBaseDelay
            await sleep(baseDelay: effectiveBaseDelay, addOnDelay: addOnDelay)
            _ = await waitForMinimuxerReady(timeout: 2.0)
        }
        return success
    }

    @discardableResult
    public func turnOnDataIfNeeded(addOnDelay: TimeInterval = 0) async -> Bool {
        // Restore when either this run turned data off (in-memory flag) or a
        // previous run died with data off (persisted flag). The in-memory
        // flag alone is lost on restart, so without the persisted one a
        // later restore would return false here and data would stay off.
        guard didTurnOffData || persistedDataTurnedOff else { return false }

        // Silent mode never turns data off, so there is normally nothing to
        // restore — except when a previous non-silent run died with data off
        // (persisted flag set). In that case restore anyway.
        if isSilent && !persistedDataTurnedOff {
            debugLog("[CellularRefreshManager] Silent cellular mode, skipping turnOn shortcut.")
            return false
        }

        // 工作流模式（阶段 2）：同 turnOffDataIfNeeded，登记期望（开）
        // 并挂起等工头确认。但正在取消收尾时不挂起——直接落到下面
        // 打开链接的老办法，尽快把数据恢复，兜底优先。
        if #available(iOS 17.0, tvOS 17.0, *), CellularWorkflowCoordinator.shared.hasActiveSession, !Task.isCancelled
        {
            let outcome = await CellularWorkflowCoordinator.shared.requestToggleAndWait(desired: true)
            switch outcome
            {
            case .confirmed:
                didTurnOffData = false
                persistedDataTurnedOff = false
                let effectiveBaseDelay = turnOnDataBaseDelayOverride ?? AppConstants.Shortcuts.defaultTurnOnDataBaseDelay
                await sleep(baseDelay: effectiveBaseDelay, addOnDelay: addOnDelay)
                return true

            case .timedOut:
                // 工作流模式下确认超时，不再回退到打开链接：锁屏/后台运
                // 行打不开 Shortcuts，注定失败，还会把真正的超时原因
                // 藏起来。直接返回失败，让调用方看到明确的错误。
                debugLog("[CellularRefreshManager] ERROR: Workflow turn-on confirmation timed out after 180s; NOT falling back to shortcut URL while a workflow session is active (locked/background run cannot open it). Returning failure.")
                return false

            case .cancelled, .noSession:
                break
            }
        }

        let success = await turnOnData()
        if success {
            didTurnOffData = false
            persistedDataTurnedOff = false
        }
        let effectiveBaseDelay = turnOnDataBaseDelayOverride ?? AppConstants.Shortcuts.defaultTurnOnDataBaseDelay
        await sleep(baseDelay: effectiveBaseDelay, addOnDelay: addOnDelay)
        return success
    }
}
