//
//  TunnelJump.swift
//  WrapPinLocation
//
//  v1.0.50：设置里的「隧道跳转」——连不上时自动拉起用户选的隧道 App。
//
//  背景：插件跑在宿主 Gnoix 进程里，拿不到宿主的「回环 VPN」开关状态（GnoixModuleContext
//  没有这个接口），也没法替用户把隧道连上。能做的只有两件事：
//    ① 探 10.7.0.1 通不通（TunnelController.probeLoopbackGateway）；
//    ② 不通时用 URL scheme 把隧道 App 拉到前台，让用户自己连，连完回来再探一次。
//  所以这个设置只决定「跳哪个 App」，不限制用户实际用哪个代理 —— 只要隧道已经连上，
//  插件就能走 10.7.0.1，与这里的选项无关（上游 WrapPin 的说明也是这个意思）。
//

import Foundation

/// 「隧道跳转」可选的应用（顺序与上游 WrapPin 1.0.29 设置页一致）。
public enum TunnelJumpApp: String, CaseIterable, Identifiable, Sendable {
    case localDevVPN
    case shadowrocket
    case surge
    case loon
    case stash
    case egern
    case quantumultX
    case singBox

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .localDevVPN: return "LocalDevVPN"
        case .shadowrocket: return "Shadowrocket"
        case .surge: return "Surge"
        case .loon: return "Loon"
        case .stash: return "Stash"
        case .egern: return "Egern"
        case .quantumultX: return "Quantumult X"
        case .singBox: return "sing-box"
        }
    }

    /// 拉起 App 用的 URL scheme。
    ///
    /// 这些 scheme 都是各家自己声明的；写错或没装时 `UIApplication.open` 会返回 false，
    /// 界面就显示「无法打开所选隧道应用」（上游那张图的效果）。
    public var jumpURL: URL? {
        switch self {
        case .localDevVPN: return URL(string: "localdevvpn://")
        case .shadowrocket: return URL(string: "shadowrocket://")
        case .surge: return URL(string: "surge://")
        case .loon: return URL(string: "loon://")
        case .stash: return URL(string: "stash://")
        case .egern: return URL(string: "egern://")
        case .quantumultX: return URL(string: "quantumult-x://")
        case .singBox: return URL(string: "sing-box://")
        }
    }

    /// 「安装 <App>」按钮的落地页：已知 App Store id 直接进商品页，否则进搜索页。
    public var installURL: URL? {
        if let id = appStoreID {
            return URL(string: "itms-apps://itunes.apple.com/app/id\(id)")
        }
        let query = title.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? title
        return URL(string: "itms-apps://search.itunes.apple.com/WebObjects/MZSearch.woa/wa/search?term=\(query)")
    }

    /// LocalDevVPN / Loon / Egern / sing-box 没有可靠 id，走搜索页兜底。
    private var appStoreID: String? {
        switch self {
        case .shadowrocket: return "932747118"
        case .surge: return "1442626289"
        case .stash: return "1596063349"
        case .quantumultX: return "1540378654"
        default: return nil
        }
    }

    /// 偏好键（设置页读写同一份）。
    public static let preferencesKey = "wrappin.tunnelJumpTarget"

    /// 读取：没有存过就用 LocalDevVPN（宿主 1.3.40 自带的那个）。
    public static func stored(_ raw: String) -> TunnelJumpApp {
        TunnelJumpApp(rawValue: raw) ?? .localDevVPN
    }
}
