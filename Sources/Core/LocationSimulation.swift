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

    /// 读到的设备信息，仅用于诊断展示。
    public private(set) var productVersion: String?
    public private(set) var deviceName: String?
    public private(set) var buildVersion: String?

    public var isConnected: Bool { fd >= 0 }

    public init() {}

    // MARK: 连接

    public func connect(pairing: Data, host: String, port: UInt16, hostname: String) throws {
        disconnect()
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
        let pairingHandle = try ffi.pairingHandle(from: pairing)
        var prov: UnsafeMutableRawPointer?
        let provError = ffi.sharedSockaddr(host: host, port: port) { sock, _ in
            providerNew(sock, pairingHandle, "WrapPinLocation", &prov)
        }
        try ffi.sharedCheck(provError, context: "创建 lockdown provider 失败")
        guard let prov else {
            throw IDeviceError(code: -1, subCode: 0, message: "创建 lockdown provider 失败")
        }
        provider = prov

        // 2. lockdownd client
        var lockClient: UnsafeMutableRawPointer?
        try ffi.sharedCheck(connectFn(prov, &lockClient), context: "连接 lockdownd 失败")
        guard let lockClient else {
            throw IDeviceError(code: -1, subCode: 0, message: "连接 lockdownd 失败")
        }
        client = lockClient

        // 3. 读设备信息（失败不影响后续，只用于诊断）
        readDeviceInfo()

        // 4. 启动 com.apple.dt.simulatelocation
        var svcPort: UInt16 = 0
        var ssl = false
        try ffi.sharedCheck(startService(lockClient, "com.apple.dt.simulatelocation", &svcPort, &ssl),
                            context: "启动定位模拟服务失败（设备可能已不支持该服务）")
        if ssl {
            throw IDeviceError(code: -1, subCode: 0,
                               message: "定位模拟服务要求 SSL 加密，当前实现未支持")
        }
        guard svcPort != 0 else {
            throw IDeviceError(code: -1, subCode: 0,
                               message: "定位模拟服务未返回端口")
        }
        servicePort = svcPort

        // 5. 裸 TCP 连服务端口
        fd = Self.openSocket(host: host, port: svcPort, timeout: 4)
        guard fd >= 0 else {
            throw IDeviceError(code: -1, subCode: 0,
                               message: "连不上定位模拟服务端口 \(host):\(svcPort)")
        }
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

    public func disconnect() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        if let client { symbols?.lockdowndClientFree?(client) }
        if let provider { symbols?.providerFree?(provider) }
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
