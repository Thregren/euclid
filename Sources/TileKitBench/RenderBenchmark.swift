import CoreGraphics
import Foundation
import TileKit
import TileRendering

/// 固定一张小图，隔离网络、解码和存储设备的波动。
private struct BenchmarkSource: TileImageSource {
    let availableZoomRange = 0...15
    let image: CGImage
    func data(for tile: SlippyTile) async -> Data? { nil }
    func loadTile(_ tile: SlippyTile) async -> TileLoadResult { .image(image) }
}

@MainActor
func runRenderBenchmark() async {
    guard let image = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage() else {
        fatalError("无法创建基准瓦片")
    }
    let source = BenchmarkSource(image: image)
    let stack = TileLayerStack()
    stack.configure(source: source, name: "benchmark", tileSize: 256, zoomRange: 10...15,
                    followsDisplayScale: false, maximumDataZoom: 15)
    stack.defersBackgroundWork = true
    stack.reducesMotion = true
    let camera = MapCamera(center: CGPoint(x: 0.5, y: 0.5), zoomLevel: 8,
                           viewportSize: CGSize(width: 1280, height: 800), tilePixelSize: 256, displayScale: 2)
    func sync(_ camera: MapCamera, loads: Bool) -> TileLayerFrame {
        guard let frame = stack.sync(camera: camera, viewportSize: camera.viewportSize, displayScale: 2,
                                     showGrid: false, loadsTiles: loads) else { fatalError("视野没有可见瓦片") }
        return frame
    }
    let deadline = ContinuousClock.now + .seconds(10)
    var frame = sync(camera, loads: true)
    while frame.loaded < frame.needed, ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(1))
        frame = sync(camera, loads: true)
    }
    precondition(frame.needed == 1040 && frame.loaded == frame.needed, "基准首屏未完成")
    let iterations = 160
    for moving in [false, true] {
        let result = medianMilliseconds {
            var count = 0
            for index in 0..<iterations {
                var current = camera
                if moving { current.center.x += Double(index % 48) / camera.pixelsPerWorldUnit }
                let value = sync(current, loads: !moving)
                count += value.needed
            }
            return Double(count)
        }
        print(String(format: "%@ / %d 片：%.2f µs/帧，校验值 %.0f", moving ? "平移" : "固定视野补图",
                     frame.needed, result.time * 1000 / Double(iterations), result.checksum))
    }
    stack.clear()
    await runCacheBenchmark(source)
}

private func runCacheBenchmark(_ source: BenchmarkSource) async {
    var fills: [Double] = []
    var hits: [Double] = []
    for _ in 0..<5 {
        let provider = TileProvider(source: source, memoryLimitBytes: 1600 * 1024)
        let start = DispatchTime.now().uptimeNanoseconds
        for index in 0..<6200 {
            _ = await provider.image(for: SlippyTile(zoom: 14, x: index, y: 123))
        }
        let middle = DispatchTime.now().uptimeNanoseconds
        for index in 0..<50_000 {
            _ = await provider.image(for: SlippyTile(zoom: 14, x: 6199 - index % 1024, y: 123))
        }
        let end = DispatchTime.now().uptimeNanoseconds
        let stats = await provider.cacheStats
        precondition(stats.tiles >= 1024 && stats.bytes <= 1600 * 1024)
        fills.append(Double(middle - start) / 1_000_000)
        hits.append(Double(end - middle) / 1_000_000)
    }
    print(String(format: "缓存写入 6200 片：%.2f ms，命中 50000 次：%.2f ms", fills.sorted()[2], hits.sorted()[2]))
}
