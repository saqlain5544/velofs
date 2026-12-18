import AppKit
import CoreText
import CryptoKit
import CVeloCore
import Security

private final class VeloArchiveNode: NSObject {
    let name: String
    let fullPath: String
    let uncompressedSize: UInt64
    let compressedSize: UInt64
    let isDir: Bool
    var children: [VeloArchiveNode] = []

    init(name: String, fullPath: String, uncompressedSize: UInt64, compressedSize: UInt64, isDir: Bool) {
        self.name = name
        self.fullPath = fullPath
        self.uncompressedSize = uncompressedSize
        self.compressedSize = compressedSize
        self.isDir = isDir
    }
}

private final class VeloArchivePromiseDelegate: NSObject, NSFilePromiseProviderDelegate {
    let archivePath: String
    let entryPath: String

    init(archivePath: String, entryPath: String) {
        self.archivePath = archivePath
        self.entryPath = entryPath
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        URL(fileURLWithPath: entryPath).lastPathComponent
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping @Sendable (Error?) -> Void
    ) {
        let arch = archivePath
        let entry = entryPath
        DispatchQueue.global(qos: .userInitiated).async {
            var ptr: UnsafeMutablePointer<UInt8>?
            var len: Int = 0
            let rc = arch.withCString { cArch in
                entry.withCString { cEntry in
                    velo_archive_extract_entry_mem(cArch, cEntry, 64 * 1024 * 1024, &ptr, &len)
                }
            }
            defer { if let ptr { free(ptr) } }

            if rc == 0, let ptr {
                let data = Data(bytes: ptr, count: len)
                do {
                    try data.write(to: url)
                    completionHandler(nil)
                } catch {
                    completionHandler(error)
                }
            } else {
                completionHandler(NSError(domain: "VeloArchive", code: Int(rc)))
            }
        }
    }
}

private final class VeloFontGlyphGridView: NSView {
    var ctFont: CTFont? { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    private var glyphCount: Int = 0

    func updateFont(_ font: CTFont?) {
        self.ctFont = font
        self.glyphCount = font.map { min(256, CTFontGetGlyphCount($0)) } ?? 0
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        let cols = 16
        let rows = max(1, (glyphCount + cols - 1) / cols)
        return NSSize(width: CGFloat(cols) * 32.0, height: CGFloat(rows) * 32.0 + 8.0)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, let font = ctFont else { return }
        ctx.setFillColor(NSColor(calibratedWhite: 0.11, alpha: 1.0).cgColor)
        ctx.fill(bounds)

        let cellSize: CGFloat = 32.0
        let cols = max(1, Int(bounds.width / cellSize))
        ctx.setFillColor(NSColor.labelColor.cgColor)

        for g in 0..<glyphCount {
            let row = g / cols
            let col = g % cols
            let x = CGFloat(col) * cellSize + 8.0
            let y = bounds.height - CGFloat(row + 1) * cellSize + 8.0
            var glyph = CGGlyph(g)
            var pos = CGPoint(x: x, y: y)
            ctx.setStrokeColor(NSColor.separatorColor.withAlphaComponent(0.25).cgColor)
            ctx.stroke(CGRect(x: CGFloat(col) * cellSize, y: bounds.height - CGFloat(row + 1) * cellSize, width: cellSize, height: cellSize))
            CTFontDrawGlyphs(font, &glyph, &pos, 1, ctx)
        }
    }
}

@MainActor
final class ArchiveMachOFontCertHexPreviewView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let rootStack = NSStackView()

    // Archive UI
    private let archiveContainer = NSView()
    private let archiveBanner = NSTextField(labelWithString: "")
    private let archiveSafetyBanner = NSTextField(labelWithString: "")
    private let archiveOutline = NSOutlineView()
    private let archiveSubPreviewText = NSTextView()
    private let archiveSubPreviewImage = NSImageView()
    private var archiveRoots: [VeloArchiveNode] = []
    private var currentArchivePath: String = ""
    private var activePromiseDelegates: [VeloArchivePromiseDelegate] = []

    // Mach-O UI
    private let machoContainer = NSView()
    private let machoTextView = NSTextView()

    // Font UI
    private let fontContainer = NSView()
    private let fontHeaderLabel = NSTextField(labelWithString: "")
    private let fontWaterfallText = NSTextView()
    private let fontGlyphView = VeloFontGlyphGridView()
    private let fontAxesStack = NSStackView()
    private var currentFontURL: URL?
    private var variationSliders: [(tag: Int, slider: NSSlider)] = []

    // Cert UI
    private let certContainer = NSView()
    private let certTextView = NSTextView()

    // Hex + Endianness + Strings UI
    private let hexContainer = NSView()
    private let hexModeSeg = NSSegmentedControl(labels: ["Hex + ASCII", "Strings"], trackingMode: .selectOne, target: nil, action: nil)
    private let hexInfoLabel = NSTextField(labelWithString: "")
    private let hexTableScroll = NSScrollView()
    private let hexTableView = NSTableView()
    private let endianLabel = NSTextField(labelWithString: "")
    private let stringsScroll = NSScrollView()
    private let stringsTextView = NSTextView()
    private let stringsSearchField = NSSearchField()
    private var hexFilePath: String = ""
    private var hexFileSize: UInt64 = 0
    private var allExtractedStrings: [String] = []

    private var loadGeneration: UInt64 = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI() {
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 0
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        rootStack.veloAllowSplitResize()
        addSubview(rootStack)
        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: topAnchor),
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            rootStack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        setupArchiveUI()
        setupMachOUI()
        setupFontUI()
        setupCertUI()
        setupHexUI()
    }

    private func configureScrollableTextView(_ tv: NSTextView) {
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainer?.widthTracksTextView = true
    }

    private func setupArchiveUI() {
        archiveBanner.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        archiveBanner.lineBreakMode = .byTruncatingTail
        archiveBanner.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        archiveSafetyBanner.font = .systemFont(ofSize: 11, weight: .bold)
        archiveSafetyBanner.textColor = .systemRed
        archiveSafetyBanner.backgroundColor = NSColor.systemRed.withAlphaComponent(0.15)
        archiveSafetyBanner.drawsBackground = true
        archiveSafetyBanner.isHidden = true

        let nameCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Name"))
        nameCol.title = "Entry"
        nameCol.width = 180
        let sizeCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Size"))
        sizeCol.title = "Size"
        sizeCol.width = 74
        let compCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Comp"))
        compCol.title = "Comp"
        compCol.width = 74
        archiveOutline.addTableColumn(nameCol)
        archiveOutline.addTableColumn(sizeCol)
        archiveOutline.addTableColumn(compCol)
        archiveOutline.outlineTableColumn = nameCol
        archiveOutline.dataSource = self
        archiveOutline.delegate = self
        archiveOutline.usesAlternatingRowBackgroundColors = true
        archiveOutline.setDraggingSourceOperationMask(.copy, forLocal: false)

        let treeScroll = NSScrollView()
        treeScroll.documentView = archiveOutline
        treeScroll.hasVerticalScroller = true

        archiveSubPreviewText.isEditable = false
        archiveSubPreviewText.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        archiveSubPreviewText.backgroundColor = NSColor(calibratedWhite: 0.09, alpha: 1.0)
        archiveSubPreviewText.textColor = NSColor(calibratedWhite: 0.90, alpha: 1.0)
        configureScrollableTextView(archiveSubPreviewText)
        let subTextScroll = NSScrollView()
        subTextScroll.documentView = archiveSubPreviewText
        subTextScroll.hasVerticalScroller = true

        archiveSubPreviewImage.imageScaling = .scaleProportionallyDown
        archiveSubPreviewImage.isHidden = true

        let subPane = NSStackView(views: [subTextScroll, archiveSubPreviewImage])
        subPane.orientation = .vertical
        subPane.alignment = .leading
        subPane.spacing = 0
        subPane.veloAllowSplitResize()

        let split = NSStackView(views: [treeScroll, subPane])
        split.orientation = .horizontal
        split.distribution = .fillEqually
        split.spacing = 1
        split.veloAllowSplitResize()

        let top = NSStackView(views: [archiveBanner, archiveSafetyBanner])
        top.orientation = .vertical
        top.alignment = .leading
        top.spacing = 4
        top.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        top.veloAllowSplitResize()

        let stack = NSStackView(views: [top, split])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.veloAllowSplitResize()
        archiveContainer.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: archiveContainer.topAnchor),
            stack.leadingAnchor.constraint(equalTo: archiveContainer.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: archiveContainer.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: archiveContainer.bottomAnchor),
            top.widthAnchor.constraint(equalTo: stack.widthAnchor),
            archiveBanner.widthAnchor.constraint(lessThanOrEqualTo: top.widthAnchor, constant: -20),
            split.widthAnchor.constraint(equalTo: stack.widthAnchor),
            subTextScroll.widthAnchor.constraint(equalTo: subPane.widthAnchor)
        ])
    }

    private func setupMachOUI() {
        machoTextView.isEditable = false
        machoTextView.isSelectable = true
        machoTextView.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        machoTextView.backgroundColor = NSColor(calibratedWhite: 0.09, alpha: 1.0)
        machoTextView.textColor = NSColor(calibratedWhite: 0.92, alpha: 1.0)
        machoTextView.textContainerInset = NSSize(width: 12, height: 12)
        configureScrollableTextView(machoTextView)

        let scroll = NSScrollView()
        scroll.documentView = machoTextView
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        machoContainer.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: machoContainer.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: machoContainer.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: machoContainer.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: machoContainer.bottomAnchor)
        ])
    }

    private func setupFontUI() {
        fontHeaderLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        fontAxesStack.orientation = .vertical
        fontAxesStack.spacing = 4
        fontAxesStack.veloAllowSplitResize()

        fontWaterfallText.isEditable = false
        fontWaterfallText.textContainerInset = NSSize(width: 10, height: 10)
        configureScrollableTextView(fontWaterfallText)
        let wfScroll = NSScrollView()
        wfScroll.documentView = fontWaterfallText
        wfScroll.hasVerticalScroller = true

        let glyphScroll = NSScrollView()
        glyphScroll.documentView = fontGlyphView
        glyphScroll.hasVerticalScroller = true

        let split = NSStackView(views: [wfScroll, glyphScroll])
        split.orientation = .horizontal
        split.distribution = .fillEqually
        split.spacing = 4
        split.veloAllowSplitResize()

        let top = NSStackView(views: [fontHeaderLabel, fontAxesStack])
        top.orientation = .vertical
        top.alignment = .leading
        top.spacing = 6
        top.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 6, right: 10)
        top.veloAllowSplitResize()

        let stack = NSStackView(views: [top, split])
        stack.orientation = .vertical
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.veloAllowSplitResize()
        fontContainer.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: fontContainer.topAnchor),
            stack.leadingAnchor.constraint(equalTo: fontContainer.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: fontContainer.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: fontContainer.bottomAnchor)
        ])
    }

    private func setupCertUI() {
        certTextView.isEditable = false
        certTextView.isSelectable = true
        certTextView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        certTextView.backgroundColor = NSColor(calibratedWhite: 0.09, alpha: 1.0)
        certTextView.textColor = NSColor(calibratedWhite: 0.92, alpha: 1.0)
        certTextView.textContainerInset = NSSize(width: 12, height: 12)
        configureScrollableTextView(certTextView)

        let scroll = NSScrollView()
        scroll.documentView = certTextView
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        certContainer.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: certContainer.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: certContainer.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: certContainer.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: certContainer.bottomAnchor)
        ])
    }

    private func setupHexUI() {
        hexModeSeg.selectedSegment = 0
        hexModeSeg.target = self
        hexModeSeg.action = #selector(hexModeChanged)
        hexInfoLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        hexInfoLabel.textColor = .secondaryLabelColor

        stringsSearchField.placeholderString = "Filter extracted strings..."
        stringsSearchField.target = self
        stringsSearchField.action = #selector(filterStringsChanged)
        stringsSearchField.isHidden = true
        let sfW = stringsSearchField.widthAnchor.constraint(equalToConstant: 160)
        sfW.priority = .defaultHigh
        sfW.isActive = true

        let bar = NSStackView(views: [hexModeSeg, stringsSearchField, NSView(), hexInfoLabel])
        bar.orientation = .horizontal
        bar.spacing = 8
        bar.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        bar.veloAllowSplitResize()

        let offCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Offset"))
        offCol.title = "Offset"
        offCol.width = 95
        let hexCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Hex"))
        hexCol.title = "00 01 02 03 04 05 06 07  08 09 0A 0B 0C 0D 0E 0F"
        hexCol.width = 395
        let asciiCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ASCII"))
        asciiCol.title = "ASCII"
        asciiCol.width = 160
        hexTableView.addTableColumn(offCol)
        hexTableView.addTableColumn(hexCol)
        hexTableView.addTableColumn(asciiCol)
        hexTableView.dataSource = self
        hexTableView.delegate = self
        hexTableView.usesAlternatingRowBackgroundColors = true
        hexTableView.rowHeight = 18

        hexTableScroll.documentView = hexTableView
        hexTableScroll.hasVerticalScroller = true
        hexTableScroll.hasHorizontalScroller = true

        endianLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        endianLabel.textColor = .labelColor
        endianLabel.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 1.0)
        endianLabel.drawsBackground = true
        endianLabel.maximumNumberOfLines = 2

        stringsTextView.isEditable = false
        stringsTextView.isSelectable = true
        stringsTextView.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        stringsTextView.backgroundColor = NSColor(calibratedWhite: 0.09, alpha: 1.0)
        stringsTextView.textColor = NSColor(calibratedWhite: 0.90, alpha: 1.0)
        configureScrollableTextView(stringsTextView)
        stringsScroll.documentView = stringsTextView
        stringsScroll.hasVerticalScroller = true
        stringsScroll.isHidden = true

        let stack = NSStackView(views: [bar, hexTableScroll, stringsScroll, endianLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.veloAllowSplitResize()
        hexContainer.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: hexContainer.topAnchor),
            stack.leadingAnchor.constraint(equalTo: hexContainer.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: hexContainer.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: hexContainer.bottomAnchor),
            bar.widthAnchor.constraint(equalTo: stack.widthAnchor),
            hexTableScroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            stringsScroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            endianLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            endianLabel.heightAnchor.constraint(equalToConstant: 36)
        ])
    }

    private func showPane(_ view: NSView) {
        for sub in rootStack.arrangedSubviews {
            rootStack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }
        rootStack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
    }

    func clear() {
        loadGeneration &+= 1
        archiveRoots.removeAll()
        activePromiseDelegates.removeAll()
        allExtractedStrings.removeAll()
        hexFilePath = ""
        hexFileSize = 0
        for sub in rootStack.arrangedSubviews {
            rootStack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }
    }

    // MARK: - 1. Archive / PKG / DMG

    func loadArchive(url: URL) {
        loadGeneration &+= 1
        let gen = loadGeneration
        showPane(archiveContainer)
        archiveBanner.stringValue = "Inspecting archive..."
        archiveSafetyBanner.isHidden = true
        archiveSubPreviewText.string = "Select an entry to preview in-memory (or drag out to Finder)"
        archiveSubPreviewImage.isHidden = true
        currentArchivePath = url.path

        let path = url.path
        Task.detached(priority: .userInitiated) {
            var tree = VeloArchiveTree()
            let rc = path.withCString { velo_archive_inspect($0, &tree) }
            defer { velo_archive_free(&tree) }

            let format = withUnsafeBytes(of: tree.format) { raw in
                String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
            }
            let unsafe = tree.rejected_unsafe
            let reason = withUnsafeBytes(of: tree.safety_reason) { raw in
                String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
            }
            let totalU = tree.total_uncompressed
            let totalC = tree.total_compressed

            var entries: [(path: String, uncomp: UInt64, comp: UInt64, isDir: Bool)] = []
            if let ptr = tree.entries {
                entries.reserveCapacity(tree.count)
                for i in 0..<tree.count {
                    let e = ptr[i]
                    let p = e.path.map { String(cString: $0) } ?? ""
                    entries.append((p, e.uncompressed_size, e.compressed_size, e.is_dir))
                }
            }

            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == gen else { return }
                if unsafe {
                    self.archiveSafetyBanner.stringValue = " SECURITY BLOCKED: \(reason) "
                    self.archiveSafetyBanner.isHidden = false
                } else {
                    self.archiveSafetyBanner.isHidden = true
                }

                let uStr = ByteCountFormatter.string(fromByteCount: Int64(totalU), countStyle: .file)
                let cStr = ByteCountFormatter.string(fromByteCount: Int64(totalC), countStyle: .file)
                self.archiveBanner.stringValue = rc == 0
                    ? "\(format)  •  \(entries.count) entries  •  Uncompressed \(uStr) / Compressed \(cStr)"
                    : "Unable to parse archive (code \(rc))"

                self.archiveRoots = Self.buildArchiveHierarchy(entries)
                self.archiveOutline.reloadData()
            }
        }
    }

    private nonisolated static func buildArchiveHierarchy(_ entries: [(path: String, uncomp: UInt64, comp: UInt64, isDir: Bool)]) -> [VeloArchiveNode] {
        var roots: [VeloArchiveNode] = []
        var dirMap: [String: VeloArchiveNode] = [:]

        func ensureDir(_ dirPath: String) -> VeloArchiveNode {
            if let existing = dirMap[dirPath] { return existing }
            let parts = dirPath.split(separator: "/").map(String.init)
            let name = parts.last ?? dirPath
            let node = VeloArchiveNode(name: name, fullPath: dirPath + "/", uncompressedSize: 0, compressedSize: 0, isDir: true)
            dirMap[dirPath] = node
            if parts.count > 1 {
                let parentPath = parts.dropLast().joined(separator: "/")
                let parent = ensureDir(parentPath)
                parent.children.append(node)
            } else {
                roots.append(node)
            }
            return node
        }

        for entry in entries {
            let trimmed = entry.path.hasSuffix("/") ? String(entry.path.dropLast()) : entry.path
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(separator: "/").map(String.init)
            if entry.isDir {
                _ = ensureDir(trimmed)
                continue
            }
            let name = parts.last ?? trimmed
            let node = VeloArchiveNode(name: name, fullPath: entry.path, uncompressedSize: entry.uncomp, compressedSize: entry.comp, isDir: false)
            if parts.count > 1 {
                let parentPath = parts.dropLast().joined(separator: "/")
                let parent = ensureDir(parentPath)
                parent.children.append(node)
            } else {
                roots.append(node)
            }
        }
        return roots
    }

    // MARK: - 2. Mach-O / .app

    func loadMachOOrApp(url: URL) {
        loadGeneration &+= 1
        let gen = loadGeneration
        showPane(machoContainer)
        machoTextView.string = "Inspecting Mach-O..."

        var binaryURL = url
        var plistSummary = ""
        if url.pathExtension.lowercased() == "app" {
            let plistURL = url.appendingPathComponent("Contents/Info.plist")
            if let data = try? Data(contentsOf: plistURL),
               let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
                let bid = dict["CFBundleIdentifier"] as? String ?? "-"
                let ver = dict["CFBundleShortVersionString"] as? String ?? "-"
                let exe = dict["CFBundleExecutable"] as? String ?? ""
                let minOS = dict["LSMinimumSystemVersion"] as? String ?? "-"
                plistSummary = """
                === App Bundle (Info.plist) ===
                Bundle ID : \(bid)
                Version   : \(ver)
                Min macOS : \(minOS)
                Executable: \(exe)

                """
                if !exe.isEmpty {
                    binaryURL = url.appendingPathComponent("Contents/MacOS/\(exe)")
                }
            }
        }

        let binPath = binaryURL.path
        Task.detached(priority: .userInitiated) {
            var info = VeloMachOInfo()
            let rc = binPath.withCString { velo_macho_inspect($0, &info) }
            defer { velo_macho_free(&info) }

            var out = plistSummary
            if rc == 0 && info.is_macho {
                out += "=== Mach-O Slices (\(info.slice_count)) ===\n"
                if let slices = info.slices {
                    for i in 0..<info.slice_count {
                        let s = slices[i]
                        let arch = withUnsafeBytes(of: s.arch) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
                        let minOS = withUnsafeBytes(of: s.min_os) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
                        let sdk = withUnsafeBytes(of: s.sdk_version) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
                        let team = withUnsafeBytes(of: s.team_id) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
                        let signID = withUnsafeBytes(of: s.signing_id) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
                        out += "[\(i)] \(arch)  offset=\(s.offset)  size=\(s.size)  minOS=\(minOS)  SDK=\(sdk)  PIE=\(s.is_pie)\n"
                        out += "    Signed=\(s.has_code_signature)  TeamID=\(team.isEmpty ? "-" : team)  SigningID=\(signID.isEmpty ? "-" : signID)\n"
                    }
                }
                out += "\n=== Linked Dylibs (\(info.dylib_count)) ===\n"
                if let dylibs = info.dylibs {
                    for i in 0..<info.dylib_count {
                        if let p = dylibs[i] {
                            out += "  • \(String(cString: p))\n"
                        }
                    }
                }
                if let ent = info.entitlements_xml {
                    out += "\n=== Entitlements XML ===\n\(String(cString: ent))\n"
                }
            } else {
                out += "Not a Mach-O binary or unreadable (rc=\(rc)).\n"
            }

            let finalOut = out
            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == gen else { return }
                self.machoTextView.string = finalOut
            }
        }
    }

    // MARK: - 3. CoreText Font

    func loadFont(url: URL) {
        loadGeneration &+= 1
        showPane(fontContainer)
        currentFontURL = url
        variationSliders.removeAll()
        for v in fontAxesStack.arrangedSubviews {
            fontAxesStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        guard let descs = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              let firstDesc = descs.first else {
            fontHeaderLabel.stringValue = "Unable to load font descriptors"
            return
        }

        let font = CTFontCreateWithFontDescriptor(firstDesc, 18.0, nil)
        let family = CTFontCopyFamilyName(font) as String
        let psName = CTFontCopyPostScriptName(font) as String
        let glyphs = CTFontGetGlyphCount(font)
        fontHeaderLabel.stringValue = "\(family) (\(psName))  •  \(glyphs) glyphs"

        if let axes = CTFontCopyVariationAxes(font) as? [[CFString: Any]], !axes.isEmpty {
            for ax in axes {
                guard let tagNum = ax[kCTFontVariationAxisIdentifierKey] as? NSNumber,
                      let minNum = ax[kCTFontVariationAxisMinimumValueKey] as? NSNumber,
                      let maxNum = ax[kCTFontVariationAxisMaximumValueKey] as? NSNumber,
                      let defNum = ax[kCTFontVariationAxisDefaultValueKey] as? NSNumber else { continue }
                let name = ax[kCTFontVariationAxisNameKey] as? String ?? "Axis"
                let lbl = NSTextField(labelWithString: "\(name):")
                lbl.font = .systemFont(ofSize: 11)
                let slider = NSSlider(value: defNum.doubleValue, minValue: minNum.doubleValue, maxValue: maxNum.doubleValue, target: self, action: #selector(variationAxisChanged))
                slider.controlSize = .small
                slider.widthAnchor.constraint(equalToConstant: 160).isActive = true
                let row = NSStackView(views: [lbl, slider])
                row.orientation = .horizontal
                row.spacing = 6
                fontAxesStack.addArrangedSubview(row)
                variationSliders.append((tagNum.intValue, slider))
            }
        }

        renderFontSample(descriptor: firstDesc)
    }

    private func renderFontSample(descriptor: CTFontDescriptor) {
        let sizes: [CGFloat] = [12, 16, 22, 32, 48, 72]
        let specimen = "Sphinx of black quartz, judge my vow 0123456789"
        let attr = NSMutableAttributedString()
        for pt in sizes {
            let f = CTFontCreateWithFontDescriptor(descriptor, pt, nil)
            let line = "\(Int(pt))pt  \(specimen)\n"
            attr.append(NSAttributedString(string: line, attributes: [.font: f, .foregroundColor: NSColor.labelColor]))
        }
        fontWaterfallText.textStorage?.setAttributedString(attr)
        let gridFont = CTFontCreateWithFontDescriptor(descriptor, 20.0, nil)
        fontGlyphView.updateFont(gridFont)
    }

    @objc private func variationAxisChanged() {
        guard let url = currentFontURL,
              let descs = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              let baseDesc = descs.first else { return }

        var varDict: [NSNumber: NSNumber] = [:]
        for item in variationSliders {
            varDict[NSNumber(value: item.tag)] = NSNumber(value: item.slider.doubleValue)
        }
        let varied = CTFontDescriptorCreateCopyWithAttributes(baseDesc, [kCTFontVariationAttribute: varDict] as CFDictionary)
        renderFontSample(descriptor: varied)
    }

    // MARK: - 4. Certificate / Key Inspector

    func loadCertificateOrKey(url: URL) {
        loadGeneration &+= 1
        showPane(certContainer)
        guard let data = try? Data(contentsOf: url) else {
            certTextView.string = "Unable to read file."
            return
        }

        if let text = String(data: data, encoding: .utf8),
           text.contains("PRIVATE KEY") {
            certTextView.string = """
            ⚠️ PRIVATE KEY MATERIAL DETECTED & REDACTED BY DEFAULT
            File: \(url.lastPathComponent)
            Size: \(data.count) bytes
            SHA-256: \(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())

            Private keys are never rendered in cleartext inside VeloFS preview.
            """
            return
        }

        var derData = data
        if let pem = String(data: data, encoding: .utf8), pem.contains("-----BEGIN CERTIFICATE-----") {
            let b64 = pem
                .components(separatedBy: .newlines)
                .filter { !$0.hasPrefix("-----") && !$0.isEmpty }
                .joined()
            if let decoded = Data(base64Encoded: b64) {
                derData = decoded
            }
        }

        guard let cert = SecCertificateCreateWithData(nil, derData as CFData) else {
            certTextView.string = "Not a valid DER/PEM X.509 certificate (\(data.count) bytes)."
            return
        }

        let summary = SecCertificateCopySubjectSummary(cert) as String? ?? "-"
        let serial = (SecCertificateCopySerialNumberData(cert, nil) as Data?)?.map { String(format: "%02X", $0) }.joined(separator: ":") ?? "-"
        let fp = SHA256.hash(data: derData).map { String(format: "%02X", $0) }.joined(separator: ":")

        var out = """
        === X.509 Certificate ===
        Subject Summary : \(summary)
        Serial Number   : \(serial)
        SHA-256         : \(fp)

        """

        if let vals = SecCertificateCopyValues(cert, nil, nil) as? [CFString: Any] {
            for (oid, entryObj) in vals.sorted(by: { ($0.key as String) < ($1.key as String) }) {
                if let entry = entryObj as? [CFString: Any] {
                    let label = entry[kSecPropertyKeyLabel] as? String ?? (oid as String)
                    let val = entry[kSecPropertyKeyValue]
                    out += "• \(label): \(String(describing: val ?? "-"))\n"
                }
            }
        }
        certTextView.string = out
    }

    // MARK: - 5. Virtualized 16B/Row Hex + Endianness + Strings

    func loadHex(url: URL) {
        loadGeneration &+= 1
        let gen = loadGeneration
        showPane(hexContainer)
        hexModeSeg.selectedSegment = 0
        hexTableScroll.isHidden = false
        stringsScroll.isHidden = true
        stringsSearchField.isHidden = true

        hexFilePath = url.path
        var err: Int32 = 0
        var sz: UInt64 = 0
        let kind = url.path.withCString { velo_preview_classify($0, &err, &sz) }
        hexFileSize = (kind == VELO_KIND_REGULAR || kind == VELO_KIND_SYMLINK) ? sz : 0

        let szStr = ByteCountFormatter.string(fromByteCount: Int64(hexFileSize), countStyle: .file)
        hexInfoLabel.stringValue = "Hex View  •  \(szStr)  •  \((hexFileSize + 15) / 16) rows"
        hexTableView.reloadData()
        updateEndianness(forRow: 0)

        let path = url.path
        Task.detached(priority: .userInitiated) {
            var outPtr: UnsafeMutablePointer<CChar>?
            var outLen: Int = 0
            let rc = path.withCString { velo_hex_extract_strings($0, 4 * 1024 * 1024, 4, &outPtr, &outLen) }
            defer { if let outPtr { free(outPtr) } }

            var lines: [String] = []
            if rc == 0, let outPtr, outLen > 0 {
                let raw = String(cString: outPtr)
                lines = raw.components(separatedBy: "\n")
            }

            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == gen else { return }
                self.allExtractedStrings = lines
                self.applyStringsFilter()
            }
        }
    }

    private func readHexRow(_ row: Int) -> [UInt8] {
        let offset = UInt64(row) * 16
        guard offset < hexFileSize, !hexFilePath.isEmpty else { return [] }
        var buf = [UInt8](repeating: 0, count: 16)
        var nRead: Int = 0
        let rc = hexFilePath.withCString { cPath in
            buf.withUnsafeMutableBufferPointer { ptr in
                velo_hex_read_slice(cPath, offset, 16, ptr.baseAddress, &nRead)
            }
        }
        if rc != 0 { return [] }
        return Array(buf.prefix(nRead))
    }

    private func updateEndianness(forRow row: Int) {
        let offset = UInt64(max(0, row)) * 16
        var buf = [UInt8](repeating: 0, count: 8)
        var nRead: Int = 0
        let rc = hexFilePath.withCString { cPath in
            buf.withUnsafeMutableBufferPointer { ptr in
                velo_hex_read_slice(cPath, offset, 8, ptr.baseAddress, &nRead)
            }
        }
        guard rc == 0, nRead > 0 else {
            endianLabel.stringValue = " Offset 0x\(String(format: "%08llX", offset))  •  No bytes"
            return
        }
        let u8 = buf[0]
        let i8 = Int8(bitPattern: u8)
        let u16le: UInt16 = nRead >= 2 ? UInt16(buf[0]) | (UInt16(buf[1]) << 8) : 0
        let u16be: UInt16 = nRead >= 2 ? (UInt16(buf[0]) << 8) | UInt16(buf[1]) : 0
        let u32le: UInt32 = nRead >= 4 ? (UInt32(buf[0]) | (UInt32(buf[1]) << 8) | (UInt32(buf[2]) << 16) | (UInt32(buf[3]) << 24)) : 0
        let u32be: UInt32 = nRead >= 4 ? ((UInt32(buf[0]) << 24) | (UInt32(buf[1]) << 16) | (UInt32(buf[2]) << 8) | UInt32(buf[3])) : 0
        let f32le = Float(bitPattern: u32le)

        endianLabel.stringValue = String(
            format: " @0x%08llX  U8:%u I8:%d  |  U16 LE:%u BE:%u  |  U32 LE:%u BE:%u  |  F32 LE:%.4g",
            offset, u8, i8, u16le, u16be, u32le, u32be, f32le
        )
    }

    @objc private func hexModeChanged() {
        let showStrings = hexModeSeg.selectedSegment == 1
        hexTableScroll.isHidden = showStrings
        endianLabel.isHidden = showStrings
        stringsScroll.isHidden = !showStrings
        stringsSearchField.isHidden = !showStrings
    }

    @objc private func filterStringsChanged() {
        applyStringsFilter()
    }

    private func applyStringsFilter() {
        let q = stringsSearchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = q.isEmpty ? allExtractedStrings : allExtractedStrings.filter { $0.localizedCaseInsensitiveContains(q) }
        stringsTextView.string = filtered.prefix(5000).joined(separator: "\n")
    }

    // MARK: - Archive NSOutlineView DataSource / Delegate

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if let node = item as? VeloArchiveNode { return node.children.count }
        return archiveRoots.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let node = item as? VeloArchiveNode { return node.children[index] }
        return archiveRoots[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? VeloArchiveNode)?.children.isEmpty == false
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? VeloArchiveNode, let id = tableColumn?.identifier.rawValue else { return nil }
        let tf = NSTextField(labelWithString: "")
        tf.font = .monospacedSystemFont(ofSize: 11, weight: node.isDir ? .semibold : .regular)
        tf.lineBreakMode = .byTruncatingTail
        switch id {
        case "Name": tf.stringValue = (node.isDir ? "📁 " : "📄 ") + node.name
        case "Size": tf.stringValue = node.isDir ? "--" : ByteCountFormatter.string(fromByteCount: Int64(node.uncompressedSize), countStyle: .file)
        case "Comp": tf.stringValue = node.isDir ? "--" : ByteCountFormatter.string(fromByteCount: Int64(node.compressedSize), countStyle: .file)
        default: break
        }
        return tf
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        let row = archiveOutline.selectedRow
        guard row >= 0, let node = archiveOutline.item(atRow: row) as? VeloArchiveNode, !node.isDir else { return }
        let arch = currentArchivePath
        let entry = node.fullPath
        let gen = loadGeneration

        Task.detached(priority: .userInitiated) {
            var ptr: UnsafeMutablePointer<UInt8>?
            var len: Int = 0
            let rc = arch.withCString { cArch in
                entry.withCString { cEntry in
                    velo_archive_extract_entry_mem(cArch, cEntry, 8 * 1024 * 1024, &ptr, &len)
                }
            }
            defer { if let ptr { free(ptr) } }

            let data = (rc == 0 && ptr != nil) ? Data(bytes: ptr!, count: len) : nil
            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == gen else { return }
                guard let data else {
                    self.archiveSubPreviewImage.isHidden = true
                    self.archiveSubPreviewText.string = "[Unable to extract \(entry) (rc=\(rc))]"
                    return
                }
                if let img = NSImage(data: data) {
                    self.archiveSubPreviewImage.image = img
                    self.archiveSubPreviewImage.isHidden = false
                    self.archiveSubPreviewText.string = "\(entry) (\(data.count) bytes image)"
                } else {
                    self.archiveSubPreviewImage.isHidden = true
                    let isBin = data.prefix(2048).contains(0)
                    if isBin {
                        self.archiveSubPreviewText.string = data.prefix(512).map { String(format: "%02X", $0) }.joined(separator: " ")
                    } else {
                        self.archiveSubPreviewText.string = String(decoding: data.prefix(256 * 1024), as: UTF8.self)
                    }
                }
            }
        }
    }

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let node = item as? VeloArchiveNode, !node.isDir else { return nil }
        let delegate = VeloArchivePromiseDelegate(archivePath: currentArchivePath, entryPath: node.fullPath)
        activePromiseDelegates.append(delegate)
        if activePromiseDelegates.count > 16 {
            activePromiseDelegates.removeFirst()
        }
        return NSFilePromiseProvider(fileType: "public.data", delegate: delegate)
    }

    // MARK: - Hex NSTableView DataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        guard hexFileSize > 0 else { return 0 }
        let rows = (hexFileSize + 15) / 16
        return Int(min(rows, UInt64(Int.max)))
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier.rawValue else { return nil }
        let bytes = readHexRow(row)
        let tf = NSTextField(labelWithString: "")
        tf.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        switch id {
        case "Offset":
            tf.stringValue = String(format: "%08llX", UInt64(row) * 16)
            tf.textColor = .secondaryLabelColor
        case "Hex":
            var parts: [String] = []
            for i in 0..<16 {
                if i == 8 { parts.append("") }
                parts.append(i < bytes.count ? String(format: "%02X", bytes[i]) : "  ")
            }
            tf.stringValue = parts.joined(separator: " ")
        case "ASCII":
            let ascii = bytes.map { ($0 >= 0x20 && $0 <= 0x7E) ? String(UnicodeScalar($0)) : "." }.joined()
            tf.stringValue = ascii
        default: break
        }
        return tf
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = hexTableView.selectedRow
        if row >= 0 {
            updateEndianness(forRow: row)
        }
    }
}
