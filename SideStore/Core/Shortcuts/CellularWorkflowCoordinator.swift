//
//  CellularWorkflowCoordinator.swift
//  SideStore
//
//  蜂窝续签工作流协调员（阶段 2）：接真续签管线。
//
//  分工：快捷指令当工头，负责按纸条（CellularRenewalWorkflowStep）开关
//  蜂窝数据；协调员是应用侧的账房——建会话、点火真管线、把管线在开关点
//  的期望登记下来并挂起管线、等工头用「下一步」确认、把进展翻译成纸条。
//
//  会话状态落盘（App Group 容器的 CellularWorkflowSession.json），
//  进程被杀后重启能读回对账：若存档会话未结束、但本进程并没有管线在跑，
//  视为已中断，收尾成「已结束」让指令走无条件开蜂窝的兜底路径。
//

import Foundation
import Minimuxer
import Network
import UserNotifications

/// 落盘的会话状态。字段刻意保持简单类型，方便跨进程/跨版本读写。
/// 新增字段带默认值，旧版落盘的会话仍能解码（缺失键时取默认值）。
struct CellularWorkflowSessionState: Codable
{
    /// 接续标识，会话的唯一 ID。
    var continuation: String
    /// 任务标识：会话创建时生成的新 UUID，与 continuation 不同
    /// （continuation 是实体 id 与路由键；taskId 是任务标识，
    /// 用于日志与陈旧任务识别）。
    var taskId: String = ""
    /// 显式阶段名：running / dataOffRequested / dataOnRequested /
    /// succeeded / failed / interrupted；协调员在每次状态变迁时更新。
    var stage: String = "running"
    /// 管线当前期望的蜂窝状态：true = 应该开着，false = 应该关着。
    var desiredCellularEnabled: Bool
    /// 是否正有管线挂起、等指令侧确认已按期望设定完蜂窝。
    var awaitingConfirmation: Bool
    /// 开关请求序号，每登记一次新请求 +1（防旧确认误放新请求）。
    var requestSequence: Int
    /// 已被「下一步」确认到的请求序号。
    var confirmedSequence: Int
    /// 已经通过纸条宣布给快捷指令的请求序号。协议关键：工头总是先按
    /// 上一张纸条设定蜂窝、再调「下一步」——所以某次请求只能在被宣布
    /// 之后的下一次「下一步」里被确认，绝不能在宣布它的同一次里确认。
    var announcedSequence: Int
    /// 管线是否已结束（成功、失败、取消都算结束）。
    var finished: Bool
    /// 结束时的结果摘要，如「成功 3 个，失败 1 个」或错误说明。
    var resultSummary: String?
    /// 最近一次开关确认后的独立核对结果（见 verifyToggle）：
    /// "verified" / "mismatch: …" / "unverified: …"；尚未核对过为 nil。
    var lastToggleVerification: String?
    var createdAt: Date
    var updatedAt: Date
}

/// 管线在开关点等待确认的结果。
enum CellularWorkflowToggleOutcome
{
    /// 指令侧已确认按期望设定完蜂窝，可以继续。
    case confirmed
    /// 等待超时，调用方应回退到旧的打开链接办法。
    case timedOut
    /// 等待期间任务被取消。管理器的方法签名不是 throws（29 处调用点
    /// 都是无 try 的 await，不能改签名），取消以 outcome 形式返回，
    /// 调用方不得据此假装开关成功——管线自身的取消检查会把流程
    /// 带回 PipelineRunner 的收尾路径（那里还会再调一次开数据）。
    case cancelled
    /// 没有活动会话，调用方走原有逻辑。
    case noSession
}

/// 工作流会话正常收尾时要发的本地通知内容（标题+正文，均已拼好）。
private struct CellularWorkflowCompletionNotice
{
    var title: String
    var body: String
}

/// verifyToggle 用的线程安全盒子：NWPathMonitor 的回调跑在它自己的
/// 队列上，读取跑在调用方的 async 上下文。
private final class LatestNetworkPathBox: @unchecked Sendable
{
    private let lock = NSLock()
    private var path: NWPath?
    func set(_ path: NWPath) { self.lock.withLock { self.path = path } }
    func get() -> NWPath? { self.lock.withLock { self.path } }
}

@available(iOS 17.0, tvOS 17.0, *)
final class CellularWorkflowCoordinator: @unchecked Sendable
{
    static let shared = CellularWorkflowCoordinator()

    /// 管线在开关点等待确认的上限。等不到就回退旧办法（打开链接喊
    /// TurnOffData / TurnOnData），绝不无限等——系统后台时间是硬顶。
    static let toggleConfirmationTimeout: TimeInterval = 180

    /// 「下一步」单次调用内，等待管线到达下一个开关点或结束的上限。
    /// 超时就回当前状态的纸条，指令循环会再来问。
    static let continuePollTimeout: TimeInterval = 25

    private let lock = NSLock()
    private var session: CellularWorkflowSessionState?
    private var didLoadSession = false
    /// 本进程是否有一条由 Begin 点火的管线在跑（不落盘，
    /// 进程重启后自然为 false，落盘会话据此判断是否成了孤儿）。
    private var pipelineRunningInThisProcess = false

    private init() {}

    // MARK: - 存档读写

    private var sessionFileURL: URL? {
        let directory = FileManager.default.altstoreSharedDirectory
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        return directory?.appendingPathComponent("CellularWorkflowSession.json")
    }

    /// 必须在 lock 内调用。
    private func loadSessionIfNeededLocked()
    {
        guard !self.didLoadSession else { return }
        self.didLoadSession = true

        guard let url = self.sessionFileURL,
              let data = try? Data(contentsOf: url) else { return }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let saved = try? decoder.decode(CellularWorkflowSessionState.self, from: data)
        {
            self.session = saved
            debugLog("[CellularWorkflow] Loaded persisted session \(saved.continuation) (finished=\(saved.finished), desired=\(saved.desiredCellularEnabled))")
        }
    }

    /// 必须在 lock 内调用。
    private func persistLocked()
    {
        guard let url = self.sessionFileURL else { return }

        guard let session = self.session else {
            try? FileManager.default.removeItem(at: url)
            return
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(session)
        {
            try? data.write(to: url, options: [.atomic])
        }
    }

    /// 必须在 lock 内调用。返回当前会话的快照副本。
    private func snapshotLocked() -> CellularWorkflowSessionState?
    {
        self.loadSessionIfNeededLocked()
        return self.session
    }

    private func makeStep(from state: CellularWorkflowSessionState) -> CellularRenewalWorkflowStep
    {
        return CellularRenewalWorkflowStep(continuation: state.continuation,
                                           cellularEnabled: state.desiredCellularEnabled,
                                           finished: state.finished,
                                           state: state.stage,
                                           taskId: state.taskId,
                                           sequence: state.announcedSequence)
    }

    /// 没有可对账的会话时返回的「已结束」纸条：明确标为 interrupted，
    /// taskId 为空（未知会话没有可信的任务标识），sequence 为 0。
    /// 这就是陈旧/重复 Step 的拒绝形态——不执行开关、不推进会话。
    private static func staleFallbackStep(continuation: String) -> CellularRenewalWorkflowStep
    {
        return CellularRenewalWorkflowStep(continuation: continuation,
                                           cellularEnabled: true,
                                           finished: true,
                                           state: "interrupted",
                                           taskId: "",
                                           sequence: 0)
    }

    // MARK: - 对 intent 的接口

    /// 是否有进行中的（未结束）会话。CellularRefreshManager 的工作流
    /// 分支靠它判断走不走新路；没有会话时一切行为与旧版完全一致。
    var hasActiveSession: Bool {
        return self.lock.withLock {
            guard let session = self.snapshotLocked() else { return false }
            return !session.finished
        }
    }

    /// 实体查询用：按接续标识取该会话当前的纸条形状。
    func step(forContinuation continuation: String) -> CellularRenewalWorkflowStep?
    {
        return self.lock.withLock {
            guard let session = self.snapshotLocked(), session.continuation == continuation else { return nil }
            return self.makeStep(from: session)
        }
    }

    /// Begin：建会话并点火真管线，立即返回首张纸条，绝不等管线干完。
    ///
    /// 重入规则：若已有未结束会话且本进程的管线还活着，返回现有会话的
    /// 纸条，不重复点火；若存档会话已成孤儿（进程被杀过、管线不在了），
    /// 先把它对账收尾为「已中断」，再开新会话。
    func begin() -> CellularRenewalWorkflowStep
    {
        let (step, continuationToStart): (CellularRenewalWorkflowStep, String?) = self.lock.withLock {
            if let existing = self.snapshotLocked(), !existing.finished
            {
                if self.pipelineRunningInThisProcess
                {
                    debugLog("[CellularWorkflow] Begin: resuming existing session \(existing.continuation), not starting pipeline again")
                    var resumed = existing
                    // 若已有开关请求正等宣布，这张恢复纸条就是它的宣布。
                    if resumed.awaitingConfirmation, resumed.requestSequence > resumed.announcedSequence
                    {
                        resumed.announcedSequence = resumed.requestSequence
                        resumed.updatedAt = Date()
                        self.session = resumed
                        self.persistLocked()
                    }
                    return (self.makeStep(from: resumed), nil)
                }
                else
                {
                    debugLog("[CellularWorkflow] Begin: previous session \(existing.continuation) (taskId=\(existing.taskId)) was orphaned (process restarted), closing it as interrupted")
                    var orphaned = existing
                    orphaned.finished = true
                    orphaned.awaitingConfirmation = false
                    orphaned.desiredCellularEnabled = true
                    orphaned.stage = "interrupted"
                    orphaned.resultSummary = "上次会话已中断（应用进程退出）"
                    orphaned.updatedAt = Date()
                    self.session = orphaned
                    self.persistLocked()
                }
            }

            let continuation = UUID().uuidString
            let now = Date()
            let session = CellularWorkflowSessionState(continuation: continuation,
                                                       taskId: UUID().uuidString,
                                                       stage: "running",
                                                       desiredCellularEnabled: true,
                                                       awaitingConfirmation: false,
                                                       requestSequence: 0,
                                                       confirmedSequence: 0,
                                                       announcedSequence: 0,
                                                       finished: false,
                                                       resultSummary: nil,
                                                       createdAt: now,
                                                       updatedAt: now)
            self.session = session
            self.pipelineRunningInThisProcess = true
            self.persistLocked()
            debugLog("[CellularWorkflow] Begin: created session \(continuation) (taskId=\(session.taskId)), starting refresh pipeline")
            return (self.makeStep(from: session), continuation)
        }

        if let continuationToStart
        {
            self.startRefreshPipeline(continuation: continuationToStart)
        }

        return step
    }

    /// Continue：语义是「指令侧已按上一张纸条设定完蜂窝」。
    /// 先确认掉上一张已宣布纸条对应的开关请求（放行管线），再短轮询
    /// 等管线到达下一个开关点（宣布它）或结束，返回新纸条；管线还在
    /// 埋头干活就回当前状态的纸条，指令循环会再来问。会话不存在或
    /// 已成孤儿时返回「已结束」纸条，让指令走无条件开蜂窝收尾。
    func continueSession(continuation: String) async -> CellularRenewalWorkflowStep
    {
        // 第一步：确认上一张已宣布纸条的请求（若它还挂着）。
        // 本次调用稍后要宣布的新请求绝不能在本次里确认——
        // 工头还没按它设定过蜂窝。
        //
        // 校验只认 continuation（快捷指令不传 taskId/sequence，
        // 不能给 Continue 加现有快捷指令不传的 @Parameter）。
        // continuation 对不上当前会话（未知、已结束、或已被新会话
        // 取代）就是陈旧/重复 Step：只记日志并拒绝，不确认任何
        // 开关、不推进会话。
        let confirmation: (exists: Bool, confirmedDesired: Bool?, rejectionReason: String?) = self.lock.withLock {
            guard let session = self.snapshotLocked() else {
                return (exists: false, confirmedDesired: nil, rejectionReason: "no session on record")
            }
            guard session.continuation == continuation else {
                return (exists: false, confirmedDesired: nil, rejectionReason: "continuation mismatch (current session \(session.continuation), taskId=\(session.taskId))")
            }
            guard !session.finished else {
                return (exists: false, confirmedDesired: nil, rejectionReason: "session already finished (taskId=\(session.taskId), stage=\(session.stage))")
            }

            var mutableSession = session
            if mutableSession.awaitingConfirmation,
               mutableSession.requestSequence == mutableSession.announcedSequence
            {
                if mutableSession.confirmedSequence < mutableSession.requestSequence
                {
                    let desired = mutableSession.desiredCellularEnabled
                    mutableSession.confirmedSequence = mutableSession.requestSequence
                    mutableSession.awaitingConfirmation = false
                    // 确认后管线恢复埋头干活，阶段回到 running；
                    // 下一个开关请求登记时再切到 dataOff/dataOnRequested。
                    mutableSession.stage = "running"
                    mutableSession.updatedAt = Date()
                    self.session = mutableSession
                    self.persistLocked()
                    debugLog("[CellularWorkflow] Continue: confirmed toggle request #\(mutableSession.requestSequence) (desired=\(desired)) for session \(continuation)")
                    return (exists: true, confirmedDesired: desired, rejectionReason: nil)
                }
                else
                {
                    debugLog("[CellularWorkflow] Continue: duplicate confirm skipped, toggle request #\(mutableSession.requestSequence) was already confirmed (session \(continuation))")
                }
            }
            return (exists: true, confirmedDesired: nil, rejectionReason: nil)
        }

        guard confirmation.exists else {
            debugLog("[CellularWorkflow] Continue: rejecting Step as stale/duplicate for continuation \(continuation): \(confirmation.rejectionReason ?? "unknown reason")")
            return Self.staleFallbackStep(continuation: continuation)
        }

        // 工头声称已按上一张纸条设定完蜂窝：独立核对一次网络路径
        // 是否真如期望（见 verifyToggle）。只记日志、不阻塞管线：
        // 核对不上只告警，管线自己的回环检查会在真失败时报 InvalidVPN。
        if let desired = confirmation.confirmedDesired
        {
            let outcome = await self.verifyToggle(desired: desired)
            self.lock.withLock {
                if var session = self.snapshotLocked(), session.continuation == continuation, !session.finished
                {
                    session.lastToggleVerification = outcome
                    session.updatedAt = Date()
                    self.session = session
                    self.persistLocked()
                }
            }
            if outcome.hasPrefix("mismatch")
            {
                debugLog("[CellularWorkflow] WARNING: toggle verification mismatch after confirm (desired=\(desired)) for session \(continuation): \(outcome). Pipeline continues; the pipeline's own loopback check will surface a real failure.")
            }
            else
            {
                debugLog("[CellularWorkflow] Toggle verification after confirm (desired=\(desired)) for session \(continuation): \(outcome)")
            }
        }

        // 孤儿会话：管线不在本进程（进程被杀过），对账为已中断。
        let isOrphaned: Bool = self.lock.withLock {
            guard let session = self.snapshotLocked(), session.continuation == continuation else { return true }
            return !session.finished && !self.pipelineRunningInThisProcess
        }
        if isOrphaned
        {
            let closed: CellularWorkflowSessionState? = self.lock.withLock {
                if var session = self.snapshotLocked(), session.continuation == continuation, !session.finished
                {
                    debugLog("[CellularWorkflow] Continue: session \(continuation) (taskId=\(session.taskId)) was orphaned, closing it as interrupted")
                    session.finished = true
                    session.awaitingConfirmation = false
                    session.desiredCellularEnabled = true
                    session.stage = "interrupted"
                    session.resultSummary = "会话已中断（应用进程退出）"
                    session.updatedAt = Date()
                    self.session = session
                    self.persistLocked()
                    return session
                }
                return self.snapshotLocked()
            }
            debugLog("[CellularWorkflow] Continue: session \(continuation) was orphaned, reporting finished")
            if let closed, closed.continuation == continuation
            {
                return self.makeStep(from: closed)
            }
            return Self.staleFallbackStep(continuation: continuation)
        }

        // 短轮询：等新开关请求出现（宣布它）或管线结束。
        let deadline = Date().addingTimeInterval(Self.continuePollTimeout)
        while Date() < deadline
        {
            let announced: CellularWorkflowSessionState? = self.lock.withLock {
                guard var current = self.snapshotLocked(), current.continuation == continuation else { return nil }
                if !current.finished,
                   current.awaitingConfirmation,
                   current.requestSequence > current.announcedSequence
                {
                    current.announcedSequence = current.requestSequence
                    current.updatedAt = Date()
                    self.session = current
                    self.persistLocked()
                    debugLog("[CellularWorkflow] Continue: announcing toggle request #\(current.requestSequence) (desired=\(current.desiredCellularEnabled)) for session \(continuation)")
                }
                return current
            }
            guard let current = announced else {
                return Self.staleFallbackStep(continuation: continuation)
            }
            if current.finished
            {
                debugLog("[CellularWorkflow] Continue: session \(continuation) finished (\(current.resultSummary ?? "无摘要"))")
                return self.makeStep(from: current)
            }
            if current.awaitingConfirmation, current.requestSequence <= current.announcedSequence
            {
                // 新请求已被本次轮询宣布，纸条交给工头，它设定完后
                // 下一次 Continue 才会确认这条请求。
                return self.makeStep(from: current)
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }

        // 轮询超时：管线还在干活，回当前状态，指令会再来问。
        let current: CellularWorkflowSessionState? = self.lock.withLock { self.snapshotLocked() }
        guard let current, current.continuation == continuation else {
            return Self.staleFallbackStep(continuation: continuation)
        }
        debugLog("[CellularWorkflow] Continue: poll timed out for session \(continuation), returning current state (desired=\(current.desiredCellularEnabled), finished=\(current.finished))")
        return self.makeStep(from: current)
    }

    /// Finish：收尾确认。会话已结束 → 清掉存档、返回 true；
    /// 管线还在跑 → 不强杀、保留会话、返回 false；会话不存在 → false。
    @discardableResult
    func finishSession(continuation: String) -> Bool
    {
        return self.lock.withLock {
            guard let session = self.snapshotLocked(), session.continuation == continuation else {
                debugLog("[CellularWorkflow] Finish: unknown session \(continuation)")
                return false
            }

            guard session.finished else {
                debugLog("[CellularWorkflow] Finish: session \(continuation) still running, keeping session")
                return false
            }

            debugLog("[CellularWorkflow] Finish: session \(continuation) confirmed finished (\(session.resultSummary ?? "无摘要")), clearing archive")
            self.session = nil
            self.persistLocked()
            return true
        }
    }

    // MARK: - 对管线（CellularRefreshManager）的接口

    /// Silent direct refresh: the pipeline reached a toggle point with
    /// Silent Cellular Refresh ON, so no data toggle will ever be
    /// requested for this session. Record that in the session (stage
    /// "directRefresh") so the Step slip reflects it instead of waiting
    /// for a toggle request that will never come, and so the session is
    /// not mistaken for one stalled at a toggle. The pipeline itself
    /// proceeds directly (it never calls requestToggleAndWait under
    /// Silent); this only makes the session state truthful. Idempotent:
    /// only the "running" stage is advanced (a toggle already requested,
    /// or a finished session, is left alone). Called from
    /// CellularRefreshManager when a toggle point is skipped for Silent
    /// while a session is active. Does not touch the non-Silent path.
    func noteSilentDirectRefresh() {
        self.lock.withLock {
            guard var session = self.snapshotLocked(), !session.finished else { return }
            guard session.stage == "running" else { return }
            session.stage = "directRefresh"
            session.updatedAt = Date()
            self.session = session
            self.persistLocked()
            debugLog("[CellularWorkflow] Silent mode: refresh proceeding directly, no data toggle will be requested for session \(session.continuation)")
        }
    }

    /// 管线在开关点调用：登记期望状态并挂起，直到 Continue 确认、
    /// 超时或任务被取消。轮询检查，取消靠 Task.sleep 自然感知。
    func requestToggleAndWait(desired: Bool) async -> CellularWorkflowToggleOutcome
    {
        let request: (continuation: String, sequence: Int)? = self.lock.withLock {
            guard var session = self.snapshotLocked(), !session.finished else { return nil }
            session.desiredCellularEnabled = desired
            session.requestSequence += 1
            session.awaitingConfirmation = true
            // 登记开关请求即切阶段：纸条上的 state 告诉工头正在等
            // 哪种设定被确认。
            session.stage = desired ? "dataOnRequested" : "dataOffRequested"
            session.updatedAt = Date()
            self.session = session
            self.persistLocked()
            return (session.continuation, session.requestSequence)
        }

        guard let request else { return .noSession }

        debugLog("[CellularWorkflow] Toggle requested #\(request.sequence): desiredCellularEnabled=\(desired), pipeline suspending until confirmation (timeout \(Self.toggleConfirmationTimeout)s)")

        let deadline = Date().addingTimeInterval(Self.toggleConfirmationTimeout)
        while Date() < deadline
        {
            do
            {
                try await Task.sleep(nanoseconds: 200_000_000)
            }
            catch
            {
                // 被取消：撤销本次挂起登记，立即返回，不假装成功。
                // 请求已撤下、管线走回退路径，阶段回到 running。
                self.lock.withLock {
                    if var session = self.snapshotLocked(),
                       session.continuation == request.continuation,
                       session.requestSequence == request.sequence
                    {
                        session.awaitingConfirmation = false
                        session.stage = "running"
                        session.updatedAt = Date()
                        self.session = session
                        self.persistLocked()
                    }
                }
                debugLog("[CellularWorkflow] Toggle wait #\(request.sequence) cancelled")
                return .cancelled
            }

            let state: (confirmed: Bool, gone: Bool) = self.lock.withLock {
                guard let session = self.snapshotLocked(), session.continuation == request.continuation else { return (false, true) }
                if session.finished { return (true, false) }
                return (session.confirmedSequence >= request.sequence, false)
            }
            if state.gone
            {
                debugLog("[CellularWorkflow] Toggle wait #\(request.sequence): session gone, letting pipeline proceed")
                return .confirmed
            }
            if state.confirmed
            {
                debugLog("[CellularWorkflow] Toggle request #\(request.sequence) confirmed, pipeline resuming")
                return .confirmed
            }
        }

        // 超时：撤下挂起标记，免得迟到的确认误放已经回退旧办法的管线。
        // 请求已撤下，阶段回到 running。
        self.lock.withLock {
            if var session = self.snapshotLocked(),
               session.continuation == request.continuation,
               session.requestSequence == request.sequence
            {
                session.awaitingConfirmation = false
                session.stage = "running"
                session.updatedAt = Date()
                self.session = session
                self.persistLocked()
            }
        }
        debugLog("[CellularWorkflow] Toggle request #\(request.sequence) timed out waiting for confirmation")
        return .timedOut
    }

    // MARK: - 管线点火与收尾

    /// 照 RefreshAllAppsIntent 的路径点火：detached 任务里启动
    /// backgroundRefresh，立即返回不等完；完成回调里给会话写结束与摘要。
    private func startRefreshPipeline(continuation: String)
    {
        Task.detached { [weak self] in
            do
            {
                try await DatabaseManager.shared.start()

                // 取名单必须用常驻的主上下文（viewContext），不能用
                // 一次性的 newBackgroundContext()：旧写法取完名单递给
                // 管线后，那个临时上下文随即失活，管线在自己的上下文
                // 里再读那条记录时 bundleIdentifier 读成空串，管线对
                // "" 死在证书核对那一步（326 二合一真机日志同轮实证：
                // 本处选取日志打印 usable ["com.kdt.livecontainer"]，
                // 一秒后管线打印 refresh() called for apps: [""]）。
                // viewContext 与应用内「刷新全部」
                // （MyAppsViewController.refreshAllApps）同一口径，随
                // 进程常驻，管线全程读它取到的记录都有效。取名单与
                // 过滤都在 context.perform 里做完再交出去。
                let context = DatabaseManager.shared.viewContext
                let installedApps: [InstalledApp] = await context.perform {
                    // 与 RefreshAllAppsIntent 同理：本进程的 viewContext
                    // 是常驻的，已实例化的对象不会自动跟上主应用进程对
                    // 数据库的改动。先把已实例化的对象全部打回 fault，
                    // 后面的取名单再从库里读当前值，避免管线拿到旧的
                    // useMainProfile / 团队。这只是便宜的一层，管线
                    // 自己的重取（PipelineRunner）才是治本的。
                    context.refreshAllObjects()
                    let fetchedApps = InstalledApp.fetchAppsForRefreshingAll(in: context)

                    // 工作流路径自己的选应用过滤（只这一条路，共用的
                    // fetchAppsForRefreshingAll 与应用内「刷新全部」不动）：
                    // 编号为空的残缺记录进管线必死在证书核对那一步——325
                    // 二合一真机日志实锤，Begin 点火的管线捞到一条
                    // bundleIdentifier 为 "" 的记录，VerifyCertificate 对
                    // ''（installedAppSerial 为 nil）失败，管线死在开关点
                    // 之前，整批陪葬。这类记录在任何路径上都不可能续签
                    // 成功，跳过并逐条留痕，剩下的照常点火；全是残缺记录
                    // 时不点火，会话直接以「没有可刷新的应用」收尾。
                    var usableApps: [InstalledApp] = []
                    usableApps.reserveCapacity(fetchedApps.count)
                    for app in fetchedApps
                    {
                        if app.bundleIdentifier.isEmpty
                        {
                            debugLog("[CellularWorkflow] Skipping defective installed app record with empty bundleIdentifier (objectID: \(app.objectID.uriRepresentation().absoluteString), name: '\(app.name)', isActive: \(app.isActive))")
                        }
                        else
                        {
                            usableApps.append(app)
                        }
                    }
                    debugLog("[CellularWorkflow] Pipeline app selection for session \(continuation): fetched \(fetchedApps.count), usable \(usableApps.count) (\(usableApps.map { $0.bundleIdentifier }))")
                    return usableApps
                }

                guard !installedApps.isEmpty else
                {
                    debugLog("[CellularWorkflow] Pipeline not started for session \(continuation): no usable apps after filtering")
                    self?.markFinished(continuation: continuation,
                                       summary: "没有可刷新的应用",
                                       notice: CellularWorkflowCompletionNotice(title: "蜂窝续签完成", body: "没有可刷新的应用"),
                                       succeeded: 0, failed: 0, pipelineFailed: false)
                    return
                }

                // Snapshot the network now, like RefreshAllAppsIntent
                // does: the pipeline records this refresh with the
                // method, so the history and the Last Refresh header
                // label a workflow renewal correctly.
                let method = RefreshMethod.intentMethod(isWifiSatisfied: minimuxer.network.isWifiSatisfied)

                let operation = try AppManager.shared.backgroundRefresh(installedApps, presentsNotifications: false, method: method) { result in
                    self?.pipelineDidFinish(continuation: continuation, result: result)
                }
                _ = operation
                debugLog("[CellularWorkflow] Pipeline started for session \(continuation) (\(installedApps.count) app(s))")
            }
            catch
            {
                debugLog("[CellularWorkflow] Pipeline failed to start for session \(continuation): \(error.localizedDescription)")
                self?.markFinished(continuation: continuation,
                                   summary: "续签启动失败：\(error.localizedDescription)",
                                   notice: CellularWorkflowCompletionNotice(title: "蜂窝续签未全部完成", body: "续签启动失败：\(Self.truncatedReason(error.localizedDescription))"),
                                   succeeded: 0, failed: 0, pipelineFailed: true)
            }
        }
    }

    private func pipelineDidFinish(continuation: String, result: Result<[String: Result<InstalledApp, Error>], Error>)
    {
        do
        {
            let results = try result.get()

            var succeeded = 0
            var failed = 0
            var firstFailureReason: String?
            var earliestExpiration: Date?
            // 按 bundle ID 排序遍历，让「第一个失败原因」每次取到的是同一条。
            for (_, appResult) in results.sorted(by: { $0.key < $1.key })
            {
                switch appResult
                {
                case .success(let app):
                    succeeded += 1
                    // 新到期日取成功应用里最早的那个——最先到期的
                    // 才是用户真正要盯的期限。对象在它自己的
                    // context 里读，避免跨线程碰托管对象。
                    var expiration: Date?
                    if let context = app.managedObjectContext
                    {
                        context.performAndWait { expiration = app.expirationDate }
                    }
                    if let expiration, earliestExpiration == nil || expiration < earliestExpiration!
                    {
                        earliestExpiration = expiration
                    }
                case .failure(let error):
                    failed += 1
                    if firstFailureReason == nil
                    {
                        firstFailureReason = error.localizedDescription
                    }
                }
            }

            let notice: CellularWorkflowCompletionNotice
            if failed == 0
            {
                var body = "成功 \(succeeded) 个"
                if let earliestExpiration
                {
                    body += "，新到期 \(Self.expirationDateText(earliestExpiration))"
                }
                notice = CellularWorkflowCompletionNotice(title: "蜂窝续签完成", body: body)
            }
            else
            {
                var body = "成功 \(succeeded) 个，失败 \(failed) 个"
                if let firstFailureReason
                {
                    body += "：\(Self.truncatedReason(firstFailureReason))"
                }
                notice = CellularWorkflowCompletionNotice(title: "蜂窝续签未全部完成", body: body)
            }
            self.markFinished(continuation: continuation, summary: "成功 \(succeeded) 个，失败 \(failed) 个", notice: notice, succeeded: succeeded, failed: failed, pipelineFailed: false)
        }
        catch OperationError.noInstalledApps
        {
            self.markFinished(continuation: continuation,
                              summary: "没有可刷新的应用",
                              notice: CellularWorkflowCompletionNotice(title: "蜂窝续签完成", body: "没有可刷新的应用"),
                              succeeded: 0, failed: 0, pipelineFailed: false)
        }
        catch
        {
            self.markFinished(continuation: continuation,
                              summary: "续签失败：\(error.localizedDescription)",
                              notice: CellularWorkflowCompletionNotice(title: "蜂窝续签未全部完成", body: "续签失败：\(Self.truncatedReason(error.localizedDescription))"),
                              succeeded: 0, failed: 0, pipelineFailed: true)
        }
    }

    /// 会话收尾的唯一入口（管线真跑完才走这里）：写结束状态与摘要，
    /// 然后发成败通知。注意 begin()/continueSession() 里的孤儿对账
    /// 收尾不走这个方法——那种「进程被杀、上次会话已中断」的对账
    /// 不是用户主动跑完的一次续签，不发通知，免得用户收到莫名其妙
    /// 的提醒。
    ///
    /// succeeded / failed / pipelineFailed 只用来判定续签通知总开关
    /// 与方式（见 RenewalNotificationPolicy）：通知文案本身不改。
    /// “没有可刷新的应用”算既不成功也不失败（pipelineFailed false），
    /// “仅失败时通知”下不发；管线级失败（启动失败 / 整批抛错）
    /// 算失败，两种方式下都发（只要总开关开着）。
    private func markFinished(continuation: String, summary: String, notice: CellularWorkflowCompletionNotice?, succeeded: Int, failed: Int, pipelineFailed: Bool)
    {
        let didFinish: Bool = self.lock.withLock {
            self.pipelineRunningInThisProcess = false
            guard var session = self.snapshotLocked(), session.continuation == continuation, !session.finished else { return false }
            session.finished = true
            session.awaitingConfirmation = false
            // 结束时纸条上的期望状态一律是「开着」，与指令侧
            // 「结束前无条件开蜂窝」的收尾相配合。
            session.desiredCellularEnabled = true
            // 终态阶段：无失败且管线未整体失败为 succeeded，
            // 否则为 failed（「没有可刷新的应用」算 succeeded）。
            session.stage = (failed == 0 && !pipelineFailed) ? "succeeded" : "failed"
            session.resultSummary = summary
            session.updatedAt = Date()
            self.session = session
            self.persistLocked()
            if let verification = session.lastToggleVerification, verification.hasPrefix("mismatch")
            {
                debugLog("[CellularWorkflow] Session \(continuation) finished: \(summary) (note: toggle verification had reported a mismatch: \(verification))")
            }
            else
            {
                debugLog("[CellularWorkflow] Session \(continuation) finished: \(summary)")
            }
            return true
        }

        // 状态落盘之后再发通知：只有本次调用真正把会话收尾的
        // 才发，重复收尾不会重复发。
        if didFinish, let notice
        {
            Self.postCompletionNotification(title: notice.title, body: notice.body,
                                            identifier: "\(Self.completionNotificationIDPrefix).\(continuation)",
                                            isFailure: failed > 0 || pipelineFailed)
        }
    }

    // MARK: - 开关确认的独立核对

    /// 工头声称已按纸条设定完蜂窝后，独立读一次实时网络路径核对
    /// 是否真如期望。只核对、不阻塞：返回 "verified" /
    /// "mismatch: …" / "unverified: …"，调用方只记日志。
    ///
    /// 可行性与限度：公开的 minimuxer 网络接口只有 isWifiSatisfied
    /// 等布尔值，没有蜂窝路径读数，所以这里直接用系统 NWPathMonitor
    /// 读当前路径（不碰 minimuxer 子模块）。核对口径：
    /// - 期望关（desired=false）：路径不用蜂窝 = verified；
    ///   还在用蜂窝 = mismatch（明确不符才告警）。
    /// - 期望开（desired=true）：路径在用蜂窝 = verified；
    ///   不在用蜂窝 = unverified，绝不判 mismatch——无蜂窝覆盖、
    ///   或 Wi-Fi 正生效时路径本来就可能不用蜂窝。
    /// 路径监视是异步更新的：等到第一次路径回调、再多等 1 秒让
    /// 后续更新落地才下结论（总上限约 5 秒）；等不到回调就用
    /// currentPath，仍读不到则记 unverified。核对不上绝不让管线
    /// 无限等——管线自己的回环检查会在真失败时报 InvalidVPN。
    private func verifyToggle(desired: Bool) async -> String
    {
        let monitor = NWPathMonitor()
        let queue = DispatchQueue(label: "cellular-workflow-toggle-verify")
        let latestBox = LatestNetworkPathBox()
        monitor.pathUpdateHandler = { path in latestBox.set(path) }
        monitor.start(queue: queue)
        defer { monitor.cancel() }

        // 等第一次路径回调（上限 4 秒），再多等 1 秒让后续更新落地。
        var waited: TimeInterval = 0
        while latestBox.get() == nil, waited < 4
        {
            try? await Task.sleep(nanoseconds: 200_000_000)
            waited += 0.2
        }
        try? await Task.sleep(nanoseconds: 1_000_000_000)

        // currentPath 总有值：等不到回调也按当前路径下结论。
        let path = latestBox.get() ?? monitor.currentPath
        guard path.status == .satisfied else {
            return "unverified: network path not satisfied (status \(path.status))"
        }

        let usesCellular = path.usesInterfaceType(.cellular)
        if !desired
        {
            return usesCellular
                ? "mismatch: path still uses cellular after data-off toggle"
                : "verified: path does not use cellular"
        }
        if usesCellular
        {
            return "verified: path uses cellular"
        }
        if path.usesInterfaceType(.wifi)
        {
            return "unverified: Wi-Fi active, path may prefer Wi-Fi over cellular"
        }
        return "unverified: path does not use cellular (no coverage, or Wi-Fi preferred)"
    }

    // MARK: - 成败通知

    private static let completionNotificationIDPrefix = "sidestore-cellular-workflow-completion"

    /// Category marking a renewal completion notification. LC's AppDelegate
    /// watches for this category: tapping such a notification opens the
    /// built-in SideStore guest instead of the LC app list. The userInfo
    /// flag carries the same meaning for robustness.
    static let renewalNotificationCategory = "sidestore-renewal"

    /// 投递一份成败通知（标题/正文/标识由调用方组装好）。
    /// 开始 Wi-Fi 续签的收尾通知共用这条投递路。先过续签通知
    /// 总开关与方式（设置 → 续签通知）：开关关 → 不发；“仅失败
    /// 时通知” → 全部成功不发。isFailure 为真时按一次失败计入
    /// 判定（失败数 1、管线级失败），与蜂窝收尾原先按
    /// (succeeded, failed, pipelineFailed) 判定的结果一致。
    /// 授权请求由 AppDelegate 统一做，这里不新造授权逻辑：
    /// 先查授权状态，没授权就只打日志静默跳过，绝不让会话
    /// 收尾因为通知失败而报错。
    static func postCompletionNotification(title: String, body: String, identifier: String, isFailure: Bool)
    {
        guard RenewalNotificationPolicy.shouldPost(succeeded: isFailure ? 0 : 1, failed: isFailure ? 1 : 0, pipelineFailed: isFailure) else
        {
            debugLog("[CellularWorkflow] Completion notification skipped (\(identifier)): renewal notifications disabled, or success-only mode with no failures (isFailure=\(isFailure))")
            return
        }

        #if !os(tvOS)
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus
            {
            case .authorized, .provisional, .ephemeral:
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = body
                content.sound = .default
                // Tapping this notification opens the built-in SideStore
                // guest (LC's AppDelegate watches the category); without
                // it iOS just opens the LC app list.
                content.categoryIdentifier = Self.renewalNotificationCategory
                content.userInfo = ["openSideStore": true]

                let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
                center.add(request) { error in
                    if let error
                    {
                        debugLog("[CellularWorkflow] Failed to post completion notification (\(identifier)): \(error.localizedDescription)")
                    }
                }
            default:
                debugLog("[CellularWorkflow] Completion notification skipped (\(identifier)): notifications not authorized (status \(settings.authorizationStatus.rawValue))")
            }
        }
        #endif
    }

    /// 失败原因只取第一行并截到一句话的长度，通知正文不铺长文。
    private static func truncatedReason(_ text: String) -> String
    {
        let firstLine = text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? text
        let limit = 60
        guard firstLine.count > limit else { return firstLine }
        return String(firstLine.prefix(limit)) + "…"
    }

    private static func expirationDateText(_ date: Date) -> String
    {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日"
        return formatter.string(from: date)
    }
}
