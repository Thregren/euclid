import CoreGraphics

/// 只由 TileProvider 的 actor 访问。按瓦片编号串起使用顺序，命中和单次淘汰均摊 O(1)。
/// 链表只存数组下标，命中后无需再为相邻瓦片做哈希查询，淘汰后复用空位。
final class TileImageCache {
    private struct Entry {
        let image: CGImage
        let cost: Int
        let index: Int
    }

    private struct Link {
        let tile: SlippyTile
        var older: Int?
        var newer: Int?
    }

    private var entries: [SlippyTile: Entry] = [:]
    private var links: [Link] = []
    private var free: [Int] = []
    private var oldest: Int?
    private var newest: Int?
    private var limit: Int
    private(set) var bytes = 0
    var count: Int { entries.count }

    init(limit: Int) { self.limit = max(0, limit) }

    func setLimit(_ value: Int) {
        limit = max(0, value)
        trim(to: limit)
    }

    func contains(_ tile: SlippyTile) -> Bool { entries[tile] != nil }

    func image(for tile: SlippyTile) -> CGImage? {
        guard let entry = entries[tile] else { return nil }
        if newest != entry.index {
            unlink(entry.index)
            append(entry.index)
        }
        return entry.image
    }

    func insert(_ image: CGImage, for tile: SlippyTile) {
        let (size, overflow) = image.bytesPerRow.multipliedReportingOverflow(by: image.height)
        let cost = max(1, size)
        if let previous = entries.removeValue(forKey: tile) {
            unlink(previous.index)
            free.append(previous.index)
            bytes -= previous.cost
        }
        // 单张图片超预算时仍交给当前调用方显示，已缓存的其他瓦片不受影响。
        guard !overflow, cost <= limit else { return }
        if bytes > limit - cost {
            // 一次回落到约九成。新片只要能放下就保留。
            trim(to: max(0, limit - limit / 10 - cost))
        }
        let index: Int
        if let slot = free.popLast() {
            index = slot
            links[slot] = Link(tile: tile)
        } else {
            index = links.count
            links.append(Link(tile: tile))
        }
        entries[tile] = Entry(image: image, cost: cost, index: index)
        append(index)
        bytes += cost
    }

    func trim(to target: Int) {
        guard target > 0 else {
            entries.removeAll()
            links.removeAll()
            free.removeAll()
            oldest = nil
            newest = nil
            bytes = 0
            return
        }
        while bytes > target, let index = oldest {
            let tile = links[index].tile
            guard let entry = entries.removeValue(forKey: tile) else { preconditionFailure("LRU 索引失配") }
            bytes -= entry.cost
            unlink(index)
            free.append(index)
        }
    }

    private func unlink(_ index: Int) {
        let link = links[index]
        if let older = link.older { links[older].newer = link.newer }
        else { oldest = link.newer }
        if let newer = link.newer { links[newer].older = link.older }
        else { newest = link.older }
    }

    private func append(_ index: Int) {
        links[index].older = newest
        links[index].newer = nil
        if let newest { links[newest].newer = index }
        else { oldest = index }
        newest = index
    }
}
