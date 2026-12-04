//
//  RefreshAllAppsIntent.swift
//  AltStore
//
//  Created by Riley Testut on 8/18/23.
//  Copyright © 2023 Riley Testut. All rights reserved.
//

import AppIntents
import Minimuxer

// Shouldn't conform types we don't own to protocols we don't own, so make custom
// NSError subclass that conforms to CustomLocalizedStringResourceConvertible instead.
//
// Would prefer to just conform ALTLocalizedError to CustomLocalizedStringResourceConvertible,
// but that can't be done without raising minimum version for ALTLocalizedError to iOS 16 :/
@available(iOS 16, tvOS 16, *)
class IntentError: NSError, CustomLocalizedStringResourceConvertible, @unchecked Sendable
{
    var localizedStringResource: LocalizedStringResource {
        return "\(self.localizedDescription)"
    }
    
    init(_ error: some Error)
    {
        let serializedError = (error as NSError).sanitizedForSerialization()
        super.init(domain: serializedError.domain, code: serializedError.code, userInfo: serializedError.userInfo)
    }
    
    required init?(coder: NSCoder)
    {
        super.init(coder: coder)
    }
}

@available(iOS 17.0, tvOS 17.0, *)
struct InstallIPAIntent: AppIntent, ProgressReportingIntent
{
    static var title: LocalizedStringResource = LocalizedStringResource("Install IPA", table: "AppIntents")
    static var description = IntentDescription(LocalizedStringResource("Install an IPA file with SideStore.", table: "AppIntents"))
    static var openAppWhenRun = false

    @Parameter(title: LocalizedStringResource("IPA File", table: "AppIntents"))
    var ipaFile: IntentFile

    static var parameterSummary: some ParameterSummary {
        Summary("Install ${ipaFile}")
    }

    init()
    {
        self.progress.completedUnitCount = 0
        self.progress.totalUnitCount = 1
    }

    func perform() async throws -> some IntentResult
    {
        do
        {
            try await DatabaseManager.shared.start()

            let temporaryDirectory = FileManager.default.uniqueTemporaryURL()
            defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

            try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)

            let ipaURL = temporaryDirectory.appendingPathComponent("App.ipa")
            try self.ipaFile.data.write(to: ipaURL)

            let intentProgress = self.progress
            _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<InstalledApp, Error>) in
                let group = AppManager.shared.install(.url(ipaURL)) { result in
                    continuation.resume(with: result)
                }
                intentProgress.addChild(group.progress, withPendingUnitCount: 1)
            }

            return .result()
        }
        catch
        {
            let intentError = IntentError(error)
            throw intentError
        }
    }
}


@available(iOS 17.0, tvOS 17.0, *)
extension RefreshAllAppsIntent
{
    private actor OperationActor
    {
        private(set) var operation: BackgroundRefreshAppsOperation?
        
        func set(_ operation: BackgroundRefreshAppsOperation?)
        {
            self.operation = operation
        }
    }
    
    private actor ResultActor
    {
        private(set) var refreshedCount: Int = 0
        
        func setRefreshedCount(_ count: Int)
        {
            self.refreshedCount = count
        }
    }
}

@available(iOS 17.0, tvOS 17.0, *)
struct RefreshAllAppsIntent: AppIntent, CustomIntentMigratedAppIntent, PredictableIntent, ProgressReportingIntent, ForegroundContinuableIntent
{
    static let intentClassName = "RefreshAllIntent"
    
    static var title: LocalizedStringResource = LocalizedStringResource("Refresh All Apps", table: "AppIntents")
    static var description = IntentDescription(LocalizedStringResource("Refresh your sideloaded apps to keep them from expiring.", table: "AppIntents"))
    
    static var parameterSummary: some ParameterSummary {
        Summary("Refresh All Apps")
    }
    
    static var predictionConfiguration: some IntentPredictionConfiguration {
        IntentPrediction {
            DisplayRepresentation(
                title: LocalizedStringResource("Refresh All Apps", table: "AppIntents"),
                subtitle: ""
            )
        }
    }
    
    let presentsNotifications: Bool
    
    private let operationActor = OperationActor()
    private let resultActor = ResultActor()
    
    init(presentsNotifications: Bool)
    {
        self.presentsNotifications = presentsNotifications
        
        self.progress.completedUnitCount = 0
        self.progress.totalUnitCount = 1
    }
    
    init()
    {
        self.init(presentsNotifications: false)
    }
    
    func perform() async throws -> some IntentResult & ReturnsValue<Int> & ProvidesDialog
    {
        // The clock starts BEFORE the boot gate: the ~30s background
        // AppIntent window starts when the system invokes the intent,
        // not when the pipeline starts, so the guest's ~20s bound below
        // must include any time spent waiting for boot.
        let start = ContinuousClock.now
        
        // F3: do not start the pipeline until boot (including the
        // minimuxer start) has settled. A cold guest launch otherwise
        // races the detached boot sequence and the refresh can start
        // before the minimuxer exists. A timeout is NOT fatal: log and
        // proceed — the downstream ensureMinimuxerReady / isReady
        // checks fail fast with a clear error if the minimuxer really
        // is not ready.
        let bootReady = await AppBootManager.shared.waitUntilReady(timeout: 10)
        if !bootReady
        {
            debugLog("[RefreshAllAppsIntent] WARNING: boot did not settle within 10s; proceeding anyway — downstream readiness checks will fail fast if minimuxer is not ready.")
        }
        
        // The refresh runs in its own task so it is not cancelled when a
        // deadline fires; the pipeline itself is a background Operation and
        // keeps running either way. Keeping the Task lets us read the true
        // count when it finishes.
        // Guest: no foreground continuation is possible and the
        // background AppIntent window is ~30s, so the first wait is also
        // the return bound (~20s). Standalone keeps the 27s foreground
        // request + 55s return logic unchanged.
        let isGuest = Self.isLiveContainerGuest
        let firstWaitDeadline = start + .seconds(isGuest ? 20 : 27)
        let returnDeadline = start + .seconds(55)
        
        let refreshTask = Task { () throws -> Int in
            let refreshedCount = try await self.refreshAllApps()
            await self.resultActor.setRefreshedCount(refreshedCount)
            return refreshedCount
        }
        
        do
        {
            // Phase 1: wait up to ~27s (standalone) / ~20s (guest) for
            // the refresh to finish.
            if try await self.waitForRefresh(refreshTask, until: firstWaitDeadline)
            {
                let refreshedCount = await self.resultActor.refreshedCount
                // dialog 只要 IntentDialog，接不了带 table 的 LocalizedStringResource；
                // 沿用字面量，运行时走 Localizable.strings（已有该键中文翻译）。
                return .result(value: refreshedCount, dialog: "Refreshed \(refreshedCount) apps.")
            }
            
            // Past the first wait: arm the finished notification so the
            // real outcome is reported even if we return before the
            // pipeline finishes. (The operation is already armed early
            // in refreshAllApps(); this is the deterministic backstop —
            // by now AppManager's detached write has certainly landed.)
            let operation = await self.operationActor.operation
            operation?.presentsFinishedNotification = true
            
            // Guest: the ~30s background window is nearly spent at 20s
            // and there is no foreground continuation to buy more time.
            // Return now; the pipeline keeps running and the armed
            // finished notification reports the real outcome.
            if isGuest
            {
                let countSoFar = await self.resultActor.refreshedCount
                // dialog 只要 IntentDialog，接不了带 table 的 LocalizedStringResource；
                // 沿用字面量，运行时走 Localizable.strings（已有该键中文翻译）。
                return .result(value: countSoFar, dialog: "Refresh continues in the background.")
            }
            
            // Phase 2: foreground continuation (standalone only).
            // A guest hosted inside another app can never come to the
            // foreground on its own, so the request would suspend forever
            // there; skip it and go straight to the bounded wait.
            // Standalone keeps the request, but raced against 15s so a
            // stuck request cannot hang the intent either.
            if !Self.isLiveContainerGuest
            {
                _ = try? await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        try await self.requestToContinueInForeground()
                    }
                    group.addTask {
                        try await Task.sleep(until: start + .seconds(42))
                    }
                    try await group.next()
                    group.cancelAll()
                }
            }
            
            // Phase 3: wait for the refresh until the ~55s bound, then
            // return early so Shortcuts never times out. (Standalone
            // only — the guest already returned above at ~20s.) The
            // pipeline keeps running (it holds its own background task)
            // and the armed finished notification reports the real outcome.
            if try await self.waitForRefresh(refreshTask, until: returnDeadline)
            {
                let refreshedCount = await self.resultActor.refreshedCount
                return .result(value: refreshedCount, dialog: "Refreshed \(refreshedCount) apps.")
            }
            
            let countSoFar = await self.resultActor.refreshedCount
            // dialog 只要 IntentDialog，接不了带 table 的 LocalizedStringResource；
            // 沿用字面量，运行时走 Localizable.strings（已有该键中文翻译）。
            return .result(value: countSoFar, dialog: "Refresh continues in the background.")
        }
        catch
        {
            let intentError = IntentError(error)
            throw intentError
        }
    }
    
    /// True when this intent runs inside a guest app hosted by another
    /// app (LiveProcess). The host sets LC_HOME_PATH for the guest
    /// process; a standalone app does not have it.
    private static var isLiveContainerGuest: Bool {
        ProcessInfo.processInfo.environment["LC_HOME_PATH"] != nil
    }
    
    /// Waits for the refresh task until the deadline. Returns true if the
    /// refresh finished (its error, if any, propagates), false if the
    /// deadline hit first. The refresh task itself is not cancelled on a
    /// deadline hit, so it keeps running.
    private func waitForRefresh(_ refreshTask: Task<Int, Error>, until deadline: ContinuousClock.Instant) async throws -> Bool
    {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                _ = try await refreshTask.value
                return true
            }
            group.addTask {
                try await Task.sleep(until: deadline)
                return false
            }
            for try await finished in group.prefix(1)
            {
                group.cancelAll()
                return finished
            }
            return false
        }
    }
}

@available(iOS 17.0, tvOS 17.0, *)
private extension RefreshAllAppsIntent
{
    func refreshAllApps() async throws -> Int
    {
        try await DatabaseManager.shared.start()
        
        // 取名单必须用常驻的主上下文（viewContext），不能用
        // 一次性的 newBackgroundContext()：旧写法取完名单递给
        // 管线后，那个临时上下文随即失活，管线在自己的上下文
        // 里再读那条记录时 bundleIdentifier 读成空串，fileURL
        // 变成不存在的 Apps/<"">/App.app，ALTApplication 读出
        // nil，管线死在取描述文件那一步（快捷指令 WiFi 分支
        // 实证：应用内刷新正常，快捷指令报 targetAppBundle
        // is nil）。viewContext 与应用内「刷新全部」
        // （MyAppsViewController.refreshAllApps）同一口径，随
        // 进程常驻，管线全程读它取到的记录都有效。取名单与
        // 过滤都在 context.perform 里做完再交出去。
        let context = DatabaseManager.shared.viewContext
        let installedApps: [InstalledApp] = await context.perform {
            // 快捷指令进程的 viewContext 是常驻的，已实例化的对象
            // 不会自动跟上主应用进程对数据库的改动（比如新装版把
            // useMainProfile 改成 true）。先把已实例化的对象全部
            // 打回 fault，后面的取名单再从库里读当前值，避免管线
            // 拿到旧的 useMainProfile / 团队。这只是便宜的一层，
            // 管线自己的重取（PipelineRunner）才是治本的。
            context.refreshAllObjects()
            let fetchedApps = InstalledApp.fetchAppsForRefreshingAll(in: context)

            // 编号为空的残缺记录进管线必死——这类记录在任何路径上
            // 都不可能续签成功，跳过并逐条留痕，剩下的照常刷新。
            var usableApps: [InstalledApp] = []
            usableApps.reserveCapacity(fetchedApps.count)
            for app in fetchedApps
            {
                if app.bundleIdentifier.isEmpty
                {
                    debugLog("[RefreshAllAppsIntent] Skipping defective installed app record with empty bundleIdentifier (objectID: \(app.objectID.uriRepresentation().absoluteString), name: '\(app.name)', isActive: \(app.isActive))")
                }
                else
                {
                    usableApps.append(app)
                }
            }
            return usableApps
        }
        
        // Snapshot the network now: the pipeline records this
        // refresh with the method (see PipelineRunner.perform).
        let method = RefreshMethod.intentMethod(isWifiSatisfied: minimuxer.network.isWifiSatisfied)
        
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, Error>) in
            // backgroundRefresh 是非可选返回、会抛错：绝不能用 try?，
            // 否则抛错变 nil、下面的 guard 直接 return，continuation
            // 永远没人 resume，调用方挂死（此前被 55 秒早返掩盖，
            // 表现为延迟 + 计数 0）。do/catch 把真错原样抛回。
            let operation: BackgroundRefreshAppsOperation
            do
            {
                operation = try AppManager.shared.backgroundRefresh(installedApps, presentsNotifications: self.presentsNotifications, method: method) { (result) in
                    do
                    {
                        let results = try result.get()

                        // 返回值口径：本次成功续签的应用数。
                        // 部分成功时返回成功数而不抛错（至少一个成功就不
                        // 抛），快捷指令能继续跑并通知已刷新的个数；只有
                        // 全部失败时才抛第一个错误。以前是只要有一个应用
                        // 失败就整体抛错，一个坏应用会让整批和通知都没了。
                        var refreshedCount = 0
                        var firstError: Error?

                        for (_, result) in results
                        {
                            switch result
                            {
                            case .success:
                                refreshedCount += 1

                            case .failure(let error):
                                if firstError == nil {
                                    firstError = error
                                }
                            }
                        }

                        if refreshedCount == 0, let error = firstError {
                            throw error
                        }

                        continuation.resume(returning: refreshedCount)
                    }
                    catch OperationError.noInstalledApps
                    {
                        continuation.resume(returning: 0)
                    }
                    catch
                    {
                        continuation.resume(throwing: error)
                    }
                }
            }
            catch
            {
                debugLog("[RefreshAllAppsIntent] backgroundRefresh threw: \(error.localizedDescription)")
                continuation.resume(throwing: error)
                return
            }

            operation.ignoresServerNotFoundError = false

            self.progress.addChild(operation.progress, withPendingUnitCount: 1)

            Task {
                // Arm the finished notification as soon as the operation
                // exists, so the real outcome is reported even when
                // perform() returns early (guest, ~20s) — do not wait
                // until the first deadline. AppManager.backgroundRefresh
                // writes presentsFinishedNotification from its own
                // detached task; this task was created after it, so this
                // write lands after it in practice. perform() arms it
                // again after the first wait as a deterministic backstop.
                operation.presentsFinishedNotification = true
                await self.operationActor.set(operation)
            }
        }
    }
}
