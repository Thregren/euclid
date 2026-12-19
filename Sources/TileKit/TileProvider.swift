import CoreGraphics
import Foundation

/// 瓦片图片供应者：LRU 内存缓存 + 并发取图/解码 + 缺片负缓存。
///
/// 来源可以是本地目录，也可以是在线服务（见 `TileImageSource`）；
/// 对上层来说只有「拿到图 / 这片没有」两种结果。
public actor TileProvider {
    private let source: any TileImageSource
    private let limiter: AsyncLimiter

    private let cache: TileImageCache
    private struct Flight: Sendable {
        let id: UInt64
        let task: Task<CGImage?, Never>
        var consumers = 1
    }
    private var inFlight: [SlippyTile: Flight] = [:]
    private var nextFlightID: UInt64 = 0
    private var missingTiles: [SlippyTile: Date] = [:]
    private let retryDelay: TimeInterval
    private let missingDelay: TimeInterval

    public init(
        source: any TileImageSource,
        memoryLimitBytes: Int = TileResourcePolicy.defaultTileCacheBytes,
        maxConcurrentDecodes: Int = TileResourcePolicy.concurrentDecodes,
        retryDelay: TimeInterval = 1, missingDelay: TimeInterval = 30
    ) {
        self.source = source
        self.retryDelay = max(0, retryDelay)
        self.missingDelay = max(0, missingDelay)
        self.cache = TileImageCache(limit: memoryLimitBytes)
        self.limiter = AsyncLimiter(limit: maxConcurrentDecodes)
    }

    /// 来源能提供的层级范围，供相机夹取缩放用。
    public var availableZoomRange: ClosedRange<Int> { source.availableZoomRange }

    /// 当前内存缓存里的瓦片数（状态栏 / 自检用）。
    public var cachedTileCount: Int { cache.count }

    /// 当前内存缓存占用的字节数与瓦片数（内存压力与调试输出用）。
    public var cacheStats: (tiles: Int, bytes: Int) { (cache.count, cache.bytes) }
    package var requestStats: (flights: Int, consumers: Int) {
        (inFlight.count, inFlight.values.reduce(0) { $0 + $1.consumers })
    }

    /// 把缓存压到给定字节以内：从最久没用到的开始丢（内存压力下由界面调用）。
    ///
    /// 只丢缓存、不动在途请求与「缺片」负缓存，因此正在看的这一屏不会被清掉。
    public func trimCache(keepingBytes limit: Int) {
        cache.trim(to: limit)
    }

    public func setMemoryLimitBytes(_ limit: Int) {
        cache.setLimit(limit)
    }

    /// 取瓦片图片；不存在时返回 nil。
    public func image(for tile: SlippyTile, priority: TaskPriority = .userInitiated) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        if let image = cache.image(for: tile) { return image }
        if let until = missingTiles[tile] {
            if until > Date() { return nil }
            missingTiles[tile] = nil
        }

        let flight: Flight
        if var existing = inFlight[tile] {
            existing.consumers += 1
            inFlight[tile] = existing
            flight = existing
        } else {
            nextFlightID &+= 1
            let id = nextFlightID
            let source = self.source
            let limiter = self.limiter
            let task = Task.detached(priority: priority) { () -> CGImage? in
                guard await limiter.acquire(priority: priority) else {
                    return await self.finish(tile: tile, id: id, result: .retry, cancelled: true)
                }
                let result: TileLoadResult = Task.isCancelled ? .retry : await source.loadTile(tile)
                await limiter.release()
                return await self.finish(tile: tile, id: id, result: result, cancelled: Task.isCancelled)
            }
            flight = Flight(id: id, task: task)
            inFlight[tile] = flight
        }

        let image = await withTaskCancellationHandler {
            await flight.task.value
        } onCancel: {
            Task { await self.cancelConsumer(tile: tile, id: flight.id) }
        }
        return Task.isCancelled ? nil : image
    }

    /// 请求编号不会在 invalidate 时重置。过期请求不能清除新请求或写回旧图片。
    private func finish(tile: SlippyTile, id: UInt64, result: TileLoadResult, cancelled: Bool) -> CGImage? {
        guard inFlight[tile]?.id == id else { return nil }
        inFlight[tile] = nil
        guard !cancelled else { return nil }
        let delay: TimeInterval
        switch result {
        case .image(let image):
            cache.insert(image, for: tile)
            return image
        case .missing: delay = missingDelay
        case .retry: delay = retryDelay
        }
        if missingTiles.count >= 50_000 { missingTiles.removeAll(keepingCapacity: true) }
        missingTiles[tile] = Date().addingTimeInterval(delay)
        return nil
    }

    /// 每位调用方的取消处理器最多执行一次，最后一位离开时才中止共享读取。
    private func cancelConsumer(tile: SlippyTile, id: UInt64) {
        guard var flight = inFlight[tile], flight.id == id else { return }
        flight.consumers -= 1
        if flight.consumers == 0 {
            inFlight[tile] = nil
            flight.task.cancel()
        } else {
            inFlight[tile] = flight
        }
    }

    /// 预取一批瓦片（通常是当前视野外面一圈），填进内存缓存让接下来的平移更顺。
    ///
    /// 命中缓存或已确认缺片的直接跳过；失败不抛出，也不影响调用方。
    public func prefetch(_ tiles: [SlippyTile]) async {
        for tile in tiles {
            if Task.isCancelled { return }
            if cache.contains(tile) || (missingTiles[tile].map { $0 > Date() } ?? false) { continue }
            _ = await image(for: tile, priority: .utility)
        }
    }

    /// 清空缓存与负缓存（切换数据源、外部改动过磁盘文件时用）。
    public func invalidate() {
        for flight in inFlight.values { flight.task.cancel() }
        cache.trim(to: 0)
        missingTiles.removeAll()
        inFlight.removeAll()
    }

    public func retryDate(for tile: SlippyTile) -> Date? { missingTiles[tile] }
}
