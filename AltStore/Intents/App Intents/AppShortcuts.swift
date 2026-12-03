//
//  AppShortcuts.swift
//  AltStore
//
//  Created by Riley Testut on 8/23/22.
//  Copyright © 2022 Riley Testut. All rights reserved.
//

import AppIntents

@available(iOS 17, tvOS 17, *)
public struct ShortcutsProvider: AppShortcutsProvider
{
    public static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: RefreshAllAppsIntent(),
                    phrases: [
                        "用 \(.applicationName) 刷新应用",
                        "刷新 \(.applicationName) 的应用",
                        "刷新我的 \(.applicationName) 应用",
                        "通过 \(.applicationName) 刷新应用",
                        "Refresh apps with \(.applicationName)",
                    ],
                    shortTitle: "Refresh All Apps",
                    systemImageName: "arrow.triangle.2.circlepath")

        AppShortcut(intent: InstallIPAIntent(),
                    phrases: [
                        "用 \(.applicationName) 安装 IPA",
                        "通过 \(.applicationName) 安装一个 IPA",
                        "Install an IPA with \(.applicationName)",
                    ],
                    shortTitle: "Install IPA",
                    systemImageName: "square.and.arrow.down")

        AppShortcut(intent: RequiresCellularRenewalWorkflowIntent(),
                    phrases: [
                        "用 \(.applicationName) 检查续签网络",
                        "Check renewal network with \(.applicationName)",
                    ],
                    shortTitle: "Check Renewal Network",
                    systemImageName: "network")

        AppShortcut(intent: BeginCellularRenewalWorkflowIntent(),
                    phrases: [
                        "用 \(.applicationName) 开始蜂窝续签",
                        "Begin cellular renewal with \(.applicationName)",
                    ],
                    shortTitle: "Begin Cellular Renewal",
                    systemImageName: "play.circle")

        AppShortcut(intent: ContinueCellularRenewalWorkflowIntent(),
                    phrases: [
                        "用 \(.applicationName) 进行下一步蜂窝续签",
                        "Continue cellular renewal with \(.applicationName)",
                    ],
                    shortTitle: "Continue Cellular Renewal",
                    systemImageName: "forward.end")

        AppShortcut(intent: FinishCellularRenewalWorkflowIntent(),
                    phrases: [
                        "用 \(.applicationName) 结束蜂窝续签",
                        "Finish cellular renewal with \(.applicationName)",
                    ],
                    shortTitle: "Finish Cellular Renewal",
                    systemImageName: "checkmark.circle")
    }
    
    public static var shortcutTileColor: ShortcutTileColor {
        return .teal
    }
}
