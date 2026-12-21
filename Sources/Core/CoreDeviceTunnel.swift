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
//  remotepairingd 只在特定条件下才广播。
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
//  —— v1.0.13：整段加硬超时 ——
//  v1.0.12 真机日志把这条路判了刑：15:59:55.463 打出「② heartbeat_connect」之后
//  **一行日志都没有了**，直到 16:10 才有新记录；16:11:16 那次一模一样。
//  也就是说 `heartbeat_connect` 在本机 TCP provider 上会无限期阻塞，把整个建链拖死。
//  处理办法不是"绕过"，而是**不再同步调用**：整段（① provider → ② 心跳 → ③ tunnel）
//  丢到一条专用线程跑，主线程只等 `budget` 秒，等不到就判挂死、直接回退到别的路线。
//  卡住的线程按既有的"不释放句柄"策略留在后台 —— 强行 free 反而会 abort 整个宿主。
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
    private let startedAt = Date()

    public var rounds: Int {
        lock.lock(); defer { lock.unlock() }
        return _rounds
    }

    public var lastError: String? {
        lock.lock(); defer { lock.unlock() }
        return _lastError
    }

    public var summary: String {
        lock.lock()
        let error = _lastError
        let done = _rounds
        lock.unlock()
        if let error { return "心跳已停：\(error)" }
        // 一轮都没走完且已经过了 60 秒 → 设备压根没发 Marco
        if done == 0, Date().timeIntervalSince(startedAt) > 60 {
            return "心跳 60 秒无响应（设备没发 Marco）"
        }
        return "心跳 \(done) 次"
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
    ///
    /// 为什么不在这里再加一层超时：`idevice.h` 写着「句柄不是线程安全的，
    /// 必须在同一条线程使用」。把 `get_marco` 挪到另一条线程去等超时，
    /// 就等于让同一个句柄跨线程 —— 比挂死更容易直接崩。挂死本身是安全的：
    /// 这条线程只是停在后台等设备，不影响主流程，诊断面板会显示
    /// 「心跳 60 秒无响应」把这件事说清楚。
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

    /// 整条 CoreDeviceProxy 路线的硬预算（秒）。超了就当挂死。
    static let budget: TimeInterval = 8

    // MARK: 建链代次（v1.0.30）

    /// v1.0.29 真机闪退的根因就在这条路上，所以引入"代次"：
    /// 22:59:09 那次 `open` 8 秒超时、主线程已经放弃；可它的工作线程还阻塞在
    /// `heartbeat_connect` 里，45 秒后（22:59:54）心跳自己返回 TimedOut，
    /// **遗留线程接着往下执行 ③ tunnel_create_usb**，用一条早被放弃的 provider
    /// 去建 CoreDeviceProxy 隧道 —— 宿主直接 abort，日志正好断在
    /// 「③ 调 tunnel_create_usb」这一行。
    ///
    /// 处理：每次 `open` 递增代次；主线程超时放弃时把这个代次作废。
    /// 工作线程在**每个阻塞 FFI 调用返回后**先看自己还是不是当前代次，
    /// 不是就直接退出，绝不再碰后面的 `tunnel_create_usb`。
    private static let epochLock = NSLock()
    private static var currentEpoch = 0

    private static func nextEpoch() -> Int {
        epochLock.lock(); defer { epochLock.unlock() }
        currentEpoch += 1
        return currentEpoch
    }

    private static func invalidate(_ epoch: Int) {
        epochLock.lock()
        if currentEpoch == epoch { currentEpoch += 1 }
        epochLock.unlock()
    }

    private static func isCurrent(_ epoch: Int) -> Bool {
        epochLock.lock(); defer { epochLock.unlock() }
        return currentEpoch == epoch
    }

    /// 建链过程的中间产物，跨线程回传用
    private final class Outcome {
        let lock = NSLock()
        var notes: [String] = []
        var tunnel: RSDTunnel?
        var provider: UnsafeMutableRawPointer?
        var keeper: HeartbeatKeeper?

        func note(_ text: String) {
            lock.lock(); notes.append(text); lock.unlock()
        }
        var snapshot: [String] {
            lock.lock(); defer { lock.unlock() }
            return notes
        }
    }

    /// provider → heartbeat → `tunnel_create_usb` → adapter + handshake。
    /// 失败返回 nil，过程写进 `notes` / `lastFailure`。
    ///
    /// v1.0.13：整段跑在专用线程，主线程最多等 `budget` 秒。
    static func open(symbols: IDeviceSymbols,
                     pairing: Data,
                     host: String,
                     port: UInt16,
                     hostname: String) -> RSDTunnel? {
        let outcome = Outcome()
        let gate = DispatchSemaphore(value: 0)
        let epoch = nextEpoch()

        let worker = Thread {
            run(symbols: symbols, pairing: pairing, host: host,
                port: port, hostname: hostname, epoch: epoch, into: outcome)
            gate.signal()
        }
        worker.name = "wrappin.coredevice"
        worker.stackSize = 512 * 1024
        worker.start()

        if gate.wait(timeout: .now() + budget) == .timedOut {
            // 先作废代次：遗留线程下次从阻塞 FFI 返回时就知道该退出了，
            // 不会再去调 tunnel_create_usb 把宿主带崩。
            invalidate(epoch)
            let trail = outcome.snapshot
            var lines = ["\(Int(budget)) 秒内没建起来，判定挂死"]
            if let last = trail.last { lines.append("卡在：\(last)") }
            lines.append(contentsOf: trail.dropLast())
            lastFailure = lines.joined(separator: "\n")
            TraceLog.step("CoreDevice：⏱ 超时（\(Int(budget)) 秒），放弃这条路")
            // 卡住的线程按"不释放句柄"策略留在后台，绝不强杀 ——
            // 强行 free 会命中 Rust Drop 里的 unwrap，直接把宿主 abort 掉。
            return nil
        }

        if let tunnel = outcome.tunnel {
            tunnel.notes = outcome.snapshot
            tunnel.heartbeat = outcome.keeper
            tunnel.retainedProvider = outcome.provider
            tunnel.loadServices()
            lastFailure = ""
            return tunnel
        }

        lastFailure = outcome.snapshot.joined(separator: "\n")
        return nil
    }

    /// 真正干活的那段，跑在 `wrappin.coredevice` 线程上。
    private static func run(symbols: IDeviceSymbols,
                            pairing: Data,
                            host: String,
                            port: UInt16,
                            hostname: String,
                            epoch: Int,
                            into outcome: Outcome) {
        let ffi = IDeviceFFI.shared

        /// 每个阻塞 FFI 返回后的统一出口检查：主线程已经放弃这次尝试了吗？
        /// 注意这里只做「退出」，绝不 free 任何句柄 —— 强行释放会命中 Rust Drop
        /// 里的 unwrap，反而把宿主 abort 掉。
        func abandoned() -> Bool {
            guard isCurrent(epoch) else {
                outcome.note("已放弃（新一轮建链已开始），遗留线程退出")
                TraceLog.step("CoreDevice：⏹ 已被放弃，线程退出（不再建隧道）")
                return true
            }
            return false
        }

        if abandoned() { return }

        guard let providerNew = symbols.tcpProviderNew else {
            outcome.note("宿主未导出 idevice_tcp_provider_new")
            TraceLog.step("CoreDevice：宿主未导出 idevice_tcp_provider_new")
            return
        }
        guard let createTunnel = symbols.tunnelCreateUSB else {
            outcome.note("宿主未导出 tunnel_create_usb（CoreDeviceProxy 路线不可用）")
            TraceLog.step("CoreDevice：宿主未导出 tunnel_create_usb")
            return
        }
        guard let pairingHandle = try? ffi.pairingHandle(from: pairing) else {
            outcome.note("配对文件解析失败")
            TraceLog.step("CoreDevice：配对文件解析失败")
            return
        }

        // 1. lockdown provider（指向设备自己的 lockdownd，走宿主回环通道）
        outcome.note("① 建 lockdown provider \(host):\(port)")
        TraceLog.step("CoreDevice：① 建 lockdown provider \(host):\(port)")
        var provider: UnsafeMutableRawPointer?
        let providerError = ffi.sharedSockaddr(host: host, port: port) { sock, _ in
            providerNew(sock, pairingHandle, hostname, &provider)
        }
        if let providerError {
            let detail = ffi.sharedDescribe(providerError) ?? "未知"
            outcome.note("① provider 失败：\(detail)")
            TraceLog.step("CoreDevice：① provider 失败 \(detail)")
            return
        }
        guard let provider else {
            outcome.note("① provider 为空")
            TraceLog.step("CoreDevice：① provider 为空")
            return
        }
        outcome.provider = provider
        outcome.note("① provider 就绪")
        TraceLog.step("CoreDevice：① provider 就绪")
        if abandoned() { return }

        // 2. Marco/Polo 保活（没有它，CoreDeviceProxy 会在 tunnel 请求上被挂断）
        if let connectHeartbeat = symbols.heartbeatConnect,
           let getMarco = symbols.heartbeatGetMarco,
           let sendPolo = symbols.heartbeatSendPolo {
            var hbClient: UnsafeMutableRawPointer?
            outcome.note("② heartbeat_connect")
            TraceLog.step("CoreDevice：② heartbeat_connect")
            if let hbError = connectHeartbeat(provider, &hbClient) {
                let detail = ffi.sharedDescribe(hbError) ?? "未知"
                outcome.note("② heartbeat 连接失败：\(detail)（继续试隧道）")
                TraceLog.step("CoreDevice：② heartbeat 失败 \(detail)（继续试隧道）")
                // ← v1.0.29 就是漏了这一步：心跳阻塞几十秒后才返回，
                //   此时这次尝试早被放弃，必须就地退出。
                if abandoned() { return }
            } else if let hbClient {
                if abandoned() { return }
                let made = HeartbeatKeeper(client: hbClient, getMarco: getMarco, sendPolo: sendPolo)
                made.start()
                outcome.keeper = made
                outcome.note("② Marco/Polo 保活已启动")
                TraceLog.step("CoreDevice：② 心跳线程已启动")
            }
        } else {
            outcome.note("② 宿主缺少 heartbeat_get_marco / send_polo，跳过保活（大概率会被挂断）")
            TraceLog.step("CoreDevice：② 缺心跳符号")
        }

        // 3. CoreDeviceProxy → adapter + handshake
        if abandoned() { return }
        outcome.note("③ tunnel_create_usb")
        TraceLog.step("CoreDevice：③ 调 tunnel_create_usb")
        var adapter: UnsafeMutableRawPointer?
        var handshake: UnsafeMutableRawPointer?
        let tunnelError = createTunnel(provider, &adapter, &handshake)
        if let tunnelError {
            let detail = ffi.sharedDescribe(tunnelError) ?? "未知"
            outcome.keeper?.stop()
            outcome.note("③ tunnel_create_usb 失败：\(detail)")
            TraceLog.step("CoreDevice：③ 失败 \(detail)")
            return
        }
        guard let adapter, let handshake else {
            outcome.keeper?.stop()
            outcome.note("③ tunnel_create_usb 未返回句柄")
            TraceLog.step("CoreDevice：③ 未返回句柄")
            return
        }
        // 隧道建好了但这次尝试已经被放弃：句柄就地丢弃（不 free），
        // 也不回传给主线程，避免主线程拿着一条没人管的隧道。
        if abandoned() {
            outcome.keeper?.stop()
            return
        }
        TraceLog.step("CoreDevice：③ 隧道已建立")

        outcome.tunnel = RSDTunnel(symbols: symbols,
                                   adapter: adapter,
                                   handshake: handshake,
                                   endpointText: "CoreDeviceProxy · \(host):\(port)")
    }
}
