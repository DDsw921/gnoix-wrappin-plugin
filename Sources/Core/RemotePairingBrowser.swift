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
//  —— v1.0.10 修的是解析这一环 ——
//  v1.0.9 用 NWBrowser 拿到服务名后，靠 NWConnection 真连一次、再从
//  currentPath.remoteEndpoint 反查端口。真机实测：广播能搜到 2 条，但两条都解析不出
//  端口（广播里是链路本地 IPv6，TCP 连不上就永远到不了 .ready）。
//  改用 NetService（Bonjour 的正规解析接口）—— resolve 回调直接把 port 和
//  addresses 一起给出来，不需要连得上。
//
//  解析出来的端口优先配 127.0.0.1（设备自己就是本机，不需要任何 VPN），
//  再退回宿主的回环通道地址。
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

    public var display: String {
        let hostPart = host.isEmpty ? "?" : host
        return "\(name) → \(hostPart):\(port)"
    }

    /// TXT 里的简要标识（flags / id 之类），只用于诊断展示。
    public var txtSummary: String {
        guard !txt.isEmpty else { return "" }
        return txt.keys.sorted().prefix(3)
            .map { (key: String) -> String in "\(key)=\(txt[key] ?? "")" }
            .joined(separator: " ")
    }
}

public enum RemotePairingBrowser {

    /// 与宿主 Info.plist 的 NSBonjourServices 对齐：
    /// `_remotepairing._tcp` 是 iOS 17+ 的 RSD 入口。
    ///
    /// 只保留这一个：`_remoted._tcp` 是 macOS 那一套，宿主 plist 里并没有声明它，
    /// 浏览未声明的类型会被系统按策略直接拒掉（PolicyDenied），既拿不到结果，
    /// 又会在诊断里多出一条噪音，反而掩盖真正的问题。
    public static let serviceTypes = ["_remotepairing._tcp"]

    private static let queue = DispatchQueue(label: "wrappin.rpp.browse", qos: .userInitiated)

    // 一次连接尝试里会被问很多遍（RSD 探测、兜底探测、各条链路），
    // 缓存一小会儿，别每次都等 2.5 秒的浏览窗口。
    private static let cacheLock = NSLock()
    private static var cachedPeers: [RPPeer] = []
    private static var cachedAt = Date.distantPast
    private static let cacheTTL: TimeInterval = 25

    // MARK: - 对外

    /// 同步浏览（调用方在后台线程），最多等 `timeout` 秒。
    public static func discover(forceRefresh: Bool = false,
                                timeout: TimeInterval = 2.5) -> [RPPeer] {
        cacheLock.lock()
        if !forceRefresh, Date().timeIntervalSince(cachedAt) < cacheTTL {
            let hit = cachedPeers
            cacheLock.unlock()
            if !hit.isEmpty {
                TraceLog.step("mDNS：用缓存（\(hit.count) 个广播）")
                return hit
            }
            // 缓存里是空的也照常再试一次：可能刚开开发者模式
        } else {
            cacheLock.unlock()
        }

        var raw: [(name: String, endpoint: NWEndpoint, type: String, domain: String, txt: [String: String])] = []
        let lock = NSLock()
        var browsers: [NWBrowser] = []

        for type in serviceTypes {
            let params = NWParameters.tcp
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
                    let key = "\(result.endpoint)"
                    lock.lock()
                    if !raw.contains(where: { "\($0.endpoint)" == key }) {
                        let parts = serviceParts(result.endpoint)
                        raw.append((parts.name, result.endpoint, type, parts.domain, txt))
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
        for item in snapshot.prefix(3) {
            TraceLog.step("mDNS：· \(item.name) [\(item.type)] domain=\(item.domain)")
        }

        // 逐个解析出端口。优先 NetService（不用连通就能拿到 port），
        // 退而求其次用 NWConnection 连一次反查。
        var peers: [RPPeer] = []
        for item in snapshot {
            var peer: RPPeer?
            if let resolved = resolveViaNetService(name: item.name, type: item.type, domain: item.domain) {
                peer = RPPeer(name: item.name,
                              host: resolved.host,
                              port: resolved.port,
                              txt: item.txt,
                              serviceType: item.type)
                TraceLog.step("mDNS：解析 \(item.name) → \(resolved.host):\(resolved.port)")
            } else if let fallback = resolveViaConnection(item.endpoint, name: item.name, type: item.type, txt: item.txt) {
                peer = fallback
                TraceLog.step("mDNS：连接反查 \(item.name) → \(fallback.host):\(fallback.port)")
            } else {
                TraceLog.step("mDNS：\(item.name) 解析失败（NetService 与连接反查都不成）")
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

    // MARK: - NetService 解析（主路径）

    /// Bonjour 的正规解析：`resolve` 回调里直接给 port + addresses，
    /// 不需要真能连上那个地址。NetService 依赖调用线程的 RunLoop 投递回调，
    /// 所以这里开一条专用线程跑自己的 RunLoop。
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
        guard box.resolved else { return nil }

        // 优先挑 IPv4（共享 inet_pton 只支持 IPv4），没有就退回主机名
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
            TraceLog.step("mDNS：NetService 未解析（\(errorDict[NetService.errorCode] ?? 0)）")
            semaphore.signal()
        }
    }

    // MARK: - 连接反查（兜底）

    private static func resolveViaConnection(_ endpoint: NWEndpoint,
                                             name: String,
                                             type: String,
                                             txt: [String: String],
                                             timeout: TimeInterval = 1.6) -> RPPeer? {
        let sem = DispatchSemaphore(value: 0)
        let state = ConnectionState()
        let connection = NWConnection(to: endpoint, using: .tcp)

        connection.stateUpdateHandler = { update in
            // ready / failed / cancelled 只认第一个，避免重复 signal
            guard state.claim() else { return }
            if case .ready = update,
               case let .hostPort(host, port)? = connection.currentPath?.remoteEndpoint {
                state.peer = RPPeer(name: name,
                                    host: hostText(host),
                                    port: port.rawValue,
                                    txt: txt,
                                    serviceType: type)
            }
            sem.signal()
        }
        connection.start(queue: queue)
        _ = sem.wait(timeout: .now() + timeout)
        connection.cancel()
        return state.peer
    }

    private final class ConnectionState {
        private let lock = NSLock()
        private var done = false
        var peer: RPPeer?

        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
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
