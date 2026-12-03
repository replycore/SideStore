//
//  RenewalNotificationSettings.swift
//  AltStore
//
//  续签通知总开关与方式：WiFi 续签完成通知
//  （BackgroundRefreshAppsOperation）与蜂窝续签完成通知
//  （CellularWorkflowCoordinator）共用同一口径。
//  开关默认开；方式默认“成功和失败都通知”，也可只在失败时通知。
//  持久化走 UserDefaults.standard，与蜂窝续签开关同一机制，
//  应用内与快捷指令（同进程）都能读到。
//

import Foundation

/// 续签通知方式。
enum RenewalNotificationMode: String, CaseIterable, Sendable
{
    /// 成功和失败都通知。
    case all
    /// 仅失败时通知（全部成功不发通知）。
    case failuresOnly

    var displayName: String {
        switch self {
        case .all: return "成功和失败都通知"
        case .failuresOnly: return "仅失败时通知"
        }
    }
}

/// 续签完成通知的开关与方式判定。两条通知路径共用：
///
/// - WiFi：BackgroundRefreshAppsOperation.scheduleFinishedRefreshingNotification
/// - 蜂窝：CellularWorkflowCoordinator.postCompletionNotification
enum RenewalNotificationPolicy
{
    /// 总开关，默认开（UserDefaults 里没写过时也视为开，见
    /// UserDefaults.isRenewalNotificationEnabled）。
    static var isEnabled: Bool {
        UserDefaults.standard.isRenewalNotificationEnabled
    }

    static var mode: RenewalNotificationMode {
        UserDefaults.standard.renewalNotificationMode
    }

    /// 这次续签要不要发通知。
    ///
    /// - succeeded / failed：本次成功 / 失败的应用数。
    /// - pipelineFailed：整条管线级失败（还没到按应用计数那一步就
    ///   失败，如启动失败），一律算失败。
    ///
    /// 开关关 → 一律不发；方式为“仅失败” → 全部成功不发，
    /// 有 ≥1 个失败或管线级失败才发。
    static func shouldPost(succeeded: Int, failed: Int, pipelineFailed: Bool) -> Bool
    {
        guard Self.isEnabled else { return false }
        switch Self.mode {
        case .all:
            return true
        case .failuresOnly:
            return failed > 0 || pipelineFailed
        }
    }

    /// 通知里的到期日写法，与蜂窝通知同一格式（“M月d日”，如 12月11日）。
    static func expirationDateText(_ date: Date) -> String
    {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日"
        return formatter.string(from: date)
    }

    /// 失败原因只取第一行并截到一句话的长度，通知正文不铺长文。
    /// 与蜂窝通知的截断口径一致。
    static func truncatedReason(_ text: String) -> String
    {
        let firstLine = text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? text
        let limit = 60
        guard firstLine.count > limit else { return firstLine }
        return String(firstLine.prefix(limit)) + "…"
    }
}
