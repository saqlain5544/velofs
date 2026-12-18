import AppKit
import Foundation
import VeloCoreSwift

@MainActor
public final class OmnibarToolbarView: NSView, NSTextFieldDelegate {
    public var onNavigateToURL: ((URL) -> Void)?
    public var onFuzzyQueryChanged: ((String) -> Void)?
    public var onContentSearchRequested: ((String) -> Void)?
    public var onClearFilter: (() -> Void)?
    public var onEditingEnded: (() -> Void)?
    public var onLayoutSelected: ((VeloLayoutMode) -> Void)?
    public var onJobsPillClicked: ((NSView) -> Void)?
    public var onBackClicked: (() -> Void)?
    public var onForwardClicked: (() -> Void)?

    private let backButton = NSButton()
    private let forwardButton = NSButton()
    private let breadcrumbStack = NSStackView()
    private let breadcrumbScroll = NSScrollView()
    private let editField = NSTextField()
    private let searchSpinner = NSProgressIndicator()
    private let omnibarBox = NSView()
    private let filterChipButton = NSButton(title: "", target: nil, action: nil)
    private let layoutSegment = NSSegmentedControl(
        labels: ["Outline", "Miller", "Dual", "Grid"],
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let jobsPillButton = NSButton(title: "Idle", target: nil, action: nil)

    private var currentURL: URL = FileManager.default.homeDirectoryForCurrentUser
    private var isEditingPath: Bool = false

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI() {
        wantsLayer = true

        backButton.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Back")
        backButton.bezelStyle = .texturedRounded
        backButton.isBordered = false
        backButton.target = self
        backButton.action = #selector(backPressed)

        forwardButton.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Forward")
        forwardButton.bezelStyle = .texturedRounded
        forwardButton.isBordered = false
        forwardButton.target = self
        forwardButton.action = #selector(forwardPressed)

        omnibarBox.wantsLayer = true
        omnibarBox.layer?.cornerRadius = 6
        omnibarBox.layer?.borderWidth = 1
        omnibarBox.translatesAutoresizingMaskIntoConstraints = false

        breadcrumbStack.orientation = .horizontal
        breadcrumbStack.alignment = .centerY
        breadcrumbStack.spacing = 2
        breadcrumbStack.translatesAutoresizingMaskIntoConstraints = false

        let docView = NSView()
        docView.translatesAutoresizingMaskIntoConstraints = false
        docView.addSubview(breadcrumbStack)

        breadcrumbScroll.drawsBackground = false
        breadcrumbScroll.hasHorizontalScroller = false
        breadcrumbScroll.hasVerticalScroller = false
        breadcrumbScroll.documentView = docView
        breadcrumbScroll.translatesAutoresizingMaskIntoConstraints = false

        editField.isBordered = false
        editField.drawsBackground = false
        editField.focusRingType = .none
        editField.usesSingleLineMode = true
        editField.lineBreakMode = .byTruncatingHead
        editField.font = VeloThemePalette.monoFont
        editField.placeholderString = "Fuzzy, /regex/i, or pipe: type:text | size:>1MB | contains:\"foo\""
        editField.delegate = self
        editField.isHidden = true
        editField.translatesAutoresizingMaskIntoConstraints = false

        searchSpinner.style = .spinning
        searchSpinner.controlSize = .small
        searchSpinner.isDisplayedWhenStopped = false
        searchSpinner.isHidden = true
        searchSpinner.translatesAutoresizingMaskIntoConstraints = false

        let clickGesture = NSClickGestureRecognizer(target: self, action: #selector(omnibarBackgroundClicked(_:)))
        clickGesture.delaysPrimaryMouseButtonEvents = false
        omnibarBox.addGestureRecognizer(clickGesture)

        omnibarBox.addSubview(breadcrumbScroll)
        omnibarBox.addSubview(editField)
        omnibarBox.addSubview(searchSpinner)

        filterChipButton.bezelStyle = .inline
        filterChipButton.font = VeloThemePalette.monoSmall
        filterChipButton.target = self
        filterChipButton.action = #selector(clearFilterPressed)
        filterChipButton.isHidden = true

        layoutSegment.selectedSegment = 0
        layoutSegment.segmentStyle = .texturedRounded
        layoutSegment.target = self
        layoutSegment.action = #selector(layoutChanged)

        jobsPillButton.bezelStyle = .recessed
        jobsPillButton.font = VeloThemePalette.monoDigitSmall
        jobsPillButton.target = self
        jobsPillButton.action = #selector(jobsPillPressed)

        let rootStack = NSStackView(views: [
            backButton,
            forwardButton,
            omnibarBox,
            filterChipButton,
            layoutSegment,
            jobsPillButton
        ])
        rootStack.orientation = .horizontal
        rootStack.alignment = .centerY
        rootStack.spacing = 6
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        rootStack.veloAllowSplitResize()
        addSubview(rootStack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 28),
            rootStack.topAnchor.constraint(equalTo: topAnchor),
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            rootStack.bottomAnchor.constraint(equalTo: bottomAnchor),

            omnibarBox.heightAnchor.constraint(equalToConstant: 24),
            omnibarBox.widthAnchor.constraint(greaterThanOrEqualToConstant: 180),

            breadcrumbScroll.topAnchor.constraint(equalTo: omnibarBox.topAnchor),
            breadcrumbScroll.leadingAnchor.constraint(equalTo: omnibarBox.leadingAnchor, constant: 6),
            breadcrumbScroll.trailingAnchor.constraint(equalTo: omnibarBox.trailingAnchor, constant: -24),
            breadcrumbScroll.bottomAnchor.constraint(equalTo: omnibarBox.bottomAnchor),

            breadcrumbStack.topAnchor.constraint(equalTo: docView.topAnchor),
            breadcrumbStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor),
            breadcrumbStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
            breadcrumbStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor),
            docView.heightAnchor.constraint(equalTo: breadcrumbScroll.heightAnchor),

            editField.centerYAnchor.constraint(equalTo: omnibarBox.centerYAnchor),
            editField.leadingAnchor.constraint(equalTo: omnibarBox.leadingAnchor, constant: 8),
            editField.trailingAnchor.constraint(equalTo: searchSpinner.leadingAnchor, constant: -4),

            searchSpinner.centerYAnchor.constraint(equalTo: omnibarBox.centerYAnchor),
            searchSpinner.trailingAnchor.constraint(equalTo: omnibarBox.trailingAnchor, constant: -6),
            searchSpinner.widthAnchor.constraint(equalToConstant: 14),
            searchSpinner.heightAnchor.constraint(equalToConstant: 14)
        ])

        applyTheme(VeloThemeManager.shared.palette)
        setDirectory(currentURL)
    }

    public func applyTheme(_ palette: VeloThemePalette) {
        omnibarBox.layer?.backgroundColor = palette.surface.cgColor
        omnibarBox.layer?.borderColor = palette.border.cgColor
        editField.textColor = palette.foreground
        rebuildBreadcrumbs()
    }

    public func setHistoryEnabled(canBack: Bool, canForward: Bool) {
        backButton.isEnabled = canBack
        forwardButton.isEnabled = canForward
    }

    public func setDirectory(_ url: URL) {
        currentURL = url
        if isEditingPath && window?.firstResponder !== editField.currentEditor() {
            isEditingPath = false
            editField.isHidden = true
            breadcrumbScroll.isHidden = false
            onEditingEnded?()
        }
        if !isEditingPath {
            editField.stringValue = url.path
        }
        rebuildBreadcrumbs()
    }

    public func setLayoutMode(_ mode: VeloLayoutMode) {
        switch mode {
        case .outline: layoutSegment.selectedSegment = 0
        case .miller: layoutSegment.selectedSegment = 1
        case .dualPane: layoutSegment.selectedSegment = 2
        case .grid: layoutSegment.selectedSegment = 3
        }
    }

    public func setActiveFilterChip(_ text: String?) {
        if let text, !text.isEmpty {
            filterChipButton.title = "\(text) ✕"
            filterChipButton.contentTintColor = nil
            filterChipButton.isHidden = false
        } else {
            filterChipButton.isHidden = true
        }
    }

    public func setSearching(_ active: Bool) {
        if active {
            searchSpinner.isHidden = false
            searchSpinner.startAnimation(nil)
        } else {
            searchSpinner.stopAnimation(nil)
            searchSpinner.isHidden = true
        }
    }

    public func setPipeStagePills(_ stages: [VeloPipeStageSummary], errorMessage: String?) {
        if let err = errorMessage, !err.isEmpty {
            filterChipButton.title = "⚠ \(err) ✕"
            filterChipButton.contentTintColor = .systemRed
            filterChipButton.isHidden = false
            return
        }
        guard !stages.isEmpty else {
            filterChipButton.isHidden = true
            return
        }
        let compact = stages.prefix(4).map(\.label).joined(separator: " ▸ ")
        let suffix = stages.count > 4 ? " +\(stages.count - 4)" : ""
        filterChipButton.title = "\(compact)\(suffix) ✕"
        filterChipButton.contentTintColor = .controlAccentColor
        filterChipButton.isHidden = false
    }

    public func updateJobsPill(activeCount: Int, mbps: Double) {
        if activeCount > 0 {
            if mbps > 0.1 {
                jobsPillButton.title = String(format: "%d I/O · %.0f MB/s", activeCount, mbps)
            } else {
                jobsPillButton.title = "\(activeCount) I/O Active"
            }
            jobsPillButton.contentTintColor = .systemBlue
        } else {
            let undoCount = VeloFileJobsManager.shared.undoHistory.filter { !$0.undone }.count
            jobsPillButton.title = undoCount > 0 ? "Jobs (\(undoCount))" : "Jobs"
            jobsPillButton.contentTintColor = .secondaryLabelColor
        }
    }

    public func beginEditing(prefill: String? = nil) {
        isEditingPath = true
        breadcrumbScroll.isHidden = true
        editField.isHidden = false
        editField.stringValue = prefill ?? currentURL.path
        window?.makeFirstResponder(editField)
        if prefill == nil {
            editField.selectText(nil)
        } else if let editor = editField.currentEditor() {
            editor.selectedRange = NSRange(location: editField.stringValue.count, length: 0)
        }
    }

    public func clearAndExitEditingIfNeeded() {
        filterChipButton.isHidden = true
        setSearching(false)
        if isEditingPath {
            isEditingPath = false
            editField.stringValue = currentURL.path
            editField.isHidden = true
            breadcrumbScroll.isHidden = false
            window?.makeFirstResponder(nil)
        }
    }

    public func endEditing() {
        isEditingPath = false
        editField.isHidden = true
        breadcrumbScroll.isHidden = false
        window?.makeFirstResponder(nil)
        onEditingEnded?()
    }

    private func rebuildBreadcrumbs() {
        for v in breadcrumbStack.arrangedSubviews {
            breadcrumbStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        let components = currentURL.pathComponents
        var runningPath = ""
        for (idx, comp) in components.enumerated() {
            if idx == 0 && comp == "/" {
                runningPath = "/"
            } else if runningPath == "/" {
                runningPath = "/" + comp
            } else {
                runningPath += "/" + comp
            }
            let targetURL = URL(fileURLWithPath: runningPath, isDirectory: true)
            let btn = NSButton(title: comp, target: self, action: #selector(breadcrumbPressed(_:)))
            btn.bezelStyle = .inline
            btn.isBordered = false
            btn.font = idx == components.count - 1 ? VeloThemePalette.uiSmallBold : VeloThemePalette.uiSmall
            btn.contentTintColor = idx == components.count - 1 ? VeloThemeManager.shared.palette.foreground : VeloThemeManager.shared.palette.secondaryForeground
            btn.identifier = NSUserInterfaceItemIdentifier(targetURL.path)
            breadcrumbStack.addArrangedSubview(btn)

            if idx < components.count - 1 {
                let sep = NSTextField(labelWithString: "›")
                sep.font = VeloThemePalette.uiSmall
                sep.textColor = .tertiaryLabelColor
                breadcrumbStack.addArrangedSubview(sep)
            }
        }
    }

    // MARK: - NSTextFieldDelegate

    private func looksLikeFilesystemPath(_ val: String) -> Bool {
        if val == "~" || val.hasPrefix("~/") { return true }
        guard val.hasPrefix("/") else { return false }
        // If it contains a pipe `|` or regex syntax `/pattern/flags` (not an existing path), treat as query!
        if val.contains("|") { return false }
        if FileManager.default.fileExists(atPath: val) { return true }
        // Check if parent directory exists (user typing a path like `/Users/saqlain/fast`)
        if val.count > 1 {
            let parent = (val as NSString).deletingLastPathComponent
            if parent.count > 1 && FileManager.default.fileExists(atPath: parent) {
                return true
            }
        }
        return false
    }

    public func controlTextDidChange(_ obj: Notification) {
        let val = editField.stringValue
        if val.isEmpty {
            onFuzzyQueryChanged?("")
            return
        }
        if looksLikeFilesystemPath(val) {
            return
        }
        let query = val.hasPrefix("?") ? String(val.dropFirst()) : val
        onFuzzyQueryChanged?(query)
    }

    public func controlTextDidEndEditing(_ obj: Notification) {
        guard isEditingPath else { return }
        isEditingPath = false
        editField.isHidden = true
        breadcrumbScroll.isHidden = false
        onEditingEnded?()
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            endEditing()
            onClearFilter?()
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            submitOmnibarText(editField.stringValue)
            return true
        }
        return false
    }

    private func submitOmnibarText(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            endEditing()
            onClearFilter?()
            return
        }
        // Only treat `@pattern` as standalone bottom grep panel when there are no pipe stages
        if trimmed.hasPrefix("@") && !trimmed.contains("|") {
            let pattern = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
            endEditing()
            if !pattern.isEmpty {
                onContentSearchRequested?(pattern)
            }
            return
        }
        if (trimmed.hasPrefix("/") || trimmed.hasPrefix("~")) && !trimmed.contains("|") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir) {
                endEditing()
                let url = URL(fileURLWithPath: expanded, isDirectory: isDir.boolValue)
                onNavigateToURL?(isDir.boolValue ? url : url.deletingLastPathComponent())
                return
            }
        }
        let query = trimmed.hasPrefix("?") ? String(trimmed.dropFirst()) : trimmed
        onFuzzyQueryChanged?(query)
        endEditing()
    }

    // MARK: - Actions

    @objc private func breadcrumbPressed(_ sender: NSButton) {
        guard let path = sender.identifier?.rawValue else { return }
        onNavigateToURL?(URL(fileURLWithPath: path, isDirectory: true))
    }

    @objc private func omnibarBackgroundClicked(_ recognizer: NSClickGestureRecognizer) {
        let pt = recognizer.location(in: omnibarBox)
        if let hit = omnibarBox.hitTest(pt), hit is NSButton {
            return
        }
        beginEditing()
    }

    @objc private func clearFilterPressed() {
        onClearFilter?()
    }

    @objc private func layoutChanged() {
        let modes: [VeloLayoutMode] = [.outline, .miller, .dualPane, .grid]
        let idx = layoutSegment.selectedSegment
        if idx >= 0 && idx < modes.count {
            onLayoutSelected?(modes[idx])
        }
    }

    @objc private func jobsPillPressed() {
        onJobsPillClicked?(jobsPillButton)
    }

    @objc private func backPressed() {
        onBackClicked?()
    }

    @objc private func forwardPressed() {
        onForwardClicked?()
    }
}
