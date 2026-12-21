//
//  PluginEntry.swift
//  WrapPinLocation (Gnoix plugin)
//
//  插件入口：宿主 ModulePluginLoader 通过 NSClassFromString("WrapPinLocationPlugin")
//  找到本类，校验其实现 GnoixPluginEntryPoint 后调用 register()。
//
//  契约要点（来自 Gnoix/PluginHost/ModulePluginLoader.swift）：
//  1. manifest.apiVersion 必须等于宿主 apiVersion（当前 = 1）；
//  2. dlopen 成功后按 entryClass 取 @objc 类，非 NSObject / 未实现协议一律拒绝；
//  3. register() 返回后，宿主校验 ModuleRegistry 里存在 id == manifest.id 的模块，
//     否则判定为「入口类执行了但模块未出现在注册表」并卸载。
//
//  因此这里的 id 必须与 manifest.json 的 id 完全一致：wrappin.location
//

import Foundation
import SwiftUI
import GnoixPluginKit

@objc(WrapPinLocationPlugin)
public final class WrapPinLocationPlugin: NSObject, GnoixPluginEntryPoint {

    /// 宿主在主线程调用；重复加载是幂等的，这里再兜一层防御。
    public static func register() {
        let id = WrapPinModule.descriptor.id
        guard !ModuleRegistry.shared.contains(id: id) else { return }

        ModuleRegistry.shared.register(
            RegisteredModule(
                descriptor: WrapPinModule.descriptor,
                capabilities: WrapPinModule.capabilities,
                makeModule: { WrapPinModule() }
            )
        )
    }
}
