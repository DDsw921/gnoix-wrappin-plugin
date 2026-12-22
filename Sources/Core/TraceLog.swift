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
    /// v1.0.34：80 → 400。一次连接要写十几条（DTX 每次 recv 都记一行），
    /// 80 行只够记一轮半 —— 真机日志里「第一次点开始模拟失败」那段原因
    /// 就是被第二次尝试的日志整段挤掉的，导致事后完全没法复盘。
    private static let limit = 400
    private static let lock = NSLock()

    /// v1.0.37：每记一步就回调一次，UI 把最后一步显示在按钮下面。
    /// 以前「建立中」是个静止的转圈 —— 用户看不出到底在试哪个端口、
    /// 已经试了几个、是不是已经卡死了。有了这个钩子，转圈下面会滚
    /// 「RSD：端口无监听，跳过 10.7.0.1:52748」这类实时进度。
    /// 回调在主线程，且在本函数返回之后才触发（避免重入锁）。
    public static var onStep: ((String) -> Void)?

    private static let formatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss.SSS"
        return df
    }()

    /// 记一步。会立刻 synchronize，保证崩溃也不丢。
    public static func step(_ text: String) {
        var hook: ((String) -> Void)?
        lock.lock()
        var lines = UserDefaults.standard.stringArray(forKey: key) ?? []
        let stamp = formatter.string(from: Date())
        lines.append("\(stamp)  \(text)")
        if lines.count > limit {
            lines.removeFirst(lines.count - limit)
        }
        UserDefaults.standard.set(lines, forKey: key)
        UserDefaults.standard.synchronize()
        hook = onStep
        lock.unlock()

        if let hook {
            DispatchQueue.main.async { hook(text) }
        }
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
