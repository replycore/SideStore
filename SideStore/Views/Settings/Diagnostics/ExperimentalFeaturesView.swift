//
//  ExperimentalFeaturesView.swift
//  SideStore
//
//  Created by Magesh K on 8/2/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import SwiftUI

struct ExperimentalFeaturesView: View {
    @State private var isMinimuxerBackendHotswapEnabled: Bool = UserDefaults.standard.isMinimuxerBackendHotswapEnabled
    @State private var useSwiftUISettings: Bool = UserDefaults.standard.useSwiftUISettings

    var body: some View {
        List {
            Section {
                if #available(iOS 26.0, *) {
                    NavigationLink(destination: WirelessPairView()) {
                        Text("Wireless Pairing")
                    }
                }

                NavigationLink(destination: CacheManagementView()) {
                    Text("Cache Management")
                }
            } header: {
                Text("STANDALONE FEATURES")
            }

            Section {
                Toggle("Enable Minimuxer Backend Hotswap", isOn: Binding(
                    get: { isMinimuxerBackendHotswapEnabled },
                    set: { newValue in
                        isMinimuxerBackendHotswapEnabled = newValue
                        UserDefaults.standard.isMinimuxerBackendHotswapEnabled = newValue
                    }
                ))
            } header: {
                Text("MINIMUXER")
            }

            Section {
                Toggle("Use New Settings Page", isOn: Binding(
                    get: { useSwiftUISettings },
                    set: { newValue in
                        useSwiftUISettings = newValue
                        UserDefaults.standard.useSwiftUISettings = newValue
                        TabBarController.refreshSettingsTabFromPreference()
                    }
                ))
            } header: {
                Text("INTERFACE")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Experimental Features")
        #if !os(tvOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
    }
}
