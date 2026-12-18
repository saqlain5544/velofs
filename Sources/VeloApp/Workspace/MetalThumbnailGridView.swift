import AppKit
import CoreGraphics
import ImageIO
import Metal
import MetalKit
import QuickLookThumbnailing
import VeloCoreSwift

private let kVeloAtlasMetalSource = """
#include <metal_stdlib>
using namespace metal;

struct VeloAtlasInstance {
    float4 dstRectNDC;
    float4 uvRect;
    float  cornerRadiusPx;
    float  opacity;
    float2 quadSizePx;
};

struct VeloAtlasVertexOut {
    float4 position [[position]];
    float2 texCoord;
    float2 localUV;
    float  opacity;
    float  cornerRadiusPx;
    float2 quadSizePx;
};

vertex VeloAtlasVertexOut veloAtlasVertex(
    uint vertexID [[vertex_id]],
    uint instanceID [[instance_id]],
    constant VeloAtlasInstance *instances [[buffer(0)]]
) {
    constexpr float2 kUnit[4] = {
        float2(0.0, 0.0),
        float2(1.0, 0.0),
        float2(0.0, 1.0),
        float2(1.0, 1.0)
    };

    VeloAtlasInstance inst = instances[instanceID];
    float2 unit = kUnit[vertexID];

    float2 ndcPos = inst.dstRectNDC.xy + unit * inst.dstRectNDC.zw;
    float2 uv = inst.uvRect.xy + float2(unit.x, 1.0 - unit.y) * inst.uvRect.zw;

    VeloAtlasVertexOut out;
    out.position = float4(ndcPos, 0.0, 1.0);
    out.texCoord = uv;
    out.localUV = unit;
    out.opacity = inst.opacity;
    out.cornerRadiusPx = inst.cornerRadiusPx;
    out.quadSizePx = inst.quadSizePx;
    return out;
}

fragment half4 veloAtlasFragment(
    VeloAtlasVertexOut in [[stage_in]],
    texture2d<float, access::sample> atlasTex [[texture(0)]]
) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float4 c = atlasTex.sample(s, in.texCoord);

    float2 halfSize = max(in.quadSizePx * 0.5, float2(1.0));
    float2 p = (in.localUV - 0.5) * in.quadSizePx;
    float r = min(in.cornerRadiusPx, min(halfSize.x, halfSize.y));
    float2 q = abs(p) - (halfSize - r);
    float dist = length(max(q, float2(0.0))) + min(max(q.x, q.y), 0.0) - r;
    float edgeAlpha = 1.0 - smoothstep(-0.75, 0.75, dist);

    return half4(half3(c.rgb), half(c.a * in.opacity * edgeAlpha));
}
"""

private struct VeloAtlasInstanceCPU {
    var dstRectNDC: SIMD4<Float>
    var uvRect: SIMD4<Float>
    var cornerRadiusPx: Float
    var opacity: Float
    var quadSizePx: SIMD2<Float>
}

private final class ScrollObserverBox: @unchecked Sendable {
    var token: NSObjectProtocol?
    deinit {
        if let token {
            NotificationCenter.default.removeObserver(token)
        }
    }
}

@MainActor
public final class MetalThumbnailGridView: NSView, MTKViewDelegate {
    public var onSelectionChanged: (([BrowserFileItem]) -> Void)?
    public var onActivateItem: ((BrowserFileItem) -> Void)?

    private var items: [BrowserFileItem] = []
    private var selectedIndices: Set<Int> = []
    private var cellThumbSize: CGFloat = 112 // 48px - 320px

    private let zoomSlider = NSSlider(value: 112, minValue: 48, maxValue: 320, target: nil, action: nil)
    private let zoomLabel = NSTextField(labelWithString: "112 px")
    private let scrollView = NSScrollView()
    private let documentCanvas: GridDocumentOverlayView
    private let mtkView = MTKView()

    // Metal pipeline & 2048x2048 atlas (16x16 grid of 128px slots = 256 GPU slots; or 256px slots in 4096x4096 = 256 slots)
    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var atlasTexture: MTLTexture?

    private let atlasDim = 4096
    private let slotSize = 256
    private var slotsPerRow: Int { atlasDim / slotSize } // 16 -> 256 slots
    private var slotLRUOrder: [Int] = []
    private var pathToSlot: [String: Int] = [:]
    private var slotToPath: [Int: String] = [:]
    private var inFlightLoads: Set<String> = []
    private let scrollObserverBox = ScrollObserverBox()

    public override init(frame frameRect: NSRect) {
        self.device = MTLCreateSystemDefaultDevice()
        self.commandQueue = self.device?.makeCommandQueue()
        self.documentCanvas = GridDocumentOverlayView(frame: .zero)
        super.init(frame: frameRect)
        setupMetal()
        setupUI()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupMetal() {
        guard let device else { return }
        mtkView.device = device
        mtkView.delegate = self
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        mtkView.layer?.isOpaque = false
        mtkView.enableSetNeedsDisplay = true
        mtkView.isPaused = true

        let lib: MTLLibrary?
        if let defaultLib = device.makeDefaultLibrary(),
           defaultLib.makeFunction(name: "veloAtlasVertex") != nil {
            lib = defaultLib
        } else {
            lib = try? device.makeLibrary(source: kVeloAtlasMetalSource, options: nil)
        }

        if let lib,
           let vfn = lib.makeFunction(name: "veloAtlasVertex"),
           let ffn = lib.makeFunction(name: "veloAtlasFragment") {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vfn
            desc.fragmentFunction = ffn
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            desc.colorAttachments[0].isBlendingEnabled = true
            desc.colorAttachments[0].rgbBlendOperation = .add
            desc.colorAttachments[0].alphaBlendOperation = .add
            desc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            desc.colorAttachments[0].sourceAlphaBlendFactor = .one
            desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            pipelineState = try? device.makeRenderPipelineState(descriptor: desc)
        }

        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: atlasDim,
            height: atlasDim,
            mipmapped: false
        )
        texDesc.usage = [.shaderRead]
        atlasTexture = device.makeTexture(descriptor: texDesc)
        slotLRUOrder = Array(0..<(slotsPerRow * slotsPerRow))
    }

    private func setupUI() {
        wantsLayer = true

        zoomSlider.target = self
        zoomSlider.action = #selector(zoomChanged)
        zoomSlider.widthAnchor.constraint(equalToConstant: 140).isActive = true

        zoomLabel.font = VeloThemePalette.monoDigitSmall
        zoomLabel.textColor = .secondaryLabelColor

        let topBar = NSStackView(views: [NSTextField(labelWithString: "Thumbnail Atlas"), NSView(), zoomLabel, zoomSlider])
        topBar.orientation = .horizontal
        topBar.alignment = .centerY
        topBar.spacing = 8
        topBar.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        topBar.translatesAutoresizingMaskIntoConstraints = false

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false

        mtkView.translatesAutoresizingMaskIntoConstraints = false

        documentCanvas.onSelectIndex = { [weak self] idx, additive in
            self?.selectIndex(idx, additive: additive)
        }
        documentCanvas.onDoubleClickIndex = { [weak self] idx in
            guard let self, idx >= 0, idx < self.items.count else { return }
            self.onActivateItem?(self.items[idx])
        }

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.documentView = documentCanvas
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        scrollObserverBox.token = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.mtkView.needsDisplay = true
                self?.documentCanvas.needsDisplay = true
            }
        }

        addSubview(topBar)
        addSubview(divider)
        addSubview(mtkView)
        addSubview(scrollView)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: topAnchor),
            topBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: trailingAnchor),

            divider.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),

            mtkView.topAnchor.constraint(equalTo: divider.bottomAnchor),
            mtkView.leadingAnchor.constraint(equalTo: leadingAnchor),
            mtkView.trailingAnchor.constraint(equalTo: trailingAnchor),
            mtkView.bottomAnchor.constraint(equalTo: bottomAnchor),

            scrollView.topAnchor.constraint(equalTo: divider.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    public override func layout() {
        super.layout()
        relayoutGrid()
    }

    public func setItems(_ newItems: [BrowserFileItem]) {
        self.items = newItems
        self.selectedIndices = newItems.isEmpty ? [] : [0]
        relayoutGrid()
        mtkView.needsDisplay = true
        emitSelection()
    }

    public func selectedItems() -> [BrowserFileItem] {
        selectedIndices.sorted().compactMap { idx in
            idx < items.count ? items[idx] : nil
        }
    }

    private func selectIndex(_ idx: Int, additive: Bool) {
        guard idx >= 0 && idx < items.count else { return }
        if additive {
            if selectedIndices.contains(idx) {
                selectedIndices.remove(idx)
            } else {
                selectedIndices.insert(idx)
            }
        } else {
            selectedIndices = [idx]
        }
        documentCanvas.updateSelection(selectedIndices)
        emitSelection()
    }

    private func emitSelection() {
        onSelectionChanged?(selectedItems())
    }

    @objc private func zoomChanged() {
        cellThumbSize = CGFloat(Int(zoomSlider.doubleValue))
        zoomLabel.stringValue = "\(Int(cellThumbSize)) px"
        relayoutGrid()
        mtkView.needsDisplay = true
    }

    private func gridMetrics() -> (cols: Int, cellW: CGFloat, cellH: CGFloat, pad: CGFloat, originX: CGFloat) {
        let pad: CGFloat = 14
        let labelH: CGFloat = 28
        let cellW = cellThumbSize + 18
        let cellH = cellThumbSize + labelH + 12
        let availW = max(cellW + pad * 2, scrollView.contentSize.width)
        let cols = max(1, Int((availW - pad) / (cellW + pad)))
        let totalGridW = CGFloat(cols) * cellW + CGFloat(max(0, cols - 1)) * pad
        let originX = max(pad, floor((availW - totalGridW) * 0.5))
        return (cols, cellW, cellH, pad, originX)
    }

    private func relayoutGrid() {
        let m = gridMetrics()
        let rows = (items.count + m.cols - 1) / m.cols
        let totalH = max(scrollView.contentSize.height, CGFloat(rows) * (m.cellH + m.pad) + m.pad)
        let totalW = max(100, scrollView.contentSize.width)
        documentCanvas.frame = NSRect(x: 0, y: 0, width: totalW, height: totalH)
        documentCanvas.configure(items: items, selected: selectedIndices, thumbSize: cellThumbSize, metrics: m)
    }

    // MARK: - MTKViewDelegate

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        mtkView.needsDisplay = true
    }

    public func draw(in view: MTKView) {
        guard let queue = commandQueue,
              let pipeline = pipelineState,
              let atlas = atlasTexture,
              let rpd = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let cmdBuf = queue.makeCommandBuffer() else {
            return
        }

        let vpPts = view.bounds.size
        guard vpPts.width > 1, vpPts.height > 1 else { return }

        let scale = Float(view.drawableSize.width / vpPts.width)
        let visibleRect = scrollView.documentVisibleRect
        let m = gridMetrics()

        var instances: [VeloAtlasInstanceCPU] = []
        let firstRow = max(0, Int(floor((visibleRect.minY - m.pad) / (m.cellH + m.pad))))
        let lastRow = min(
            max(0, (items.count + m.cols - 1) / m.cols - 1),
            Int(ceil((visibleRect.maxY - m.pad) / (m.cellH + m.pad)))
        )

        if !items.isEmpty && lastRow >= firstRow {
            for row in firstRow...lastRow {
                for col in 0..<m.cols {
                    let idx = row * m.cols + col
                    guard idx < items.count else { break }
                    let item = items[idx]

                    let cellX = m.originX + CGFloat(col) * (m.cellW + m.pad)
                    let cellY = m.pad + CGFloat(row) * (m.cellH + m.pad)
                    let thumbX = cellX + (m.cellW - cellThumbSize) * 0.5
                    let thumbY = cellY + 6

                    // Convert document coords to viewport-local top-down coords
                    let localX = Float(thumbX - visibleRect.minX)
                    let localY = Float(thumbY - visibleRect.minY)
                    let wPt = Float(cellThumbSize)
                    let hPt = Float(cellThumbSize)
                    let vpW = Float(vpPts.width)
                    let vpH = Float(vpPts.height)

                    let ndcX = (localX / vpW) * 2.0 - 1.0
                    let ndcW = (wPt / vpW) * 2.0
                    let ndcBottomY = 1.0 - ((localY + hPt) / vpH) * 2.0
                    let ndcH = (hPt / vpH) * 2.0

                    let uv = ensureSlotAndRequestThumbnail(for: item)
                    instances.append(VeloAtlasInstanceCPU(
                        dstRectNDC: SIMD4<Float>(ndcX, ndcBottomY, ndcW, ndcH),
                        uvRect: uv,
                        cornerRadiusPx: 8.0 * scale,
                        opacity: item.isHidden ? 0.55 : 1.0,
                        quadSizePx: SIMD2<Float>(wPt * scale, hPt * scale)
                    ))
                }
            }
        }

        let pal = VeloThemeManager.shared.palette.background.usingColorSpace(.sRGB)
        rpd.colorAttachments[0].clearColor = MTLClearColor(
            red: Double(pal?.redComponent ?? 0.1),
            green: Double(pal?.greenComponent ?? 0.1),
            blue: Double(pal?.blueComponent ?? 0.12),
            alpha: 1.0
        )

        if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: rpd) {
            if !instances.isEmpty {
                enc.setRenderPipelineState(pipeline)
                enc.setVertexBytes(instances, length: MemoryLayout<VeloAtlasInstanceCPU>.stride * instances.count, index: 0)
                enc.setFragmentTexture(atlas, index: 0)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: instances.count)
            }
            enc.endEncoding()
        }

        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    // MARK: - Atlas Management & Async Thumbnail Loading

    private func uvRectForSlot(_ slot: Int) -> SIMD4<Float> {
        let sx = slot % slotsPerRow
        let sy = slot / slotsPerRow
        let inv = 1.0 / Float(slotsPerRow)
        let pad = 1.0 / Float(atlasDim)
        return SIMD4<Float>(
            Float(sx) * inv + pad,
            Float(sy) * inv + pad,
            inv - 2.0 * pad,
            inv - 2.0 * pad
        )
    }

    private func ensureSlotAndRequestThumbnail(for item: BrowserFileItem) -> SIMD4<Float> {
        let key = item.url.path
        if let existing = pathToSlot[key] {
            if let pos = slotLRUOrder.firstIndex(of: existing) {
                slotLRUOrder.remove(at: pos)
                slotLRUOrder.append(existing)
            }
            return uvRectForSlot(existing)
        }

        // Allocate LRU slot and seed immediately with system file icon so there is never an empty flash
        let slot = slotLRUOrder.removeFirst()
        slotLRUOrder.append(slot)
        if let evicted = slotToPath[slot] {
            pathToSlot.removeValue(forKey: evicted)
        }
        pathToSlot[key] = slot
        slotToPath[slot] = key

        let iconImg = NSWorkspace.shared.icon(forFile: key)
        if let cgIcon = iconImg.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            uploadCGImage(cgIcon, toSlot: slot)
        }

        // Never materialize dataless iCloud files or special nodes during grid scrolling
        if !item.isDataless && !item.isDirectory && !inFlightLoads.contains(key) {
            inFlightLoads.insert(key)
            let url = item.url
            let targetSize = CGSize(width: slotSize, height: slotSize)

            Task.detached(priority: .utility) { [weak self] in
                let cgThumb = await Self.loadThumbnailCGImage(url: url, size: targetSize)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.inFlightLoads.remove(key)
                    if let cgThumb, let currentSlot = self.pathToSlot[key] {
                        self.uploadCGImage(cgThumb, toSlot: currentSlot)
                        self.mtkView.needsDisplay = true
                    }
                }
            }
        }

        return uvRectForSlot(slot)
    }

    private func uploadCGImage(_ cgImage: CGImage, toSlot slot: Int) {
        guard let atlasTexture else { return }
        let bytesPerPixel = 4
        let bytesPerRow = slotSize * bytesPerPixel
        var rgba = [UInt8](repeating: 0, count: slotSize * bytesPerRow)

        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
            width: slotSize,
            height: slotSize,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return
        }

        ctx.clear(CGRect(x: 0, y: 0, width: slotSize, height: slotSize))
        let imgW = CGFloat(cgImage.width)
        let imgH = CGFloat(cgImage.height)
        let scale = min(CGFloat(slotSize) / max(1, imgW), CGFloat(slotSize) / max(1, imgH))
        let drawW = imgW * scale
        let drawH = imgH * scale
        let drawRect = CGRect(
            x: (CGFloat(slotSize) - drawW) * 0.5,
            y: (CGFloat(slotSize) - drawH) * 0.5,
            width: drawW,
            height: drawH
        )
        ctx.draw(cgImage, in: drawRect)

        let sx = (slot % slotsPerRow) * slotSize
        let sy = (slot / slotsPerRow) * slotSize
        let region = MTLRegionMake2D(sx, sy, slotSize, slotSize)
        rgba.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                atlasTexture.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: bytesPerRow)
            }
        }
    }

    private nonisolated static func loadThumbnailCGImage(url: URL, size: CGSize) async -> CGImage? {
        let ext = url.pathExtension.lowercased()
        let directImageExts: Set<String> = ["png", "jpg", "jpeg", "webp", "heic", "heif", "tiff", "gif", "bmp"]
        if directImageExts.contains(ext) {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: max(size.width, size.height),
                kCGImageSourceCreateThumbnailWithTransform: true
            ]
            if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
               let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                return thumb
            }
        }

        let req = QLThumbnailGenerator.Request(
            fileAt: url,
            size: size,
            scale: 1.0,
            representationTypes: .thumbnail
        )
        return await withCheckedContinuation { continuation in
            QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { rep, _ in
                continuation.resume(returning: rep?.cgImage)
            }
        }
    }
}

@MainActor
private final class GridDocumentOverlayView: NSView {
    var onSelectIndex: ((Int, Bool) -> Void)?
    var onDoubleClickIndex: ((Int) -> Void)?

    private var items: [BrowserFileItem] = []
    private var selected: Set<Int> = []
    private var thumbSize: CGFloat = 112
    private var metrics: (cols: Int, cellW: CGFloat, cellH: CGFloat, pad: CGFloat, originX: CGFloat) = (1, 130, 152, 14, 14)

    override var isFlipped: Bool { true }

    func configure(
        items: [BrowserFileItem],
        selected: Set<Int>,
        thumbSize: CGFloat,
        metrics: (cols: Int, cellW: CGFloat, cellH: CGFloat, pad: CGFloat, originX: CGFloat)
    ) {
        self.items = items
        self.selected = selected
        self.thumbSize = thumbSize
        self.metrics = metrics
        needsDisplay = true
    }

    func updateSelection(_ selected: Set<Int>) {
        self.selected = selected
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let palette = VeloThemeManager.shared.palette
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineBreakMode = .byTruncatingMiddle

        let firstRow = max(0, Int(floor((dirtyRect.minY - metrics.pad) / (metrics.cellH + metrics.pad))))
        let lastRow = min(
            max(0, (items.count + metrics.cols - 1) / metrics.cols - 1),
            Int(ceil((dirtyRect.maxY - metrics.pad) / (metrics.cellH + metrics.pad)))
        )
        guard !items.isEmpty, lastRow >= firstRow else { return }

        for row in firstRow...lastRow {
            for col in 0..<metrics.cols {
                let idx = row * metrics.cols + col
                guard idx < items.count else { break }
                let item = items[idx]

                let cellX = metrics.originX + CGFloat(col) * (metrics.cellW + metrics.pad)
                let cellY = metrics.pad + CGFloat(row) * (metrics.cellH + metrics.pad)
                let cellRect = NSRect(x: cellX, y: cellY, width: metrics.cellW, height: metrics.cellH)

                if selected.contains(idx) {
                    let ring = NSBezierPath(roundedRect: cellRect, xRadius: 8, yRadius: 8)
                    palette.accent.withAlphaComponent(0.22).setFill()
                    ring.fill()
                    palette.accent.setStroke()
                    ring.lineWidth = 1.5
                    ring.stroke()
                }

                let textRect = NSRect(
                    x: cellX + 4,
                    y: cellY + thumbSize + 8,
                    width: metrics.cellW - 8,
                    height: 22
                )
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: VeloThemePalette.uiSmall,
                    .foregroundColor: palette.foreground,
                    .paragraphStyle: para
                ]
                (item.name as NSString).draw(in: textRect, withAttributes: attrs)
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        guard pt.x >= metrics.originX else { return }
        let col = Int((pt.x - metrics.originX) / (metrics.cellW + metrics.pad))
        let row = Int((pt.y - metrics.pad) / (metrics.cellH + metrics.pad))
        guard col >= 0, col < metrics.cols, row >= 0 else { return }
        let idx = row * metrics.cols + col
        guard idx >= 0 && idx < items.count else { return }

        let additive = event.modifierFlags.contains(.command)
        onSelectIndex?(idx, additive)
        if event.clickCount == 2 {
            onDoubleClickIndex?(idx)
        }
    }
}
