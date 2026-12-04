//
//  CellularRefreshManager.swift
//  SideStore
//
//  Created by Magesh K on 4/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import UIKit
import Darwin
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

    /// Set when a turn-on failed because the app was backgrounded (open
    /// returned false). The next activation retries the restore once, so
    /// data is not left off forever after a refresh that completed while
    /// the Shortcuts app was in the foreground.
    private var cachedForegroundRestorePending = false
    private var foregroundRestorePending: Bool {
        get { lock.withLock { cachedForegroundRestorePending } }
        set { lock.withLock { cachedForegroundRestorePending = newValue } }
    }

    /// One-shot foreground retry: a turn-on that fails while backgrounded
    /// cannot be retried immediately (open keeps failing), so remember to
    /// retry once when the app becomes active again. The observer is
    /// installed once for the singleton's lifetime and no-ops unless a
    /// restore is pending, so there is nothing to tear down.
    private func scheduleForegroundRestore() {
        foregroundRestorePending = true
        debugLog("[CellularRefreshManager] Turn-on failed while backgrounded; will retry once when the app becomes active.")
    }

    private func handleDidBecomeActive() {
        guard foregroundRestorePending else { return }
        foregroundRestorePending = false
        debugLog("[CellularRefreshManager] App became active; retrying the pending cellular-data restore.")
        Task { _ = await self.turnOnDataIfNeeded(includePersisted: true) }
    }

    /// Best-effort recovery: if a previous run died with cellular data off,
    /// turn it back on once. Safe to call at launch or before Begin; no-ops
    /// when nothing was left off.
    @discardableResult
    public func restoreDataIfLeftOff() async -> Bool {
        guard persistedDataTurnedOff else { return false }
        debugLog("[CellularRefreshManager] Previous run left cellular data off; restoring once.")
        return await turnOnDataIfNeeded(includePersisted: true)
    }

    /// Loopback-only readiness probe (no network check): is the minimuxer
    /// endpoint reachable over the loopback right now? Used to fail fast
    /// before installing profiles when Loon / the loopback has dropped.
    /// Default wait is 10s: the first loopback response can be slow
    /// under cellular, and a 2s window failed honest loopbacks.
    public func isLoopbackReady(timeout: TimeInterval = 10.0) async -> Bool {
        return await waitForMinimuxerReady(timeout: timeout)
    }

    private init() {
        // Retry a failed turn-on once when the app returns to the
        // foreground. (open fails while backgrounded, so a post-install
        // turn-on that runs while Shortcuts is in front would otherwise
        // leave data off with no retry.) The handler no-ops unless a
        // restore was scheduled, so the observer can stay installed.
        // (The token is intentionally discarded: the singleton lives for
        // the app's lifetime and the handler no-ops unless a restore is
        // pending, so there is nothing to tear down.)
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleDidBecomeActive()
        }
    }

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
        // A running cellular workflow session means the shortcut already
        // decided this is a cellular run (it branches on the Wi-Fi name,
        // which is stable under a VPN). Trust that decision over
        // NWPathMonitor, whose isWifiSatisfied flips when a VPN tunnel
        // takes over the network path. CellularWorkflowCoordinator is
        // iOS 17+ only, so the session check needs the availability guard
        // (on older iOS no session can exist).
        if #available(iOS 17.0, tvOS 17.0, *), CellularWorkflowCoordinator.shared.hasActiveSession { return true }
        return !isWifiActuallyConnected
    }

    /// Wi-Fi is genuinely connected only when BOTH the network path reports
    /// Wi-Fi AND the Wi-Fi interface (en0) holds a real IPv4 address.
    /// NWPathMonitor alone can report Wi-Fi as satisfied while the phone
    /// is on cellular (the VPN takes over the path), so the interface
    /// address is the second opinion that rules out that false positive.
    /// This is what the in-app manual refresh (no workflow session) relies on.
    private var isWifiActuallyConnected: Bool {
        guard minimuxer.network.isWifiSatisfied else { return false }
        return wifiInterfaceHasIPv4Address()
    }

    /// Whether en0 (Wi-Fi) currently holds a usable, non-link-local IPv4
    /// address. Public BSD API (getifaddrs); no entitlement, no private API.
    /// A link-local (169.254.x.x) or 0.0.0.0 address means no DHCP lease
    /// yet, so Wi-Fi is not actually usable.
    private func wifiInterfaceHasIPv4Address() -> Bool {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return false }
        defer { freeifaddrs(ifaddr) }

        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            guard String(cString: ptr.pointee.ifa_name) == "en0" else { continue }
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING) else { continue }
            guard (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = ptr.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: hostname)
            if ip.hasPrefix("169.254.") || ip == "0.0.0.0" { continue }
            return true
        }
        return false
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
        // Log-only diagnostic for the data-toggle question (F8): whether
        // a utun interface is still present when the loopback never came
        // back. This only logs; it never changes toggle behaviour.
        debugLog("[CellularRefreshManager] Timed out waiting for minimuxer to become ready (utun present: \(minimuxer.network.isUTunAvailable)).")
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

        // If Wi-Fi is genuinely active, skip running cellular toggle shortcuts.
        // A running workflow session means the shortcut already decided this
        // is a cellular run, so the Wi-Fi check is skipped; otherwise Wi-Fi
        // is only trusted when the path reports Wi-Fi AND en0 holds a real
        // IPv4 address (isWifiActuallyConnected), because NWPathMonitor alone
        // flips under a VPN tunnel. CellularWorkflowCoordinator is iOS 17+
        // only, so the session check needs the availability guard (on older
        // iOS no session can exist).
        let hasActiveSession: Bool
        if #available(iOS 17.0, tvOS 17.0, *) {
            hasActiveSession = CellularWorkflowCoordinator.shared.hasActiveSession
        } else {
            hasActiveSession = false
        }
        if !hasActiveSession {
            guard !isWifiActuallyConnected else {
                debugLog("[CellularRefreshManager] Wi-Fi is active, skipping turnOff shortcut.")
                return false
            }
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
                // The data toggle can drop the loopback (a VPN-type
                // loopback whose tunnel follows the underlying network):
                // wait longer than before for the endpoint to come back,
                // and do NOT report success if it never does — the
                // caller then fails fast with a clear error instead of
                // installing over a dead loopback. (The data-off flags
                // above stay set, so the caller's cleanup still restores
                // data.)
                guard await waitForMinimuxerReady(timeout: 10.0) else {
                    debugLog("[CellularRefreshManager] Loopback did not become ready within 10s after turning cellular data off; reporting failure so the caller aborts instead of installing.")
                    return false
                }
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
            // See the workflow-confirmed branch above: do not report
            // success if the loopback never came back after the toggle.
            guard await waitForMinimuxerReady(timeout: 10.0) else {
                debugLog("[CellularRefreshManager] Loopback did not become ready within 10s after turning cellular data off; reporting failure so the caller aborts instead of installing.")
                return false
            }
        }
        return success
    }

    @discardableResult
    public func turnOnDataIfNeeded(addOnDelay: TimeInterval = 0, includePersisted: Bool = false) async -> Bool {
        // Per-operation cleanup (default): only restore when THIS run
        // turned data off. A previous run's leftover (persisted flag) must
        // not make a new refresh turn data ON before its own batch install
        // — that races with the batch's turn-off and can leave data on (or
        // toggling) during the profile install, breaking the loopback
        // (InvalidVPN early eof). Leftover recovery is
        // restoreDataIfLeftOff()'s job (boot + the foreground retry),
        // which passes includePersisted: true.
        let needsRestore = didTurnOffData || (includePersisted && persistedDataTurnedOff)
        guard needsRestore else { return false }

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
        } else {
            // The open failed, almost always because the app is
            // backgrounded (Shortcuts is in front after TurnOffData). Do
            // not leave data off silently: retry once when the app becomes
            // active again. The persisted flag stays set until the retry
            // succeeds, so a later boot can also recover it.
            scheduleForegroundRestore()
        }
        let effectiveBaseDelay = turnOnDataBaseDelayOverride ?? AppConstants.Shortcuts.defaultTurnOnDataBaseDelay
        await sleep(baseDelay: effectiveBaseDelay, addOnDelay: addOnDelay)
        return success
    }
}
