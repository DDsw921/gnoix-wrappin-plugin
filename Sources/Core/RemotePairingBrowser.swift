//
//  RemotePairingBrowser.swift
//  WrapPinLocation
//
//  找到设备真正的 remotepairing 端口。
//
//  —— 这一步为什么必须有 ——
//  之前所有隧道尝试都往 10.7.0.1:62078（lockdownd）和 10.7.0.1:49152 打，全都失败。
//  原因在 idevice.h 的注释里写得很清楚：
//
//      tunnel_create_rppairing —— "Creates a tunnel over the network via raw
//      RPPairing protocol. **Use this when connecting to a device discovered via
//      `_remotepairing._tcp`**. The connection goes: direct TCP → RPPairing (JSON)
//      → tunnel."
//
//  也就是说它要的是设备 remotepairingd 的地址，而不是 lockdownd。
//  iOS 17 的 remotepairingd 端口是**每次动态分配**的，只能靠 Bonjour 广播拿到。
//  宿主的 Info.plist 里确实声明了 `_remotepairing._tcp`（NSBonjourServices），
//  说明宿主自己也是这么找的。
//
//  拿到端口后，主机部分优先用 127.0.0.1（设备自己就是本机，不需要任何 VPN），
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
            .map { "\($0)=\(txt[$0] ?? "")" }
            .joined(separator: " ")
    }
}

public enum RemotePairingBrowser {

    /// 与宿主 Info.plist 的 NSBonjourServices 对齐：
    /// `_remotepairing._tcp` 是 iOS 17+ 的 RSD 入口，`_remoted._tcp` 是 macOS 那一套。
    public static let serviceTypes = ["_remotepairing._tcp", "_remoted._tcp"]

    private static let queue = DispatchQueue(label: "wrappin.rpp.browse", qos: .userInitiated)

    // MARK: - 对外

    /// 同步浏览（调用方在后台线程），最多等 `timeout` 秒。
    public static func discover(timeout: TimeInterval = 2.5) -> [RPPeer] {
        var raw: [(name: String, endpoint: NWEndpoint, type: String, txt: [String: String])] = []
        let lock = NSLock()
        var browsers: [NWBrowser] = []

        for type in serviceTypes {
            let params = NWParameters.tcp
            params.includePeerToPeer = true
            let browser = NWBrowser(for: .bonjour(type: type, domain: nil), using: params)
            browser.browseResultsChangedHandler = { results, _ in
                for result in results {
                    var txt: [String: String] = [:]
                    if case let .bonjour(record) = result.metadata {
                        txt = record.dictionary
                    }
                    let name = nameOf(result.endpoint)
                    let key = "\(result.endpoint)"
                    lock.lock()
                    if !raw.contains(where: { "\($0.endpoint)" == key }) {
                        raw.append((name, result.endpoint, type, txt))
                    }
                    lock.unlock()
                }
            }
            browser.start(queue: queue)
            browsers.append(browser)
        }

        // 用 DispatchGroup 当计时器：到点取消浏览，再回去取结果
        let gate = DispatchGroup()
        gate.enter()
        queue.asyncAfter(deadline: .now() + timeout) {
            browsers.forEach { $0.cancel() }
            gate.leave()
        }
        _ = gate.wait(timeout: .now() + timeout + 2.0)

        lock.lock()
        let snapshot = raw
        lock.unlock()

        TraceLog.step("mDNS：\(serviceTypes.joined(separator: " / ")) 命中 \(snapshot.count) 个广播")

        // 逐个解析出端口（NWBrowser 只给服务名，端口要连一次才知道）
        var peers: [RPPeer] = []
        for item in snapshot {
            if let peer = resolve(item.endpoint, name: item.name, type: item.type, txt: item.txt) {
                peers.append(peer)
            }
        }
        // 端口大的排前面：remotepairingd 通常取高位端口，优先试
        peers.sort { $0.port > $1.port }
        return peers
    }

    // MARK: - 解析

    private static func resolve(_ endpoint: NWEndpoint,
                                name: String,
                                type: String,
                                txt: [String: String],
                                timeout: TimeInterval = 1.6) -> RPPeer? {
        let sem = DispatchSemaphore(value: 0)
        let state = ResolveState()
        let connection = NWConnection(to: endpoint, using: .tcp)

        connection.stateUpdateHandler = { update in
            // ready / failed / cancelled 只会认第一个，避免重复 signal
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

    private static func nameOf(_ endpoint: NWEndpoint) -> String {
        if case let .service(name, _, _, _) = endpoint { return name }
        return "\(endpoint)"
    }

    private static func hostText(_ host: NWEndpoint.Host) -> String {
        let text = "\(host)"
        // IPv6 链路本地会带 %en0，拿去 inet_pton 会失败，先切掉
        return text.split(separator: "%").first.map(String.init) ?? text
    }

    /// 解析回调里的「只认第一次」小状态机。
    private final class ResolveState {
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
}
