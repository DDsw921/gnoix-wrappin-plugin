//
//  TraceLog.swift
//  WrapPinLocation
//
//  落盘的「步骤轨迹」。
//
//  为什么需要它：连设备那一段全是 C/Rust FFI 调用，一旦宿主那边 abort，
//  进程直接没了 —— Swift 的 do/catch 接不住，print 也来不及刷出去。
//  所以每次进 FFI 前先把「正要做什么」同步写进 UserDefaults，
//  崩了重开 App 还能看到最后一条，就知道死在哪一步。
//

import Foundation

public enum TraceLog {

    private static let key = "wrappin.trace"
    private static let limit = 80
    private static let lock = NSLock()

    private static let formatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss.SSS"
        return df
    }()

    /// 记一步。会立刻 synchronize，保证崩溃也不丢。
    public static func step(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        var lines = UserDefaults.standard.stringArray(forKey: key) ?? []
        let stamp = formatter.string(from: Date())
        lines.append("\(stamp)  \(text)")
        if lines.count > limit {
            lines.removeFirst(lines.count - limit)
        }
        UserDefaults.standard.set(lines, forKey: key)
        UserDefaults.standard.synchronize()
    }

    public static var text: String {
        lock.lock()
        defer { lock.unlock() }
        let lines = UserDefaults.standard.stringArray(forKey: key) ?? []
        return lines.isEmpty ? "（还没有记录）" : lines.joined(separator: "\n")
    }

    public static var lastLine: String? {
        lock.lock()
        defer { lock.unlock() }
        return UserDefaults.standard.stringArray(forKey: key)?.last
    }

    /// 上一次运行是不是死在连接过程里（宿主 abort 的话，最后一条会停在中间某步）。
    /// 正常结束时最后一条是「⑤ 连接完成」。
    public static var crashedMidway: String? {
        guard let last = lastLine else { return nil }
        if last.contains("连接完成") { return nil }
        let markers = ["开始连接", "① ", "② ", "③ ", "④ ", "provider", "lockdownd",
                       "start_service", "DTX", "adapter_", "RSD：", "会话："]
        return markers.contains(where: { last.contains($0) }) ? last : nil
    }

    public static func clear() {
        lock.lock()
        defer { lock.unlock() }
        UserDefaults.standard.removeObject(forKey: key)
        UserDefaults.standard.synchronize()
    }
}
