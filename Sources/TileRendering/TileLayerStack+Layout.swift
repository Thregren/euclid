import CoreGraphics
import QuartzCore
import TileKit

extension TileLayerStack {
    struct TileWindow: Equatable {
        let zoom: Int
        let columns: ClosedRange<Int>
        let rows: ClosedRange<Int>

        func contains(_ tile: SlippyTile) -> Bool {
            tile.zoom == zoom && columns.contains(tile.x) && rows.contains(tile.y)
        }

        var tiles: [SlippyTile] {
            var result: [SlippyTile] = []
            result.reserveCapacity(columns.count * rows.count)
            for row in rows {
                for column in columns { result.append(SlippyTile(zoom: zoom, x: column, y: row)) }
            }
            return result
        }
    }

    struct Layout {
        let camera: MapCamera
        let window: TileWindow
        let visible: [SlippyTile]
    }

    /// 视野跨过瓦片边界时才增删图层。范围内的平移和缩放只更新几何，补图复用整份布局。
    func updateLayout(camera: MapCamera, window: TileWindow) -> [SlippyTile] {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let visible: [SlippyTile]
        if let layout, layout.window == window {
            visible = layout.visible
        } else {
            visible = window.tiles
            reconcileLayers(window: window, visible: visible)
            orderedVisible = nil
        }
        if layout?.camera.center != camera.center { orderedVisible = nil }
        let zoom = window.zoom
        for (tile, layer) in tileLayers {
            // 经纬度网格的行按纬度等分，换算到墨卡托世界后每张瓦片的高度都不一样，
            // 因此 frame 必须**逐片**按自己的世界矩形算（墨卡托网格下等价于原来的正方形）。
            let world = grid.worldRect(zoom: zoom, column: tile.x, row: tile.y)
            // 图形本身按偏移后的位置落位，于是该基准的栅格与工作基准的坐标对齐。
            let origin = camera.layerPoint(forWorldPoint: world.origin)
            // 瓦片铺在非整数倍比例上时，图层边缘会带出半像素的采样渗色，
            // 一整片白底影像上就是每隔一片一条浅灰细线。把每格的 frame 撑开半个点，
            // 让相邻瓦片互相盖住这道缝（内容是不透明的，重叠看不出来）。
            let frame = CGRect(
                x: origin.x - Self.tileSeamOverlap,
                y: origin.y - Self.tileSeamOverlap,
                width: CGFloat(world.width * camera.pixelsPerWorldUnit) + Self.tileSeamOverlap * 2,
                height: CGFloat(world.height * camera.pixelsPerWorldUnit) + Self.tileSeamOverlap * 2
            )

            if layer.frame != frame { layer.frame = frame }
        }
        updateBackdropFrames(camera: camera)
        layout = Layout(camera: camera, window: window, visible: visible)
        return visible
    }

    private func reconcileLayers(window: TileWindow, visible: [SlippyTile]) {
        let zoom = window.zoom
        unresolvedTiles = unresolvedTiles.filter(window.contains)
        prefetchTask?.cancel()
        prefetchTask = nil
        lastPrefetchWindow = nil

        // 放大时按图片的原始瓦片编号收集，连续放大仍可从同一张祖先图裁剪。
        var ancestorImages: [SlippyTile: CGImage] = [:]
        // 层级切换：把上一层的图层整体留作背景层，新图层的图到位前画面不会变空。
        if layout?.window.zoom != zoom {
            cancelRequests()
            if let previousZoom = layout?.window.zoom, zoom > previousZoom {
                for (tile, source) in layerImageSource where ancestorImages[source] == nil {
                    if let layer = tileLayers[tile], let image = Self.contentsImage(of: layer) {
                        ancestorImages[source] = image
                    }
                }
            }
            for layer in backdropLayers.values { layer.removeFromSuperlayer() }
            backdropLayers = tileLayers
            tileLayers.removeAll()
            layerImageSource.removeAll()
        }

        // 多铺一圈（`layoutMarginTiles`）：手势期间画面靠 `hostLayer.transform` 整体位移，
        // 而布局只在「位移攒够 120 点」时才重做 —— 不多铺这一圈的话，这段还没提交的位移
        // 在画面边缘就会先露出底色，等下一次提交才补上，看着就是「边缘一直在加载」。
        // 这一圈不进 `needed`（读数、兜底、缺片统计仍只算视野内），只多几个图层而已。
        let layoutRing = surroundingTiles(
            zoom: zoom,
            columns: window.columns,
            rows: window.rows,
            margin: Self.layoutMarginTiles,
            limit: Self.layoutRingLimit
        )
        let laidOut = Set(visible + layoutRing)

        for (tile, layer) in tileLayers where !laidOut.contains(tile) {
            layer.removeFromSuperlayer()
            tileLayers[tile] = nil
            layerImageSource[tile] = nil
            fallbackTasks.removeValue(forKey: tile)?.cancel()
        }

        for tile in laidOut where tileLayers[tile] == nil {
            let layer = CALayer()
            layer.magnificationFilter = .trilinear
            layer.minificationFilter = .trilinear
            layer.contentsGravity = .resize
            layer.contentsScale = scale
            // 新格子一开始是**透明**的：换层级时先让下面保留的上一层图层顶着，
            // 自己的图到了再淡入。这里要是铺一层半透明占位色（而且它还盖在上一层图上），
            // 每跨一次层级整屏就会先蒙上一层灰白纱再恢复 —— 那就是「一闪一闪」。
            tileLayers[tile] = layer
            hostLayer.insertSublayer(layer, below: gridLayer)
            if let ancestor = Self.bestAncestor(of: tile, in: ancestorImages),
               let image = ancestorImages[ancestor] {
                install(image, in: layer, source: ancestor, for: tile, animated: false)
            }
        }
    }
}
