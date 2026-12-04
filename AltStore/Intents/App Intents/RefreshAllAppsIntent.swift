//
//  RefreshAllAppsIntent.swift
//  AltStore
//
//  Created by Riley Testut on 8/18/23.
//  Copyright © 2023 Riley Testut. All rights reserved.
//

import AppIntents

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
    static var title: LocalizedStringResource = "安装 IPA"
    static var description = IntentDescription("使用 SideStore 安装一个 IPA 文件。")
    static var openAppWhenRun = false

    @Parameter(title: "IPA 文件")
    var ipaFile: IntentFile

    static var parameterSummary: some ParameterSummary {
        Summary("安装 \(\.$ipaFile)")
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


// MARK: - LC 宿主语境转发（二合一甲-2 续）
//
// 与工作流四口的护栏（CellularWorkflowHostForwarding）同款：甲-2 起
// LC 宿主进程会预装本框架，本真口在宿主进程里也可查，投递可能直接
// 落到这里——宿主里 SS 没在岗，绝不能本地跑 backgroundRefresh（数据
// 库、容器语境都不对）。改走 LC 侧转发桥（SideStoreSupport 的
// LCCellularWorkflowHostForwarder，与工作流护栏共用同一个桥类、动态
// 查找；独立版里没有这个类，判定在此之前已恒为非宿主语境，根本走
// 不到这里）把调用送进 LiveProcess 里的 SS guest、由 guest 跑本真
// 口，guest 的返回值（成功刷新的应用数）原样带回。

@available(iOS 17.0, tvOS 17.0, *)
enum RefreshAllHostForwarding
{
    enum ForwardError: LocalizedError
    {
        /// 转发桥不在（理论上只会发生在二合一包损坏时）。
        case bridgeUnavailable
        /// 转发超时（guest 拉起上限 300 秒、整批刷新以分钟计，这里
        /// 给 900 秒，远在 LC 侧看门狗 1500 秒之内）。
        case timedOut
        /// 转发路返回的错误原文。
        case failed(String)

        var errorDescription: String? {
            switch self
            {
            case .bridgeUnavailable: return "LiveContainer 的刷新转发桥不可用。"
            case .timedOut: return "刷新所有应用转发超时。"
            case .failed(let message): return message
            }
        }
    }

    /// 把一次真口调用转发给 SS guest 执行，返回 guest 真口的返回值。
    /// 桥的形状与工作流护栏相同：「启动拿号 + 轮询取结果」，跨二进
    /// 制只传普通对象，不传 block 与 Swift 类型。
    static func forward() async throws -> Int
    {
        guard let forwarderClass = NSClassFromString("LCCellularWorkflowHostForwarder") as? NSObject.Type else
        {
            throw ForwardError.bridgeUnavailable
        }

        let startSelector = NSSelectorFromString("startRefreshAllForward")
        guard forwarderClass.responds(to: startSelector),
              let unmanagedCallID = forwarderClass.perform(startSelector),
              let callID = unmanagedCallID.takeRetainedValue() as? String else
        {
            throw ForwardError.bridgeUnavailable
        }

        let pollSelector = NSSelectorFromString("refreshAllForwardResultForCallID:")
        let deadline = Date().addingTimeInterval(900)
        while Date() < deadline
        {
            try await Task.sleep(nanoseconds: 250_000_000)

            guard let unmanagedResult = forwarderClass.perform(pollSelector, with: callID as NSString) else
            {
                continue
            }
            guard let dictionary = unmanagedResult.takeRetainedValue() as? NSDictionary else
            {
                throw ForwardError.failed("LiveContainer 的刷新转发桥返回了无法识别的结果。")
            }
            if let error = dictionary["error"] as? String
            {
                throw ForwardError.failed(error)
            }
            guard let refreshedCount = dictionary["refreshedCount"] as? NSNumber else
            {
                throw ForwardError.failed("LiveContainer 的刷新转发桥没有带回刷新成功数。")
            }
            return refreshedCount.intValue
        }
        throw ForwardError.timedOut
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
    
    static var title: LocalizedStringResource = "刷新所有应用"
    static var description = IntentDescription("刷新你侧载的应用，防止它们过期。")
    
    static var parameterSummary: some ParameterSummary {
        Summary("刷新所有应用")
    }
    
    static var predictionConfiguration: some IntentPredictionConfiguration {
        IntentPrediction {
            DisplayRepresentation(
                title: "刷新所有应用",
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
        // 宿主语境护栏（二合一甲-2 续）：在 LC 宿主进程里被投递时，
        // 转发给 SS guest 的本真口执行，返回值（成功数）与对话框
        // 与本地执行一字不差；失败按本文件既有口径包成 IntentError
        // 抛出，让快捷指令显示设计好的中文说明。SS 在岗（独立版、
        // 接管、客人）时判定为假，下面原逻辑一行不变。
        if CellularWorkflowHostForwarding.isLiveContainerHostContext
        {
            do
            {
                let refreshedCount = try await RefreshAllHostForwarding.forward()
                return .result(value: refreshedCount, dialog: "已刷新 \(refreshedCount) 个应用。")
            }
            catch
            {
                throw IntentError(error)
            }
        }

        do
        {
            // Request foreground execution at ~27 seconds to gracefully handle timeout.
            let deadline: ContinuousClock.Instant = .now + .seconds(27)
            
            try await withThrowingTaskGroup(of: Void.self) { taskGroup in
                taskGroup.addTask {
                    let refreshedCount = try await self.refreshAllApps()
                    await self.resultActor.setRefreshedCount(refreshedCount)
                }
                
                taskGroup.addTask {
                    try await Task.sleep(until: deadline)
                    throw OperationError.timedOut
                }
                
                do
                {
                    for try await _ in taskGroup.prefix(1)
                    {
                        // We only care about the first child task to complete.
                        taskGroup.cancelAll()
                        break
                    }
                }
                catch OperationError.timedOut
                {
                    // We took too long to finish and return the final result,
                    // so we'll now present a normal notification when finished.
                    let operation = await self.operationActor.operation
                    operation?.presentsFinishedNotification = true
                    
                    try await self.requestToContinueInForeground()
                }
            }
            
            let refreshedCount = await self.resultActor.refreshedCount
            return .result(value: refreshedCount, dialog: "已刷新 \(refreshedCount) 个应用。")
        }
        catch
        {
            let intentError = IntentError(error)
            throw intentError
        }
    }
}

@available(iOS 17.0, tvOS 17.0, *)
private extension RefreshAllAppsIntent
{
    func refreshAllApps() async throws -> Int
    {
        try await DatabaseManager.shared.start()
        
        let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        let installedApps = await context.perform { InstalledApp.fetchAppsForRefreshingAll(in: context) }
        
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, Error>) in
            let operation = try? AppManager.shared.backgroundRefresh(installedApps, presentsNotifications: self.presentsNotifications, refreshAttemptSource: .shortcut) { (result) in
                do
                {
                    let results = try result.get()
                    
                    // 返回值口径：本次成功续签的应用数。
                    // 沿用原有语义——只要有一个应用失败就整体抛错，
                    // 不返回部分计数（快捷指令会停下并显示错误）。
                    var refreshedCount = 0
                    
                    for (_, result) in results
                    {
                        switch result
                        {
                        case .success:
                            refreshedCount += 1
                            
                        case .failure(let error):
                            throw error
                        }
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
            
            guard let operation else {
                debugLog("[RefreshAllAppsIntent] backgroundRefresh instance is nil")
                return 
            }
            
            operation.ignoresServerNotFoundError = false
            
            self.progress.addChild(operation.progress, withPendingUnitCount: 1)
            
            Task {
                await self.operationActor.set(operation)
            }
        }
    }
}
