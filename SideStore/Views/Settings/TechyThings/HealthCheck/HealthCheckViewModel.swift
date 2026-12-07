//
//  HealthCheckViewModel.swift
//  SideStore
//
//  Created by Magesh K on 11/07/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import SwiftUI
import Minimuxer
import Combine

/*
 Minimuxer.shared().isReady Result Mapping to Core Requirements Statuses:
 
 | Ready Result Case                        | Network   | VPN       | IPSec     | Ping      | Pairing   | DDI       |
 | ---------------------------------------- | --------- | --------- | --------- | --------- | --------- | --------- |
 | .success                                 | Satisfied | Satisfied | Satisfied | Satisfied | Satisfied | Satisfied |
 | .failure(.noConnection)                  | Measured  | Measured  | Measured  | Measured  | Measured  | Measured  |
 | .failure(.noVPN) / .failure(.invalidVPN) | Satisfied | Failed    | Unknown   | Unknown   | Unknown   | Unknown   |
 | .failure(.pairingFile)                   | Satisfied | Satisfied | Satisfied | Satisfied | Failed    | Unknown   |
 | .failure(.invalidPairing)                | Satisfied | Satisfied | Satisfied | Satisfied | Failed    | Unknown   |
 | .failure(.mount)                         | Satisfied | Satisfied | Satisfied | Satisfied | Satisfied | Failed    |
 | .failure(.muxerNotListening)             | Satisfied | Satisfied | Satisfied | Satisfied | Satisfied | Satisfied |
 */

@MainActor
final class HealthCheckViewModel: ObservableObject {
    @Published var isWifiSatisfied = false
    @Published var isCellularSatisfied = false
    @Published var isWiredSatisfied = false
    @Published var isUsbSatisfied = false
    @Published var isBridgeSatisfied = false
    @Published var connectionMode: DeviceConnectionMode = .localVPN
    @Published var isUTunAvailable = false
    @Published var isIKEv2IPSecAvailable = false
    
    @Published var tunnelIfaceIp: String? = nil
    @Published var tunnelIfaceSubnetMask: String? = nil
    @Published var tunnelPeerIp: String? = nil
    @Published var overrideTunnelPeerIp: String = ""
    @Published var overrideTunnelPeerEffective = false
    @Published var remoteServerIp: String = ""
    @Published var remotePeerIp: String? = nil
    @Published var remoteReachable = false
    
    @Published var activeProtocol = ""
    @Published var isPingSuccessful = false
    
    @Published var isDDIMounted = false
    @Published var isPairingFileVerified = false
    @Published var isRPPairing = false
    @Published var isPairingFileLoaded = false
    
    @Published var networkSatisfied: Bool? = nil
    @Published var vpnSatisfied: Bool? = nil
    @Published var ipsecSatisfied: Bool? = nil
    @Published var pingSatisfied: Bool? = nil
    @Published var pairingSatisfied: Bool? = nil
    @Published var ddiSatisfied: Bool? = nil
    
    @Published var minimuxerReadyResult: Result<Bool, MinimuxerError>? = nil
    @Published var availableInterfaces: [LocalInterfaceInfo] = []

    struct HealthCheckMetrics {
        let connectionMode: DeviceConnectionMode
        let wifi: Bool
        let cellular: Bool
        let wired: Bool
        let usb: Bool
        let bridge: Bool
        let utun: Bool
        let ipsec: Bool
        let tunnelIfaceIp: String?
        let tunnelIfaceSubnetMask: String?
        let tunnelPeerIp: String?
        let overrideTunnelPeerIp: String?
        let overrideTunnelPeerEffective: Bool
        let remoteServerIp: String
        let remotePeerIp: String?
        let remoteReachable: Bool
        let protocolStr: String
        let pingSuccess: Bool
        let ddi: Bool
        let pairingVerified: Bool
        let isRpPairing: Bool
        let isPairingLoaded: Bool
        let readyResult: Result<Bool, MinimuxerError>
        let scanned: [LocalInterfaceInfo]
    }

    nonisolated private func fetchMetrics() async -> HealthCheckMetrics {
        let mode = await minimuxer.core.getConnectionMode()
        // Ann's fork (2026-12-06): the connection
        // manager's reachable record is only rebuilt
        // on a re-bind (what Connection Config's
        // Confirm button does) or a network change,
        // so it can sit stale at "not reachable" long
        // after the loopback is fine again — and the
        // readiness verdict below then overrules this
        // pass's own live probe. Heal a dead record
        // before anything is read, so every verdict
        // in this pass is computed from live state.
        if mode == .remoteServer, !ConnectionConfig.shared.remoteReachable {
            await bindConnectionConfig()
        }
        let wifi = minimuxer.network.isWifiSatisfied
        let wired = minimuxer.network.isWiredSatisfied
        let usb = minimuxer.network.isUsbSatisfied
        let bridge = minimuxer.network.isBridgeSatisfied
        let utun = minimuxer.network.isUTunAvailable
        let ipsec = minimuxer.network.isIKEv2IPSecAvailable
        
        let tunnelIfaceIp = ConnectionConfig.shared.formattedTunnelIface
        let tunnelIfaceSubnetMask = ConnectionConfig.shared.tunnelIfaceSubnetMask
        let tunnelPeerIp = ConnectionConfig.shared.formattedTunnelPeer
        let overrideTunnelPeerIp = ConnectionConfig.shared.overrideTunnelPeerIp
        let overrideTunnelPeerEffective = ConnectionConfig.shared.overrideTunnelPeerReachable
        let remoteServerIp = ConnectionConfig.shared.remoteServerIp
        let remotePeerIp = ConnectionConfig.shared.remotePeerIp
        let remoteReachable = ConnectionConfig.shared.remoteReachable
        
        let pairingType = minimuxer.core.pairingFileType
        let protocolStr: String
        switch pairingType {
        case .rppairing:
            protocolStr = "Remote Pairing"
        case .lockdown:
            protocolStr = "Lockdown"
        case .unknown:
            protocolStr = "Unknown"
        }
        
        let targetIp = mode == .localVPN ? (overrideTunnelPeerEffective ? overrideTunnelPeerIp : (ConnectionConfig.shared.tunnelPeerIp ?? "")) : remoteServerIp
        // await cannot sit to the right of &&, so check emptiness first.
        let pingSuccess: Bool
        if targetIp.isEmpty {
            pingSuccess = false
        } else {
            pingSuccess = await minimuxer.core.testDeviceConnection(ifaddr: targetIp)
        }
        
        let ddi = (try? await minimuxer.core.isDDIMounted()) ?? false
        // The live UDID handshake (lockdownd connect + start session +
        // GetValue over the device socket) flakes transiently on cellular
        // even while the bare TCP probe to the same peer succeeds, so a
        // single attempt would mark pairing unverified on a transient
        // socket I/O error. Retry it before giving up.
        let pairingVerified = await fetchUDIDWithRetry()
        let isRpPairing = minimuxer.core.pairingFileType == .rppairing
        let isPairingLoaded = minimuxer.core.isPairingFileLoaded
        // Readiness here is loopback-only, like everywhere else:
        // Wi-Fi is not part of the verdict, only whether the
        // loopback is actually reachable.
        // `isReady` runs its own live UDID handshake internally, so the
        // same transient failure can sink the whole verdict there too:
        // retry only a `.fetchUDID` transport failure, never a real
        // verdict (.invalidPairing / .invalidVPN / .noDevice ...).
        let readyResult = await isReadyWithRetry()
        let scanned = minimuxer.network.activeInterfaces
        // Cellular data is up when a pdp* interface is active
        // (LocalInterfaceType maps pdp* to .cellular). There is
        // no isCellularSatisfied on the network observer, so the
        // scanned interfaces are the signal, same scan as above.
        let cellular = scanned.contains { $0.type == .cellular }
        
        return HealthCheckMetrics(
            connectionMode: mode,
            wifi: wifi, cellular: cellular, wired: wired, usb: usb, bridge: bridge, utun: utun, ipsec: ipsec,
            tunnelIfaceIp: tunnelIfaceIp, tunnelIfaceSubnetMask: tunnelIfaceSubnetMask, tunnelPeerIp: tunnelPeerIp,
            overrideTunnelPeerIp: overrideTunnelPeerIp, overrideTunnelPeerEffective: overrideTunnelPeerEffective,
            remoteServerIp: remoteServerIp, remotePeerIp: remotePeerIp, remoteReachable: remoteReachable,
            protocolStr: protocolStr, pingSuccess: pingSuccess,
            ddi: ddi, pairingVerified: pairingVerified, isRpPairing: isRpPairing, isPairingLoaded: isPairingLoaded,
            readyResult: readyResult, scanned: scanned
        )
    }

    /// Live UDID probe with bounded retries. `fetchUDID(forceLive:)` is a
    /// full lockdownd handshake (connect + start session + GetValue) over
    /// the device socket, so on cellular it can fail transiently with a
    /// socket I/O error while the bare TCP probe still succeeds. The probe
    /// is read-only, so retrying a genuine failure only costs ~2 s.
    nonisolated private func fetchUDIDWithRetry(attempts: Int = 3) async -> Bool {
        for attempt in 1...attempts {
            if (try? await fetchUDID(forceLive: true)) != nil {
                return true
            }
            if attempt < attempts {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        return false
    }

    /// `isReady` with bounded retries for a transient UDID-transport
    /// failure only. A `.fetchUDID` error means the lockdownd socket I/O
    /// failed mid-handshake; pairing errors surface as `.invalidPairing`
    /// and VPN drops as `.invalidVPN`, so retrying here can never mask a
    /// real pairing or VPN verdict.
    nonisolated private func isReadyWithRetry(attempts: Int = 3) async -> Result<Bool, MinimuxerError> {
        var last = await minimuxer.core.isReady(withNetworkCheck: false, withDDIMountCheck: true)
        var attempt = 1
        while case .failure(.fetchUDID) = last, attempt < attempts {
            attempt += 1
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            last = await minimuxer.core.isReady(withNetworkCheck: false, withDDIMountCheck: true)
        }
        return last
    }

    func observeMetrics() async {
        // Perform initial diagnostics load
        let initialMetrics = await self.fetchMetrics()
        let initialStatus = self.computeStatuses(initialMetrics)
        self.updateUI(metrics: initialMetrics, status: initialStatus)
        
        await withTaskGroup(of: Void.self) { group in
            // Immediate Network & Interface Updates (Wi-Fi, interfaces, VPN tunnel presence)
            group.addTask {
                for await _ in minimuxer.network.pathPublisher.values {
                    guard !Task.isCancelled else { break }
                    await self.updateNetworkState()
                }
            }

            // Minimuxer Readiness Updates (Ping, DDI mount, Pairing verification, Muxer status)
            group.addTask {
                for await _ in minimuxerStatusPublisher.values {
                    guard !Task.isCancelled else { break }
                    let metrics = await self.fetchMetrics()
                    let status = self.computeStatuses(metrics)
                    await self.updateUI(metrics: metrics, status: status)
                }
            }
        }
    }

    /// One-shot overall verdict for the My Apps health
    /// indicator: runs the same single diagnostic pass this
    /// page opens with, then reduces the four core statuses
    /// the way the page's rows read (network, VPN tunnel,
    /// device reachability, pairing file). IPSec is not
    /// part of the verdict when it does not apply —
    /// Remote Pairing, or below iOS 26.4 — because a nil
    /// there means "not applicable", not "unknown"; it only
    /// joins the verdict when it has a value. A utun-only
    /// verdict would also turn the indicator green with a
    /// broken pairing or a dead Ping, so the four core
    /// items stay in the verdict. DDI/JIT is deliberately
    /// not part of this verdict — an unmounted DDI must not
    /// turn the indicator red. Any core failure is unhealthy;
    /// all judged statuses satisfied is healthy; anything
    /// else (muxer not started, pairing not loaded — the
    /// all-unknown table) stays undetermined.
    func evaluateOverallHealth() async -> Bool? {
        let metrics = await self.fetchMetrics()
        let status = self.computeStatuses(metrics)
        var statuses: [Bool?] = [status.netSat, status.vpnSat,
                                 status.pingSat, status.pairingSat]
        if let ipsecSat = status.ipsecSat {
            statuses.append(ipsecSat)
        }
        if statuses.contains(where: { $0 == false }) { return false }
        if statuses.allSatisfy({ $0 == true }) { return true }
        return nil
    }

    @MainActor
    private func updateNetworkState() {
        let network = minimuxer.network
        self.isWifiSatisfied = network.isWifiSatisfied
        self.isCellularSatisfied = network.activeInterfaces.contains { $0.type == .cellular }
        self.isWiredSatisfied = network.isWiredSatisfied
        self.isUsbSatisfied = network.isUsbSatisfied
        self.isBridgeSatisfied = network.isBridgeSatisfied
        self.isUTunAvailable = network.isUTunAvailable
        self.isIKEv2IPSecAvailable = network.isIKEv2IPSecAvailable
        self.availableInterfaces = network.activeInterfaces
        // "Network Connectivity" means a path to the device
        // exists — Wi-Fi, cellular data, or the loopback the
        // device is reachable over (isPingSuccessful is the
        // latest device-reachability probe). Judging it by
        // Wi-Fi alone would show red on cellular even with
        // the loopback up.
        self.networkSatisfied = network.isWifiSatisfied || self.isCellularSatisfied || self.isPingSuccessful
        if self.connectionMode == .localVPN {
            self.vpnSatisfied = network.isUTunAvailable
            if !self.isRPPairing {
                self.ipsecSatisfied = network.isIKEv2IPSecAvailable
            }
        }
    }
    
    typealias CoreRequirementStatuses = (
        netSat: Bool?,
        vpnSat: Bool?,
        ipsecSat: Bool?,
        pingSat: Bool?,
        pairingSat: Bool?,
        ddiSat: Bool?
    )

    nonisolated private func computeStatuses(
        _ m: HealthCheckMetrics
    ) -> CoreRequirementStatuses {
        // "Network Connectivity" means a path to the device
        // exists — Wi-Fi, cellular data, or the loopback the
        // device is reachable over. pingSuccess is the TCP
        // probe to the tunnel peer (10.7.0.1, or the override)
        // and stays as the fallback: a reachable device means
        // a usable path even if neither interface flag fired.
        // Judging it by Wi-Fi alone would show red on
        // cellular even with the loopback up.
        let netSat = m.wifi || m.cellular || m.pingSuccess
        let vpnSat = m.utun
        let isRp = m.protocolStr == "Remote Pairing"
        // IPSec/IKEv2 is only required on iOS 26.4+ (see
        // MinimuxerImpl.isReady, which gates the failure on
        // 26.4) and the detail page hides the row below 26.4,
        // so leave it unknown there instead of failing:
        // isIKEv2IPSecAvailable is just an interface scan and
        // is false whenever no ipsec interface exists, which
        // is the normal state below 26.4.
        let ipsecSat: Bool?
        if isRp {
            ipsecSat = nil
        } else if #available(iOS 26.4, *) {
            ipsecSat = m.ipsec
        } else {
            ipsecSat = nil
        }

        switch m.readyResult {
        case .success:
            let pingSat = m.pingSuccess
            let isPairingLoaded = minimuxer.core.isPairingFileLoaded
            // Pairing: the live UDID handshake (pairingVerified) proves
            // the pairing works, but on cellular that handshake flakes
            // on route flaps even while the bare TCP probe to the same
            // peer succeeds — a transport failure, not a pairing
            // failure. The refresh path, which uses the same pairing,
            // survives the same flapping with its e1 install retry +
            // e5 loopback re-probe and never needs a UDID handshake
            // at all. So a loaded pairing file plus a device reachable
            // by the TCP probe (pingSuccess) is a functional pairing:
            // satisfied. A genuinely invalid pairing still surfaces
            // as .invalidPairing from isReady, which forces
            // pairingSat false in the failure branch below; a missing
            // pairing file is false; a loaded pairing with an
            // unreachable device stays unknown.
            let pairingSat: Bool? = m.pairingVerified ? true : (isPairingLoaded ? (m.pingSuccess ? true : nil) : false)
            let ddiSat = m.ddi
            return (netSat, vpnSat, ipsecSat, pingSat, pairingSat, ddiSat)

        case .failure(let error):
            var pingSat: Bool? = m.pingSuccess
            let isPairingLoaded = minimuxer.core.isPairingFileLoaded
            // Same pairing derivation as the success branch above:
            // a loaded pairing + a reachable device is functional
            // even when the live UDID handshake flaked on cellular.
            // .invalidPairing below still forces this false.
            var pairingSat: Bool? = m.pairingVerified ? true : (isPairingLoaded ? (m.pingSuccess ? true : nil) : false)
            var ddiSat: Bool? = m.ddi

            switch error {
            case .noConnection:
                // No more
                // blanket-unknown. This error only says
                // the Wi-Fi gate failed (e.g. cellular);
                // the tunnel / ping / pairing / DDI
                // metrics were still measured, so fall
                // through and show them as they are.
                break
            case .notStarted, .pairingNotLoaded:
                return (nil, nil, nil, nil, nil, nil)
            case .noVPN, .invalidVPN:
                return (netSat, false, nil, nil, nil, nil)
            case .noDevice, .notReachable:
                pingSat = false
                pairingSat = nil
                ddiSat = nil
            case .invalidPairing:
                pairingSat = false
                ddiSat = nil
            case .mount:
                ddiSat = false
            case .muxerNotListening:
                break
            default:
                break
            }

            return (netSat, vpnSat, ipsecSat, pingSat, pairingSat, ddiSat)
        }
    }
    
    @MainActor
    func updateUI(metrics: HealthCheckMetrics, status: CoreRequirementStatuses) {
        self.connectionMode = metrics.connectionMode
        self.isWifiSatisfied = metrics.wifi
        self.isCellularSatisfied = metrics.cellular
        self.isWiredSatisfied = metrics.wired
        self.isUsbSatisfied = metrics.usb
        self.isBridgeSatisfied = metrics.bridge
        self.isUTunAvailable = metrics.utun
        self.isIKEv2IPSecAvailable = metrics.ipsec
        
        self.tunnelIfaceIp = metrics.tunnelIfaceIp
        self.tunnelIfaceSubnetMask = metrics.tunnelIfaceSubnetMask
        self.tunnelPeerIp = metrics.tunnelPeerIp
        self.overrideTunnelPeerIp = metrics.overrideTunnelPeerIp ?? "N/A"
        self.overrideTunnelPeerEffective = metrics.overrideTunnelPeerEffective
        self.remoteServerIp = metrics.remoteServerIp
        self.remotePeerIp = metrics.remotePeerIp
        self.remoteReachable = metrics.remoteReachable
        
        self.activeProtocol = metrics.protocolStr
        self.isPingSuccessful = metrics.pingSuccess
        
        self.isDDIMounted = metrics.ddi
        self.isPairingFileVerified = metrics.pairingVerified
        self.isRPPairing = metrics.isRpPairing
        self.isPairingFileLoaded = metrics.isPairingLoaded
        
        self.networkSatisfied = status.netSat
        self.vpnSatisfied = status.vpnSat
        self.ipsecSatisfied = status.ipsecSat
        self.pingSatisfied = status.pingSat
        self.pairingSatisfied = status.pairingSat
        self.ddiSatisfied = status.ddiSat
        
        self.minimuxerReadyResult = metrics.readyResult
        self.availableInterfaces = metrics.scanned
    }
}
