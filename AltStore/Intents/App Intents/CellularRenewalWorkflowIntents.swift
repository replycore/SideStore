//
//  CellularRenewalWorkflowIntents.swift
//  AltStore
//
//  蜂窝续签工作流接口：让快捷指令当工头，SideStore 只递纸条汇报。
//  形状照 SideKite 的四个工作流接口（查网络 / 开始 / 下一步 / 结束）。
//
//  阶段 2 已接真管线：会话与状态机由 CellularWorkflowCoordinator 驱动
//  （会话落盘、Begin 点火真续签、管线在开关点挂起等确认）。
//  四个 intent 的签名、系统名与显示名与阶段 1 完全一致，
//  Ann 已搭好的快捷指令继续可用。
//

import AppIntents
import Foundation

// MARK: - Step 实体（递给快捷指令的纸条）

@available(iOS 17.0, tvOS 17.0, *)
struct CellularRenewalWorkflowStep: AppEntity
{
    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        return "蜂窝续签步骤"
    }

    static var defaultQuery = CellularRenewalWorkflowStepQuery()

    // 接续标识同时就是实体的 id：快捷指令靠它把同一次会话串起来。
    var id: String { self.continuation }

    @Property(title: "接续标识")
    var continuation: String

    @Property(title: "开启蜂窝")
    var cellularEnabled: Bool

    @Property(title: "已结束")
    var finished: Bool

    var displayRepresentation: DisplayRepresentation {
        return DisplayRepresentation(title: "蜂窝续签步骤")
    }

    init(continuation: String, cellularEnabled: Bool, finished: Bool)
    {
        self.continuation = continuation
        self.cellularEnabled = cellularEnabled
        self.finished = finished
    }
}

@available(iOS 17.0, tvOS 17.0, *)
struct CellularRenewalWorkflowStepQuery: EntityQuery
{
    func entities(for identifiers: [CellularRenewalWorkflowStep.ID]) async throws -> [CellularRenewalWorkflowStep]
    {
        return identifiers.compactMap { CellularWorkflowCoordinator.shared.step(forContinuation: $0) }
    }

    func suggestedEntities() async throws -> [CellularRenewalWorkflowStep]
    {
        return []
    }
}

// MARK: - 与 LC 转发的交接（共享容器里的两张小条子）
//
// 二合一形态下，快捷指令点的是 LC 名下的代理口，LC 再经 XPC 让
// LiveProcess 里的 SS guest 跑这四个真口。私有 Link 框架触发 intent
// 时带不了参数（parameters 写死为空）、也带不回结构化结果，所以
// 入场券和纸条改走共享容器（与会话存档同一个 altstoreSharedDirectory）：
//
// - 待执行入场券 CellularWorkflowPendingRequest.json：调用方（LC 的
//   XPC 宿主端 / 在进程内调用方）在触发前写下 {continuation, nonce}，
//   intent 在 perform() 开头取走（读完即删），Continue / Finish 用它
//   里的 continuation 覆盖 @Parameter（经 Link 触发时参数是空的）。
// - 结果纸条 CellularWorkflowLastResult.json：intent 在 perform()
//   结尾写下本次结果 {nonce, kind, 三个纸条字段, boolValue}，
//   调用方按 nonce 核对后读回组装返回值。
//
// 独立版 SS 被系统直接调用时没人写待执行入场券，取到 nil 就照旧用
// @Parameter；结果纸条照常写，只是没人读，无副作用。

enum CellularWorkflowHandoff
{
    struct PendingRequest: Codable
    {
        var continuation: String
        var nonce: String
    }

    struct ResultNote: Codable
    {
        var nonce: String?
        var kind: String
        var continuation: String
        var cellularEnabled: Bool
        var finished: Bool
        var boolValue: Bool
    }

    private static var pendingRequestURL: URL? {
        return FileManager.default.altstoreSharedDirectory?.appendingPathComponent("CellularWorkflowPendingRequest.json")
    }

    private static var resultNoteURL: URL? {
        return FileManager.default.altstoreSharedDirectory?.appendingPathComponent("CellularWorkflowLastResult.json")
    }

    /// 取走待执行入场券（读完即删，保证一张券只用一次）。
    static func takePendingRequest() -> PendingRequest?
    {
        guard let url = self.pendingRequestURL,
              let data = try? Data(contentsOf: url) else { return nil }

        try? FileManager.default.removeItem(at: url)
        return try? JSONDecoder().decode(PendingRequest.self, from: data)
    }

    static func writeResultNote(_ note: ResultNote)
    {
        guard let url = self.resultNoteURL,
              let data = try? JSONEncoder().encode(note) else { return }

        try? data.write(to: url, options: [.atomic])
        debugLog("[CellularWorkflow] Wrote result note (kind=\(note.kind), continuation=\(note.continuation), cellularEnabled=\(note.cellularEnabled), finished=\(note.finished), boolValue=\(note.boolValue))")
    }
}

// MARK: - LC 宿主语境护栏（二合一甲-2）
//
// 甲-2 起，LC 宿主进程启动时会把 SideStoreApp.framework 预装进进程
// （只 dlopen、不跑 app main），好让这四个真口的类型在宿主进程里可
// 查——系统生效登记落在真类型上，冷进程里没装框架时投递第一步就报
// ActionNotFound（330 真机实证）。代价是：投递可能直接落进宿主进程
// 的真口 perform，而宿主里 SS 根本没在岗，绝不能在那里跑协调器/
// 管线。所以四个 perform 开头先判语境：
// - SS 在岗（独立版、二合一 guest/接管）→ 走原有本地执行，一行不变；
// - LC 宿主语境 → 经 LC 侧的转发桥（SideStoreSupport 的
//   LCCellularWorkflowHostForwarder，与 LC 代理口共用同一条
//   RefreshHandler 转发路）把调用送进 LiveProcess 里的 SS guest，
//   把 guest 的结果原样带回；转发失败时按 LC 代理口（a636a94）的
//   同口径兜底：检查回 false、开始抛错、下一步回保底纸条、结束回
//   false，绝不让指令断在半路把蜂窝数据忘在关着。
//
// 语境信号用 LC 自己的 NSUserDefaults.isSideStore（LC 主二进制给
// NSUserDefaults 加的类目）：它只在二合一里存在，且恰好在 SS 被当作
// guest 拉起（接管或 LiveProcess）时为真、纯宿主时为假。独立版里
// 这个类目根本不存在 → 判定恒为「非宿主语境」，护栏永不触发、行为
// 零变化。本文件不能在编译期引用 LC 的任何东西（独立版没有），所
// 以全程动态查找；判定每次 perform 都现算（同一进程会从宿主转入
// 接管，语境会变）。

@available(iOS 17.0, tvOS 17.0, *)
enum CellularWorkflowHostForwarding
{
    struct ForwardedResult
    {
        var continuation: String
        var cellularEnabled: Bool
        var finished: Bool
        var boolValue: Bool
    }

    enum ForwardError: LocalizedError
    {
        /// 转发桥不在（理论上只会发生在二合一包损坏时）。
        case bridgeUnavailable
        /// 转发超时（桥内 RefreshHandler 自己有 120 秒上限，这里再留余量）。
        case timedOut
        /// 转发路返回的错误原文。
        case failed(String)

        var errorDescription: String? {
            switch self
            {
            case .bridgeUnavailable: return "LiveContainer 的蜂窝续签转发桥不可用。"
            case .timedOut: return "蜂窝续签工作流动作转发超时。"
            case .failed(let message): return message
            }
        }
    }

    /// 当前进程是不是「LC 宿主、SS 没在岗」。
    static var isLiveContainerHostContext: Bool
    {
        let selector = NSSelectorFromString("isSideStore")
        guard NSUserDefaults.responds(to: selector) else
        {
            // 类目不存在 = 独立版（或任何没有 LC 的环境）：不是宿主语境。
            return false
        }

        typealias IsSideStoreIMP = @convention(c) (AnyObject, Selector) -> Bool
        let implementation = NSUserDefaults.method(for: selector)
        let isSideStore = unsafeBitCast(implementation, to: IsSideStoreIMP.self)
        return !isSideStore(NSUserDefaults.self, selector)
    }

    /// 把一次真口调用转发给 SS guest 执行，返回 guest 的纸条字段。
    /// 桥的形状是「启动拿号 + 轮询取结果」，跨二进制只传普通对象，
    /// 不传 block 与 Swift 类型（见 LC 侧 LCCellularWorkflowHostForwarder）。
    static func forward(identifier: String, continuation: String) async throws -> ForwardedResult
    {
        guard let forwarderClass = NSClassFromString("LCCellularWorkflowHostForwarder") as? NSObject.Type else
        {
            throw ForwardError.bridgeUnavailable
        }

        let startSelector = NSSelectorFromString("startForwardWithIdentifier:continuation:")
        guard forwarderClass.responds(to: startSelector),
              let unmanagedCallID = forwarderClass.perform(startSelector, with: identifier as NSString, with: continuation as NSString),
              let callID = unmanagedCallID.takeRetainedValue() as? String else
        {
            throw ForwardError.bridgeUnavailable
        }

        let pollSelector = NSSelectorFromString("forwardResultForCallID:")
        let deadline = Date().addingTimeInterval(150)
        while Date() < deadline
        {
            try await Task.sleep(nanoseconds: 250_000_000)

            guard let unmanagedResult = forwarderClass.perform(pollSelector, with: callID as NSString) else
            {
                continue
            }
            guard let dictionary = unmanagedResult.takeRetainedValue() as? NSDictionary else
            {
                throw ForwardError.failed("LiveContainer 的蜂窝续签转发桥返回了无法识别的结果。")
            }
            if let error = dictionary["error"] as? String
            {
                throw ForwardError.failed(error)
            }
            return ForwardedResult(continuation: dictionary["continuation"] as? String ?? "",
                                   cellularEnabled: (dictionary["cellularEnabled"] as? NSNumber)?.boolValue ?? true,
                                   finished: (dictionary["finished"] as? NSNumber)?.boolValue ?? false,
                                   boolValue: (dictionary["boolValue"] as? NSNumber)?.boolValue ?? false)
        }
        throw ForwardError.timedOut
    }
}

// MARK: - 四个汇报口

@available(iOS 17.0, tvOS 17.0, *)
struct RequiresCellularRenewalWorkflowIntent: AppIntent
{
    static var title: LocalizedStringResource = "检查续签网络"
    static var description = IntentDescription("检查当前是否需要走蜂窝续签：蜂窝续签已启用且当前没有 Wi-Fi 时返回真。")
    static var openAppWhenRun = false

    init() {}

    func perform() async throws -> some IntentResult & ReturnsValue<Bool>
    {
        // 宿主语境护栏：转发给 guest 的真口；失败回 false，与 LC 代理口
        // 同口径（让指令走 Wi-Fi 分支，不碰蜂窝开关）。判定必须赶在
        // 取入场券之前——入场券文件在宿主进程里可能读到真共享目录，
        // 宿主路径绝不碰交接文件。
        if CellularWorkflowHostForwarding.isLiveContainerHostContext
        {
            do
            {
                let forwarded = try await CellularWorkflowHostForwarding.forward(identifier: "RequiresCellularRenewalWorkflowIntent", continuation: "")
                return .result(value: forwarded.boolValue)
            }
            catch
            {
                debugLog("[CellularWorkflow] Requires host-forward failed (\(error.localizedDescription)), reporting false")
                return .result(value: false)
            }
        }

        // 沿用现成判断：isCellularMode = 已支持 && 已启用 && 没有 Wi-Fi。
        let pending = CellularWorkflowHandoff.takePendingRequest()
        let requires = CellularRefreshManager.shared.isCellularMode
        debugLog("[CellularWorkflow] Requires: \(requires)")
        CellularWorkflowHandoff.writeResultNote(.init(nonce: pending?.nonce, kind: "requires", continuation: "", cellularEnabled: false, finished: false, boolValue: requires))
        return .result(value: requires)
    }
}

@available(iOS 17.0, tvOS 17.0, *)
struct BeginCellularRenewalWorkflowIntent: AppIntent
{
    static var title: LocalizedStringResource = "开始蜂窝续签"
    static var description = IntentDescription("开始一次蜂窝续签工作流，返回第一张步骤纸条。")
    static var openAppWhenRun = false

    init() {}

    func perform() async throws -> some IntentResult & ReturnsValue<CellularRenewalWorkflowStep>
    {
        // 宿主语境护栏：转发给 guest 的真口。开始这一步失败就抛错，
        // 与 LC 代理口同口径——此时会话还没建、蜂窝还没动，指令停下
        // 来是安全的。
        if CellularWorkflowHostForwarding.isLiveContainerHostContext
        {
            let forwarded = try await CellularWorkflowHostForwarding.forward(identifier: "BeginCellularRenewalWorkflowIntent", continuation: "")
            return .result(value: CellularRenewalWorkflowStep(continuation: forwarded.continuation, cellularEnabled: forwarded.cellularEnabled, finished: forwarded.finished))
        }

        // 协调员建会话并以 detached 任务点火真续签管线，随即返回纸条，
        // 绝不在此等待管线干完。已有未结束会话时返回现有会话，不重复点火。
        let pending = CellularWorkflowHandoff.takePendingRequest()
        let step = CellularWorkflowCoordinator.shared.begin()
        CellularWorkflowHandoff.writeResultNote(.init(nonce: pending?.nonce, kind: "begin", continuation: step.continuation, cellularEnabled: step.cellularEnabled, finished: step.finished, boolValue: false))
        return .result(value: step)
    }
}

@available(iOS 17.0, tvOS 17.0, *)
struct ContinueCellularRenewalWorkflowIntent: AppIntent
{
    static var title: LocalizedStringResource = "下一步蜂窝续签"
    static var description = IntentDescription("把接续标识传回，取下一张步骤纸条：蜂窝该开还是该关、是否已结束。调用它表示你已按上一张纸条设定完蜂窝数据。")
    static var openAppWhenRun = false

    @Parameter(title: "接续标识")
    var continuation: String

    static var parameterSummary: some ParameterSummary {
        Summary("下一步蜂窝续签 \(\.$continuation)")
    }

    init() {}

    init(continuation: String)
    {
        self.continuation = continuation
    }

    func perform() async throws -> some IntentResult & ReturnsValue<CellularRenewalWorkflowStep>
    {
        // 宿主语境护栏：转发给 guest 的真口；任何转发错误都回保底
        // 纸条（蜂窝开、未结束）、绝不抛错，与 LC 代理口同口径——
        // 指令循环中途一抛错，后面的无条件开数据收尾整段不跑，数据
        // 可能被忘在关着。宿主进程里没有纸条缓存可读（那是 LC 代理
        // 口一侧的存档），直接用保底纸条。
        if CellularWorkflowHostForwarding.isLiveContainerHostContext
        {
            do
            {
                let forwarded = try await CellularWorkflowHostForwarding.forward(identifier: "ContinueCellularRenewalWorkflowIntent", continuation: self.continuation)
                return .result(value: CellularRenewalWorkflowStep(continuation: forwarded.continuation, cellularEnabled: forwarded.cellularEnabled, finished: forwarded.finished))
            }
            catch
            {
                debugLog("[CellularWorkflow] Continue host-forward failed (\(error.localizedDescription)), degrading to default step")
                return .result(value: CellularRenewalWorkflowStep(continuation: self.continuation, cellularEnabled: true, finished: false))
            }
        }

        // 协调员先确认掉正挂起的开关请求（放行管线），再短轮询等管线
        // 到达下一个开关点或结束，返回新纸条。
        // 经 LC 转发触发时 @Parameter 是空的，优先用待执行入场券里的
        // continuation；独立版被系统直接调用时入场券不存在，用 @Parameter。
        let pending = CellularWorkflowHandoff.takePendingRequest()
        let effectiveContinuation = (pending?.continuation.isEmpty == false) ? pending!.continuation : self.continuation
        let step = await CellularWorkflowCoordinator.shared.continueSession(continuation: effectiveContinuation)
        CellularWorkflowHandoff.writeResultNote(.init(nonce: pending?.nonce, kind: "continue", continuation: step.continuation, cellularEnabled: step.cellularEnabled, finished: step.finished, boolValue: false))
        return .result(value: step)
    }
}

@available(iOS 17.0, tvOS 17.0, *)
struct FinishCellularRenewalWorkflowIntent: AppIntent
{
    static var title: LocalizedStringResource = "结束蜂窝续签"
    static var description = IntentDescription("结束一次蜂窝续签工作流并清理会话。无论成功失败，快捷指令都应先无条件打开蜂窝数据再调用它。")
    static var openAppWhenRun = false

    @Parameter(title: "接续标识")
    var continuation: String

    static var parameterSummary: some ParameterSummary {
        Summary("结束蜂窝续签 \(\.$continuation)")
    }

    init() {}

    init(continuation: String)
    {
        self.continuation = continuation
    }

    func perform() async throws -> some IntentResult & ReturnsValue<Bool>
    {
        // 宿主语境护栏：转发给 guest 的真口；失败回 false（未确认
        // 结束、会话保留），与 LC 代理口同口径，绝不抛错打断指令的
        // 无条件开蜂窝收尾。
        if CellularWorkflowHostForwarding.isLiveContainerHostContext
        {
            do
            {
                let forwarded = try await CellularWorkflowHostForwarding.forward(identifier: "FinishCellularRenewalWorkflowIntent", continuation: self.continuation)
                return .result(value: forwarded.boolValue)
            }
            catch
            {
                debugLog("[CellularWorkflow] Finish host-forward failed (\(error.localizedDescription)), reporting false")
                return .result(value: false)
            }
        }

        // 收尾确认：会话已结束才清理存档并返回 true；
        // 管线还在跑时不强杀，返回 false 并保留会话。
        // continuation 的取值规则与「下一步」相同（入场券优先）。
        let pending = CellularWorkflowHandoff.takePendingRequest()
        let effectiveContinuation = (pending?.continuation.isEmpty == false) ? pending!.continuation : self.continuation
        let finished = CellularWorkflowCoordinator.shared.finishSession(continuation: effectiveContinuation)
        CellularWorkflowHandoff.writeResultNote(.init(nonce: pending?.nonce, kind: "finish", continuation: effectiveContinuation, cellularEnabled: true, finished: finished, boolValue: finished))
        return .result(value: finished)
    }
}
