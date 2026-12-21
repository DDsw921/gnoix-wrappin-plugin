//
//  Models.swift
//  WrapPinLocation
//
//  纯值类型层：不依赖 UIKit/SwiftUI，便于单测与序列化。
//

import Foundation
import CoreLocation

// MARK: - 坐标

/// 一个地理坐标。`mode` 记录它是按哪种基准写入设备的：
/// 中国大陆地图（高德/腾讯）用 GCJ-02，海外与 GPX 用 WGS84。
public struct SimCoordinate: Codable, Equatable, Hashable {
    public var latitude: Double
    public var longitude: Double
    public var mode: CoordinateMode

    public init(latitude: Double, longitude: Double, mode: CoordinateMode = .wgs84) {
        self.latitude = latitude
        self.longitude = longitude
        self.mode = mode
    }

    /// 经纬度合法性：纬度 ±90、经度 ±180，且不是 (0,0) 这种空值。
    public var isValid: Bool {
        guard latitude.isFinite, longitude.isFinite else { return false }
        return abs(latitude) <= 90 && abs(longitude) <= 180
    }

    /// 送进设备前统一换算成 WGS84。
    public var deviceCoordinate: SimCoordinate {
        switch mode {
        case .wgs84:
            return self
        case .gcj02:
            let wgs = CoordinateConverter.gcj02ToWGS84(latitude: latitude, longitude: longitude)
            return SimCoordinate(latitude: wgs.latitude, longitude: wgs.longitude, mode: .wgs84)
        }
    }

    public var clCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    /// 支持直接粘贴 "35.6586, 139.7454"。
    public static func parse(_ raw: String, mode: CoordinateMode = .wgs84) -> SimCoordinate? {
        let cleaned = raw
            .replacingOccurrences(of: "，", with: ",")
            .replacingOccurrences(of: " ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = cleaned.split(separator: ",")
        guard parts.count == 2,
              let lat = Double(parts[0]),
              let lon = Double(parts[1]) else { return nil }
        let coordinate = SimCoordinate(latitude: lat, longitude: lon, mode: mode)
        return coordinate.isValid ? coordinate : nil
    }

    public func formatted(_ precision: Int = 6) -> String {
        String(format: "%.\(precision)f, %.\(precision)f", latitude, longitude)
    }
}

public enum CoordinateMode: String, Codable, CaseIterable, Identifiable {
    case wgs84
    case gcj02

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .wgs84: return "WGS84（海外 / GPX）"
        case .gcj02: return "GCJ-02（中国大陆地图）"
        }
    }
}

// MARK: - 地点

public struct Place: Codable, Equatable, Identifiable, Hashable {
    public var id: UUID
    public var name: String
    public var detail: String
    public var coordinate: SimCoordinate

    public init(id: UUID = UUID(), name: String, detail: String = "", coordinate: SimCoordinate) {
        self.id = id
        self.name = name
        self.detail = detail
        self.coordinate = coordinate
    }

    public var displayTitle: String {
        name.isEmpty ? coordinate.formatted(5) : name
    }
}

/// 收藏点：可重命名、可排序。
public struct Favourite: Codable, Equatable, Identifiable, Hashable {
    public var id: UUID
    public var name: String
    public var coordinate: SimCoordinate
    public var createdAt: Date

    public init(id: UUID = UUID(), name: String, coordinate: SimCoordinate, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.coordinate = coordinate
        self.createdAt = createdAt
    }
}

// MARK: - 路线

public struct RoutePoint: Codable, Equatable, Identifiable, Hashable {
    public var id: UUID
    public var place: Place

    public init(id: UUID = UUID(), place: Place) {
        self.id = id
        self.place = place
    }
}

public enum RouteKind: String, Codable, CaseIterable, Identifiable {
    /// 直线连接各点，适合 GPX / 长轨迹，无路网限制。
    case straightLine
    /// 步行路线（Apple 地图 MKDirections .walking）。
    case walking
    /// 驾车路线（.automobile），受路网与途经点上限限制。
    case driving

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .straightLine: return "直线"
        case .walking: return "步行"
        case .driving: return "驾车"
        }
    }
}

/// 速度档位：WrapPin 原文为「Set a constant speed from 5 to 240 km/h」。
public struct SpeedSetting: Codable, Equatable, Hashable {
    public enum Preset: String, Codable, CaseIterable, Identifiable {
        case relaxed, normal, brisk, custom

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .relaxed: return "悠闲"
            case .normal: return "正常"
            case .brisk: return "快速"
            case .custom: return "自定义"
            }
        }

        /// 步行档位的默认速度（km/h）。
        public var kmh: Double? {
            switch self {
            case .relaxed: return 4.0
            case .normal: return 5.0
            case .brisk: return 6.5
            case .custom: return nil
            }
        }
    }

    public var preset: Preset
    public var kmh: Double

    public init(preset: Preset = .normal, kmh: Double? = nil) {
        self.preset = preset
        self.kmh = kmh ?? preset.kmh ?? 5.0
    }

    public static let kmhRange: ClosedRange<Double> = 5...240

    public var clamped: SpeedSetting {
        SpeedSetting(preset: preset, kmh: min(max(kmh, Self.kmhRange.lowerBound), Self.kmhRange.upperBound))
    }

    /// 米/秒，供路线推进使用。
    public var metersPerSecond: Double { clamped.kmh / 3.6 }
}

// MARK: - 会话状态

public enum SessionState: Equatable {
    case idle
    case preparing(String)
    case fixed(SimCoordinate)
    case route(kind: RouteKind, progress: Double)
    case paused(SimCoordinate)
    case restoring
    case failed(String)

    public var isActive: Bool {
        switch self {
        case .fixed, .route, .paused: return true
        default: return false
        }
    }

    public var isBusy: Bool {
        switch self {
        case .preparing, .restoring: return true
        default: return false
        }
    }

    public var label: String {
        switch self {
        case .idle: return "未模拟"
        case .preparing(let step): return step
        case .fixed: return "定点模拟中"
        case .route(let kind, let progress): return "\(kind.title)中 \(Int(progress * 100))%"
        case .paused: return "已暂停"
        case .restoring: return "正在恢复真实位置"
        case .failed: return "出错"
        }
    }
}

// MARK: - 设备链路

/// 设备侧能力的最小抽象，便于替换实现（IDevice FFI / 旧版 lockdown / 调试桩）。
public enum DeviceLinkKind: String, CaseIterable, Identifiable {
    /// iOS 17+：Bonjour 找端口 → RPPairing 隧道 → RSD → com.apple.dt.simulatelocation
    case rsd
    /// iOS 17+：RPPairing 隧道 → RSD → DVT LocationSimulation
    case dvt
    /// iOS 16 及以下：lockdown + com.apple.dt.simulatelocation（需挂载开发者镜像）
    case lockdown
    /// 自建协议：宿主没编译 location_simulation_* 时，插件自己走
    /// lockdownd_start_service + 裸 socket + binary plist 实现同一套服务。
    case lockdownRaw

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .rsd: return "RSD（iOS 17+，mDNS 找端口）"
        case .dvt: return "DVT（iOS 17+）"
        case .lockdown: return "Lockdown（iOS 16-）"
        case .lockdownRaw: return "自建协议（lockdown 服务）"
        }
    }
}
