//
//  BackgroundRefreshAppsOperation.swift
//  AltStore
//
//  Created by Riley Testut on 7/6/20.
//  Copyright © 2020 Riley Testut. All rights reserved.
//

@preconcurrency import UIKit
import CoreData


private extension CFNotificationName {
    static let requestAppState = CFNotificationName("com.altstore.RequestAppState" as CFString)
    static let appIsRunning = CFNotificationName("com.altstore.AppState.Running" as CFString)
    
    static func requestAppState(for appID: String) -> CFNotificationName {
        let name = String(CFNotificationName.requestAppState.rawValue) + "." + appID
        return CFNotificationName(name as CFString)
    }
    
    static func appIsRunning(for appID: String) -> CFNotificationName {
        let name = String(CFNotificationName.appIsRunning.rawValue) + "." + appID
        return CFNotificationName(name as CFString)
    }
}

private let ReceivedApplicationState: @convention(c) (CFNotificationCenter?, UnsafeMutableRawPointer?, CFNotificationName?, UnsafeRawPointer?, CFDictionary?) -> Void = { (center, observer, name, object, userInfo) in
    guard let name = name, let observer = observer else { return }
    
    let operation = unsafeBitCast(observer, to: BackgroundRefreshAppsOperation.self)
    operation.receivedApplicationState(notification: name)
}

final class BackgroundRefreshAppsOperation: BaseStandaloneOperation<OperationContext, [String: Result<InstalledApp, Error>]>, @unchecked Sendable {
    let installedApps: [InstalledApp]
    
    var presentsFinishedNotification: Bool = true
    var ignoresServerNotFoundError: Bool = true
    
    // How this refresh was triggered, set by AppManager.backgroundRefresh.
    // Passed through to the pipeline, which records one RefreshAttempt
    // with it. This operation no longer records attempts itself.
    var refreshMethod: RefreshMethod?
    
    private let refreshIdentifier: String = UUID().uuidString
    private var runningApplications: Set<String> = []
    
    init(installedApps: [InstalledApp], context: OperationContext) throws {
        self.installedApps = installedApps
        try super.init(context: context)
    }
    
    override func execute(parentProgress: Progress?) async throws -> [String: Result<InstalledApp, Error>] {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[BackgroundRefreshAppsOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[BackgroundRefreshAppsOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        self.setProgress(10)
        
        let dbContext = self.context.dbBackgroundContext
        
        guard !self.installedApps.isEmpty else {
            let error = OperationError.noInstalledApps
            self.scheduleFinishedRefreshingNotification(for: .failure(error), delay: 0)
            throw error
        }

        if UserDefaults.standard.enableEMPforWireguard {
            try await startEMProxy()
        }
        
        defer {
            dbContext.perform {
                self.stopListeningForRunningApps()
            }
        }
        
        do {
            if #available(iOS 17, *) {
                // TODO: iOS 17 and above have a new JIT implementation that is completely broken in SideStore :(
            }

            await dbContext.perform {
                self.startListeningForRunningApps()
            }

            // Wait for 1 second (1 now, 1 later in FindServerOperation) to:
            // a) give us time to discover AltServers
            // b) give other processes a chance to respond to requestAppState notification
            try? await Task.sleep(nanoseconds: 1_000_000_000)

            let filteredApps = await dbContext.perform {
                return self.installedApps.filter { !self.runningApplications.contains($0.bundleIdentifier) }
            }

            if !self.runningApplications.isEmpty {
                self.verboseLog("[BackgroundRefreshAppsOperation] Skipping refreshing running apps: \(self.runningApplications)")
            }

            let results = try await self.refresh(filteredApps)
            self.scheduleFinishedRefreshingNotification(for: .success(results), delay: 0)
            return results
        } catch {
            self.scheduleFinishedRefreshingNotification(for: .failure(error), delay: 0)
            throw error
        }
    }

    private func refresh(_ apps: [InstalledApp]) async throws -> [String: Result<InstalledApp, Error>] {
        return try await withCheckedThrowingContinuation { continuation in
            let group = AppManager.shared.refresh(apps, presentingViewController: nil, method: self.refreshMethod)
            group.beginInstallationHandler = { [weak self] (installedApp) in
                guard let self = self else { return }
                guard installedApp.bundleIdentifier == StoreApp.altstoreAppID else { return }
                
                // 注意：这里已经在 backgroundContext.perform 块里
                // （InstallAppOperation 在自己的 context 队列上调
                // handler），读 expirationDate 只能直接读，见
                // scheduleFinishedRefreshingNotificationOnContextQueue。
                if let error = group.context.error {
                    self.scheduleFinishedRefreshingNotificationOnContextQueue(for: .failure(error))
                } else {
                    var results = group.results
                    results[installedApp.bundleIdentifier] = .success(installedApp)
                    self.scheduleFinishedRefreshingNotificationOnContextQueue(for: .success(results))
                }
            }
            group.completionHandler = { (results) in
                self.setProgress(100)
                continuation.resume(returning: results)
            }
        }
    }
    
    private func startListeningForRunningApps() {
        let notificationCenter = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        
        for installedApp in self.installedApps {
            let appIsRunningNotification = CFNotificationName.appIsRunning(for: installedApp.bundleIdentifier)
            CFNotificationCenterAddObserver(notificationCenter, observer, ReceivedApplicationState, appIsRunningNotification.rawValue, nil, .deliverImmediately)
            
            let requestAppStateNotification = CFNotificationName.requestAppState(for: installedApp.bundleIdentifier)
            CFNotificationCenterPostNotification(notificationCenter, requestAppStateNotification, nil, nil, true)
        }
    }
    
    private func stopListeningForRunningApps() {
        let notificationCenter = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        
        for installedApp in self.installedApps {
            let appIsRunningNotification = CFNotificationName.appIsRunning(for: installedApp.bundleIdentifier)
            CFNotificationCenterRemoveObserver(notificationCenter, observer, appIsRunningNotification, nil)
        }
    }
    
    fileprivate func receivedApplicationState(notification: CFNotificationName) {
        let baseName = String(CFNotificationName.appIsRunning.rawValue)
        
        let appID = String(notification.rawValue).replacingOccurrences(of: baseName + ".", with: "")
        self.runningApplications.insert(appID)
    }
    
    /// 本次续签按应用计数的结果摘要。只含纯值（个数 / 文本 / 日期），
    /// 这样延迟重排的闭包不用再碰托管对象。
    private struct RefreshNotificationSummary
    {
        var succeeded: Int = 0
        var failed: Int = 0
        var firstFailureReason: String?
        var earliestExpiration: Date?
        /// 整条管线级失败（还没到按应用计数那一步，如启动失败）。
        var pipelineError: Error?
    }

    /// 从管线结果算摘要。expirationDate 的读法由调用方定，
    /// 因为两处调用点的线程上下文不一样：
    ///
    /// - execute() 的完成 / 失败回调：不在托管对象的 context
    ///   队列上，用 performAndWait 读（与 CellularWorkflowCoordinator
    ///   pipelineDidFinish 同一写法）。
    /// - beginInstallationHandler：InstallAppOperation 在
    ///   backgroundContext.perform 里调它（InstallAppOperation.swift
    ///   约 :99 的 perform 块内），已经在该 context 队列上，直接读
    ///   才安全；这里再调 performAndWait 会死锁。
    private static func notificationSummary(for result: Result<[String: Result<InstalledApp, Error>], Error>, expirationDate: (InstalledApp) -> Date?) -> RefreshNotificationSummary
    {
        var summary = RefreshNotificationSummary()
        do
        {
            let results = try result.get()
            // 按 bundle ID 排序遍历，让“第一个失败原因”每次取到同一条。
            for (_, appResult) in results.sorted(by: { $0.key < $1.key })
            {
                switch appResult
                {
                case .success(let app):
                    summary.succeeded += 1
                    if let expiration = expirationDate(app),
                       summary.earliestExpiration == nil || expiration < summary.earliestExpiration!
                    {
                        summary.earliestExpiration = expiration
                    }
                case .failure(let error):
                    summary.failed += 1
                    if summary.firstFailureReason == nil
                    {
                        summary.firstFailureReason = error.localizedDescription
                    }
                }
            }
        }
        catch
        {
            summary.pipelineError = error
        }
        return summary
    }

    /// 在托管对象自己的 context 队列之外读 expirationDate。
    /// 用 performAndWait（与 CellularWorkflowCoordinator.pipelineDidFinish
    /// 同一写法）；没有 context 的游离对象直接读。
    private static func expirationDateOffContextQueue(_ app: InstalledApp) -> Date?
    {
        guard let context = app.managedObjectContext else { return app.expirationDate }
        var expiration: Date?
        context.performAndWait { expiration = app.expirationDate }
        return expiration
    }

    /// execute() 各调用点用的入口：完成 / 失败回调都不在托管对象的
    /// context 队列上，expirationDate 用 performAndWait 读。
    private func scheduleFinishedRefreshingNotification(for result: Result<[String: Result<InstalledApp, Error>], Error>, delay: TimeInterval = 5) {
        let summary = Self.notificationSummary(for: result, expirationDate: Self.expirationDateOffContextQueue)
        self.scheduleFinishedRefreshingNotification(summary: summary, delay: delay)
    }

    /// beginInstallationHandler 专用入口：调用时已在 backgroundContext
    /// 的 perform 块里（InstallAppOperation 在自己的 context 队列上调
    /// handler），expirationDate 只能直接读；这里调 performAndWait
    /// 会死锁。摘要在闭包外算一次，重排闭包只用纯值摘要。
    private func scheduleFinishedRefreshingNotificationOnContextQueue(for result: Result<[String: Result<InstalledApp, Error>], Error>, delay: TimeInterval = 5) {
        let summary = Self.notificationSummary(for: result, expirationDate: { $0.expirationDate })
        self.scheduleFinishedRefreshingNotification(summary: summary, delay: delay)
    }

    private func scheduleFinishedRefreshingNotification(summary: RefreshNotificationSummary, delay: TimeInterval = 5) {
        func scheduleFinishedRefreshingNotification() {
            #if !os(tvOS)
            self.cancelFinishedRefreshingNotification()

            let content = UNMutableNotificationContent()

            // 通知内容（蜂窝通知同款口径：计数 + 最早的新到期日，
            // 部分成功不再整批算失败）：
            // - 全部成功 → 「续签完成 / 成功 X 个，下次到期 M月d日」
            // - 部分成功 → 「续签未全部完成 / 成功 X 个，失败 Y 个：
            //   <第一个失败原因>，下次到期 M月d日」（没有成功应用
            //   时不写下次到期）
            // - 管线级失败 → 沿用旧的「Failed to Refresh Apps」+
            //   错误文本；noConnection / noVPN / noInstalledApps
            //   这三种“不是真失败”的错误照旧静默不发。
            // - 结果为空（例如待刷新的应用都在运行被跳过）→ 不发。
            var shouldPresentAlert = false
            var pipelineFailed = false

            if let pipelineError = summary.pipelineError
            {
                pipelineFailed = true

                var isSilentPipelineError = false
                if let opError = pipelineError as? OperationError
                {
                    switch opError
                    {
                    case .noConnection, .noVPN, .noInstalledApps:
                        isSilentPipelineError = true
                    default:
                        break
                    }
                }

                if isSilentPipelineError
                {
                    shouldPresentAlert = false
                }
                else
                {
                    self.debugLog("Failed to refresh apps in background: \(pipelineError)")
                    content.title = NSLocalizedString("Failed to Refresh Apps", comment: "")
                    content.body = pipelineError.localizedDescription
                    shouldPresentAlert = true
                }
            }
            else if summary.succeeded == 0 && summary.failed == 0
            {
                shouldPresentAlert = false
            }
            else if summary.failed == 0
            {
                content.title = "续签完成"
                var body = "成功 \(summary.succeeded) 个"
                if let earliestExpiration = summary.earliestExpiration
                {
                    body += "，下次到期 \(RenewalNotificationPolicy.expirationDateText(earliestExpiration))"
                }
                content.body = body
                shouldPresentAlert = true
            }
            else
            {
                content.title = "续签未全部完成"
                var body = "成功 \(summary.succeeded) 个，失败 \(summary.failed) 个"
                if let reason = summary.firstFailureReason
                {
                    body += "：\(RenewalNotificationPolicy.truncatedReason(reason))"
                }
                if let earliestExpiration = summary.earliestExpiration
                {
                    body += "，下次到期 \(RenewalNotificationPolicy.expirationDateText(earliestExpiration))"
                }
                content.body = body
                shouldPresentAlert = true
            }

            // 续签通知总开关与方式（设置 → 续签通知）：开关关 → 不发；
            // “仅失败时通知” → 全部成功不发，有失败（或管线级失败）
            // 才发。每次重排都重读一次设置，开关在等待期间改了也能生效。
            if shouldPresentAlert,
               !RenewalNotificationPolicy.shouldPost(succeeded: summary.succeeded, failed: summary.failed, pipelineFailed: pipelineFailed)
            {
                shouldPresentAlert = false
            }

            if shouldPresentAlert {
                // Using nil if delay == 0 fixes race condition where multiple notifications can appear (or none).
                let trigger = delay == 0 ? nil : UNTimeIntervalNotificationTrigger(timeInterval: delay + 1, repeats: false)

                let request = UNNotificationRequest(identifier: self.refreshIdentifier, content: content, trigger: trigger)
                UNUserNotificationCenter.current().add(request)

                if delay > 0 {
                    Task {
                        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        let requests = await UNUserNotificationCenter.current().pendingNotificationRequests()
                        // If app is still running at this point, we schedule another notification with same identifier.
                        // This prevents the currently scheduled notification from displaying, and starts another countdown timer.
                        // First though, make sure there _is_ still a pending request, otherwise it's been cancelled
                        // and we should stop polling.
                        guard requests.contains(where: { $0.identifier == self.refreshIdentifier }) else { return }

                        scheduleFinishedRefreshingNotification()
                    }
                }
            }
            #else
            NotificationCenter.default.post(name: NSNotification.Name("TVTopShelfItemsDidChangeNotification"), object: nil)
            #endif
        }

        if self.presentsFinishedNotification {
            scheduleFinishedRefreshingNotification()
        }

        // Refresh history is no longer recorded here. The pipeline
        // (PipelineRunner.perform on success, AppManager.refresh on
        // failure) writes one RefreshAttempt with the trigger method
        // for every refresh run; recording here too would write the
        // same refresh twice.
    }
    
    private func cancelFinishedRefreshingNotification() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [self.refreshIdentifier])
    }
}
