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

// MARK: - 自动选择

/// 按可用性自动挑一条能走通的链路。
///
/// 背景：宿主的 IDevice.framework 可能没有编译 DVT 的定位模拟封装
/// （实测 Gnoix 就没有 location_simulation_*），也可能没有 lockdown 封装。
/// 与其让用户去设置页里猜，不如按「偏好 → 其余」的顺序逐个真连一次，
/// 第一个连通的就留下，全失败时把每条路径的具体错误一起报出来。
public final class AutoDeviceLink: DeviceLink {

    /// 与 TunnelController 里保持一致；这里写成常量是因为 connect 跑在后台线程，
    /// 直接读 @MainActor 类的静态属性会触发并发告警。
    private static let remotePort: UInt16 = 49_152
    private static let lockdownPort: UInt16 = 62_078

    /// 经典 lockdown 兜底开关，默认关（同 RSDTunnel.allowCoreDeviceProxy）。
    static var allowLegacyLockdown: Bool {
        UserDefaults.standard.bool(forKey: "wrappin.tunnel.allowCoreDeviceProxy")
    }

    private let preferred: DeviceLinkKind
    private var active: DeviceLink?
    private var resolved: DeviceLinkKind

    /// 实际选中的链路类型；未连接时等于偏好值。
    public var resolvedKind: DeviceLinkKind { active?.kind ?? resolved }

    public var kind: DeviceLinkKind { resolvedKind }
    public var isConnected: Bool { active?.isConnected == true }

    public init(preferring kind: DeviceLinkKind = .rsd) {
        self.preferred = kind
        self.resolved = kind
    }

    public func connect(pairing: Data, host: String, port: UInt16, hostname: String) throws {
        disconnect()

        // 先确保符号探测跑过一次，能力快照才有内容
        _ = IDeviceFFI.shared.prepare()
        let caps = IDeviceFFI.shared.capabilities
        let probed = !caps.availableGroups.isEmpty

        var order: [DeviceLinkKind] = [preferred]
        // 补上其余路径作为兜底
        for candidate in [DeviceLinkKind.rsd, .dvt] where !order.contains(candidate) {
            order.append(candidate)
        }
        // v1.0.37：经典 lockdown 的两条路默认不进兜底队列。
        // 崩溃栈（20261222_112005）是 signal 6，落在 IDevice 内部的 abort ——
        // lockdownd_connect / start_service 这一族同样有「失败即 abort」的毛病，
        // 而 iOS 17 上它们本来也拿不到定位服务。真机上这两个分支一旦被走到就是闪退。
        if Self.allowLegacyLockdown {
            for candidate in [DeviceLinkKind.lockdownRaw, .lockdown] where !order.contains(candidate) {
                order.append(candidate)
            }
        }

        var failures: [String] = []
        for kind in order {
            // 已经探测过、且明确知道宿主没导出对应封装时，不必再真连一次。
            // RSD 不做这项跳过：它只需要 adapter_connect + rsd_get_services，
            // 其余（adapter_recv 等）可能被宿主 dead-strip，不该因此否掉主路径。
            if probed && kind == .dvt && !caps.dvtLocationSim {
                failures.append("DVT：宿主 IDevice.framework 未编译 location_simulation_*")
                continue
            }
            if probed && kind == .lockdown && !caps.lockdownLocationSim {
                failures.append("Lockdown：宿主 IDevice.framework 未编译 lockdown_location_simulation_*")
                continue
            }

            // v1.0.23 防闪退：经典 lockdown 两条路都要求 10.7.0.1:62078 真的可达。
            // 回环扩展离线时 Rust FFI 的 lockdownd_connect 会直接 abort 宿主，
            // 而不是返回错误码，所以先在门外探一次。
            if kind == .lockdownRaw || kind == .lockdown {
                let probe = LinkProbe.canConnect(host: host, port: Self.lockdownPort, timeout: 0.8)
                if !probe.ok {
                    failures.append("回环通道未就绪：\(probe.reason)")
                    continue
                }
            }

            let link = Self.make(kind)
            // DVT 走 remoted(49152)，lockdown 走 62078，RSD 自己靠 mDNS 现查端口
            let targetPort = kind == .dvt ? Self.remotePort : Self.lockdownPort
            do {
                try link.connect(pairing: pairing, host: host, port: targetPort, hostname: hostname)
                active = link
                resolved = kind
                return
            } catch {
                failures.append("\(kind.title)：\(error.localizedDescription)")
                link.disconnect()
            }
        }

        resolved = preferred
        if !Self.allowLegacyLockdown {
            failures.append("经典 lockdown：已禁用（真机上失败即 abort 宿主进程，可在 设置 → 高级 打开）")
        }
        throw IDeviceError(code: -1, subCode: 0,
                           message: "所有链路都连不上\n" + failures.joined(separator: "\n"))
    }

    private static func make(_ kind: DeviceLinkKind) -> DeviceLink {
        switch kind {
        case .rsd: return RSDLocationLink()
        case .dvt: return DVTDiveLink()
        case .lockdown: return LockdownDeviceLink()
        case .lockdownRaw: return SelfMadeLocationSimulation()
        }
    }

    public func setLocation(_ coordinate: SimCoordinate) throws {
        guard let active else {
            throw IDeviceError(code: -1, subCode: 0, message: "设备未连接")
        }
        try active.setLocation(coordinate)
    }

    public func clearLocation() throws {
        try active?.clearLocation()
    }

    public func disconnect() {
        active?.disconnect()
        active = nil
    }

    deinit { disconnect() }
}

// MARK: - 可达性探测

public enum LinkProbe {

    /// POSIX 连接探测：WrapPin 的「Run Connection Check」等价实现。
    /// 只验证「隧道是否把 10.7.0.1:49152 打通」，不会修改任何位置。
    ///
    /// v1.0.24 关键修复（宿主卡死根因）：
    /// 之前用的是阻塞式 `connect()` + `SO_SNDTIMEO`，但 **`SO_SNDTIMEO` 只管 send，
    /// 对 connect 完全无效**。回环通道没开时 10.7.0.1 是不可达地址，SYN 会被丢掉，
    /// 阻塞式 connect 要等内核重传完（约 75 秒）才返回 —— 谁在主线程调它谁就冻住。
    /// 现在改成「非阻塞 connect + poll 等超时」，最坏耗时被锁死在 timeout 内。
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

        // 切成非阻塞：connect 立刻返回 EINPROGRESS，再由 poll 控制等待上限
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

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
        guard code == EINPROGRESS || code == EALREADY else {
            return (false, "连接失败（errno \(code)）")
        }

        // 至少等 50ms，避免 timeout 传 0 时直接判超时
        let millis = Int32(max(50, timeout * 1000))
        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&descriptor, 1, millis)
        if ready == 0 {
            return (false, "连接 \(host):\(port) 超时（\(millis)ms），请确认回环隧道已连接")
        }
        if ready < 0 {
            return (false, "连接 \(host):\(port) 探测失败（poll errno \(errno)）")
        }

        var soError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length) == 0 else {
            return (false, "连接 \(host):\(port) 探测失败（getsockopt errno \(errno)）")
        }
        if soError == 0 { return (true, "已连通 \(host):\(port)") }
        if soError == ECONNREFUSED {
            return (false, "\(host):\(port) 拒绝连接，隧道可能未把流量反射到本机")
        }
        if soError == ETIMEDOUT || soError == EHOSTUNREACH || soError == ENETUNREACH {
            return (false, "连接 \(host):\(port) 超时，请确认回环隧道已连接")
        }
        return (false, "连接失败（errno \(soError)）")
    }
}
