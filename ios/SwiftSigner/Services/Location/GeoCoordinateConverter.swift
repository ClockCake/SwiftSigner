import CoreLocation
import Foundation

/// 坐标系
enum GeoCoordinateSystem: String, CaseIterable, Identifiable, Codable {
    /// GPS 原始坐标（系统定位、Google Earth 使用）
    case wgs84
    /// 国测局坐标（高德、腾讯、Apple 地图中国区使用）
    case gcj02
    /// 百度坐标
    case bd09

    var id: String { rawValue }

    var title: String {
        switch self {
        case .wgs84: return "WGS-84"
        case .gcj02: return "GCJ-02"
        case .bd09: return "BD-09"
        }
    }

    var subtitle: String {
        switch self {
        case .wgs84: return "GPS / 系统原始"
        case .gcj02: return "高德 / 腾讯 / Apple 中国区"
        case .bd09: return "百度地图"
        }
    }
}

/// WGS-84 / GCJ-02 / BD-09 坐标互转（公开的通用近似算法，精度约 1~2 米）
enum GeoCoordinateConverter {
    private static let a = 6378245.0
    private static let ee = 0.00669342162296594323
    private static let xPi = Double.pi * 3000.0 / 180.0

    /// 是否位于中国大陆范围外（境外无需纠偏）
    static func isOutOfChina(_ c: CLLocationCoordinate2D) -> Bool {
        c.longitude < 72.004 || c.longitude > 137.8347 || c.latitude < 0.8293 || c.latitude > 55.8271
    }

    static func convert(_ c: CLLocationCoordinate2D, from: GeoCoordinateSystem, to: GeoCoordinateSystem) -> CLLocationCoordinate2D {
        guard from != to else { return c }
        let wgs: CLLocationCoordinate2D
        switch from {
        case .wgs84: wgs = c
        case .gcj02: wgs = gcj02ToWgs84(c)
        case .bd09: wgs = gcj02ToWgs84(bd09ToGcj02(c))
        }
        switch to {
        case .wgs84: return wgs
        case .gcj02: return wgs84ToGcj02(wgs)
        case .bd09: return gcj02ToBd09(wgs84ToGcj02(wgs))
        }
    }

    static func wgs84ToGcj02(_ c: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        if isOutOfChina(c) { return c }
        let d = delta(c)
        return CLLocationCoordinate2D(latitude: c.latitude + d.lat, longitude: c.longitude + d.lon)
    }

    /// 迭代反算，精度优于 0.5 米
    static func gcj02ToWgs84(_ c: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        if isOutOfChina(c) { return c }
        var wgs = CLLocationCoordinate2D(latitude: c.latitude, longitude: c.longitude)
        for _ in 0..<6 {
            let g = wgs84ToGcj02(wgs)
            wgs.latitude -= (g.latitude - c.latitude)
            wgs.longitude -= (g.longitude - c.longitude)
        }
        return wgs
    }

    static func gcj02ToBd09(_ c: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        let x = c.longitude, y = c.latitude
        let z = sqrt(x * x + y * y) + 0.00002 * sin(y * xPi)
        let theta = atan2(y, x) + 0.000003 * cos(x * xPi)
        return CLLocationCoordinate2D(latitude: z * sin(theta) + 0.006, longitude: z * cos(theta) + 0.0065)
    }

    static func bd09ToGcj02(_ c: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        let x = c.longitude - 0.0065, y = c.latitude - 0.006
        let z = sqrt(x * x + y * y) - 0.00002 * sin(y * xPi)
        let theta = atan2(y, x) - 0.000003 * cos(x * xPi)
        return CLLocationCoordinate2D(latitude: z * sin(theta), longitude: z * cos(theta))
    }

    private static func delta(_ c: CLLocationCoordinate2D) -> (lat: Double, lon: Double) {
        var dLat = transformLat(c.longitude - 105.0, c.latitude - 35.0)
        var dLon = transformLon(c.longitude - 105.0, c.latitude - 35.0)
        let radLat = c.latitude / 180.0 * Double.pi
        var magic = sin(radLat)
        magic = 1 - ee * magic * magic
        let sqrtMagic = sqrt(magic)
        dLat = (dLat * 180.0) / ((a * (1 - ee)) / (magic * sqrtMagic) * Double.pi)
        dLon = (dLon * 180.0) / (a / sqrtMagic * cos(radLat) * Double.pi)
        return (dLat, dLon)
    }

    private static func transformLat(_ x: Double, _ y: Double) -> Double {
        var r = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
        r += (20.0 * sin(6.0 * x * Double.pi) + 20.0 * sin(2.0 * x * Double.pi)) * 2.0 / 3.0
        r += (20.0 * sin(y * Double.pi) + 40.0 * sin(y / 3.0 * Double.pi)) * 2.0 / 3.0
        r += (160.0 * sin(y / 12.0 * Double.pi) + 320 * sin(y * Double.pi / 30.0)) * 2.0 / 3.0
        return r
    }

    private static func transformLon(_ x: Double, _ y: Double) -> Double {
        var r = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
        r += (20.0 * sin(6.0 * x * Double.pi) + 20.0 * sin(2.0 * x * Double.pi)) * 2.0 / 3.0
        r += (20.0 * sin(x * Double.pi) + 40.0 * sin(x / 3.0 * Double.pi)) * 2.0 / 3.0
        r += (150.0 * sin(x / 12.0 * Double.pi) + 300.0 * sin(x / 30.0 * Double.pi)) * 2.0 / 3.0
        return r
    }
}

/// 解析用户粘贴的坐标文本，如 "39.9087, 116.3975"、"39.9087 116.3975"、"lat=39.9 lng=116.4"
enum CoordinateTextParser {
    static func parse(_ text: String) -> CLLocationCoordinate2D? {
        let pattern = #"-?\d{1,3}(?:\.\d+)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        let numbers = regex.matches(in: text, range: range).compactMap { m -> Double? in
            guard let r = Range(m.range, in: text) else { return nil }
            return Double(text[r])
        }
        guard numbers.count >= 2 else { return nil }
        var lat = numbers[0], lon = numbers[1]
        // 若第一个数超出纬度范围，按「经度,纬度」顺序处理（高德/百度拾取器常见格式）
        if abs(lat) > 90 && abs(lon) <= 90 {
            swap(&lat, &lon)
        }
        let c = CLLocationCoordinate2D(latitude: lat, longitude: lon)
        return CLLocationCoordinate2DIsValid(c) ? c : nil
    }
}
