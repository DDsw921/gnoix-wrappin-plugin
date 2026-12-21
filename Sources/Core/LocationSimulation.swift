//
//  LocationSimulation.swift
//  WrapPinLocation
//
//  自己拼出来的定位模拟协议。
//
//  为什么需要它：宿主的 IDevice.framework 没有编译 location_simulation_* 与
//  lockdown_location_simulation_*（实测：9.18MB 的 Rust 二进制里连符号字符串都不存在，
//  而 idevice.h 是新版本、含这些声明 —— 头与库不同步）。所以不能靠 dlsym 拿封装好的
//  函数，只能拿底层原语自己走一遍协议。
//
//  iOS 16 及以下的 com.apple.dt.simulatelocation 协议很简单：
//    1. idevice_tcp_provider_new(10.7.0.1:62078, 配对文件) → provider
//    2. lockdownd_connect(provider)                        → lockdownd client
//    3. lockdownd_start_service(client, "com.apple.dt.simulatelocation") → 端口
//    4. 裸 TCP 连到该端口
//    5. 直接写一个 binary plist：
//         {"simulate-location": 1, "latitude": <real>, "longitude": <real>}
//       （停止：{"simulate-location": 0}）
//  这一步不依赖任何宿主未导出的封装函数。
//

import Foundation
import Darwin

public final class SelfMadeLocationSimulation: DeviceLink {

    public let kind: DeviceLinkKind = .lockdownRaw

    private let ffi = IDeviceFFI.shared
    private var symbols: IDeviceSymbols?
    private var provider: UnsafeMutableRawPointer?
    private var client: UnsafeMutableRawPointer?
    private var fd: Int32 = -1
    private var servicePort: UInt16 = 0
    private var deviceHost: String = ""
    /// Marco/Polo 保活：宿主回环通道过来的 lockdownd 被当成「网络 host」，
    /// 不回答心跳就会在服务调用中途被挂断（现象就是 errno 32 Broken pipe）。
    private var heartbeat: HeartbeatKeeper?

    /// 读到的设备信息，仅用于诊断展示。
    public private(set) var productVersion: String?
    public private(set) var deviceName: String?
    public private(set) var buildVersion: String?

    public var isConnected: Bool { fd >= 0 }

    public init() {}

    // MARK: 连接

    public func connect(pairing: Data, host: String, port: UInt16, hostname: String) throws {
        disconnect()
        TraceLog.step("自建协议：开始连接 \(host):\(port)")
        let symbols = try ffi.sharedSymbols()
        self.symbols = symbols
        self.deviceHost = host

        guard let providerNew = symbols.tcpProviderNew else {
            throw IDeviceError(code: -1, subCode: 0,
                               message: "宿主未导出 idevice_tcp_provider_new")
        }
        guard let connectFn = symbols.lockdowndConnect else {
            throw IDeviceError(code: -1, subCode: 0,
                               message: "宿主未导出 lockdownd_connect")
        }
        guard let startService = symbols.lockdowndStartService else {
            throw IDeviceError(code: -1, subCode: 0,
                               message: "宿主未导出 lockdownd_start_service")
        }

        // 1. provider（注意：该函数会消费 pairing 句柄，之后不再自行释放）
        TraceLog.step("① 解析配对文件（\(pairing.count) 字节）")
        let pairingHandle = try ffi.pairingHandle(from: pairing)
        TraceLog.step("① 配对文件已解析，准备创建 provider")

        var prov: UnsafeMutableRawPointer?
        let provError = ffi.sharedSockaddr(host: host, port: port) { sock, len in
            TraceLog.step("① 调 idevice_tcp_provider_new(sockaddr len=\(len))")
            return providerNew(sock, pairingHandle, "WrapPinLocation", &prov)
        }
        TraceLog.step("① provider 调用返回")
        try ffi.sharedCheck(provError, context: "创建 lockdown provider 失败")
        guard let prov else {
            throw IDeviceError(code: -1, subCode: 0, message: "创建 lockdown provider 失败")
        }
        provider = prov
        TraceLog.step("① provider 就绪")

        // 1.5 Marco/Polo 保活（缺了它，后面的 start_service 会被对端挂断）
        if let connectHeartbeat = symbols.heartbeatConnect,
           let getMarco = symbols.heartbeatGetMarco,
           let sendPolo = symbols.heartbeatSendPolo {
            var hbClient: UnsafeMutableRawPointer?
            TraceLog.step("①b heartbeat_connect")
            if let hbError = connectHeartbeat(prov, &hbClient) {
                TraceLog.step("①b 心跳失败：\(ffi.sharedDescribe(hbError) ?? "未知")")
            } else if let hbClient {
                let keeper = HeartbeatKeeper(client: hbClient, getMarco: getMarco, sendPolo: sendPolo)
                keeper.start()
                heartbeat = keeper
                TraceLog.step("①b 心跳线程已启动")
            }
        } else {
            TraceLog.step("①b 宿主缺心跳符号，跳过")
        }

        // 2. lockdownd client
        var lockClient: UnsafeMutableRawPointer?
        TraceLog.step("② 调 lockdownd_connect")
        let connectError = connectFn(prov, &lockClient)
        TraceLog.step("② lockdownd_connect 返回")
        try ffi.sharedCheck(connectError, context: "连接 lockdownd 失败")
        guard let lockClient else {
            throw IDeviceError(code: -1, subCode: 0, message: "连接 lockdownd 失败")
        }
        client = lockClient
        TraceLog.step("② lockdownd 就绪")

        // 2.5 读设备信息（越早越好：StartService 失败时能知道是哪个 iOS 版本）
        readDeviceInfo()
        TraceLog.step("② 设备信息：\(productVersion ?? "未知") / \(deviceName ?? "未知")")

        // 3. 启动 com.apple.dt.simulatelocation
        var svcPort: UInt16 = 0
        var ssl = false
        TraceLog.step("③ 调 lockdownd_start_service(com.apple.dt.simulatelocation)")
        let serviceError = startService(lockClient, "com.apple.dt.simulatelocation", &svcPort, &ssl)
        TraceLog.step("③ start_service 返回 port=\(svcPort) ssl=\(ssl)")
        if let serviceError {
            let detail = ffi.sharedDescribe(serviceError) ?? "未知错误"
            TraceLog.step("③ start_service 报错：\(detail)")
            // lockdown 这条路大概率走不通（RPPairing 配对文件不是经典 lockdown 协议），
            // 顺手探一次 RSD，把设备实际暴露的服务打出来，下一步才知道往哪走。
            let probe = RSDProbe.run(pairing: pairing, host: host, port: port, hostname: hostname)
            var message = "启动定位模拟服务失败（设备 \(productVersion ?? "未知 iOS")）：\(detail)"
            if !probe.lines.isEmpty {
                message += "\n" + probe.lines.joined(separator: "\n")
            }
            throw IDeviceError(code: -1, subCode: 0, message: message)
        }
        if ssl {
            throw IDeviceError(code: -1, subCode: 0,
                               message: "定位模拟服务要求 SSL 加密，当前实现未支持")
        }
        guard svcPort != 0 else {
            let probe = RSDProbe.run(pairing: pairing, host: host, port: port, hostname: hostname)
            var message = "定位模拟服务未返回端口（设备 \(productVersion ?? "未知 iOS")，该版本可能已移除 com.apple.dt.simulatelocation）"
            if !probe.lines.isEmpty {
                message += "\n" + probe.lines.joined(separator: "\n")
            }
            throw IDeviceError(code: -1, subCode: 0, message: message)
        }
        servicePort = svcPort

        // 4. 裸 TCP 连服务端口
        TraceLog.step("④ 连服务端口 \(host):\(svcPort)")
        fd = Self.openSocket(host: host, port: svcPort, timeout: 4)
        guard fd >= 0 else {
            throw IDeviceError(code: -1, subCode: 0,
                               message: "连不上定位模拟服务端口 \(host):\(svcPort)")
        }
        TraceLog.step("④ 服务端口已连通（设备 \(productVersion ?? "未知")）")
        TraceLog.step("⑤ 连接完成")
    }

    private func readDeviceInfo() {
        guard let symbols, let getValue = symbols.lockdowndGetValue, let client else { return }
        productVersion = readString(getValue, client, "ProductVersion")
        buildVersion = readString(getValue, client, "BuildVersion")
        deviceName = readString(getValue, client, "DeviceName")
    }

    private func readString(_ getValue: FnErrGetValue,
                            _ client: UnsafeMutableRawPointer,
                            _ key: String) -> String? {
        var plist: UnsafeMutableRawPointer?
        let err = getValue(client, key, nil, &plist)
        if let err { _ = ffi.sharedDescribe(err); return nil }
        guard let plist, let symbols else { return nil }
        defer { symbols.plistFree?(plist) }
        return Self.plistString(symbols, plist)
    }

    // MARK: 设置 / 清除

    public func setLocation(_ coordinate: SimCoordinate) throws {
        let target = coordinate.deviceCoordinate
        try setLocation(latitude: target.latitude, longitude: target.longitude)
    }

    public func setLocation(latitude: Double, longitude: Double) throws {
        guard fd >= 0 else {
            throw IDeviceError(code: -1, subCode: 0, message: "定位模拟服务未连接")
        }
        let dict: [String: Any] = [
            "simulate-location": 1,
            "latitude": latitude,
            "longitude": longitude
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: dict,
                                                     format: .binary,
                                                     options: 0)
        try Self.writeAll(fd: fd, data: data)
    }

    public func clearLocation() throws {
        guard fd >= 0 else { return }
        let dict: [String: Any] = ["simulate-location": 0]
        let data = try PropertyListSerialization.data(fromPropertyList: dict,
                                                     format: .binary,
                                                     options: 0)
        try Self.writeAll(fd: fd, data: data)
    }

    /// 只关 socket，**不释放** provider / lockdownd 句柄。
    ///
    /// 原因：连接中途失败时，Rust 侧对象内部状态是坏的（socket 半关闭、会话没建立），
    /// 此时 `lockdownd_client_free` / `idevice_provider_free` 触发 Drop 里的 unwrap 失败，
    /// 直接 abort 整个进程 —— 真机就表现为「点了开始模拟，宿主闪退」。
    /// 每次尝试漏掉两个小句柄（几百字节）比闪退划算得多。
    public func disconnect() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        if client != nil || provider != nil {
            TraceLog.step("断开：保留 FFI 句柄（不释放，避免 Rust Drop 崩溃）")
        }
        heartbeat?.stop()
        heartbeat = nil
        client = nil
        provider = nil
    }

    deinit { disconnect() }

    // MARK: 底层

    private static func openSocket(host: String, port: UInt16, timeout: TimeInterval) -> Int32 {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return -1 }

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }

        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let result = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rebound in
                // 必须写 Darwin. 前缀：本类有实例方法 connect(pairing:...)，直接写 connect 会被解析到实例方法
                Darwin.connect(fd, rebound, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 {
            Darwin.close(fd)
            return -1
        }
        return fd
    }

    private static func writeAll(fd: Int32, data: Data) throws {
        var offset = 0
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while offset < data.count {
                let written = Darwin.send(fd, base.advanced(by: offset), data.count - offset, 0)
                if written <= 0 {
                    throw IDeviceError(code: -1, subCode: 0,
                                       message: "写入定位服务失败（errno \(errno)）")
                }
                offset += written
            }
        }
    }

    /// 用 plist_to_bin 把 libplist 句柄转成字节，再交给 Foundation 解析，
    /// 避免自己啃 libplist 的类型 API。
    private static func plistString(_ symbols: IDeviceSymbols, _ plist: UnsafeMutableRawPointer) -> String? {
        guard let toBin = symbols.plistToBin else { return nil }
        var buffer: UnsafeMutablePointer<CChar>?
        var length: UInt32 = 0
        toBin(plist, &buffer, &length)
        guard let buffer, length > 0 else { return nil }
        defer { symbols.plistMemFree?(UnsafeMutableRawPointer(buffer)) }
        let data = Data(bytes: buffer, count: Int(length))
        let value = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        if let text = value as? String { return text }
        if let dict = value as? [String: Any], let text = dict.values.first as? String { return text }
        return nil
    }
}
