//
//  FavouritesStore.swift
//  WrapPinLocation
//
//  收藏点 / 历史 / 最近搜索 / 收藏路线 的本地持久化。
//  全部落在宿主分配的模块目录（GnoixStorageProviding.dataDirectory），
//  随插件卸载一起清理，不上传任何内容。
//

import Foundation
import GnoixPluginKit

public struct HistoryEntry: Codable, Identifiable, Equatable {
    public var id: UUID
    public var name: String
    public var coordinate: SimCoordinate
    public var usedAt: Date

    public init(id: UUID = UUID(), name: String, coordinate: SimCoordinate, usedAt: Date = Date()) {
        self.id = id
        self.name = name
        self.coordinate = coordinate
        self.usedAt = usedAt
    }
}

public struct SavedRoute: Codable, Identifiable, Equatable {
    public var id: UUID
    public var name: String
    public var points: [SimCoordinate]
    public var kind: RouteKind
    public var createdAt: Date

    public init(id: UUID = UUID(), name: String, points: [SimCoordinate], kind: RouteKind, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.points = points
        self.kind = kind
        self.createdAt = createdAt
    }
}

public final class FavouritesStore {

    private let directory: URL
    private let logger: GnoixLogging
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(storage: GnoixStorageProviding, logger: GnoixLogging) {
        self.directory = storage.dataDirectory
        self.logger = logger
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    // MARK: 文件

    private enum File: String {
        case favourites = "favourites.json"
        case history = "history.json"
        case recents = "recents.json"
        case routes = "routes.json"
    }

    private func read<T: Decodable>(_ file: File, as type: T.Type) -> [T] {
        let url = directory.appendingPathComponent(file.rawValue)
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? decoder.decode([T].self, from: data)) ?? []
    }

    private func write<T: Encodable>(_ values: [T], to file: File) {
        let url = directory.appendingPathComponent(file.rawValue)
        do {
            let data = try encoder.encode(values)
            try data.write(to: url, options: .atomic)
        } catch {
            logger.log("[WrapPin] 写入 \(file.rawValue) 失败：\(error.localizedDescription)", level: .error, tag: "storage")
        }
    }

    // MARK: 收藏

    public func favourites() -> [Favourite] { read(.favourites, as: Favourite.self) }

    @discardableResult
    public func addFavourite(name: String, coordinate: SimCoordinate) -> Favourite {
        var list = favourites()
        let item = Favourite(name: name.isEmpty ? coordinate.formatted(4) : name, coordinate: coordinate)
        list.insert(item, at: 0)
        write(Array(list.prefix(200)), to: .favourites)
        return item
    }

    public func removeFavourite(id: UUID) {
        write(favourites().filter { $0.id != id }, to: .favourites)
    }

    public func renameFavourite(id: UUID, name: String) {
        var list = favourites()
        guard let index = list.firstIndex(where: { $0.id == id }) else { return }
        list[index].name = name
        write(list, to: .favourites)
    }

    public func moveFavourite(from source: IndexSet, to destination: Int) {
        var list = favourites()
        list.move(fromOffsets: source, toOffset: destination)
        write(list, to: .favourites)
    }

    public func clearFavourites() {
        write([Favourite](), to: .favourites)
    }

    // MARK: 历史

    public func history() -> [HistoryEntry] { read(.history, as: HistoryEntry.self) }

    public func recordHistory(name: String, coordinate: SimCoordinate) {
        var list = history()
        // 相同坐标 5m 内视为同一条，避免刷屏
        if let index = list.firstIndex(where: { GeoMath.distance(from: $0.coordinate, to: coordinate) < 5 }) {
            list.remove(at: index)
        }
        list.insert(HistoryEntry(name: name, coordinate: coordinate), at: 0)
        write(Array(list.prefix(100)), to: .history)
    }

    public func clearHistory() { write([HistoryEntry](), to: .history) }

    // MARK: 最近搜索

    public func recents() -> [String] { read(.recents, as: String.self) }

    public func recordSearch(_ query: String) {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count > 1 else { return }
        var list = recents().filter { $0 != text }
        list.insert(text, at: 0)
        write(Array(list.prefix(12)), to: .recents)
    }

    public func clearRecents() { write([String](), to: .recents) }

    // MARK: 收藏路线

    public func routes() -> [SavedRoute] { read(.routes, as: SavedRoute.self) }

    @discardableResult
    public func saveRoute(name: String, points: [SimCoordinate], kind: RouteKind) -> SavedRoute {
        var list = routes()
        let route = SavedRoute(name: name.isEmpty ? "路线 \(list.count + 1)" : name, points: points, kind: kind)
        list.insert(route, at: 0)
        write(Array(list.prefix(50)), to: .routes)
        return route
    }

    public func removeRoute(id: UUID) {
        write(routes().filter { $0.id != id }, to: .routes)
    }

    public func clearRoutes() { write([SavedRoute](), to: .routes) }
}
