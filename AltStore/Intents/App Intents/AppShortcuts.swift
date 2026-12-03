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
                    ],
                    shortTitle: "刷新所有应用",
                    systemImageName: "arrow.triangle.2.circlepath")

        AppShortcut(intent: InstallIPAIntent(),
                    phrases: [
                        "用 \(.applicationName) 安装 IPA",
                        "通过 \(.applicationName) 安装一个 IPA",
                    ],
                    shortTitle: "安装 IPA",
                    systemImageName: "square.and.arrow.down")

        AppShortcut(intent: RequiresCellularRenewalWorkflowIntent(),
                    phrases: [
                        "用 \(.applicationName) 检查续签网络",
                    ],
                    shortTitle: "检查续签网络",
                    systemImageName: "network")

        AppShortcut(intent: BeginCellularRenewalWorkflowIntent(),
                    phrases: [
                        "用 \(.applicationName) 开始蜂窝续签",
                    ],
                    shortTitle: "开始蜂窝续签",
                    systemImageName: "play.circle")

        AppShortcut(intent: ContinueCellularRenewalWorkflowIntent(),
                    phrases: [
                        "用 \(.applicationName) 进行下一步蜂窝续签",
                    ],
                    shortTitle: "下一步蜂窝续签",
                    systemImageName: "forward.end")

        AppShortcut(intent: FinishCellularRenewalWorkflowIntent(),
                    phrases: [
                        "用 \(.applicationName) 结束蜂窝续签",
                    ],
                    shortTitle: "结束蜂窝续签",
                    systemImageName: "checkmark.circle")
    }
    
    public static var shortcutTileColor: ShortcutTileColor {
        return .teal
    }
}
