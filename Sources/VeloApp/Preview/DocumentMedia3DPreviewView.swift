import AppKit
import AVFoundation
import AVKit
import CVeloCore
import ModelIO
import PDFKit
import SceneKit
import SceneKit.ModelIO

private final class VeloWaveformScrubberView: NSView {
    var peaks: [Float] = [] { didSet { needsDisplay = true } }
    var rms: [Float] = [] { didSet { needsDisplay = true } }
    var progress: Double = 0.0 { didSet { needsDisplay = true } }
    var peakDBFS: Float = -120.0 { didSet { needsDisplay = true } }
    var onSeekFraction: ((Double) -> Void)?

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setFillColor(NSColor(calibratedWhite: 0.11, alpha: 1.0).cgColor)
        ctx.fill(bounds)

        guard !peaks.isEmpty else { return }
        let count = peaks.count
        let barW = max(1.0, bounds.width / CGFloat(count))
        let midY = bounds.midY
        let maxHalf = bounds.height * 0.44

        for i in 0..<count {
            let x = CGFloat(i) * barW
            let played = Double(i) / Double(count) <= progress
            let pH = CGFloat(min(1.0, peaks[i])) * maxHalf
            let rH = i < rms.count ? CGFloat(min(1.0, rms[i])) * maxHalf : pH * 0.6

            ctx.setFillColor((played ? NSColor.controlAccentColor : NSColor.systemGray).withAlphaComponent(0.45).cgColor)
            ctx.fill(CGRect(x: x, y: midY - pH, width: max(1.0, barW - 0.5), height: max(1.0, pH * 2.0)))

            ctx.setFillColor((played ? NSColor.controlAccentColor : NSColor.lightGray).withAlphaComponent(0.9).cgColor)
            ctx.fill(CGRect(x: x, y: midY - rH, width: max(1.0, barW - 0.5), height: max(1.0, rH * 2.0)))
        }

        let playheadX = CGFloat(progress) * bounds.width
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: playheadX - 1.0, y: 0, width: 2.0, height: bounds.height))
    }

    override func mouseDown(with event: NSEvent) {
        seek(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        seek(with: event)
    }

    private func seek(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        guard bounds.width > 0 else { return }
        let frac = max(0.0, min(1.0, Double(pt.x / bounds.width)))
        onSeekFraction?(frac)
    }
}

@MainActor
final class DocumentMedia3DPreviewView: NSView {
    enum Mode {
        case pdf
        case markup
        case media
        case model3D
    }

    private let contentStack = NSStackView()

    // PDF
    private let pdfContainer = NSView()
    private let pdfView = PDFView()
    private let pdfThumbView = PDFThumbnailView()
    private let pdfFindField = NSSearchField()
    private let pdfStatusLabel = NSTextField(labelWithString: "")
    private var pdfThumbWidthConstraint: NSLayoutConstraint?
    private var pdfFindMatches: [PDFSelection] = []
    private var pdfFindIndex: Int = 0

    // Rich Markup (Markdown / Org / LaTeX / HTML)
    private let markupContainer = NSView()
    private let markupModeSeg = NSSegmentedControl(labels: ["Rendered", "Split", "Raw"], trackingMode: .selectOne, target: nil, action: nil)
    private let markupTOCPopup = NSPopUpButton(frame: .zero, pullsDown: true)
    private let markupFindField = NSSearchField()
    private let markupCopyBtn = NSButton(title: "Copy", target: nil, action: nil)
    private let markupRenderedScroll = NSScrollView()
    private let markupRenderedText = NSTextView()
    private let markupRawScroll = NSScrollView()
    private let markupRawText = NSTextView()
    private var markupHeadings: [VeloMarkdownHeading] = []

    // AVFoundation Media
    private let mediaContainer = NSView()
    private let playerView = AVPlayerView()
    private let waveformView = VeloWaveformScrubberView()
    private let speedControl = NSSegmentedControl(labels: ["0.5x", "1x", "1.5x", "2x", "3x"], trackingMode: .selectOne, target: nil, action: nil)
    private let trackPopup = NSPopUpButton()
    private let mediaInfoLabel = NSTextField(labelWithString: "")
    private var player: AVPlayer?
    private var timeObserverToken: Any?
    private var mediaDurationSeconds: Double = 0

    // 3D SceneKit / ModelIO
    private let sceneContainer = NSView()
    private let sceneView = SCNView()
    private let wireframeToggle = NSButton(checkboxWithTitle: "Wireframe", target: nil, action: nil)
    private let lightingToggle = NSButton(checkboxWithTitle: "Studio Lighting", target: nil, action: nil)
    private let sceneStatsLabel = NSTextField(labelWithString: "")

    private var loadGeneration: UInt64 = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI() {
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 0
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        contentStack.veloAllowSplitResize()
        addSubview(contentStack)

        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: topAnchor),
            contentStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            contentStack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        setupPDF()
        setupMarkup()
        setupMedia()
        setup3D()
    }

    private func setupPDF() {
        let toggleThumbBtn = NSButton(title: "Thumbnails", target: self, action: #selector(togglePDFSidebar))
        toggleThumbBtn.bezelStyle = .rounded
        let rotateBtn = NSButton(title: "Rotate 90°", target: self, action: #selector(rotatePDFPressed))
        rotateBtn.bezelStyle = .rounded
        let zoomInBtn = NSButton(title: "+", target: self, action: #selector(pdfZoomIn))
        zoomInBtn.bezelStyle = .rounded
        let zoomOutBtn = NSButton(title: "-", target: self, action: #selector(pdfZoomOut))
        zoomOutBtn.bezelStyle = .rounded

        pdfFindField.placeholderString = "Find in PDF..."
        pdfFindField.target = self
        pdfFindField.action = #selector(pdfFindAction)
        let nextMatchBtn = NSButton(title: "Next", target: self, action: #selector(pdfFindNext))
        nextMatchBtn.bezelStyle = .rounded
        pdfStatusLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        pdfStatusLabel.textColor = .secondaryLabelColor

        let bar = NSStackView(views: [toggleThumbBtn, rotateBtn, zoomOutBtn, zoomInBtn, pdfFindField, nextMatchBtn, pdfStatusLabel])
        bar.orientation = .horizontal
        bar.spacing = 6
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        bar.veloAllowSplitResize()
        let pdfFindW = pdfFindField.widthAnchor.constraint(equalToConstant: 140)
        pdfFindW.priority = .defaultHigh
        pdfFindW.isActive = true

        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.displaysPageBreaks = true

        pdfThumbView.pdfView = pdfView
        pdfThumbView.thumbnailSize = NSSize(width: 90, height: 120)

        let body = NSStackView(views: [pdfThumbView, pdfView])
        body.orientation = .horizontal
        body.spacing = 0
        body.veloAllowSplitResize()
        let wConst = pdfThumbView.widthAnchor.constraint(equalToConstant: 120)
        wConst.isActive = true
        pdfThumbWidthConstraint = wConst

        let stack = NSStackView(views: [bar, body])
        stack.orientation = .vertical
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.veloAllowSplitResize()
        pdfContainer.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: pdfContainer.topAnchor),
            stack.leadingAnchor.constraint(equalTo: pdfContainer.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: pdfContainer.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: pdfContainer.bottomAnchor)
        ])
    }

    private func setupMarkup() {
        markupModeSeg.selectedSegment = 0
        markupModeSeg.controlSize = .small
        markupModeSeg.target = self
        markupModeSeg.action = #selector(markupModeChanged)

        markupTOCPopup.controlSize = .small
        markupTOCPopup.font = .systemFont(ofSize: 11)
        markupTOCPopup.target = self
        markupTOCPopup.action = #selector(markupTOCSelected)
        markupTOCPopup.isHidden = true

        markupFindField.controlSize = .small
        markupFindField.placeholderString = "Find..."
        markupFindField.target = self
        markupFindField.action = #selector(markupFindAction)
        markupFindField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let mkFindW = markupFindField.widthAnchor.constraint(equalToConstant: 110)
        mkFindW.priority = .defaultHigh
        mkFindW.isActive = true

        markupCopyBtn.bezelStyle = .rounded
        markupCopyBtn.controlSize = .small
        markupCopyBtn.target = self
        markupCopyBtn.action = #selector(markupCopyPressed)

        let bar = NSStackView(views: [markupModeSeg, markupTOCPopup, NSView(), markupFindField, markupCopyBtn])
        bar.orientation = .horizontal
        bar.alignment = .centerY
        bar.spacing = 6
        bar.edgeInsets = NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 10)
        bar.veloAllowSplitResize()

        markupRenderedText.isEditable = false
        markupRenderedText.isSelectable = true
        markupRenderedText.drawsBackground = false
        markupRenderedText.isVerticallyResizable = true
        markupRenderedText.isHorizontallyResizable = false
        markupRenderedText.autoresizingMask = [.width]
        markupRenderedText.minSize = NSSize(width: 0, height: 0)
        markupRenderedText.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        markupRenderedText.textContainer?.widthTracksTextView = true
        markupRenderedText.textContainerInset = NSSize(width: 14, height: 12)
        markupRenderedScroll.drawsBackground = false
        markupRenderedScroll.documentView = markupRenderedText
        markupRenderedScroll.hasVerticalScroller = true

        markupRawText.isEditable = false
        markupRawText.isSelectable = true
        markupRawText.isVerticallyResizable = true
        markupRawText.isHorizontallyResizable = false
        markupRawText.autoresizingMask = [.width]
        markupRawText.minSize = NSSize(width: 0, height: 0)
        markupRawText.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        markupRawText.textContainer?.widthTracksTextView = true
        markupRawText.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        markupRawText.backgroundColor = NSColor(calibratedWhite: 0.09, alpha: 1.0)
        markupRawText.textColor = NSColor(calibratedWhite: 0.90, alpha: 1.0)
        markupRawText.textContainerInset = NSSize(width: 10, height: 10)
        markupRawScroll.documentView = markupRawText
        markupRawScroll.hasVerticalScroller = true
        markupRawScroll.isHidden = true

        let split = NSStackView(views: [markupRenderedScroll, markupRawScroll])
        split.orientation = .horizontal
        split.distribution = .fillEqually
        split.spacing = 1
        split.veloAllowSplitResize()

        let root = NSStackView(views: [bar, split])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 0
        root.translatesAutoresizingMaskIntoConstraints = false
        root.veloAllowSplitResize()
        markupContainer.addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: markupContainer.topAnchor),
            root.leadingAnchor.constraint(equalTo: markupContainer.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: markupContainer.trailingAnchor),
            root.bottomAnchor.constraint(equalTo: markupContainer.bottomAnchor),
            bar.widthAnchor.constraint(equalTo: root.widthAnchor),
            split.widthAnchor.constraint(equalTo: root.widthAnchor)
        ])
    }

    private func setupMedia() {
        playerView.controlsStyle = .inline
        playerView.showsFullScreenToggleButton = false

        speedControl.selectedSegment = 1
        speedControl.target = self
        speedControl.action = #selector(speedChanged)

        trackPopup.target = self
        trackPopup.action = #selector(trackChanged)
        trackPopup.isHidden = true

        mediaInfoLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        mediaInfoLabel.textColor = .secondaryLabelColor

        waveformView.onSeekFraction = { [weak self] frac in
            guard let self, let player = self.player, self.mediaDurationSeconds > 0 else { return }
            let target = CMTime(seconds: frac * self.mediaDurationSeconds, preferredTimescale: 600)
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        }

        let controlsBar = NSStackView(views: [speedControl, trackPopup, NSView(), mediaInfoLabel])
        controlsBar.orientation = .horizontal
        controlsBar.spacing = 8
        controlsBar.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        controlsBar.veloAllowSplitResize()

        let root = NSStackView(views: [playerView, waveformView, controlsBar])
        root.orientation = .vertical
        root.spacing = 0
        root.translatesAutoresizingMaskIntoConstraints = false
        root.veloAllowSplitResize()
        mediaContainer.addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: mediaContainer.topAnchor),
            root.leadingAnchor.constraint(equalTo: mediaContainer.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: mediaContainer.trailingAnchor),
            root.bottomAnchor.constraint(equalTo: mediaContainer.bottomAnchor),
            waveformView.heightAnchor.constraint(equalToConstant: 72)
        ])
    }

    private func setup3D() {
        sceneView.allowsCameraControl = true
        sceneView.autoenablesDefaultLighting = true
        sceneView.backgroundColor = NSColor(calibratedWhite: 0.10, alpha: 1.0)

        wireframeToggle.target = self
        wireframeToggle.action = #selector(wireframeToggled)
        lightingToggle.state = .on
        lightingToggle.target = self
        lightingToggle.action = #selector(lightingToggled)

        sceneStatsLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        sceneStatsLabel.textColor = .secondaryLabelColor

        let bar = NSStackView(views: [wireframeToggle, lightingToggle, NSView(), sceneStatsLabel])
        bar.orientation = .horizontal
        bar.spacing = 10
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        bar.veloAllowSplitResize()

        let root = NSStackView(views: [bar, sceneView])
        root.orientation = .vertical
        root.spacing = 0
        root.translatesAutoresizingMaskIntoConstraints = false
        root.veloAllowSplitResize()
        sceneContainer.addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: sceneContainer.topAnchor),
            root.leadingAnchor.constraint(equalTo: sceneContainer.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: sceneContainer.trailingAnchor),
            root.bottomAnchor.constraint(equalTo: sceneContainer.bottomAnchor)
        ])
    }

    private func showContainer(_ view: NSView) {
        for sub in contentStack.arrangedSubviews {
            contentStack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }
        contentStack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
    }

    func clear() {
        loadGeneration &+= 1
        teardownMedia()
        pdfView.document = nil
        sceneView.scene = nil
        for sub in contentStack.arrangedSubviews {
            contentStack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }
    }

    // MARK: - Loaders

    func loadPDF(url: URL) {
        loadGeneration &+= 1
        teardownMedia()
        showContainer(pdfContainer)

        let doc = PDFDocument(url: url)
        pdfView.document = doc
        let pages = doc?.pageCount ?? 0
        pdfStatusLabel.stringValue = "\(pages) page\(pages == 1 ? "" : "s")"
    }

    func loadMarkup(url: URL) {
        loadGeneration &+= 1
        teardownMedia()
        showContainer(markupContainer)

        let raw = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        markupRawText.string = raw
        markupHeadings = []
        markupTOCPopup.removeAllItems()
        markupTOCPopup.isHidden = true

        let ext = url.pathExtension.lowercased()
        if ext == "html" || ext == "htm" {
            if let data = raw.data(using: .utf8),
               let attr = try? NSAttributedString(
                   data: data,
                   options: [.documentType: NSAttributedString.DocumentType.html,
                             .characterEncoding: String.Encoding.utf8.rawValue],
                   documentAttributes: nil
               ) {
                markupRenderedText.textStorage?.setAttributedString(attr)
                return
            }
        }
        if ext == "md" || ext == "markdown" || ext == "mdx" || ext == "mdown" || ext == "mkd" || ext == "rmd" {
            let rendered = VeloMarkdownRenderer.render(
                markdown: raw,
                baseURL: url.deletingLastPathComponent(),
                maxImageWidth: 380
            )
            markupRenderedText.textStorage?.setAttributedString(rendered.attributedString)
            markupHeadings = rendered.headings
            if !rendered.headings.isEmpty {
                markupTOCPopup.addItem(withTitle: "Outline (\(rendered.headings.count))")
                for h in rendered.headings {
                    let indent = String(repeating: "  ", count: max(0, h.level - 1))
                    markupTOCPopup.addItem(withTitle: "\(indent)\(h.title)")
                }
                markupTOCPopup.isHidden = false
            }
            return
        }
        markupRenderedText.textStorage?.setAttributedString(Self.renderMarkupAttributedString(raw, ext: ext, baseURL: url.deletingLastPathComponent()))
    }

    func loadMedia(url: URL) {
        loadGeneration &+= 1
        let gen = loadGeneration
        teardownMedia()
        showContainer(mediaContainer)

        waveformView.peaks = []
        waveformView.rms = []
        waveformView.progress = 0
        speedControl.selectedSegment = 1

        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        let avPlayer = AVPlayer(playerItem: item)
        self.player = avPlayer
        playerView.player = avPlayer

        let interval = CMTime(seconds: 0.05, preferredTimescale: 600)
        timeObserverToken = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, self.mediaDurationSeconds > 0 else { return }
                self.waveformView.progress = max(0, min(1, time.seconds / self.mediaDurationSeconds))
            }
        }

        Task {
            let duration = (try? await asset.load(.duration)) ?? .zero
            let durSec = duration.seconds.isFinite ? duration.seconds : 0
            let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
            let characteristics = (try? await asset.load(.availableMediaCharacteristicsWithMediaSelectionOptions)) ?? []

            var trackTitles: [String] = []
            if let legibleChar = characteristics.first(where: { $0 == .legible || $0 == .audible }),
               let group = try? await asset.loadMediaSelectionGroup(for: legibleChar) {
                trackTitles = group.options.map(\.displayName)
            }

            let wf = await Self.extractNEONWaveform(asset: asset, buckets: 160)

            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == gen else { return }
                self.mediaDurationSeconds = durSec
                self.waveformView.peaks = wf.peaks
                self.waveformView.rms = wf.rms
                self.waveformView.peakDBFS = wf.peakDBFS
                let durFmt = String(format: "%.1fs", durSec)
                self.mediaInfoLabel.stringValue = String(format: "%@  •  %d audio track(s)  •  Peak %.1f dBFS", durFmt, audioTracks.count, wf.peakDBFS)

                self.trackPopup.removeAllItems()
                if trackTitles.isEmpty {
                    self.trackPopup.isHidden = true
                } else {
                    self.trackPopup.addItems(withTitles: trackTitles)
                    self.trackPopup.isHidden = false
                }
            }
        }
    }

    func load3DModel(url: URL) {
        loadGeneration &+= 1
        teardownMedia()
        showContainer(sceneContainer)

        let asset = MDLAsset(url: url)
        let scene = SCNScene(mdlAsset: asset)
        sceneView.scene = scene

        var vertCount = 0
        var triCount = 0
        scene.rootNode.enumerateChildNodes { node, _ in
            if let geom = node.geometry {
                if let vsrc = geom.sources(for: .vertex).first {
                    vertCount += vsrc.vectorCount
                }
                for elem in geom.elements {
                    triCount += elem.primitiveCount
                }
            }
        }

        let (bMin, bMax) = scene.rootNode.boundingBox
        let w = bMax.x - bMin.x
        let h = bMax.y - bMin.y
        let d = bMax.z - bMin.z
        sceneStatsLabel.stringValue = String(format: "%d verts  •  %d tris  •  Bounds (%.2f × %.2f × %.2f)", vertCount, triCount, w, h, d)
    }

    private func teardownMedia() {
        if let token = timeObserverToken, let p = player {
            p.removeTimeObserver(token)
        }
        timeObserverToken = nil
        player?.pause()
        player = nil
        playerView.player = nil
        mediaDurationSeconds = 0
    }

    private nonisolated static func extractNEONWaveform(asset: AVURLAsset, buckets: Int) async -> (peaks: [Float], rms: [Float], peakDBFS: Float) {
        guard let track = (try? await asset.loadTracks(withMediaType: .audio))?.first,
              let reader = try? AVAssetReader(asset: asset) else {
            return ([], [], -120.0)
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: 16000
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        guard reader.canAdd(output) else { return ([], [], -120.0) }
        reader.add(output)
        guard reader.startReading() else { return ([], [], -120.0) }

        var samples: [Float] = []
        let maxSamples = 16000 * 120 /* Cap at 2 min @ 16kHz (~7.6 MB) */
        while reader.status == .reading && samples.count < maxSamples {
            guard let sb = output.copyNextSampleBuffer() else { break }
            if let block = CMSampleBufferGetDataBuffer(sb) {
                let len = CMBlockBufferGetDataLength(block)
                let floatCount = len / MemoryLayout<Float>.stride
                var tmp = [Float](repeating: 0, count: floatCount)
                tmp.withUnsafeMutableBytes { ptr in
                    if let base = ptr.baseAddress {
                        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: len, destination: base)
                    }
                }
                samples.append(contentsOf: tmp)
            }
            CMSampleBufferInvalidate(sb)
        }
        reader.cancelReading()

        var wf = VeloWaveformData()
        let rc = samples.withUnsafeBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return -1 }
            return velo_waveform_compute_pcm(base, samples.count, buckets, &wf)
        }
        defer { velo_waveform_free(&wf) }

        guard rc == 0, let p = wf.peaks, let r = wf.rms else {
            return ([], [], -120.0)
        }
        let peaks = Array(UnsafeBufferPointer(start: p, count: wf.bucket_count))
        let rms = Array(UnsafeBufferPointer(start: r, count: wf.bucket_count))
        return (peaks, rms, wf.peak_dbfs)
    }

    static func renderMarkupAttributedString(_ raw: String, ext: String, baseURL: URL? = nil) -> NSAttributedString {
        if ext == "md" || ext == "markdown" || ext == "mdx" || ext == "mdown" || ext == "mkd" || ext == "rmd" {
            return VeloMarkdownRenderer.render(markdown: raw, baseURL: baseURL).attributedString
        }

        // Org / LaTeX / fallback clean formatting
        let out = NSMutableAttributedString(
            string: raw,
            attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]
        )
        let ns = raw as NSString
        let full = NSRange(location: 0, length: ns.length)
        let patterns: [(String, NSFont, NSColor)] = [
            ("^(?:\\*+|#{1,6})\\s+.*$", .boldSystemFont(ofSize: 16), .systemBlue),
            ("\\\\(?:section|subsection|chapter)\\*?\\{[^}]+\\}", .boldSystemFont(ofSize: 16), .systemBlue),
            ("`[^`]+`|~[^~]+~", .monospacedSystemFont(ofSize: 12, weight: .regular), .systemTeal)
        ]
        for (pat, font, color) in patterns {
            if let rx = try? NSRegularExpression(pattern: pat, options: .anchorsMatchLines) {
                rx.enumerateMatches(in: raw, options: [], range: full) { m, _, _ in
                    if let r = m?.range {
                        out.addAttributes([.font: font, .foregroundColor: color], range: r)
                    }
                }
            }
        }
        return out
    }

    // MARK: - Actions

    @objc private func togglePDFSidebar() {
        let collapsed = (pdfThumbWidthConstraint?.constant ?? 0) == 0
        pdfThumbWidthConstraint?.constant = collapsed ? 120 : 0
    }

    @objc private func rotatePDFPressed() {
        guard let page = pdfView.currentPage else { return }
        page.rotation = (page.rotation + 90) % 360
        pdfView.layoutDocumentView()
    }

    @objc private func pdfZoomIn() { pdfView.zoomIn(nil) }
    @objc private func pdfZoomOut() { pdfView.zoomOut(nil) }

    @objc private func pdfFindAction() {
        guard let doc = pdfView.document else { return }
        let q = pdfFindField.stringValue
        guard !q.isEmpty else {
            pdfFindMatches.removeAll()
            pdfStatusLabel.stringValue = "\(doc.pageCount) pages"
            return
        }
        pdfFindMatches = doc.findString(q, withOptions: .caseInsensitive)
        pdfFindIndex = 0
        if let first = pdfFindMatches.first {
            pdfView.setCurrentSelection(first, animate: true)
            pdfView.scrollSelectionToVisible(nil)
            pdfStatusLabel.stringValue = "1 / \(pdfFindMatches.count)"
        } else {
            pdfStatusLabel.stringValue = "0 matches"
        }
    }

    @objc private func pdfFindNext() {
        guard !pdfFindMatches.isEmpty else { return }
        pdfFindIndex = (pdfFindIndex + 1) % pdfFindMatches.count
        let sel = pdfFindMatches[pdfFindIndex]
        pdfView.setCurrentSelection(sel, animate: true)
        pdfView.scrollSelectionToVisible(nil)
        pdfStatusLabel.stringValue = "\(pdfFindIndex + 1) / \(pdfFindMatches.count)"
    }

    @objc private func markupModeChanged() {
        switch markupModeSeg.selectedSegment {
        case 0:
            markupRenderedScroll.isHidden = false
            markupRawScroll.isHidden = true
        case 1:
            markupRenderedScroll.isHidden = false
            markupRawScroll.isHidden = false
        default:
            markupRenderedScroll.isHidden = true
            markupRawScroll.isHidden = false
        }
    }

    @objc private func markupTOCSelected() {
        let idx = markupTOCPopup.indexOfSelectedItem - 1
        guard idx >= 0, idx < markupHeadings.count else { return }
        let off = markupHeadings[idx].utf16Offset
        let maxLen = markupRenderedText.textStorage?.length ?? 0
        guard off < maxLen else { return }
        let range = NSRange(location: off, length: min(1, maxLen - off))
        markupRenderedText.scrollRangeToVisible(range)
        markupRenderedText.showFindIndicator(for: range)
    }

    @objc private func markupFindAction() {
        let q = markupFindField.stringValue
        guard !q.isEmpty else { return }
        let activeText = (markupModeSeg.selectedSegment == 2) ? markupRawText : markupRenderedText
        let content = activeText.string as NSString
        let curEnd = activeText.selectedRange().location + activeText.selectedRange().length
        var found = content.range(of: q, options: [.caseInsensitive], range: NSRange(location: min(curEnd, content.length), length: max(0, content.length - min(curEnd, content.length))))
        if found.location == NSNotFound {
            found = content.range(of: q, options: [.caseInsensitive])
        }
        if found.location != NSNotFound {
            activeText.setSelectedRange(found)
            activeText.scrollRangeToVisible(found)
            activeText.showFindIndicator(for: found)
        }
    }

    @objc private func markupCopyPressed() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markupRawText.string, forType: .string)
    }

    @objc private func speedChanged() {
        let rates: [Float] = [0.5, 1.0, 1.5, 2.0, 3.0]
        let idx = max(0, min(rates.count - 1, speedControl.selectedSegment))
        player?.rate = rates[idx]
    }

    @objc private func trackChanged() {
        guard let item = player?.currentItem, let idx = trackPopup.indexOfSelectedItem as Int?, idx >= 0 else { return }
        let asset = item.asset
        Task {
            let chars = (try? await asset.load(.availableMediaCharacteristicsWithMediaSelectionOptions)) ?? []
            if let ch = chars.first(where: { $0 == .legible || $0 == .audible }),
               let group = try? await asset.loadMediaSelectionGroup(for: ch),
               idx < group.options.count {
                let opt = group.options[idx]
                await MainActor.run {
                    item.select(opt, in: group)
                }
            }
        }
    }

    @objc private func wireframeToggled() {
        if wireframeToggle.state == .on {
            sceneView.debugOptions.insert(.showWireframe)
        } else {
            sceneView.debugOptions.remove(.showWireframe)
        }
    }

    @objc private func lightingToggled() {
        sceneView.autoenablesDefaultLighting = lightingToggle.state == .on
    }
}
