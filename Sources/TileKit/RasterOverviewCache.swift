import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 无概览大图的持久化概览缓存。
///
/// 上亿像素的正射影像如果 TIFF 里没带内建概览，「适应窗口」那一屏要把整幅影像
/// 逐块解一遍、再缩到屏幕上 —— 每开一次就要几十秒，转个层级还会再来一遍。
///
/// 这里把**第一次**算出来的降采样快照（长边 ≤ 2048）写到磁盘：
/// 之后再打开这份影像，低层级直接用这张小图铺，几乎瞬开。
/// 缓存键带文件路径、大小与修改时间，影像被替换掉就会自动失效。
public actor RasterOverviewCache {
    public static let shared = RasterOverviewCache()

    /// 概览长边（像素）。2048 铺满一屏绰绰有余，内存与磁盘都压得住。
    public static let maximumPixelSize = 2048
    /// 小于这个像素数的影像不值得做概览（直接解也很快）。
    static let minimumPixelCount = 40_000_000
    /// 磁盘上最多留这么多字节的概览，超了按最久没用清掉。
    static let diskBudgetBytes = 256 << 20

    /// 内存里保留的概览图（最近用到的两份）。
    private var memory: [String: CGImage] = [:]
    private var memoryOrder: [String] = []
    /// 正在生成 / 已失败的键，避免同一份影像被反复排队。
    private var inFlight: [String: (id: UUID, task: Task<Void, Never>, url: URL)] = [:]
    private struct DiskRead {
        let id = UUID()
        let url: URL
        let task: Task<CGImage?, Never>
        var render: (@Sendable () -> CGImage?)?
    }
    private var reads: [String: DiskRead] = [:]
    private let generationLimiter = AsyncLimiter(limit: 2)
    private var failed: [String: Date] = [:]
    /// 概览生成好之后通知界面重铺（由 App 层注入；TileKit 不认识 UI）。
    public var onReady: (@Sendable (URL) -> Void)?

    private let directory: URL?

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        directory = base?
            .appending(path: "Euclid", directoryHint: .isDirectory)
            .appending(path: "overviews", directoryHint: .isDirectory)
    }

    package init(directory: URL?) { self.directory = directory }

    // MARK: - 读

    /// 已经就绪的概览图（内存里有；没有就顺手读一次磁盘）。没有则 nil，**不阻塞**。
    ///
    /// 只查缓存，不等待后台渲染。
    public func readyImage(for dataset: RasterDataset) async -> CGImage? {
        await readyImage(fileURL: dataset.fileURL, tileSize: dataset.tileSize)
    }

    /// 同上，直接给文件与瓦片边长（铺瓦片时手上只有这两个）。
    public func readyImage(fileURL: URL, tileSize: Int) async -> CGImage? {
        await readyImage(fileURL: fileURL, tileSize: tileSize, generateIfMissing: nil)
    }

    /// 并发瓦片共享同一次磁盘读取。缺失时直接登记一次后台生成，避免再读一次磁盘。
    func readyImage(fileURL: URL, tileSize: Int,
                    generateIfMissing render: (@Sendable () -> CGImage?)?) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let key = Self.key(fileURL: fileURL, tileSize: tileSize)
        if let cached = memoryImage(forKey: key) { return cached }
        guard inFlight[key] == nil, !(failed[key].map { $0 > Date() } ?? false) else { return nil }

        let read: DiskRead
        if let pending = reads[key] {
            read = pending
            if pending.render == nil, let render { reads[key]?.render = render }
        } else {
            let task = Task.detached(priority: .utility) { self.loadFromDisk(key: key) }
            read = DiskRead(url: fileURL, task: task, render: render)
            reads[key] = read
        }
        let image = await read.task.value
        // 首个回到 actor 的调用方负责提交，取消或已被替换的读取不能写回缓存。
        guard let pending = reads[key], pending.id == read.id else { return memory[key] }
        reads[key] = nil
        guard !pending.task.isCancelled, key == Self.key(fileURL: fileURL, tileSize: tileSize) else { return nil }
        if let image {
            store(image, key: key)
        } else if let render = pending.render {
            startGeneration(key: key, fileURL: fileURL, tileSize: tileSize, render: render)
        }
        return image
    }

    /// 这份影像值不值得做概览（够大、且 TIFF 没带内建概览）。
    public static func qualifies(_ dataset: RasterDataset) -> Bool {
        guard !dataset.hasOverviews, dataset.isGeoreferenced else { return false }
        return qualifiesLargeImage(pixelWidth: dataset.pixelWidth, pixelHeight: dataset.pixelHeight)
    }

    /// 只按尺寸判断（铺瓦片时手上没有整份 `RasterDataset`）。
    public static func qualifiesLargeImage(pixelWidth: Int, pixelHeight: Int) -> Bool {
        guard pixelWidth > 0, pixelHeight > 0 else { return false }
        return pixelWidth > (minimumPixelCount - 1) / pixelHeight
    }

    /// 排队生成概览（已经在做 / 已经有了 / 做过了就不重复排）。
    public func scheduleGeneration(for dataset: RasterDataset) async {
        guard Self.qualifies(dataset) else { return }
        await scheduleGeneration(fileURL: dataset.fileURL, tileSize: dataset.tileSize) {
            dataset.renderOverview(maxPixelSize: Self.maximumPixelSize)
        }
    }

    /// 排队生成概览：生成动作由调用方给（缓存本身不认识影像格式）。
    public func scheduleGeneration(
        fileURL: URL,
        tileSize: Int,
        render: @escaping @Sendable () -> CGImage?
    ) async {
        _ = await readyImage(fileURL: fileURL, tileSize: tileSize, generateIfMissing: render)
    }

    private func startGeneration(key: String, fileURL: URL, tileSize: Int,
                                 render: @escaping @Sendable () -> CGImage?) {
        let id = UUID()
        let limiter = generationLimiter
        let task = Task.detached(priority: .utility) { [weak self] in
            guard await limiter.acquire(priority: .utility) else { return }
            let image = Task.isCancelled ? nil : TilePerformance.measure("Raster overview") { render() }
            await limiter.release()
            await self?.finishGeneration(image: image, key: key, url: fileURL, tileSize: tileSize, id: id, cancelled: Task.isCancelled)
        }
        inFlight[key] = (id, task, fileURL)
    }

    public func cancelGeneration(except keeping: Set<String> = []) {
        for (key, read) in reads where !keeping.contains(read.url.canonicalFilePath) {
            read.task.cancel()
            reads[key] = nil
        }
        for (key, entry) in inFlight where !keeping.contains(entry.url.canonicalFilePath) {
            entry.task.cancel()
            inFlight[key] = nil
        }
    }

    public func trimMemory() {
        for read in reads.values { read.task.cancel() }
        reads.removeAll()
        memory.removeAll()
        memoryOrder.removeAll()
    }

    private func finishGeneration(image: CGImage?, key: String, url: URL, tileSize: Int, id: UUID, cancelled: Bool) async {
        guard inFlight[key]?.id == id else { return }
        inFlight[key] = nil
        guard !cancelled, key == Self.key(fileURL: url, tileSize: tileSize) else { return }
        guard let image else {
            if failed.count >= 256 { failed.removeAll() }
            failed[key] = Date().addingTimeInterval(60)
            return
        }
        failed[key] = nil
        store(image, key: key)
        await Task.detached(priority: .utility) {
            self.writeToDisk(image, key: key)
            self.pruneDiskIfNeeded()
        }.value
        onReady?(url)
    }

    /// 某个缓存键的概览图（铺瓦片时用；只在内存里找，保证是同步的）。
    public func memoryImage(forKey key: String) -> CGImage? {
        guard let image = memory[key] else { return nil }
        touch(key)
        return image
    }

    // MARK: - 内存

    private func store(_ image: CGImage, key: String) {
        memory[key] = image
        touch(key)
        while memoryOrder.count > 2, let oldest = memoryOrder.first {
            memoryOrder.removeFirst()
            memory[oldest] = nil
        }
    }

    private func touch(_ key: String) {
        memoryOrder.removeAll { $0 == key }
        memoryOrder.append(key)
    }

    // MARK: - 磁盘

    package static func key(fileURL: URL, tileSize: Int) -> String {
        return "\(fileURL.canonicalFilePath)|\(FileIdentity(url: fileURL)?.cacheKey ?? "missing")|\(tileSize)"
    }

    /// 缓存键 → 文件名：路径太长也当不了文件名，这里压成一个定长的十六进制串。
    package static func fileName(for key: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(format: "%016llx", hash)
    }

    private nonisolated func fileURL(for key: String) -> URL? {
        directory?.appending(path: "\(Self.fileName(for: key)).jpg")
    }

    private nonisolated func loadFromDisk(key: String) -> CGImage? {
        guard let url = fileURL(for: key), let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let image = ImageDecoder.decode(data) else { return nil }
        return image
    }

    private nonisolated func writeToDisk(_ image: CGImage, key: String) {
        guard let directory, let url = fileURL(for: key) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        if CGImageDestinationFinalize(destination) { try? (data as Data).write(to: url, options: .atomic) }
    }

    /// 超过预算就按「最久没动过」清到预算以内。
    private nonisolated func pruneDiskIfNeeded() {
        guard let directory else { return }
        DiskCacheMaintenance.prune(directory: directory, suffix: "jpg", maximumBytes: Self.diskBudgetBytes)
    }
}
