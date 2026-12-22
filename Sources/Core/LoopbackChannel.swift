//
//  LoopbackChannel.swift
//  WrapPinLocation
//
//  回环通道检测 —— 对齐宿主 Gnoix 1.3.37 的 LoopbackVPNManager / ChannelProbe。
//
//  —— 为什么要单独做这一层 ——
//  宿主新版把「回环 VPN」做成了一个独立能力页：本地直连与局域网通道、握手结果、
//  通道类型（回环 VPN / 软路由回流 / 局域网直连）、配对凭证。它内部只有两件事：
//    1. `getifaddrs` 读 utun 网卡（微秒级，零权限）；
//    2. 非阻塞 connect + poll 探 10.7.0.1 的 62078 / 49152（0.25s 上限）。
//  真正的隧道是宿主的 `LoopbackTunnelProvider`（NEPacketTunnelProvider：
//  在 10.7.0.2 建 utun，把发往 10.7.0.1/32 的包源目互换反射回本机内核）。
//
//  插件是动态库，**不能自带 Packet Tunnel 扩展**，所以「实现」只有两条路：
//    A. 复用宿主已安装的 `loopbacktunnel` 扩展（TunnelController 里用
//       NETunnelProviderManager 按 providerBundleIdentifier 找它并 startVPNTunnel）；
//    B. 用户自己在系统里连 WireGuard / 小火箭 / 软路由回流。
//  这一层负责把「现在到底命中哪条路」说清楚，避免再出现
//  「连上了但不知道连的是什么」和「有 utun 但端口不通还一路往下试」。
//

import Foundation
import Darwin

// MARK: - 通道类型

/// 命中的通道类型。与宿主 `LoopbackVPNManager.ChannelKind` 一一对应。
public enum LoopbackChannelKind: String, Sendable {
    /// utun 虚拟网卡（宿主内置回环扩展 / WireGuard / 小火箭等）
    case loopbackVPN = "回环 VPN"
    /// 没有 utun，但 10.7.0.1 可达：软路由 nft 地址交换 / 路由器回流
    case routerReflect = "软路由回流"
    /// 本机 Wi-Fi 网卡 IP 自连（iOS 上偶发可用）
    case selfLAN = "本机局域网自连"
    /// 127.0.0.1 自连
    case selfLoopback = "本机回环自连"
    /// 全部不可达
    case none = "未就绪"

    /// 是否属于标准回环通道（宿主用它判定「回环 VPN 已开」）
    public var isStandardLoopback: Bool {
        self == .loopbackVPN || self == .routerReflect
    }
}

/// 一次通道探测的结果。
public struct LoopbackProbe: Equatable {
    public let kind: LoopbackChannelKind
    /// 命中的 host:port；未命中时为空
    public let endpoint: String
    /// 探测到的 utun 地址（"utun4 10.7.0.2"），没有则为 nil
    public let utunAddress: String?
    /// 是否完成过真实 TCP 握手（仅「网卡存在但端口不通」时为 false）
    public let verified: Bool
    /// 探测耗时（秒），诊断用
    public let elapsed: TimeInterval

    public init(kind: LoopbackChannelKind,
                endpoint: String,
                utunAddress: String?,
                verified: Bool,
                elapsed: TimeInterval = 0) {
        self.kind = kind
        self.endpoint = endpoint
        self.utunAddress = utunAddress
        self.verified = verified
        self.elapsed = elapsed
    }

    public var isReady: Bool { kind != .none }

    /// 是否存在宿主回环隧道的虚拟网卡（utun 上挂着 10.7.x）。
    ///
    /// v1.0.39：这个判断比「端口能连」可靠得多。真机日志（20261222_115637）
    /// 里 10.7.0.1:62078 显示可连、但 utun 是空的 —— 那是别的代理软件
    /// （小火箭 / WireGuard 之类）在 TUN 上**合成 SYN-ACK**，握手是假的，
    /// 等真正拨号时才回 RST。宿主的回环隧道一旦在，utun 必然挂 10.7.0.2。
    public var hasLoopbackInterface: Bool {
        utunAddress?.contains("10.7.") == true
    }

    /// 通道页上那行标题：`握手成功 · 10.7.0.1:62078`
    public var headline: String {
        guard isReady else { return "未就绪" }
        if verified {
            return "\(kind.rawValue) · \(endpoint)"
        }
        return "\(kind.rawValue) · \(endpoint)（网卡在，端口未握手）"
    }

    /// 给用户看的下一步建议
    public var advice: String {
        switch kind {
        case .loopbackVPN:
            return hasLoopbackInterface
                ? "通道已打通，可以直接模拟定位。"
                : "10.7.0.1 能连，但没看到 10.7.x 虚拟网卡 —— 握手可能是假的（别的代理软件合成）。请确认 Gnoix 的「回环 VPN」是已连接状态。"
        case .routerReflect:
            // 没有 10.7.x 网卡却连得上 10.7.0.1，最常见的解释不是「软路由回流」，
            // 而是别的代理软件在接管流量并假接受。这点必须说清楚，否则用户会以为已经好了。
            return hasLoopbackInterface
                ? "通道已打通（软路由回流），可以直接模拟定位。"
                : "10.7.0.1 能连，但没有 10.7.x 虚拟网卡：很可能是别的代理软件在假接受（握手是假的）。请先在 Gnoix 里连接「回环 VPN」，再点「重连」。"
        case .selfLAN, .selfLoopback:
            return "走的是本机自连，能用但不稳定；建议在 Gnoix 里打开「回环 VPN」后再试。"
        case .none:
            if let utun = utunAddress {
                return "有 \(utun)，但 10.7.0.1 的 62078 / 49152 都不通 —— 回环扩展可能在跑但没在转发，或代理 App 没放行 10.7.0.1。"
            }
            return "没有 utun 网卡，10.7.0.1 也不可达。请在 Gnoix 的「回环 VPN」里点启动，或连上 WireGuard / 软路由回环。"
        }
    }
}

// MARK: - 探测

public enum LoopbackChannel {

    public static let host = "10.7.0.1"
    /// lockdownd
    public static let lockdownPort: UInt16 = 62_078
    /// remoted / remotepairingd
    public static let remotePairingPort: UInt16 = 49_152

    /// 单次探测上限。宿主用 0.25s，这里给 0.3s —— 回环反射的 SYN/RST 往返通常在 10ms 内，
    /// 给多一点只是为了防止刚启动扩展时的抖动误判。
    /// 注意：默认参数里必须写字面量 —— public 函数的默认参数不能引用非 public 成员。
    static let probeTimeout: TimeInterval = 0.3

    // MARK: 网卡

    /// 当前活跃的 utun IPv4 网卡。纯内存 `getifaddrs`，微秒级，无权限要求。
    ///
    /// v1.0.37：优先挑 `10.7.*` 那张。宿主回环隧道固定是 10.7.0.2，
    /// 但机器上同时挂着别的 VPN（小火箭 / WireGuard）时 `getifaddrs` 顺序不保证，
    /// 取第一个会把它误判成「软路由回流」—— 真机日志里就出现过这种错标。
    public static func utunIPv4() -> (name: String, address: String)? {
        let entries = ipv4Entries(prefix: "utun")
        if let loopback = entries.first(where: { $0.address.hasPrefix("10.7.") }) {
            return loopback
        }
        return entries.first
    }

    /// 本机 Wi-Fi / 以太网 IPv4 地址（排除 utun、回环、链路本地）。
    public static func lanIPv4() -> [String] {
        ipv4Entries(prefix: nil).map { $0.address }
    }

    private static func ipv4Entries(prefix: String?) -> [(name: String, address: String)] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        var result: [(name: String, address: String)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let name = String(cString: current.pointee.ifa_name)
            if let prefix, !name.hasPrefix(prefix) { continue }
            if prefix == nil, name.hasPrefix("utun") || name == "lo0" { continue }
            guard let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }

            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let ok = getnameinfo(addr, socklen_t(MemoryLayout<sockaddr_in>.size),
                                 &buffer, socklen_t(buffer.count),
                                 nil, 0, NI_NUMERICHOST) == 0
            guard ok else { continue }
            let ip = String(cString: buffer)
            guard !ip.isEmpty, !ip.hasPrefix("169.254.") else { continue }
            result.append((name, ip))
        }
        return result
    }

    // MARK: 端口

    /// 返回第一个能完成 TCP 握手的端口。
    public static func firstReachablePort(host: String,
                                          ports: [UInt16],
                                          timeout: TimeInterval = 0.3) -> UInt16? {
        for port in ports where LinkProbe.canConnect(host: host, port: port, timeout: timeout).ok {
            return port
        }
        return nil
    }

    /// 回环通道是否已打通（宿主 `isLoopbackChannelReady` 的等价物）。
    ///
    /// 只认真实 TCP 握手：utun 网卡存在 ≠ 通道可用（系统里可能躺着别的 VPN 留下的
    /// utun，接口在、但 10.7.0.1 的端口并不通）。
    public static func isReady() -> Bool {
        firstReachablePort(host: host, ports: [lockdownPort, remotePairingPort]) != nil
    }

    // MARK: 完整探测

    /// 按优先级实测并返回命中的通道。**会产生真实 TCP 连接**，
    /// 只在用户主动点「检测」或建链前调用，别在前台生命周期里反复调。
    ///
    /// - Parameter includeSelfCandidates: 是否追加「本机 IP 自连 / 127.0.0.1」探测。
    ///   仅体检时需要 —— 会多花 1~2 秒。
    public static func probe(includeSelfCandidates: Bool = false) -> LoopbackProbe {
        let started = Date()
        func finish(_ kind: LoopbackChannelKind,
                    _ endpoint: String,
                    _ utun: String?,
                    verified: Bool) -> LoopbackProbe {
            LoopbackProbe(kind: kind, endpoint: endpoint, utunAddress: utun,
                          verified: verified, elapsed: Date().timeIntervalSince(started))
        }

        let utunInfo = utunIPv4()
        let utunText = utunInfo.map { "\($0.name) \($0.address)" }

        // 1) 10.7.0.1：回环 VPN 与软路由反射的共同出口
        if let port = firstReachablePort(host: host, ports: [lockdownPort, remotePairingPort]) {
            let isRealLoopback = utunInfo != nil && (utunInfo?.address.hasPrefix("10.7.") ?? false)
            let kind: LoopbackChannelKind = isRealLoopback ? .loopbackVPN : .routerReflect
            return finish(kind, "\(host):\(port)", utunText, verified: true)
        }

        // 2) utun 在，但 10.7.0.1 不通（代理软件没放行，或 VPN 半通）
        if utunInfo != nil {
            return finish(.loopbackVPN, utunText ?? "utun", utunText, verified: false)
        }

        guard includeSelfCandidates else {
            return finish(.none, "", nil, verified: false)
        }

        // 3) 本机局域网自连（iOS 是否允许 App 连自己的 en0 地址因系统而异）
        for ip in lanIPv4().prefix(2) {
            if let port = firstReachablePort(host: ip, ports: [lockdownPort, remotePairingPort]) {
                return finish(.selfLAN, "\(ip):\(port)", nil, verified: true)
            }
        }

        // 4) 纯回环自连
        if let port = firstReachablePort(host: "127.0.0.1", ports: [lockdownPort, remotePairingPort]) {
            return finish(.selfLoopback, "127.0.0.1:\(port)", nil, verified: true)
        }

        return finish(.none, "", nil, verified: false)
    }
}
