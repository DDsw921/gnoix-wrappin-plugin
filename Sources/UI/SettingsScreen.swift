//
//  SettingsScreen.swift
//  WrapPinLocation
//
//  插件设置页（宿主「模块设置」入口）。
//

import SwiftUI
import UIKit

public struct SettingsScreen: View {

    @ObservedObject var vm: WrapPinViewModel

    @State private var geoapifyKey: String = ""
    @State private var hostName: String = ""
    @State private var linkKind: DeviceLinkKind = .rsd
    @State private var mapStyle: String = "standard"
    @State private var diagnostics: String = ""
    @State private var showingClearConfirm = false

    public init(vm: WrapPinViewModel) {
        self.vm = vm
    }

    public var body: some View {
        Form {
            Section("坐标基准") {
                Picker("模式", selection: Binding(
                    get: { vm.coordinateMode },
                    set: { vm.applyCoordinateMode($0) }
                )) {
                    ForEach(CoordinateMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                Text("国内地图取到的点一般是 GCJ-02（默认），写入设备前自动换算成 WGS84；GPX 与海外坐标选 WGS84 原样。位置整体偏移时先切这一项。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Section("搜索") {
                TextField("Geoapify API Key（可留空）", text: $geoapifyKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Picker("默认范围", selection: $vm.scope) {
                    ForEach(SearchScope.allCases) { scope in
                        Text(scope.title).tag(scope)
                    }
                }
                Text("留空时用 Apple 地图地理编码，无需 Key；填了 Geoapify 支持国内/海外切换，海外搜索在国内可能需要代理。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Section("设备链路") {
                Picker("协议", selection: $linkKind) {
                    // v1.0.41：只留 iOS 17+ 的两条 —— lockdown / 自建协议要 10.7.0.1 的
                    // 回环通道，那条方案已经整体移除，而且失败时会在 FFI 里 abort 宿主。
                    ForEach([DeviceLinkKind.rsd, .dvt]) { kind in
                        Text(kind.title).tag(kind)
                    }
                }
                TextField("配对时显示的设备名", text: $hostName)
                    .textInputAutocapitalization(.never)
                Text("插件与设备同机。设备广播的 RSD 端口按顺序试：宿主回环 VPN \(TunnelController.loopbackGateway) → 本机回环 127.0.0.1 → 设备局域网地址。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Section("隧道跳转") {
                // v1.0.50：连不上时自动拉起哪个隧道 App（对齐上游 WrapPin 设置页）
                Picker("应用", selection: $vm.tunnelJumpApp) {
                    ForEach(TunnelJumpApp.allCases) { app in
                        Text(app.title).tag(app)
                    }
                }
                Text("此设置用于选择自动跳转的应用，不限制可使用的代理软件。其他代理或 VPN 软件只要已正确配置兼容的设备隧道，也可手动开启后直接使用。\n使用 Wi-Fi 时，若无法连接已配对的 iPhone，插件会打开 \(vm.tunnelJumpApp.title)；使用蜂窝网络时，会先走 \(vm.tunnelJumpApp.title) 建立隧道并返回的流程。若没有自动返回，请检查隧道后手动回到 Gnoix。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Section("地图与后台") {
                Picker("地图样式", selection: $mapStyle) {
                    Text("标准").tag("standard")
                    Text("卫星").tag("satellite")
                    Text("混合").tag("hybrid")
                }
                Toggle("后台保活（需宿主已声明定位权限）", isOn: $vm.keepAliveEnabled)
                Text("开启后用持续定位把进程留在后台，蓝点指示器可能常亮；插件不保存也不上传任何真实坐标。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Section("连接检查") {
                Button {
                    Task {
                        await vm.runConnectionCheck()
                        diagnostics = vm.diagnostics
                    }
                } label: {
                    Label("运行检查", systemImage: "waveform.path.ecg")
                }
                if !diagnostics.isEmpty {
                    Text(diagnostics)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                    Button {
                        UIPasteboard.general.string = diagnostics
                    } label: {
                        Label("复制诊断", systemImage: "doc.on.doc")
                    }
                }
            }

            Section("数据") {
                LabeledContent("收藏", value: "\(vm.favourites.favourites().count) 个")
                LabeledContent("历史", value: "\(vm.favourites.history().count) 条")
                LabeledContent("收藏路线", value: "\(vm.favourites.routes().count) 条")
                Button(role: .destructive) {
                    showingClearConfirm = true
                } label: {
                    Label("清空全部本地数据", systemImage: "trash")
                }
            }

            Section {
                Text("本插件移植自 WrapPin 1.0.29 的端内模拟定位能力，只复用系统公开服务（RPPairing / DVT），不含 WrapPin 的任何代码与资源。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("模拟定位设置")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: load)
        .onChange(of: vm.coordinateMode) { _ in vm.persistPreferences() }
        .onChange(of: vm.scope) { _ in vm.persistPreferences() }
        .onChange(of: vm.keepAliveEnabled) { _ in vm.persistPreferences() }
        .onChange(of: geoapifyKey) { vm.setString($0, for: "wrappin.geoapify.key") }
        .onChange(of: hostName) { vm.setString($0, for: "wrappin.host.name") }
        .onChange(of: linkKind) { vm.setString($0.rawValue, for: "wrappin.link.kind") }
        .onChange(of: mapStyle) { vm.setString($0, for: "wrappin.mapStyle") }
        .onChange(of: vm.tunnelJumpApp) { vm.setString($0.rawValue, for: TunnelJumpApp.preferencesKey) }
        .confirmationDialog("清空收藏、历史、路线与最近搜索？", isPresented: $showingClearConfirm, titleVisibility: .visible) {
            Button("清空", role: .destructive) {
                vm.clearSavedData()
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func load() {
        geoapifyKey = vm.string(for: "wrappin.geoapify.key")
        hostName = vm.string(for: "wrappin.host.name")
        let stored = DeviceLinkKind(rawValue: vm.string(for: "wrappin.link.kind"))
        linkKind = (stored == .dvt) ? .dvt : .rsd
        mapStyle = vm.string(for: "wrappin.mapStyle").isEmpty ? "standard" : vm.string(for: "wrappin.mapStyle")
        vm.tunnelJumpApp = TunnelJumpApp.stored(vm.string(for: TunnelJumpApp.preferencesKey))
    }
}
