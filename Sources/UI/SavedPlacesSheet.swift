//
//  SavedPlacesSheet.swift
//  WrapPinLocation
//
//  收藏地点 / 历史 / 收藏路线 / 最近搜索。
//

import SwiftUI

public struct SavedPlacesSheet: View {

    @ObservedObject var vm: WrapPinViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var tab: Tab = .favourites
    @State private var favourites: [Favourite] = []
    @State private var history: [HistoryEntry] = []
    @State private var routes: [SavedRoute] = []
    @State private var recents: [String] = []

    enum Tab: String, CaseIterable, Identifiable {
        case favourites = "收藏"
        case history = "历史"
        case routes = "路线"
        case recents = "搜索"
        var id: String { rawValue }
    }

    public init(vm: WrapPinViewModel) {
        self.vm = vm
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("分类", selection: $tab) {
                    ForEach(Tab.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .padding(12)

                List {
                    switch tab {
                    case .favourites: favouritesSection
                    case .history: historySection
                    case .routes: routesSection
                    case .recents: recentsSection
                    }
                }
                .listStyle(.plain)
            }
            .navigationTitle("已保存")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear(perform: reload)
        }
    }

    // MARK: 分区

    @ViewBuilder
    private var favouritesSection: some View {
        if favourites.isEmpty {
            Text("还没有收藏。选好位置后点「收藏」即可保存。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        ForEach(favourites) { item in
            Button {
                vm.startFavourite(item)
                dismiss()
            } label: {
                row(title: item.name, subtitle: item.coordinate.formatted(5))
            }
            .swipeActions {
                Button(role: .destructive) {
                    // v1.0.45：走 ViewModel，顺带把收藏变更推给其它界面
                    vm.removeFavourite(id: item.id)
                    reload()
                } label: { Label("删除", systemImage: "trash") }
            }
        }
    }

    @ViewBuilder
    private var historySection: some View {
        if history.isEmpty {
            Text("还没有模拟历史。").font(.footnote).foregroundStyle(.secondary)
        }
        ForEach(history) { entry in
            Button {
                let place = Place(name: entry.name, detail: entry.coordinate.formatted(5), coordinate: entry.coordinate)
                Task { await vm.session.startFixed(place) }
                dismiss()
            } label: {
                row(title: entry.name, subtitle: "\(entry.coordinate.formatted(4)) · \(entry.usedAt.formatted(date: .abbreviated, time: .shortened))")
            }
        }
        if !history.isEmpty {
            Button(role: .destructive) {
                vm.favourites.clearHistory()
                reload()
            } label: { Text("清空历史") }
        }
    }

    @ViewBuilder
    private var routesSection: some View {
        if routes.isEmpty {
            Text("在路线面板里点「收藏这条路线」。").font(.footnote).foregroundStyle(.secondary)
        }
        ForEach(routes) { route in
            Button {
                vm.loadSavedRoute(route)
                dismiss()
            } label: {
                row(title: route.name, subtitle: "\(route.kind.title) · \(route.points.count) 个点")
            }
            .swipeActions {
                Button(role: .destructive) {
                    vm.favourites.removeRoute(id: route.id)
                    reload()
                } label: { Label("删除", systemImage: "trash") }
            }
        }
    }

    @ViewBuilder
    private var recentsSection: some View {
        if recents.isEmpty {
            Text("还没有搜索记录。").font(.footnote).foregroundStyle(.secondary)
        }
        ForEach(recents, id: \.self) { text in
            Button {
                vm.searchText = text
                dismiss()
            } label: {
                row(title: text, subtitle: "")
            }
        }
        if !recents.isEmpty {
            Button(role: .destructive) {
                vm.favourites.clearRecents()
                reload()
            } label: { Text("清空最近搜索") }
        }
    }

    private func row(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.subheadline)
            if !subtitle.isEmpty {
                Text(subtitle).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func reload() {
        favourites = vm.favourites.favourites()
        history = vm.favourites.history()
        routes = vm.favourites.routes()
        recents = vm.favourites.recents()
    }
}
