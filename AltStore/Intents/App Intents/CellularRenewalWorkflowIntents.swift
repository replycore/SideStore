//
//  CellularRenewalWorkflowIntents.swift
//  AltStore
//
//  蜂窝续签工作流接口：让快捷指令当工头，SideStore 只递纸条汇报。
//  形状照 SideKite 的三个工作流接口（开始 / 下一步 / 结束）。
//
//  阶段 2 已接真管线：会话与状态机由 CellularWorkflowCoordinator 驱动
//  （会话落盘、Begin 点火真续签、管线在开关点挂起等确认）。
//  三个 intent 的签名、系统名与显示名与阶段 1 完全一致，
//  已搭好的快捷指令继续可用。
//

import AppIntents
import Foundation
import Minimuxer

// MARK: - Step 实体（递给快捷指令的纸条）

@available(iOS 17.0, tvOS 17.0, *)
struct CellularRenewalWorkflowStep: AppEntity
{
    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        // TypeDisplayRepresentation 只有 stringLiteral 构造器，接不了带 table 的
        // LocalizedStringResource，沿用字面量（默认 Localizable 表）。
        return "Cellular Renewal Step"
    }

    static var defaultQuery = CellularRenewalWorkflowStepQuery()

    // 接续标识同时就是实体的 id：快捷指令靠它把同一次会话串起来。
    var id: String { self.continuation }

    @Property(title: LocalizedStringResource("Continuation", table: "AppIntents"))
    var continuation: String

    @Property(title: LocalizedStringResource("Cellular Enabled", table: "AppIntents"))
    var cellularEnabled: Bool

    @Property(title: LocalizedStringResource("Finished", table: "AppIntents"))
    var finished: Bool

    /// 显式阶段名：running / dataOffRequested / dataOnRequested /
    /// succeeded / failed / interrupted。协调员在每次状态变迁时更新。
    @Property(title: LocalizedStringResource("State", table: "AppIntents"))
    var state: String

    /// 任务标识：会话创建时生成的新 UUID，与 continuation 不同
    /// （continuation 是实体 id 与路由键；taskId 用于日志与
    /// 陈旧任务识别）。未知会话的拒绝纸条上为空。
    @Property(title: LocalizedStringResource("Task ID", table: "AppIntents"))
    var taskId: String

    /// 本张纸条宣布的开关请求序号（会话的 announcedSequence）。
    /// 首张纸条为 0。快捷指令不回传它，只用于纸条与结果纸条上的可见性。
    @Property(title: LocalizedStringResource("Sequence", table: "AppIntents"))
    var sequence: Int

    var displayRepresentation: DisplayRepresentation {
        return DisplayRepresentation(title: LocalizedStringResource("Cellular Renewal Step", table: "AppIntents"))
    }

    init(continuation: String, cellularEnabled: Bool, finished: Bool, state: String, taskId: String, sequence: Int)
    {
        self.continuation = continuation
        self.cellularEnabled = cellularEnabled
        self.finished = finished
        self.state = state
        self.taskId = taskId
        self.sequence = sequence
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
// LiveProcess 里的 SS guest 跑这三个真口。私有 Link 框架触发 intent
// 时带不了参数（parameters 写死为空）、也带不回结构化结果，所以
// 入场券和纸条改走共享容器（与会话存档同一个 altstoreSharedDirectory）：
//
// - 待执行入场券 CellularWorkflowPendingRequest.json：调用方（LC 的
//   XPC 宿主端 / 在进程内调用方）在触发前写下 {continuation, nonce}，
//   intent 在 perform() 开头取走（读完即删），Continue / Finish 用它
//   里的 continuation 覆盖 @Parameter（经 Link 触发时参数是空的）。
// - 结果纸条 CellularWorkflowLastResult.json：intent 在 perform()
//   结尾写下本次结果 {nonce, kind, 纸条字段（continuation /
//   cellularEnabled / finished / state / taskId / sequence）, boolValue}，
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
        var state: String
        var taskId: String
        var sequence: Int
        var boolValue: Bool
        // Wi-Fi 续签口的返回值：成功续签的应用数 / 失败原因。
        // 只在 kind == "refreshAll" 的纸条上有值，其余口沿用
        // 旧格式（缺键时按 nil 解，见 LC 侧 ResultNote 的默认值）。
        var refreshedCount: Int? = nil
        var errorMessage: String? = nil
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
        debugLog("[CellularWorkflow] Wrote result note (kind=\(note.kind), continuation=\(note.continuation), cellularEnabled=\(note.cellularEnabled), finished=\(note.finished), state=\(note.state), taskId=\(note.taskId), sequence=\(note.sequence), boolValue=\(note.boolValue))")
    }
}

// MARK: - 宿主语境护栏
//
// 当前进程是不是「LC 宿主、SideStore 没在岗」：LC 主二进制给
// NSUserDefaults 加了 isSideStore 类目，它只在 SideStore 被当作
// guest 拉起（接管或 LiveProcess）时为真、纯宿主时为假。独立版
// 里这个类目根本不存在 → 判定恒为「非宿主语境」，护栏永不触发、
// 行为零变化。本文件不能在编译期引用 LC 的任何东西（独立版没
// 有），所以全程动态查找；判定每次 perform 都现算（同一进程会
// 从宿主转入接管，语境会变）。现行二合一包里宿主语境实际已不
// 可达，这道判定留作防御，万一将来宿主进程里再出现本框架的
// 副本，perform 仍只会走兜底、不会误跑管线。

@available(iOS 17.0, tvOS 17.0, *)
enum CellularWorkflowHostForwarding
{
    /// 当前进程是不是「LC 宿主、SideStore 没在岗」。
    static var isLiveContainerHostContext: Bool
    {
        let selector = NSSelectorFromString("isSideStore")
        guard UserDefaults.responds(to: selector) else
        {
            // 类目不存在 = 独立版（或任何没有 LC 的环境）：不是宿主语境。
            return false
        }

        typealias IsSideStoreIMP = @convention(c) (AnyObject, Selector) -> Bool
        let implementation = UserDefaults.method(for: selector)
        let isSideStore = unsafeBitCast(implementation, to: IsSideStoreIMP.self)
        return !isSideStore(UserDefaults.self, selector)
    }
}

// MARK: - 三个汇报口

@available(iOS 17.0, tvOS 17.0, *)
struct BeginCellularRenewalWorkflowIntent: AppIntent
{
    static var title: LocalizedStringResource = LocalizedStringResource("Begin Cellular Renewal", table: "AppIntents")
    static var description = IntentDescription(LocalizedStringResource("Start a cellular renewal workflow and return the first step note.", table: "AppIntents"))
    static var openAppWhenRun = false

    init() {}

    func perform() async throws -> some IntentResult & ReturnsValue<CellularRenewalWorkflowStep>
    {
        // A previous run may have died with cellular data off; restore it
        // once before starting a new session (no-op when nothing was left
        // off). Best-effort: if the restore cannot run here, the new
        // session's own step notes still steer data correctly.
        await CellularRefreshManager.shared.restoreDataIfLeftOff()

        // 协调员建会话并以 detached 任务点火真续签管线，随即返回纸条，
        // 绝不在此等待管线干完。已有未结束会话时返回现有会话，不重复点火。
        let pending = CellularWorkflowHandoff.takePendingRequest()
        let step = CellularWorkflowCoordinator.shared.begin()
        CellularWorkflowHandoff.writeResultNote(.init(nonce: pending?.nonce, kind: "begin", continuation: step.continuation, cellularEnabled: step.cellularEnabled, finished: step.finished, state: step.state, taskId: step.taskId, sequence: step.sequence, boolValue: false))
        return .result(value: step)
    }
}

@available(iOS 17.0, tvOS 17.0, *)
struct ContinueCellularRenewalWorkflowIntent: AppIntent
{
    static var title: LocalizedStringResource = LocalizedStringResource("Continue Cellular Renewal", table: "AppIntents")
    static var description = IntentDescription(LocalizedStringResource("Pass the continuation identifier back to get the next step note: whether cellular data should be on or off, and whether it has finished. Calling it means you have set cellular data as instructed by the previous note.", table: "AppIntents"))
    static var openAppWhenRun = false

    @Parameter(title: LocalizedStringResource("Continuation", table: "AppIntents"))
    var continuation: String

    static var parameterSummary: some ParameterSummary {
        Summary("Continue cellular renewal ${continuation}")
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
        CellularWorkflowHandoff.writeResultNote(.init(nonce: pending?.nonce, kind: "continue", continuation: step.continuation, cellularEnabled: step.cellularEnabled, finished: step.finished, state: step.state, taskId: step.taskId, sequence: step.sequence, boolValue: false))
        return .result(value: step)
    }
}

@available(iOS 17.0, tvOS 17.0, *)
struct FinishCellularRenewalWorkflowIntent: AppIntent
{
    static var title: LocalizedStringResource = LocalizedStringResource("Finish Cellular Renewal", table: "AppIntents")
    static var description = IntentDescription(LocalizedStringResource("Finish a cellular renewal workflow and clean up the session. Shortcuts should unconditionally turn cellular data back on before calling it, whether it succeeded or failed.", table: "AppIntents"))
    static var openAppWhenRun = false

    @Parameter(title: LocalizedStringResource("Continuation", table: "AppIntents"))
    var continuation: String

    static var parameterSummary: some ParameterSummary {
        Summary("Finish cellular renewal ${continuation}")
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
        // Finish 没有 Step 返回值：收尾前先读当前纸条，把它的
        // state/taskId/sequence 带进结果纸条；会话已不存在时
        // 用拒绝纸条的默认值（interrupted / 空 / 0）。
        let stepBeforeFinish = CellularWorkflowCoordinator.shared.step(forContinuation: effectiveContinuation)
        let finished = CellularWorkflowCoordinator.shared.finishSession(continuation: effectiveContinuation)
        CellularWorkflowHandoff.writeResultNote(.init(nonce: pending?.nonce, kind: "finish", continuation: effectiveContinuation, cellularEnabled: true, finished: finished, state: stepBeforeFinish?.state ?? "interrupted", taskId: stepBeforeFinish?.taskId ?? "", sequence: stepBeforeFinish?.sequence ?? 0, boolValue: finished))
        return .result(value: finished)
    }
}

// MARK: - Wi-Fi 续签口（走工作流同款通道）
//
// 一个 intent 跑完整条刷新管线，结果经结果纸条 + 抛错回带——
// 错误原文能回到快捷指令，不再是泛化的「App 出现问题」。
// 与 RefreshAllAppsIntent 的分工：老口一行不动（独立版继续用
// 它）；本口是新增动作，两边共用取名单（常驻 viewContext +
// 空编号过滤）与计数口径（RefreshAttempt.summarize）。
// 本口没有 27 秒转前台那套：管线跑多久就等多久，外层有 LC
// 转发通道的 120 秒看门狗兜底；刷新操作创建不出来时明确抛错
// 回传，绝不让 perform 悬空。

@available(iOS 17.0, tvOS 17.0, *)
struct RefreshAllAppsWorkflowIntent: AppIntent
{
    static var title: LocalizedStringResource = "开始Wi-Fi续签"
    static var description = IntentDescription("Wi-Fi 下刷新你侧载的应用，防止它们过期。冷启动可用。")
    static var openAppWhenRun = false

    init() {}

    func perform() async throws -> some IntentResult & ReturnsValue<Int>
    {
        // 宿主语境护栏：直接抛错，让快捷指令显示中文说明。
        if CellularWorkflowHostForwarding.isLiveContainerHostContext
        {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "SideStore 未在运行，无法刷新应用。请先打开一次 SideStore 再运行此快捷指令。"])
        }

        let pending = CellularWorkflowHandoff.takePendingRequest()

        // 自动续签绝不跳快捷指令：宿主（打开 LC 触发的自动续签）在
        // 入场券的 continuation 里写 "autoRefresh" 标记这次调用。
        // 若当前状态下管线会走数据切换（蜂窝 + 静默关 + 无可用覆盖，
        // 或有进行中的工作流会话——那时切换归工头管），整轮跳过：
        // 不跑管线、不发通知、不记步进卡。结果纸条记 state
        // "skippedNoJumps"，宿主看到后不记成功也不记尝试，下次打
        // 开 LC 再试（可能已在 Wi-Fi 下或已打开静默）。快捷指令的
        // 「开始Wi-Fi续签」（continuation 为空）不受影响，手动续签
        // 照旧可以跳转。
        if pending?.continuation == "autoRefresh",
           CellularRefreshManager.shared.currentRefreshKind() == .refreshCellularJumps
        {
            CellularWorkflowHandoff.writeResultNote(.init(nonce: pending?.nonce, kind: "refreshAll", continuation: "", cellularEnabled: false, finished: true, state: "skippedNoJumps", taskId: "", sequence: 0, boolValue: false, refreshedCount: nil, errorMessage: nil))
            return .result(value: 0)
        }

        do
        {
            let refreshedCount = try await Self.refreshAllApps(nonce: pending?.nonce)
            CellularWorkflowHandoff.writeResultNote(.init(nonce: pending?.nonce, kind: "refreshAll", continuation: "", cellularEnabled: false, finished: true, state: "", taskId: "", sequence: 0, boolValue: true, refreshedCount: refreshedCount, errorMessage: nil))
            return .result(value: refreshedCount)
        }
        catch
        {
            // 结果纸条记下失败，错误本身照常抛出：LC 转发侧靠抛错
            // 把原文带回宿主（纸条的 errorMessage 只作留痕）。
            CellularWorkflowHandoff.writeResultNote(.init(nonce: pending?.nonce, kind: "refreshAll", continuation: "", cellularEnabled: false, finished: true, state: "", taskId: "", sequence: 0, boolValue: false, refreshedCount: nil, errorMessage: error.localizedDescription))
            throw error
        }
    }

    /// 在本进程直接跑完整刷新管线，返回成功续签数。任一应用失败
    /// 即整体抛错（与老口返回值口径一致）；名单为空返回 0。
    /// 收尾时发一条与蜂窝工作流同款的成败通知。
    private static func refreshAllApps(nonce: String?) async throws -> Int
    {
        try await DatabaseManager.shared.start()

        // 取名单必须用常驻的主上下文（viewContext），与蜂窝工作流
        // 的 startRefreshPipeline 同一口径：先把已实例化的对象全部
        // 打回 fault，再从库里读当前值，避免管线拿到旧的
        // useMainProfile / 团队；编号为空的残缺记录进管线必死在
        // 证书核对那一步，跳过并逐条留痕。
        let context = DatabaseManager.shared.viewContext
        let installedApps: [InstalledApp] = await context.perform {
            context.refreshAllObjects()
            let fetchedApps = InstalledApp.fetchAppsForRefreshingAll(in: context)
            var usableApps: [InstalledApp] = []
            usableApps.reserveCapacity(fetchedApps.count)
            for app in fetchedApps
            {
                if app.bundleIdentifier.isEmpty
                {
                    debugLog("[RefreshAllAppsWorkflow] Skipping defective installed app record with empty bundleIdentifier (objectID: \(app.objectID.uriRepresentation().absoluteString), name: '\(app.name)', isActive: \(app.isActive))")
                }
                else
                {
                    usableApps.append(app)
                }
            }
            debugLog("[RefreshAllAppsWorkflow] Pipeline app selection: fetched \(fetchedApps.count), usable \(usableApps.count) (\(usableApps.map { $0.bundleIdentifier }))")
            return usableApps
        }

        if installedApps.isEmpty
        {
            postEmptyCompletionNotice(nonce: nonce)
            return 0
        }

        // Snapshot the network now, like RefreshAllAppsIntent does:
        // the pipeline records this refresh with the method, so the
        // history and the Last Refresh header label a workflow
        // renewal correctly. Without it no RefreshAttempt is recorded.
        let method = RefreshMethod.intentMethod(isWifiSatisfied: minimuxer.network.isWifiSatisfied)

        // 持有操作到完成回调为止：操作 → 完成闭包 → box → 操作，
        // AppManager 在回调后释放闭包，环自然断开。
        final class OperationBox
        {
            var operation: BackgroundRefreshAppsOperation?
        }
        let box = OperationBox()

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, Error>) in
            let operation = try? AppManager.shared.backgroundRefresh(installedApps, presentsNotifications: false, method: method) { (result) in
                box.operation = nil
                var noticePosted = false
                do
                {
                    let results = try result.get()

                    // 汇总与蜂窝工作流共用一份口径
                    // （RefreshAttempt.summarize）：成功/失败数、
                    // 第一个失败原因（按 bundle ID 排序取）、最早到期日。
                    let tally = RefreshAttempt.summarize(results: results)
                    postCompletionNotice(tally: tally, nonce: nonce)
                    noticePosted = true

                    // 返回/抛错口径与老口一致：全成功回成功数，
                    // 任一失败抛第一个失败原因。
                    if let firstError = tally.firstError
                    {
                        throw firstError
                    }

                    continuation.resume(returning: tally.succeededCount)
                }
                catch OperationError.noInstalledApps
                {
                    postEmptyCompletionNotice(nonce: nonce)
                    continuation.resume(returning: 0)
                }
                catch
                {
                    if !noticePosted
                    {
                        // result.get() 本身的失败（管线整体没跑成）：
                        // 与蜂窝 catch-all 同款发一条失败通知，再
                        // 照旧抛错。tally 抛出的第一个失败原因也
                        // 经过这个 catch，但它的通知已在上面发过，
                        // 靠标记跳过，不重复发。
                        CellularWorkflowCoordinator.postCompletionNotification(
                            title: "WiFi续签未全部完成",
                            body: "续签失败：\(RenewalNotificationPolicy.truncatedReason(error.localizedDescription))",
                            identifier: Self.completionNoticeIdentifier(nonce: nonce),
                            isFailure: true)
                    }
                    continuation.resume(throwing: error)
                }
            }

            guard let operation else
            {
                // 刷新操作创建不出来时明确抛错，让失败第一时间
                // 带原文回去，绝不让 perform 悬空到超时。
                continuation.resume(throwing: NSError(domain: "SideStore", code: 2, userInfo: [NSLocalizedDescriptionKey: "刷新操作未能启动，请重试；若反复出现请把日志发给开发者。"]))
                return
            }

            operation.ignoresServerNotFoundError = false
            box.operation = operation
        }
    }

    // MARK: - 收尾通知（与蜂窝工作流同款）

    private static func completionNoticeIdentifier(nonce: String?) -> String
    {
        "sidestore-wifi-refresh-completion.\(nonce ?? "shortcut")"
    }

    /// 按汇总发成败通知：文案组装与蜂窝工作流的
    /// pipelineDidFinish 一字对齐（成功带最早到期日、失败带
    /// 第一个原因），只有标题换成 Wi-Fi 的字样。
    private static func postCompletionNotice(tally: (succeededCount: Int, failedCount: Int, firstError: Error?, earliestExpirationDate: Date?), nonce: String?)
    {
        let title: String
        var body: String
        if tally.failedCount == 0
        {
            title = "WiFi续签完成"
            body = "成功 \(tally.succeededCount) 个"
            if let earliestExpiration = tally.earliestExpirationDate
            {
                body += "，新到期 \(RenewalNotificationPolicy.expirationDateText(earliestExpiration))"
            }
        }
        else
        {
            title = "WiFi续签未全部完成"
            body = "成功 \(tally.succeededCount) 个，失败 \(tally.failedCount) 个"
            if let firstFailureReason = tally.firstError?.localizedDescription
            {
                body += "：\(RenewalNotificationPolicy.truncatedReason(firstFailureReason))"
            }
        }
        CellularWorkflowCoordinator.postCompletionNotification(title: title, body: body,
                                                               identifier: completionNoticeIdentifier(nonce: nonce),
                                                               isFailure: tally.failedCount > 0)
    }

    /// 名单为空时的收尾通知，与蜂窝的空名单口径一致。
    private static func postEmptyCompletionNotice(nonce: String?)
    {
        CellularWorkflowCoordinator.postCompletionNotification(title: "WiFi续签完成", body: "没有可刷新的应用",
                                                               identifier: completionNoticeIdentifier(nonce: nonce),
                                                               isFailure: false)
    }
}
