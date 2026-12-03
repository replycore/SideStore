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
