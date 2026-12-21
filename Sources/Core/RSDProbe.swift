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
//      tunnel_create_rppairing(10.7.0.1:62078, 配对文件) → adapter + handshake
//      rsd_get_services(handshake)                        → 服务清单（含端口）
//
//  拿到清单就知道 com.apple.dt.simulatelocation 在不在、端口是多少，
//  后面才可能用 adapter_connect 直连该端口自己说 DTX。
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

    /// 只关心这几个：定位模拟本体，以及 iOS 上 DVT 的两种入口。
    private static let interesting = [
        "com.apple.dt.simulatelocation",
        "com.apple.dt.dvt.simulatelocation",
        "com.apple.instruments.dtservicehub",
        "com.apple.dt.remotepairing",
        "com.apple.dt.dtdeviceinfo"
    ]

    public static func run(pairing: Data, host: String, port: UInt16, hostname: String) -> Report {
        var report = Report()
        let ffi = IDeviceFFI.shared

        guard let symbols = try? ffi.sharedSymbols(),
              let tunnel = symbols.tunnelCreateRPPairing else {
            report.lines.append("RSD：宿主未导出 tunnel_create_rppairing")
            return report
        }
        guard let pairingHandle = try? ffi.pairingHandle(from: pairing) else {
            report.lines.append("RSD：配对文件解析失败")
            return report
        }

        TraceLog.step("RSD：调 tunnel_create_rppairing(\(host):\(port))")
        var adapter: UnsafeMutableRawPointer?
        var handshake: UnsafeMutableRawPointer?
        let tunnelError = ffi.sharedSockaddr(host: host, port: port) { sock, len in
            tunnel(sock, len, hostname, pairingHandle, nil, nil, &adapter, &handshake)
        }
        if let tunnelError {
            let detail = ffi.sharedDescribe(tunnelError) ?? "未知错误"
            TraceLog.step("RSD：隧道创建失败 \(detail)")
            report.lines.append("RSD 隧道：失败（\(detail)）")
            return report
        }
        guard let adapter, let handshake else {
            TraceLog.step("RSD：隧道无返回句柄")
            report.lines.append("RSD 隧道：无返回句柄")
            return report
        }
        report.ok = true
        report.adapter = adapter
        report.handshake = handshake
        TraceLog.step("RSD：隧道已建立")

        guard let getServices = symbols.rsdGetServices else {
            report.lines.append("RSD 隧道：已建立，但宿主未导出 rsd_get_services")
            return report
        }

        TraceLog.step("RSD：调 rsd_get_services")
        var arrayPtr: UnsafeMutablePointer<WPCRsdServiceArray>?
        let listError = getServices(handshake, &arrayPtr)
        if let listError {
            let detail = ffi.sharedDescribe(listError) ?? "未知错误"
            TraceLog.step("RSD：取服务清单失败 \(detail)")
            report.lines.append("RSD 服务清单：失败（\(detail)）")
            return report
        }
        guard let arrayPtr else {
            report.lines.append("RSD 服务清单：空")
            return report
        }
        defer { symbols.rsdFreeServices?(UnsafeMutableRawPointer(arrayPtr)) }

        let count = Int(arrayPtr.pointee.count)
        TraceLog.step("RSD：服务共 \(count) 个")
        report.lines.append("RSD 隧道：已建立，服务 \(count) 个")

        var found: [String] = []
        for index in 0..<count {
            let service = arrayPtr.pointee.services.advanced(by: index).pointee
            guard let rawName = service.name else { continue }
            let name = String(cString: rawName)
            let isInteresting = interesting.contains(name) || name.contains("location")
            if isInteresting {
                let entitlement = service.entitlement.map { String(cString: $0) } ?? "-"
                found.append("  \(name) : \(service.port)\(service.uses_remote_xpc ? " (remoteXPC)" : "") ent=\(entitlement)")
                if name == "com.apple.dt.simulatelocation" {
                    report.locationPort = service.port
                }
            }
        }

        if found.isEmpty {
            report.lines.append("RSD 里没有任何 location / dt 相关服务")
            TraceLog.step("RSD：没有 location 相关服务")
        } else {
            report.lines.append("RSD 里与定位相关的服务：")
            report.lines.append(contentsOf: found)
            TraceLog.step("RSD：命中 \(found.count) 个 location 相关服务")
        }
        return report
    }
}
