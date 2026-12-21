//
//  GeocodingService.swift
//  WrapPinLocation
//
//  地点搜索 / 反查地址。
//
//  WrapPin 用的是 Geoapify（Info.plist 里带 WrapPinGeoapifyAPIKey），并区分
//  「国内 / 海外」两套搜索（Overseas search 在国内需要代理）。
//  这里做成两级：配了 Geoapify Key 就走 Geoapify（支持国内/海外切换），
//  否则退回 Apple CLGeocoder（无需 Key，但中文小地点覆盖一般）。
//

import Foundation
import CoreLocation
import GnoixPluginKit

public enum SearchScope: String, CaseIterable, Identifiable {
    case domestic
    case overseas

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .domestic: return "国内"
        case .overseas: return "海外"
        }
    }
}

public enum SearchError: LocalizedError {
    case emptyQuery
    case noResult
    case network(String)

    public var errorDescription: String? {
        switch self {
        case .emptyQuery: return "请输入地点名称或坐标"
        case .noResult: return "没有找到匹配的地点，也可以直接粘贴坐标"
        case .network(let detail): return "搜索服务不可用：\(detail)"
        }
    }
}

public final class GeocodingService {

    private let preferences: GnoixPreferencesProviding
    private let logger: GnoixLogging
    private let session: URLSession

    public init(preferences: GnoixPreferencesProviding, logger: GnoixLogging) {
        self.preferences = preferences
        self.logger = logger
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        self.session = URLSession(configuration: config)
    }

    private var apiKey: String? {
        let key = preferences.string(forKey: "wrappin.geoapify.key")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (key?.isEmpty == false) ? key : nil
    }

    // MARK: 搜索

    public func search(query: String, scope: SearchScope, mode: CoordinateMode) async throws -> [Place] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw SearchError.emptyQuery }

        // 直接粘贴坐标优先，省一次网络请求
        if let coordinate = SimCoordinate.parse(text, mode: mode) {
            return [Place(name: "粘贴的坐标", detail: coordinate.formatted(5), coordinate: coordinate)]
        }

        if let key = apiKey {
            do {
                return try await geoapifySearch(text: text, scope: scope, mode: mode, key: key)
            } catch {
                logger.log("[WrapPin] Geoapify 搜索失败，回退 Apple：\(error.localizedDescription)", level: .warn, tag: "search")
            }
        }
        return try await appleSearch(text: text, mode: mode)
    }

    private func geoapifySearch(text: String, scope: SearchScope, mode: CoordinateMode, key: String) async throws -> [Place] {
        var components = URLComponents(string: "https://api.geoapify.com/v1/geocode/search")!
        var items = [
            URLQueryItem(name: "text", value: text),
            URLQueryItem(name: "limit", value: "8"),
            URLQueryItem(name: "lang", value: "zh"),
            URLQueryItem(name: "apiKey", value: key)
        ]
        if scope == .domestic {
            items.append(URLQueryItem(name: "filter", value: "countrycode:cn"))
            items.append(URLQueryItem(name: "bias", value: "countrycode:cn"))
        }
        components.queryItems = items

        let (data, response) = try await session.data(from: components.url!)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw SearchError.network("HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        let payload = try JSONDecoder().decode(GeoapifyResponse.self, from: data)
        let places = payload.features.compactMap { feature -> Place? in
            guard let lat = feature.properties.lat, let lon = feature.properties.lon else { return nil }
            // Geoapify 返回 WGS84；国内展示按当前模式换算
            let coordinate: SimCoordinate
            if mode == .gcj02 {
                let gcj = CoordinateConverter.wgs84ToGCJ02(latitude: lat, longitude: lon)
                coordinate = SimCoordinate(latitude: gcj.latitude, longitude: gcj.longitude, mode: .gcj02)
            } else {
                coordinate = SimCoordinate(latitude: lat, longitude: lon, mode: .wgs84)
            }
            return Place(name: feature.properties.name ?? feature.properties.address_line1 ?? text,
                         detail: feature.properties.formatted ?? "",
                         coordinate: coordinate)
        }
        guard !places.isEmpty else { throw SearchError.noResult }
        return places
    }

    private func appleSearch(text: String, _ mode: CoordinateMode) async throws -> [Place] {
        let geocoder = CLGeocoder()
        do {
            let marks = try await geocoder.geocodeAddressString(text)
            guard !marks.isEmpty else { throw SearchError.noResult }
            return marks.prefix(8).map { mark in
                let lat = mark.location?.coordinate.latitude ?? 0
                let lon = mark.location?.coordinate.longitude ?? 0
                // 中国大陆 CLGeocoder / MapKit 返回 GCJ-02；海外才是 WGS84。
                let coordinateMode: CoordinateMode = CoordinateConverter.outOfChina(latitude: lat, longitude: lon)
                    ? .wgs84 : .gcj02
                let coordinate = SimCoordinate(latitude: lat, longitude: lon, mode: coordinateMode)
                let name = mark.name ?? text
                let detail = [mark.locality, mark.administrativeArea, mark.country]
                    .compactMap { $0 }
                    .joined(separator: " · ")
                return Place(name: name, detail: detail, coordinate: coordinate)
            }
        } catch {
            throw SearchError.network(error.localizedDescription)
        }
    }

    // MARK: 反查

    public func reverse(_ coordinate: SimCoordinate) async -> Place {
        let geocoder = CLGeocoder()
        let wgs = coordinate.deviceCoordinate
        let location = CLLocation(latitude: wgs.latitude, longitude: wgs.longitude)
        if let mark = try? await geocoder.reverseGeocodeLocation(location).first {
            let name = mark.name ?? coordinate.formatted(4)
            let detail = [mark.locality, mark.subLocality, mark.thoroughfare]
                .compactMap { $0 }
                .joined(separator: " · ")
            return Place(name: name, detail: detail.isEmpty ? coordinate.formatted(5) : detail, coordinate: coordinate)
        }
        return Place(name: coordinate.formatted(4), detail: "未找到详细地址", coordinate: coordinate)
    }
}

// MARK: - Geoapify DTO

private struct GeoapifyResponse: Decodable {
    struct Feature: Decodable {
        struct Properties: Decodable {
            let name: String?
            let formatted: String?
            let address_line1: String?
            let lat: Double?
            let lon: Double?
        }
        let properties: Properties
    }
    let features: [Feature]
}
