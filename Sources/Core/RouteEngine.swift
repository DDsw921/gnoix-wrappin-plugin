//
//  RouteEngine.swift
//  WrapPinLocation
//
//  路线引擎：把「路线点 / GPX 段 / Apple 地图规划结果」统一成一条带累计里程的折线，
//  再按速度推进位置。设备侧每秒只关心「当前经纬度」，推进逻辑全在本地，
//  这样切后台、锁屏都不影响轨迹连续性（与 WrapPin 的 WalkingSimulationController 同构）。
//

import Foundation
import MapKit

// MARK: - 折线

public struct RoutePath: Equatable {
    public let coordinates: [SimCoordinate]
    /// cumulative[i] = 从起点到第 i 个点的累计米数
    public let cumulative: [Double]

    public init(coordinates: [SimCoordinate]) {
        var trimmed: [SimCoordinate] = []
        for coordinate in coordinates {
            guard coordinate.isValid else { continue }
            if let last = trimmed.last, GeoMath.distance(from: last, to: coordinate) < 0.5 { continue }
            trimmed.append(coordinate)
        }
        self.coordinates = trimmed
        var running: [Double] = []
        running.reserveCapacity(trimmed.count)
        var total = 0.0
        for index in trimmed.indices {
            if index > 0 { total += GeoMath.distance(from: trimmed[index - 1], to: trimmed[index]) }
            running.append(total)
        }
        self.cumulative = running
    }

    public var isEmpty: Bool { coordinates.count < 2 }

    public var totalDistance: Double { cumulative.last ?? 0 }

    /// 给定已行驶米数，返回插值后的坐标、朝向与所在段。
    public func position(at distance: Double) -> (coordinate: SimCoordinate, bearing: Double, index: Int)? {
        guard !isEmpty else { return nil }
        let clamped = min(max(0, distance), totalDistance)
        var segment = 0
        for index in 1..<cumulative.count where cumulative[index] >= clamped {
            segment = index - 1
            break
        }
        if clamped >= totalDistance {
            let last = coordinates[coordinates.count - 1]
            let previous = coordinates[coordinates.count - 2]
            return (last, GeoMath.bearing(from: previous, to: last), coordinates.count - 2)
        }
        let start = coordinates[segment]
        let end = coordinates[segment + 1]
        let segLength = cumulative[segment + 1] - cumulative[segment]
        let travelled = clamped - cumulative[segment]
        let coordinate = segLength > 0.01
            ? GeoMath.offset(from: start, to: end, meters: travelled)
            : start
        return (coordinate, GeoMath.bearing(from: start, to: end), segment)
    }

    public func remaining(from distance: Double) -> Double {
        max(0, totalDistance - min(max(0, distance), totalDistance))
    }

    public func eta(from distance: Double, metersPerSecond: Double) -> TimeInterval? {
        guard metersPerSecond > 0 else { return nil }
        return remaining(from: distance) / metersPerSecond
    }

    /// 预览用：抽稀到最多 `limit` 个点，避免把上万点丢给 MapKit。
    public func simplified(limit: Int = 600) -> [SimCoordinate] {
        guard coordinates.count > limit else { return coordinates }
        let step = Double(coordinates.count - 1) / Double(limit - 1)
        return (0..<limit).map { coordinates[min(coordinates.count - 1, Int(Double($0) * step))] }
    }
}

// MARK: - 构建

public enum RouteBuildError: LocalizedError {
    case notEnoughPoints
    case noRoute(kind: RouteKind)
    case waypointLimit(Int)

    public var errorDescription: String? {
        switch self {
        case .notEnoughPoints:
            return "路线至少需要两个不同的点"
        case .noRoute(let kind):
            return "没有找到可用的\(kind.title)路线"
        case .waypointLimit(let limit):
            return "路网规划最多支持 \(limit) 个途经点，更长的轨迹请改用直线"
        }
    }
}

public enum RouteBuilder {

    /// MKDirections 一次只能规划「起点→终点」，多途经点按相邻点分段再拼接。
    public static let maxRoadWaypoints = 10

    public static func straightLine(points: [SimCoordinate]) throws -> RoutePath {
        guard points.count >= 2 else { throw RouteBuildError.notEnoughPoints }
        return RoutePath(coordinates: points)
    }

    public static func roadRoute(points: [SimCoordinate],
                                 kind: RouteKind,
                                 transportType: MKDirectionsTransportType) async throws -> RoutePath {
        guard points.count >= 2 else { throw RouteBuildError.notEnoughPoints }
        guard points.count - 2 <= maxRoadWaypoints else {
            throw RouteBuildError.waypointLimit(maxRoadWaypoints)
        }

        var merged: [SimCoordinate] = []
        for index in 0..<(points.count - 1) {
            let leg = try await requestLeg(from: points[index], to: points[index + 1], transportType: transportType)
            if merged.isEmpty {
                merged.append(contentsOf: leg)
            } else {
                merged.append(contentsOf: leg.dropFirst())
            }
        }
        guard merged.count >= 2 else { throw RouteBuildError.noRoute(kind: kind) }
        return RoutePath(coordinates: merged)
    }

    /// 多候选路线：两点之间同时取若干条备选（对齐 WrapPin 的 `walkingRoutePlanner.routes`）。
    /// 多途经点按段拼接会指数膨胀，只有「起点→终点」两点时才开备选。
    public static func roadRoutes(points: [SimCoordinate],
                                  kind: RouteKind,
                                  transportType: MKDirectionsTransportType,
                                  limit: Int = 3) async throws -> [RoutePath] {
        guard points.count >= 2 else { throw RouteBuildError.notEnoughPoints }
        guard points.count - 2 <= maxRoadWaypoints else {
            throw RouteBuildError.waypointLimit(maxRoadWaypoints)
        }
        guard points.count == 2 else {
            return [try await roadRoute(points: points, kind: kind, transportType: transportType)]
        }
        let candidates = try await requestLegCandidates(from: points[0],
                                                        to: points[1],
                                                        transportType: transportType,
                                                        limit: limit)
        let paths = candidates.map { RoutePath(coordinates: $0) }.filter { !$0.isEmpty }
        guard !paths.isEmpty else { throw RouteBuildError.noRoute(kind: kind) }
        return paths
    }

    private static func requestLeg(from: SimCoordinate,
                                   to: SimCoordinate,
                                   transportType: MKDirectionsTransportType) async throws -> [SimCoordinate] {
        let candidates = try await requestLegCandidates(from: from,
                                                        to: to,
                                                        transportType: transportType,
                                                        limit: 1)
        guard let first = candidates.first else {
            throw RouteBuildError.noRoute(kind: transportType == .walking ? .walking : .driving)
        }
        return first
    }

    /// 单段规划：`requestsAlternateRoutes` 打开后 MapKit 会多给几条，按耗时从短到长排序。
    private static func requestLegCandidates(from: SimCoordinate,
                                             to: SimCoordinate,
                                             transportType: MKDirectionsTransportType,
                                             limit: Int) async throws -> [[SimCoordinate]] {
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: from.clCoordinate))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: to.clCoordinate))
        request.transportType = transportType
        request.requestsAlternateRoutes = limit > 1

        let response = try await MKDirections(request: request).calculate()
        let picked = response.routes
            .sorted { $0.expectedTravelTime < $1.expectedTravelTime }
            .prefix(max(1, limit))
            .map { polylineCoordinates($0.polyline) }
            .filter { $0.count >= 2 }
        guard !picked.isEmpty else {
            throw RouteBuildError.noRoute(kind: transportType == .walking ? .walking : .driving)
        }
        return picked
    }

    public static func polylineCoordinates(_ polyline: MKPolyline) -> [SimCoordinate] {
        let count = polyline.pointCount
        guard count > 0 else { return [] }
        var buffer = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: count)
        polyline.getCoordinates(&buffer, range: NSRange(location: 0, length: count))
        return buffer.map { coordinate in
            // MKPolyline 来自 MapKit，中国大陆为 GCJ-02，写入设备前需换算成 WGS84
            let mode: CoordinateMode = CoordinateConverter.outOfChina(
                latitude: coordinate.latitude, longitude: coordinate.longitude) ? .wgs84 : .gcj02
            return SimCoordinate(latitude: coordinate.latitude, longitude: coordinate.longitude, mode: mode)
        }
    }
}
