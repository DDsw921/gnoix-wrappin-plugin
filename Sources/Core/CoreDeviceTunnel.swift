//
//  CoreDeviceTunnel.swift
//  WrapPinLocation
//
//  用 CoreDeviceProxy 建 RSD 隧道 —— **不依赖 mDNS**。
//
//  —— 为什么要多这一条路 ——
//  v1.0.9 / v1.0.10 都在赌 `_remotepairing._tcp` 的广播：先 mDNS 找端口，再
//  tunnel_create_rppairing。真机两轮结果自相矛盾（一次搜到 2 条但解析不出端口，
//  一次一条都没搜到），说明「广播在不在」本身就不受我们控制 ——
//  remotepairingd 只在特定条件下才广播。这条路不能当主路径。
//
//  宿主自己的做法完全不同，而且不碰 mDNS：
//      lockdown provider → CoreDeviceProxy（TLS）→ tunnel 请求 → adapter + handshake
//  头文件里对应的就是 tunnel_create_usb(lockdown_provider, &adapter, &handshake)，
//  注释写着「Creates a tunnel over USB via CoreDeviceProxy. No need to stop remoted.」
//  —— 名字里的 USB 只是因为 usbmuxd 通常来自 USB；它吃的其实是一个 **lockdown provider**，
//  所以把 provider 指向设备自己的 lockdownd（宿主回环通道 10.7.0.1:62078）同样成立。
//
//  —— 硬要求：Marco/Polo ——
//  宿主 SideFFI.swift 里那段注释是这条路的说明书：
//      「loopback VPN 过来的 lockdownd 连接会被系统当成网络 host，必须持续回答 Marco/Polo；
//        否则 CoreDeviceProxy 完成 TLS 后会在 tunnel 请求上被直接挂断。」
//  所以建隧道之前先 heartbeat_connect，再开一条常驻线程不停 get_marco → send_polo。
//  少了这一步，现象就是 v1.0.10 截图里那句 `Socket(Os { code: 32, kind: BrokenPipe })`。
//

import Foundation

// MARK: - Marco/Polo 保活

/// lockdownd 心跳。设备发 Marco，我们回 Polo。
///
/// 句柄创建与使用都在同一条线程里（`start()` 之后由线程独占），
/// 避免踩 idevice.h 里「handles are NOT thread safe」那条。
public final class HeartbeatKeeper {

    private let client: UnsafeMutableRawPointer
    private let getMarco: FnHeartbeatGetMarco
    private let sendPolo: FnErrVoidHandle

    private let lock = NSLock()
    private var running = true
    private var _rounds = 0
    private var _lastError: String?

    public var rounds: Int {
        lock.lock(); defer { lock.unlock() }
        return _rounds
    }

    public var lastError: String? {
        lock.lock(); defer { lock.unlock() }
        return _lastError
    }

    public var summary: String {
        if let error = lastError { return "心跳已停：\(error)" }
        return "心跳 \(rounds) 次"
    }

    init(client: UnsafeMutableRawPointer,
         getMarco: FnHeartbeatGetMarco,
         sendPolo: FnErrVoidHandle) {
        self.client = client
        self.getMarco = getMarco
        self.sendPolo = sendPolo
    }

    func start() {
        let thread = Thread { [weak self] in self?.loop() }
        thread.name = "wrappin.heartbeat"
        thread.stackSize = 256 * 1024
        thread.start()
    }

    public func stop() {
        lock.lock(); running = false; lock.unlock()
    }

    private var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    private func setError(_ text: String) {
        lock.lock(); _lastError = text; running = false; lock.unlock()
    }

    /// `heartbeat_get_marco` 会阻塞到设备发来 Marco，所以整段必须独占一条线程。
    private func loop() {
        let ffi = IDeviceFFI.shared
        var interval: UInt64 = 5
        while isRunning {
            var newInterval: UInt64 = interval
            if let error = getMarco(client, interval, &newInterval) {
                setError("get_marco 失败（\(ffi.sharedDescribe(error) ?? "未知")）")
                return
            }
            if newInterval > 0 {
                interval = min(max(newInterval, 1), 30)
            }
            if let error = sendPolo(client) {
                setError("send_polo 失败（\(ffi.sharedDescribe(error) ?? "未知")）")
                return
            }
            lock.lock(); _rounds += 1; lock.unlock()
        }
    }
}

// MARK: - 建隧道

enum CoreDeviceTunnel {

    /// 上一次失败的原因（拼进 RSDTunnel.lastFailure，让诊断页看得到）
    public private(set) static var lastFailure = ""

    /// provider → heartbeat → `tunnel_create_usb` → adapter + handshake。
    /// 失败返回 nil，过程写进 `notes` / `lastFailure`。
    static func open(symbols: IDeviceSymbols,
                     pairing: Data,
                     host: String,
                     port: UInt16,
                     hostname: String) -> RSDTunnel? {
        let ffi = IDeviceFFI.shared
        var notes: [String] = []

        func fail(_ note: String) -> RSDTunnel? {
            notes.append(note)
            TraceLog.step("CoreDevice：\(note)")
            lastFailure = notes.joined(separator: "\n")
            return nil
        }

        guard let providerNew = symbols.tcpProviderNew else {
            return fail("宿主未导出 idevice_tcp_provider_new")
        }
        guard let createTunnel = symbols.tunnelCreateUSB else {
            return fail("宿主未导出 tunnel_create_usb（CoreDeviceProxy 路线不可用）")
        }
        guard let pairingHandle = try? ffi.pairingHandle(from: pairing) else {
            return fail("配对文件解析失败")
        }

        // 1. lockdown provider（指向设备自己的 lockdownd，走宿主回环通道）
        TraceLog.step("CoreDevice：① 建 lockdown provider \(host):\(port)")
        var provider: UnsafeMutableRawPointer?
        let providerError = ffi.sharedSockaddr(host: host, port: port) { sock, _ in
            providerNew(sock, pairingHandle, hostname, &provider)
        }
        if let providerError {
            return fail("provider 失败：\(ffi.sharedDescribe(providerError) ?? "未知")")
        }
        guard let provider else {
            return fail("provider 为空")
        }
        TraceLog.step("CoreDevice：① provider 就绪")

        // 2. Marco/Polo 保活（没有它，CoreDeviceProxy 会在 tunnel 请求上被挂断）
        var keeper: HeartbeatKeeper?
        if let connectHeartbeat = symbols.heartbeatConnect,
           let getMarco = symbols.heartbeatGetMarco,
           let sendPolo = symbols.heartbeatSendPolo {
            var hbClient: UnsafeMutableRawPointer?
            TraceLog.step("CoreDevice：② heartbeat_connect")
            if let hbError = connectHeartbeat(provider, &hbClient) {
                let detail = ffi.sharedDescribe(hbError) ?? "未知"
                notes.append("heartbeat 连接失败：\(detail)")
                TraceLog.step("CoreDevice：② heartbeat 失败 \(detail)（继续试隧道）")
            } else if let hbClient {
                let made = HeartbeatKeeper(client: hbClient, getMarco: getMarco, sendPolo: sendPolo)
                made.start()
                keeper = made
                notes.append("Marco/Polo 保活已启动")
                TraceLog.step("CoreDevice：② 心跳线程已启动")
            }
        } else {
            notes.append("宿主缺少 heartbeat_get_marco / send_polo，跳过保活（大概率会被挂断）")
            TraceLog.step("CoreDevice：② 缺心跳符号")
        }

        // 3. CoreDeviceProxy → adapter + handshake
        TraceLog.step("CoreDevice：③ 调 tunnel_create_usb")
        var adapter: UnsafeMutableRawPointer?
        var handshake: UnsafeMutableRawPointer?
        let tunnelError = createTunnel(provider, &adapter, &handshake)
        if let tunnelError {
            let detail = ffi.sharedDescribe(tunnelError) ?? "未知"
            keeper?.stop()
            return fail("tunnel_create_usb 失败：\(detail)")
        }
        guard let adapter, let handshake else {
            keeper?.stop()
            return fail("tunnel_create_usb 未返回句柄")
        }
        TraceLog.step("CoreDevice：③ 隧道已建立")

        let made = RSDTunnel(symbols: symbols,
                             adapter: adapter,
                             handshake: handshake,
                             endpointText: "CoreDeviceProxy · \(host):\(port)")
        made.notes = notes
        made.heartbeat = keeper
        made.retainedProvider = provider
        made.loadServices()
        return made
    }
}
