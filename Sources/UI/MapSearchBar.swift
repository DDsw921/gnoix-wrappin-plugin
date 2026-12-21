//
//  MapSearchBar.swift
//  WrapPinLocation
//
//  一比一移植自 WrapPin 的 Features/Map/MapSearchBar.swift。
//
//  要点（之前自己画的那版差在这里）：
//    · 「国内 / 海外」是搜索框**内部**右侧的小胶囊，不是旁边的独立按钮；
//    · 搜索框是圆角 26 的连续圆角矩形，不是胶囊；
//    · 聚焦时右侧才滑出竖分割线 +「完成」，键盘才收得掉；
//    · 图标随模式切换（放大镜 ↔ 地球）。
//

import SwiftUI

struct MapSearchBar: View {

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var symbolSize = 17

    @Binding var query: String
    @FocusState.Binding var isFocused: Bool
    let isSearching: Bool
    /// nil 表示这个构建没有海外搜索服务
    var isOverseasSearch: Bool?
    var onToggleOverseasSearch: () -> Void = {}
    let onSubmit: () -> Void
    let onClear: () -> Void

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 8) {
                    searchFieldRow
                    if isOverseasSearch != nil || isFocused {
                        Divider()
                        HStack {
                            searchScopeButton
                            Spacer(minLength: 0)
                            if isFocused { dismissKeyboardButton }
                        }
                    }
                }
            } else {
                HStack(spacing: 12) {
                    searchFieldRow
                    if isFocused {
                        Divider()
                            .frame(height: 22)
                            .transition(.opacity)
                        dismissKeyboardButton
                            .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 8 : 4)
        .frame(minHeight: 52)
        .liquidGlassSurface(
            in: RoundedRectangle(
                cornerRadius: dynamicTypeSize.isAccessibilitySize ? 24 : 26,
                style: .continuous
            )
        )
        .animation(
            reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.82),
            value: isFocused
        )
        .animation(
            reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82),
            value: query.isEmpty
        )
        .animation(
            reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82),
            value: isOverseasSearch
        )
    }

    private var searchFieldRow: some View {
        HStack(spacing: 10) {
            Image(systemName: isOverseasSearch == true ? "globe.asia.australia.fill" : "magnifyingglass")
                .font(.system(size: min(symbolSize, 24), weight: .medium))
                .foregroundStyle(isOverseasSearch == true ? AnyShapeStyle(.blue) : AnyShapeStyle(.secondary))
                .accessibilityHidden(true)

            TextField(
                isOverseasSearch == true ? "搜索海外地点或坐标" : "搜索地点或输入坐标",
                text: $query
            )
            .font(.body)
            .focused($isFocused)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.search)
            .onSubmit {
                isFocused = false
                onSubmit()
            }

            if isSearching {
                ProgressView()
                    .controlSize(.small)
                    .transition(.opacity)
            } else if !query.isEmpty {
                Button(action: onClear) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: min(symbolSize, 24)))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                }
                .wrapPinGlassButtonStyle()
                .accessibilityLabel("清空搜索")
                .transition(reduceMotion ? .opacity : .scale(scale: 0.7).combined(with: .opacity))
            }

            if !dynamicTypeSize.isAccessibilitySize {
                searchScopeButton
            }
        }
        .frame(minHeight: 44)
    }

    @ViewBuilder
    private var searchScopeButton: some View {
        if let isOverseasSearch {
            Button(action: onToggleOverseasSearch) {
                Text(isOverseasSearch ? "海外" : "国内")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isOverseasSearch ? .white : .primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        isOverseasSearch ? AnyShapeStyle(.blue.gradient) : AnyShapeStyle(.quaternary),
                        in: Capsule()
                    )
                    .frame(minHeight: 44)
            }
            .wrapPinGlassButtonStyle()
            .accessibilityLabel("海外搜索")
        }
    }

    private var dismissKeyboardButton: some View {
        Button("完成") {
            isFocused = false
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.blue)
        .wrapPinGlassButtonStyle()
        .frame(minWidth: 44, minHeight: 44)
        .accessibilityLabel("收起键盘")
    }
}
