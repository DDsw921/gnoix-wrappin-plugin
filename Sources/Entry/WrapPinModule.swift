//
//  WrapPinModule.swift
//  WrapPinLocation
//
//  GnoixModule 实现。宿主只认这个协议，插件内部所有实现细节都收在这一层之下。
//

import SwiftUI
import GnoixPluginKit

@MainActor
public final class WrapPinModule: GnoixModule {

    /// id 必须与 manifest.json 一致，且「一经发布不可更改」（宿主用它做持久化 key）。
    public static var descriptor: GnoixModuleDescriptor {
        GnoixModuleDescriptor(
            id: "wrappin.location",
            title: "模拟定位",
            iconSystemName: "mappin.and.ellipse",
            order: 240,
            version: "1.0.0"
        )
    }

    /// 定位模拟不依赖 JIT / 后台音频；网络与本地网络由系统弹窗自行授权。
    public static var capabilities: Set<GnoixCapability> { [.localNetwork] }

    private var viewModel: WrapPinViewModel?

    public init() {}

    public func makeRootView(context: GnoixModuleContext) -> AnyView {
        let vm = currentViewModel(context)
        return AnyView(
            RootView(vm: vm)
                .onAppear { vm.onAppear() }
                .onDisappear { vm.onDisappear() }
        )
    }

    public func makeSettingsView(context: GnoixModuleContext) -> AnyView? {
        AnyView(NavigationStack { SettingsScreen(vm: currentViewModel(context)) })
    }

    public func moduleDidActivate() {
        viewModel?.onAppear()
    }

    public func moduleDidDeactivate() {
        // 用户切走 Tab 时保持模拟（与 WrapPin 一致），只停掉界面级刷新。
    }

    public func moduleWillUnload() {
        viewModel?.unload()
    }

    private func currentViewModel(_ context: GnoixModuleContext) -> WrapPinViewModel {
        if let viewModel { return viewModel }
        let vm = WrapPinViewModel(context: context)
        viewModel = vm
        return vm
    }
}
