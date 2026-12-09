//
//  HealthCheckView.swift
//  SideStore
//
//  Created by Magesh K on 11/07/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import SwiftUI
import Minimuxer

/// Localized string from the bundle that owns this file's code.
/// `Text(String)` renders verbatim: a `String` value never goes through
/// `Localizable.strings`, so every row title/subtitle passed as `String`
/// showed English even though all keys exist in `zh-Hans.lproj`
/// (e.g. "Cellular Data" = "蜂窝数据"). Resolving explicitly here fixes
/// the whole page, not just one row. `Bundle(for:)` is the SideStore
/// bundle both standalone and when SideStore runs as a LiveContainer
/// guest framework, so this does not depend on which bundle is main.
/// (HealthCheckViewModel is used because `Bundle(for:)` needs a class;
/// it lives in the same target/bundle as this view.)
private func healthCheckLocalized(_ key: String) -> String {
    NSLocalizedString(key, tableName: nil, bundle: Bundle(for: HealthCheckViewModel.self), value: key, comment: "")
}

struct HealthCheckView: View {
    @StateObject private var viewModel = HealthCheckViewModel()
    
    var body: some View {
        List {
            // Section 1: Connection Status Header
            Section {
                VStack(spacing: 12) {
                    if let result = viewModel.minimuxerReadyResult {
                        switch result {
                        case .success:
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 44))
                                .foregroundColor(.green)
                            Text("SideStore Ready")
                                .font(.title2)
                                .fontWeight(.bold)
                            Text(viewModel.connectionMode == .localVPN
                                 ? "Core requirements met. Local device pairing & VPN tunnel active."
                                 : "Core requirements met. Local device pairing & Remote server connection active."
                            )
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                        case .failure(let err):
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 44))
                                .foregroundColor(.orange)
                            Text("Action Required")
                                .font(.title2)
                                .fontWeight(.bold)
                            Text(self.chineseErrorText(err))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                        }
                    } else {
                        ProgressView("Performing Diagnostic Check...")
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
            
            // Section 2: Core Dependencies
            Section(header: Text("Core Requirements")) {
                DependencyRow(
                    title: healthCheckLocalized("Network Connectivity"),
                    subtitle: healthCheckLocalized(viewModel.networkSatisfied == nil ? "Unknown" : (viewModel.isWifiSatisfied ? "Wi-Fi Active" : ((viewModel.isCellularSatisfied || viewModel.isPingSuccessful) ? "Cellular Data" : "No Connection"))),
                    isSatisfied: viewModel.networkSatisfied
                )
                
                if viewModel.connectionMode == .localVPN {
                    DependencyRow(
                        title: healthCheckLocalized("VPN Tunnel (utun)"),
                        subtitle: healthCheckLocalized(viewModel.vpnSatisfied == nil ? "Unknown" : (viewModel.isUTunAvailable ? "Connected" : "Disconnected")),
                        isSatisfied: viewModel.vpnSatisfied
                    )
                    
                    if !viewModel.isRPPairing {
                        if #available(iOS 26.4, *) {
                            DependencyRow(
                                title: healthCheckLocalized("IPSec/IKEv2 Tunnel"),
                                subtitle: healthCheckLocalized(viewModel.ipsecSatisfied == nil ? "Unknown" : (viewModel.isIKEv2IPSecAvailable ? "Connected" : "Disconnected")),
                                isSatisfied: viewModel.ipsecSatisfied
                            )
                        }
                    }
                }
                
                DependencyRow(
                    title: healthCheckLocalized("Loopback Reachability (Ping)"),
                    subtitle: healthCheckLocalized(viewModel.pingSatisfied == nil ? "Unknown" : (viewModel.isPingSuccessful ? "Reachable" : "Unreachable")),
                    isSatisfied: viewModel.pingSatisfied
                )
                
                DependencyRow(
                    title: healthCheckLocalized("Pairing file"),
                    // Keep the subtitle consistent with the checkmark
                    // (pairingSatisfied): a loaded pairing that is
                    // satisfied via the TCP probe now reads "Verified"
                    // instead of "Loaded (Connection down)", and a
                    // genuinely invalid pairing reads "Unverified".
                    subtitle: healthCheckLocalized(
                        viewModel.pairingSatisfied == true ? "Verified"
                        : viewModel.pairingSatisfied == false ? "Unverified / Missing"
                        : viewModel.isPairingFileLoaded ? "Loaded (Connection down)" : "Unverified / Missing"
                    ),
                    isSatisfied: viewModel.pairingSatisfied
                )
            }
            
            // Section 3: JIT Dependencies
            Section(header: Text("JIT Requirements")) {
                DependencyRow(
                    title: healthCheckLocalized("Developer Disk Image (DDI)"),
                    subtitle: healthCheckLocalized(viewModel.isDDIMounted ? "Mounted" : "Not Mounted (JIT unavailable)"),
                    isSatisfied: viewModel.ddiSatisfied,
                    isOptional: true
                )
            }
            
            // Section 4: Connection Configuration
            Section(header: Text("Connection Configuration")) {
                HStack {
                    Text(healthCheckLocalized("Connection Mode"))
                    Spacer()
                    Text(viewModel.connectionMode == .localVPN ? healthCheckLocalized("Local VPN") : healthCheckLocalized("Remote Server"))
                        .foregroundColor(.secondary)
                }
                
                if viewModel.connectionMode == .localVPN {
                    ConfigRow(label: healthCheckLocalized("Tunnel Iface IP"), value: viewModel.tunnelIfaceIp)
                    ConfigRow(label: healthCheckLocalized("Tunnel Peer IP"), value: viewModel.tunnelPeerIp)
                    ConfigRow(label: healthCheckLocalized("Override Peer IP"), value: viewModel.overrideTunnelPeerIp.isEmpty ? nil : viewModel.overrideTunnelPeerIp)
                    HStack {
                        Text(healthCheckLocalized("Override Status"))
                        Spacer()
                        Text(viewModel.overrideTunnelPeerEffective ? healthCheckLocalized("Active") : healthCheckLocalized("Inactive"))
                            .foregroundColor(viewModel.overrideTunnelPeerEffective ? .green : .secondary)
                    }
                    HStack {
                        Text(healthCheckLocalized("Active Protocol"))
                        Spacer()
                        Text(viewModel.activeProtocol)
                            .foregroundColor(.secondary)
                    }
                } else {
                    ConfigRow(label: healthCheckLocalized("Remote Endpoint IP"), value: viewModel.remoteServerIp.isEmpty ? nil : viewModel.remoteServerIp)
                    HStack {
                        Text(healthCheckLocalized("Active Protocol"))
                        Spacer()
                        Text(viewModel.activeProtocol)
                            .foregroundColor(.secondary)
                    }
                }
            }
            
            // Section 4: All Active Interfaces
            Section(header: Text("Active Network Interfaces")) {
                if viewModel.availableInterfaces.isEmpty {
                    Text("No active interfaces scanned.")
                        .foregroundColor(.secondary)
                        .italic()
                } else {
                    let vpnInterfaces = viewModel.availableInterfaces.filter { $0.type.isVPN }
                    let localInterfaces = viewModel.availableInterfaces.filter { !$0.type.isVPN }
                    
                    if !vpnInterfaces.isEmpty {
                        ForEach(vpnInterfaces) { iface in
                            InterfaceRow(iface: iface)
                        }
                    }
                    
                    if !localInterfaces.isEmpty {
                        ForEach(localInterfaces) { iface in
                            InterfaceRow(iface: iface)
                        }
                    }
                }
            }
        }
        .navigationTitle("Health Check")
        #if !os(tvOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task {
            await viewModel.observeMetrics()
        }
    }

    /// The banner used to show
    /// the minimuxer error verbatim ("NoDevice: Remote
    /// endpoint IP is not configured or reachable...").
    /// Render it in Chinese instead: the error code gets
    /// a Chinese label, known reason strings are
    /// translated, and an unknown reason is kept as-is
    /// after the label so no diagnostic detail is lost.
    private func chineseErrorText(_ error: MinimuxerError) -> String
    {
        let raw = error.description
        var code = raw
        var reason = ""
        if let range = raw.range(of: ": ")
        {
            code = String(raw[..<range.lowerBound])
            reason = String(raw[range.upperBound...])
        }
        if let paren = code.firstIndex(of: "(")
        {
            code = String(code[..<paren])
        }

        let labels: [String: String] = [
            "NoDevice": "无设备",
            "NoConnection": "无连接",
            "NotReachable": "设备不可达",
            "NoVPN": "无 VPN 隧道",
            "NotStarted": "核心未启动",
            "PairingNotLoaded": "配对文件未加载",
            "ConnectionModeNotConfigured": "连接模式未配置",
            "RestartAlreadyInProgressError": "正在重启中",
            "InvalidVPN": "VPN 配置无效",
            "InvalidPairing": "配对无效",
            "MuxerNotListening": "核心未在监听",
            "CreateDebug": "无法创建调试服务",
            "CreateInstproxy": "无法创建应用服务",
            "CreateLockdown": "无法创建 Lockdown 服务",
            "CreateCoreDevice": "无法创建 CoreDevice 服务",
            "CreateSoftwareTunnel": "无法创建软件隧道",
            "CreateRemoteServer": "无法创建远程服务",
            "CreateProcessControl": "无法创建进程控制服务",
            "GetLockdownValue": "读取设备信息失败",
            "FetchUDID": "获取 UDID 失败",
            "Connect": "连接失败",
            "Close": "关闭连接失败",
            "XpcHandshake": "XPC 握手失败",
            "NoService": "服务不可用",
            "InvalidProductVersion": "系统版本无效",
            "LookupApps": "查询应用失败",
            "FindApp": "找不到应用",
            "BundlePath": "应用路径无效",
            "MaxPacket": "数据包过大",
            "WorkingDirectory": "工作目录无效",
            "Argv": "启动参数无效",
            "LaunchSuccess": "启动失败",
            "Detach": "分离调试失败",
            "Attach": "附加调试失败",
            "CreateAfc": "无法创建文件服务",
            "RwAfc": "文件读写失败",
            "InstallApp": "安装失败",
            "UninstallApp": "卸载失败",
            "CreateMisagent": "无法创建描述文件服务",
            "ProfileInstall": "描述文件安装失败",
            "ProfileRemove": "描述文件移除失败",
            "CreateFolder": "创建文件夹失败",
            "DownloadImage": "镜像下载失败",
            "ImageLookup": "镜像查询失败",
            "ImageRead": "镜像读取失败",
            "Mount": "镜像挂载失败",
        ]
        guard let label = labels[code] else { return raw }

        let reasons: [String: String] = [
            "No wifi interface satisfied": "当前没有可用的 Wi-Fi 接口",
            "Remote endpoint IP is not configured or reachable. Cause: DeviceEndpointNotInitialized": "远程端点未配置或不可达（设备端点尚未初始化）",
        ]
        if reason.isEmpty { return label }
        return "\(label)：\(reasons[reason] ?? reason)"
    }
}

struct DependencyRow: View {
    let title: String
    let subtitle: String
    let isSatisfied: Bool?
    var isOptional: Bool = false
    
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                // LocalizedStringKey so rows localize from
                // Localizable.strings; plain Text(String)
                // renders verbatim.
                Text(LocalizedStringKey(title))
                    .font(.body)
                Text(LocalizedStringKey(subtitle))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            if let satisfied = isSatisfied {
                if satisfied {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                        .font(.title3)
                } else if isOptional {
                    Image(systemName: "minus.circle.fill")
                        .foregroundColor(.orange)
                        .font(.title3)
                } else {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.red)
                        .font(.title3)
                }
            } else {
                Image(systemName: "questionmark.circle.fill")
                    .foregroundColor(.gray)
                    .font(.title3)
            }
        }
    }
}

struct ConfigRow: View {
    let label: String
    let value: String?
    
    var body: some View {
        HStack {
            Text(label)
            Spacer()
            Text(value ?? "N/A")
                .foregroundColor(.secondary)
        }
    }
}

struct InterfaceRow: View {
    let iface: LocalInterfaceInfo
    
    private var hasIPv4: Bool {
        !iface.subnet.isEmpty && !iface.ip.contains(":")
    }
    
    private var ipv4Host: String {
        hasIPv4 ? iface.ip : "N/A"
    }
    
    private var ipv4Mask: String {
        !iface.subnet.isEmpty ? iface.subnet : "N/A"
    }
    
    private var ipv6Address: String {
        if let v6 = iface.ipv6, !v6.isEmpty {
            return v6
        }
        if iface.ip.contains(":") {
            return iface.ip
        }
        return "N/A"
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(healthCheckLocalized("Iface:"))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(width: 36, alignment: .leading)
                
                Text(iface.name)
                    .fontWeight(.semibold)
                
                Text(iface.type.rawValue)
                    .font(.caption)
                    .fontWeight(.medium)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(iface.type.isVPN ? Color.blue.opacity(0.15) : Color.gray.opacity(0.15))
                    .foregroundColor(iface.type.isVPN ? .blue : .primary)
                    .cornerRadius(4)
                
                Spacer()
            }
            .padding(.bottom, 2)
            
            HStack(alignment: .top, spacing: 8) {
                Text(healthCheckLocalized("IPv4:"))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(width: 36, alignment: .leading)
                
                Text(ipv4Host)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(hasIPv4 ? .primary : .secondary)
                
                if hasIPv4 {
                    Text("(\(ipv4Mask))")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            
            HStack(alignment: .top, spacing: 8) {
                Text(healthCheckLocalized("IPv6:"))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(width: 36, alignment: .leading)
                
                Text(ipv6Address)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(ipv6Address != "N/A" ? .primary : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
    }
}
