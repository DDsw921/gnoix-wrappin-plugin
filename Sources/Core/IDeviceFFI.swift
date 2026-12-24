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
//  —— 关于「符号缺失」的实测结论（2026-12）——
//  宿主的 IDevice.framework 里 **完全没有** location_simulation_* 与
//  lockdown_location_simulation_* 这两组函数（不是被 strip，是编译产物本身就没这个
//  功能：9.18MB 的 Rust 二进制里连符号字符串都搜不到）。而 idevice.h 是新版本、
//  含这些声明 —— 头与库不同步。
//
//  因此本文件把符号表拆成「按组可选」：
//    pairing / tunnel / provider / lockdown / rsd / dvt / lockdown_sim / core
//  只要 pairing + tunnel + core 齐，隧道就能建；缺 dvt 组时改用
//  LocationSimulation.swift 里自己拼的协议，而不是整体放弃。
//
//  实测可用（宿主版本 oilycn/Gnoix）：tunnel_create_rppairing、remote_server_connect_rsd、
//  rsd_get_service_info、rsd_service_available、lockdownd_connect、lockdownd_start_service、
//  lockdownd_get_value、idevice_new_tcp_socket、全套 plist_*、idevice_tcp_provider_new。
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

typealias FnErrPairingGen = @convention(c) (UnsafePointer<CChar>?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> UnsafeMutablePointer<IdeviceFfiErrorC>?
typealias FnErrPairingFromBytes = @convention(c) (UnsafePointer<UInt8>?, UInt, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> UnsafeMutablePointer<IdeviceFfiErrorC>?
typealias FnErrPairingToBytes = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?, UnsafeMutablePointer<UInt>?) -> UnsafeMutablePointer<IdeviceFfiErrorC>?
typealias FnVoidHandle = @convention(c) (UnsafeMutableRawPointer?) -> Void
typealias FnErrVoidHandle = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutablePointer<IdeviceFfiErrorC>?

typealias PinCallback = @convention(c) (UnsafeMutableRawPointer?) -> UnsafePointer<CChar>?

typealias FnErrTunnelCreate = @convention(c) (
    UnsafePointer<sockaddr>?,
    socklen_t,
    UnsafePointer<CChar>?,
    UnsafeMutableRawPointer?,
    PinCallback?,
    UnsafeMutableRawPointer?,
    UnsafeMutablePointer<UnsafeMutableRawPointer?>?,
    UnsafeMutablePointer<UnsafeMutableRawPointer?>?
) -> UnsafeMutablePointer<IdeviceFfiErrorC>?

typealias FnErrHandleHandle = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> UnsafeMutablePointer<IdeviceFfiErrorC>?
typealias FnErrHandleHandle2 = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> UnsafeMutablePointer<IdeviceFfiErrorC>?
typealias FnErrHandleOut = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> UnsafeMutablePointer<IdeviceFfiErrorC>?
/// 一个句柄进、两个句柄出（tunnel_create_usb：provider → adapter + handshake）
typealias FnErrHandleOutOut = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> UnsafeMutablePointer<IdeviceFfiErrorC>?
/// heartbeat_get_marco(client, interval, out new_interval)
typealias FnHeartbeatGetMarco = @convention(c) (UnsafeMutableRawPointer?, UInt64, UnsafeMutablePointer<UInt64>?) -> UnsafeMutablePointer<IdeviceFfiErrorC>?
typealias FnErrSet = @convention(c) (UnsafeMutableRawPointer?, Double, Double) -> UnsafeMutablePointer<IdeviceFfiErrorC>?
typealias FnErrSetStrings = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<IdeviceFfiErrorC>?

typealias FnErrProviderNew = @convention(c) (
    UnsafePointer<sockaddr>?,
    UnsafeMutableRawPointer?,
    UnsafePointer<CChar>?,
    UnsafeMutablePointer<UnsafeMutableRawPointer?>?
) -> UnsafeMutablePointer<IdeviceFfiErrorC>?

typealias FnErrServiceAvailable = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafeMutablePointer<Bool>?) -> UnsafeMutablePointer<IdeviceFfiErrorC>?
typealias FnErrServiceInfo = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafeMutablePointer<UnsafeMutablePointer<WPCRsdService>?>?) -> UnsafeMutablePointer<IdeviceFfiErrorC>?
typealias FnErrServiceArray = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutablePointer<WPCRsdServiceArray>?>?) -> UnsafeMutablePointer<IdeviceFfiErrorC>?
typealias FnErrGetValue = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> UnsafeMutablePointer<IdeviceFfiErrorC>?
typealias FnErrStartService = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafeMutablePointer<UInt16>?, UnsafeMutablePointer<Bool>?) -> UnsafeMutablePointer<IdeviceFfiErrorC>?

// RSD 隧道里的裸流（adapter_connect 拿到的服务连接）
typealias FnErrAdapterConnect = @convention(c) (UnsafeMutableRawPointer?, UInt16, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> UnsafeMutablePointer<IdeviceFfiErrorC>?
typealias FnErrSend = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, UInt) -> UnsafeMutablePointer<IdeviceFfiErrorC>?
typealias FnErrRecv = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt>?, UInt) -> UnsafeMutablePointer<IdeviceFfiErrorC>?

typealias FnPlistToXML = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?, UnsafeMutablePointer<UInt32>?) -> Void
typealias FnPlistToBin = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?, UnsafeMutablePointer<UInt32>?) -> Void
typealias FnPlistFree = @convention(c) (UnsafeMutableRawPointer?) -> Void
typealias FnMemFree = @convention(c) (UnsafeMutableRawPointer?) -> Void

typealias FnErrorFree = @convention(c) (UnsafeMutablePointer<IdeviceFfiErrorC>?) -> Void
typealias FnDataFree = @convention(c) (UnsafeMutablePointer<UInt8>?, UInt) -> Void

/// 全部符号都是可选的：缺哪组就关掉哪条路径，不再整体失败。
struct IDeviceSymbols {
    // pairing
    var pairingGenerate: FnErrPairingGen?
    var pairingFromBytes: FnErrPairingFromBytes?
    var pairingToBytes: FnErrPairingToBytes?
    var pairingFree: FnVoidHandle?

    // RPPairing 隧道
    var tunnelCreateRPPairing: FnErrTunnelCreate?
    var adapterFree: FnVoidHandle?
    var rsdHandshakeFree: FnVoidHandle?

    // CoreDeviceProxy 隧道（不依赖 mDNS：lockdown provider → CoreDeviceProxy → adapter + handshake）
    var tunnelCreateUSB: FnErrHandleOutOut?
    var heartbeatConnect: FnErrHandleOut?
    var heartbeatGetMarco: FnHeartbeatGetMarco?
    var heartbeatSendPolo: FnErrVoidHandle?
    var heartbeatClientFree: FnVoidHandle?

    // RSD 隧道内的裸流读写
    var adapterConnect: FnErrAdapterConnect?
    var adapterSend: FnErrSend?
    var adapterRecv: FnErrRecv?
    var adapterStreamClose: FnErrVoidHandle?
    var adapterClose: FnErrVoidHandle?

    // RSD 服务查询
    var rsdServiceAvailable: FnErrServiceAvailable?
    var rsdGetServiceInfo: FnErrServiceInfo?
    var rsdGetServices: FnErrServiceArray?
    var rsdFreeServices: FnVoidHandle?

    // DVT（iOS 17+）
    var remoteServerConnectRSD: FnErrHandleHandle?
    var remoteServerFree: FnVoidHandle?
    var locationSimNew: FnErrHandleOut?
    var locationSimSet: FnErrSet?
    var locationSimClear: FnErrVoidHandle?
    var locationSimFree: FnVoidHandle?

    // provider + lockdown
    var tcpProviderNew: FnErrProviderNew?
    var providerFree: FnVoidHandle?
    var lockdowndConnect: FnErrHandleOut?
    var lockdowndConnectRSD: FnErrHandleHandle?
    var lockdowndClientFree: FnVoidHandle?
    var lockdowndGetValue: FnErrGetValue?
    var lockdowndStartService: FnErrStartService?
    var lockdowndStartSession: FnErrHandleHandle2?

    // lockdown 版定位模拟（iOS 16 及以下）
    var lockdownSimConnect: FnErrHandleOut?
    var lockdownSimSet: FnErrSetStrings?
    var lockdownSimClear: FnErrVoidHandle?
    var lockdownSimFree: FnVoidHandle?

    // plist（用于读取 lockdownd 返回值）
    var plistToXML: FnPlistToXML?
    var plistToBin: FnPlistToBin?
    var plistFree: FnPlistFree?
    var plistMemFree: FnMemFree?

    // core
    var errorFree: FnErrorFree?
    var dataFree: FnDataFree?
}

// MARK: - 能力报告

/// 宿主 IDevice.framework 的能力快照，供诊断页原样展示给用户复制。
public struct IDeviceCapabilities {
    public var loadedPath: String?
    public var exported: [String] = []
    public var missing: [String: [String]] = [:]
    public var availableGroups: [String] = []

    /// DVT 路径要求：remote_server 封装 + location_simulation 封装都在。
    public var dvtLocationSim: Bool {
        availableGroups.contains("location_sim") && availableGroups.contains("remote_server")
    }
    public var lockdownLocationSim: Bool { availableGroups.contains("lockdown_sim") }
    /// 隧道能建：pairing 组已包含 rp_pairing_file_* + tunnel_create_rppairing 等
    public var canBuildTunnel: Bool { availableGroups.contains("pairing") && availableGroups.contains("core") }
    /// RSD 隧道内的服务直连可用（adapter_connect + rsd_get_services）
    public var canUseRSDStream: Bool { canBuildTunnel && availableGroups.contains("rsd_stream") }
    /// CoreDeviceProxy 隧道可用：不依赖 mDNS，lockdown provider 直连就能建 adapter + handshake
    public var canUseCoreDeviceTunnel: Bool { availableGroups.contains("coredevice") }
    public var canUseLockdown: Bool {
        canBuildTunnel && availableGroups.contains("tcp_provider") && availableGroups.contains("lockdown")
    }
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

    /// 最近一次 prepare() 的能力快照。
    public private(set) var capabilities = IDeviceCapabilities()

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
            let (table, caps) = Self.resolve(in: opened, path: path)
            guard caps.canBuildTunnel else {
                let essential = (caps.missing["core"] ?? []) + (caps.missing["pairing"] ?? [])
                log.append("\(path) → 已打开，但缺少隧道必需符号：\(essential.joined(separator: ", "))")
                dlclose(opened)
                continue
            }
            handle = opened
            symbols = table
            capabilities = caps
            loadedPath = path
            failureDetail = ""
            return true
        }

        // 兜底：宿主若已把符号暴露到全局作用域（RTLD_GLOBAL），可直接命中
        if let global = UnsafeMutableRawPointer(bitPattern: -2) {
            let (table, caps) = Self.resolve(in: global, path: "<全局符号域>")
            if caps.canBuildTunnel {
                symbols = table
                capabilities = caps
                loadedPath = "<宿主已载入，经全局符号域命中>"
                failureDetail = ""
                return true
            }
            log.append("全局符号域（RTLD_DEFAULT）也未命中隧道必需符号")
        }

        failureDetail = log.joined(separator: "\n")
        if !log.isEmpty {
            failureDetail += """

            提示：Gnoix v1.3.40 起 IDevice.framework 从 9.18MB 换成 3.4MB 的精简构建，
            导出符号从 28785 个降到 101 个，插件依赖的 rp_pairing_file_from_bytes /
            adapter_connect / adapter_send / adapter_recv / rsd_get_services 全部消失
            （二进制里连字符串都搜不到）。遇到这个情况请把宿主回退到 v1.3.39。
            """
        }
        return false
    }

    private static var candidatePaths: [String] {
        var paths: [String] = []

        // v1.0.47：先试插件自带的那份 IDevice。
        // 宿主 v1.3.40 把 IDevice.framework 换成 3.4MB 的精简构建（导出 28785 → 101），
        // 插件依赖的 rp_pairing_file_from_bytes / adapter_connect / rsd_get_services
        // 全部消失，宿主的副本已经彻底不能用了。打包时把 v1.3.39 的全量版（9.18MB）
        // 改名为 WrapIDevice 一起塞进插件 —— 不改名的话 install name 与宿主那份相同，
        // dyld 会直接返回已加载的旧镜像。
        //   外部安装模式：<Plugin>.framework/Frameworks/WrapIDevice.framework/WrapIDevice
        //   内嵌安装模式：宿主会把私有依赖展平到 Gnoix.app/Frameworks/（嵌套目录被删）
        let pluginBundle = Bundle(for: IDeviceFFI.self)
        paths.append(pluginBundle.bundleURL
            .appendingPathComponent("Frameworks/WrapIDevice.framework/WrapIDevice").path)
        paths.append(Bundle.main.bundleURL
            .appendingPathComponent("Frameworks/WrapIDevice.framework/WrapIDevice").path)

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

    private static func resolve(in handle: UnsafeMutableRawPointer, path: String) -> (IDeviceSymbols, IDeviceCapabilities) {
        // RTLD_DEFAULT = (void *)-2，宿主若已把符号暴露到全局作用域可直接命中
        let global = UnsafeMutableRawPointer(bitPattern: -2)

        func sym(_ name: String) -> UnsafeMutableRawPointer? {
            dlsym(handle, name) ?? dlsym(global, name)
        }

        // 全量探测：SymbolCatalog 里的每一个候选都试一次，命中的留作报告。
        var exported: [String] = []
        for name in SymbolCatalog.all where sym(name) != nil {
            exported.append(name)
        }

        var caps = IDeviceCapabilities()
        caps.loadedPath = path
        caps.exported = exported
        let exportedSet = Set(exported)

        // 组可用性只看「必需子集」：宿主没编译的可选函数不拖垮整组
        for group in SymbolCatalog.order {
            guard let names = SymbolCatalog.required[group] else { continue }
            let miss = names.filter { !exportedSet.contains($0) }
            if miss.isEmpty {
                caps.availableGroups.append(group)
            } else {
                caps.missing[group] = miss
            }
        }

        var s = IDeviceSymbols()
        s.pairingGenerate = sym("rp_pairing_file_generate").map { unsafeBitCast($0, to: FnErrPairingGen.self) }
        s.pairingFromBytes = sym("rp_pairing_file_from_bytes").map { unsafeBitCast($0, to: FnErrPairingFromBytes.self) }
        s.pairingToBytes = sym("rp_pairing_file_to_bytes").map { unsafeBitCast($0, to: FnErrPairingToBytes.self) }
        s.pairingFree = sym("rp_pairing_file_free").map { unsafeBitCast($0, to: FnVoidHandle.self) }

        s.tunnelCreateRPPairing = sym("tunnel_create_rppairing").map { unsafeBitCast($0, to: FnErrTunnelCreate.self) }
        s.adapterFree = sym("adapter_free").map { unsafeBitCast($0, to: FnVoidHandle.self) }
        s.rsdHandshakeFree = sym("rsd_handshake_free").map { unsafeBitCast($0, to: FnVoidHandle.self) }

        // CoreDeviceProxy：宿主 SideFFI 用的就是这条（tunnel_create_usb + heartbeat）
        s.tunnelCreateUSB = sym("tunnel_create_usb").map { unsafeBitCast($0, to: FnErrHandleOutOut.self) }
        s.heartbeatConnect = sym("heartbeat_connect").map { unsafeBitCast($0, to: FnErrHandleOut.self) }
        s.heartbeatGetMarco = sym("heartbeat_get_marco").map { unsafeBitCast($0, to: FnHeartbeatGetMarco.self) }
        s.heartbeatSendPolo = sym("heartbeat_send_polo").map { unsafeBitCast($0, to: FnErrVoidHandle.self) }
        s.heartbeatClientFree = sym("heartbeat_client_free").map { unsafeBitCast($0, to: FnVoidHandle.self) }

        s.adapterConnect = sym("adapter_connect").map { unsafeBitCast($0, to: FnErrAdapterConnect.self) }
        s.adapterSend = sym("adapter_send").map { unsafeBitCast($0, to: FnErrSend.self) }
        s.adapterRecv = sym("adapter_recv").map { unsafeBitCast($0, to: FnErrRecv.self) }
        s.adapterStreamClose = sym("adapter_stream_close").map { unsafeBitCast($0, to: FnErrVoidHandle.self) }
        s.adapterClose = sym("adapter_close").map { unsafeBitCast($0, to: FnErrVoidHandle.self) }

        s.rsdServiceAvailable = sym("rsd_service_available").map { unsafeBitCast($0, to: FnErrServiceAvailable.self) }
        s.rsdGetServiceInfo = sym("rsd_get_service_info").map { unsafeBitCast($0, to: FnErrServiceInfo.self) }
        s.rsdGetServices = sym("rsd_get_services").map { unsafeBitCast($0, to: FnErrServiceArray.self) }
        s.rsdFreeServices = sym("rsd_free_services").map { unsafeBitCast($0, to: FnVoidHandle.self) }

        s.remoteServerConnectRSD = sym("remote_server_connect_rsd").map { unsafeBitCast($0, to: FnErrHandleHandle.self) }
        s.remoteServerFree = sym("remote_server_free").map { unsafeBitCast($0, to: FnVoidHandle.self) }
        s.locationSimNew = sym("location_simulation_new").map { unsafeBitCast($0, to: FnErrHandleOut.self) }
        s.locationSimSet = sym("location_simulation_set").map { unsafeBitCast($0, to: FnErrSet.self) }
        s.locationSimClear = sym("location_simulation_clear").map { unsafeBitCast($0, to: FnErrVoidHandle.self) }
        s.locationSimFree = sym("location_simulation_free").map { unsafeBitCast($0, to: FnVoidHandle.self) }

        s.tcpProviderNew = sym("idevice_tcp_provider_new").map { unsafeBitCast($0, to: FnErrProviderNew.self) }
        s.providerFree = sym("idevice_provider_free").map { unsafeBitCast($0, to: FnVoidHandle.self) }
        s.lockdowndConnect = sym("lockdownd_connect").map { unsafeBitCast($0, to: FnErrHandleOut.self) }
        s.lockdowndConnectRSD = sym("lockdownd_connect_rsd").map { unsafeBitCast($0, to: FnErrHandleHandle.self) }
        s.lockdowndClientFree = sym("lockdownd_client_free").map { unsafeBitCast($0, to: FnVoidHandle.self) }
        s.lockdowndGetValue = sym("lockdownd_get_value").map { unsafeBitCast($0, to: FnErrGetValue.self) }
        s.lockdowndStartService = sym("lockdownd_start_service").map { unsafeBitCast($0, to: FnErrStartService.self) }
        s.lockdowndStartSession = sym("lockdownd_start_session").map { unsafeBitCast($0, to: FnErrHandleHandle2.self) }

        s.lockdownSimConnect = sym("lockdown_location_simulation_connect").map { unsafeBitCast($0, to: FnErrHandleOut.self) }
        s.lockdownSimSet = sym("lockdown_location_simulation_set").map { unsafeBitCast($0, to: FnErrSetStrings.self) }
        s.lockdownSimClear = sym("lockdown_location_simulation_clear").map { unsafeBitCast($0, to: FnErrVoidHandle.self) }
        s.lockdownSimFree = sym("lockdown_location_simulation_free").map { unsafeBitCast($0, to: FnVoidHandle.self) }

        s.plistToXML = sym("plist_to_xml").map { unsafeBitCast($0, to: FnPlistToXML.self) }
        s.plistToBin = sym("plist_to_bin").map { unsafeBitCast($0, to: FnPlistToBin.self) }
        s.plistFree = sym("plist_free").map { unsafeBitCast($0, to: FnPlistFree.self) }
        s.plistMemFree = sym("plist_mem_free").map { unsafeBitCast($0, to: FnMemFree.self) }

        s.errorFree = sym("idevice_error_free").map { unsafeBitCast($0, to: FnErrorFree.self) }
        s.dataFree = sym("idevice_data_free").map { unsafeBitCast($0, to: FnDataFree.self) }

        return (s, caps)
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
        if let symbols { symbols.errorFree?(error) }
        throw IDeviceError(code: code, subCode: subCode,
                           message: message.isEmpty ? context : "\(context)：\(message)")
    }

    /// 不抛异常的版本：只把错误转成字符串，供诊断用。
    fileprivate func describe(_ error: UnsafeMutablePointer<IdeviceFfiErrorC>?) -> String? {
        guard let error else { return nil }
        let message = error.pointee.message.map { String(cString: $0) } ?? ""
        let code = error.pointee.code
        let subCode = error.pointee.subCode
        if let symbols { symbols.errorFree?(error) }
        return message.isEmpty ? "code \(code)/\(subCode)" : "\(message)（\(code)/\(subCode)）"
    }

    /// 宿主导出能力的中文报告，供诊断面板原样展示（可复制）。
    public func capabilityReport() -> String {
        let caps = capabilities
        var lines: [String] = []
        if let path = caps.loadedPath { lines.append("加载路径：\(path)") }
        lines.append("命中候选符号：\(caps.exported.count)/\(SymbolCatalog.all.count)")

        // v1.0.46：宿主 v1.3.40 把 IDevice.framework 从 9.18MB 换成 3.4MB 的精简构建，
        // 导出表从 28785 个降到 101 个（只剩 lockdownd / afc / installation_proxy /
        // misagent / image_mounter / cryptexd / debug_proxy / heartbeat / plist 这些
        // 宿主自己装机要用到的客户端），RSD 裸流那套一个不留。
        if caps.exported.count * 2 < SymbolCatalog.all.count {
            lines.append("⚠️ 宿主 IDevice 是精简版（只导出 \(caps.exported.count) 个符号）：Gnoix v1.3.40 起不再导出 adapter_connect / adapter_send / adapter_recv / rsd_get_services / rp_pairing_file_from_bytes|to_bytes|generate，定位模拟无法工作")
            lines.append("   处置：把宿主回退到 v1.3.39（IDevice 仍是全量版，9181072 字节）")
        }

        for group in SymbolCatalog.order {
            if caps.availableGroups.contains(group) {
                lines.append("✓ \(group)")
            } else if let missing = caps.missing[group], !missing.isEmpty {
                let head = missing.prefix(4).joined(separator: ", ")
                let tail = missing.count > 4 ? " 等 \(missing.count) 个" : ""
                lines.append("✗ \(group)：\(head)\(tail)")
            }
        }

        lines.append(caps.dvtLocationSim
                     ? "DVT 定位封装：可用"
                     : "DVT 定位封装：宿主未编译（缺 location_simulation_*）")
        lines.append(caps.lockdownLocationSim
                     ? "Lockdown 定位封装：可用"
                     : "Lockdown 定位封装：宿主未编译（缺 lockdown_location_simulation_*）")
        lines.append(caps.canUseRSDStream
                     ? "RSD 服务直连：可用（adapter_connect + rsd_get_services 齐备）"
                     : "RSD 服务直连：不可用（缺 adapter_* 或 rsd_get_services）")
        lines.append(caps.canUseLockdown
                     ? "自建协议前提：满足（provider + lockdownd 齐备）"
                     : "自建协议前提：不足")
        lines.append(caps.canUseCoreDeviceTunnel
                     ? "CoreDeviceProxy 隧道：宿主有符号，但插件已不再使用（会 abort 宿主）"
                     : "CoreDeviceProxy 隧道：不可用（缺 tunnel_create_usb 或 heartbeat_connect）")
        return lines.joined(separator: "\n")
    }
}

// MARK: - 配对文件

public extension IDeviceFFI {

    func pairingHandle(from data: Data) throws -> UnsafeMutableRawPointer {
        let symbols = try table()
        guard let fromBytes = symbols.pairingFromBytes else {
            throw IDeviceError(code: -1, subCode: 0, message: "宿主未导出 rp_pairing_file_from_bytes")
        }
        var handle: UnsafeMutableRawPointer?
        let error = data.withUnsafeBytes { raw -> UnsafeMutablePointer<IdeviceFfiErrorC>? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return fromBytes(base, UInt(data.count), &handle)
        }
        try check(error, context: "RPPairing 文件解析失败")
        guard let handle else {
            throw IDeviceError(code: -1, subCode: 0, message: "RPPairing 文件解析失败")
        }
        return handle
    }

    func pairingData(_ handle: UnsafeMutableRawPointer) throws -> Data {
        let symbols = try table()
        guard let toBytes = symbols.pairingToBytes else {
            throw IDeviceError(code: -1, subCode: 0, message: "宿主未导出 rp_pairing_file_to_bytes")
        }
        var buffer: UnsafeMutablePointer<UInt8>?
        var length: UInt = 0
        let error = toBytes(handle, &buffer, &length)
        try check(error, context: "RPPairing 序列化失败")
        guard let buffer else { return Data() }
        defer { symbols.dataFree?(buffer, length) }
        return Data(bytes: buffer, count: Int(length))
    }

    func generatePairingFile(hostname: String) throws -> (handle: UnsafeMutableRawPointer, data: Data) {
        let symbols = try table()
        guard let generate = symbols.pairingGenerate else {
            throw IDeviceError(code: -1, subCode: 0, message: "宿主未导出 rp_pairing_file_generate")
        }
        var handle: UnsafeMutableRawPointer?
        let error = generate(hostname, &handle)
        try check(error, context: "生成 RPPairing 文件失败")
        guard let handle else {
            throw IDeviceError(code: -1, subCode: 0, message: "生成 RPPairing 文件失败")
        }
        let data = try pairingData(handle)
        return (handle, data)
    }

    func freePairing(_ handle: UnsafeMutableRawPointer?) {
        guard let handle, let symbols else { return }
        symbols.pairingFree?(handle)
    }
}

// MARK: - 设备会话

/// iOS 17+ 的 DVT 定位会话：隧道 → RSD → DVT → LocationSimulation。
/// 注意：宿主 IDevice.framework 通常**没有**导出 location_simulation_*，
/// 此时 open() 会明确报错，上层应改用 SelfMadeLocationSimulation。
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
    /// 宿主是否具备 DVT 定位模拟的封装函数。
    public var isSupported: Bool {
        symbols.locationSimNew != nil && symbols.locationSimSet != nil
    }
    /// RSD handshake，供上层查询服务端口用。
    public var rsdHandshake: UnsafeMutableRawPointer? { handshake }

    /// 依次打开 DVT service hub 与 LocationSimulation 通道。
    public func open() throws {
        let ffi = IDeviceFFI.shared
        guard let connect = symbols.remoteServerConnectRSD else {
            throw IDeviceError(code: -1, subCode: 0, message: "宿主未导出 remote_server_connect_rsd")
        }
        var serverHandle: UnsafeMutableRawPointer?
        try ffi.check(connect(adapter, handshake, &serverHandle),
                      context: "打开 DVT 服务失败")
        guard let serverHandle else {
            throw IDeviceError(code: -1, subCode: 0, message: "打开 DVT 服务失败")
        }
        server = serverHandle

        guard let simNew = symbols.locationSimNew else {
            throw IDeviceError(code: -1, subCode: 0,
                               message: "宿主的 IDevice.framework 没有编译定位模拟功能（缺 location_simulation_*），DVT 通道无法使用")
        }
        var simHandle: UnsafeMutableRawPointer?
        try ffi.check(simNew(serverHandle, &simHandle), context: "打开定位模拟服务失败")
        guard let simHandle else {
            throw IDeviceError(code: -1, subCode: 0, message: "打开定位模拟服务失败")
        }
        simulation = simHandle
    }

    public func setLocation(latitude: Double, longitude: Double) throws {
        guard let simulation, let set = symbols.locationSimSet else {
            throw IDeviceError(code: -1, subCode: 0, message: "定位服务未就绪")
        }
        try IDeviceFFI.shared.check(set(simulation, latitude, longitude),
                                    context: "设置模拟位置失败")
    }

    public func clearLocation() throws {
        guard let simulation, let clear = symbols.locationSimClear else { return }
        try IDeviceFFI.shared.check(clear(simulation), context: "清除模拟位置失败")
    }

    public func close() {
        if let simulation { symbols.locationSimFree?(simulation) }
        if let server { symbols.remoteServerFree?(server) }
        if let handshake { symbols.rsdHandshakeFree?(handshake) }
        if let adapter { symbols.adapterFree?(adapter) }
        simulation = nil
        server = nil
        handshake = nil
        adapter = nil
    }

    deinit { close() }
}

/// iOS 16 及以下的 lockdown 定位会话（宿主导出了 lockdown_location_simulation_* 时才可用）。
public final class LockdownSession {

    private let symbols: IDeviceSymbols
    private var provider: UnsafeMutableRawPointer?
    private var simulation: UnsafeMutableRawPointer?

    fileprivate init(symbols: IDeviceSymbols, provider: UnsafeMutableRawPointer) {
        self.symbols = symbols
        self.provider = provider
    }

    public var isReady: Bool { simulation != nil }

    public func open() throws {
        guard let connect = symbols.lockdownSimConnect else {
            throw IDeviceError(code: -1, subCode: 0,
                               message: "宿主的 IDevice.framework 没有编译 lockdown 定位模拟功能")
        }
        var handle: UnsafeMutableRawPointer?
        try IDeviceFFI.shared.check(connect(provider, &handle),
                                    context: "打开 lockdown 定位服务失败")
        guard let handle else {
            throw IDeviceError(code: -1, subCode: 0, message: "打开 lockdown 定位服务失败")
        }
        simulation = handle
    }

    public func setLocation(latitude: Double, longitude: Double) throws {
        guard let simulation, let set = symbols.lockdownSimSet else {
            throw IDeviceError(code: -1, subCode: 0, message: "定位服务未就绪")
        }
        let lat = String(format: "%.8f", latitude)
        let lon = String(format: "%.8f", longitude)
        try IDeviceFFI.shared.check(set(simulation, lat, lon),
                                    context: "设置模拟位置失败")
    }

    public func clearLocation() throws {
        guard let simulation, let clear = symbols.lockdownSimClear else { return }
        try IDeviceFFI.shared.check(clear(simulation), context: "清除模拟位置失败")
    }

    public func close() {
        if let simulation { symbols.lockdownSimFree?(simulation) }
        if let provider { symbols.providerFree?(provider) }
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
        guard let tunnel = symbols.tunnelCreateRPPairing else {
            throw IDeviceError(code: -1, subCode: 0, message: "宿主未导出 tunnel_create_rppairing")
        }
        let pairingHandle = try pairingHandle(from: pairing)
        defer { symbols.pairingFree?(pairingHandle) }

        var adapter: UnsafeMutableRawPointer?
        var handshake: UnsafeMutableRawPointer?

        let error = withSockaddr(host: host, port: port) { sock, length in
            tunnel(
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
        guard let providerNew = symbols.tcpProviderNew else {
            throw IDeviceError(code: -1, subCode: 0, message: "宿主未导出 idevice_tcp_provider_new")
        }
        let pairingHandle = try pairingHandle(from: pairing)

        var provider: UnsafeMutableRawPointer?
        let error = withSockaddr(host: host, port: port) { sock, _ in
            providerNew(sock, pairingHandle, "WrapPinLocation", &provider)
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
        // 用 sockaddr_storage（128 字节）做底，只填 IPv4 那几个字段。
        // 宿主那边是 Rust：如果它按 sockaddr_storage 去读，用 16 字节的 sockaddr_in
        // 会读到栈上相邻内存，family/端口变成垃圾值，接着 unwrap 失败就 abort 整个进程。
        // 缓冲区给足 128 字节，越界读也落在我们自己分配的内存里。
        var storage = sockaddr_storage()
        return withUnsafeMutablePointer(to: &storage) { raw -> T in
            raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                // Darwin 的 sockaddr_in 需要填 sin_len
                sin.pointee.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                sin.pointee.sin_family = sa_family_t(AF_INET)
                sin.pointee.sin_port = port.bigEndian
                inet_pton(AF_INET, host, &sin.pointee.sin_addr)
            }
            return raw.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                body(sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    /// 把 Swift 闭包桥接成 C 回调；回调必须返回进程内常驻的 C 字符串，
    /// 所以这里用全局缓冲区暂存 PIN，保证生命周期覆盖一次调用。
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
        let bytes = Array(value.utf8CString)
        buffer = bytes + [CChar](repeating: 0, count: max(0, 64 - bytes.count))
        return buffer.withUnsafeBufferPointer { $0.baseAddress }
    }
}

// MARK: - 内部共享

extension IDeviceFFI {
    /// 供 LocationSimulation.swift 复用的符号表与 socketaddr 工具。
    func sharedSymbols() throws -> IDeviceSymbols { try table() }
    func sharedSockaddr<T>(host: String, port: UInt16, _ body: (UnsafePointer<sockaddr>?, socklen_t) -> T) -> T {
        withSockaddr(host: host, port: port, body)
    }
    func sharedDescribe(_ error: UnsafeMutablePointer<IdeviceFfiErrorC>?) -> String? { describe(error) }
    func sharedCheck(_ error: UnsafeMutablePointer<IdeviceFfiErrorC>?, context: String) throws {
        try check(error, context: context)
    }
}
