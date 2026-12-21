//
//  RSDProbe.swift
//  WrapPinLocation
//
//  RSD 服务探测。
//
//  为什么需要：lockdown 那条路（idevice_tcp_provider_new → lockdownd_connect →
//  start_service）在本机实测拿不到端口（port=0），说明 RPPairing 配对文件走的不是
//  经典 lockdown 协议。iOS 17+ 的正路是 RSD：
//
//      Bonjour 找 _remotepairing._tcp → 动态端口
//      tunnel_create_rppairing(该端口) → adapter + handshake
//      rsd_get_services(handshake)     → 服务清单（含端口）
//
//  拿到清单就知道 com.apple.dt.simulatelocation 在不在、端口是多少，
//  后面才可能用 adapter_connect 直连该端口自己说话。
//

import Foundation

public enum RSDProbe {

    public struct Report {
        public var ok = false
        public var adapter: UnsafeMutableRawPointer?
        public var handshake: UnsafeMutableRawPointer?
        public var lines: [String] = []
        /// 目标服务的端口（0 = 没有）
        public var locationPort: UInt16 = 0
    }

    public static func run(pairing: Data, host: String, port: UInt16, hostname: String) -> Report {
        var report = Report()
        TraceLog.step("RSD 探测：开始")

        // 1. 广播
        let peers = RemotePairingBrowser.discover()
        if peers.isEmpty {
            report.lines.append("mDNS：没搜到 _remotepairing._tcp 广播（不影响 CoreDeviceProxy 路线）")
            TraceLog.step("RSD 探测：没有广播")
        } else {
            report.lines.append("mDNS：\(peers.count) 个广播")
            for peer in peers.prefix(4) {
                let txt = peer.txtSummary.isEmpty ? "" : " [\(peer.txtSummary)]"
                report.lines.append("  \(peer.display)\(txt)")
            }
        }

        // 2. 隧道 + 服务清单
        guard let tunnel = RSDTunnel.open(pairing: pairing, hostname: hostname, peers: peers) else {
            report.lines.append("RSD 隧道：失败")
            for line in RSDTunnel.lastFailure.split(separator: "\n") {
                report.lines.append("  \(line)")
            }
            TraceLog.step("RSD 探测：隧道失败")
            return report
        }

        report.ok = true
        report.adapter = tunnel.adapter
        report.handshake = tunnel.handshake
        report.lines.append("RSD 隧道：已建立 \(tunnel.endpointText)")
        if let beat = tunnel.heartbeatSummary {
            report.lines.append("Marco/Polo：\(beat)")
        }
        for note in tunnel.notes.prefix(3) {
            report.lines.append("  · \(note)")
        }
        report.lines.append(contentsOf: tunnel.locationServiceLines())
        // v1.0.14：全量清单进诊断日志（可复制），不进 80 行上限的轨迹。
        // 真机已确认有 85 个服务但没有 com.apple.dt.simulatelocation，
        // 需要完整名字 + remoteXPC 标记才能定位 DVT service hub 的入口。
        report.lines.append("完整服务清单（\(tunnel.services.count) 个）：")
        report.lines.append(contentsOf: tunnel.allServiceLines())
        if let target = tunnel.port(of: "com.apple.dt.simulatelocation") {
            report.locationPort = target
        }
        TraceLog.step("RSD 探测：隧道已建立，服务 \(tunnel.services.count) 个（清单见诊断日志）")
        return report
    }
}
