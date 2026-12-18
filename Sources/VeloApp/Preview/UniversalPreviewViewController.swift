import AppKit
import CVeloCore
import os
import QuickLookUI
import UniformTypeIdentifiers
import VeloCoreSwift

private final class VeloStatusCardView: NSView {
    private let iconLabel = NSTextField(labelWithString: "")
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let actionButton = NSButton(title: "", target: nil, action: nil)
    private var actionHandler: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI() {
        iconLabel.font = .systemFont(ofSize: 40)
        iconLabel.alignment = .center

        titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        titleLabel.alignment = .center

        detailLabel.font = .systemFont(ofSize: 12.5)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.alignment = .center
        detailLabel.maximumNumberOfLines = 4

        actionButton.bezelStyle = .rounded
        actionButton.target = self
        actionButton.action = #selector(buttonPressed)
        actionButton.isHidden = true

        let stack = NSStackView(views: [iconLabel, titleLabel, detailLabel, actionButton])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.veloAllowSplitResize()
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48)
        ])
    }

    func configure(icon: String, title: String, detail: String, buttonTitle: String? = nil, action: (() -> Void)? = nil) {
        iconLabel.stringValue = icon
        titleLabel.stringValue = title
        detailLabel.stringValue = detail
        actionHandler = action
        if let buttonTitle {
            actionButton.title = buttonTitle
            actionButton.isHidden = false
        } else {
            actionButton.isHidden = true
        }
    }

    @objc private func buttonPressed() {
        actionHandler?()
    }
}

@MainActor
public final class UniversalPreviewViewController: NSViewController {
    public var onToggleZenMaximize: (() -> Void)?
    public var onRequestDownloadDataless: ((URL) -> Void)?
    public var onOpenInEditor: ((URL) -> Void)?
    public var onNavigateToSubdirectory: ((URL) -> Void)?

    private enum RenderMode: Int {
        case native = 0
        case hex = 1
        case quickLook = 2
    }

    private let generationLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private var currentURL: URL?
    private var currentKind: VeloFileKind = VELO_KIND_UNKNOWN
    private var currentTask: Task<Void, Never>?
    private var qlWatchdogWorkItem: DispatchWorkItem?

    // Header chrome
    private let fileIconView = NSImageView()
    private let fileNameLabel = NSTextField(labelWithString: "No Selection")
    private let fileMetaLabel = NSTextField(labelWithString: "")
    private let modeSegment = NSSegmentedControl(labels: ["Native", "Hex", "QuickLook"], trackingMode: .selectOne, target: nil, action: nil)
    private let openEditorBtn = NSButton(title: "Open in Editor", target: nil, action: nil)
    private let zenBtn = NSButton(title: "Zen", target: nil, action: nil)
    private let contentHost = NSView()

    // Specialized preview panes
    private lazy var imageView = MetalImagePreviewView(frame: .zero)
    private lazy var codeLogView = CodeLogPreviewView(frame: .zero)
    private lazy var tabularView = TabularSQLitePreviewView(frame: .zero)
    private lazy var docMedia3DView = DocumentMedia3DPreviewView(frame: .zero)
    private lazy var inspectorView = ArchiveMachOFontCertHexPreviewView(frame: .zero)
    private lazy var dirDashboardView = DirectoryDashboardPreviewView(frame: .zero)
    private lazy var statusCardView = VeloStatusCardView(frame: .zero)
    private lazy var quickLookContainer = NSView(frame: .zero)
    private var qlPreviewView: QLPreviewView?

    private weak var activeHostedView: NSView?

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 520))
        root.wantsLayer = true
        self.view = root
        setupLayout(in: root)
    }

    private func setupLayout(in root: NSView) {
        fileIconView.imageScaling = .scaleProportionallyDown
        fileIconView.widthAnchor.constraint(equalToConstant: 24).isActive = true
        fileIconView.heightAnchor.constraint(equalToConstant: 24).isActive = true

        fileNameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        fileNameLabel.lineBreakMode = .byTruncatingMiddle
        fileNameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        fileMetaLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        fileMetaLabel.textColor = .secondaryLabelColor
        fileMetaLabel.lineBreakMode = .byTruncatingTail
        fileMetaLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let titleStack = NSStackView(views: [fileNameLabel, fileMetaLabel])
        titleStack.orientation = .vertical
        titleStack.alignment = .leading
        titleStack.spacing = 1
        titleStack.veloAllowSplitResize()

        modeSegment.selectedSegment = 0
        modeSegment.controlSize = .small
        modeSegment.target = self
        modeSegment.action = #selector(modeSegmentChanged)

        openEditorBtn.bezelStyle = .rounded
        openEditorBtn.controlSize = .small
        openEditorBtn.title = "Open"
        openEditorBtn.target = self
        openEditorBtn.action = #selector(openInEditorPressed)

        zenBtn.bezelStyle = .rounded
        zenBtn.controlSize = .small
        zenBtn.target = self
        zenBtn.action = #selector(zenPressed)

        let headerBar = NSStackView(views: [fileIconView, titleStack, NSView(), modeSegment, openEditorBtn, zenBtn])
        headerBar.orientation = .horizontal
        headerBar.alignment = .centerY
        headerBar.spacing = 6
        headerBar.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        headerBar.veloAllowSplitResize()

        headerBar.translatesAutoresizingMaskIntoConstraints = false

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false

        contentHost.translatesAutoresizingMaskIntoConstraints = false

        dirDashboardView.onNavigateToSubdirectory = { [weak self] subURL in
            self?.onNavigateToSubdirectory?(subURL)
        }

        root.addSubview(headerBar)
        root.addSubview(divider)
        root.addSubview(contentHost)

        NSLayoutConstraint.activate([
            headerBar.topAnchor.constraint(equalTo: root.topAnchor),
            headerBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            headerBar.heightAnchor.constraint(equalToConstant: 42),

            divider.topAnchor.constraint(equalTo: headerBar.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            contentHost.topAnchor.constraint(equalTo: divider.bottomAnchor),
            contentHost.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            contentHost.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            contentHost.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        showEmptyCard()
    }

    // MARK: - Public Interface

    private var pendingHighlightLine: UInt64?

    public func preview(url: URL, arenaHandle: VeloArenaHandle?, nodeID: UInt32, highlightLine: UInt64? = nil) {
        self.pendingHighlightLine = highlightLine
        preview(url: url, arena: arenaHandle?.rawPointer, nodeID: nodeID)
    }

    public func preview(url: URL, arena: OpaquePointer?, nodeID: UInt32) {
        _ = view
        let gen = bumpGeneration()
        currentTask?.cancel()
        cancelQuickLookWatchdog()
        currentURL = url

        fileNameLabel.stringValue = url.lastPathComponent
        fileIconView.image = NSWorkspace.shared.icon(forFile: url.path)
        modeSegment.selectedSegment = RenderMode.native.rawValue

        // Instant <1ms metadata seed from VeloArena if provided
        if let arena, nodeID != VELO_NODE_INVALID {
            var nodeView = VeloNodeView()
            if velo_arena_get_node(arena, nodeID, &nodeView) {
                let sz = ByteCountFormatter.string(fromByteCount: Int64(nodeView.logical_bytes), countStyle: .file)
                fileMetaLabel.stringValue = "\(sz)  •  Node #\(nodeID)"
            }
        } else {
            fileMetaLabel.stringValue = url.path
        }

        let path = url.path
        VeloBackgroundQueues.preview.async { [weak self] in
            guard let self else { return }
            if self.currentGeneration() != gen { return }

            var err: Int32 = 0
            var size: UInt64 = 0
            var flags: UInt32 = 0
            var mode: mode_t = 0
            let kind = path.withCString { cPath in
                velo_stat_classify(cPath, &err, &size, &flags, &mode)
            }

            if self.currentGeneration() != gen { return }

            Task { @MainActor [weak self] in
                guard let self, self.currentGeneration() == gen else { return }
                self.currentKind = kind
                self.dispatchPreview(url: url, kind: kind, err: err, size: size, flags: flags, mode: mode, generation: gen)
            }
        }
    }

    public func clear() {
        _ = bumpGeneration()
        currentTask?.cancel()
        currentTask = nil
        cancelQuickLookWatchdog()
        currentURL = nil
        currentKind = VELO_KIND_UNKNOWN
        fileNameLabel.stringValue = "No Selection"
        fileMetaLabel.stringValue = ""
        fileIconView.image = nil

        imageView.clear()
        codeLogView.clear()
        tabularView.clear()
        docMedia3DView.clear()
        inspectorView.clear()
        dirDashboardView.clear()
        qlPreviewView?.previewItem = nil
        showEmptyCard()
    }

    public func toggleZenMaximize() {
        onToggleZenMaximize?()
    }

    // MARK: - Generation Helpers

    private nonisolated func bumpGeneration() -> UInt64 {
        generationLock.withLock { g in
            g &+= 1
            return g
        }
    }

    private nonisolated func currentGeneration() -> UInt64 {
        generationLock.withLock { $0 }
    }

    // MARK: - Routing

    private func dispatchPreview(
        url: URL,
        kind: VeloFileKind,
        err: Int32,
        size: UInt64,
        flags: UInt32,
        mode: mode_t,
        generation: UInt64
    ) {
        guard currentGeneration() == generation else { return }
        let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
        let kindTag = (kind == VELO_KIND_DIRECTORY) ? "Folder" : (url.pathExtension.isEmpty ? "File" : url.pathExtension.uppercased())
        fileMetaLabel.stringValue = "\(sizeStr)  •  \(kindTag)"

        // Critical safety gates BEFORE any file open() or previewer invocation
        switch kind {
        case VELO_KIND_CLOUD_DATALESS:
            modeSegment.isEnabled = false
            hostView(statusCardView)
            statusCardView.configure(
                icon: "☁️",
                title: "Cloud Dataless File (Not Materialized)",
                detail: "This iCloud / FileProvider item is dehydrated (\(sizeStr)). VeloFS never triggers implicit downloads during cursor scrubbing.",
                buttonTitle: "Materialize / Download"
            ) { [weak self] in
                self?.onRequestDownloadDataless?(url)
            }
            return

        case VELO_KIND_SPECIAL_DEVICE:
            modeSegment.isEnabled = false
            hostView(statusCardView)
            let devKind: String
            let ftype = mode & S_IFMT
            if ftype == S_IFIFO { devKind = "Named Pipe (FIFO)" }
            else if ftype == S_IFCHR { devKind = "Character Device" }
            else if ftype == S_IFBLK { devKind = "Block Device" }
            else if ftype == S_IFSOCK { devKind = "UNIX Domain Socket" }
            else { devKind = "Special Device" }
            statusCardView.configure(
                icon: "⚙️",
                title: devKind,
                detail: "Special filesystem nodes are never opened during preview to prevent blocking I/O or device side effects.\nMode: \(String(format: "0%o", mode & 0o7777))"
            )
            return

        case VELO_KIND_PERMISSION_DENIED:
            modeSegment.isEnabled = false
            hostView(statusCardView)
            statusCardView.configure(
                icon: "🔒",
                title: "Permission Denied",
                detail: "macOS denied read access (errno \(err)). Grant Full Disk Access in System Settings > Privacy & Security or adjust permissions with chmod.",
                buttonTitle: "Open Privacy Settings"
            ) {
                if let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                    NSWorkspace.shared.open(settingsURL)
                }
            }
            return

        case VELO_KIND_NOT_FOUND:
            modeSegment.isEnabled = false
            hostView(statusCardView)
            statusCardView.configure(
                icon: "❓",
                title: "Item Not Found",
                detail: "The path no longer exists on disk (errno \(err))."
            )
            return

        case VELO_KIND_SYMLINK:
            if (flags & UInt32(VELO_FLAG_BROKEN_LINK.rawValue)) != 0 {
                modeSegment.isEnabled = false
                hostView(statusCardView)
                statusCardView.configure(
                    icon: "⛓️‍💥",
                    title: "Broken Symbolic Link",
                    detail: "The symlink target could not be resolved."
                )
                return
            }
            break

        default:
            break
        }

        modeSegment.isEnabled = true

        if kind == VELO_KIND_DIRECTORY {
            if url.pathExtension.lowercased() == "app" {
                hostView(inspectorView)
                inspectorView.loadMachOOrApp(url: url)
            } else {
                hostView(dirDashboardView)
                dirDashboardView.load(url: url)
            }
            return
        }

        // Route regular files (or resolved symlinks) by extension + UTType + magic
        routeRegularFile(url: url, generation: generation)
    }

    private func routeRegularFile(url: URL, generation: UInt64) {
        let ext = url.pathExtension.lowercased()

        // 1. Images (Metal EDR/HDR renderer)
        let imageExts: Set<String> = [
            "png", "jpg", "jpeg", "webp", "avif", "heic", "heif", "tiff", "tif",
            "gif", "apng", "svg", "svgz", "psd", "exr", "hdr", "dng", "cr2", "cr3",
            "nef", "arw", "raf", "orf", "rw2", "bmp", "ico", "icns"
        ]
        if imageExts.contains(ext) {
            hostView(imageView)
            imageView.load(url: url)
            return
        }

        // 2. Tabular / SQLite / Parquet
        if ext == "csv" || ext == "tsv" {
            hostView(tabularView)
            tabularView.loadCSV(url: url, isJSONL: false)
            return
        }
        if ext == "jsonl" || ext == "ndjson" {
            hostView(tabularView)
            tabularView.loadCSV(url: url, isJSONL: true)
            return
        }
        if ext == "parquet" {
            hostView(tabularView)
            tabularView.loadParquet(url: url)
            return
        }
        if ext == "sqlite" || ext == "sqlite3" || ext == "db" {
            hostView(tabularView)
            tabularView.loadSQLite(url: url)
            return
        }

        // 3. PDF
        if ext == "pdf" {
            hostView(docMedia3DView)
            docMedia3DView.loadPDF(url: url)
            return
        }

        // 4. Rich Markup
        if ext == "md" || ext == "markdown" || ext == "mdx" || ext == "mdown" || ext == "mkd" || ext == "rmd" || ext == "org" || ext == "tex" || ext == "latex" || ext == "html" || ext == "htm" {
            hostView(docMedia3DView)
            docMedia3DView.loadMarkup(url: url)
            return
        }

        // 5. Audio / Video (AVFoundation + NEON Waveform)
        let mediaExts: Set<String> = [
            "mp3", "m4a", "aac", "wav", "aiff", "aif", "flac", "ogg", "opus", "caf",
            "mp4", "mov", "m4v", "mkv", "webm", "avi", "ts", "m2ts"
        ]
        if mediaExts.contains(ext) {
            hostView(docMedia3DView)
            docMedia3DView.loadMedia(url: url)
            return
        }

        // 6. 3D Models
        let modelExts: Set<String> = ["usdz", "usda", "usdc", "obj", "stl", "ply", "dae", "glb", "gltf"]
        if modelExts.contains(ext) {
            hostView(docMedia3DView)
            docMedia3DView.load3DModel(url: url)
            return
        }

        // 7. Archives / PKG / DMG
        let archiveExts: Set<String> = ["zip", "whl", "jar", "apk", "ipa", "tar", "gz", "tgz", "bz2", "tbz2", "pkg", "xar", "dmg"]
        if archiveExts.contains(ext) {
            hostView(inspectorView)
            inspectorView.loadArchive(url: url)
            return
        }

        // 8. Fonts
        let fontExts: Set<String> = ["ttf", "otf", "woff", "woff2", "ttc", "dfont"]
        if fontExts.contains(ext) {
            hostView(inspectorView)
            inspectorView.loadFont(url: url)
            return
        }

        // 9. Certificates / Keys
        let certExts: Set<String> = ["cer", "crt", "der", "pem", "p12", "pfx", "key"]
        if certExts.contains(ext) {
            hostView(inspectorView)
            inspectorView.loadCertificateOrKey(url: url)
            return
        }

        // 10. Mach-O / dylib / bundle executable
        if ext == "dylib" || ext == "so" || ext == "o" {
            hostView(inspectorView)
            inspectorView.loadMachOOrApp(url: url)
            return
        }

        // 11. Known text/code extensions or magic-probe via bounded mmap
        let codeExts: Set<String> = [
            "swift", "c", "h", "cpp", "cc", "cxx", "hpp", "m", "mm", "metal",
            "rs", "zig", "py", "pyi", "js", "jsx", "ts", "tsx", "mjs", "cjs",
            "go", "sql", "sh", "zsh", "bash", "fish", "json", "yml", "yaml",
            "toml", "plist", "entitlements", "xml", "txt", "log", "conf", "ini", "env"
        ]
        if codeExts.contains(ext) || url.lastPathComponent.lowercased() == "makefile" {
            hostView(codeLogView)
            codeLogView.load(url: url, highlightLine: pendingHighlightLine)
            return
        }

        // Fallback magic probe via bounded mmap (never loads >4MB)
        let path = url.path
        Task.detached(priority: .userInitiated) { [weak self] in
            var win = VeloTextWindow()
            let rc = path.withCString { velo_text_open_window($0, 0, 4096, 16, &win) }
            let isBinary = win.is_binary
            let magic = withUnsafeBytes(of: win.magic_desc) { raw in
                String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
            }
            velo_text_window_free(&win)

            await MainActor.run { [weak self] in
                guard let self, self.currentGeneration() == generation else { return }
                if rc == 0 && magic.contains("Mach-O") {
                    self.hostView(self.inspectorView)
                    self.inspectorView.loadMachOOrApp(url: url)
                } else if rc == 0 && magic.contains("SQLite") {
                    self.hostView(self.tabularView)
                    self.tabularView.loadSQLite(url: url)
                } else if rc == 0 && magic.contains("Parquet") {
                    self.hostView(self.tabularView)
                    self.tabularView.loadParquet(url: url)
                } else if rc == 0 && !isBinary {
                    self.hostView(self.codeLogView)
                    self.codeLogView.load(url: url, highlightLine: self.pendingHighlightLine)
                } else {
                    self.hostView(self.inspectorView)
                    self.inspectorView.loadHex(url: url)
                }
            }
        }
    }

    // MARK: - View Hosting & QuickLook Watchdog

    private func hostView(_ target: NSView) {
        if activeHostedView === target { return }
        activeHostedView?.removeFromSuperview()
        target.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(target)
        NSLayoutConstraint.activate([
            target.topAnchor.constraint(equalTo: contentHost.topAnchor),
            target.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            target.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            target.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor)
        ])
        activeHostedView = target
    }

    private func showEmptyCard() {
        hostView(statusCardView)
        statusCardView.configure(
            icon: "⚡",
            title: "VeloFS Universal Preview",
            detail: "Select any file or directory to preview instantaneously with zero-copy mmap, Metal EDR, or native inspectors."
        )
    }

    private func showQuickLookWithWatchdog(url: URL) {
        cancelQuickLookWatchdog()
        guard currentKind != VELO_KIND_CLOUD_DATALESS,
              currentKind != VELO_KIND_SPECIAL_DEVICE,
              currentKind != VELO_KIND_PERMISSION_DENIED else {
            return
        }

        if qlPreviewView == nil {
            let ql = QLPreviewView(frame: .zero, style: .normal)
            ql?.autostarts = true
            ql?.translatesAutoresizingMaskIntoConstraints = false
            if let ql {
                quickLookContainer.addSubview(ql)
                NSLayoutConstraint.activate([
                    ql.topAnchor.constraint(equalTo: quickLookContainer.topAnchor),
                    ql.leadingAnchor.constraint(equalTo: quickLookContainer.leadingAnchor),
                    ql.trailingAnchor.constraint(equalTo: quickLookContainer.trailingAnchor),
                    ql.bottomAnchor.constraint(equalTo: quickLookContainer.bottomAnchor)
                ])
                qlPreviewView = ql
            }
        }

        hostView(quickLookContainer)
        let gen = currentGeneration()
        qlPreviewView?.previewItem = url as NSURL

        // Watchdog guard: if QuickLook generator stalls > 3.0s, cancel cleanly and fall back
        let watchdog = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.currentGeneration() == gen,
                      self.modeSegment.selectedSegment == RenderMode.quickLook.rawValue,
                      let ql = self.qlPreviewView,
                      ql.previewItem != nil else { return }
                // If QLPreviewView has not produced any subviews/layer content or is stuck, keep user safe with fallback option
                if ql.subviews.isEmpty {
                    ql.previewItem = nil
                    self.hostView(self.statusCardView)
                    self.statusCardView.configure(
                        icon: "⏱️",
                        title: "QuickLook Timed Out",
                        detail: "macOS QuickLook extension did not respond within 3 seconds. Switch back to Native or Hex mode.",
                        buttonTitle: "Switch to Hex"
                    ) { [weak self] in
                        self?.modeSegment.selectedSegment = RenderMode.hex.rawValue
                        self?.modeSegmentChanged()
                    }
                }
            }
        }
        qlWatchdogWorkItem = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: watchdog)
    }

    private func cancelQuickLookWatchdog() {
        qlWatchdogWorkItem?.cancel()
        qlWatchdogWorkItem = nil
    }

    // MARK: - Actions

    @objc private func modeSegmentChanged() {
        cancelQuickLookWatchdog()
        guard let url = currentURL else { return }
        switch RenderMode(rawValue: modeSegment.selectedSegment) ?? .native {
        case .native:
            qlPreviewView?.previewItem = nil
            dispatchPreview(url: url, kind: currentKind, err: 0, size: 0, flags: 0, mode: 0, generation: currentGeneration())
        case .hex:
            qlPreviewView?.previewItem = nil
            if currentKind == VELO_KIND_REGULAR || currentKind == VELO_KIND_SYMLINK {
                hostView(inspectorView)
                inspectorView.loadHex(url: url)
            }
        case .quickLook:
            showQuickLookWithWatchdog(url: url)
        }
    }

    @objc private func openInEditorPressed() {
        guard let url = currentURL else { return }
        onOpenInEditor?(url)
    }

    @objc private func zenPressed() {
        toggleZenMaximize()
    }
}
