import AppKit
import CVeloCore

@MainActor
final class DirectoryDashboardPreviewView: NSView {
    var onNavigateToSubdirectory: ((URL) -> Void)?

    private let titleLabel = NSTextField(labelWithString: "")
    private let countsLabel = NSTextField(labelWithString: "")
    private let gitCardLabel = NSTextField(labelWithString: "")
    private let topChildrenStack = NSStackView()
    private let readmeTextView = NSTextView()
    private let readmeScroll = NSScrollView()

    private var topChildURLs: [URL] = []
    private var loadGeneration: UInt64 = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI() {
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        countsLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        countsLabel.textColor = .secondaryLabelColor
        countsLabel.lineBreakMode = .byTruncatingTail
        countsLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        gitCardLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        gitCardLabel.textColor = .labelColor
        gitCardLabel.backgroundColor = NSColor(calibratedWhite: 0.13, alpha: 1.0)
        gitCardLabel.drawsBackground = true
        gitCardLabel.maximumNumberOfLines = 4
        gitCardLabel.isHidden = true
        gitCardLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        topChildrenStack.orientation = .vertical
        topChildrenStack.alignment = .leading
        topChildrenStack.spacing = 5
        topChildrenStack.veloAllowSplitResize()

        readmeTextView.isEditable = false
        readmeTextView.isSelectable = true
        readmeTextView.drawsBackground = false
        readmeTextView.isVerticallyResizable = true
        readmeTextView.isHorizontallyResizable = false
        readmeTextView.autoresizingMask = [.width]
        readmeTextView.textContainer?.widthTracksTextView = true
        readmeTextView.textContainerInset = NSSize(width: 12, height: 10)
        readmeScroll.drawsBackground = false
        readmeScroll.documentView = readmeTextView
        readmeScroll.hasVerticalScroller = true
        readmeScroll.isHidden = true

        let header = NSStackView(views: [titleLabel, countsLabel, gitCardLabel, topChildrenStack])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 6
        header.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 8, right: 12)
        header.translatesAutoresizingMaskIntoConstraints = false
        header.veloAllowSplitResize()

        let root = NSStackView(views: [header, readmeScroll])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 0
        root.translatesAutoresizingMaskIntoConstraints = false
        root.veloAllowSplitResize()
        addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: topAnchor),
            root.leadingAnchor.constraint(equalTo: leadingAnchor),
            root.trailingAnchor.constraint(equalTo: trailingAnchor),
            root.bottomAnchor.constraint(equalTo: bottomAnchor),
            header.widthAnchor.constraint(equalTo: root.widthAnchor),
            readmeScroll.widthAnchor.constraint(equalTo: root.widthAnchor),
            countsLabel.widthAnchor.constraint(lessThanOrEqualTo: header.widthAnchor, constant: -24),
            topChildrenStack.widthAnchor.constraint(equalTo: header.widthAnchor, constant: -24),
            gitCardLabel.widthAnchor.constraint(equalTo: header.widthAnchor, constant: -24)
        ])
    }

    func clear() {
        loadGeneration &+= 1
        topChildURLs.removeAll()
        titleLabel.stringValue = ""
        countsLabel.stringValue = ""
        gitCardLabel.isHidden = true
        readmeScroll.isHidden = true
        for v in topChildrenStack.arrangedSubviews {
            topChildrenStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
    }

    func load(url: URL) {
        loadGeneration &+= 1
        let gen = loadGeneration
        titleLabel.stringValue = "📁 \(url.lastPathComponent)"
        countsLabel.stringValue = "Scanning directory..."
        gitCardLabel.isHidden = true
        readmeScroll.isHidden = true

        let path = url.path
        VeloBackgroundQueues.preview.async { [weak self] in
            var listing = VeloDirListing()
            let rc = path.withCString { velo_list_dir_bulk($0, true, &listing) }
            defer { velo_dir_listing_free(&listing) }

            var dirCount = 0
            var fileCount = 0
            var totalLogical: UInt64 = 0
            var totalPhysical: UInt64 = 0
            var readmeName: String?

            struct ChildItem: Sendable {
                let name: String
                let physical: UInt64
                let logical: UInt64
                let isDir: Bool
            }
            var items: [ChildItem] = []

            if rc == 0, let entries = listing.entries {
                items.reserveCapacity(listing.count)
                for i in 0..<listing.count {
                    let e = entries[i]
                    let name = e.name.map { String(cString: $0) } ?? ""
                    let isDir = (e.flags & UInt32(VELO_FLAG_DIR.rawValue)) != 0
                    if isDir { dirCount += 1 } else { fileCount += 1 }
                    totalLogical += e.logical_bytes
                    totalPhysical += e.physical_bytes
                    items.append(ChildItem(name: name, physical: e.physical_bytes, logical: e.logical_bytes, isDir: isDir))

                    let lower = name.lowercased()
                    if !isDir && (lower == "readme.md" || lower == "readme.txt" || lower == "readme") {
                        readmeName = name
                    }
                }
            }

            let top5 = items.sorted {
                max($0.physical, $0.logical) > max($1.physical, $1.logical)
            }.prefix(5).map { $0 }

            var gitInfo = VeloGitRepoInfo()
            _ = path.withCString { velo_git_inspect_file($0, &gitInfo) }
            let inRepo = gitInfo.in_repo
            let branch = withUnsafeBytes(of: gitInfo.branch) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            let headOID = withUnsafeBytes(of: gitInfo.head_oid) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            let commitMsg = withUnsafeBytes(of: gitInfo.commit_summary) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            let dirty = gitInfo.dirty_count
            let staged = gitInfo.staged_count
            let untracked = gitInfo.untracked_count

            var readmeRaw: String?
            if let rname = readmeName {
                let rurl = url.appendingPathComponent(rname)
                if let data = try? Data(contentsOf: rurl) {
                    readmeRaw = String(decoding: data.prefix(256 * 1024), as: UTF8.self)
                }
            }

            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == gen else { return }

                let logStr = ByteCountFormatter.string(fromByteCount: Int64(totalLogical), countStyle: .file)
                let physStr = ByteCountFormatter.string(fromByteCount: Int64(totalPhysical), countStyle: .file)
                self.countsLabel.stringValue = "\(dirCount + fileCount) items (\(dirCount) folders, \(fileCount) files)  •  Logical \(logStr)  •  Physical \(physStr)"

                if inRepo {
                    let shortOID = String(headOID.prefix(8))
                    self.gitCardLabel.stringValue = " Git: \(branch) @ \(shortOID)  •  \(dirty) modified, \(staged) staged, \(untracked) untracked\n \(commitMsg)"
                    self.gitCardLabel.isHidden = false
                } else {
                    self.gitCardLabel.isHidden = true
                }

                for v in self.topChildrenStack.arrangedSubviews {
                    self.topChildrenStack.removeArrangedSubview(v)
                    v.removeFromSuperview()
                }
                self.topChildURLs.removeAll()

                let maxBytes = max(1, top5.map { max($0.physical, $0.logical) }.max() ?? 1)
                for (idx, child) in top5.enumerated() {
                    let childBytes = max(child.physical, child.logical)
                    let childURL = url.appendingPathComponent(child.name)
                    self.topChildURLs.append(childURL)

                    let bar = NSProgressIndicator()
                    bar.isIndeterminate = false
                    bar.minValue = 0
                    bar.maxValue = 1
                    bar.doubleValue = Double(childBytes) / Double(maxBytes)
                    bar.controlSize = .small
                    let barW = bar.widthAnchor.constraint(equalToConstant: 90)
                    barW.priority = .defaultHigh
                    barW.isActive = true
                    bar.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

                    let btn = NSButton(title: (child.isDir ? "📁 " : "📄 ") + child.name, target: self, action: #selector(self.childClicked(_:)))
                    btn.bezelStyle = .inline
                    btn.lineBreakMode = .byTruncatingTail
                    btn.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                    btn.tag = idx
                    btn.isEnabled = child.isDir

                    let szLbl = NSTextField(labelWithString: ByteCountFormatter.string(fromByteCount: Int64(childBytes), countStyle: .file))
                    szLbl.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
                    szLbl.textColor = .secondaryLabelColor
                    szLbl.alignment = .right
                    let szW = szLbl.widthAnchor.constraint(equalToConstant: 64)
                    szW.priority = .defaultHigh
                    szW.isActive = true

                    let row = NSStackView(views: [btn, NSView(), bar, szLbl])
                    row.orientation = .horizontal
                    row.alignment = .centerY
                    row.spacing = 6
                    row.veloAllowSplitResize()
                    self.topChildrenStack.addArrangedSubview(row)
                    row.widthAnchor.constraint(equalTo: self.topChildrenStack.widthAnchor).isActive = true
                }

                if let readmeRaw {
                    self.readmeScroll.isHidden = false
                    let attr = VeloMarkdownRenderer.render(markdown: readmeRaw, baseURL: url, maxImageWidth: 340).attributedString
                    self.readmeTextView.textStorage?.setAttributedString(attr)
                } else {
                    self.readmeScroll.isHidden = true
                }
            }
        }
    }

    @objc private func childClicked(_ sender: NSButton) {
        let idx = sender.tag
        guard idx >= 0, idx < topChildURLs.count else { return }
        onNavigateToSubdirectory?(topChildURLs[idx])
    }
}
