//
//  DTXSession.swift
//  WrapPinLocation
//
//  iOS 17+ 通过 `com.apple.instruments.dtservicehub` 走 DTX 协议修改设备位置。
//
//  为什么是这一条路（v1.0.16 真机 85 个服务清单坐实）：
//    - 清单里没有 `com.apple.dt.simulatelocation`
//    - `com.apple.instruments.dtservicehub` 在清单里 **不带 [remoteXPC]**
//      → 直接用 adapter_connect(adapter, port) 就是裸字节流，不需要 HTTP/2 + RemoteXPC
//    - WrapPin 二进制字符串也印证了同一条链路：
//        com.apple.instruments.dtservicehub
//        com.apple.instruments.server.services.LocationSimulation
//        simulateLocationWithLatitude:longitude:
//        stopLocationSimulation
//
//  线格式（与 pymobiledevice3 / WrapPin 一致，全部小端）：
//    Fragment header (32 B):
//      u32 magic = 0x1F3D5B79
//      u32 header_size = 32
//      u16 index, u16 count
//      u32 data_size
//      u32 identifier        (请求递增，回复沿用)
//      u32 conversation_index (0 = 请求/通知，1 = 回复)
//      i32 channel_code      (0 = 控制通道，1 = 定位服务通道)
//      u32 flags             (bit0 = EXPECTS_REPLY)
//    Body:
//      u8 msg_type (0=OK, 1=DATA, 2=DISPATCH, 3=OBJECT, 4=ERROR)
//      u8 flags_a, u8 flags_b, u8 reserved
//      u32 aux_size, u32 total_size, u32 flags
//      [aux] [payload]
//
//    payload 是 NSKeyedArchiver 归档的对象（selector 字符串 / 参数字典 / NSNumber）；
//    aux 是 DTX PrimitiveDictionary：
//      u32 0x1F0, u32 0, u64 body_len, 然后每个参数 [u32 10 (PNull)] [primitive]
//      普通对象参数为 PBuf：u32 2, u32 len, [NSKeyedArchive bytes]
//
//  线程纪律：所有读写都在 RSDLocationLink 的串行队列上执行，与 adapter 同线程。
//

import Foundation
import Darwin

// MARK: - 字节工具

private func dtxAppendU16(_ value: UInt16, to out: inout Data) {
    out.append(UInt8(truncatingIfNeeded: value))
    out.append(UInt8(truncatingIfNeeded: value >> 8))
}

private func dtxAppendU32(_ value: UInt32, to out: inout Data) {
    for shift in stride(from: 0, to: 32, by: 8) {
        out.append(UInt8(truncatingIfNeeded: value >> shift))
    }
}

private func dtxAppendU64(_ value: UInt64, to out: inout Data) {
    for shift in stride(from: 0, to: 64, by: 8) {
        out.append(UInt8(truncatingIfNeeded: value >> shift))
    }
}

private func dtxReadU16(_ data: Data, _ offset: Int) -> UInt16 {
    var value: UInt16 = 0
    for index in 0..<2 {
        value |= UInt16(data[offset + index]) << (index * 8)
    }
    return value
}

private func dtxReadU32(_ data: Data, _ offset: Int) -> UInt32 {
    var value: UInt32 = 0
    for index in 0..<4 {
        value |= UInt32(data[offset + index]) << (index * 8)
    }
    return value
}

// MARK: - NSKeyedArchiver

private enum DTXArchive {
    /// 生成与 NSKeyedUnarchiver / bpylist2 兼容的归档字节（字符串 / 字典）
    static func encode(_ value: Any) throws -> Data {
        try NSKeyedArchiver.archivedData(withRootObject: value, requiringSecureCoding: false)
    }

    /// bpylist2 兼容的 **内联 Double** NSKeyedArchive：
    /// `{"$archiver":"NSKeyedArchiver","$top":UID(1),"$objects":["$null", <real 8B>],"$version":10000}`
    ///
    /// v1.0.20 关键修复：pymobiledevice3 (`bpylist2.archiver.archive(float)`) 与 WrapPin 原版
    /// 对 `simulateLocationWithLatitude:longitude:` 的两个 double 参数都采用内联 real，
    /// 而不是 `NSKeyedArchiver(NSNumber)` 的 `{"NS.dbl":..., "$class":NSNumber}` 对象字典。
    /// v1.0.19 设备虽回 OK（type=0），但参数被 DTX 层当作字典/NSCoding 对象而非数值，
    /// 导致系统定位静默不变。这里手写最小 bplist00，与 WrapPin 字节级对齐。
    static func inlineDouble(_ value: Double) -> Data {
        var objects: [Data] = []
        func add(_ bytes: Data) -> UInt8 {
            objects.append(bytes)
            return UInt8(objects.count - 1)
        }
        func ascii(_ text: String) -> UInt8 {
            let raw = Array(text.utf8)
            var out = Data()
            if raw.count < 15 {
                out.append(0x50 | UInt8(raw.count))
            } else {
                out.append(0x5F)
                out.append(0x10)
                out.append(UInt8(raw.count))
            }
            out.append(contentsOf: raw)
            return add(out)
        }
        func uidObject(_ index: UInt8) -> UInt8 {
            add(Data([0x80, index]))
        }

        let iNull = ascii("$null")                          // 0
        var real = Data([0x23])                             // bplist real (8 B, big-endian IEEE754)
        var bits = value.bitPattern.bigEndian
        withUnsafeBytes(of: &bits) { real.append(contentsOf: $0) }
        let iReal = add(real)                               // 1
        let iArchiver = ascii("$archiver")                  // 2
        let iArchiverName = ascii("NSKeyedArchiver")        // 3
        let iTop = ascii("$top")                            // 4
        let iObjects = ascii("$objects")                    // 5
        let iVersion = ascii("$version")                    // 6
        let iVersion10000 = add(Data([0x11, 0x27, 0x10]))   // 7
        let iObjectsArray = add(Data([0xA2, iNull, iReal])) // 8
        let iTopUid = uidObject(iReal)                      // 9 -> UID(1)

        let entries = [
            (iTop, iTopUid),
            (iArchiver, iArchiverName),
            (iObjects, iObjectsArray),
            (iVersion, iVersion10000)
        ].sorted { $0.0 < $1.0 }
        var root = Data([0xD0 | UInt8(entries.count)])
        root.append(contentsOf: entries.map { $0.0 })
        root.append(contentsOf: entries.map { $1 })
        let iRoot = add(root)                               // 10

        var out = Data("bplist00".utf8)
        var offsets: [Int] = []
        for object in objects {
            offsets.append(out.count)
            out.append(object)
        }
        let tableOffset = out.count
        for offset in offsets {
            var be = UInt64(offset).bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        }
        // trailer：6 B 保留 + offsetIntSize(8) + objectRefSize(1) + numObjects + topObject + offsetTableOffset
        out.append(contentsOf: [0, 0, 0, 0, 0, 0, 8, 1])
        for number in [UInt64(objects.count), UInt64(iRoot), UInt64(tableOffset)] {
            var be = number.bigEndian
            withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        }
        return out
    }
}

// MARK: - Aux 参数编码

private enum DTXAux {
    /// 位置参数列表：每个参数都是 NSKeyedArchive 编码后的 PBuf
    static func buffers(_ items: [Data]) -> Data {
        var body = Data()
        for item in items {
            dtxAppendU32(10, to: &body)                 // PNull（位置槽 key）
            dtxAppendU32(2, to: &body)                  // PBuf
            dtxAppendU32(UInt32(item.count), to: &body)
            body.append(item)
        }
        return wrap(body)
    }

    /// `_requestChannelWithCode:identifier:` 专用：PDict({PNull: [PInt32(code), PBuf(archive)]})
    /// 对照 pymobiledevice3 的 `MessageAux.build([PInt32(code), identifier])`：
    /// 每个参数都带一次 PNull 键，PInt32 本身没有 PNull 前缀。
    static func int32ThenBuffer(_ code: Int32, _ buffer: Data) -> Data {
        var body = Data()
        dtxAppendU32(10, to: &body)                     // PNull（第 1 个参数 key）
        dtxAppendU32(3, to: &body)                      // PInt32
        dtxAppendU32(UInt32(bitPattern: code), to: &body)
        dtxAppendU32(10, to: &body)                     // PNull（第 2 个参数 key）
        dtxAppendU32(2, to: &body)                      // PBuf
        dtxAppendU32(UInt32(buffer.count), to: &body)
        body.append(buffer)
        return wrap(body)
    }

    /// 无参数调用（如 stopLocationSimulation）
    static let empty = Data()

    private static func wrap(_ body: Data) -> Data {
        var out = Data(capacity: 16 + body.count)
        dtxAppendU32(0x1F0, to: &out)                   // PrimitiveDictionary 类型 + flags
        dtxAppendU32(0, to: &out)                       // unknown_flags
        dtxAppendU64(UInt64(body.count), to: &out)
        out.append(body)
        return out
    }
}

// MARK: - 帧

private struct DTXFrame {
    enum MessageType: UInt8 {
        case ok = 0
        case data = 1
        case dispatch = 2
        case object = 3
        case error = 4
    }

    var identifier: UInt32
    var conversationIndex: UInt32
    var channelCode: Int32
    var flags: UInt32
    var type: MessageType
    var aux: Data
    var payload: Data

    static let magic: UInt32 = 0x1F3D5B79
    static let headerSize: UInt32 = 32

    func wireData() -> Data {
        let bodySize = 16 + aux.count + payload.count
        var out = Data(capacity: Int(Self.headerSize) + bodySize)
        dtxAppendU32(Self.magic, to: &out)
        dtxAppendU32(Self.headerSize, to: &out)
        dtxAppendU16(0, to: &out)                       // index
        dtxAppendU16(1, to: &out)                       // count
        dtxAppendU32(UInt32(bodySize), to: &out)
        dtxAppendU32(identifier, to: &out)
        dtxAppendU32(conversationIndex, to: &out)
        dtxAppendU32(UInt32(bitPattern: channelCode), to: &out)
        dtxAppendU32(flags, to: &out)

        out.append(type.rawValue)
        out.append(0)                                   // flags_a
        out.append(0)                                   // flags_b
        out.append(0)                                   // reserved
        dtxAppendU32(UInt32(aux.count), to: &out)
        dtxAppendU32(UInt32(aux.count + payload.count), to: &out)
        dtxAppendU32(0, to: &out)
        out.append(aux)
        out.append(payload)
        return out
    }
}

// MARK: - DTX 会话

/// 一条建立在 `com.apple.instruments.dtservicehub` 端口上的 DTX 会话。
///
/// 生命周期：
///   1. `open()`：adapter_connect → 能力握手 → 请求 LocationSimulation 通道
///   2. `setLocation(latitude:longitude:)`：调 `simulateLocationWithLatitude:longitude:`
///   3. `stop()`：调 `stopLocationSimulation` 恢复真实位置
///   4. `close()`：关闭流
public final class DTXSession {

    private static let locationService = "com.apple.instruments.server.services.LocationSimulation"
    private static let selectorCapabilities = "_notifyOfPublishedCapabilities:"
    private static let selectorRequestChannel = "_requestChannelWithCode:identifier:"
    private static let selectorSetLocation = "simulateLocationWithLatitude:longitude:"
    private static let selectorStop = "stopLocationSimulation"

    private let tunnel: RSDTunnel
    private let symbols: IDeviceSymbols
    private let ffi = IDeviceFFI.shared
    private var stream: UnsafeMutableRawPointer?
    private var nextIdentifier: UInt32 = 1

    public private(set) var isReady = false
    private var channelCode: Int32 = 1

    init(tunnel: RSDTunnel, symbols: IDeviceSymbols) {
        self.tunnel = tunnel
        self.symbols = symbols
    }

    deinit {
        if let stream { tunnel.closeStream(stream) }
    }

    // MARK: 打开

    func open(port: UInt16) throws {
        rxBuffer.removeAll(keepingCapacity: true)
        stream = try tunnel.openStream(port: port)
        do {
            try performHandshake()
            try requestChannel(Self.locationService)
            isReady = true
            TraceLog.step("DTX：LocationSimulation 通道已就绪")
        } catch {
            tunnel.closeStream(stream)
            stream = nil
            throw error
        }
    }

    /// 能力握手：双方各发一次 `_notifyOfPublishedCapabilities:`
    private func performHandshake() throws {
        TraceLog.step("DTX：握手 1/6 归档 capabilities")
        let capabilities = try DTXArchive.encode([
            "com.apple.private.DTXBlockCompression": 0,
            "com.apple.private.DTXConnection": 1
        ])
        TraceLog.step("DTX：握手 2/6 归档 selector")
        let selectorData = try DTXArchive.encode(Self.selectorCapabilities)
        let frame = DTXFrame(identifier: nextId(),
                             conversationIndex: 0,
                             channelCode: 0,
                             flags: 0,
                             type: .dispatch,
                             aux: DTXAux.buffers([capabilities]),
                             payload: selectorData)
        TraceLog.step("DTX：握手 3/6 组帧完成 \(frame.wireData().count) 字节")
        try send(frame)
        TraceLog.step("DTX：握手 4/6 已发送能力公告")

        // 等设备广播它的能力字典（最多跳过 8 帧其他通知）
        for _ in 0..<8 {
            TraceLog.step("DTX：握手 5/6 等待设备帧")
            let incoming = try readFrame()
            TraceLog.step("DTX：握手 6/6 收到帧 type=\(incoming.type.rawValue) id=\(incoming.identifier)")
            try ackIfNeeded(incoming)
            guard let selector = Self.archivedSelector(incoming.payload) else { continue }
            TraceLog.step("DTX：设备公告 \(selector)")
            guard selector == Self.selectorCapabilities else { continue }
            TraceLog.step("DTX：能力握手完成")
            return
        }
        throw IDeviceError(code: -1, subCode: 0, message: "DTX 能力握手超时：设备没有广播 capabilities")
    }

    /// 请求打开 `com.apple.instruments.server.services.LocationSimulation` 通道
    private func requestChannel(_ identifier: String) throws {
        TraceLog.step("DTX：请求通道 \(identifier)")
        let identifierData = try DTXArchive.encode(identifier)
        let id = nextId()
        let frame = DTXFrame(identifier: id,
                             conversationIndex: 0,
                             channelCode: 0,
                             flags: 1,                       // EXPECTS_REPLY
                             type: .dispatch,
                             aux: DTXAux.int32ThenBuffer(channelCode, identifierData),
                             payload: try DTXArchive.encode(Self.selectorRequestChannel))
        try send(frame)
        TraceLog.step("DTX：通道请求已发出，等待回复")

        let reply = try waitReply(id)
        switch reply.type {
        case .ok, .object:
            return
        case .error:
            throw IDeviceError(code: -1, subCode: 0,
                               message: "DTX 打开定位通道被拒：\(describeErrorPayload(reply.payload))")
        default:
            throw IDeviceError(code: -1, subCode: 0, message: "DTX 通道请求收到异常回复（type=\(reply.type.rawValue)）")
        }
    }

    // MARK: 定位操作

    func setLocation(latitude: Double, longitude: Double) throws {
        guard isReady, stream != nil else {
            throw IDeviceError(code: -1, subCode: 0, message: "DTX 会话未就绪")
        }
        let lat = DTXArchive.inlineDouble(latitude)
        let lon = DTXArchive.inlineDouble(longitude)
        TraceLog.step("DTX：设置位置参数归档 \(lat.count)B / \(lon.count)B（内联 double）")
        let id = nextId()
        let frame = DTXFrame(identifier: id,
                             conversationIndex: 0,
                             channelCode: channelCode,
                             flags: 1,
                             type: .dispatch,
                             aux: DTXAux.buffers([lat, lon]),
                             payload: try DTXArchive.encode(Self.selectorSetLocation))
        try send(frame)
        let reply = try waitReply(id)
        if reply.type == .error {
            throw IDeviceError(code: -1, subCode: 0,
                               message: "DTX 设置位置被拒：\(describeErrorPayload(reply.payload))")
        }
    }

    func stop() throws {
        guard isReady, stream != nil else { return }
        let frame = DTXFrame(identifier: nextId(),
                             conversationIndex: 0,
                             channelCode: channelCode,
                             flags: 0,
                             type: .dispatch,
                             aux: DTXAux.empty,
                             payload: try DTXArchive.encode(Self.selectorStop))
        try send(frame)
    }

    func close() {
        isReady = false
        rxBuffer.removeAll(keepingCapacity: true)
        if let stream {
            tunnel.closeStream(stream)
            self.stream = nil
        }
    }

    // MARK: 收发

    private func nextId() -> UInt32 {
        let value = nextIdentifier
        nextIdentifier &+= 1
        return value
    }

    private func send(_ frame: DTXFrame) throws {
        guard let stream, let send = symbols.adapterSend else {
            throw IDeviceError(code: -1, subCode: 0, message: "DTX：服务流不可用")
        }
        let bytes = frame.wireData()
        TraceLog.step("DTX：→ adapter_send(\(bytes.count) B, stream=\(String(format: "%p", UInt(bitPattern: stream))))")
        let error = bytes.withUnsafeBytes { raw -> UnsafeMutablePointer<IdeviceFfiErrorC>? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return send(stream, base, UInt(bytes.count))
        }
        TraceLog.step("DTX：← adapter_send 返回")
        if let error {
            throw IDeviceError(code: -1, subCode: 0,
                               message: "DTX 写入失败：\(ffi.sharedDescribe(error) ?? "未知")")
        }
    }

    private func waitReply(_ expectedId: UInt32) throws -> DTXFrame {
        for _ in 0..<20 {
            let incoming = try readFrame()
            if incoming.identifier == expectedId && incoming.conversationIndex != 0 {
                return incoming
            }
            try ackIfNeeded(incoming)
        }
        throw IDeviceError(code: -1, subCode: 0, message: "DTX 没有收到 id=\(expectedId) 的回复")
    }

    /// 设备主动发来且要求回复时，回一个 OK 帧，避免对端等待
    private func ackIfNeeded(_ incoming: DTXFrame) throws {
        guard incoming.conversationIndex == 0 && (incoming.flags & 1) != 0 else { return }
        let ack = DTXFrame(identifier: incoming.identifier,
                           conversationIndex: 1,
                           channelCode: -incoming.channelCode,
                           flags: 0,
                           type: .ok,
                           aux: Data(),
                           payload: Data())
        try send(ack)
    }

    /// adapter_recv 每次只调一次底层 read，内部缓冲固定 2048 字节。
    /// 多读出来的字节留在 rxBuffer，供后续 readFrame 消费，避免丢帧边界。
    private var rxBuffer = Data()

    private func recvExact(_ count: Int) throws -> Data {
        while rxBuffer.count < count {
            try recvMore()
        }
        let result = Data(rxBuffer.prefix(count))
        rxBuffer.removeFirst(count)
        return result
    }

    private func recvMore() throws {
        guard let stream, let recv = symbols.adapterRecv else {
            throw IDeviceError(code: -1, subCode: 0, message: "DTX：adapter_recv 不可用")
        }
        // 上游实现：`let mut buf = [0; 2048]; adapter.read(&mut buf)`，
        // 若 received_len > max_length 会直接返回 FfiBufferTooSmall 且不拷贝，
        // 所以 max_length 必须恒为 2048，不能按剩余需求缩小。
        let capacity = 2048
        var chunk = [UInt8](repeating: 0, count: capacity)
        var got: UInt = 0
        let error = chunk.withUnsafeMutableBytes { raw -> UnsafeMutablePointer<IdeviceFfiErrorC>? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return recv(stream, base, &got, UInt(capacity))
        }
        if let error {
            throw IDeviceError(code: -1, subCode: 0,
                               message: "DTX 读取失败：\(ffi.sharedDescribe(error) ?? "未知")")
        }
        if got == 0 {
            throw IDeviceError(code: -1, subCode: 0, message: "DTX：对端关闭了服务流")
        }
        chunk.withUnsafeBytes { raw in
            if let base = raw.bindMemory(to: UInt8.self).baseAddress {
                rxBuffer.append(base, count: Int(got))
            }
        }
        TraceLog.step("DTX：← adapter_recv got=\(got)，缓冲 \(rxBuffer.count) B")
    }

    private func readFrame() throws -> DTXFrame {
        var header = try recvExact(Int(DTXFrame.headerSize))
        guard dtxReadU32(header, 0) == DTXFrame.magic else {
            let got = dtxReadU32(header, 0)
            throw IDeviceError(code: -1, subCode: 0,
                               message: String(format: "DTX：收到非法帧头 magic=0x%08x", got))
        }
        let headerSize = Int(dtxReadU32(header, 4))
        if headerSize > Int(DTXFrame.headerSize) {
            _ = try recvExact(headerSize - Int(DTXFrame.headerSize))
        }
        let count = Int(dtxReadU16(header, 10))
        let dataSize = Int(dtxReadU32(header, 12))
        let identifier = dtxReadU32(header, 16)
        let conversation = dtxReadU32(header, 20)
        let channel = Int32(bitPattern: dtxReadU32(header, 24))
        let flags = dtxReadU32(header, 28)

        guard count >= 1, count <= 64, dataSize >= 16, dataSize <= 128 * 1024 * 1024 else {
            throw IDeviceError(code: -1, subCode: 0,
                               message: "DTX：异常分片信息 count=\(count) dataSize=\(dataSize)")
        }
        // 多分片重组（对照 pymobiledevice3/dtx/DEVELOPMENT.md）：
        // 首片 index=0 的 data_size 是「整条消息的装配总长」，首片不带 body；
        // 后续 count-1 片各自带 32 B 片头 + 本片 body，按到达顺序拼接。
        var body = Data()
        if count == 1 {
            body = try recvExact(dataSize)
        } else {
            body.reserveCapacity(dataSize)
            for index in 1..<count {
                let nextHeader = try recvExact(Int(DTXFrame.headerSize))
                guard dtxReadU32(nextHeader, 0) == DTXFrame.magic else {
                    throw IDeviceError(code: -1, subCode: 0, message: "DTX：后续分片 \(index)/\(count) magic 错误")
                }
                let partSize = Int(dtxReadU32(nextHeader, 12))
                body.append(try recvExact(partSize))
            }
            guard body.count == dataSize else {
                throw IDeviceError(code: -1, subCode: 0,
                                   message: "DTX：分片装配长度不一致 期望=\(dataSize) 实得=\(body.count) count=\(count)")
            }
        }

        guard let type = DTXFrame.MessageType(rawValue: body[0]) else {
            throw IDeviceError(code: -1, subCode: 0,
                               message: String(format: "DTX：未知消息类型 0x%02x", body[0]))
        }
        // 16 B payload header（小端）：
        //   [0] msg_type, [1] flags_a, [2] flags_b, [3] reserved,
        //   [4..8) aux_size u32, [8..12) total_size u32 (aux + payload), [12..16) flags u32
        // v1.0.18 误从偏移 8/12 读取，把 total_size 当 aux_size、flags 当 total_size，
        // 于是真机回 8941 B capabilities 时报「aux=8925 total=0」。v1.0.19 修正为 4/8。
        let auxSize = Int(dtxReadU32(body, 4))
        let totalSize = Int(dtxReadU32(body, 8))
        TraceLog.step("DTX：← 帧解析 type=\(type.rawValue) id=\(identifier) conv=\(conversation) ch=\(channel) flags=\(flags) aux=\(auxSize) total=\(totalSize) body=\(body.count)")
        guard totalSize <= body.count - 16, auxSize <= totalSize else {
            throw IDeviceError(code: -1, subCode: 0,
                               message: "DTX：载荷长度不一致 aux=\(auxSize) total=\(totalSize) body=\(body.count)")
        }
        let aux = body.subdata(in: 16..<(16 + auxSize))
        let payload = body.subdata(in: (16 + auxSize)..<(16 + totalSize))
        if let selector = Self.archivedSelector(payload) {
            TraceLog.step("DTX：← selector \(selector)（payload \(payload.count) B）")
        }
        return DTXFrame(identifier: identifier,
                        conversationIndex: conversation,
                        channelCode: channel,
                        flags: flags,
                        type: type,
                        aux: aux,
                        payload: payload)
    }

    /// 从 NSKeyedArchiver 归档里取出 selector 字符串（$objects 数组里的 NSString）
    private static func archivedSelector(_ payload: Data) -> String? {
        guard let plist = (try? PropertyListSerialization.propertyList(
            from: payload, options: [], format: nil)) as? [String: Any],
              let objects = plist["$objects"] as? [Any] else { return nil }
        for item in objects {
            if let text = item as? String, text.hasPrefix("_") { return text }
        }
        return nil
    }

    private func describeErrorPayload(_ payload: Data) -> String {
        guard let object = (try? PropertyListSerialization.propertyList(
            from: payload, options: [], format: nil)) as? [String: Any] else {
            return "未知错误（\(payload.count) 字节）"
        }
        if let info = object["NS.userInfo"] as? [String: Any],
           let desc = info["NSLocalizedDescription"] as? String {
            return desc
        }
        return "\(object)"
    }
}
