//
//  RemotePairingBrowser.swift
//  WrapPinLocation
//
//  找到设备真正的 remotepairing 端口。
//
//  —— 这一步为什么必须有 ——
//  idevice.h 里 tunnel_create_rppairing 的注释写得很清楚：
//
//      tunnel_create_rppairing —— "Creates a tunnel over the network via raw
//      RPPairing protocol. **Use this when connecting to a device discovered via
//      `_remotepairing._tcp`**. The connection goes: direct TCP → RPPairing (JSON)
//      → tunnel."
//
//  也就是说它要的是设备 remotepairingd 的地址，而不是 lockdownd。
//  iOS 17 的 remotepairingd 端口是**每次动态分配**的，只能靠 Bonjour 广播拿到。
//
//  —— 为什么解析老失败（v1.0.9 → v1.0.12 三轮真机）——
//  真机日志一直是同一个形状：
//      mDNS：_remotepairing._tcp 命中 2 个广播   ← NWBrowser 看得到
//      …解析失败（NetService 与连接反查都不成）  ← 但谁都拿不到端口
//
//  原因在 `includePeerToPeer`：NWBrowser 打开它之后，除了普通网卡，
//  还会把 **AWDL / 点对点接口**上的广播一起报上来。这种广播
//  - 用普通 DNS-SD（NetService.resolve）解析不出来；
//  - 用普通 NWConnection 也连不上（参数里没有 P2P，够不着 awdl0）。
//  两个"失败"其实是同一个原因：解析侧没开 P2P。
//
//  v1.0.13 的改法：
//  1. 解析改用 NWConnection，并且 **同样打开 includePeerToPeer**；
//  2. 把广播里带的 NWInterface 一并记下来，需要时 requiredInterface 指定它；
//  3. NetService 只留作最后兜底（它永远解析不出 P2P 广播）；
//  4. 新增 LocalAddresses：把"本机自己的 IP"挑出来，只有连自己才能改自己的位置。
//

import Foundation
import Network
import Darwin

/// 一条 Bonjour 广播。
public struct RPPeer: Sendable {
    public var name: String
    /// 广播解析出的主机（可能是 IPv6 链路本地地址，带 %en0 后缀）
    public var host: String
    public var port: UInt16
    public var txt: [String: String]
    public var serviceType: String
    /// 广播来自哪块网卡（awdl0 / en0 …），诊断用
    public var interfaceName: String = ""

    public var display: String {
        let hostPart = host.isEmpty ? "?" : host
        let iface = interfaceName.isEmpty ? "" : " [\(interfaceName)]"
        return "\(name) → \(hostPart):\(port)\(iface)"
    }

    /// TXT 里的简要标识（flags / id 之类），只用于诊断展示。
    public var txtSummary: String {
        guard !txt.isEmpty else { return "" }
        return txt.keys.sorted().prefix(3)
            .map { (key: String) -> String in "\(key)=\(txt[key] ?? "")" }
            .joined(separator: " ")
    }
}

// MARK: - 本机地址

/// 枚举本机所有 IPv4 地址。
///
/// 用途：广播里可能混着**别的设备**（同一 Wi-Fi 下的其他 iPhone / Mac）。
/// 只有解析结果落在本机自己的地址上，才说明「这条广播是我自己」，连它才有意义。
public enum LocalAddresses {

    public static func ipv4() -> Set<String> {
        var result = Set<String>()
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return result }
        defer { freeifaddrs(head) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let size = socklen_t(buffer.count)
            if getnameinfo(addr, socklen_t(MemoryLayout<sockaddr_in>.size),
                           &buffer, size, nil, 0, NI_NUMERICHOST) == 0 {
                let text = String(cString: buffer)
                if !text.isEmpty { result.insert(text) }
            }
        }
        return result
    }
}

public enum RemotePairingBrowser {

    /// 与宿主 Info.plist 的 NSBonjourServices 对齐：
    /// `_remotepairing._tcp` 是 iOS 17+ 的 RSD 入口。
    ///
    /// 只保留这一个：`_remoted._tcp` 是 macOS 那一套，宿主 plist 里并没有声明它，
    /// 浏览未声明的类型会被系统按策略直接拒掉（PolicyDenied），纯噪音。
    public static let serviceTypes = ["_remotepairing._tcp"]

    private static let queue = DispatchQueue(label: "wrappin.rpp.browse", qos: .userInitiated)

    // 一次连接尝试里会被问很多遍（RSD 探测、兜底探测、各条链路），
    // 缓存一小会儿，别每次都等整个浏览窗口。
    private static let cacheLock = NSLock()
    private static var cachedPeers: [RPPeer] = []
    private static var cachedAt = Date.distantPast
    private static let cacheTTL: TimeInterval = 25

    // MARK: - 对外

    /// 同步浏览（调用方在后台线程）。
    ///
    /// - Parameter deep: 是否真的去解析端口。`false` 只浏览不解析（启动期探活用，省时间）。
    public static func discover(forceRefresh: Bool = false,
                                timeout: TimeInterval = 2.0,
                                deep: Bool = true) -> [RPPeer] {
        cacheLock.lock()
        if !forceRefresh, deep, Date().timeIntervalSince(cachedAt) < cacheTTL {
            let hit = cachedPeers
            cacheLock.unlock()
            if !hit.isEmpty {
                TraceLog.step("mDNS：用缓存（\(hit.count) 个广播）")
                return hit
            }
        } else {
            cacheLock.unlock()
        }

        var raw: [(name: String, endpoint: NWEndpoint, iface: NWInterface?, type: String, domain: String, txt: [String: String])] = []
        let lock = NSLock()
        var browsers: [NWBrowser] = []

        for type in serviceTypes {
            let params = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
            params.includePeerToPeer = true
            let browser = NWBrowser(for: .bonjour(type: type, domain: nil), using: params)
            // 浏览失败（本地网络权限被拒 / NSBonjourServices 没声明该类型）时
            // browseResultsChangedHandler 一次都不会被调用，结果就是「0 条广播」，
            // 光看结果分不出「没设备」还是「没权限」。这里把状态和错误原样记下来。
            browser.stateUpdateHandler = { state in
                switch state {
                case .failed(let error):
                    TraceLog.step("mDNS：\(type) 浏览失败 \(error)")
                case .waiting(let error):
                    TraceLog.step("mDNS：\(type) 等待中 \(error)")
                default:
                    break
                }
            }
            browser.browseResultsChangedHandler = { results, _ in
                for result in results {
                    var txt: [String: String] = [:]
                    if case let .bonjour(record) = result.metadata {
                        txt = record.dictionary
                    }
                    var iface: NWInterface?
                    if case let .service(_, _, _, interface) = result.endpoint {
                        iface = interface
                    }
                    let key = "\(result.endpoint)"
                    lock.lock()
                    if !raw.contains(where: { "\($0.endpoint)" == key }) {
                        let parts = serviceParts(result.endpoint)
                        raw.append((parts.name, result.endpoint, iface, type, parts.domain, txt))
                    }
                    lock.unlock()
                }
            }
            browser.start(queue: queue)
            browsers.append(browser)
        }

        // 用 DispatchGroup 当计时器：到点取消浏览，再回去取结果
        let activeBrowsers = browsers
        let gate = DispatchGroup()
        gate.enter()
        queue.asyncAfter(deadline: .now() + timeout) {
            activeBrowsers.forEach { $0.cancel() }
            gate.leave()
        }
        _ = gate.wait(timeout: .now() + timeout + 2.0)

        lock.lock()
        let snapshot = raw
        lock.unlock()

        TraceLog.step("mDNS：\(serviceTypes.joined(separator: " / ")) 命中 \(snapshot.count) 个广播")
        for item in snapshot.prefix(4) {
            let iface = item.iface?.name ?? "-"
            TraceLog.step("mDNS：· \(item.name) [\(iface)] domain=\(item.domain)")
        }

        guard deep else { return [] }

        // 解析端口：P2P 连接反查优先，NetService 兜底。
        var peers: [RPPeer] = []
        for item in snapshot.prefix(3) {
            var peer: RPPeer?
            let ifaceName = item.iface?.name ?? ""

            if let viaP2P = resolveViaConnection(item.endpoint, interface: item.iface,
                                                 name: item.name, type: item.type,
                                                 txt: item.txt, peerToPeer: true) {
                peer = viaP2P
                TraceLog.step("mDNS：P2P 反查 \(item.name) → \(viaP2P.host):\(viaP2P.port) [\(ifaceName)]")
            } else if let plain = resolveViaConnection(item.endpoint, interface: nil,
                                                       name: item.name, type: item.type,
                                                       txt: item.txt, peerToPeer: false) {
                peer = plain
                TraceLog.step("mDNS：直连反查 \(item.name) → \(plain.host):\(plain.port)")
            } else if let viaNS = resolveViaNetService(name: item.name, type: item.type, domain: item.domain) {
                peer = RPPeer(name: item.name, host: viaNS.host, port: viaNS.port,
                              txt: item.txt, serviceType: item.type, interfaceName: ifaceName)
                TraceLog.step("mDNS：NetService 解析 \(item.name) → \(viaNS.host):\(viaNS.port)")
            } else {
                TraceLog.step("mDNS：\(item.name) 三种解析都失败")
            }
            if let peer, peer.port != 0 { peers.append(peer) }
        }

        // 端口大的排前面：remotepairingd 通常取高位端口，优先试
        peers.sort { $0.port > $1.port }

        cacheLock.lock()
        cachedPeers = peers
        cachedAt = Date()
        cacheLock.unlock()
        return peers
    }

    public static func invalidateCache() {
        cacheLock.lock()
        cachedPeers = []
        cachedAt = .distantPast
        cacheLock.unlock()
    }

    /// 已缓存广播里的 RSD 端口（**只读缓存，不触发浏览**）。
    ///
    /// v1.0.48：给回环 VPN 探测用。宿主的判定是「10.7.0.1 + (49152 ∪ 所有已发现的动态端口)」
    /// （见 LoopbackVPNManager 的 rsdPorts），只看 49152 会在 RSD 端口漂移时误判「VPN 没开」。
    public static func cachedPorts() -> [UInt16] {
        cacheLock.lock()
        let peers = cachedPeers
        cacheLock.unlock()
        var seen = Set<UInt16>()
        var ports: [UInt16] = []
        for peer in peers where peer.port != 0 && seen.insert(peer.port).inserted {
            ports.append(peer.port)
        }
        return ports
    }

    // MARK: - 连接反查（主路径）

    /// 连一次广播地址，从 `currentPath.remoteEndpoint` 反查端口。
    ///
    /// 关键：参数里必须带 `includePeerToPeer`，否则连不上 AWDL 上的广播
    /// —— 这正是 v1.0.9 ~ v1.0.12 三轮都失败的原因。
    private static func resolveViaConnection(_ endpoint: NWEndpoint,
                                             interface: NWInterface?,
                                             name: String,
                                             type: String,
                                             txt: [String: String],
                                             peerToPeer: Bool,
                                             timeout: TimeInterval = 1.8) -> RPPeer? {
        let sem = DispatchSemaphore(value: 0)
        let state = ConnectionState()

        let params = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        params.includePeerToPeer = peerToPeer
        if peerToPeer, let interface { params.requiredInterface = interface }

        let connection = NWConnection(to: endpoint, using: params)
        connection.stateUpdateHandler = { update in
            switch update {
            case .ready:
                guard state.claim() else { return }
                if case let .hostPort(host, port)? = connection.currentPath?.remoteEndpoint {
                    state.peer = RPPeer(name: name,
                                        host: hostText(host),
                                        port: port.rawValue,
                                        txt: txt,
                                        serviceType: type,
                                        interfaceName: interface?.name ?? "")
                } else {
                    state.note = "已连通但 remoteEndpoint 不是 hostPort"
                }
                sem.signal()
            case .failed(let error):
                guard state.claim() else { return }
                state.note = "\(error)"
                sem.signal()
            case .waiting(let error):
                // 不要在这里 claim：等待态之后还可能变 ready
                state.note = "等待 \(error)"
            default:
                break
            }
        }
        connection.start(queue: queue)

        let outcome = sem.wait(timeout: .now() + timeout)
        connection.cancel()
        if outcome == .timedOut {
            if let note = state.note { TraceLog.step("mDNS：\(name) 超时（\(note)）") }
            return nil
        }
        if state.peer == nil, let note = state.note {
            TraceLog.step("mDNS：\(name) 未取到端口（\(note)）")
        }
        return state.peer
    }

    private final class ConnectionState {
        private let lock = NSLock()
        private var done = false
        var peer: RPPeer?
        var note: String?

        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    // MARK: - NetService 解析（兜底）

    /// Bonjour 的正规解析：`resolve` 回调里直接给 port + addresses。
    /// 它解析不出 P2P/AWDL 上的广播，所以只当兜底。
    /// NetService 依赖调用线程的 RunLoop 投递回调，这里开一条专用线程跑自己的 RunLoop。
    private static func resolveViaNetService(name: String,
                                             type: String,
                                             domain: String,
                                             timeout: TimeInterval = 2.0) -> (host: String, port: UInt16)? {
        let service = NetService(domain: domain.isEmpty ? "local." : domain,
                                 type: type,
                                 name: name)
        let box = ResolverBox()
        service.delegate = box

        let thread = Thread {
            service.schedule(in: .current, forMode: .default)
            service.resolve(withTimeout: timeout)
            let deadline = Date().addingTimeInterval(timeout + 0.8)
            while !box.done && Date() < deadline {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
            }
            service.stop()
            box.finish()
        }
        thread.name = "wrappin.netservice"
        thread.stackSize = 512 * 1024
        thread.start()

        _ = box.semaphore.wait(timeout: .now() + timeout + 2.0)
        guard box.resolved else {
            let reason = box.failureCode.map { "code \($0)" } ?? "回调超时"
            TraceLog.step("mDNS：NetService 没拿到结果（\(reason)）")
            return nil
        }

        let ipv4 = service.addresses?.lazy.compactMap { Self.ipv4Text(from: $0) }.first
        let host = ipv4 ?? service.hostName ?? ""
        let port = UInt16(truncatingIfNeeded: service.port)
        guard port != 0 else { return nil }
        return (host, port)
    }

    private final class ResolverBox: NSObject, NetServiceDelegate {
        let semaphore = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var _done = false
        private var _resolved = false
        private(set) var failureCode: Int?

        var done: Bool { lock.lock(); defer { lock.unlock() }; return _done }
        var resolved: Bool { lock.lock(); defer { lock.unlock() }; return _resolved }

        func finish() {
            lock.lock(); _done = true; lock.unlock()
            semaphore.signal()
        }

        func netServiceDidResolveAddress(_ sender: NetService) {
            lock.lock(); _resolved = true; lock.unlock()
            semaphore.signal()
        }

        func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
            lock.lock()
            failureCode = errorDict[NetService.errorCode]?.intValue
            lock.unlock()
            semaphore.signal()
        }
    }

    // MARK: - 小工具

    private static func serviceParts(_ endpoint: NWEndpoint) -> (name: String, domain: String) {
        if case let .service(name, _, domain, _) = endpoint { return (name, domain) }
        return ("\(endpoint)", "")
    }

    private static func hostText(_ host: NWEndpoint.Host) -> String {
        let text = "\(host)"
        // IPv6 链路本地会带 %en0，拿去 inet_pton 会失败，先切掉
        return text.split(separator: "%").first.map(String.init) ?? text
    }

    /// 从 NetService.addresses 里取 IPv4 点分字符串。
    private static func ipv4Text(from data: Data) -> String? {
        guard data.count >= MemoryLayout<sockaddr_in>.size else { return nil }
        return data.withUnsafeBytes { raw -> String? in
            guard let base = raw.baseAddress else { return nil }
            let sa = base.assumingMemoryBound(to: sockaddr.self)
            guard sa.pointee.sa_family == sa_family_t(AF_INET) else { return nil }
            let sin = base.assumingMemoryBound(to: sockaddr_in.self)
            var addr = sin.pointee.sin_addr
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
            let text = String(cString: buffer)
            return text.isEmpty ? nil : text
        }
    }
}
