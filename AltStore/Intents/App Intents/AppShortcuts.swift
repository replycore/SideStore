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
                        "Refresh \(.applicationName)",
                        "Refresh \(.applicationName) apps",
                        "Refresh my \(.applicationName) apps",
                        "Refresh apps with \(.applicationName)",
                    ],
                    shortTitle: "Refresh All Apps",
                    systemImageName: "arrow.triangle.2.circlepath")

        AppShortcut(intent: InstallIPAIntent(),
                    phrases: [
                        "Install IPA with \(.applicationName)",
                        "Install an IPA with \(.applicationName)",
                    ],
                    shortTitle: "Install IPA",
                    systemImageName: "square.and.arrow.down")

        AppShortcut(intent: RequiresCellularRenewalWorkflowIntent(),
                    phrases: [
                        "Check renewal network with \(.applicationName)",
                    ],
                    shortTitle: "检查续签网络",
                    systemImageName: "network")

        AppShortcut(intent: BeginCellularRenewalWorkflowIntent(),
                    phrases: [
                        "Begin cellular renewal with \(.applicationName)",
                    ],
                    shortTitle: "开始蜂窝续签",
                    systemImageName: "play.circle")

        AppShortcut(intent: ContinueCellularRenewalWorkflowIntent(),
                    phrases: [
                        "Next cellular renewal step with \(.applicationName)",
                    ],
                    shortTitle: "下一步蜂窝续签",
                    systemImageName: "forward.end")

        AppShortcut(intent: FinishCellularRenewalWorkflowIntent(),
                    phrases: [
                        "Finish cellular renewal with \(.applicationName)",
                    ],
                    shortTitle: "结束蜂窝续签",
                    systemImageName: "checkmark.circle")
    }
    
    public static var shortcutTileColor: ShortcutTileColor {
        return .teal
    }
}
