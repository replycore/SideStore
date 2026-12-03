//
// CellularRenewalWorkflowIntents.swift
// AltStore
//
// 蜂窝续签工作流接口：让快捷指令当工头，SideStore 只递纸条汇报。
// 形状照 SideKite 的四个工作流接口（查网络 / 开始 / 下一步 / 结束）。
//
// 目前是空跑剧本：会话只存内存，Continue 按固定剧本依次返回
// 「该关 → 该开 → 干完了」，不接真续签管线。
// 把 CellularRenewalWorkflowSessionStore 的剧本推进
// 换成协调员驱动：Begin 时启动真管线，管线在 CellularRefreshManager
// 的开关点挂起，会话状态改为落盘。四个 intent 的外形届时不变。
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
var id: String { self.continuation}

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
return identifiers.compactMap { CellularRenewalWorkflowSessionStore.shared.step(forContinuation: $0)}
}

func suggestedEntities() async throws -> [CellularRenewalWorkflowStep]
{
return []
}
}

// MARK: - 会话存取（阶段 1：只存内存）

/// 进程内的蜂窝续签工作流会话表，按接续标识找会话。
///
/// 会话只放内存，进程被杀即丢失，只够验传话闭环；
/// 这里会被协调员接管：会话状态落盘，剧本推进改为由真管线驱动。
@available(iOS 17.0, tvOS 17.0, *)
final class CellularRenewalWorkflowSessionStore: @unchecked Sendable
{
static let shared = CellularRenewalWorkflowSessionStore()

private struct Session
{
/// 已经历过的 Continue 次数，剧本靠它决定下一张纸条写什么。
var continueCount: Int = 0
}

private let lock = NSLock()
private var sessions: [String: Session] = [:]

private init() {}

/// Begin 调用：新建会话，返回第一张纸条（蜂窝保持开着，未结束）。
func beginSession() -> CellularRenewalWorkflowStep
{
let continuation = UUID().uuidString
self.lock.withLock {
self.sessions[continuation] = Session()
}
debugLog("[CellularRenewalWorkflow] Begin: created session \(continuation)")
return CellularRenewalWorkflowStep(continuation: continuation, cellularEnabled: true, finished: false)
}

/// Continue 调用：按阶段 1 剧本推进一张纸条。
/// 第一次 → 该关（cellularEnabled = false）；第二次 → 该开（true）；
/// 第三次及以后 → 已结束。会话不存在时同样返回「已结束」，
/// 让快捷指令走它的无条件开蜂窝收尾，而不是卡在循环里。
func continueSession(continuation: String) -> CellularRenewalWorkflowStep
{
let step: CellularRenewalWorkflowStep? = self.lock.withLock {
guard var session = self.sessions[continuation] else { return nil}
session.continueCount += 1
self.sessions[continuation] = session

switch session.continueCount
{
case 1:
return CellularRenewalWorkflowStep(continuation: continuation, cellularEnabled: false, finished: false)
case 2:
return CellularRenewalWorkflowStep(continuation: continuation, cellularEnabled: true, finished: false)
default:
return CellularRenewalWorkflowStep(continuation: continuation, cellularEnabled: true, finished: true)
}
}

if let step
{
debugLog("[CellularRenewalWorkflow] Continue: session \(continuation) -> cellularEnabled=\(step.cellularEnabled), finished=\(step.finished)")
return step
}
else
{
debugLog("[CellularRenewalWorkflow] Continue: unknown session \(continuation), reporting finished")
return CellularRenewalWorkflowStep(continuation: continuation, cellularEnabled: true, finished: true)
}
}

/// Finish 调用：销毁会话。会话存在过返回 true，没找到返回 false。
@discardableResult
func finishSession(continuation: String) -> Bool
{
let existed = self.lock.withLock {
self.sessions.removeValue(forKey: continuation) != nil
}
debugLog("[CellularRenewalWorkflow] Finish: session \(continuation), existed=\(existed)")
return existed
}

/// 实体查询用：按接续标识取回该会话当前的纸条形状（阶段 1 只回占位形状）。
func step(forContinuation continuation: String) -> CellularRenewalWorkflowStep?
{
return self.lock.withLock {
guard self.sessions[continuation] != nil else { return nil }
return CellularRenewalWorkflowStep(continuation: continuation, cellularEnabled: true, finished: false)
}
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
let requires = CellularRefreshManager.shared.isCellularMode
debugLog("[CellularRenewalWorkflow] Requires: \(requires)")
return.result(value: requires)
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
// 这里改为：建会话的同时以 detached 任务启动真续签
// 管线（照 AppManager.backgroundRefresh 的点火方式），随即返回纸条，
// 绝不在此等待管线干完。
let step = CellularRenewalWorkflowSessionStore.shared.beginSession()
return.result(value: step)
}
}

@available(iOS 17.0, tvOS 17.0, *)
struct ContinueCellularRenewalWorkflowIntent: AppIntent
{
static var title: LocalizedStringResource = "下一步蜂窝续签"
static var description = IntentDescription("把接续标识传回，取下一张步骤纸条：蜂窝该开还是该关、是否已结束。")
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
// 这里改为向协调员询问真管线的当前期望状态，
// 而不是推进内存剧本。
let step = CellularRenewalWorkflowSessionStore.shared.continueSession(continuation: self.continuation)
return.result(value: step)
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
// 这里改为通知协调员收尾：确认管线已停、
// 会话存档清掉或标记完成。
let existed = CellularRenewalWorkflowSessionStore.shared.finishSession(continuation: self.continuation)
return.result(value: existed)
}
}
