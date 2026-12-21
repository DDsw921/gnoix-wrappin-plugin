//
//  CoordinateConverter.swift
//  WrapPinLocation
//
//  WGS84 ⇄ GCJ-02 互转（火星坐标）。WrapPin 的「Simulation coordinate mode」
//  就是这一层：设备只认 WGS84，而国内地图/搜索结果通常是 GCJ-02，
//  所以入库时按 mode 记录，出库时统一换算。
//

import Foundation

public enum CoordinateConverter {

    private static let a = 6_378_245.0
    private static let ee = 0.006_693_421_622_965_943

    public static func outOfChina(latitude: Double, longitude: Double) -> Bool {
        longitude < 72.004 || longitude > 137.8347 || latitude < 0.8293 || latitude > 55.8271
    }

    private static func transformLat(_ x: Double, _ y: Double) -> Double {
        var ret = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(y * .pi) + 40.0 * sin(y / 3.0 * .pi)) * 2.0 / 3.0
        ret += (160.0 * sin(y / 12.0 * .pi) + 320 * sin(y * .pi / 30.0)) * 2.0 / 3.0
        return ret
    }

    private static func transformLon(_ x: Double, _ y: Double) -> Double {
        var ret = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(x * .pi) + 40.0 * sin(x / 3.0 * .pi)) * 2.0 / 3.0
        ret += (150.0 * sin(x / 12.0 * .pi) + 300.0 * sin(x / 30.0 * .pi)) * 2.0 / 3.0
        return ret
    }

    private static func delta(latitude: Double, longitude: Double) -> (lat: Double, lon: Double) {
        var dLat = transformLat(longitude - 105.0, latitude - 35.0)
        var dLon = transformLon(longitude - 105.0, latitude - 35.0)
        let radLat = latitude / 180.0 * .pi
        var magic = sin(radLat)
        magic = 1 - ee * magic * magic
        let sqrtMagic = sqrt(magic)
        dLat = (dLat * 180.0) / ((a * (1 - ee)) / (magic * sqrtMagic) * .pi)
        dLon = (dLon * 180.0) / (a / sqrtMagic * cos(radLat) * .pi)
        return (dLat, dLon)
    }

    public static func wgs84ToGCJ02(latitude: Double, longitude: Double) -> (latitude: Double, longitude: Double) {
        guard !outOfChina(latitude: latitude, longitude: longitude) else { return (latitude, longitude) }
        let d = delta(latitude: latitude, longitude: longitude)
        return (latitude + d.lat, longitude + d.lon)
    }

    /// 逆变换用迭代逼近，误差 < 1m，足够定位模拟使用。
    public static func gcj02ToWGS84(latitude: Double, longitude: Double) -> (latitude: Double, longitude: Double) {
        guard !outOfChina(latitude: latitude, longitude: longitude) else { return (latitude, longitude) }
        var wgsLat = latitude
        var wgsLon = longitude
        for _ in 0..<8 {
            let gcj = wgs84ToGCJ02(latitude: wgsLat, longitude: wgsLon)
            let dLat = gcj.latitude - latitude
            let dLon = gcj.longitude - longitude
            if abs(dLat) < 1e-9, abs(dLon) < 1e-9 { break }
            wgsLat -= dLat
            wgsLon -= dLon
        }
        return (wgsLat, wgsLon)
    }
}

// MARK: - 几何计算

public enum GeoMath {

    private static let earthRadius = 6_371_008.8

    /// 球面距离（米）。
    public static func distance(from a: SimCoordinate, to b: SimCoordinate) -> Double {
        let lat1 = a.latitude * .pi / 180
        let lat2 = b.latitude * .pi / 180
        let dLat = (b.latitude - a.latitude) * .pi / 180
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * earthRadius * asin(min(1, sqrt(h)))
    }

    /// 初始方位角（度，0 = 正北，顺时针）。用于给设备一个合理的朝向。
    public static func bearing(from a: SimCoordinate, to b: SimCoordinate) -> Double {
        let lat1 = a.latitude * .pi / 180
        let lat2 = b.latitude * .pi / 180
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        var deg = atan2(y, x) * 180 / .pi
        if deg < 0 { deg += 360 }
        return deg
    }

    /// 沿 a→b 方向前进 meters 米后的坐标（等距圆柱近似，短距离足够精确）。
    public static func offset(from a: SimCoordinate, to b: SimCoordinate, meters: Double) -> SimCoordinate {
        let total = distance(from: a, to: b)
        guard total > 0.01 else { return a }
        let ratio = min(1, max(0, meters / total))
        return SimCoordinate(
            latitude: a.latitude + (b.latitude - a.latitude) * ratio,
            longitude: a.longitude + (b.longitude - a.longitude) * ratio,
            mode: a.mode
        )
    }
}
