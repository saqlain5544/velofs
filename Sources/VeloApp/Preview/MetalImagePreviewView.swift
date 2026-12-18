import AppKit
import CoreGraphics
import CVeloCore
import ImageIO
import Metal
import MetalKit
import UniformTypeIdentifiers

private let kVeloEmbeddedMetalSource = """
#include <metal_stdlib>
using namespace metal;

struct VeloImageUniforms {
    float2 viewportSize;
    float2 imageSize;
    float2 panOffset;
    float  zoom;
    float  exposureEV;
    float  gamma;
    uint   showCheckerboard;
    float  checkerScale;
    float  edrHeadroom;
};

struct VeloImageVertexOut {
    float4 position [[position]];
    float2 texCoord;
    float2 pixelCoord;
};

vertex VeloImageVertexOut veloImageVertex(
    uint vertexID [[vertex_id]],
    constant VeloImageUniforms &u [[buffer(0)]]
) {
    constexpr float2 kPos[4] = {
        float2(-1.0, -1.0),
        float2( 1.0, -1.0),
        float2(-1.0,  1.0),
        float2( 1.0,  1.0)
    };
    constexpr float2 kUV[4] = {
        float2(0.0, 1.0),
        float2(1.0, 1.0),
        float2(0.0, 0.0),
        float2(1.0, 0.0)
    };

    float2 vp = max(u.viewportSize, float2(1.0));
    float2 img = max(u.imageSize, float2(1.0));

    float fitScale = min(vp.x / img.x, vp.y / img.y);
    float2 scaledPx = img * fitScale * max(u.zoom, 0.05);
    float2 ndcScale = scaledPx / vp;
    float2 ndcOffset = (u.panOffset * 2.0) / vp;

    float2 p = kPos[vertexID] * ndcScale + float2(ndcOffset.x, -ndcOffset.y);

    VeloImageVertexOut out;
    out.position = float4(p, 0.0, 1.0);
    out.texCoord = kUV[vertexID];
    out.pixelCoord = kUV[vertexID] * img;
    return out;
}

fragment half4 veloImageFragment(
    VeloImageVertexOut in [[stage_in]],
    texture2d<float, access::sample> imageTex [[texture(0)]],
    constant VeloImageUniforms &u [[buffer(0)]]
) {
    constexpr sampler nearestOrLinear(coord::normalized, address::clamp_to_edge, filter::linear);
    constexpr sampler pixelCrisp(coord::normalized, address::clamp_to_edge, filter::nearest);

    float4 texel = (u.zoom >= 2.0)
        ? imageTex.sample(pixelCrisp, in.texCoord)
        : imageTex.sample(nearestOrLinear, in.texCoord);

    float exposureScale = exp2(u.exposureEV);
    float3 rgb = texel.rgb * exposureScale;

    float invGamma = 1.0 / max(u.gamma, 0.1);
    rgb = sign(rgb) * pow(max(abs(rgb), float3(0.0)), float3(invGamma));

    float maxHeadroom = max(u.edrHeadroom, 1.0);
    rgb = min(rgb, float3(maxHeadroom));

    float alpha = clamp(texel.a, 0.0, 1.0);
    if (u.showCheckerboard != 0u && alpha < 0.999) {
        float2 cell = floor(in.position.xy / max(u.checkerScale, 4.0));
        float parity = fmod(cell.x + cell.y, 2.0);
        float3 checker = mix(float3(0.16), float3(0.24), parity);
        rgb = mix(checker, rgb, alpha);
        alpha = 1.0;
    }

    return half4(half3(rgb), half(alpha));
}
"""

private struct VeloImageUniformsCPU {
    var viewportSize: SIMD2<Float>
    var imageSize: SIMD2<Float>
    var panOffset: SIMD2<Float>
    var zoom: Float
    var exposureEV: Float
    var gamma: Float
    var showCheckerboard: UInt32
    var checkerScale: Float
    var edrHeadroom: Float
}

private final class VeloHistogramBarView: NSView {
    private var histData = VeloHistogramData()
    private var hasData = false

    func update(histogram: VeloHistogramData) {
        self.histData = histogram
        self.hasData = histogram.pixel_count > 0
        self.needsDisplay = true
    }

    func clear() {
        self.hasData = false
        self.needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.35).cgColor)
        ctx.fill(bounds)
        guard hasData else { return }

        let rCopy = withUnsafeBytes(of: histData.r) { Array($0.bindMemory(to: UInt32.self)) }
        let gCopy = withUnsafeBytes(of: histData.g) { Array($0.bindMemory(to: UInt32.self)) }
        let bCopy = withUnsafeBytes(of: histData.b) { Array($0.bindMemory(to: UInt32.self)) }
        let lCopy = withUnsafeBytes(of: histData.luma) { Array($0.bindMemory(to: UInt32.self)) }

        var maxBin: UInt32 = 1
        for i in 1..<255 {
            maxBin = max(maxBin, rCopy[i], gCopy[i], bCopy[i], lCopy[i])
        }
        let maxLog = log1p(Double(maxBin))
        let w = bounds.width
        let h = bounds.height

        func drawChannel(_ bins: [UInt32], color: NSColor) {
            ctx.beginPath()
            ctx.move(to: CGPoint(x: 0, y: 0))
            for i in 0..<256 {
                let x = (CGFloat(i) / 255.0) * w
                let y = CGFloat(log1p(Double(bins[i])) / maxLog) * (h - 4.0)
                ctx.addLine(to: CGPoint(x: x, y: y))
            }
            ctx.addLine(to: CGPoint(x: w, y: 0))
            ctx.closePath()
            ctx.setFillColor(color.cgColor)
            ctx.fillPath()
        }

        drawChannel(rCopy, color: NSColor.systemRed.withAlphaComponent(0.38))
        drawChannel(gCopy, color: NSColor.systemGreen.withAlphaComponent(0.38))
        drawChannel(bCopy, color: NSColor.systemBlue.withAlphaComponent(0.38))
        drawChannel(lCopy, color: NSColor.white.withAlphaComponent(0.32))
    }
}

private final class VeloMetalCanvasView: MTKView {
    var onZoomChange: ((CGFloat) -> Void)?
    var onPanChange: ((CGPoint) -> Void)?
    var onHoverPoint: ((CGPoint?) -> Void)?

    private var trackingArea: NSTrackingArea?
    private var lastDragPoint: CGPoint?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func magnify(with event: NSEvent) {
        onZoomChange?(1.0 + event.magnification)
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.option) {
            onZoomChange?(1.0 + event.scrollingDeltaY * 0.01)
        } else {
            onPanChange?(CGPoint(x: event.scrollingDeltaX, y: event.scrollingDeltaY))
        }
    }

    override func mouseDown(with event: NSEvent) {
        lastDragPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let prev = lastDragPoint {
            onPanChange?(CGPoint(x: pt.x - prev.x, y: -(pt.y - prev.y)))
        }
        lastDragPoint = pt
    }

    override func mouseUp(with event: NSEvent) {
        lastDragPoint = nil
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        onHoverPoint?(pt)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverPoint?(nil)
    }
}

@MainActor
final class MetalImagePreviewView: NSView, MTKViewDelegate {
    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?

    private let canvasView: VeloMetalCanvasView
    private let histogramView = VeloHistogramBarView()
    private let loupeLabel = NSTextField(labelWithString: "")
    private let infoLabel = NSTextField(labelWithString: "")
    private let checkerButton = NSButton(checkboxWithTitle: "Alpha Grid", target: nil, action: nil)
    private let exposureSlider = NSSlider(value: 0.0, minValue: -4.0, maxValue: 4.0, target: nil, action: nil)
    private let gammaSlider = NSSlider(value: 1.0, minValue: 0.5, maxValue: 2.5, target: nil, action: nil)
    private let frameSlider = NSSlider(value: 0.0, minValue: 0.0, maxValue: 0.0, target: nil, action: nil)
    private let playButton = NSButton(title: "Play", target: nil, action: nil)
    private let frameCountLabel = NSTextField(labelWithString: "")
    private let animBar = NSStackView()

    private var currentTexture: MTLTexture?
    private var rgbaSampleBuffer: [UInt8] = []
    private var imageWidth: Int = 0
    private var imageHeight: Int = 0

    private var imageSource: CGImageSource?
    private var frameCount: Int = 1
    private var currentFrame: Int = 0
    private var animTimer: Timer?
    private var isPlaying: Bool = false

    private var zoom: Float = 1.0
    private var panOffset = SIMD2<Float>(0, 0)
    private var exposureEV: Float = 0.0
    private var gamma: Float = 1.0
    private var showCheckerboard: Bool = true
    private var loadGeneration: UInt64 = 0

    override init(frame frameRect: NSRect) {
        let dev = MTLCreateSystemDefaultDevice()
        self.device = dev
        self.commandQueue = dev?.makeCommandQueue()
        self.canvasView = VeloMetalCanvasView(frame: .zero, device: dev)
        super.init(frame: frameRect)
        setupMetalPipeline()
        setupUI()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupMetalPipeline() {
        guard let device else { return }

        var library: MTLLibrary?
        if let defaultLib = try? device.makeDefaultLibrary(bundle: .main) {
            library = defaultLib
        } else {
            library = try? device.makeLibrary(source: kVeloEmbeddedMetalSource, options: nil)
        }
        guard let library,
              let vert = library.makeFunction(name: "veloImageVertex"),
              let frag = library.makeFunction(name: "veloImageFragment") else {
            return
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vert
        desc.fragmentFunction = frag
        desc.colorAttachments[0].pixelFormat = .rgba16Float
        desc.colorAttachments[0].isBlendingEnabled = true
        desc.colorAttachments[0].rgbBlendOperation = .add
        desc.colorAttachments[0].alphaBlendOperation = .add
        desc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        desc.colorAttachments[0].sourceAlphaBlendFactor = .one
        desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha

        pipelineState = try? device.makeRenderPipelineState(descriptor: desc)
    }

    private func setupUI() {
        wantsLayer = true

        canvasView.delegate = self
        canvasView.colorPixelFormat = .rgba16Float
        canvasView.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        canvasView.clearColor = MTLClearColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 1.0)
        canvasView.enableSetNeedsDisplay = true
        canvasView.isPaused = true
        if let metalLayer = canvasView.layer as? CAMetalLayer {
            metalLayer.wantsExtendedDynamicRangeContent = true
        }

        canvasView.onZoomChange = { [weak self] factor in
            guard let self else { return }
            self.zoom = max(0.05, min(64.0, self.zoom * Float(factor)))
            self.canvasView.setNeedsDisplay(self.canvasView.bounds)
        }
        canvasView.onPanChange = { [weak self] delta in
            guard let self else { return }
            self.panOffset.x += Float(delta.x)
            self.panOffset.y += Float(delta.y)
            self.canvasView.setNeedsDisplay(self.canvasView.bounds)
        }
        canvasView.onHoverPoint = { [weak self] pt in
            self?.updateLoupe(at: pt)
        }

        let fitBtn = NSButton(title: "Fit", target: self, action: #selector(fitPressed))
        fitBtn.bezelStyle = .rounded
        fitBtn.controlSize = .small
        let oneToOneBtn = NSButton(title: "1:1", target: self, action: #selector(oneToOnePressed))
        oneToOneBtn.bezelStyle = .rounded
        oneToOneBtn.controlSize = .small
        let zoomInBtn = NSButton(title: "+", target: self, action: #selector(zoomInPressed))
        zoomInBtn.bezelStyle = .rounded
        zoomInBtn.controlSize = .small
        let zoomOutBtn = NSButton(title: "-", target: self, action: #selector(zoomOutPressed))
        zoomOutBtn.bezelStyle = .rounded
        zoomOutBtn.controlSize = .small

        checkerButton.title = "Alpha"
        checkerButton.controlSize = .small
        checkerButton.state = .on
        checkerButton.target = self
        checkerButton.action = #selector(checkerToggled)

        exposureSlider.target = self
        exposureSlider.action = #selector(exposureChanged)
        exposureSlider.controlSize = .small
        gammaSlider.target = self
        gammaSlider.action = #selector(gammaChanged)
        gammaSlider.controlSize = .small

        let expLabel = NSTextField(labelWithString: "EV")
        expLabel.font = .systemFont(ofSize: 10.5)
        expLabel.textColor = .secondaryLabelColor
        let gamLabel = NSTextField(labelWithString: "Gamma")
        gamLabel.font = .systemFont(ofSize: 10.5)
        gamLabel.textColor = .secondaryLabelColor

        infoLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        infoLabel.textColor = .secondaryLabelColor
        infoLabel.lineBreakMode = .byTruncatingTail
        infoLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row1 = NSStackView(views: [
            fitBtn, oneToOneBtn, zoomOutBtn, zoomInBtn, checkerButton, NSView(), infoLabel
        ])
        row1.orientation = .horizontal
        row1.alignment = .centerY
        row1.spacing = 6
        row1.veloAllowSplitResize()

        let row2 = NSStackView(views: [
            expLabel, exposureSlider, gamLabel, gammaSlider, NSView()
        ])
        row2.orientation = .horizontal
        row2.alignment = .centerY
        row2.spacing = 6
        row2.veloAllowSplitResize()
        exposureSlider.widthAnchor.constraint(equalToConstant: 84).isActive = true
        gammaSlider.widthAnchor.constraint(equalToConstant: 84).isActive = true

        let topBar = NSStackView(views: [row1, row2])
        topBar.orientation = .vertical
        topBar.alignment = .leading
        topBar.spacing = 4
        topBar.edgeInsets = NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 10)
        topBar.veloAllowSplitResize()

        playButton.bezelStyle = .rounded
        playButton.controlSize = .small
        playButton.target = self
        playButton.action = #selector(togglePlayAnimation)
        frameSlider.target = self
        frameSlider.action = #selector(frameScrubbed)
        frameCountLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)

        animBar.setViews([playButton, frameSlider, frameCountLabel], in: .leading)
        animBar.orientation = .horizontal
        animBar.spacing = 8
        animBar.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 10)
        animBar.isHidden = true
        animBar.veloAllowSplitResize()

        loupeLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        loupeLabel.textColor = .labelColor
        loupeLabel.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.85)
        loupeLabel.drawsBackground = true
        loupeLabel.isHidden = true

        let rootStack = NSStackView(views: [topBar, canvasView, animBar, histogramView])
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 0
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        rootStack.veloAllowSplitResize()
        addSubview(rootStack)

        loupeLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(loupeLabel)

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: topAnchor),
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            rootStack.bottomAnchor.constraint(equalTo: bottomAnchor),
            topBar.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            row1.widthAnchor.constraint(equalTo: topBar.widthAnchor, constant: -20),
            row2.widthAnchor.constraint(equalTo: topBar.widthAnchor, constant: -20),
            canvasView.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            animBar.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            histogramView.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            histogramView.heightAnchor.constraint(equalToConstant: 44),
            loupeLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            loupeLabel.bottomAnchor.constraint(equalTo: histogramView.topAnchor, constant: -10)
        ])
    }

    func clear() {
        loadGeneration &+= 1
        stopAnimation()
        imageSource = nil
        currentTexture = nil
        rgbaSampleBuffer.removeAll(keepingCapacity: false)
        imageWidth = 0
        imageHeight = 0
        animBar.isHidden = true
        loupeLabel.isHidden = true
        infoLabel.stringValue = ""
        histogramView.clear()
        canvasView.setNeedsDisplay(canvasView.bounds)
    }

    func load(url: URL) {
        loadGeneration &+= 1
        let gen = loadGeneration
        stopAnimation()
        zoom = 1.0
        panOffset = .zero
        exposureEV = 0.0
        gamma = 1.0
        exposureSlider.doubleValue = 0.0
        gammaSlider.doubleValue = 1.0

        let ext = url.pathExtension.lowercased()
        if ext == "svg" || ext == "svgz" {
            loadSVG(url: url, generation: gen)
            return
        }

        Task.detached(priority: .userInitiated) {
            let src = CGImageSourceCreateWithURL(url as CFURL, nil)
            let count = src.map { CGImageSourceGetCount($0) } ?? 0
            let cgImg = src.flatMap { Self.decodeFrame($0, index: 0) }
            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == gen else { return }
                self.imageSource = src
                self.frameCount = max(1, count)
                self.currentFrame = 0
                if self.frameCount > 1 {
                    self.animBar.isHidden = false
                    self.frameSlider.minValue = 0
                    self.frameSlider.maxValue = Double(self.frameCount - 1)
                    self.frameSlider.integerValue = 0
                    self.frameCountLabel.stringValue = "1 / \(self.frameCount)"
                } else {
                    self.animBar.isHidden = true
                }
                if let cgImg {
                    self.uploadCGImage(cgImg)
                }
            }
        }
    }

    func load(data: Data, hintExtension: String = "") {
        loadGeneration &+= 1
        let gen = loadGeneration
        stopAnimation()
        zoom = 1.0
        panOffset = .zero

        if hintExtension.lowercased() == "svg", let img = NSImage(data: data),
           let cgImg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            animBar.isHidden = true
            uploadCGImage(cgImg)
            return
        }

        let src = CGImageSourceCreateWithData(data as CFData, nil)
        let count = src.map { CGImageSourceGetCount($0) } ?? 0
        self.imageSource = src
        self.frameCount = max(1, count)
        self.currentFrame = 0
        self.animBar.isHidden = self.frameCount <= 1
        if self.frameCount > 1 {
            self.frameSlider.minValue = 0
            self.frameSlider.maxValue = Double(self.frameCount - 1)
            self.frameSlider.integerValue = 0
            self.frameCountLabel.stringValue = "1 / \(self.frameCount)"
        }
        if let src, let cgImg = Self.decodeFrame(src, index: 0), self.loadGeneration == gen {
            uploadCGImage(cgImg)
        }
    }

    private func loadSVG(url: URL, generation: UInt64) {
        guard let nsImg = NSImage(contentsOf: url) else { return }
        var rect = NSRect(origin: .zero, size: nsImg.size.width > 0 ? nsImg.size : NSSize(width: 1024, height: 1024))
        guard let cgImg = nsImg.cgImage(forProposedRect: &rect, context: nil, hints: nil),
              self.loadGeneration == generation else { return }
        animBar.isHidden = true
        uploadCGImage(cgImg)
    }

    private nonisolated static func decodeFrame(_ src: CGImageSource, index: Int) -> CGImage? {
        let opts: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldAllowFloat: true
        ]
        return CGImageSourceCreateImageAtIndex(src, index, opts as CFDictionary)
    }

    private func uploadCGImage(_ cgImg: CGImage) {
        guard let device else { return }
        let w = cgImg.width
        let h = cgImg.height
        guard w > 0, h > 0 else { return }

        imageWidth = w
        imageHeight = h
        infoLabel.stringValue = "\(w) × \(h) px  •  \(cgImg.bitsPerComponent)-bpc"

        // Always build an RGBA8 copy for NEON histogram + fast pixel loupe
        var rgba8 = [UInt8](repeating: 0, count: w * h * 4)
        if let srgb = CGColorSpace(name: CGColorSpace.sRGB),
           let ctx8 = CGContext(
               data: &rgba8,
               width: w,
               height: h,
               bitsPerComponent: 8,
               bytesPerRow: w * 4,
               space: srgb,
               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
           ) {
            ctx8.draw(cgImg, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        rgbaSampleBuffer = rgba8

        var hist = VeloHistogramData()
        rgba8.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress {
                velo_histogram_compute_rgba(base, w * h, &hist)
            }
        }
        histogramView.update(histogram: hist)

        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: w,
            height: h,
            mipmapped: false
        )
        texDesc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: texDesc) else { return }

        // Render into 32-bit float extended linear sRGB (universally supported by CoreGraphics for EDR/HDR)
        // and pack into IEEE-754 Float16 for the .rgba16Float Metal texture, falling back to rgba8 if needed.
        let rowBytes = w * 8
        let totalChannels = w * h * 4
        var fp16 = [UInt16](repeating: 0, count: totalChannels)

        var fp32 = [Float](repeating: 0, count: totalChannels)
        var drewFloat32 = false
        if let extLin = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
           let ctx32 = CGContext(
               data: &fp32,
               width: w,
               height: h,
               bitsPerComponent: 32,
               bytesPerRow: w * 16,
               space: extLin,
               bitmapInfo: CGBitmapInfo.floatComponents.rawValue
                   | CGBitmapInfo.byteOrder32Little.rawValue
                   | CGImageAlphaInfo.premultipliedLast.rawValue
           ) {
            ctx32.draw(cgImg, in: CGRect(x: 0, y: 0, width: w, height: h))
            drewFloat32 = true
        }

        if drewFloat32 {
            // Un-premultiply RGB so fragment shader alpha blending matches exact straight alpha
            for p in stride(from: 0, to: totalChannels, by: 4) {
                let a = fp32[p + 3]
                if a > 0.0001 && a < 0.9999 {
                    let invA = 1.0 / a
                    fp16[p]     = Float16(fp32[p] * invA).bitPattern
                    fp16[p + 1] = Float16(fp32[p + 1] * invA).bitPattern
                    fp16[p + 2] = Float16(fp32[p + 2] * invA).bitPattern
                    fp16[p + 3] = Float16(a).bitPattern
                } else {
                    fp16[p]     = Float16(fp32[p]).bitPattern
                    fp16[p + 1] = Float16(fp32[p + 1]).bitPattern
                    fp16[p + 2] = Float16(fp32[p + 2]).bitPattern
                    fp16[p + 3] = Float16(a).bitPattern
                }
            }
        } else {
            // Guaranteed fallback from RGBA8 sRGB buffer
            for p in stride(from: 0, to: totalChannels, by: 4) {
                let r = Float(rgba8[p]) / 255.0
                let g = Float(rgba8[p + 1]) / 255.0
                let b = Float(rgba8[p + 2]) / 255.0
                let a = Float(rgba8[p + 3]) / 255.0
                fp16[p]     = Float16(powf(r, 2.2)).bitPattern
                fp16[p + 1] = Float16(powf(g, 2.2)).bitPattern
                fp16[p + 2] = Float16(powf(b, 2.2)).bitPattern
                fp16[p + 3] = Float16(a).bitPattern
            }
        }
        fp16.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                tex.replace(
                    region: MTLRegionMake2D(0, 0, w, h),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: rowBytes
                )
            }
        }

        currentTexture = tex
        canvasView.setNeedsDisplay(canvasView.bounds)
    }

    private func updateLoupe(at viewPoint: CGPoint?) {
        guard let pt = viewPoint, imageWidth > 0, imageHeight > 0,
              canvasView.bounds.width > 0, canvasView.bounds.height > 0 else {
            loupeLabel.isHidden = true
            return
        }

        let vpW = Float(canvasView.bounds.width)
        let vpH = Float(canvasView.bounds.height)
        let imgW = Float(imageWidth)
        let imgH = Float(imageHeight)

        let fitScale = min(vpW / imgW, vpH / imgH)
        let drawnW = imgW * fitScale * zoom
        let drawnH = imgH * fitScale * zoom

        let centerX = vpW * 0.5 + panOffset.x
        let centerY = vpH * 0.5 - panOffset.y

        let normX = (Float(pt.x) - (centerX - drawnW * 0.5)) / max(drawnW, 1.0)
        let normY = 1.0 - (Float(pt.y) - (centerY - drawnH * 0.5)) / max(drawnH, 1.0)

        guard normX >= 0, normX < 1, normY >= 0, normY < 1 else {
            loupeLabel.isHidden = true
            return
        }

        let px = min(imageWidth - 1, max(0, Int(normX * imgW)))
        let py = min(imageHeight - 1, max(0, Int(normY * imgH)))
        let idx = (py * imageWidth + px) * 4
        guard idx + 3 < rgbaSampleBuffer.count else { return }

        let r8 = rgbaSampleBuffer[idx]
        let g8 = rgbaSampleBuffer[idx + 1]
        let b8 = rgbaSampleBuffer[idx + 2]
        let a8 = rgbaSampleBuffer[idx + 3]

        let rf = Double(r8) / 255.0
        let gf = Double(g8) / 255.0
        let bf = Double(b8) / 255.0
        let (L, C, H) = Self.srgbToOKLCH(r: rf, g: gf, b: bf)
        let hex = String(format: "#%02X%02X%02X", r8, g8, b8)

        loupeLabel.stringValue = String(
            format: " (%d,%d)  sRGB %@ (A:%d)  •  P3(%.2f, %.2f, %.2f)  •  OKLCH(%.2f, %.2f, %.0f°) ",
            px, py, hex, a8, rf, gf, bf, L, C, H
        )
        loupeLabel.isHidden = false
    }

    private static func srgbToLinear(_ c: Double) -> Double {
        c <= 0.04045 ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4)
    }

    private static func srgbToOKLCH(r: Double, g: Double, b: Double) -> (Double, Double, Double) {
        let lr = srgbToLinear(r)
        let lg = srgbToLinear(g)
        let lb = srgbToLinear(b)

        let l = cbrt(0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb)
        let m = cbrt(0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb)
        let s = cbrt(0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb)

        let L = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s
        let a = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s
        let bk = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s

        let C = hypot(a, bk)
        var H = atan2(bk, a) * 180.0 / .pi
        if H < 0 { H += 360.0 }
        return (L, C, H)
    }

    // MARK: - MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        view.setNeedsDisplay(view.bounds)
    }

    func draw(in view: MTKView) {
        guard let pipelineState,
              let commandQueue,
              let rpd = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let cmd = commandQueue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else {
            return
        }

        if let tex = currentTexture {
            let scale = Float(view.window?.backingScaleFactor ?? 2.0)
            let headroom = Float(view.window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0)
            var uniforms = VeloImageUniformsCPU(
                viewportSize: SIMD2<Float>(Float(view.drawableSize.width), Float(view.drawableSize.height)),
                imageSize: SIMD2<Float>(Float(tex.width), Float(tex.height)),
                panOffset: panOffset * scale,
                zoom: zoom,
                exposureEV: exposureEV,
                gamma: gamma,
                showCheckerboard: showCheckerboard ? 1 : 0,
                checkerScale: 10.0 * scale,
                edrHeadroom: headroom
            )
            enc.setRenderPipelineState(pipelineState)
            enc.setVertexBytes(&uniforms, length: MemoryLayout<VeloImageUniformsCPU>.stride, index: 0)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<VeloImageUniformsCPU>.stride, index: 0)
            enc.setFragmentTexture(tex, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        enc.endEncoding()
        cmd.present(drawable)
        cmd.commit()
    }

    // MARK: - Controls

    @objc private func fitPressed() {
        zoom = 1.0
        panOffset = .zero
        canvasView.setNeedsDisplay(canvasView.bounds)
    }

    @objc private func oneToOnePressed() {
        guard imageWidth > 0, canvasView.bounds.width > 0 else { return }
        let fit = min(Float(canvasView.bounds.width) / Float(imageWidth),
                      Float(canvasView.bounds.height) / Float(imageHeight))
        let scale = Float(window?.backingScaleFactor ?? 2.0)
        zoom = max(0.1, 1.0 / (fit * scale))
        panOffset = .zero
        canvasView.setNeedsDisplay(canvasView.bounds)
    }

    @objc private func zoomInPressed() {
        zoom = min(64.0, zoom * 1.25)
        canvasView.setNeedsDisplay(canvasView.bounds)
    }

    @objc private func zoomOutPressed() {
        zoom = max(0.05, zoom / 1.25)
        canvasView.setNeedsDisplay(canvasView.bounds)
    }

    @objc private func checkerToggled() {
        showCheckerboard = checkerButton.state == .on
        canvasView.setNeedsDisplay(canvasView.bounds)
    }

    @objc private func exposureChanged() {
        exposureEV = exposureSlider.floatValue
        canvasView.setNeedsDisplay(canvasView.bounds)
    }

    @objc private func gammaChanged() {
        gamma = gammaSlider.floatValue
        canvasView.setNeedsDisplay(canvasView.bounds)
    }

    @objc private func frameScrubbed() {
        let idx = max(0, min(frameCount - 1, frameSlider.integerValue))
        showFrame(idx)
    }

    @objc private func togglePlayAnimation() {
        if isPlaying {
            stopAnimation()
        } else {
            isPlaying = true
            playButton.title = "Pause"
            animTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.frameCount > 1 else { return }
                    let next = (self.currentFrame + 1) % self.frameCount
                    self.showFrame(next)
                }
            }
        }
    }

    private func showFrame(_ idx: Int) {
        currentFrame = idx
        frameSlider.integerValue = idx
        frameCountLabel.stringValue = "\(idx + 1) / \(frameCount)"
        if let src = imageSource, let cg = Self.decodeFrame(src, index: idx) {
            uploadCGImage(cg)
        }
    }

    private func stopAnimation() {
        animTimer?.invalidate()
        animTimer = nil
        isPlaying = false
        playButton.title = "Play"
    }
}
