import AppKit
import CVeloCore

private final class VeloTreeNode: NSObject {
    let key: String
    let valueSummary: String
    let typeBadge: String
    var children: [VeloTreeNode]

    init(key: String, valueSummary: String, typeBadge: String, children: [VeloTreeNode] = []) {
        self.key = key
        self.valueSummary = valueSummary
        self.typeBadge = typeBadge
        self.children = children
    }
}

@MainActor
final class CodeLogPreviewView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private enum Language: String {
        case swift, cCpp = "C/C++", rust, zig, python, jsTs = "JS/TS", go, sql, shell
        case json, yaml, toml, markdown, makefile, plist, plainText = "Text"
    }

    private let headerInfoLabel = NSTextField(labelWithString: "")
    private let prevWindowBtn = NSButton(title: "◀ Prev 4MB", target: nil, action: nil)
    private let nextWindowBtn = NSButton(title: "Next 4MB ▶", target: nil, action: nil)
    private let tailToggle = NSButton(checkboxWithTitle: "Tail -f", target: nil, action: nil)
    private let wrapToggle = NSButton(checkboxWithTitle: "Wrap", target: nil, action: nil)
    private let modeControl = NSSegmentedControl(labels: ["Code", "Tree"], trackingMode: .selectOne, target: nil, action: nil)

    private let findField = NSSearchField()
    private let findStatusLabel = NSTextField(labelWithString: "")
    private let findPrevBtn = NSButton(title: "▲", target: nil, action: nil)
    private let findNextBtn = NSButton(title: "▼", target: nil, action: nil)

    private let textScrollView = NSScrollView()
    private let textView = NSTextView()
    private let treeScrollView = NSScrollView()
    private let outlineView = NSOutlineView()

    private var currentURL: URL?
    private var currentLanguage: Language = .plainText
    private var currentOffset: UInt64 = 0
    private var totalFileSize: UInt64 = 0
    private var windowSizeBytes: Int = 2 * 1024 * 1024
    private var currentText: String = ""
    private var isWordWrapped: Bool = false

    private var findRanges: [NSRange] = []
    private var currentFindIndex: Int = 0

    private var treeRoots: [VeloTreeNode] = []
    private var tailSource: DispatchSourceFileSystemObject?
    private var tailFD: Int32 = -1
    private var loadGeneration: UInt64 = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if tailFD >= 0 {
            close(tailFD)
        }
    }

    private func setupUI() {
        prevWindowBtn.bezelStyle = .rounded
        prevWindowBtn.controlSize = .small
        prevWindowBtn.target = self
        prevWindowBtn.action = #selector(prevWindowPressed)

        nextWindowBtn.bezelStyle = .rounded
        nextWindowBtn.controlSize = .small
        nextWindowBtn.target = self
        nextWindowBtn.action = #selector(nextWindowPressed)

        tailToggle.controlSize = .small
        tailToggle.target = self
        tailToggle.action = #selector(tailToggled)

        wrapToggle.controlSize = .small
        wrapToggle.target = self
        wrapToggle.action = #selector(wrapToggled)

        modeControl.selectedSegment = 0
        modeControl.controlSize = .small
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.isHidden = true

        headerInfoLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        headerInfoLabel.textColor = .secondaryLabelColor
        headerInfoLabel.lineBreakMode = .byTruncatingTail
        headerInfoLabel.setContentCompressionResistancePriority(.fittingSizeCompression, for: .horizontal)
        prevWindowBtn.isHidden = true
        nextWindowBtn.isHidden = true

        let toolbar = NSStackView(views: [
            headerInfoLabel, NSView(),
            prevWindowBtn, nextWindowBtn,
            wrapToggle, tailToggle, modeControl
        ])
        toolbar.orientation = .horizontal
        toolbar.alignment = .centerY
        toolbar.spacing = 6
        toolbar.edgeInsets = NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 10)
        toolbar.veloAllowSplitResize()

        findField.placeholderString = "Regex find..."
        findField.controlSize = .small
        findField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        findField.target = self
        findField.action = #selector(runRegexFind)
        findPrevBtn.bezelStyle = .rounded
        findPrevBtn.controlSize = .small
        findPrevBtn.target = self
        findPrevBtn.action = #selector(findPrevPressed)
        findNextBtn.bezelStyle = .rounded
        findNextBtn.controlSize = .small
        findNextBtn.target = self
        findNextBtn.action = #selector(findNextPressed)
        findStatusLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        findStatusLabel.textColor = .secondaryLabelColor

        let findBar = NSStackView(views: [findField, findPrevBtn, findNextBtn, findStatusLabel])
        findBar.orientation = .horizontal
        findBar.alignment = .centerY
        findBar.spacing = 6
        findBar.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 5, right: 10)
        findBar.veloAllowSplitResize()

        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.usesFindBar = true
        textView.backgroundColor = NSColor(calibratedWhite: 0.09, alpha: 1.0)
        textView.textColor = NSColor(calibratedWhite: 0.92, alpha: 1.0)
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.isHorizontallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)

        textScrollView.documentView = textView
        textScrollView.hasVerticalScroller = true
        textScrollView.hasHorizontalScroller = true
        textScrollView.autohidesScrollers = true

        let keyCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Key"))
        keyCol.title = "Key"
        keyCol.width = 220
        let valCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Value"))
        valCol.title = "Value"
        valCol.width = 360
        let typeCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Type"))
        typeCol.title = "Type"
        typeCol.width = 90
        outlineView.addTableColumn(keyCol)
        outlineView.addTableColumn(valCol)
        outlineView.addTableColumn(typeCol)
        outlineView.outlineTableColumn = keyCol
        outlineView.dataSource = self
        outlineView.delegate = self
        outlineView.usesAlternatingRowBackgroundColors = true

        treeScrollView.documentView = outlineView
        treeScrollView.hasVerticalScroller = true
        treeScrollView.hasHorizontalScroller = true
        treeScrollView.isHidden = true

        let container = NSStackView(views: [toolbar, findBar, textScrollView, treeScrollView])
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 0
        container.translatesAutoresizingMaskIntoConstraints = false
        container.veloAllowSplitResize()
        addSubview(container)

        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: topAnchor),
            container.leadingAnchor.constraint(equalTo: leadingAnchor),
            container.trailingAnchor.constraint(equalTo: trailingAnchor),
            container.bottomAnchor.constraint(equalTo: bottomAnchor),
            toolbar.widthAnchor.constraint(equalTo: container.widthAnchor),
            findBar.widthAnchor.constraint(equalTo: container.widthAnchor),
            textScrollView.widthAnchor.constraint(equalTo: container.widthAnchor),
            treeScrollView.widthAnchor.constraint(equalTo: container.widthAnchor)
        ])
    }

    func clear() {
        loadGeneration &+= 1
        stopTail()
        tailToggle.state = .off
        currentURL = nil
        currentText = ""
        findRanges.removeAll()
        treeRoots.removeAll()
        outlineView.reloadData()
        textView.string = ""
        headerInfoLabel.stringValue = ""
        findStatusLabel.stringValue = ""
    }

    private var pendingHighlightLine: UInt64?

    func load(url: URL, highlightLine: UInt64? = nil) {
        self.pendingHighlightLine = highlightLine
        loadGeneration &+= 1
        let gen = loadGeneration
        stopTail()
        tailToggle.state = .off
        currentURL = url
        currentOffset = 0
        currentLanguage = detectLanguage(url: url)

        let supportsTree = (currentLanguage == .json || currentLanguage == .plist)
        modeControl.isHidden = !supportsTree
        modeControl.selectedSegment = 0
        textScrollView.isHidden = false
        treeScrollView.isHidden = true

        loadWindow(url: url, offset: 0, generation: gen)
    }

    func load(data: Data, fileName: String) {
        loadGeneration &+= 1
        stopTail()
        tailToggle.state = .off
        currentURL = nil
        currentOffset = 0
        totalFileSize = UInt64(data.count)
        currentLanguage = detectLanguage(url: URL(fileURLWithPath: fileName))
        prevWindowBtn.isEnabled = false
        nextWindowBtn.isEnabled = false

        let supportsTree = (currentLanguage == .json || currentLanguage == .plist)
        modeControl.isHidden = !supportsTree
        modeControl.selectedSegment = 0
        textScrollView.isHidden = false
        treeScrollView.isHidden = true

        let slice = data.prefix(4 * 1024 * 1024)
        let str = String(decoding: slice, as: UTF8.self)
        applyLoadedText(str, lineCount: str.split(separator: "\n", omittingEmptySubsequences: false).count, magicDesc: "In-Memory Buffer", truncated: data.count > slice.count)
        if supportsTree {
            buildTree(from: slice)
        }
    }

    private func loadWindow(url: URL, offset: UInt64, generation: UInt64) {
        let path = url.path
        let winBytes = windowSizeBytes
        Task.detached(priority: .userInitiated) {
            var win = VeloTextWindow()
            let rc = path.withCString { cPath in
                velo_text_open_window(cPath, offset, winBytes, 100000, &win)
            }
            defer { velo_text_window_free(&win) }

            let fileSize = win.file_size
            let winOffset = win.window_offset
            let lineCount = Int(win.line_count)
            let truncated = win.truncated
            let magic = withUnsafeBytes(of: win.magic_desc) { raw -> String in
                let ptr = raw.bindMemory(to: CChar.self).baseAddress!
                return String(cString: ptr)
            }

            var text = ""
            if rc == 0, let dataPtr = win.data, win.window_len > 0 {
                let buf = UnsafeBufferPointer(start: UnsafeRawPointer(dataPtr).assumingMemoryBound(to: UInt8.self), count: win.window_len)
                text = String(decoding: buf, as: UTF8.self)
            } else if rc != 0 {
                text = "[Unable to read file window: errno \(win.error_code)]"
            }

            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                self.totalFileSize = fileSize
                self.currentOffset = winOffset
                let showPaging = (winOffset > 0 || truncated)
                self.prevWindowBtn.isHidden = !showPaging
                self.nextWindowBtn.isHidden = !showPaging
                self.prevWindowBtn.isEnabled = winOffset > 0
                self.nextWindowBtn.isEnabled = truncated
                self.applyLoadedText(text, lineCount: lineCount, magicDesc: magic, truncated: truncated)
                if (self.currentLanguage == .json || self.currentLanguage == .plist) && winOffset == 0 && !truncated {
                    if let rawData = text.data(using: .utf8) {
                        self.buildTree(from: rawData)
                    }
                }
            }
        }
    }

    private func applyLoadedText(_ text: String, lineCount: Int, magicDesc: String, truncated: Bool) {
        currentText = text
        let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(totalFileSize), countStyle: .file)
        let offStr = ByteCountFormatter.string(fromByteCount: Int64(currentOffset), countStyle: .file)
        headerInfoLabel.stringValue = "\(currentLanguage.rawValue)  •  \(magicDesc)  •  \(sizeStr)  •  Offset \(offStr)  •  \(lineCount) lines\(truncated ? " (windowed)" : "")"

        let highlighted = Self.highlight(text: text, language: currentLanguage)
        textView.textStorage?.setAttributedString(highlighted)
        if let targetLine = pendingHighlightLine, targetLine > 0, currentOffset == 0 {
            scrollToLine(targetLine)
        }
        if !findField.stringValue.isEmpty {
            runRegexFind()
        }
    }

    private func scrollToLine(_ lineNumber: UInt64) {
        let lines = currentText.components(separatedBy: "\n")
        let idx = Int(lineNumber) - 1
        guard idx >= 0, idx < lines.count else { return }
        var utf16Pos = 0
        for i in 0..<idx {
            utf16Pos += (lines[i] as NSString).length + 1
        }
        let lineLen = (lines[idx] as NSString).length
        let range = NSRange(location: utf16Pos, length: max(1, lineLen))
        if let storage = textView.textStorage, range.location + range.length <= storage.length {
            storage.addAttribute(.backgroundColor, value: NSColor.systemTeal.withAlphaComponent(0.28), range: range)
            textView.scrollRangeToVisible(range)
            textView.showFindIndicator(for: range)
        }
    }

    private func detectLanguage(url: URL) -> Language {
        let name = url.lastPathComponent.lowercased()
        if name == "makefile" || name == "gnumakefile" { return .makefile }
        switch url.pathExtension.lowercased() {
        case "swift": return .swift
        case "c", "h", "cpp", "cc", "cxx", "hpp", "m", "mm", "metal": return .cCpp
        case "rs": return .rust
        case "zig": return .zig
        case "py", "pyi": return .python
        case "js", "jsx", "ts", "tsx", "mjs", "cjs": return .jsTs
        case "go": return .go
        case "sql": return .sql
        case "sh", "zsh", "bash", "fish": return .shell
        case "json", "jsonl", "geojson": return .json
        case "yml", "yaml": return .yaml
        case "toml": return .toml
        case "md", "markdown": return .markdown
        case "plist", "entitlements": return .plist
        default: return .plainText
        }
    }

    private static func highlight(text: String, language: Language) -> NSAttributedString {
        let baseFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let baseColor = NSColor(calibratedWhite: 0.90, alpha: 1.0)
        let attr = NSMutableAttributedString(
            string: text,
            attributes: [.font: baseFont, .foregroundColor: baseColor]
        )

        // Cap full-regex highlighting to first 256 KB so multi-MB windows stay <8ms
        let nsText = text as NSString
        let highlightLen = min(nsText.length, 262_144)
        let range = NSRange(location: 0, length: highlightLen)
        guard highlightLen > 0, language != .plainText else { return attr }

        let kwColor = NSColor(calibratedRed: 0.98, green: 0.45, blue: 0.62, alpha: 1.0)
        let strColor = NSColor(calibratedRed: 0.96, green: 0.78, blue: 0.42, alpha: 1.0)
        let cmtColor = NSColor(calibratedRed: 0.50, green: 0.56, blue: 0.62, alpha: 1.0)
        let numColor = NSColor(calibratedRed: 0.60, green: 0.84, blue: 0.98, alpha: 1.0)
        let keyColor = NSColor(calibratedRed: 0.52, green: 0.86, blue: 0.72, alpha: 1.0)

        func applyRegex(_ pattern: String, color: NSColor, options: NSRegularExpression.Options = []) {
            guard let rx = try? NSRegularExpression(pattern: pattern, options: options) else { return }
            rx.enumerateMatches(in: text, options: [], range: range) { match, _, _ in
                if let r = match?.range {
                    attr.addAttribute(.foregroundColor, value: color, range: r)
                }
            }
        }

        applyRegex("\\b\\d+(?:\\.\\d+)?\\b", color: numColor)

        switch language {
        case .swift, .cCpp, .rust, .zig, .jsTs, .go:
            let kw: String
            switch language {
            case .swift:
                kw = "\\b(import|struct|class|enum|protocol|extension|func|let|var|if|else|guard|return|switch|case|for|while|async|await|actor|public|private|final|static|try|catch|throw|throws|nil|true|false|self|Self)\\b"
            case .cCpp:
                kw = "\\b(include|define|if|else|for|while|do|switch|case|return|struct|typedef|enum|union|const|static|inline|void|int|char|uint8_t|uint16_t|uint32_t|uint64_t|int64_t|size_t|bool|true|false|NULL)\\b"
            case .rust:
                kw = "\\b(use|mod|pub|fn|let|mut|struct|enum|impl|trait|match|if|else|for|while|loop|return|async|await|unsafe|const|static|self|Self|true|false)\\b"
            case .zig:
                kw = "\\b(const|var|fn|pub|struct|enum|union|if|else|switch|while|for|return|try|catch|comptime|inline|null|true|false|void|u8|u16|u32|u64|usize)\\b"
            case .jsTs:
                kw = "\\b(import|export|from|const|let|var|function|return|if|else|switch|case|for|while|async|await|class|interface|type|new|try|catch|null|undefined|true|false)\\b"
            default:
                kw = "\\b(package|import|func|type|struct|interface|var|const|if|else|switch|case|for|range|return|go|defer|select|chan|nil|true|false)\\b"
            }
            applyRegex(kw, color: kwColor)
            applyRegex("\"(?:\\\\.|[^\"\\\\])*\"", color: strColor)
            applyRegex("//.*$", color: cmtColor, options: .anchorsMatchLines)
            applyRegex("/\\*[\\s\\S]*?\\*/", color: cmtColor)

        case .python, .shell, .yaml, .toml, .makefile:
            let kw: String
            switch language {
            case .python:
                kw = "\\b(import|from|def|class|return|if|elif|else|for|while|with|as|try|except|finally|async|await|yield|None|True|False|self)\\b"
            case .shell:
                kw = "\\b(if|then|else|elif|fi|for|in|do|done|case|esac|while|function|return|export|local|echo|exit)\\b"
            default:
                kw = "^[A-Za-z0-9_.-]+(?=\\s*[:=])"
            }
            applyRegex(kw, color: kwColor, options: .anchorsMatchLines)
            applyRegex("\"(?:\\\\.|[^\"\\\\])*\"|'(?:\\\\.|[^'\\\\])*'", color: strColor)
            applyRegex("#.*$", color: cmtColor, options: .anchorsMatchLines)

        case .sql:
            applyRegex("\\b(SELECT|FROM|WHERE|JOIN|LEFT|RIGHT|INNER|ON|GROUP|BY|ORDER|LIMIT|OFFSET|CREATE|TABLE|VIEW|INDEX|INSERT|INTO|VALUES|UPDATE|SET|DELETE|AS|AND|OR|NOT|NULL|PRAGMA)\\b",
                       color: kwColor, options: .caseInsensitive)
            applyRegex("'(?:''|[^'])*'", color: strColor)
            applyRegex("--.*$", color: cmtColor, options: .anchorsMatchLines)

        case .json:
            applyRegex("\"(?:\\\\.|[^\"\\\\])*\"(?=\\s*:)", color: keyColor)
            applyRegex(":\\s*\"(?:\\\\.|[^\"\\\\])*\"", color: strColor)
            applyRegex("\\b(true|false|null)\\b", color: kwColor)

        case .markdown:
            applyRegex("^#{1,6}\\s+.*$", color: kwColor, options: .anchorsMatchLines)
            applyRegex("`[^`]+`", color: keyColor)

        case .plist:
            applyRegex("</?[A-Za-z0-9_-]+>", color: kwColor)
            applyRegex("\"[^\"]*\"", color: strColor)

        case .plainText:
            break
        }
        return attr
    }

    // MARK: - Tree Mode (JSON / Plist)

    private func buildTree(from data: Data) {
        treeRoots.removeAll()
        if currentLanguage == .json, let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            treeRoots = Self.buildNodes(key: "root", value: obj)
        } else if currentLanguage == .plist, let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) {
            treeRoots = Self.buildNodes(key: "plist", value: obj)
        }
        outlineView.reloadData()
        for root in treeRoots {
            outlineView.expandItem(root)
        }
    }

    private static func buildNodes(key: String, value: Any) -> [VeloTreeNode] {
        if let dict = value as? [String: Any] {
            let children = dict.keys.sorted().flatMap { k -> [VeloTreeNode] in
                buildNodes(key: k, value: dict[k]!)
            }
            return [VeloTreeNode(key: key, valueSummary: "{\(dict.count) keys}", typeBadge: "Object", children: children)]
        }
        if let arr = value as? [Any] {
            let children = arr.enumerated().flatMap { idx, elem in
                buildNodes(key: "[\(idx)]", value: elem)
            }
            return [VeloTreeNode(key: key, valueSummary: "[\(arr.count) items]", typeBadge: "Array", children: children)]
        }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return [VeloTreeNode(key: key, valueSummary: num.boolValue ? "true" : "false", typeBadge: "Bool")]
            }
            return [VeloTreeNode(key: key, valueSummary: num.stringValue, typeBadge: "Number")]
        }
        if value is NSNull {
            return [VeloTreeNode(key: key, valueSummary: "null", typeBadge: "Null")]
        }
        if let s = value as? String {
            return [VeloTreeNode(key: key, valueSummary: s, typeBadge: "String")]
        }
        if let d = value as? Date {
            return [VeloTreeNode(key: key, valueSummary: d.ISO8601Format(), typeBadge: "Date")]
        }
        if let raw = value as? Data {
            return [VeloTreeNode(key: key, valueSummary: "<Data \(raw.count) B>", typeBadge: "Data")]
        }
        return [VeloTreeNode(key: key, valueSummary: String(describing: value), typeBadge: "Value")]
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if let node = item as? VeloTreeNode {
            return node.children.count
        }
        return treeRoots.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let node = item as? VeloTreeNode {
            return node.children[index]
        }
        return treeRoots[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? VeloTreeNode)?.children.isEmpty == false
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? VeloTreeNode, let colID = tableColumn?.identifier.rawValue else { return nil }
        let tf = NSTextField(labelWithString: "")
        tf.lineBreakMode = .byTruncatingTail
        tf.font = .monospacedSystemFont(ofSize: 11, weight: colID == "Key" ? .semibold : .regular)
        switch colID {
        case "Key": tf.stringValue = node.key
        case "Value": tf.stringValue = node.valueSummary
        case "Type":
            tf.stringValue = node.typeBadge
            tf.textColor = .secondaryLabelColor
        default: break
        }
        return tf
    }

    // MARK: - Tail -f (kqueue NOTE_WRITE)

    private func startTail() {
        stopTail()
        guard let url = currentURL else { return }
        let fd = open(url.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        tailFD = fd

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .delete, .rename],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            guard let self, let url = self.currentURL else { return }
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
            let tailOffset = size > UInt64(self.windowSizeBytes) ? (size - UInt64(self.windowSizeBytes)) : 0
            self.loadGeneration &+= 1
            self.loadWindow(url: url, offset: tailOffset, generation: self.loadGeneration)
            self.textView.scrollToEndOfDocument(nil)
        }
        source.setCancelHandler { [fd] in
            close(fd)
        }
        tailSource = source
        source.resume()
    }

    private func stopTail() {
        if let src = tailSource {
            tailSource = nil
            tailFD = -1
            src.cancel()
        } else if tailFD >= 0 {
            close(tailFD)
            tailFD = -1
        }
    }

    // MARK: - Actions

    @objc private func prevWindowPressed() {
        guard let url = currentURL, currentOffset > 0 else { return }
        let step = UInt64(windowSizeBytes)
        let newOffset = currentOffset > step ? (currentOffset - step) : 0
        loadGeneration &+= 1
        loadWindow(url: url, offset: newOffset, generation: loadGeneration)
    }

    @objc private func nextWindowPressed() {
        guard let url = currentURL else { return }
        let newOffset = currentOffset + UInt64(windowSizeBytes)
        guard newOffset < totalFileSize else { return }
        loadGeneration &+= 1
        loadWindow(url: url, offset: newOffset, generation: loadGeneration)
    }

    @objc private func tailToggled() {
        if tailToggle.state == .on {
            startTail()
        } else {
            stopTail()
        }
    }

    @objc private func wrapToggled() {
        isWordWrapped = wrapToggle.state == .on
        if isWordWrapped {
            textScrollView.hasHorizontalScroller = false
            textView.isHorizontallyResizable = false
            textView.textContainer?.widthTracksTextView = true
            textView.textContainer?.containerSize = NSSize(width: textScrollView.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        } else {
            textScrollView.hasHorizontalScroller = true
            textView.isHorizontallyResizable = true
            textView.textContainer?.widthTracksTextView = false
            textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        }
    }

    @objc private func modeChanged() {
        let showTree = modeControl.selectedSegment == 1
        textScrollView.isHidden = showTree
        treeScrollView.isHidden = !showTree
    }

    @objc private func runRegexFind() {
        findRanges.removeAll()
        currentFindIndex = 0
        let pattern = findField.stringValue
        guard !pattern.isEmpty,
              let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            findStatusLabel.stringValue = pattern.isEmpty ? "" : "Invalid regex"
            return
        }
        let full = NSRange(location: 0, length: (currentText as NSString).length)
        findRanges = rx.matches(in: currentText, options: [], range: full).map(\.range)
        if findRanges.isEmpty {
            findStatusLabel.stringValue = "0 matches"
        } else {
            highlightFindMatch(index: 0)
        }
    }

    @objc private func findPrevPressed() {
        guard !findRanges.isEmpty else { return }
        let idx = (currentFindIndex - 1 + findRanges.count) % findRanges.count
        highlightFindMatch(index: idx)
    }

    @objc private func findNextPressed() {
        guard !findRanges.isEmpty else { return }
        let idx = (currentFindIndex + 1) % findRanges.count
        highlightFindMatch(index: idx)
    }

    private func highlightFindMatch(index: Int) {
        currentFindIndex = index
        let r = findRanges[index]
        textView.setSelectedRange(r)
        textView.scrollRangeToVisible(r)
        textView.showFindIndicator(for: r)
        findStatusLabel.stringValue = "\(index + 1) / \(findRanges.count)"
    }
}
