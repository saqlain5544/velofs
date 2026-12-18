import AppKit
import CVeloCore
import Foundation
import VeloCoreSwift

private final class EventMonitorBox: @unchecked Sendable {
    var monitor: Any?
    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }
}

@MainActor
private final class RightInspectorPreviewController: NSViewController {
    let previewVC = UniversalPreviewViewController()
    let inspectorVC = DeepMetadataInspectorViewController()

    private let modeSegment = NSSegmentedControl(labels: ["Preview", "Inspector", "Split"], trackingMode: .selectOne, target: nil, action: nil)
    private let splitVC = NSSplitViewController()
    private var previewItem: NSSplitViewItem!
    private var inspectorItem: NSSplitViewItem!
    private var hasAppliedInitialSplit = false

    init() {
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: 680))
        self.view = root

        modeSegment.selectedSegment = 2
        modeSegment.segmentStyle = .texturedRounded
        modeSegment.controlSize = .small
        modeSegment.target = self
        modeSegment.action = #selector(modeChanged)

        let topBar = NSView()
        topBar.translatesAutoresizingMaskIntoConstraints = false
        modeSegment.translatesAutoresizingMaskIntoConstraints = false
        topBar.addSubview(modeSegment)
        NSLayoutConstraint.activate([
            modeSegment.centerXAnchor.constraint(equalTo: topBar.centerXAnchor),
            modeSegment.centerYAnchor.constraint(equalTo: topBar.centerYAnchor)
        ])

        let div = NSBox()
        div.boxType = .separator
        div.translatesAutoresizingMaskIntoConstraints = false

        splitVC.splitView.isVertical = false
        splitVC.splitView.dividerStyle = .thin
        previewItem = NSSplitViewItem(viewController: previewVC)
        previewItem.minimumThickness = 120
        previewItem.holdingPriority = .defaultLow
        previewItem.canCollapse = true
        inspectorItem = NSSplitViewItem(viewController: inspectorVC)
        inspectorItem.minimumThickness = 120
        inspectorItem.holdingPriority = .defaultLow
        inspectorItem.canCollapse = true
        splitVC.addSplitViewItem(previewItem)
        splitVC.addSplitViewItem(inspectorItem)
        addChild(splitVC)

        let splitView = splitVC.view
        splitView.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(topBar)
        root.addSubview(div)
        root.addSubview(splitView)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: root.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 28),

            div.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            div.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            div.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            splitView.topAnchor.constraint(equalTo: div.bottomAnchor),
            splitView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            splitView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            splitView.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        showMode(2)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if !hasAppliedInitialSplit {
            scheduleInitialSplitPosition()
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        if !hasAppliedInitialSplit && splitVC.splitView.bounds.height > 300 {
            scheduleInitialSplitPosition()
        }
    }

    private func scheduleInitialSplitPosition() {
        let hNow = splitVC.splitView.bounds.height
        if hNow > 300 {
            hasAppliedInitialSplit = true
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let h = self.splitVC.splitView.bounds.height
            guard h > 300, self.modeSegment.selectedSegment == 2 else { return }
            self.hasAppliedInitialSplit = true
            let pos = floor(h * 0.54)
            self.splitVC.splitView.setPosition(pos, ofDividerAt: 0)
        }
    }

    func showInspectorMode() {
        let next = (modeSegment.selectedSegment == 1) ? 2 : 1
        modeSegment.selectedSegment = next
        showMode(next)
    }

    func updateSelection(url: URL?, arenaHandle: VeloArenaHandle?, nodeID: UInt32, highlightLine: UInt64? = nil) {
        if let url {
            previewVC.preview(url: url, arenaHandle: arenaHandle, nodeID: nodeID, highlightLine: highlightLine)
            inspectorVC.inspect(url: url, arenaHandle: arenaHandle, nodeID: nodeID)
        } else {
            previewVC.clear()
            inspectorVC.clear()
        }
    }

    @objc private func modeChanged() {
        showMode(modeSegment.selectedSegment)
    }

    private func showMode(_ idx: Int) {
        switch idx {
        case 0: // Preview only
            previewItem.isCollapsed = false
            inspectorItem.isCollapsed = true
        case 1: // Inspector only
            previewItem.isCollapsed = true
            inspectorItem.isCollapsed = false
        default: // Split (Preview + Inspector)
            previewItem.isCollapsed = false
            inspectorItem.isCollapsed = false
            let h = splitVC.splitView.bounds.height
            if h > 400 {
                let topH = previewVC.view.bounds.height
                let botH = inspectorVC.view.bounds.height
                if topH < 120 || botH < 120 {
                    splitVC.splitView.setPosition(floor(h * 0.54), ofDividerAt: 0)
                }
            }
        }
    }
}

@MainActor
public final class VeloWindowController: NSWindowController, NSToolbarDelegate {
    private let splitVC = NSSplitViewController()
    private let sidebarVC = PlacesSidebarViewController()
    private let workspaceVC: WorkspaceTabController
    private let rightPanelVC = RightInspectorPreviewController()

    private var sidebarSplitItem: NSSplitViewItem!
    private var centerSplitItem: NSSplitViewItem!
    private var rightSplitItem: NSSplitViewItem!

    private let omnibarView = OmnibarToolbarView(frame: .zero)
    private let keymapEngine: KeymapEngine
    private lazy var commandPalette = CommandPaletteWindowController()
    private lazy var preferencesStudio = PreferencesStudioWindowController()
    private var jobsPopover: NSPopover?

    private let eventMonitorBox = EventMonitorBox()
    private var configObserverToken: UUID?
    private var jobsObserverToken: UUID?
    private var isZenPreviewMaximized = false

    public init(initialDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        let cfg = VeloConfigManager.shared.config
        self.keymapEngine = KeymapEngine(config: cfg)
        self.workspaceVC = WorkspaceTabController(initialDirectory: initialDirectory)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1360, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "VeloFS"
        window.titleVisibility = .hidden
        window.toolbarStyle = .unifiedCompact
        window.minSize = NSSize(width: 960, height: 580)
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)

        setupSplitHierarchy(in: window)
        setupToolbar(in: window)
        wireControllers()
        installKeyboardMonitor()
        applyConfig(cfg)

        configObserverToken = VeloConfigManager.shared.addObserver { [weak self] updated in
            self?.applyConfig(updated)
        }
        jobsObserverToken = VeloFileJobsManager.shared.addObserver { [weak self] in
            self?.updateJobsPill()
        }

        if VeloPermissions.shouldShowNonNaggingBanner {
            presentSingleNonNaggingFDACheck()
        }
    }

    public func openDirectory(_ url: URL) {
        workspaceVC.activePane?.navigate(to: url)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupSplitHierarchy(in window: NSWindow) {
        splitVC.splitView.isVertical = true
        splitVC.splitView.dividerStyle = .thin

        sidebarSplitItem = NSSplitViewItem(sidebarWithViewController: sidebarVC)
        sidebarSplitItem.minimumThickness = 140
        sidebarSplitItem.maximumThickness = 420
        sidebarSplitItem.holdingPriority = NSLayoutConstraint.Priority(251)
        sidebarSplitItem.canCollapse = true

        centerSplitItem = NSSplitViewItem(viewController: workspaceVC)
        centerSplitItem.minimumThickness = 240
        centerSplitItem.holdingPriority = .defaultLow

        rightSplitItem = NSSplitViewItem(viewController: rightPanelVC)
        rightSplitItem.minimumThickness = 240
        rightSplitItem.maximumThickness = 960
        rightSplitItem.holdingPriority = NSLayoutConstraint.Priority(251)
        rightSplitItem.canCollapse = true

        splitVC.addSplitViewItem(sidebarSplitItem)
        splitVC.addSplitViewItem(centerSplitItem)
        splitVC.addSplitViewItem(rightSplitItem)

        window.contentViewController = splitVC
        window.setContentSize(NSSize(width: 1360, height: 820))
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let w = self.splitVC.splitView.bounds.width
            if w > 900 {
                self.splitVC.splitView.setPosition(185, ofDividerAt: 0)
                self.splitVC.splitView.setPosition(w - 460, ofDividerAt: 1)
            }
        }
    }

    private func setupToolbar(in window: NSWindow) {
        let toolbar = NSToolbar(identifier: "VeloMainToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
    }

    private func wireControllers() {
        sidebarVC.onSelectLocation = { [weak self] url in
            self?.workspaceVC.activePane?.navigate(to: url)
        }
        sidebarVC.onSelectSmartSearch = { [weak self] preset in
            self?.omnibarView.setActiveFilterChip(preset.name)
            self?.workspaceVC.activePane?.applyFuzzyFilter(query: preset.query, globalScope: false)
        }

        omnibarView.onNavigateToURL = { [weak self] url in
            self?.workspaceVC.activePane?.navigate(to: url)
        }
        omnibarView.onFuzzyQueryChanged = { [weak self] query in
            self?.workspaceVC.activePane?.applyFuzzyFilter(query: query, globalScope: false)
        }
        omnibarView.onContentSearchRequested = { [weak self] pattern in
            self?.workspaceVC.runContentSearch(pattern: pattern)
        }
        omnibarView.onClearFilter = { [weak self] in
            self?.omnibarView.setActiveFilterChip(nil)
            self?.workspaceVC.activePane?.applyFuzzyFilter(query: "", globalScope: false)
            self?.keymapEngine.setMode(.normal)
        }
        omnibarView.onEditingEnded = { [weak self] in
            self?.keymapEngine.setMode(.normal)
        }
        omnibarView.onLayoutSelected = { [weak self] mode in
            self?.workspaceVC.setLayoutMode(mode)
        }
        omnibarView.onBackClicked = { [weak self] in
            self?.workspaceVC.activePane?.goBack()
        }
        omnibarView.onForwardClicked = { [weak self] in
            self?.workspaceVC.activePane?.goForward()
        }
        omnibarView.onJobsPillClicked = { [weak self] anchor in
            self?.toggleJobsPopover(relativeTo: anchor)
        }

        workspaceVC.onDirectoryChanged = { [weak self] url, canBack, canForward in
            self?.omnibarView.setDirectory(url)
            self?.omnibarView.setHistoryEnabled(canBack: canBack, canForward: canForward)
            self?.sidebarVC.recordRecentWorkspace(url)
            self?.window?.title = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
        }
        workspaceVC.onLayoutChanged = { [weak self] mode in
            self?.omnibarView.setLayoutMode(mode)
        }
        workspaceVC.onSelectionChanged = { [weak self] selected, arenaHandle in
            guard let self else { return }
            if let first = selected.first {
                self.rightPanelVC.updateSelection(
                    url: first.url,
                    arenaHandle: arenaHandle,
                    nodeID: first.nodeID,
                    highlightLine: first.contentMatchLine
                )
            } else {
                self.rightPanelVC.updateSelection(url: nil, arenaHandle: nil, nodeID: VELO_NODE_INVALID)
            }
        }
        workspaceVC.onSearchStateChanged = { [weak self] stages, err, _ in
            self?.omnibarView.setPipeStagePills(stages, errorMessage: err)
        }
        workspaceVC.onSearchBannerUpdated = { [weak self] state in
            guard let self else { return }
            self.omnibarView.setSearching(state.isActive && (state.isSearching || state.isCrawling))
            if !state.isActive {
                self.omnibarView.clearAndExitEditingIfNeeded()
                self.keymapEngine.setMode(.normal)
            }
        }
        workspaceVC.onRequestCommand = { [weak self] cmdID, items in
            self?.executeCommand(id: cmdID, explicitSelection: items)
        }
        workspaceVC.onOpenFile = { [weak self] url in
            self?.openFileWithDefaultApp(url)
        }

        rightPanelVC.previewVC.onToggleZenMaximize = { [weak self] in
            self?.toggleZenPreview()
        }
        rightPanelVC.previewVC.onOpenInEditor = { [weak self] url in
            self?.openFileWithDefaultApp(url)
        }
        rightPanelVC.previewVC.onNavigateToSubdirectory = { [weak self] url in
            self?.workspaceVC.activePane?.navigate(to: url)
        }
        rightPanelVC.previewVC.onRequestDownloadDataless = { url in
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        }

        rightPanelVC.inspectorVC.onRevealHardlink = { [weak self] url in
            self?.workspaceVC.activePane?.navigate(to: url.deletingLastPathComponent())
        }
        rightPanelVC.inspectorVC.onTagOrCommentUpdated = { [weak self] _ in
            self?.workspaceVC.activePane?.reloadCurrentDirectory()
        }

        keymapEngine.onModeChanged = { [weak self] mode in
            self?.workspaceVC.statusBar.updateMode(mode, profile: VeloConfigManager.shared.config.keymapProfile)
        }
        keymapEngine.onPendingHintsChanged = { [weak self] prefix, hints in
            self?.workspaceVC.statusBar.updateChordHints(prefix: prefix, hints: hints)
        }

        commandPalette.onExecuteCommand = { [weak self] cmd in
            self?.executeCommand(id: cmd.id, explicitSelection: nil)
        }

        VeloFileJobsManager.shared.onDirectoryDidMutate = { [weak self] dirURL in
            guard let self else { return }
            if self.workspaceVC.activePane?.currentDirectory.path == dirURL.path {
                self.workspaceVC.activePane?.reloadCurrentDirectory()
            }
            if self.workspaceVC.oppositePane?.currentDirectory.path == dirURL.path {
                self.workspaceVC.oppositePane?.reloadCurrentDirectory()
            }
        }

        // Sync initial launch directory to omnibar & window title (tab loaded before callbacks wired)
        if let pane = workspaceVC.activePane {
            omnibarView.setDirectory(pane.currentDirectory)
            omnibarView.setHistoryEnabled(canBack: pane.canGoBack, canForward: pane.canGoForward)
            window?.title = pane.currentDirectory.lastPathComponent.isEmpty ? pane.currentDirectory.path : pane.currentDirectory.lastPathComponent
        }
    }

    private func applyConfig(_ config: VeloConfig) {
        CommandRegistry.shared.syncCustomActions(from: config)
        keymapEngine.applyConfig(config)
        VeloThemeManager.shared.apply(config: config.theme, to: window)

        let pal = VeloThemeManager.shared.palette
        omnibarView.applyTheme(pal)
        workspaceVC.applyTheme(pal)
        workspaceVC.applyConfig(config)
        workspaceVC.statusBar.updateMode(keymapEngine.mode, profile: config.keymapProfile)

        if let rightWin = rightPanelVC.view.window {
            _ = rightWin
        }
    }

    // MARK: - Keyboard Monitor & Keymap Dispatch

    private func installKeyboardMonitor() {
        eventMonitorBox.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window else {
                return event
            }
            // Do not intercept while user is typing in a text field / text view (allow Cmd+C/V/X/A/Z, Return, arrows)
            if let responder = self.window?.firstResponder, responder is NSTextView {
                let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                let chars = (event.charactersIgnoringModifiers ?? "").lowercased()
                if event.keyCode == 53 {
                    // Let Escape bubble to NSTextFieldDelegate cancelOperation first, and reset mode
                    self.keymapEngine.setMode(.normal)
                    return event
                }
                if mods.contains(.command) && (chars == "k" || chars == "," || chars == "l") {
                    // Allow global palette / preferences / go-to-path even from text fields
                } else {
                    return event
                }
            }

            let outcome = self.keymapEngine.handle(event: event)
            switch outcome {
            case .command(let cmdID):
                self.executeCommand(id: cmdID, explicitSelection: nil)
                return nil
            case .modeChanged(let newMode):
                self.workspaceVC.statusBar.updateMode(newMode, profile: VeloConfigManager.shared.config.keymapProfile)
                return nil
            case .pendingChord:
                return nil
            case .enterFuzzy(let initialQuery, _):
                self.omnibarView.beginEditing(prefill: initialQuery)
                return nil
            case .enterRename:
                self.workspaceVC.activePane?.beginInlineRename()
                return nil
            case .passThrough:
                return event
            }
        }
    }

    // MARK: - Command Dispatcher

    public func executeCommand(id: String, explicitSelection: [BrowserFileItem]?) {
        let pane = workspaceVC.activePane
        let selected = explicitSelection ?? pane?.selectedItems() ?? []
        let urls = selected.map(\.url)

        if id.hasPrefix("custom.") {
            runCustomActionCommand(id: id, selected: selected, pane: pane)
            return
        }

        switch id {
        // Navigation
        case "nav.back": pane?.goBack()
        case "nav.forward": pane?.goForward()
        case "nav.up": pane?.goUp()
        case "nav.home": pane?.navigate(to: FileManager.default.homeDirectoryForCurrentUser)
        case "nav.root": pane?.navigate(to: URL(fileURLWithPath: "/", isDirectory: true))
        case "nav.goToPath": omnibarView.beginEditing()
        case "nav.refresh": pane?.invalidateAndRefresh()
        case "nav.revealParent":
            if let first = urls.first {
                pane?.navigate(to: first.deletingLastPathComponent())
            }
        case "nav.down": pane?.moveSelection(delta: 1, extendSelection: false)
        case "nav.upItem": pane?.moveSelection(delta: -1, extendSelection: false)
        case "nav.selectDown": pane?.moveSelection(delta: 1, extendSelection: true)
        case "nav.selectUp": pane?.moveSelection(delta: -1, extendSelection: true)
        case "nav.halfPageDown": pane?.moveSelection(delta: 15, extendSelection: false)
        case "nav.halfPageUp": pane?.moveSelection(delta: -15, extendSelection: false)
        case "nav.top": pane?.moveToTop(extendSelection: false)
        case "nav.bottom": pane?.moveToBottom(extendSelection: false)
        case "nav.selectTop": pane?.moveToTop(extendSelection: true)
        case "nav.selectBottom": pane?.moveToBottom(extendSelection: true)
        case "nav.toggleSelectAndAdvance": pane?.toggleSelectCurrentAndAdvance()
        case "selection.clearOrExit": pane?.clearSelection()

        // Tabs, Panes & Sidebar
        case "tab.new":
            workspaceVC.openNewTab(at: pane?.currentDirectory ?? FileManager.default.homeDirectoryForCurrentUser)
        case "tab.close":
            if let kw = NSApp.keyWindow, kw !== self.window {
                kw.performClose(nil)
            } else {
                workspaceVC.closeActiveTab()
            }
        case "tab.next":
            workspaceVC.selectNextTab()
        case "tab.prev":
            workspaceVC.selectPreviousTab()
        case "pane.toggleDual":
            workspaceVC.toggleDualPane()
        case "pane.switchFocus":
            workspaceVC.switchActivePaneFocus()
        case "sidebar.toggle":
            sidebarSplitItem.animator().isCollapsed.toggle()
        case "preview.toggle":
            if isZenPreviewMaximized {
                toggleZenPreview()
            } else {
                rightSplitItem.animator().isCollapsed.toggle()
            }
        case "preview.zen":
            toggleZenPreview()
        case "inspector.toggle":
            if rightSplitItem.isCollapsed {
                rightSplitItem.animator().isCollapsed = false
            }
            rightPanelVC.showInspectorMode()

        // Layouts
        case "layout.outline": workspaceVC.setLayoutMode(.outline)
        case "layout.miller": workspaceVC.setLayoutMode(.miller)
        case "layout.dualPane": workspaceVC.setLayoutMode(.dualPane)
        case "layout.grid": workspaceVC.setLayoutMode(.grid)

        // Sort & Columns
        case "sort.name": pane?.setSortColumn(.name)
        case "sort.size": pane?.setSortColumn(.size)
        case "sort.modified": pane?.setSortColumn(.modified)
        case "sort.lastUsed": pane?.setSortColumn(.lastUsed)
        case "sort.kind": pane?.setSortColumn(.kind)
        case "sort.git": pane?.setSortColumn(.git)
        case "sort.toggleOrder": pane?.toggleSortDirection()
        case "col.toggleGit": pane?.toggleColumn(.git)
        case "col.toggleLastUsed": pane?.toggleColumn(.lastUsed)
        case "col.togglePermissions": pane?.toggleColumn(.permissions)
        case "col.toggleOwner": pane?.toggleColumn(.owner)
        case "col.toggleTags": pane?.toggleColumn(.tags)
        case "col.toggleExt": pane?.toggleColumn(.ext)
        case "view.toggleHidden": pane?.toggleHiddenFiles()

        // File Operations
        case "file.open":
            pane?.activateFocusedItem()
        case "file.openInEditor":
            if let first = urls.first { openFileWithDefaultApp(first) }
        case "file.rename":
            pane?.beginInlineRename()
        case "file.batchRename":
            presentBatchRename(urls: urls)
        case "file.mkdir":
            promptNewFolder(in: pane)
        case "file.copy":
            VeloFileJobsManager.shared.stageCopy(urls: urls)
            workspaceVC.statusBar.updateStatusMessage("Yanked \(urls.count) item(s) for APFS Clone")
        case "file.cut":
            VeloFileJobsManager.shared.stageCut(urls: urls)
            workspaceVC.statusBar.updateStatusMessage("Cut \(urls.count) item(s) for Move")
        case "file.pasteClone":
            guard let dir = pane?.currentDirectory else { break }
            let stage = VeloFileJobsManager.shared.clipboardStage
            guard !stage.urls.isEmpty else { break }
            if stage.isCut {
                VeloFileJobsManager.shared.enqueueMove(urls: stage.urls, to: dir)
            } else {
                VeloFileJobsManager.shared.enqueueCopy(urls: stage.urls, to: dir)
            }
        case "file.movePaste":
            guard let dir = pane?.currentDirectory else { break }
            let stage = VeloFileJobsManager.shared.clipboardStage
            guard !stage.urls.isEmpty else { break }
            VeloFileJobsManager.shared.enqueueMove(urls: stage.urls, to: dir)
        case "file.copyToOppositePane":
            transferToOppositePane(urls: urls, isMove: false)
        case "file.moveToOppositePane":
            transferToOppositePane(urls: urls, isMove: true)
        case "file.swapAtomic":
            guard urls.count == 2 else {
                workspaceVC.statusBar.updateStatusMessage("Select exactly 2 items for atomic RENAME_SWAP")
                break
            }
            do {
                try VeloFileJobsManager.shared.performSwapAtomic(urlA: urls[0], urlB: urls[1])
                workspaceVC.statusBar.updateStatusMessage("Swapped atomically")
            } catch {
                showErrorAlert(error)
            }
        case "file.mergeFolders":
            presentConflictMatrixForSelection(urls: urls)
        case "file.trash":
            VeloFileJobsManager.shared.enqueueTrash(urls: urls)
        case "file.undo":
            do {
                let msg = try VeloFileJobsManager.shared.undoLast()
                workspaceVC.statusBar.updateStatusMessage(msg)
                pane?.reloadCurrentDirectory()
            } catch {
                workspaceVC.statusBar.updateStatusMessage("Nothing to undo")
            }
        case "file.redo":
            do {
                let msg = try VeloFileJobsManager.shared.redoLast()
                workspaceVC.statusBar.updateStatusMessage(msg)
                pane?.reloadCurrentDirectory()
            } catch {
                workspaceVC.statusBar.updateStatusMessage("Nothing to redo")
            }

        // Forensics & Git
        case "forensics.copyPath":
            if let first = urls.first {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(first.path, forType: .string)
                workspaceVC.statusBar.updateStatusMessage("Copied path: \(first.path)")
            }
        case "forensics.copyBlake3":
            if let first = urls.first { copyHash(for: first, sha256: false) }
        case "forensics.copySha256":
            if let first = urls.first { copyHash(for: first, sha256: true) }
        case "forensics.openTerminalHere":
            if let dir = pane?.currentDirectory {
                let termURL = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
                NSWorkspace.shared.open([dir], withApplicationAt: termURL, configuration: NSWorkspace.OpenConfiguration())
            }
        case "forensics.revealInFinder":
            if !urls.isEmpty {
                NSWorkspace.shared.activateFileViewerSelecting(urls)
            }
        case "git.inspectRepo":
            if rightSplitItem.isCollapsed { rightSplitItem.animator().isCollapsed = false }
            rightPanelVC.showInspectorMode()

        // Config Presets & App Modals
        case "config.keymap.macos": updateConfig { $0.keymapProfile = .macosPro }
        case "config.keymap.vim": updateConfig { $0.keymapProfile = .vimYazi }
        case "config.keymap.commander": updateConfig { $0.keymapProfile = .orthodoxCommander }
        case "config.density.compact": updateConfig { $0.density = .compact }
        case "config.density.default": updateConfig { $0.density = .default }
        case "config.density.relaxed": updateConfig { $0.density = .relaxed }
        case "config.theme.system": updateConfig { $0.theme.mode = .system }
        case "config.theme.dark": updateConfig { $0.theme.mode = .dark }
        case "config.theme.light": updateConfig { $0.theme.mode = .light }

        case "app.commandPalette":
            commandPalette.present(relativeTo: window)
        case "app.preferences":
            commandPalette.close()
            preferencesStudio.present()
        case "app.contentSearch":
            omnibarView.beginEditing(prefill: "@")
        case "app.fileJobs":
            toggleJobsPopover(relativeTo: omnibarView)

        default:
            break
        }
    }

    // MARK: - Action Helpers

    private func updateConfig(_ mutate: (inout VeloConfig) -> Void) {
        var cfg = VeloConfigManager.shared.config
        mutate(&cfg)
        try? VeloConfigManager.shared.save(cfg)
    }

    private func toggleZenPreview() {
        isZenPreviewMaximized.toggle()
        if isZenPreviewMaximized {
            sidebarSplitItem.isCollapsed = true
            centerSplitItem.isCollapsed = true
            rightSplitItem.isCollapsed = false
        } else {
            sidebarSplitItem.isCollapsed = false
            centerSplitItem.isCollapsed = false
        }
    }

    private func openFileWithDefaultApp(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    private func presentBatchRename(urls: [URL]) {
        guard !urls.isEmpty else { return }
        let sheet = BatchRenameSheetController(urls: urls)
        sheet.onRenamed = { [weak self] _ in
            self?.workspaceVC.activePane?.reloadCurrentDirectory()
        }
        window?.contentViewController?.presentAsSheet(sheet)
    }

    private func transferToOppositePane(urls: [URL], isMove: Bool) {
        guard !urls.isEmpty else { return }
        guard let dstPane = workspaceVC.oppositePane else {
            workspaceVC.statusBar.updateStatusMessage("Enable Dual-Pane (⌘D) to transfer between panes")
            return
        }
        let dstDir = dstPane.currentDirectory
        // If transferring a single directory whose name exists in dstDir, open ConflictMatrixSheetController
        if urls.count == 1, urls[0].hasDirectoryPath {
            let targetSubdir = dstDir.appendingPathComponent(urls[0].lastPathComponent, isDirectory: true)
            if FileManager.default.fileExists(atPath: targetSubdir.path) {
                if let conflicts = try? VeloIO.analyzeConflicts(srcDir: urls[0].path, dstDir: targetSubdir.path), !conflicts.isEmpty {
                    let sheet = ConflictMatrixSheetController(sourceDir: urls[0], destinationDir: targetSubdir, isMove: isMove, entries: conflicts)
                    sheet.onApplyCompleted = { [weak dstPane] _ in
                        dstPane?.reloadCurrentDirectory()
                    }
                    window?.contentViewController?.presentAsSheet(sheet)
                    return
                }
            }
        }
        if isMove {
            VeloFileJobsManager.shared.enqueueMove(urls: urls, to: dstDir)
        } else {
            VeloFileJobsManager.shared.enqueueCopy(urls: urls, to: dstDir)
        }
    }

    private func presentConflictMatrixForSelection(urls: [URL]) {
        guard let srcDir = urls.first(where: \.hasDirectoryPath) else {
            workspaceVC.statusBar.updateStatusMessage("Select a source folder to merge")
            return
        }
        let dstBase = workspaceVC.oppositePane?.currentDirectory ?? workspaceVC.activePane?.currentDirectory ?? srcDir.deletingLastPathComponent()
        let dstDir = dstBase.appendingPathComponent(srcDir.lastPathComponent, isDirectory: true)
        guard let conflicts = try? VeloIO.analyzeConflicts(srcDir: srcDir.path, dstDir: dstDir.path), !conflicts.isEmpty else {
            workspaceVC.statusBar.updateStatusMessage("No merge items or conflicts detected")
            return
        }
        let sheet = ConflictMatrixSheetController(sourceDir: srcDir, destinationDir: dstDir, isMove: false, entries: conflicts)
        sheet.onApplyCompleted = { [weak self] _ in
            self?.workspaceVC.activePane?.reloadCurrentDirectory()
            self?.workspaceVC.oppositePane?.reloadCurrentDirectory()
        }
        window?.contentViewController?.presentAsSheet(sheet)
    }

    private func promptNewFolder(in pane: SinglePaneBrowserViewController?) {
        guard let pane, let win = window else { return }
        let alert = NSAlert()
        alert.messageText = "New Folder"
        alert.informativeText = "Create folder inside \(pane.currentDirectory.lastPathComponent):"
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        input.stringValue = "Untitled Folder"
        alert.accessoryView = input
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: win) { resp in
            guard resp == .alertFirstButtonReturn else { return }
            let name = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            let newURL = pane.currentDirectory.appendingPathComponent(name, isDirectory: true)
            try? FileManager.default.createDirectory(at: newURL, withIntermediateDirectories: false)
            pane.reloadCurrentDirectory()
        }
    }

    private func copyHash(for url: URL, sha256: Bool) {
        let path = url.path
        Task.detached(priority: .userInitiated) { [weak self] in
            var res = VeloHashResult()
            let rc = path.withCString { velo_hash_file($0, !sha256, sha256, false, &res) }
            guard rc == 0 else { return }
            let hex = withUnsafeBytes(of: sha256 ? res.sha256_hex : res.blake3_hex) { raw in
                let b = raw.bindMemory(to: UInt8.self)
                let len = b.firstIndex(of: 0) ?? b.count
                return String(decoding: b.prefix(len), as: UTF8.self)
            }
            await MainActor.run { [weak self] in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(hex, forType: .string)
                self?.workspaceVC.statusBar.updateStatusMessage("Copied \(sha256 ? "SHA-256" : "BLAKE3"): \(hex.prefix(16))…")
            }
        }
    }

    private func runCustomActionCommand(id: String, selected: [BrowserFileItem], pane: SinglePaneBrowserViewController?) {
        guard let idxStr = id.split(separator: ".").last,
              let idx = Int(idxStr) else { return }
        let actions = VeloConfigManager.shared.config.customActions
        guard idx >= 0 && idx < actions.count, let pane else { return }
        let rule = actions[idx]
        let ctx = CustomActionContext(
            focusedFile: selected.first?.url,
            selectedFiles: selected.map(\.url),
            currentDirectory: pane.currentDirectory,
            oppositePaneDirectory: workspaceVC.oppositePane?.currentDirectory
        )
        Task { [weak self] in
            do {
                let out = try await CustomActionRunner.run(rule: rule, context: ctx)
                self?.workspaceVC.statusBar.updateStatusMessage("[\(rule.name)] exited \(out.exitCode)")
                pane.reloadCurrentDirectory()
            } catch {
                self?.showErrorAlert(error)
            }
        }
    }

    private func toggleJobsPopover(relativeTo anchor: NSView) {
        if let pop = jobsPopover, pop.isShown {
            pop.close()
            return
        }
        let pop = NSPopover()
        pop.behavior = .transient
        pop.contentViewController = FileJobsPopoverViewController()
        pop.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        self.jobsPopover = pop
    }

    private func updateJobsPill() {
        omnibarView.updateJobsPill(
            activeCount: VeloFileJobsManager.shared.activeJobCount,
            mbps: VeloFileJobsManager.shared.aggregateThroughputMBps
        )
    }

    private func showErrorAlert(_ error: Error) {
        let alert = NSAlert(error: error)
        if let win = window {
            alert.beginSheetModal(for: win)
        } else {
            alert.runModal()
        }
    }

    private func presentSingleNonNaggingFDACheck() {
        guard let win = window else { return }
        let alert = NSAlert()
        alert.messageText = "Optional Full Disk Access"
        alert.informativeText = "VeloFS works everywhere you have permissions. Granting Full Disk Access in System Settings allows indexing and inspecting protected directories like Safari, Mail, and Time Machine snapshots."
        alert.addButton(withTitle: "Open Privacy Settings")
        alert.addButton(withTitle: "Don't Ask Again")
        alert.beginSheetModal(for: win) { response in
            VeloPermissions.dismissBanner()
            if response == .alertFirstButtonReturn {
                Task { @MainActor in
                    VeloPermissions.openFullDiskAccessSettings()
                }
            }
        }
    }

    // MARK: - NSToolbarDelegate

    private let omnibarItemID = NSToolbarItem.Identifier("VeloOmnibarItem")
    private let previewToggleID = NSToolbarItem.Identifier("VeloPreviewToggleItem")
    private let paletteButtonID = NSToolbarItem.Identifier("VeloPaletteItem")

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [omnibarItemID, previewToggleID, paletteButtonID, .flexibleSpace]
    }

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [omnibarItemID, .flexibleSpace, paletteButtonID, previewToggleID]
    }

    public func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch itemIdentifier {
        case omnibarItemID:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.view = omnibarView
            return item
        case paletteButtonID:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "Command Palette"
            item.toolTip = "Command Palette (⌘K)"
            item.image = NSImage(systemSymbolName: "command", accessibilityDescription: "Command Palette")
            item.target = self
            item.action = #selector(openPaletteToolbar)
            return item
        case previewToggleID:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "Inspector & Preview"
            item.toolTip = "Toggle Preview / Inspector (⌘⌥P)"
            item.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: "Toggle Preview")
            item.target = self
            item.action = #selector(toggleRightPaneToolbar)
            return item
        default:
            return nil
        }
    }

    @objc private func openPaletteToolbar() {
        executeCommand(id: "app.commandPalette", explicitSelection: nil)
    }

    @objc private func toggleRightPaneToolbar() {
        executeCommand(id: "preview.toggle", explicitSelection: nil)
    }
}
