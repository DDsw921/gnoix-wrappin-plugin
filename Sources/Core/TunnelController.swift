//
//  TunnelController.swift
//  WrapPinLocation
//
//  v1.0.43：把「宿主回环 VPN 的 10.7.0.1」重新放回候选列表（只当地址用）。
//
//  为什么回滚上一版的判断（同一份真机日志 20261222_141257 里的历史段落）：
//    · 12:05:53 / 12:06:35 / 12:37:37 三次，走 10.7.0.1:52748 建隧道**成功**：
//      服务 85 个 → DTX 六步握手完成 → LocationSimulation 通道就绪 → 坐标写入成功；
//    · 同一天 14:10 / 14:12（v1.0.42 已经把这条路删掉）连 127.0.0.1:52748 与
//      192.168.80.128:52748 都是「TCP 接受后立刻 RST」。
//  结论：iOS 的 remotepairingd 不接受「本机回环自连」，只有经过 TUN 的那条才通。
//  所以 v1.0.42「整层是假的」这个判断是错的 —— 真正假的只有 62078 那个端口的
//  SYN-ACK，RSD 端口是好的。
//
//  但「拉起宿主扩展 / 管 VPN」这套东西仍然是无效的（插件是动态库，带不了 Packet Tunnel
//  扩展），那部分不再恢复。
//
//  v1.0.46：宿主 1.3.40 把回环 VPN 做成了正式功能（10.7.0.1 → 10.7.0.2、监听 62078），
//  插件仍然拿不到宿主的开关状态，但可以自己看网卡 + 探端口 —— 见 LoopbackVPN.swift。
//  地址顺序：10.7.0.1（宿主开了回环 VPN 才有）→ 127.0.0.1 → 设备自己的局域网地址。
//
//  v1.0.48：宿主其实是**两条**回环通道 —— 62078（Lockdown，定位模拟用）与
//  49152 ∪ mDNS 动态端口（RSD，服务枚举 / DTX 用）。探测端口集合改走
//  LoopbackVPN.probePorts()，不再写死两个固定口。
//

import Foundation
import GnoixPluginKit

public enum TunnelState: Equatable {
    case unknown
    case disconnected
    case connecting
    case connected(String)
    case failed(String)

    public var label: String {
        switch self {
        case .unknown: return "未检测"
        case .disconnected: return "未连接"
        case .connecting: return "正在连接…"
        case .connected(let detail): return "就绪（\(detail)）"
        case .failed(let reason): return reason
        }
    }

    public var isReady: Bool {
        if case .connected = self { return true }
        return false
    }
}

@MainActor
public final class TunnelController {

    /// 设备侧 RSD / remoted 端口。
    public static let remotePairingPort: UInt16 = 49_152
    public static let lockdownPort: UInt16 = 62_078

    /// 自连地址：设备就是本机，直连 127.0.0.1 是理论最短路径。
    public static let selfHost = "127.0.0.1"

    /// 宿主回环 VPN（LocalDevVPN / utun）的网关地址。
    ///
    /// 真机上 iOS 的 remotepairingd **不接受**从 127.0.0.1 自连（TCP 接受后立刻 RST），
    /// 只有这条 TUN 上的地址能真正建起 RSD 隧道。宿主没开 VPN 时这里不可达，
    /// 预检会超时并自动跳到后面的候选 —— 所以它只是一个「先试试」的地址，不是闸门。
    public static let loopbackGateway = "10.7.0.1"

    private let preferences: GnoixPreferencesProviding
    private let logger: GnoixLogging

    public private(set) var state: TunnelState = .unknown

    public init(preferences: GnoixPreferencesProviding, logger: GnoixLogging) {
        self.preferences = preferences
        self.logger = logger
    }

    // MARK: 检测

    /// 探一次本机 49152。**只用来解释问题，不作为前置闸门。**
    ///
    /// 49152 是 remoted 的固定端口，没连开发者服务时本来就是拒绝连接的；
    /// 真正要连的是 mDNS 广播里那个动态端口（RSDTunnel 自己去找）。
    /// 所以这里不通也不代表不能模拟定位 —— v1.0.41 之前把它当闸门，
    /// 结果「隧道合成 SYN-ACK → 误判就绪 → 建链失败」和「真的没监听 → 直接中止」
    /// 两种误判同时存在，反而把真实原因藏起来了。
    ///
    /// v1.0.46：回环 VPN 的识别改走 `LoopbackVPN.inspect()` ——
    /// 先看网卡里有没有 10.7.x（宿主 1.3.40 的回环 VPN 会给本机下发 10.7.0.1），
    /// 再探宿主的 62078 与 remoted 的 49152。三个状态（没开 / 有地址没握手 / 真通）
    /// 现在能在状态卡片和诊断日志里分开显示，不再混成一句「不可连」。
    public func probe() async -> TunnelState {
        let result = await Task.detached(priority: .userInitiated) { () -> (LoopbackVPNStatus, Bool, String) in
            let vpn = LoopbackVPN.inspect()
            let loop = LinkProbe.canConnect(host: TunnelController.selfHost,
                                            port: 49_152, timeout: 0.4)
            return (vpn, loop.ok, loop.reason)
        }.value

        let vpn = result.0
        switch vpn.phase {
        case .reachable:
            let iface = vpn.interface.map { " @ \($0)" } ?? ""
            let port = vpn.port.map { "，\($0)（\(LoopbackVPN.channelName(for: $0))）可连" } ?? ""
            state = .connected("宿主回环 VPN 已连接（\(vpn.address ?? TunnelController.loopbackGateway)\(iface)\(port)）")
        case .addressOnly:
            state = .failed("回环 VPN 已下发 \(vpn.address ?? TunnelController.loopbackGateway)，端口还没响应（等几秒重试）")
        case .off:
            // VPN 没开时 127.0.0.1:49152 偶尔能连上（隧道 SYN-ACK 假象），仅作参考不当作就绪。
            if result.1 {
                state = .connected("直连本机 127.0.0.1:49152 可连")
            } else {
                state = .disconnected
            }
        }

        logger.log("[WrapPin] 本机探测：\(vpn.label)", level: .info, tag: "tunnel")
        for line in vpn.detailLines {
            logger.log("[WrapPin] \(line)", level: .info, tag: "tunnel")
        }
        logger.log("[WrapPin] 纯回环：\(result.2)", level: .info, tag: "tunnel")
        return state
    }

    /// 现在没有「通道」需要准备：直接放行，让 RSD 用真实错误说话。
    public func ensureReady() async -> TunnelState {
        state = .connected("直连本机 127.0.0.1")
        return state
    }
}
