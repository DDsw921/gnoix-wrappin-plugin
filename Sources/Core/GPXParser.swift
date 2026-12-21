//
//  GPXParser.swift
//  WrapPinLocation
//
//  GPX 轨迹解析。WrapPin 的限制（字符串取证）：
//  - 「Use a GPX file smaller than 5 MB with at most 10,000 points.」
//  - 「GPX coordinates use WGS84 by default.」
//  - 「Choose a GPX file containing a track segment or route with at least two points.」
//  这里照抄同样的边界，避免一次性把几百万个点塞进内存。
//

import Foundation

public struct GPXTrackSegment: Identifiable, Equatable {
    public let id = UUID()
    public var name: String
    public var points: [SimCoordinate]
}

public enum GPXError: LocalizedError, Equatable {
    case tooLarge
    case tooManyPoints
    case notGPX
    case noUsableSegment

    public var errorDescription: String? {
        switch self {
        case .tooLarge: return "GPX 文件需小于 5 MB"
        case .tooManyPoints: return "GPX 轨迹点超过 10000 个"
        case .notGPX: return "这不是有效的 GPX 文件"
        case .noUsableSegment: return "GPX 里没有可用的轨迹段（至少需要 2 个点）"
        }
    }
}

public final class GPXParser: NSObject {

    public static let maxFileSize = 5 * 1024 * 1024
    public static let maxPoints = 10_000

    private var segments: [GPXTrackSegment] = []
    private var currentPoints: [SimCoordinate] = []
    private var currentName: String = ""
    private var insideSegment = false
    private var totalPoints = 0
    private var sawGPXElement = false
    private var sawNameElement = false

    private override init() { super.init() }

    /// 从文件 URL 解析；文件大小超限直接抛错，不做读入。
    public static func parse(fileURL: URL) throws -> [GPXTrackSegment] {
        let values = try fileURL.resourceValues(forKeys: [.fileSizeKey])
        if let size = values.fileSize, size > maxFileSize { throw GPXError.tooLarge }
        let data = try Data(contentsOf: fileURL)
        if data.count > maxFileSize { throw GPXError.tooLarge }
        return try parse(data: data)
    }

    public static func parse(data: Data) throws -> [GPXTrackSegment] {
        guard data.count <= maxFileSize else { throw GPXError.tooLarge }
        let parser = GPXParser()
        let xml = XMLParser(data: data)
        xml.delegate = parser
        let ok = xml.parse()
        if !ok, !parser.sawGPXElement { throw GPXError.notGPX }
        parser.flushSegment()
        guard parser.segments.contains(where: { $0.points.count >= 2 }) else {
            throw GPXError.noUsableSegment
        }
        return parser.segments
    }

    private func flushSegment() {
        defer { currentPoints = [] }
        guard currentPoints.count >= 2 else { return }
        let name = currentName.isEmpty ? "轨迹段 \(segments.count + 1)" : currentName
        segments.append(GPXTrackSegment(name: name, points: currentPoints))
        currentName = ""
    }
}

extension GPXParser: XMLParserDelegate {

    public func parser(_ parser: XMLParser,
                       didStartElement elementName: String,
                       namespaceURI: String?,
                       qualifiedName qName: String?,
                       attributes attributeDict: [String: String]) {
        switch elementName {
        case "gpx":
            sawGPXElement = true
        case "trkseg", "rte":
            if insideSegment { flushSegment() }
            insideSegment = true
        case "trkpt", "rtept", "wpt":
            guard let latText = attributeDict["lat"],
                  let lonText = attributeDict["lon"],
                  let lat = Double(latText),
                  let lon = Double(lonText) else { return }
            let point = SimCoordinate(latitude: lat, longitude: lon, mode: .wgs84)
            guard point.isValid else { return }
            totalPoints += 1
            if totalPoints > Self.maxPoints {
                parser.abortParsing()
                return
            }
            currentPoints.append(point)
        case "name":
            sawNameElement = true
        default:
            break
        }
    }

    public func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard sawNameElement, currentName.isEmpty else { return }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { currentName = String(trimmed.prefix(48)) }
    }

    public func parser(_ parser: XMLParser,
                       didEndElement elementName: String,
                       namespaceURI: String?,
                       qualifiedName qName: String?) {
        switch elementName {
        case "name":
            sawNameElement = false
        case "trkseg", "rte":
            flushSegment()
            insideSegment = false
        default:
            break
        }
    }

    public func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        // 解析中断（含超点上限）时保留已收集到的段，交给上层判断。
        flushSegment()
    }
}
