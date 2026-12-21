//
//  ConnectionBadge.swift
//  WrapPinLocation
//
//  一比一移植自 WrapPin 的 Features/Map/ConnectionBadge.swift：
//  呼吸光点 + 文字 + chevron 的玻璃胶囊，点开是连接状态面板。
//

import SwiftUI

struct ConnectionBadge: View {

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 会话状态
    let state: SessionState
    /// 是否已导入配对文件
    let isPaired: Bool

    var body: some View {
        HStack(spacing: 8) {
            ZStack {
                LivePulseRing(color: color, diameter: 10, isActive: isLive)
                Circle()
                    .fill(color)
                    .frame(width: 8, height: 8)
            }
            .frame(width: 12, height: 12)

            Text(label)
                .font(.caption.weight(.semibold))
                .contentTransition(.opacity)

            Image(systemName: "chevron.right")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 44)
        .liquidGlassControl(in: Capsule())
        .animation(
            reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.82),
            value: label
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("连接状态：\(label)")
    }

    private var isLive: Bool {
        switch state {
        case .preparing, .restoring: return true
        default: return state.isActive
        }
    }

    private var label: String {
        switch state {
        case .idle:
            return isPaired ? "已就绪" : "配对设备"
        case .preparing:
            return "连接中…"
        case .fixed, .route, .paused:
            return "模拟中"
        case .restoring:
            return "正在恢复…"
        case .failed:
            return "连接异常"
        }
    }

    private var color: Color {
        switch state {
        case .idle:
            return isPaired ? .green : .orange
        case .preparing, .restoring:
            return .blue
        case .fixed, .route, .paused:
            return .blue
        case .failed:
            return .red
        }
    }
}
