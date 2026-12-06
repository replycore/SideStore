//
//  StepProgressCenter.swift
//  SideStore
//
//  Shared state for the inline step progress bar on the My Apps page.
//  The bar shows what the app is currently doing (download / refresh)
//  as a row of step dots with a progress line through them, plus a
//  prompt pill in the navigation bar. It is driven ONLY by real
//  pipeline transitions — never by a timer — so the steps on screen
//  always match what the pipeline is actually doing.
//
//  Task kinds and their step sequences (user-confirmed, and verified
//  against OperationStepDefinition.swift):
//    download             准备 → 下载 → 签名 → 安装
//      (install pipeline: downloadApp → resignApp → sendApp/installApp)
//    refreshWiFi          准备 → 获取描述文件 → 注入描述文件 → 完成
//    refreshCellularDirect 准备 → 获取描述文件 → 注入描述文件 → 完成
//    refreshCellularJumps 准备 → 获取描述文件 → 关数据 → 注入描述文件 → 开数据 → 完成
//      (refresh pipeline: updateAppCertificate + verifyCertificate →
//       fetchProvisioningProfiles → refreshApp, whose non-batch path
//       is turnOffData → installProvisioningProfiles → turnOnData)
//  There is no resignApp / installApp in a refresh — a refresh only
//  installs new provisioning profiles into the already-installed app,
//  so "签名"/"安装" would be wrong labels there; the real work is
//  fetching profiles (weight 45) + injecting them (weight 39).
//
//  Threading: the pipelines call in from background tasks, so every
//  mutation funnels through the main queue (FIFO, so call order is
//  preserved). Multiple concurrent tasks are kept on a stack; the UI
//  shows the most recently begun one, and finishing one reveals the
//  next instead of hiding the bar while work is still running.
//

import Foundation
import Combine

enum StepProgressKind: Equatable {
    case download
    case refreshWiFi
    case refreshCellularDirect
    case refreshCellularJumps
}

struct StepProgressTask: Equatable {
    let id: UUID
    let kind: StepProgressKind
    /// Base pill text (app name, "WIFI刷新", "蜂窝刷新"). For a jumps
    /// refresh the pill shows a jump hint instead while the data
    /// toggle steps are current (see displayPrompt).
    let basePrompt: String
    let steps: [String]
    var currentStep: Int
    /// Set by finish(_:). The bar keeps showing a finished task's
    /// terminal "完成" step for finishVisibleDelay, then drops it.
    var isFinished: Bool = false

    /// Pill text for the current step. A jumps refresh shows the
    /// operation hint on the two toggle steps, the base prompt
    /// everywhere else.
    var displayPrompt: String {
        guard kind == .refreshCellularJumps else { return basePrompt }
        switch currentStep {
        case 2: return StepProgressCenter.localized("Open Shortcuts to turn off data, then tap top-left to return")
        case 4: return StepProgressCenter.localized("Open Shortcuts to turn on data, then tap top-left to return")
        default: return basePrompt
        }
    }
}

final class StepProgressCenter: ObservableObject {
    static let shared = StepProgressCenter()

    @Published private(set) var currentTask: StepProgressTask?

    private var taskStack: [StepProgressTask] = []
    private var clearWorkItem: DispatchWorkItem?
    /// How long the terminal "完成" step stays visible before the
    /// card disappears (the user asked for it to vanish when done,
    /// but the final step should still be readable for a moment).
    private let finishVisibleDelay: TimeInterval = 1.2

    private init() {}

    // MARK: - Localization

    static func localized(_ key: String) -> String {
        NSLocalizedString(key, tableName: nil, bundle: Bundle(for: StepProgressCenter.self), value: key, comment: "")
    }

    private static func steps(for kind: StepProgressKind) -> [String] {
        switch kind {
        case .download:
            return [localized("Prepare"), localized("Download"), localized("Sign"), localized("Install")]
        case .refreshWiFi, .refreshCellularDirect:
            return [localized("Prepare"), localized("Fetch Profiles"), localized("Inject Profiles"), localized("Done")]
        case .refreshCellularJumps:
            return [localized("Prepare"), localized("Fetch Profiles"), localized("Turn Off Data"),
                    localized("Inject Profiles"), localized("Turn On Data"), localized("Done")]
        }
    }

    // MARK: - Task lifecycle

    /// Start showing a task. Returns a token the caller passes back
    /// to finish(_:). If another task is already showing, the new one
    /// takes over (the UI shows the currently-running one); the
    /// displaced task stays on the stack and reappears when the new
    /// one finishes.
    @discardableResult
    func begin(kind: StepProgressKind, prompt: String) -> UUID {
        let id = UUID()
        let task = StepProgressTask(id: id, kind: kind, basePrompt: prompt,
                                    steps: Self.steps(for: kind), currentStep: 0)
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.clearWorkItem?.cancel()
            self.clearWorkItem = nil
            self.taskStack.append(task)
            self.currentTask = task
        }
        return id
    }

    /// Mark a task finished: show its terminal "完成" step, then hide
    /// the card (revealing the next task on the stack, if any). A
    /// no-op when the token is unknown (e.g. the task was already
    /// replaced and finished).
    func finish(_ id: UUID) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            guard let index = self.taskStack.firstIndex(where: { $0.id == id }) else { return }
            var task = self.taskStack[index]
            task.currentStep = task.steps.count - 1
            task.isFinished = true
            self.taskStack[index] = task
            if self.currentTask?.id == id {
                self.currentTask = task
            }
            self.hideTaskAfterDelay(id)
        }
    }

    /// Re-evaluate the kind of the current refresh task from live state.
    /// The kind is snapshotted when the refresh begins, but the actual
    /// toggle decision is made later (after fetching profiles) and reads
    /// the live override-reachability flag — if the flag flips in between
    /// (cellular route flap), the card and the behaviour disagree (a
    /// 4-step direct card while the refresh actually jumps to Shortcuts,
    /// or a 6-step jumps card whose toggle steps never advance). Callers
    /// at the toggle decision point pass the freshly computed kind; if it
    /// differs, the step sequence is swapped and the current step is
    /// mapped to the equivalent position in the new sequence. A no-op
    /// when there is no current refresh task, the kind is unchanged, or
    /// the task already finished.
    func updateKind(_ kind: StepProgressKind) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, var task = self.currentTask, !task.isFinished else { return }
            switch task.kind {
            case .refreshWiFi, .refreshCellularDirect, .refreshCellularJumps:
                break
            default:
                return
            }
            guard task.kind != kind else { return }
            let mappedStep = Self.mappedStep(from: task.currentStep, oldKind: task.kind, newKind: kind)
            task = StepProgressTask(id: task.id, kind: kind, basePrompt: task.basePrompt,
                                    steps: Self.steps(for: kind), currentStep: mappedStep,
                                    isFinished: task.isFinished)
            self.replaceTopTask(task)
        }
    }

    /// Map a step index between the 4-step (WiFi/direct) and 6-step
    /// (jumps) sequences. Jumps: 0 准备， 1 获取描述文件， 2 关数据，
    /// 3 注入描述文件， 4 开数据， 5 完成. Direct/WiFi: 0 准备，
    /// 1 获取描述文件， 2 注入描述文件， 3 完成. A skipped toggle lands
    /// on the step before it (fetch done, injection not started); a
    /// completed injection lands on 完成.
    private static func mappedStep(from step: Int, oldKind: StepProgressKind, newKind: StepProgressKind) -> Int {
        let oldIsJumps = oldKind == .refreshCellularJumps
        let newIsJumps = newKind == .refreshCellularJumps
        if oldIsJumps == newIsJumps { return step }
        if oldIsJumps {
            // 6 steps -> 4 steps.
            switch step {
            case 0: return 0
            case 1: return 1
            case 2: return 1
            case 3: return 2
            case 4: return 3
            default: return 3
            }
        } else {
            // 4 steps -> 6 steps.
            switch step {
            case 0: return 0
            case 1: return 1
            case 2: return 3
            default: return 5
            }
        }
    }

    /// Mark a task FAILED: unlike finish(_:), do NOT advance to the
    /// terminal step. finish(_:) jumps currentStep to the last step,
    /// so a failed update showed all four download steps orange
    /// (准备 → 下载 → 签名 → 安装) while the toast reported failure —
    /// the card claimed success. fail(_:) leaves currentStep where
    /// the pipeline stopped, so the bar honestly shows the progress
    /// reached (orange up to the failed step, grey after), then
    /// hides after the same delay. Callers that know the outcome
    /// use finish on success and fail on failure.
    func fail(_ id: UUID) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            guard let index = self.taskStack.firstIndex(where: { $0.id == id }) else { return }
            var task = self.taskStack[index]
            task.isFinished = true
            self.taskStack[index] = task
            if self.currentTask?.id == id {
                self.currentTask = task
            }
            self.hideTaskAfterDelay(id)
        }
    }

    /// Shared hide-after-delay for a finished task: drop it after
    /// finishVisibleDelay, revealing the next task on the stack.
    private func hideTaskAfterDelay(_ id: UUID) {
        self.clearWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.taskStack.removeAll { $0.id == id }
            // A finished task displaced by a newer one has already
            // had its moment; drop any finished tasks now on top
            // so the bar cannot get stuck on a finished step.
            while self.taskStack.last?.isFinished == true {
                self.taskStack.removeLast()
            }
            self.currentTask = self.taskStack.last
        }
        self.clearWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + self.finishVisibleDelay, execute: workItem)
    }

    /// Hide immediately, discarding every task. Used only for
    /// cancellation paths that must not leave a stale card behind.
    func clearAll() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.clearWorkItem?.cancel()
            self.clearWorkItem = nil
            self.taskStack.removeAll()
            self.currentTask = nil
        }
    }

    // MARK: - Step transitions (real pipeline transitions only)

    /// Advance the current task from a PipelineStep that just started.
    /// Only the steps that belong to the current task kind move it,
    /// and only forward (a lagging concurrent operation must not drag
    /// the displayed step backwards). The operation filter keeps a
    /// concurrent unrelated operation (e.g. a resign while a download
    /// runs) from hijacking the bar.
    func notePipelineStep(_ step: PipelineStep, for operation: AppOperation) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, var task = self.currentTask else { return }
            // A concurrent unrelated operation (e.g. a resign while a
            // download runs) must not hijack the bar: only an
            // install/update/reinstall drives a download task, and
            // only a refresh drives a refresh task.
            let operationMatchesKind: Bool
            switch task.kind {
            case .download:
                switch operation {
                case .install, .update, .reinstall: operationMatchesKind = true
                default: operationMatchesKind = false
                }
            case .refreshWiFi, .refreshCellularDirect, .refreshCellularJumps:
                if case .refresh = operation { operationMatchesKind = true }
                else { operationMatchesKind = false }
            }
            guard operationMatchesKind else { return }
            let target: Int?
            switch task.kind {
            case .download:
                switch step {
                case .downloadApp: target = 1
                case .resignApp: target = 2
                case .sendApp, .installApp: target = 3
                default: target = nil
                }
            case .refreshWiFi, .refreshCellularDirect:
                switch step {
                case .fetchProvisioningProfiles: target = 1
                case .refreshApp: target = 2
                default: target = nil
                }
            case .refreshCellularJumps:
                switch step {
                case .fetchProvisioningProfiles: target = 1
                // .refreshApp is deliberately NOT mapped here: inside
                // refreshApp the toggle hooks below drive
                // 关数据 → 注入描述文件 → 开数据 in order.
                default: target = nil
                }
            }
            guard let target = target, target > task.currentStep else { return }
            task.currentStep = target
            self.replaceTopTask(task)
        }
    }

    /// The data-off toggle is actually happening (Shortcuts jump or
    /// workflow confirmation). Only a jumps refresh has this step.
    func noteToggleOff() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, var task = self.currentTask,
                  task.kind == .refreshCellularJumps, task.currentStep < 2 else { return }
            task.currentStep = 2
            self.replaceTopTask(task)
        }
    }

    /// Profile injection is starting (after the data-off toggle, in
    /// both the single-app and the batch path). Only a jumps refresh
    /// has this step.
    func noteProfileInjectionStarted() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, var task = self.currentTask,
                  task.kind == .refreshCellularJumps, task.currentStep < 3 else { return }
            task.currentStep = 3
            self.replaceTopTask(task)
        }
    }

    /// The data-on toggle is actually happening. Only a jumps refresh
    /// has this step.
    func noteToggleOn() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, var task = self.currentTask,
                  task.kind == .refreshCellularJumps, task.currentStep < 4 else { return }
            task.currentStep = 4
            self.replaceTopTask(task)
        }
    }

    private func replaceTopTask(_ task: StepProgressTask) {
        if let index = taskStack.firstIndex(where: { $0.id == task.id }) {
            taskStack[index] = task
        }
        if currentTask?.id == task.id {
            currentTask = task
        }
    }
}
