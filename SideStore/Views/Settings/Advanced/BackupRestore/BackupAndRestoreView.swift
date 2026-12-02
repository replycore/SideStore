import SwiftUI
import UniformTypeIdentifiers

struct BackupAndRestoreView: View {
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var showingImportFilePicker = false
    @State private var importedData: Data? = nil
    @State private var showingImportPasswordAlert = false
    @State private var importFilePassword = ""
    
    @State private var importedAccount: ImportedAccount? = nil
    @State private var showingApplePasswordAlert = false
    @State private var applePasswordInput = ""
    
    @State private var alertTitle = ""
    @State private var alertMessage = ""
    @State private var showingMessageAlert = false
    @State private var exportFileURL: URL? = nil

    var body: some View {
        List {
            Section {
                SwiftUI.Button {
                    showingImportFilePicker = true
                } label: {
                    Text("Import Account")
                }

                SwiftUI.Button {
                    presentExportAlert()
                } label: {
                    Text("Export Account")
                }
            } header: {
                Text("ACCOUNT, CERTIFICATE, & PAIRING DATA")
            }

            #if DEBUG
            Section {
                SwiftUI.Button {
                    print("[BackupAndRestoreView] Import Sources tapped")
                } label: {
                    Text("Import Sources")
                }

                SwiftUI.Button {
                    print("[BackupAndRestoreView] Export Sources tapped")
                } label: {
                    Text("Export Sources")
                }
            } header: {
                Text("SOURCES DATA")
            }
            #endif
        }
        .listStyle(.insetGrouped)
        .tint(Color(uiColor: themeManager.primaryColor))
        .navigationTitle("Backup & Restore")
        #if !os(tvOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
        .sheet(isPresented: $showingImportFilePicker) {
            DocumentPickerView(contentTypes: [UTType(filenameExtension: "sideconf") ?? .data]) { url in
                guard let url = url else { return }
                do {
                    _ = url.startAccessingSecurityScopedResource()
                    defer { url.stopAccessingSecurityScopedResource() }
                    let data = try Data(contentsOf: url)
                    self.importedData = data
                    self.importFilePassword = ""
                    self.showingImportPasswordAlert = true
                } catch {
                    showAlert(title: "Import Error", message: error.localizedDescription)
                }
            }
        }
        .alert("Decrypt Backup", isPresented: $showingImportPasswordAlert) {
            SecureField("File Password", text: $importFilePassword)
            SwiftUI.Button("Decrypt") {
                performImportDecrypt()
            }
            SwiftUI.Button("Cancel", role: .cancel) {}
        } message: {
            Text("Enter the password used to encrypt this backup file.")
        }
        .alert("Apple ID Password", isPresented: $showingApplePasswordAlert) {
            SecureField("Password", text: $applePasswordInput)
            SwiftUI.Button("Sign In") {
                performAppleSignIn()
            }
            SwiftUI.Button("Cancel", role: .cancel) {}
        } message: {
            if let email = importedAccount?.email {
                Text("Please enter Apple ID password for \(email) to complete sign-in.")
            } else {
                Text("Please enter your Apple ID password to complete sign-in.")
            }
        }
        .alert(alertTitle, isPresented: $showingMessageAlert) {
            SwiftUI.Button("OK", role: .cancel) {}
        } message: {
            Text(alertMessage)
        }
        .sheet(isPresented: Binding<Bool>(
            get: { exportFileURL != nil },
            set: { if !$0 { exportFileURL = nil } }
        )) {
            if let url = exportFileURL {
                ActivityViewController(activityItems: [url])
            }
        }
    }
    
    private func presentExportAlert() {
        guard let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let window = windowScene.windows.first(where: { $0.isKeyWindow }),
              var top = window.rootViewController else { return }
        while let presented = top.presentedViewController {
            top = presented
        }
        
        let alert = UIAlertController(title: NSLocalizedString("Export Account", comment: ""), message: nil, preferredStyle: .alert)
        let alertVC = ExportAccountAlertViewController()
        alert.setValue(alertVC, forKey: "contentViewController")
        
        let exportAction = UIAlertAction(title: NSLocalizedString("Export", comment: ""), style: .default) { _ in
            let filePassword = alertVC.passwordTextField.text ?? ""
            let includeApplePassword = alertVC.isIncludePasswordChecked
            
            guard !filePassword.isEmpty else {
                showAlert(title: "Export Error", message: "File password cannot be empty.")
                return
            }
            
            do {
                let encryptedData = try ImportExport.exportAccount(password: filePassword, includeApplePassword: includeApplePassword)
                guard AuthManager.shared.currentAppleID != nil else { return }
                
                let tempDir = FileManager.default.temporaryDirectory
                let fileURL = tempDir.appendingPathComponent(AppConstants.accountConfigurationFileName)
                try encryptedData.write(to: fileURL)
                
                DispatchQueue.main.async {
                    self.exportFileURL = fileURL
                }
            } catch {
                showAlert(title: "Export Error", message: error.localizedDescription)
            }
        }
        
        let cancelAction = UIAlertAction(title: NSLocalizedString("Cancel", comment: ""), style: .cancel)
        
        alert.addAction(exportAction)
        alert.addAction(cancelAction)
        
        top.present(alert, animated: true)
    }
    
    private func performImportDecrypt() {
        guard let data = importedData, !importFilePassword.isEmpty else { return }
        Task { @MainActor in
            do {
                let account = try await ImportExport.importAccount(data, filePassword: importFilePassword)
                self.importedAccount = account
                
                if let pass = account.password, !pass.isEmpty {
                    showAlert(title: "Account Imported", message: "Account \(account.email) imported successfully!")
                } else {
                    self.applePasswordInput = ""
                    self.showingApplePasswordAlert = true
                }
            } catch {
                showAlert(title: "Import Error", message: error.localizedDescription)
            }
        }
    }
    
    private func performAppleSignIn() {
        guard let account = importedAccount, !applePasswordInput.isEmpty else { return }
        AuthManager.shared.password = applePasswordInput
        showAlert(title: "Account Imported", message: "Account \(account.email) imported successfully!")
    }

    private func showAlert(title: String, message: String) {
        self.alertTitle = title
        self.alertMessage = message
        self.showingMessageAlert = true
    }
}

#if !os(tvOS)
struct DocumentPickerView: UIViewControllerRepresentable {
    let contentTypes: [UTType]
    let onPick: (URL?) -> Void
    
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: false)
        picker.delegate = context.coordinator
        return picker
    }
    
    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}
    
    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }
    
    class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL?) -> Void
        init(onPick: @escaping (URL?) -> Void) {
            self.onPick = onPick
        }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls.first)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onPick(nil)
        }
    }
}
#else
struct DocumentPickerView: UIViewControllerRepresentable {
    let contentTypes: [UTType]
    let onPick: (URL?) -> Void
    
    func makeUIViewController(context: Context) -> UIViewController {
        let vc = UIViewController()
        DispatchQueue.main.async {
            TVWebFileTransferManager.shared.startImport(
                contentTypes: contentTypes,
                title: "Import File",
                presentingVC: vc
            ) { url in
                onPick(url)
            }
        }
        return vc
    }
    
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
}
#endif
