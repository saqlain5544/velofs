import AppKit
import CVeloCore
import Foundation
import VeloCoreSwift

@MainActor
public final class WorkspaceTabController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    public struct TabSession {
        public let id: UUID
        public var layoutMode: VeloLayoutMode
        public let primaryPane: SinglePaneBrowserViewController
        public var dualSplitVC: DualPaneSplitViewController?
    }

    public var onDirectoryChanged: ((URL, Bool, Bool) -> Void)?
    public var onLayoutChanged: ((VeloLayoutMode) -> Void)?
    public var onSelectionChanged: (([BrowserFileItem], VeloArenaHandle?) -> Void)?
    public var onSearchStateChanged: (([VeloPipeStageSummary], String?, String?) -> Void)?
    public var onSearchBannerUpdated: ((VeloSearchBannerState) -> Void)?
    public var onRequestCommand: ((String, [BrowserFileItem]) -> Void)?
    public var onOpenFile: ((URL) -> Void)?

    private let initialDirectory: URL
    private var tabs: [TabSession] = []
    private var activeTabIndex: Int = 0

    private let tabStripView = NSView()
    private let tabButtonsStack = NSStackView()
    private let newTabButton = NSButton(title: "+", target: nil, action: nil)
    private let searchBanner = SearchStatusBannerView(frame: .zero)
    private var searchBannerHeightConstraint: NSLayoutConstraint?
    private let contentHost = NSView()
    private let contentSearchPanel = NSView()
    private let contentSearchHeader = NSTextField(labelWithString: "")
    private let contentSearchTable = NSTableView()
    private let closeContentSearchBtn = NSButton(title: "✕", target: nil, action: nil)
    private var contentMatches: [VeloContentMatchItem] = []
    private var contentPanelHeightConstraint: NSLayoutConstraint?

    public let statusBar = StatusChordBarView(frame: .zero)
    private weak var activeHostedView: NSView?

    public init(initialDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.initialDirectory = initialDirectory
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 640))
        root.wantsLayer = true
        self.view = root
        setupUI(in: root)
        openNewTab(at: initialDirectory)
    }

    private func setupUI(in root: NSView) {
        tabStripView.wantsLayer = true
        tabStripView.translatesAutoresizingMaskIntoConstraints = false

        tabButtonsStack.orientation = .horizontal
        tabButtonsStack.alignment = .centerY
        tabButtonsStack.spacing = 4
        tabButtonsStack.translatesAutoresizingMaskIntoConstraints = false
        tabButtonsStack.veloAllowSplitResize()

        newTabButton.bezelStyle = .inline
        newTabButton.font = .systemFont(ofSize: 13, weight: .medium)
        newTabButton.target = self
        newTabButton.action = #selector(newTabPressed)
        newTabButton.translatesAutoresizingMaskIntoConstraints = false

        let tabBorder = NSBox()
        tabBorder.boxType = .separator
        tabBorder.translatesAutoresizingMaskIntoConstraints = false

        tabStripView.addSubview(tabButtonsStack)
        tabStripView.addSubview(newTabButton)
        tabStripView.addSubview(tabBorder)

        searchBanner.isHidden = true
        searchBanner.translatesAutoresizingMaskIntoConstraints = false
        searchBanner.onScopeChanged = { [weak self] hereOnly in
            self?.activePane?.setSearchScopeHereOnly(hereOnly)
        }
        searchBanner.onClearRequested = { [weak self] in
            self?.activePane?.applyFuzzyFilter(query: "", globalScope: false)
        }

        contentHost.translatesAutoresizingMaskIntoConstraints = false
        setupContentSearchPanel()
        statusBar.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(tabStripView)
        root.addSubview(searchBanner)
        root.addSubview(contentHost)
        root.addSubview(contentSearchPanel)
        root.addSubview(statusBar)

        let bannerH = searchBanner.heightAnchor.constraint(equalToConstant: 0)
        self.searchBannerHeightConstraint = bannerH
        let panelH = contentSearchPanel.heightAnchor.constraint(equalToConstant: 0)
        self.contentPanelHeightConstraint = panelH

        NSLayoutConstraint.activate([
            tabStripView.topAnchor.constraint(equalTo: root.topAnchor),
            tabStripView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            tabStripView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            tabStripView.heightAnchor.constraint(equalToConstant: 26),

            tabButtonsStack.topAnchor.constraint(equalTo: tabStripView.topAnchor, constant: 2),
            tabButtonsStack.bottomAnchor.constraint(equalTo: tabBorder.topAnchor, constant: -2),
            tabButtonsStack.leadingAnchor.constraint(equalTo: tabStripView.leadingAnchor, constant: 8),

            newTabButton.centerYAnchor.constraint(equalTo: tabStripView.centerYAnchor),
            newTabButton.leadingAnchor.constraint(equalTo: tabButtonsStack.trailingAnchor, constant: 6),
            newTabButton.trailingAnchor.constraint(lessThanOrEqualTo: tabStripView.trailingAnchor, constant: -8),

            tabBorder.leadingAnchor.constraint(equalTo: tabStripView.leadingAnchor),
            tabBorder.trailingAnchor.constraint(equalTo: tabStripView.trailingAnchor),
            tabBorder.bottomAnchor.constraint(equalTo: tabStripView.bottomAnchor),

            searchBanner.topAnchor.constraint(equalTo: tabStripView.bottomAnchor),
            searchBanner.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            searchBanner.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bannerH,

            contentHost.topAnchor.constraint(equalTo: searchBanner.bottomAnchor),
            contentHost.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            contentHost.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            contentHost.bottomAnchor.constraint(equalTo: contentSearchPanel.topAnchor),

            contentSearchPanel.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            contentSearchPanel.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            contentSearchPanel.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            panelH,

            statusBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        applyTheme(VeloThemeManager.shared.palette)
    }

    private func setupContentSearchPanel() {
        contentSearchPanel.wantsLayer = true
        contentSearchPanel.isHidden = true
        contentSearchPanel.translatesAutoresizingMaskIntoConstraints = false

        contentSearchHeader.font = VeloThemePalette.monoSmall
        contentSearchHeader.textColor = .secondaryLabelColor

        closeContentSearchBtn.bezelStyle = .inline
        closeContentSearchBtn.target = self
        closeContentSearchBtn.action = #selector(closeContentSearch)

        let topBar = NSStackView(views: [contentSearchHeader, NSView(), closeContentSearchBtn])
        topBar.orientation = .horizontal
        topBar.alignment = .centerY
        topBar.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 10)
        topBar.translatesAutoresizingMaskIntoConstraints = false
        topBar.veloAllowSplitResize()

        let colFile = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("file"))
        colFile.title = "File : Line"
        colFile.width = 240
        let colLine = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("preview"))
        colLine.title = "Matched Line"
        colLine.width = 480
        contentSearchTable.addTableColumn(colFile)
        contentSearchTable.addTableColumn(colLine)
        contentSearchTable.rowHeight = 22
        contentSearchTable.dataSource = self
        contentSearchTable.delegate = self
        contentSearchTable.target = self
        contentSearchTable.doubleAction = #selector(contentMatchDoubleClicked)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.documentView = contentSearchTable
        scroll.translatesAutoresizingMaskIntoConstraints = false

        contentSearchPanel.addSubview(topBar)
        contentSearchPanel.addSubview(scroll)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: contentSearchPanel.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: contentSearchPanel.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: contentSearchPanel.trailingAnchor),

            scroll.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: contentSearchPanel.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: contentSearchPanel.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: contentSearchPanel.bottomAnchor)
        ])
    }

    // MARK: - Active Tab & Pane Accessors

    public var activeTab: TabSession? {
        guard activeTabIndex >= 0 && activeTabIndex < tabs.count else { return nil }
        return tabs[activeTabIndex]
    }

    public var activePane: SinglePaneBrowserViewController? {
        guard let tab = activeTab else { return nil }
        if tab.layoutMode == .dualPane, let dual = tab.dualSplitVC {
            return dual.activePane
        }
        return tab.primaryPane
    }

    public var oppositePane: SinglePaneBrowserViewController? {
        guard let tab = activeTab, tab.layoutMode == .dualPane, let dual = tab.dualSplitVC else {
            return nil
        }
        return dual.inactivePane
    }

    // MARK: - Tab Management

    public func openNewTab(at url: URL) {
        let primary = SinglePaneBrowserViewController(initialDirectory: url, showPaneHeader: false)
        wirePane(primary)

        let session = TabSession(
            id: UUID(),
            layoutMode: .outline,
            primaryPane: primary,
            dualSplitVC: nil
        )
        tabs.append(session)
        selectTab(at: tabs.count - 1)
    }

    public func closeActiveTab() {
        guard tabs.count > 1 else { return }
        _ = tabs.remove(at: activeTabIndex)
        let nextIdx = min(activeTabIndex, tabs.count - 1)
        selectTab(at: nextIdx)
    }

    public func selectNextTab() {
        guard tabs.count > 1 else { return }
        selectTab(at: (activeTabIndex + 1) % tabs.count)
    }

    public func selectPreviousTab() {
        guard tabs.count > 1 else { return }
        selectTab(at: (activeTabIndex - 1 + tabs.count) % tabs.count)
    }

    public func selectTab(at index: Int) {
        guard index >= 0 && index < tabs.count else { return }
        activeTabIndex = index
        let tab = tabs[index]
        if tab.layoutMode == .dualPane, let dual = tab.dualSplitVC {
            hostView(dual.view)
        } else {
            hostView(tab.primaryPane.view)
        }
        rebuildTabStrip()
        if let pane = activePane {
            onDirectoryChanged?(pane.currentDirectory, pane.canGoBack, pane.canGoForward)
            onLayoutChanged?(tab.layoutMode)
            onSelectionChanged?(pane.selectedItems(), pane.arena)
        }
    }

    public func setLayoutMode(_ mode: VeloLayoutMode) {
        guard activeTabIndex >= 0 && activeTabIndex < tabs.count else { return }
        tabs[activeTabIndex].layoutMode = mode

        if mode == .dualPane {
            if tabs[activeTabIndex].dualSplitVC == nil {
                let leftDir = tabs[activeTabIndex].primaryPane.currentDirectory
                let dual = DualPaneSplitViewController(leftDirectory: leftDir, rightDirectory: leftDir)
                wirePane(dual.leftPane)
                wirePane(dual.rightPane)
                dual.onActivePaneChanged = { [weak self] pane in
                    guard let self else { return }
                    self.onDirectoryChanged?(pane.currentDirectory, pane.canGoBack, pane.canGoForward)
                    self.onSelectionChanged?(pane.selectedItems(), pane.arena)
                }
                tabs[activeTabIndex].dualSplitVC = dual
            }
            if let dual = tabs[activeTabIndex].dualSplitVC {
                hostView(dual.view)
                dual.setActivePane(dual.activePane)
            }
        } else {
            let primary = tabs[activeTabIndex].primaryPane
            primary.setLayoutMode(mode)
            hostView(primary.view)
        }

        onLayoutChanged?(mode)
        rebuildTabStrip()
    }

    public func toggleDualPane() {
        guard let tab = activeTab else { return }
        setLayoutMode(tab.layoutMode == .dualPane ? .outline : .dualPane)
    }

    public func switchActivePaneFocus() {
        guard let tab = activeTab, tab.layoutMode == .dualPane else { return }
        tab.dualSplitVC?.toggleActivePane()
    }

    public func applyConfig(_ config: VeloConfig) {
        for tab in tabs {
            tab.primaryPane.applyConfig(config)
            tab.dualSplitVC?.leftPane.applyConfig(config)
            tab.dualSplitVC?.rightPane.applyConfig(config)
        }
    }

    public func applyTheme(_ palette: VeloThemePalette) {
        tabStripView.layer?.backgroundColor = palette.surface.cgColor
        searchBanner.applyTheme(palette)
        contentSearchPanel.layer?.backgroundColor = palette.elevatedSurface.cgColor
        statusBar.applyTheme(palette)
        rebuildTabStrip()
    }

    // MARK: - Content Search (@ / ⌘⇧F)

    public func runContentSearch(pattern: String) {
        guard let rootDir = activePane?.currentDirectory else { return }
        contentSearchHeader.stringValue = "Searching \"\(pattern)\" in \(rootDir.lastPathComponent)..."
        contentSearchPanel.isHidden = false
        contentPanelHeightConstraint?.constant = 180

        let rootPath = rootDir.path
        VeloBackgroundQueues.vfsIO.async { [weak self] in
            let output = try? VeloVFS.contentSearch(rootOrFile: rootPath, pattern: pattern, useRegex: false, caseSensitive: false, maxMatches: 1000)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.contentMatches = output?.matches ?? []
                if let out = output {
                    self.contentSearchHeader.stringValue = String(
                        format: "%d match(es) across %d files (skipped %d dataless, %d binary) in %.1f ms",
                        out.matches.count,
                        out.filesScanned,
                        out.filesSkippedDataless,
                        out.filesSkippedBinary,
                        out.elapsedMs
                    )
                } else {
                    self.contentSearchHeader.stringValue = "Search failed"
                }
                self.contentSearchTable.reloadData()
            }
        }
    }

    @objc private func closeContentSearch() {
        contentSearchPanel.isHidden = true
        contentPanelHeightConstraint?.constant = 0
        contentMatches = []
        contentSearchTable.reloadData()
    }

    @objc private func contentMatchDoubleClicked() {
        let row = contentSearchTable.clickedRow >= 0 ? contentSearchTable.clickedRow : contentSearchTable.selectedRow
        guard row >= 0 && row < contentMatches.count else { return }
        let match = contentMatches[row]
        let fileURL = URL(fileURLWithPath: match.filePath)
        onOpenFile?(fileURL)
    }

    // MARK: - Private Helpers

    private func wirePane(_ pane: SinglePaneBrowserViewController) {
        pane.onDirectoryChanged = { [weak self, weak pane] url in
            guard let self, let pane, self.activePane === pane else { return }
            self.onDirectoryChanged?(url, pane.canGoBack, pane.canGoForward)
            self.rebuildTabStrip()
        }
        pane.onSelectionChanged = { [weak self, weak pane] sel in
            guard let self, let pane, self.activePane === pane else { return }
            self.onSelectionChanged?(sel, pane.arena)
        }
        pane.onTelemetryUpdated = { [weak self, weak pane] total, selCount, selBytes, indexed, fuzzyMs in
            guard let self, let pane, self.activePane === pane else { return }
            self.statusBar.updateSelectionStats(
                totalItems: total,
                selectedCount: selCount,
                selectedBytes: selBytes,
                indexedCount: indexed,
                fuzzyMs: fuzzyMs
            )
        }
        pane.onSearchStateChanged = { [weak self, weak pane] stages, err, status in
            guard let self, let pane, self.activePane === pane else { return }
            self.onSearchStateChanged?(stages, err, status)
            if let status {
                self.statusBar.updateTelemetryOverride(status)
            } else {
                self.statusBar.updateTelemetryOverride(nil)
            }
        }
        pane.onSearchBannerUpdated = { [weak self, weak pane] state in
            guard let self, let pane, self.activePane === pane else { return }
            if state.isActive {
                self.searchBanner.isHidden = false
                self.searchBannerHeightConstraint?.constant = 30
                self.searchBanner.update(state: state)
            } else {
                self.searchBanner.isHidden = true
                self.searchBannerHeightConstraint?.constant = 0
            }
            self.onSearchBannerUpdated?(state)
        }
        pane.onRequestAction = { [weak self] actionID, items in
            self?.onRequestCommand?(actionID, items)
        }
        pane.onOpenFileRequested = { [weak self] url in
            self?.onOpenFile?(url)
        }
    }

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

    private func rebuildTabStrip() {
        for v in tabButtonsStack.arrangedSubviews {
            tabButtonsStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        let pal = VeloThemeManager.shared.palette
        for (idx, tab) in tabs.enumerated() {
            let dir = (tab.layoutMode == .dualPane ? tab.dualSplitVC?.activePane.currentDirectory : nil) ?? tab.primaryPane.currentDirectory
            let name = dir.lastPathComponent.isEmpty ? dir.path : dir.lastPathComponent
            let btn = NSButton(title: name, target: self, action: #selector(tabButtonPressed(_:)))
            btn.tag = idx
            btn.bezelStyle = .recessed
            btn.font = idx == activeTabIndex ? VeloThemePalette.uiSmallBold : VeloThemePalette.uiSmall
            btn.contentTintColor = idx == activeTabIndex ? pal.accent : pal.secondaryForeground
            tabButtonsStack.addArrangedSubview(btn)
        }
    }

    @objc private func tabButtonPressed(_ sender: NSButton) {
        selectTab(at: sender.tag)
    }

    @objc private func newTabPressed() {
        let dir = activePane?.currentDirectory ?? FileManager.default.homeDirectoryForCurrentUser
        openNewTab(at: dir)
    }

    // MARK: - Content Search Table

    public func numberOfRows(in tableView: NSTableView) -> Int {
        contentMatches.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < contentMatches.count, let id = tableColumn?.identifier.rawValue else { return nil }
        let m = contentMatches[row]
        let lbl = NSTextField(labelWithString: "")
        lbl.font = VeloThemePalette.monoSmall
        lbl.lineBreakMode = .byTruncatingMiddle
        if id == "file" {
            let name = URL(fileURLWithPath: m.filePath).lastPathComponent
            lbl.stringValue = "\(name):\(m.lineNumber)"
        } else {
            lbl.stringValue = m.linePreview
        }
        return lbl
    }
}
