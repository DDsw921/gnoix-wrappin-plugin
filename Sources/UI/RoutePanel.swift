//
//  RoutePanel.swift
//  WrapPinLocation
//
//  路线编排面板：按顺序串起起点 / 途经点 / 终点，选择「直线 / 步行 / 驾车」，
//  设定速度，预览后再开始。对应 WrapPin 的 Route points + Route options + Speed。
//

import SwiftUI
import MapKit

public struct RoutePanel: View {

    @ObservedObject var vm: WrapPinViewModel
    @Environment(\.dismiss) private var dismiss

    public init(vm: WrapPinViewModel) {
        self.vm = vm
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("路线点") {
                    if vm.routePoints.isEmpty {
                        Text("先在地图上选点，再点「加入路线」。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(Array(vm.routePoints.enumerated()), id: \.element.id) { index, point in
                        HStack {
                            Text("\(index + 1)")
                                .font(.caption.bold())
                                .frame(width: 22, height: 22)
                                .background(Color.orange.opacity(0.2), in: Circle())
                            VStack(alignment: .leading, spacing: 2) {
                                Text(point.place.displayTitle).font(.subheadline)
                                Text(point.place.coordinate.formatted(5))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                vm.removeRoutePoint(point.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .onMove(perform: vm.moveRoutePoint)

                    HStack {
                        Button {
                            vm.addSelectionToRoute()
                        } label: {
                            Label("加入当前选点", systemImage: "plus.circle")
                        }
                        .disabled(vm.selectedPlace == nil)
                        Spacer()
                        Button(role: .destructive) {
                            vm.clearRoute()
                        } label: {
                            Text("清空")
                        }
                        .disabled(vm.routePoints.isEmpty)
                    }
                }

                Section("规划方式") {
                    Picker("方式", selection: $vm.routeKind) {
                        ForEach(RouteKind.allCases) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)

                    if vm.routeKind != .straightLine {
                        Text("路网规划按相邻点分段请求 Apple 地图，最多 \(RouteBuilder.maxRoadWaypoints) 个途经点；更长的轨迹请用直线或 GPX。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("速度") {
                    Picker("档位", selection: $vm.speedPreset) {
                        ForEach(SpeedSetting.Preset.allCases) { preset in
                            Text(preset.title).tag(preset)
                        }
                    }
                    .pickerStyle(.segmented)

                    if vm.speedPreset == .custom {
                        HStack {
                            Slider(value: $vm.customSpeed, in: SpeedSetting.kmhRange, step: 1)
                            Text("\(Int(vm.customSpeed)) km/h")
                                .font(.caption.monospacedDigit())
                                .frame(width: 72, alignment: .trailing)
                        }
                    } else {
                        Text("当前速度 \(String(format: "%.1f", vm.speedSetting.kmh)) km/h")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let path = vm.previewPath {
                    Section("预览") {
                        LabeledContent("全程", value: String(format: "%.2f km", path.totalDistance / 1000))
                        LabeledContent("预计用时", value: estimatedTime(path))
                        Button {
                            vm.saveCurrentRoute()
                        } label: {
                            Label("收藏这条路线", systemImage: "star")
                        }
                    }
                }

                if let error = vm.routeError {
                    Section {
                        Text(error).foregroundStyle(.red).font(.footnote)
                    }
                }
            }
            .navigationTitle("路线")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button {
                        Task { await vm.buildRoutePreview() }
                    } label: {
                        Label("预览", systemImage: "eye")
                    }
                    .disabled(vm.routePoints.count < 2 || vm.isBuildingRoute)

                    Spacer()

                    Button {
                        Task {
                            await vm.startRoute()
                            if vm.session.state.isActive { dismiss() }
                        }
                    } label: {
                        Label(vm.isBuildingRoute ? "准备中…" : "开始", systemImage: "play.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(vm.routePoints.count < 2 || vm.isBuildingRoute || vm.session.state.isBusy)
                }
            }
        }
    }

    private func estimatedTime(_ path: RoutePath) -> String {
        guard let eta = path.eta(from: 0, metersPerSecond: vm.speedSetting.metersPerSecond) else { return "—" }
        let minutes = Int(eta / 60)
        if minutes >= 60 {
            return "\(minutes / 60) 小时 \(minutes % 60) 分"
        }
        return "\(max(1, minutes)) 分钟"
    }
}
