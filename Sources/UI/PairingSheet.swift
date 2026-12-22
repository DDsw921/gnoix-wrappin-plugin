//
//  PairingSheet.swift
//  WrapPinLocation
//
//  配对记录管理。
//
//  v1 走「电脑生成、端内导入」：与 WrapPin 在 iOS 18–26 的做法一致
//  （用 idevice_pair 选 Remote pairing / RPPairing，把文件传到手机再导入）。
//  端内配对（pairable_host_prepare + Bonjour 广播）留到 v1.1，
//  原因见 README「为什么 v1 不做端内配对」。
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

public struct PairingSheet: View {

    @ObservedObject var vm: WrapPinViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var importing = false
    @State private var message: String?
    @State private var isError = false
    @State private var showingDeleteConfirm = false

    public init(vm: WrapPinViewModel) {
        self.vm = vm
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("当前记录") {
                    if let record = vm.pairingRecord {
                        LabeledContent("设备", value: record.summary)
                        if let udid = record.deviceUDID, !udid.isEmpty {
                            LabeledContent("UDID", value: String(udid.prefix(16)) + "…")
                        }
                        if let id = record.recordIdentifier, !id.isEmpty, record.deviceUDID == nil {
                            LabeledContent("记录标识", value: String(id.prefix(16)) + "…")
                        }
                        if let serial = record.serialNumber, !serial.isEmpty {
                            LabeledContent("序列号", value: serial)
                        }
                        if let model = record.model, !model.isEmpty {
                            LabeledContent("机型", value: model)
                        }
                        LabeledContent("导入时间", value: record.importedAt.formatted(date: .abbreviated, time: .shortened))
                        LabeledContent("大小", value: "\(record.data.count) 字节")
                    } else {
                        Text("尚未导入配对记录").foregroundStyle(.secondary)
                    }
                }

                Section {
                    Button {
                        importing = true
                    } label: {
                        Label("从文件导入 .mobiledevicepairing / .rppairing", systemImage: "doc.badge.plus")
                    }
                    Button {
                        importFromClipboard()
                    } label: {
                        Label("从剪贴板导入 RPPairing", systemImage: "doc.on.clipboard")
                    }
                    if let record = vm.pairingRecord {
                        ShareLink(item: record.data, preview: SharePreview("RPPairing")) {
                            Label("导出当前记录", systemImage: "square.and.arrow.up")
                        }
                    }
                    if vm.pairingRecord != nil {
                        Button(role: .destructive) {
                            showingDeleteConfirm = true
                        } label: {
                            Label("删除配对记录", systemImage: "trash")
                        }
                    }
                } header: {
                    Text("导入 / 导出")
                } footer: {
                    Text("配对记录只保存在本机钥匙串，插件不会上传。导入前会校验 plist 结构，并由 private_key 推导 public_key 比对，确认是一对自洽的 Ed25519 密钥。")
                }

                Section("怎么拿到 RPPairing") {
                    VStack(alignment: .leading, spacing: 8) {
                        step(1, "在电脑上安装 idevice_pair（jkcoxson/idevice 提供）")
                        step(2, "手机用数据线连电脑，选择本机设备")
                        step(3, "配对类型选 Remote pairing（RPPairing），不要选 Lockdown")
                        step(4, "生成后把文件传到手机，回到这里导入")
                    }
                    .padding(.vertical, 4)
                    Text("SideStore 的 .mobiledevicepairing 不能代替 RPPairing。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                if let message {
                    Section {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(isError ? .red : .green)
                    }
                }

                Section("连接前提") {
                    Text("插件与设备在同一台机器上。连设备广播的 RSD 端口时，优先走宿主回环 VPN（10.7.0.1），没开时退回本机回环 127.0.0.1 —— 这台 iPhone 上只有回环 VPN 那条能真正建起隧道。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("配对")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .fileImporter(isPresented: $importing,
                          allowedContentTypes: [.data, .propertyList, .xml],
                          allowsMultipleSelection: false) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    importFile(url)
                case .failure(let error):
                    report(error.localizedDescription, isError: true)
                }
            }
            .confirmationDialog("删除配对记录？", isPresented: $showingDeleteConfirm, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    vm.pairing.remove()
                    vm.pairingRecord = nil
                    report("配对记录已删除", isError: false)
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    // MARK: 导入

    private func importFile(_ url: URL) {
        let needsScope = url.startAccessingSecurityScopedResource()
        defer { if needsScope { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            let record = try vm.pairing.importRecord(from: data)
            vm.pairingRecord = record
            report("已导入：\(record.summary)", isError: false)
        } catch {
            report(error.localizedDescription, isError: true)
        }
    }

    private func importFromClipboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            report("剪贴板里没有文本内容", isError: true)
            return
        }
        guard let data = text.data(using: .utf8) else {
            report("剪贴板内容无法解码", isError: true)
            return
        }
        do {
            let record = try vm.pairing.importRecord(from: data)
            vm.pairingRecord = record
            report("已导入：\(record.summary)", isError: false)
        } catch {
            report(error.localizedDescription, isError: true)
        }
    }

    private func report(_ text: String, isError: Bool) {
        message = text
        self.isError = isError
    }

    private func step(_ index: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(index)")
                .font(.caption.bold())
                .frame(width: 20, height: 20)
                .background(Color.accentColor.opacity(0.15), in: Circle())
            Text(text).font(.footnote)
        }
    }
}
