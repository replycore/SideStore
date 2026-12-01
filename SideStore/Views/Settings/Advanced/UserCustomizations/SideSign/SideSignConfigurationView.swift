//
//  SideSignConfigurationView.swift
//  SideStore
//
//  Created by Magesh K on 11/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import SwiftUI
import UniformTypeIdentifiers
import SideSign

@MainActor
class SideSignConfigurationViewModel: ObservableObject {
    @Published var grandSlamService: String = ""
    @Published var grandSlamHeaderVersion: String = ""
    @Published var grandSlamAuthApp: String = ""
    @Published var grandSlamUserAgent: String = ""

    @Published var appleAuthAppIDKey: String = ""
    @Published var appleAuthUserAgent: String = ""

    @Published var developerServicesClientID: String = ""
    @Published var developerServicesProtocolVersion: String = ""
    @Published var developerServicesServicesProtocolVersion: String = ""
    @Published var developerServicesUserAgent: String = ""

    @Published var isLoading: Bool = false
    @Published var viewMode: Int = 0 // 0 = Interactive, 1 = Raw JSON
    @Published var rawEditableJSON: String = ""

    init() {
        Task {
            await loadData()
        }
    }

    func loadData() async {
        let headers = await SideSignConfigManager.shared.loadConfig()
        applyHeadersToState(headers)
        updateRawEditableJSON()
    }

    private func applyHeadersToState(_ headers: SideSignHeaders) {
        grandSlamService = headers.grandSlam.service
        grandSlamHeaderVersion = headers.grandSlam.headerVersion
        grandSlamAuthApp = headers.grandSlam.authApp
        grandSlamUserAgent = headers.grandSlam.userAgent

        appleAuthAppIDKey = headers.appleAuth.appIDKey
        appleAuthUserAgent = headers.appleAuth.userAgent

        developerServicesClientID = headers.developerServices.clientID
        developerServicesProtocolVersion = headers.developerServices.protocolVersion
        developerServicesServicesProtocolVersion = headers.developerServices.servicesProtocolVersion
        developerServicesUserAgent = headers.developerServices.userAgent
    }

    private func buildHeadersFromState() -> SideSignHeaders {
        SideSignHeaders(
            grandSlam: SideSignHeaders.GrandSlam(
                service: grandSlamService.isEmpty ? Constants.GrandSlam.service : grandSlamService,
                headerVersion: grandSlamHeaderVersion.isEmpty ? Constants.GrandSlam.headerVersion : grandSlamHeaderVersion,
                authApp: grandSlamAuthApp.isEmpty ? Constants.GrandSlam.authApp : grandSlamAuthApp,
                userAgent: grandSlamUserAgent.isEmpty ? Constants.GrandSlam.userAgent : grandSlamUserAgent
            ),
            appleAuth: SideSignHeaders.AppleAuth(
                appIDKey: appleAuthAppIDKey.isEmpty ? Constants.AppleAuth.appIDKey : appleAuthAppIDKey,
                userAgent: appleAuthUserAgent.isEmpty ? Constants.AppleAuth.userAgent : appleAuthUserAgent
            ),
            developerServices: SideSignHeaders.DeveloperServices(
                clientID: developerServicesClientID.isEmpty ? Constants.DeveloperServices.clientID : developerServicesClientID,
                protocolVersion: developerServicesProtocolVersion.isEmpty ? Constants.DeveloperServices.protocolVersion : developerServicesProtocolVersion,
                servicesProtocolVersion: developerServicesServicesProtocolVersion.isEmpty ? Constants.DeveloperServices.servicesProtocolVersion : developerServicesServicesProtocolVersion,
                userAgent: developerServicesUserAgent.isEmpty ? Constants.DeveloperServices.userAgent : developerServicesUserAgent
            )
        )
    }

    func updateRawEditableJSON() {
        let headers = buildHeadersFromState()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(headers),
           let str = String(data: data, encoding: .utf8) {
            rawEditableJSON = str
        }
    }

    func save() async {
        let headers = buildHeadersFromState()
        await SideSignConfigManager.shared.saveConfig(headers)
        updateRawEditableJSON()
        showToast(text: "Saved SideSign headers successfully.")
    }

    func saveRawJSON() async {
        guard let data = rawEditableJSON.data(using: .utf8) else {
            showToast(text: "Encoding Failed", detailText: "Unable to encode JSON as UTF-8.")
            return
        }

        do {
            let headers = try JSONDecoder().decode(SideSignHeaders.self, from: data)
            applyHeadersToState(headers)
            await SideSignConfigManager.shared.saveConfig(headers)
            showToast(text: "SideSign JSON configuration saved successfully!")
        } catch {
            showToast(text: "Invalid JSON Structure", error: error)
        }
    }

    func reset() async {
        let headers = SideSignConfigManager.shared.resetToDefaults()
        applyHeadersToState(headers)
        updateRawEditableJSON()
        showToast(text: "Reset to default SideSign configuration.")
    }

    func importJSON(url: URL) async {
        isLoading = true
        defer { isLoading = false }

        do {
            let gotAccess = url.startAccessingSecurityScopedResource()
            defer {
                if gotAccess {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            let headers = try await SideSignConfigManager.shared.importFromFile(url: url)
            applyHeadersToState(headers)
            updateRawEditableJSON()
            showToast(text: "Imported successfully", detailText: url.lastPathComponent)
        } catch {
            showToast(text: "Import Failed", error: error)
        }
    }

    func exportJSON() async -> URL? {
        guard let data = await SideSignConfigManager.shared.exportConfigData() else { return nil }
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("sidesign-config.json")
        do {
            try data.write(to: tempURL, options: .atomic)
            return tempURL
        } catch {
            showToast(text: "Export Failed", error: error)
            return nil
        }
    }

    func showToast(text: String, detailText: String? = nil, error: Error? = nil) {
        let toast: ToastView
        if let error = error {
            toast = ToastView(error: error, opensLog: true)
        } else {
            toast = ToastView(text: text, detailText: detailText)
        }

        let keyWindow = UIApplication.shared.alt_keyWindow
        if let rootVC = keyWindow?.rootViewController {
            let presentingVC = rootVC.presentedViewController ?? rootVC
            toast.show(in: presentingVC)
        }
    }
}

struct SideSignConfigurationView: View {
    @StateObject private var viewModel = SideSignConfigurationViewModel()
    @State private var showingResetAlert = false
    @State private var showingFileImporter = false
    @State private var exportURL: URL? = nil

    var body: some View {
        List {
            Section {
                Picker("View Mode", selection: $viewModel.viewMode) {
                    Text("Interactive").tag(0)
                    Text("Raw JSON").tag(1)
                }
                .pickerStyle(.segmented)
            }

            if viewModel.viewMode == 0 {
                // SECTION 1: GRANDSLAM AUTH (gsa.apple.com)
                Section {
                    headerFieldRow(
                        title: "Service",
                        headerKey: "svct",
                        text: $viewModel.grandSlamService,
                        placeholder: Constants.GrandSlam.service
                    )

                    headerFieldRow(
                        title: "Header Version",
                        headerKey: "Header: Version",
                        text: $viewModel.grandSlamHeaderVersion,
                        placeholder: Constants.GrandSlam.headerVersion
                    )

                    headerFieldRow(
                        title: "Auth App",
                        headerKey: "X-Apple-App-Info",
                        text: $viewModel.grandSlamAuthApp,
                        placeholder: Constants.GrandSlam.authApp
                    )

                    headerFieldRow(
                        title: "User Agent",
                        headerKey: "User-Agent",
                        text: $viewModel.grandSlamUserAgent,
                        placeholder: Constants.GrandSlam.userAgent,
                        isMultiline: true
                    )
                } header: {
                    Text("GRANDSLAM AUTH (GSA)")
                }

                // SECTION 2: APPLE AUTH (idmsa.apple.com)
                Section {
                    headerFieldRow(
                        title: "App ID Key",
                        headerKey: "appIdKey",
                        text: $viewModel.appleAuthAppIDKey,
                        placeholder: Constants.AppleAuth.appIDKey,
                        isMultiline: true
                    )

                    headerFieldRow(
                        title: "User Agent",
                        headerKey: "User-Agent",
                        text: $viewModel.appleAuthUserAgent,
                        placeholder: Constants.AppleAuth.userAgent,
                        isMultiline: true
                    )
                } header: {
                    Text("APPLE AUTH (IDMSA)")
                }

                // SECTION 3: DEVELOPER SERVICES (developerservices2.apple.com)
                Section {
                    headerFieldRow(
                        title: "Client ID",
                        headerKey: "clientId",
                        text: $viewModel.developerServicesClientID,
                        placeholder: Constants.DeveloperServices.clientID
                    )

                    headerFieldRow(
                        title: "Protocol Version",
                        headerKey: "protocolVersion",
                        text: $viewModel.developerServicesProtocolVersion,
                        placeholder: Constants.DeveloperServices.protocolVersion
                    )

                    headerFieldRow(
                        title: "Services Version",
                        headerKey: "servicesProtocolVersion",
                        text: $viewModel.developerServicesServicesProtocolVersion,
                        placeholder: Constants.DeveloperServices.servicesProtocolVersion
                    )

                    headerFieldRow(
                        title: "User Agent",
                        headerKey: "User-Agent",
                        text: $viewModel.developerServicesUserAgent,
                        placeholder: Constants.DeveloperServices.userAgent
                    )
                } header: {
                    Text("DEVELOPER SERVICES")
                }

                // SAVE OVERRIDES BUTTON
                Section {
                    SwiftUI.Button {
                        Task {
                            await viewModel.save()
                        }
                    } label: {
                        Text("Save Overrides")
                    }
                }
            } else {
                // RAW JSON VIEW
                Section {
                    TextEditor(text: $viewModel.rawEditableJSON)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(.primary)
                        .frame(minHeight: 320)
                } header: {
                    Text("RAW CONFIGURATION JSON")
                }

                Section {
                    SwiftUI.Button {
                        Task {
                            await viewModel.saveRawJSON()
                        }
                    } label: {
                        Text("Save Raw JSON")
                    }
                    .disabled(viewModel.rawEditableJSON.isEmpty)
                }
            }

            // SECTION: ACTIONS
            Section {
                SwiftUI.Button {
                    #if !os(tvOS)
                    showingFileImporter = true
                    #else
                    if let topVC = UIApplication.shared.topViewController() {
                        TVWebFileTransferManager.shared.startImport(
                            acceptedExtensions: ["json"],
                            title: "Import SideSign Config JSON",
                            presentingVC: topVC
                        ) { fileURL in
                            guard let fileURL = fileURL else { return }
                            Task {
                                await viewModel.importJSON(url: fileURL)
                            }
                        }
                    }
                    #endif
                } label: {
                    Text("Import Config JSON")
                }

                SwiftUI.Button {
                    Task {
                        if let url = await viewModel.exportJSON() {
                            exportURL = url
                        }
                    }
                } label: {
                    Text("Export Config JSON")
                }

                SwiftUI.Button(role: .destructive) {
                    showingResetAlert = true
                } label: {
                    Text("Reset to Defaults")
                }
                .alert("Reset to Defaults?", isPresented: $showingResetAlert) {
                    SwiftUI.Button("Reset", role: .destructive) {
                        Task {
                            await viewModel.reset()
                        }
                    }
                    SwiftUI.Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This will restore the SideSign headers to their default recommended values.")
                }
            } header: {
                Text("ACTIONS")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("SideSign Config")
        #if !os(tvOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
        .overlay(
            Group {
                if viewModel.isLoading {
                    ProgressView()
                        .padding()
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .secondarySystemBackground)))
                        .shadow(radius: 10)
                }
            }
        )
        #if !os(tvOS)
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    Task {
                        await viewModel.importJSON(url: url)
                    }
                }
            case .failure(let error):
                viewModel.showToast(text: "File Selection Failed", error: error)
            }
        }
        #endif
        .sheet(isPresented: Binding<Bool>(
            get: { exportURL != nil },
            set: { if !$0 { exportURL = nil } }
        )) {
            if let url = exportURL {
                ActivityViewController(activityItems: [url])
            }
        }
    }

    private func headerFieldRow(
        title: String,
        headerKey: String,
        text: Binding<String>,
        placeholder: String,
        isMultiline: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(headerKey)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
            }

            if isMultiline {
                #if !os(tvOS)
                TextEditor(text: text)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(.primary)
                    .frame(minHeight: 64)
                #else
                TextField(placeholder, text: text)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundColor(.primary)
                #endif
            } else {
                TextField(placeholder, text: text)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundColor(.primary)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
            }
        }
    }
}
