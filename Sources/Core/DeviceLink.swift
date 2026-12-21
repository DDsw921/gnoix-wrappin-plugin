//
//  DeviceLink.swift
//  WrapPinLocation
//
//  设备链路抽象。上层（LocationSession）只关心 setLocation / clearLocation，
//  不关心底层是 DVT 还是 lockdown；也方便在没有真机时注入调试桩。
//

import Foundation
import Darwin

public protocol DeviceLink: AnyObject {
    var kind: DeviceLinkKind { get }
    var isConnected: Bool { get }
    func connect(pairing: Data, host: String, port: UInt16, hostname: String) throws
    func setLocation(_ coordinate: SimCoordinate) throws
    func clearLocation() throws
    func disconnect()
}

// MARK: - iOS 17+ / DVT

public final class DVTDiveLink: DeviceLink {

    public let kind: DeviceLinkKind = .dvt
    private var session: DVTSession?

    public init() {}

    public var isConnected: Bool { session?.isReady == true }

    public func connect(pairing: Data, host: String, port: UInt16, hostname: String) throws {
        disconnect()
        session = try IDeviceFFI.shared.makeDVTSession(pairing: pairing,
                                                       host: host,
                                                       port: port,
                                                       hostname: hostname)
    }

    public func setLocation(_ coordinate: SimCoordinate) throws {
        guard let session else {
            throw IDeviceError(code: -1, subCode: 0, message: "设备未连接")
        }
        let target = coordinate.deviceCoordinate
        try session.setLocation(latitude: target.latitude, longitude: target.longitude)
    }

    public func clearLocation() throws {
        try session?.clearLocation()
    }

    public func disconnect() {
        session?.close()
        session = nil
    }

    deinit { disconnect() }
}

// MARK: - iOS 16 及以下 / lockdown

public final class LockdownDeviceLink: DeviceLink {

    public let kind: DeviceLinkKind = .lockdown
    private var session: LockdownSession?

    public init() {}

    public var isConnected: Bool { session != nil }

    public func connect(pairing: Data, host: String, port: UInt16, hostname: String) throws {
        disconnect()
        session = try IDeviceFFI.shared.makeLockdownSession(pairing: pairing, host: host, port: port)
    }

    public func setLocation(_ coordinate: SimCoordinate) throws {
        guard let session else {
            throw IDeviceError(code: -1, subCode: 0, message: "设备未连接")
        }
        let target = coordinate.deviceCoordinate
        try session.setLocation(latitude: target.latitude, longitude: target.longitude)
    }

    public func clearLocation() throws {
        try session?.clearLocation()
    }

    public func disconnect() {
        session?.close()
        session = nil
    }

    deinit { disconnect() }
}

// MARK: - 可达性探测

public enum LinkProbe {

    /// POSIX 连接探测：WrapPin 的「Run Connection Check」等价实现。
    /// 只验证「隧道是否把 10.7.0.1:49152 打通」，不会修改任何位置。
    public static func canConnect(host: String, port: UInt16, timeout: TimeInterval = 1.2) -> (ok: Bool, reason: String) {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else {
            return (false, "地址无效：\(host)")
        }

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return (false, "无法创建套接字") }
        defer { close(fd) }

        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let result = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rebound in
                connect(fd, rebound, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if result == 0 { return (true, "已连通 \(host):\(port)") }
        let code = errno
        if code == ECONNREFUSED {
            return (false, "\(host):\(port) 拒绝连接，隧道可能未把流量反射到本机")
        }
        if code == ETIMEDOUT {
            return (false, "连接 \(host):\(port) 超时，请确认回环隧道已连接")
        }
        return (false, "连接失败（errno \(code)）")
    }
}
