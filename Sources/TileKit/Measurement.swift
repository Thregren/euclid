import Foundation

/// 测量类型。
public enum MeasurementKind: String, Sendable, Codable, CaseIterable {
    /// 点坐标。
    case point
    /// 折线测距。
    case distance
    /// 多边形测面积。
    case area
    /// 圆（圆心 + 半径）。
    case circle
    /// 带文字的标注（落一个点 + 一段说明）。
    case annotation

    public var displayName: String {
        switch self {
        case .point: return "点坐标"
        case .distance: return "测距"
        case .area: return "测面积"
        case .circle: return "画圆"
        case .annotation: return "标注"
        }
    }

    public var symbolName: String {
        switch self {
        case .point: return "scope"
        case .distance: return "ruler"
        case .area: return "skew"
        case .circle: return "circle"
        case .annotation: return "mappin.and.ellipse"
        }
    }

    /// 「只有一个点、没有长度」的类别（导出的长度列对它们留空）。
    public var isPointLike: Bool {
        self == .point || self == .annotation
    }

    /// 是否使用填充色（多边形与圆）。
    public var hasFill: Bool {
        switch self {
        case .area, .circle: return true
        case .point, .distance, .annotation: return false
        }
    }
}

/// 单段测量结果。
public struct MeasurementSegment: Sendable, Hashable {
    public var index: Int
    public var length: Double
    public var bearing: Double
    /// 从起点累计的长度。
    public var cumulative: Double
    /// 与上一段的转角（度，左转为正）。
    public var turn: Double?

    public init(index: Int, length: Double, bearing: Double, cumulative: Double, turn: Double? = nil) {
        self.index = index
        self.length = length
        self.bearing = bearing
        self.cumulative = cumulative
        self.turn = turn
    }
}

/// 一次测量的完整结果。
public struct MeasurementResult: Sendable, Hashable {
    public var segments: [MeasurementSegment]
    /// 折线总长 / 多边形周长（米）。
    public var totalLength: Double
    /// 起点到终点直线距离（测距用）。
    public var straightDistance: Double?
    /// 闭合差：终点与起点之间的距离（多边形用）。
    public var closingError: Double?
    /// 测地面积（平方米，多边形用）。
    public var area: Double?
    /// 半径（米，圆用）。
    public var radius: Double?

    public init(
        segments: [MeasurementSegment],
        totalLength: Double,
        straightDistance: Double? = nil,
        closingError: Double? = nil,
        area: Double? = nil,
        radius: Double? = nil
    ) {
        self.segments = segments
        self.totalLength = totalLength
        self.straightDistance = straightDistance
        self.closingError = closingError
        self.area = area
        self.radius = radius
    }
}

/// 一条已完成的测量。
public struct GeoMeasurement: Identifiable, Sendable, Hashable, Codable {
    public var id: UUID
    public var kind: MeasurementKind
    public var points: [GeoCoordinate]
    public var colorIndex: Int
    public var createdAt: Date
    /// 描边/填充样式。
    public var style: MeasurementStyle
    /// 自定义名称（导出与界面显示都用它；空表示按类型自动编号）。
    public var name: String?
    /// 备注（标注工具写的就是这里；导出成属性与说明）。
    public var note: String?

    public init(
        id: UUID = UUID(),
        kind: MeasurementKind,
        points: [GeoCoordinate],
        colorIndex: Int = 0,
        createdAt: Date = Date(),
        style: MeasurementStyle = .standard,
        name: String? = nil,
        note: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.points = points
        self.colorIndex = colorIndex
        self.createdAt = createdAt
        self.style = style
        self.name = name
        self.note = note
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case kind
        case points
        case colorIndex
        case createdAt
        case style
        case name
        case note
    }

    /// 手工解码：旧存档没有 `style` / `name` / `note` 字段，缺省时按「无」处理。
    ///
    /// `kind` 也按字符串解：将来（或更早的版本）遇到不认识的类别时退化成点坐标，
    /// 而不是让整份存档解码失败。
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        let rawKind = try container.decodeIfPresent(String.self, forKey: .kind)
        kind = rawKind.flatMap(MeasurementKind.init(rawValue:)) ?? .point
        points = try container.decode([GeoCoordinate].self, forKey: .points)
        colorIndex = try container.decodeIfPresent(Int.self, forKey: .colorIndex) ?? 0
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        style = try container.decodeIfPresent(MeasurementStyle.self, forKey: .style) ?? .standard
        name = Self.cleaned(try container.decodeIfPresent(String.self, forKey: .name))
        note = Self.cleaned(try container.decodeIfPresent(String.self, forKey: .note))
    }

    /// 空串与「只打了空格」都当作没写，避免导出里出现一堆空行。
    private static func cleaned(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 圆心（仅圆有效）。
    public var circleCenter: GeoCoordinate? {
        kind == .circle ? points.first : nil
    }

    /// 显示与导出用的名字：有自定义名就优先用它，否则退回类型名。
    public var exportName: String {
        guard let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return kind.displayName
        }
        return trimmed
    }

    /// 半径端点（仅圆有效）。
    public var circleRimPoint: GeoCoordinate? {
        kind == .circle && points.count >= 2 ? points[1] : nil
    }

    /// 半径（米，仅圆有效）。
    public var circleRadius: Double? {
        guard let center = circleCenter, let rim = circleRimPoint else { return nil }
        return Geodesy.distance(from: center, to: rim)
    }

    public var result: MeasurementResult {
        MeasurementCalculator.evaluate(kind: kind, points: points)
    }

    /// 顶点的显示名。
    public func pointLabel(at index: Int) -> String {
        switch kind {
        case .point, .annotation:
            return "取点"
        case .distance:
            return "P\(index + 1)"
        case .area:
            let scalar = UnicodeScalar(UInt8(65 + index % 26))
            return String(Character(scalar))
        case .circle:
            return index == 0 ? "圆心" : "半径点"
        }
    }

    /// 覆盖全部顶点的世界范围（用于「定位到该测量」）。单点时给出一小块范围。
    public var worldRect: CGRect? {
        // 圆的范围要按圆周采样点算，否则「定位到该测量」会裁掉圆的一半。
        var outline = points
        if kind == .circle, let center = circleCenter, let radius = circleRadius, radius > 0 {
            outline = Geodesy.circleRing(center: center, radius: radius, samples: 72)
        }
        guard let first = outline.first else { return nil }
        var rect = CGRect(origin: WebMercator.normalized(first), size: .zero)
        for point in outline.dropFirst() {
            rect = rect.union(CGRect(origin: WebMercator.normalized(point), size: .zero))
        }
        let minimumSpan = 0.0004
        if rect.width < minimumSpan {
            rect = rect.insetBy(dx: -(minimumSpan - rect.width) / 2, dy: 0)
        }
        if rect.height < minimumSpan {
            rect = rect.insetBy(dx: 0, dy: -(minimumSpan - rect.height) / 2)
        }
        return rect
    }
}

/// 测量计算。
public enum MeasurementCalculator {
    /// 圆的显示与计算统一使用同一组采样点，保证「画出来的」和「算出来的」一致。
    public static var circleSamples: Int { Geodesy.circleSampleCount }

    /// 最近算过的结果。标注图层与检查器会在平移、缩放、重绘时**反复**取同一条测量的结果，
    /// 而一次求值要走几十次 Vincenty（圆更狠：360 点采样 + 周长 + 面积，上千次测地运算），
    /// 缓存命中就直接复用，拖动地图时不再每帧重算。
    private static let cache = MeasurementMetricsCache()

    /// 结果缓存的上限（自检用）。超出后按写入顺序淘汰最早的条目。
    public static let resultCacheLimit = 256
    /// 缓存命中次数（自检用）。
    public static var resultCacheHits: Int { cache.hits }
    /// 缓存当前条目数（自检用）。
    public static var resultCacheCount: Int { cache.count }
    /// 清空结果缓存。
    public static func resetResultCache() { cache.removeAll() }

    /// 圆的度量结果。
    public struct CircleMetrics: Sendable, Hashable {
        /// 半径（米）。
        public var radius: Double
        /// 周长（米）。
        public var circumference: Double
        /// 面积（平方米）。
        public var area: Double
        /// 圆周采样点（不含与首点重复的闭合点）。
        public var ring: [GeoCoordinate]
    }

    /// 由圆心与半径算出圆周采样点、周长与面积。
    ///
    /// 不传 `ring` 时走缓存：同一个圆（圆心与半径都一样）只有第一次真的算，
    /// 之后连采样点一起复用，因此标注图层与检查器取到的是同一组点。
    public static func circleMetrics(
        center: GeoCoordinate,
        radius: Double,
        ring: [GeoCoordinate]? = nil
    ) -> CircleMetrics {
        if let ring {
            return metrics(radius: radius, ring: ring)
        }
        return cache.circleMetrics(center: center, radius: radius) {
            metrics(radius: radius, ring: Geodesy.circleRing(center: center, radius: radius))
        }
    }

    private static func metrics(
        radius: Double,
        ring samples: [GeoCoordinate]
    ) -> CircleMetrics {
        return CircleMetrics(
            radius: radius,
            circumference: Geodesy.perimeter(of: samples),
            area: Geodesy.area(of: samples),
            ring: samples
        )
    }

    /// 求值（带缓存）。同一条测量在界面上会被反复取用，见 `cache` 的说明。
    public static func evaluate(kind: MeasurementKind, points: [GeoCoordinate]) -> MeasurementResult {
        cache.result(kind: kind, points: points) {
            evaluateUncached(kind: kind, points: points)
        }
    }

    /// 不走缓存求值：自检用它跟缓存路径逐字段对照，也供「确定只要算一次」的场合使用。
    public static func evaluateUncached(kind: MeasurementKind, points: [GeoCoordinate]) -> MeasurementResult {
        switch kind {
        case .point, .annotation:
            return MeasurementResult(segments: [], totalLength: 0)
        case .circle:
            return evaluateCircle(points: points)
        case .distance, .area:
            return evaluatePath(points, closesArea: kind == .area)
        }
    }

    private static func evaluatePath(_ points: [GeoCoordinate], closesArea: Bool) -> MeasurementResult {
        guard points.count >= 2 else { return MeasurementResult(segments: [], totalLength: 0) }
        var segments: [MeasurementSegment] = []
        segments.reserveCapacity(points.count)
        var cumulative = 0.0
        var previousBearing: Double?

        for index in 0..<(points.count - 1) {
            let inverse = Geodesy.inverse(from: points[index], to: points[index + 1])
            cumulative += inverse.distance
            var turn: Double?
            if let previous = previousBearing {
                var delta = inverse.initialBearing - previous
                if delta > 180 { delta -= 360 }
                if delta < -180 { delta += 360 }
                turn = delta
            }
            segments.append(MeasurementSegment(
                index: index,
                length: inverse.distance,
                bearing: inverse.initialBearing,
                cumulative: cumulative,
                turn: turn
            ))
            previousBearing = inverse.initialBearing
        }

        let first = points[0]
        let last = points[points.count - 1]
        guard closesArea else {
            let straight = points.count == 2 ? cumulative : Geodesy.distance(from: first, to: last)
            return MeasurementResult(segments: segments, totalLength: cumulative, straightDistance: straight)
        }
        guard points.count >= 3 else {
            return MeasurementResult(segments: segments, totalLength: cumulative)
        }
        let closing = Geodesy.inverse(from: last, to: first)
        cumulative += closing.distance
        segments.append(MeasurementSegment(
            index: segments.count,
            length: closing.distance,
            bearing: closing.initialBearing,
            cumulative: cumulative
        ))
        return MeasurementResult(
            segments: segments,
            totalLength: cumulative,
            closingError: closing.distance,
            area: Geodesy.area(of: points)
        )
    }

    /// 圆的周长、面积与半径。
    ///
    /// 周长与面积都按测地圆采样出的闭合环计算，与标注图层画出的图形完全一致；
    /// 采样足够密（默认 360 点）时与解析值 `2πr`、`πr²` 的偏差在 1e-5 量级。
    private static func evaluateCircle(points: [GeoCoordinate]) -> MeasurementResult {
        guard points.count >= 2 else {
            return MeasurementResult(segments: [], totalLength: 0, radius: nil)
        }
        let center = points[0]
        let rim = points[1]
        let inverse = Geodesy.inverse(from: center, to: rim)
        let radius = inverse.distance
        guard radius > 0 else {
            return MeasurementResult(segments: [], totalLength: 0, radius: 0)
        }
        let metrics = circleMetrics(center: center, radius: radius)
        // 半径段保留下来，导出时能说明「圆心 → 半径点」这一段的意义。
        let segments = [MeasurementSegment(
            index: 0,
            length: radius,
            bearing: inverse.initialBearing,
            cumulative: radius
        )]
        return MeasurementResult(
            segments: segments,
            totalLength: metrics.circumference,
            straightDistance: nil,
            closingError: nil,
            area: metrics.area,
            radius: radius
        )
    }

    /// 圆的圆周采样点（供标注绘制与导出使用）。
    public static func circleRing(of measurement: GeoMeasurement, samples: Int? = nil) -> [GeoCoordinate] {
        guard let center = measurement.circleCenter,
              let radius = measurement.circleRadius,
              radius > 0 else { return [] }
        return Geodesy.circleRing(center: center, radius: radius, samples: samples ?? circleSamples)
    }

    /// 多边形质心（经纬度平均的近似值，用于放置面积标注）。
    public static func centroid(of points: [GeoCoordinate]) -> GeoCoordinate? {
        guard !points.isEmpty else { return nil }
        let sum = points.reduce(into: (lon: 0.0, lat: 0.0)) { partial, coordinate in
            partial.lon += coordinate.longitude
            partial.lat += coordinate.latitude
        }
        return GeoCoordinate(
            longitude: sum.lon / Double(points.count),
            latitude: sum.lat / Double(points.count)
        )
    }
}

/// 测量结果的小型备忘录。
///
/// 键就是「算结果的输入」——类型 + 顶点序列（圆另按圆心与半径存一份度量），
/// 因此只有输入真的变了才会重算。条目按写入顺序淘汰，容量固定，
/// 不会随用户量了多久而无限增长；圆圈的采样点也一并缓存，省下每帧上千次测地运算。
///
/// `TileKit` 本身不绑定主线程，而标注图层与检查器可能从不同线程取用，所以这里加锁。
final class MeasurementMetricsCache: @unchecked Sendable {
    private struct ResultKey: Hashable {
        var kind: MeasurementKind
        var points: [GeoCoordinate]
    }

    private struct CircleKey: Hashable {
        var center: GeoCoordinate
        var radius: Double
    }

    private let lock = NSLock()
    private var results: [ResultKey: MeasurementResult] = [:]
    private var resultOrder = FIFOQueue<ResultKey>()
    private var pointCount = 0
    private var circles: [CircleKey: MeasurementCalculator.CircleMetrics] = [:]
    private var circleOrder = FIFOQueue<CircleKey>()
    private var hitCount = 0

    /// 限制长折线编辑时保留的历史顶点及线段数，避免仅按条数淘汰时内存放大。
    static let pointLimit = 128 * 1024
    private let circleLimit = 64

    var hits: Int { lock.withLock { hitCount } }
    var count: Int { lock.withLock { results.count + circles.count } }

    func removeAll() {
        lock.withLock {
            results.removeAll()
            resultOrder = FIFOQueue()
            pointCount = 0
            circles.removeAll()
            circleOrder = FIFOQueue()
            hitCount = 0
        }
    }

    func result(
        kind: MeasurementKind,
        points: [GeoCoordinate],
        compute: () -> MeasurementResult
    ) -> MeasurementResult {
        guard points.count <= Self.pointLimit else { return compute() }
        let key = ResultKey(kind: kind, points: points)
        if let cached = lookup({ results[key] }) { return cached }
        let value = compute()
        lock.withLock {
            guard results[key] == nil else { return }
            results[key] = value
            resultOrder.append(key)
            pointCount += key.points.count
            while resultOrder.count > MeasurementCalculator.resultCacheLimit || pointCount > Self.pointLimit {
                guard let oldest = resultOrder.popFirst() else { break }
                results.removeValue(forKey: oldest)
                pointCount -= oldest.points.count
            }
        }
        return value
    }

    func circleMetrics(
        center: GeoCoordinate,
        radius: Double,
        compute: () -> MeasurementCalculator.CircleMetrics
    ) -> MeasurementCalculator.CircleMetrics {
        let key = CircleKey(center: center, radius: radius)
        if let cached = lookup({ circles[key] }) { return cached }
        let value = compute()
        lock.withLock {
            guard circles[key] == nil else { return }
            circles[key] = value
            circleOrder.append(key)
            if circleOrder.count > circleLimit, let oldest = circleOrder.popFirst() {
                circles.removeValue(forKey: oldest)
            }
        }
        return value
    }

    /// 字典下标必须在锁内求值。耗时的测地计算放在锁外，算圆时还会递归访问圆缓存。
    private func lookup<T>(_ read: () -> T?) -> T? {
        lock.withLock {
            guard let value = read() else { return nil }
            hitCount += 1
            return value
        }
    }
}
