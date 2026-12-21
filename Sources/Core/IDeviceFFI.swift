//
//  IDeviceFFI.swift
//  WrapPinLocation
//
//  对 Gnoix 宿主自带 Frameworks/IDevice.framework 的 C ABI 封装。
//
//  为什么用 dlopen 而不是链接：插件是后加载的动态库，若硬链接 IDevice.framework，
//  一旦宿主版本改名/换路径，dlopen 插件时就会因未定义符号失败，整插件被判 failed。
//  运行时按路径探测 + dlsym 取符号，缺失时只降级功能，不会连累插件加载。
//
//  用到的符号（与 idevice.h 一一对应）：
//    rp_pairing_file_generate / from_bytes / to_bytes / free
//    tunnel_create_rppairing        → AdapterHandle + RsdHandshakeHandle（RPPairing 隧道）
//    remote_server_connect_rsd      → RemoteServerHandle（DVT service hub）
//    location_simulation_new/set/clear/free
//    idevice_tcp_provider_new       → IdeviceProviderHandle（lockdown 路径）
//    lockdown_location_simulation_connect/set/clear/free
//    idevice_error_free / idevice_data_free
//

import Foundation
import Darwin

/// 与 C 头文件中的 struct IdeviceFfiError 布局一致（定义见 Sources/Support/WrapPinFFI.h）。
/// 必须是导入的 C 结构体，否则 @convention(c) 会报 not representable in Objective-C。
typealias IdeviceFfiErrorC = WPFfiError

public struct IDeviceError: LocalizedError {
    public let code: Int32
    public let subCode: Int32
    public let message: String

    public var errorDescription: String? {
        message.isEmpty ? "设备通信失败（code \(code)/\(subCode)）" : message
    }
}

// MARK: - C 函数签名

private typealias FnErrPairingGen = @convention(c) (UnsafePointer<CChar>?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> UnsafeMutablePointer<IdeviceFfiErrorC>?
private typealias FnErrPairingFromBytes = @convention(c) (UnsafePointer<UInt8>?, UInt, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> UnsafeMutablePointer<IdeviceFfiErrorC>?
private typealias FnErrPairingToBytes = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?, UnsafeMutablePointer<UInt>?) -> UnsafeMutablePointer<IdeviceFfiErrorC>?
private typealias FnVoidHandle = @convention(c) (UnsafeMutableRawPointer?) -> Void
private typealias FnErrVoidHandle = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutablePointer<IdeviceFfiErrorC>?

private typealias PinCallback = @convention(c) (UnsafeMutableRawPointer?) -> UnsafePointer<CChar>?

private typealias FnErrTunnelCreate = @convention(c) (
    UnsafePointer<sockaddr>?,
    socklen_t,
    UnsafePointer<CChar>?,
    UnsafeMutableRawPointer?,
    PinCallback?,
    UnsafeMutableRawPointer?,
    UnsafeMutablePointer<UnsafeMutableRawPointer?>?,
    UnsafeMutablePointer<UnsafeMutableRawPointer?>?
) -> UnsafeMutablePointer<IdeviceFfiErrorC>?

private typealias FnErrHandleHandle = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> UnsafeMutablePointer<IdeviceFfiErrorC>?
private typealias FnErrHandleOut = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> UnsafeMutablePointer<IdeviceFfiErrorC>?
private typealias FnErrSet = @convention(c) (UnsafeMutableRawPointer?, Double, Double) -> UnsafeMutablePointer<IdeviceFfiErrorC>?
private typealias FnErrSetStrings = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<IdeviceFfiErrorC>?

private typealias FnErrProviderNew = @convention(c) (
    UnsafePointer<sockaddr>?,
    UnsafeMutableRawPointer?,
    UnsafePointer<CChar>?,
    UnsafeMutablePointer<UnsafeMutableRawPointer?>?
) -> UnsafeMutablePointer<IdeviceFfiErrorC>?

private typealias FnErrorFree = @convention(c) (UnsafeMutablePointer<IdeviceFfiErrorC>?) -> Void
private typealias FnDataFree = @convention(c) (UnsafeMutablePointer<UInt8>?, UInt) -> Void

private struct IDeviceSymbols {
    var pairingGenerate: FnErrPairingGen
    var pairingFromBytes: FnErrPairingFromBytes
    var pairingToBytes: FnErrPairingToBytes
    var pairingFree: FnVoidHandle

    var tunnelCreateRPPairing: FnErrTunnelCreate
    var adapterFree: FnVoidHandle
    var rsdHandshakeFree: FnVoidHandle

    var remoteServerConnectRSD: FnErrHandleHandle
    var remoteServerFree: FnVoidHandle
    var locationSimNew: FnErrHandleOut
    var locationSimSet: FnErrSet
    var locationSimClear: FnErrVoidHandle
    var locationSimFree: FnVoidHandle

    var tcpProviderNew: FnErrProviderNew
    var providerFree: FnVoidHandle
    var lockdownSimConnect: FnErrHandleOut
    var lockdownSimSet: FnErrSetStrings
    var lockdownSimClear: FnErrVoidHandle
    var lockdownSimFree: FnVoidHandle

    var errorFree: FnErrorFree
    var dataFree: FnDataFree
}

// MARK: - 门面

public final class IDeviceFFI {

    public static let shared = IDeviceFFI()

    private var handle: UnsafeMutableRawPointer?
    private var symbols: IDeviceSymbols?
    private let lock = NSLock()

    /// 宿主内 IDevice.framework 的实际路径，供诊断页展示。
    public private(set) var loadedPath: String?

    /// 加载失败时的逐条诊断（每条是一个候选路径的 dlopen/dlsym 结果）。
    public private(set) var failureDetail: String = ""

    private init() {}

    public var isAvailable: Bool {
        lock.lock(); defer { lock.unlock() }
        return symbols != nil
    }

    @discardableResult
    public func prepare() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if symbols != nil { return true }

        var log: [String] = []

        // 候选顺序：宿主内嵌位置（与宿主自己 SideFFI 的取法一致）→ @rpath → 相对路径
        for path in Self.candidatePaths {
            // 关键：必须用 RTLD_LAZY | RTLD_LOCAL。
            // 宿主自己的 SideFFI 就是这么加载的；RTLD_NOW 会在 dlopen 阶段就要求
            // 所有未定义符号可解析，宿主进程里很容易直接失败，而 RTLD_LAZY 只做惰性绑定。
            guard let opened = dlopen(path, RTLD_LAZY | RTLD_LOCAL) else {
                let err: String
                if let raw = dlerror() {
                    err = String(cString: raw)
                } else {
                    err = "未知错误"
                }
                log.append("\(path) → dlopen 失败：\(err)")
                continue
            }
            if let table = Self.resolve(in: opened) {
                handle = opened
                symbols = table
                loadedPath = path
                failureDetail = ""
                return true
            }
            log.append("\(path) → dlopen 成功，但缺少符号：\(Self.missingSymbols(in: opened).joined(separator: ", "))")
            dlclose(opened)
        }

        // 最后兜底：若宿主已把符号暴露到全局作用域（RTLD_GLOBAL），可直接命中
        if let global = UnsafeMutableRawPointer(bitPattern: -2),
           let table = Self.resolve(in: global) {
            symbols = table
            loadedPath = "<宿主已载入，经全局符号域命中>"
            failureDetail = ""
            return true
        }
        log.append("全局符号域（RTLD_DEFAULT）也未命中")

        failureDetail = log.joined(separator: "\n")
        return false
    }

    /// 只用于诊断：列出在给定句柄里取不到的必需符号。
    private static func missingSymbols(in handle: UnsafeMutableRawPointer) -> [String] {
        Self.requiredSymbols.filter { dlsym(handle, $0) == nil }
    }

    private static let requiredSymbols: [String] = [
        "rp_pairing_file_generate",
        "rp_pairing_file_from_bytes",
        "rp_pairing_file_to_bytes",
        "rp_pairing_file_free",
        "tunnel_create_rppairing",
        "adapter_free",
        "rsd_handshake_free",
        "remote_server_connect_rsd",
        "remote_server_free",
        "location_simulation_new",
        "location_simulation_set",
        "location_simulation_clear",
        "location_simulation_free",
        "idevice_tcp_provider_new",
        "idevice_provider_free",
        "lockdown_location_simulation_connect",
        "lockdown_location_simulation_set",
        "lockdown_location_simulation_clear",
        "lockdown_location_simulation_free",
        "idevice_error_free",
        "idevice_data_free"
    ]

    private static var candidatePaths: [String] {
        var paths: [String] = []
        // 与宿主 Gnoix/AutoSign/Services/SideFFI.swift 完全一致的取法
        paths.append(Bundle.main.bundleURL
            .appendingPathComponent("Frameworks/IDevice.framework/IDevice").path)
        paths.append("@rpath/IDevice.framework/IDevice")
        if let frameworks = Bundle.main.privateFrameworksPath {
            paths.append(frameworks + "/IDevice.framework/IDevice")
        }
        paths.append(Bundle.main.bundlePath + "/Frameworks/IDevice.framework/IDevice")
        return paths
    }

    private static func resolve(in handle: UnsafeMutableRawPointer) -> IDeviceSymbols? {
        // RTLD_DEFAULT = (void *)-2，宿主若已把符号暴露到全局作用域可直接命中
        let global = UnsafeMutableRawPointer(bitPattern: -2)

        func sym(_ name: String) -> UnsafeMutableRawPointer? {
            dlsym(handle, name) ?? dlsym(global, name)
        }

        guard let generate = sym("rp_pairing_file_generate"),
              let fromBytes = sym("rp_pairing_file_from_bytes"),
              let toBytes = sym("rp_pairing_file_to_bytes"),
              let pairingFree = sym("rp_pairing_file_free"),
              let tunnel = sym("tunnel_create_rppairing"),
              let adapterFree = sym("adapter_free"),
              let rsdFree = sym("rsd_handshake_free"),
              let serverConnect = sym("remote_server_connect_rsd"),
              let serverFree = sym("remote_server_free"),
              let simNew = sym("location_simulation_new"),
              let simSet = sym("location_simulation_set"),
              let simClear = sym("location_simulation_clear"),
              let simFree = sym("location_simulation_free"),
              let providerNew = sym("idevice_tcp_provider_new"),
              let providerFree = sym("idevice_provider_free"),
              let lockSimConnect = sym("lockdown_location_simulation_connect"),
              let lockSimSet = sym("lockdown_location_simulation_set"),
              let lockSimClear = sym("lockdown_location_simulation_clear"),
              let lockSimFree = sym("lockdown_location_simulation_free"),
              let errorFree = sym("idevice_error_free"),
              let dataFree = sym("idevice_data_free") else { return nil }

        return IDeviceSymbols(
            pairingGenerate: unsafeBitCast(generate, to: FnErrPairingGen.self),
            pairingFromBytes: unsafeBitCast(fromBytes, to: FnErrPairingFromBytes.self),
            pairingToBytes: unsafeBitCast(toBytes, to: FnErrPairingToBytes.self),
            pairingFree: unsafeBitCast(pairingFree, to: FnVoidHandle.self),
            tunnelCreateRPPairing: unsafeBitCast(tunnel, to: FnErrTunnelCreate.self),
            adapterFree: unsafeBitCast(adapterFree, to: FnVoidHandle.self),
            rsdHandshakeFree: unsafeBitCast(rsdFree, to: FnVoidHandle.self),
            remoteServerConnectRSD: unsafeBitCast(serverConnect, to: FnErrHandleHandle.self),
            remoteServerFree: unsafeBitCast(serverFree, to: FnVoidHandle.self),
            locationSimNew: unsafeBitCast(simNew, to: FnErrHandleOut.self),
            locationSimSet: unsafeBitCast(simSet, to: FnErrSet.self),
            locationSimClear: unsafeBitCast(simClear, to: FnErrVoidHandle.self),
            locationSimFree: unsafeBitCast(simFree, to: FnVoidHandle.self),
            tcpProviderNew: unsafeBitCast(providerNew, to: FnErrProviderNew.self),
            providerFree: unsafeBitCast(providerFree, to: FnVoidHandle.self),
            lockdownSimConnect: unsafeBitCast(lockSimConnect, to: FnErrHandleOut.self),
            lockdownSimSet: unsafeBitCast(lockSimSet, to: FnErrSetStrings.self),
            lockdownSimClear: unsafeBitCast(lockSimClear, to: FnErrVoidHandle.self),
            lockdownSimFree: unsafeBitCast(lockSimFree, to: FnVoidHandle.self),
            errorFree: unsafeBitCast(errorFree, to: FnErrorFree.self),
            dataFree: unsafeBitCast(dataFree, to: FnDataFree.self)
        )
    }

    fileprivate func table() throws -> IDeviceSymbols {
        if !prepare() {
            let detail = failureDetail.isEmpty ? "未找到可加载的 IDevice.framework" : failureDetail
            throw IDeviceError(code: -1, subCode: 0,
                               message: "无法连接设备：\(detail)")
        }
        guard let symbols else {
            throw IDeviceError(code: -1, subCode: 0, message: "IDevice 符号表不可用")
        }
        return symbols
    }

    /// 统一把 C 错误转成 Swift 异常，并释放 C 侧分配的错误对象。
    fileprivate func check(_ error: UnsafeMutablePointer<IdeviceFfiErrorC>?, context: String) throws {
        guard let error else { return }
        let message = error.pointee.message.map { String(cString: $0) } ?? ""
        let code = error.pointee.code
        let subCode = error.pointee.subCode
        if let symbols { symbols.errorFree(error) }
        throw IDeviceError(code: code, subCode: subCode,
                           message: message.isEmpty ? context : "\(context)：\(message)")
    }
}

// MARK: - 配对文件

public extension IDeviceFFI {

    func pairingHandle(from data: Data) throws -> UnsafeMutableRawPointer {
        let symbols = try table()
        var handle: UnsafeMutableRawPointer?
        let error = data.withUnsafeBytes { raw -> UnsafeMutablePointer<IdeviceFfiErrorC>? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return symbols.pairingFromBytes(base, UInt(data.count), &handle)
        }
        try check(error, context: "RPPairing 文件解析失败")
        guard let handle else {
            throw IDeviceError(code: -1, subCode: 0, message: "RPPairing 文件解析失败")
        }
        return handle
    }

    func pairingData(_ handle: UnsafeMutableRawPointer) throws -> Data {
        let symbols = try table()
        var buffer: UnsafeMutablePointer<UInt8>?
        var length: UInt = 0
        let error = symbols.pairingToBytes(handle, &buffer, &length)
        try check(error, context: "RPPairing 序列化失败")
        guard let buffer else { return Data() }
        defer { symbols.dataFree(buffer, length) }
        return Data(bytes: buffer, count: Int(length))
    }

    func generatePairingFile(hostname: String) throws -> (handle: UnsafeMutableRawPointer, data: Data) {
        let symbols = try table()
        var handle: UnsafeMutableRawPointer?
        let error = symbols.pairingGenerate(hostname, &handle)
        try check(error, context: "生成 RPPairing 文件失败")
        guard let handle else {
            throw IDeviceError(code: -1, subCode: 0, message: "生成 RPPairing 文件失败")
        }
        let data = try pairingData(handle)
        return (handle, data)
    }

    func freePairing(_ handle: UnsafeMutableRawPointer?) {
        guard let handle, let symbols else { return }
        symbols.pairingFree(handle)
    }
}

// MARK: - 设备会话

/// iOS 17+ 的 DVT 定位会话：隧道 → RSD → DVT → LocationSimulation。
public final class DVTSession {

    private let symbols: IDeviceSymbols
    private var adapter: UnsafeMutableRawPointer?
    private var handshake: UnsafeMutableRawPointer?
    private var server: UnsafeMutableRawPointer?
    private var simulation: UnsafeMutableRawPointer?

    fileprivate init(symbols: IDeviceSymbols,
                     adapter: UnsafeMutableRawPointer,
                     handshake: UnsafeMutableRawPointer) {
        self.symbols = symbols
        self.adapter = adapter
        self.handshake = handshake
    }

    public var isReady: Bool { simulation != nil }

    /// 依次打开 DVT service hub 与 LocationSimulation 通道。
    public func open() throws {
        let ffi = IDeviceFFI.shared
        var serverHandle: UnsafeMutableRawPointer?
        try ffi.check(symbols.remoteServerConnectRSD(adapter, handshake, &serverHandle),
                      context: "打开 DVT 服务失败")
        guard let serverHandle else {
            throw IDeviceError(code: -1, subCode: 0, message: "打开 DVT 服务失败")
        }
        server = serverHandle

        var simHandle: UnsafeMutableRawPointer?
        try ffi.check(symbols.locationSimNew(serverHandle, &simHandle),
                      context: "打开定位模拟服务失败")
        guard let simHandle else {
            throw IDeviceError(code: -1, subCode: 0, message: "打开定位模拟服务失败")
        }
        simulation = simHandle
    }

    public func setLocation(latitude: Double, longitude: Double) throws {
        guard let simulation else {
            throw IDeviceError(code: -1, subCode: 0, message: "定位服务未就绪")
        }
        try IDeviceFFI.shared.check(symbols.locationSimSet(simulation, latitude, longitude),
                                    context: "设置模拟位置失败")
    }

    public func clearLocation() throws {
        guard let simulation else { return }
        try IDeviceFFI.shared.check(symbols.locationSimClear(simulation),
                                    context: "清除模拟位置失败")
    }

    public func close() {
        if let simulation { symbols.locationSimFree(simulation) }
        if let server { symbols.remoteServerFree(server) }
        if let handshake { symbols.rsdHandshakeFree(handshake) }
        if let adapter { symbols.adapterFree(adapter) }
        simulation = nil
        server = nil
        handshake = nil
        adapter = nil
    }

    deinit { close() }
}

/// iOS 16 及以下的 lockdown 定位会话（需已挂载开发者镜像）。
public final class LockdownSession {

    private let symbols: IDeviceSymbols
    private var provider: UnsafeMutableRawPointer?
    private var simulation: UnsafeMutableRawPointer?

    fileprivate init(symbols: IDeviceSymbols, provider: UnsafeMutableRawPointer) {
        self.symbols = symbols
        self.provider = provider
    }

    public func open() throws {
        var handle: UnsafeMutableRawPointer?
        try IDeviceFFI.shared.check(symbols.lockdownSimConnect(provider, &handle),
                                    context: "打开 lockdown 定位服务失败")
        guard let handle else {
            throw IDeviceError(code: -1, subCode: 0, message: "打开 lockdown 定位服务失败")
        }
        simulation = handle
    }

    public func setLocation(latitude: Double, longitude: Double) throws {
        guard let simulation else {
            throw IDeviceError(code: -1, subCode: 0, message: "定位服务未就绪")
        }
        let lat = String(format: "%.8f", latitude)
        let lon = String(format: "%.8f", longitude)
        try IDeviceFFI.shared.check(symbols.lockdownSimSet(simulation, lat, lon),
                                    context: "设置模拟位置失败")
    }

    public func clearLocation() throws {
        guard let simulation else { return }
        try IDeviceFFI.shared.check(symbols.lockdownSimClear(simulation),
                                    context: "清除模拟位置失败")
    }

    public func close() {
        if let simulation { symbols.lockdownSimFree(simulation) }
        if let provider { symbols.providerFree(provider) }
        simulation = nil
        provider = nil
    }

    deinit { close() }
}

public extension IDeviceFFI {

    /// 建立 iOS 17+ 的 RPPairing 隧道。`pairing` 为 RPPairing 文件字节。
    func makeDVTSession(pairing: Data,
                        host: String,
                        port: UInt16,
                        hostname: String,
                        pinProvider: (() -> String?)? = nil) throws -> DVTSession {
        let symbols = try table()
        let pairingHandle = try pairingHandle(from: pairing)
        defer { symbols.pairingFree(pairingHandle) }

        var adapter: UnsafeMutableRawPointer?
        var handshake: UnsafeMutableRawPointer?

        let error = withSockaddr(host: host, port: port) { sock, length in
            symbols.tunnelCreateRPPairing(
                sock,
                length,
                hostname,
                pairingHandle,
                Self.bridgePin(pinProvider),
                nil,
                &adapter,
                &handshake
            )
        }
        try check(error, context: "建立 RPPairing 隧道失败")

        guard let adapter, let handshake else {
            throw IDeviceError(code: -1, subCode: 0, message: "隧道建立后未返回句柄")
        }
        let session = DVTSession(symbols: symbols, adapter: adapter, handshake: handshake)
        try session.open()
        return session
    }

    /// 建立 iOS 16 及以下的 lockdown 会话。
    func makeLockdownSession(pairing: Data, host: String, port: UInt16) throws -> LockdownSession {
        let symbols = try table()
        let pairingHandle = try pairingHandle(from: pairing)

        var provider: UnsafeMutableRawPointer?
        let error = withSockaddr(host: host, port: port) { sock, _ in
            symbols.tcpProviderNew(sock, pairingHandle, "WrapPinLocation", &provider)
        }
        // 注意：idevice_tcp_provider_new 会消费 pairing 句柄，无论成功与否都不再自行释放。
        try check(error, context: "创建 lockdown provider 失败")
        guard let provider else {
            throw IDeviceError(code: -1, subCode: 0, message: "创建 lockdown provider 失败")
        }
        let session = LockdownSession(symbols: symbols, provider: provider)
        try session.open()
        return session
    }
}

// MARK: - 辅助

private extension IDeviceFFI {

    func withSockaddr<T>(host: String, port: UInt16, _ body: (UnsafePointer<sockaddr>?, socklen_t) -> T) -> T {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &addr.sin_addr)
        return withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { rebound in
                body(rebound, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    /// 把 Swift 闭包桥接成 C 回调；回调必须返回进程内常驻的 C 字符串，
    /// 所以这里用 thread-local 缓冲区暂存 PIN，保证生命周期覆盖一次调用。
    static func bridgePin(_ provider: (() -> String?)?) -> PinCallback? {
        guard let provider else { return nil }
        PinBridge.storage = provider
        return { _ in
            guard let pin = PinBridge.storage?() else { return nil }
            return PinBridge.cString(pin)
        }
    }
}

private enum PinBridge {
    static var storage: (() -> String?)?
    private static var buffer = [CChar](repeating: 0, count: 64)

    static func cString(_ value: String) -> UnsafePointer<CChar>? {
        buffer.withUnsafeMutableBufferPointer { _ in }
        let bytes = Array(value.utf8CString)
        buffer = bytes + [CChar](repeating: 0, count: max(0, 64 - bytes.count))
        return buffer.withUnsafeBufferPointer { $0.baseAddress }
    }
}
