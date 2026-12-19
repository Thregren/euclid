import CoreGraphics
import Foundation
import TileKit
import TileRendering

private final class BoundedFetchProtocol: URLProtocol, @unchecked Sendable {
    private static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a1ioAAAAASUVORK5CYII=")!
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        var headers = ["Content-Type": "image/png"]
        var body = Self.png
        var status = 200
        switch url.path {
        case "/declared": headers["Content-Length"] = "1048576"
        case "/chunked": body.append(Data(repeating: 0, count: 4096))
        case "/html": headers["Content-Type"] = "text/html"; body = Data("<html>login</html>".utf8)
        case "/camouflage": body = Data("<html>login</html>".utf8)
        case "/missing": status = 404
        default: headers["Content-Length"] = String(body.count)
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private actor LoadingCounter {
    var count = 0
    func increment() { count += 1 }
}

private struct WaitingTileSource: TileImageSource {
    let counter: LoadingCounter
    let availableZoomRange = 0...20
    func data(for tile: SlippyTile) async -> Data? { nil }
    func loadTile(_ tile: SlippyTile) async -> TileLoadResult {
        await counter.increment()
        try? await Task.sleep(for: .seconds(5))
        return .missing
    }
}

private struct CountingTileSource: TileImageSource {
    let counter: LoadingCounter
    let png: Data
    let availableZoomRange = 0...20
    func data(for tile: SlippyTile) async -> Data? {
        await counter.increment()
        return png
    }
}

private actor SizedTileSource: TileImageSource {
    nonisolated let availableZoomRange = 0...12
    private let small: CGImage
    private let large: CGImage
    private(set) var reads: [SlippyTile: Int] = [:]

    init(small: CGImage, large: CGImage) {
        self.small = small
        self.large = large
    }

    func data(for tile: SlippyTile) async -> Data? { nil }
    func loadTile(_ tile: SlippyTile) async -> TileLoadResult {
        reads[tile, default: 0] += 1
        return .image(tile.x == 7 ? large : small)
    }
}

@MainActor
private func checkTileEviction() async throws {
    guard let small = makeCheckPNG().flatMap(ImageDecoder.decode),
          let large = makeCheckPNG(size: 64).flatMap(ImageDecoder.decode) else { throw TileReadError.invalidImage }
    let source = SizedTileSource(small: small, large: large)
    let bytes = small.bytesPerRow * small.height
    let provider = TileProvider(source: source, memoryLimitBytes: 3 * bytes)
    let tiles = (0...7).map { SlippyTile(zoom: 3, x: $0, y: 1) }
    for tile in tiles.prefix(3) { _ = await provider.image(for: tile) }
    _ = await provider.image(for: tiles[0])
    expect(await provider.image(for: tiles[7])?.width == large.width, "单张超预算的瓦片可正常显示")
    expect(await provider.cacheStats == (3, 3 * bytes), "超预算图片不逐出其他瓦片")
    await provider.trimCache(keepingBytes: bytes * 2)
    _ = await provider.image(for: tiles[2])
    _ = await provider.image(for: tiles[0])
    _ = await provider.image(for: tiles[1])
    let reads = await source.reads
    expect(reads[tiles[0]] == 1 && reads[tiles[2]] == 1 && reads[tiles[1]] == 2,
           "裁剪只淘汰最久未访问的图片，命中会更新使用顺序")
    for i in 0..<128 { _ = await provider.image(for: tiles[(i * 3) % 7]) }
    let stats = await provider.cacheStats
    expect((1...3).contains(stats.tiles) && stats.bytes == stats.tiles * bytes, "连续淘汰后缓存预算与图片数一致")
    await provider.setMemoryLimitBytes(0)
    _ = await provider.image(for: tiles[4])
    expect(await provider.cacheStats == (0, 0), "零预算不会留下图片或使用顺序")
    await provider.setMemoryLimitBytes(bytes)
    _ = await provider.image(for: tiles[5])
    _ = await provider.image(for: tiles[6])
    expect(await provider.cacheStats == (1, bytes), "恢复单片额度时保留最新一片")
}

private actor RetryTileSource: TileImageSource {
    nonisolated let availableZoomRange = 2...2
    let image: CGImage
    private(set) var attempts = 0
    private(set) var unsupported = 0

    init(_ image: CGImage) { self.image = image }
    func data(for tile: SlippyTile) async -> Data? { nil }
    func loadTile(_ tile: SlippyTile) async -> TileLoadResult {
        guard availableZoomRange.contains(tile.zoom) else {
            unsupported += 1
            return .missing
        }
        if tile.x == 1 && tile.y == 1 {
            attempts += 1
            if attempts == 1 { return .retry }
        }
        return .image(image)
    }
}

@MainActor
private func checkRetryAfterResume(_ png: Data) async throws {
    guard let image = ImageDecoder.decode(png) else { throw TileReadError.invalidImage }
    let source = RetryTileSource(image)
    let stack = TileLayerStack()
    defer { stack.clear() }
    stack.configure(source: source, name: "retry", tileSize: 256, zoomRange: source.availableZoomRange,
                    followsDisplayScale: false, maximumDataZoom: 2)
    stack.defersBackgroundWork = true
    let camera = MapCamera(center: CGPoint(x: 0.375, y: 0.375), zoomLevel: 2,
                           viewportSize: CGSize(width: 64, height: 64), tilePixelSize: 256)
    var frame: TileLayerFrame?
    stack.needsSync = { [weak stack] in
        frame = stack?.sync(camera: camera, viewportSize: camera.viewportSize, displayScale: 1, showGrid: false)
    }
    stack.needsSync?()
    for _ in 0..<100 where frame?.missing != 1 { try await Task.sleep(for: .milliseconds(5)) }
    expect(frame?.missing == 1, "临时失败在重试前记录为缺片")
    stack.cancelRequests()
    stack.needsSync?()
    for _ in 0..<300 where frame?.loaded != 1 { try await Task.sleep(for: .milliseconds(10)) }
    let attempts = await source.attempts
    expect(frame?.loaded == 1 && frame?.missing == 0 && attempts == 2, "暂停后自动唤醒重试，不依赖手势触发")
    expect(await source.unsupported == 0, "最低数据层级不请求不存在的祖先")
}

@MainActor
func runLoadingSafetyChecks() async throws {
    section("有界网络、隐藏图层与提取失败保护")
    try await checkTileEviction()
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [BoundedFetchProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let fetcher = URLSessionTileFetcher(session: session, maximumBytes: 1024)
    let valid = try await fetcher.fetch(TileRequest(url: URL(string: "https://bounded.test/valid")!))
    expect(ImageDecoder.fileExtension(for: valid.data) == "png", "有界请求保留正常 PNG")
    let exact = URLSessionTileFetcher(session: session, maximumBytes: valid.data.count)
    expect(try await exact.fetch(TileRequest(url: URL(string: "https://bounded.test/valid")!)).data == valid.data,
           "响应恰好等于字节上限时仍接受")
    for (path, expected) in [("declared", TileFetchError.tooLarge), ("chunked", .tooLarge),
                             ("html", .invalidContent), ("camouflage", .invalidContent), ("missing", .httpStatus(404))] {
        do {
            _ = try await fetcher.fetch(TileRequest(url: URL(string: "https://bounded.test/\(path)")!))
            expect(false, "拒绝异常网络响应 \(path)")
        } catch let error as TileFetchError { expect(error == expected, "响应 \(path) 保留准确错误") }
    }

    guard let png = makeCheckPNG() else { throw TileReadError.invalidImage }
    try await checkRetryAfterResume(png)
    let waiting = LoadingCounter()
    let remote = TileProvider(source: WaitingTileSource(counter: waiting))
    let tasks = (0..<TileResourcePolicy.concurrentDecodes).map { index in
        Task { await remote.image(for: SlippyTile(zoom: 8, x: index, y: 0)) }
    }
    for _ in 0..<200 {
        if await waiting.count == tasks.count { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    expect(await waiting.count == tasks.count, "慢速来源已占满自身请求并发")
    let fast = TileProvider(source: CountingTileSource(counter: LoadingCounter(), png: png))
    let started = ContinuousClock.now
    expect(await fast.image(for: SlippyTile(zoom: 8, x: 0, y: 0)) != nil, "本地来源仍能解码")
    expect(started.duration(to: .now) < .seconds(1), "网络等待不占用全局解码容量")
    for task in tasks { task.cancel() }
    for task in tasks { _ = await task.value }

    let hiddenCounter = LoadingCounter()
    let stack = TileLayerStack()
    stack.configure(source: CountingTileSource(counter: hiddenCounter, png: png), name: "visibility",
                    tileSize: 256, zoomRange: 0...12, followsDisplayScale: false, maximumDataZoom: 12)
    let camera = MapCamera(center: CGPoint(x: 0.5, y: 0.5), zoomLevel: 4,
                           viewportSize: CGSize(width: 600, height: 400), tilePixelSize: 256)
    stack.setVisible(false)
    for _ in 0..<4 {
        expect(stack.sync(camera: camera, viewportSize: camera.viewportSize, displayScale: 1, showGrid: false) == nil,
               "隐藏层不布局或调度取图")
    }
    try await Task.sleep(for: .milliseconds(50))
    expect(await hiddenCounter.count == 0, "隐藏层产生零读取请求")
    stack.setVisible(true)
    _ = stack.sync(camera: camera, viewportSize: camera.viewportSize, displayScale: 1, showGrid: false)
    for _ in 0..<100 {
        if await hiddenCounter.count > 0 { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    expect(await hiddenCounter.count > 0, "显示图层后恢复加载")
    var loadedFrame: TileLayerFrame?
    for _ in 0..<200 {
        loadedFrame = stack.sync(camera: camera, viewportSize: camera.viewportSize, displayScale: 1, showGrid: false)
        if let frame = loadedFrame, frame.loaded == frame.needed { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    expect(loadedFrame?.loaded == loadedFrame?.needed && (loadedFrame?.loaded ?? 0) > 0, "放大前首屏已铺满原始瓦片")
    let firstLayers = stack.hostLayer.sublayers ?? []
    let same = stack.sync(camera: camera, viewportSize: camera.viewportSize, displayScale: 2,
                          showGrid: true, loadsTiles: false)
    expect(same?.loaded == loadedFrame?.loaded && firstLayers == stack.hostLayer.sublayers,
           "固定视野补图复用已有图层")
    expect(!stack.gridLayer.isHidden && stack.gridLayer.path != nil &&
           firstLayers.filter { $0 !== stack.gridLayer }.allSatisfy { $0.contentsScale == 2 },
           "复用布局时仍响应网格开关与显示比例变化")
    let sample = firstLayers.first { $0.contents != nil }
    let oldX = sample?.frame.minX ?? .nan
    let moved = camera.translated(byLayerDelta: CGPoint(x: 3, y: 0))
    _ = stack.sync(camera: moved, viewportSize: moved.viewportSize, displayScale: 2,
                   showGrid: false, loadsTiles: false)
    expect(stack.gridLayer.isHidden && stack.gridLayer.path == nil && sample?.frame.minX == oldX + 3,
           "同一瓦片范围内平移更新几何，关闭网格释放路径")
    for zoom in [5, 6] {
        let frame = stack.sync(camera: camera.settingZoomLevel(Double(zoom)), viewportSize: camera.viewportSize,
                               displayScale: 1, showGrid: false, loadsTiles: false)
        expect((frame?.fallback ?? 0) > 0 && frame?.fallback == frame?.needed,
               "连续放大到 z\(zoom) 时，无需取图即可铺满祖先贴图")
    }
    expect(stack.hostLayer.sublayers?.contains { $0.contents != nil && $0.contentsRect.width == 0.25 } == true,
           "连续放大两级仍按原始祖先瓦片裁剪")
    var outsideCamera = camera
    outsideCamera.center = CGPoint(x: 2, y: 2)
    expect(stack.sync(camera: outsideCamera, viewportSize: camera.viewportSize, displayScale: 1,
                      showGrid: false) == nil && stack.hostLayer.sublayers == [stack.gridLayer],
           "视野移出世界时清空旧图层及布局")
    let returned = stack.sync(camera: camera, viewportSize: camera.viewportSize, displayScale: 1,
                              showGrid: true, loadsTiles: false)
    expect(returned?.needed == loadedFrame?.needed && (stack.hostLayer.sublayers?.count ?? 0) > 1,
           "返回原视野后重新创建图层")
    var invalid = camera
    invalid.pixelsPerWorldUnit = .nan
    expect(stack.sync(camera: invalid, viewportSize: camera.viewportSize, displayScale: 1,
                      showGrid: false) == nil && stack.gridLayer.isHidden,
           "非有限缩放比例不会触发整数转换崩溃或保留残影")
    _ = stack.sync(camera: camera, viewportSize: camera.viewportSize, displayScale: 1, showGrid: false)
    stack.setVisible(false)
    expect((stack.hostLayer.sublayers?.count ?? 0) <= 1, "隐藏层释放瓦片 CALayer 图片引用")
    stack.clear()

    // 同一地点用不同基准取图时，瓦片与网格应与直接使用源坐标的参考相机重合。
    let beijing = GeoCoordinate(longitude: 116.404, latitude: 39.915)
    let map = MapCamera(center: WebMercator.normalized(beijing), zoomLevel: 17,
                        viewportSize: camera.viewportSize, tilePixelSize: 256)
    stack.configure(source: CountingTileSource(counter: hiddenCounter, png: png), name: "datum",
                    tileSize: 256, zoomRange: 0...18, followsDisplayScale: false, maximumDataZoom: 18)
    stack.setVisible(true)
    for datum in [Datum.gcj02, .bd09] {
        stack.datum = datum
        let frame = stack.sync(camera: map, viewportSize: map.viewportSize, displayScale: 1,
                               showGrid: true, loadsTiles: false)
        let offset = datum.offsetMeters(at: beijing)
        expect(offset.x > 0 && offset.y > 0, "北京底图偏移按东、北为正")
        expectClose(Double(frame?.datumOffsetMeters.y ?? .nan), offset.y, accuracy: 1e-5, "底图偏移北向读数")
        var reference = map
        reference.center = WebMercator.normalized(datum.fromWGS84(beijing))
        let range = reference.visibleWorldRect
        let first = CGPoint(x: floor(range.minX * 131072) / 131072, y: floor(range.minY * 131072) / 131072)
        let origin = reference.layerPoint(forWorldPoint: first)
        let gridBox = stack.gridLayer.path?.boundingBox ?? .null
        expectClose(gridBox.minX, origin.x, accuracy: 1e-5, "底图网格横向偏移只应用一次")
        expectClose(gridBox.minY, origin.y, accuracy: 1e-5, "底图网格纵向偏移只应用一次")
        expect(stack.hostLayer.sublayers?.contains {
            abs($0.frame.minX + 0.5 - origin.x) < 1e-5 && abs($0.frame.minY + 0.5 - origin.y) < 1e-5
        } == true, "源坐标下的可见瓦片与网格交点重合")
    }
    stack.clear()

    let root = FileManager.default.temporaryDirectory.appending(path: "euclid-loading-safety-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let tiles = root.appending(path: "tiles/2/1")
    try FileManager.default.createDirectory(at: tiles, withIntermediateDirectories: true)
    try png.write(to: tiles.appending(path: "1.png"))
    let source = DirectoryTileSource(rootURL: root.appending(path: "tiles"), layout: .webODM, zoomRange: 2...2)
    expect(try await source.readData(for: SlippyTile(zoom: 2, x: 1, y: 1)) == png, "目录严格读取正常瓦片")
    expect(try await source.readData(for: SlippyTile(zoom: 2, x: 1, y: 2)) == nil, "只有确认不存在的文件计为缺片")
    let outside = root.appending(path: "outside.png")
    try png.write(to: outside)
    try FileManager.default.createSymbolicLink(at: tiles.appending(path: "2.png"), withDestinationURL: outside)
    do { _ = try await source.readData(for: SlippyTile(zoom: 2, x: 1, y: 2)); expect(false, "拒绝瓦片符号链接") }
    catch { expect(true, "目录符号链接不会读出外部文件") }

    let archiveURL = root.appending(path: "part_z2_r1-1_tiles.zip")
    let writer = try StreamingZipWriter(url: archiveURL)
    try writer.append(name: "1/1.png", data: png)
    try writer.append(name: "1/2.png", data: png)
    try writer.finish()
    var damaged = try Data(contentsOf: archiveURL)
    let headerBytes = 30 + "1/1.png".utf8.count + 20
    damaged[headerBytes + png.count + headerBytes + 4] ^= 0x01
    try damaged.write(to: archiveURL)
    let dataset = TileDataset(id: archiveURL.path, name: "damaged", rootURL: root, layout: .webODM,
                              zoomRange: 2...2, zipInfo: ZipDatasetInfo(parts: [2: [ZipVolume(url: archiveURL, rowRange: 1...1)]]))
    let output = root.appending(path: "subset")
    do {
        _ = try await TileSubsetExport.extract(dataset: dataset,
                bounds: GeoBounds(west: -89, south: 1, east: 89, north: 65), zoomRange: 2...2, output: output)
        expect(false, "损坏源瓦片必须使提取失败")
    } catch { expect(true, "CRC 损坏作为提取错误传播") }
    expect(!FileManager.default.fileExists(atPath: output.path), "失败提取不留下成功目录")
    expect(!(try FileManager.default.contentsOfDirectory(atPath: root.path)).contains(where: { $0.contains("-partial-") }),
           "失败提取清理全部暂存输出")

    let plan = try TileDownloadPlan(bounds: GeoBounds(west: -89, south: 1, east: -1, north: 65), zoomRange: 2...2)
    let badFetcher = FakeTileFetcher(responses: [:], defaultResponse: .ok(Data("<html>login</html>".utf8)))
    let downloadRoot = root.appending(path: "bad-download")
    let summary = try await TileDownloader(fetcher: badFetcher).run(plan: plan,
        options: TileDownloadOptions(urlTemplate: "https://bad.test/{z}/{x}/{y}.png", outputDirectory: downloadRoot,
                                     requestsPerSecond: 0, retryLimit: 0, writesManifest: false))
    expect(summary.downloaded == 0 && summary.failed == plan.totalTileCount, "下载器不将 HTML 成功响应写成瓦片")
}
